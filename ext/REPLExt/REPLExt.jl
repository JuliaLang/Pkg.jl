module REPLExt

if Base.get_bool_env("JULIA_PKG_DISALLOW_PKG_PRECOMPILATION", false) == true
    error("Precompililing Pkg extension REPLExt is disallowed. JULIA_PKG_DISALLOW_PKG_PRECOMPILATION=$(ENV["JULIA_PKG_DISALLOW_PKG_PRECOMPILATION"])")
end

using Markdown, UUIDs, Dates

import REPL
import .REPL: LineEdit, REPLCompletions, TerminalMenus

import Pkg
import .Pkg: linewrap, pathrepr, can_fancyprint, printpkgstyle, PKGMODE_PROJECT
using .Pkg: Types, Operations, API, Registry, Resolve, REPLMode, safe_realpath

using .REPLMode: Statement, CommandSpec, Command, prepare_cmd, tokenize, core_parse, SPECS, api_options, parse_option, api_options, is_opt, wrap_option

using .Types: Context, PkgError, pkgerror, EnvCache

using .API: set_current_compat
import .API: _compat


include("completions.jl")
include("compat.jl")

######################
# REPL mode creation #
######################

const BRACKET_INSERT_SUPPORTED = hasfield(REPL.Options, :auto_insert_closing_bracket)

struct PkgCompletionProvider <: LineEdit.CompletionProvider end

function LineEdit.complete_line(c::PkgCompletionProvider, s; hint::Bool = false)
    partial = REPL.beforecursor(s.input_buffer)
    full = LineEdit.input_string(s)
    ret, range, should_complete = completions(full, lastindex(partial); hint)
    # Convert to new completion interface format
    named_completions = map(LineEdit.NamedCompletion, ret)
    # Convert UnitRange to Region (Pair{Int,Int}) to match new completion interface
    # range represents character positions in partial string, convert to 0-based byte positions
    if length(range) == 0 && first(range) > last(range)
        # Empty backward range like 4:3 means insert at cursor position
        # The cursor is at position last(range), so insert after it
        pos = thisind(partial, last(range) + 1) - 1
        region = pos => pos
    elseif isempty(range)
        region = 0 => 0
    else
        # Convert 1-based character positions to 0-based byte positions
        start_pos = thisind(full, first(range)) - 1
        end_pos = thisind(full, last(range))
        region = start_pos => end_pos
    end
    return named_completions, region, should_complete
end

# Cached `pkg>` prompt. Computed once per prompt display and reused on every
# subsequent line refresh to avoid per-keystroke stat/TOML work on the active
# project (#4683). Invalidated when a command is entered or pkg mode is re-entered.
const cached_prompt = Ref{Union{String, Nothing}}(nothing)

function projname(project_file::String)
    project = try
        Types.read_project(project_file)
    catch
        nothing
    end
    if project === nothing || project.name === nothing
        name = basename(dirname(project_file))
    else
        name = project.name::String
    end
    for depot in Base.DEPOT_PATH
        envdir = joinpath(depot, "environments")
        if startswith(safe_realpath(project_file), safe_realpath(envdir))
            return "@" * name
        end
    end
    return name
end

function promptf()
    cached = cached_prompt[]
    cached === nothing || return cached
    project_file = try
        Types.find_project_file()
    catch
        nothing
    end
    prefix = ""
    if project_file !== nothing
        project_name = projname(project_file)
        if project_name !== nothing
            root = Types.find_root_base_project(project_file)
            rootname = projname(root)
            if root !== project_file
                path_prefix = "/" * dirname(Types.relative_project_path(root, project_file))
            else
                path_prefix = ""
            end
            if textwidth(rootname) > 30
                rootname = first(rootname, 27) * "..."
            end
            prefix = "($(rootname)$(path_prefix)) "
        end
    end
    if Pkg.OFFLINE_MODE[]
        prefix = "$(prefix)[offline] "
    end
    prompt = "$(prefix)pkg> "
    cached_prompt[] = prompt
    return prompt
end

invalidate_prompt!() = (cached_prompt[] = nothing; nothing)

function do_cmds(repl::REPL.AbstractREPL, commands::Union{String, Vector{Command}})
    try
        if commands isa String
            commands = prepare_cmd(commands)
        end
        return REPLMode.do_cmds(commands, repl.t.out_stream)
    catch err
        if err isa PkgError || err isa Resolve.ResolverError
            Base.display_error(repl.t.err_stream, ErrorException(sprint(showerror, err)), Ptr{Nothing}[])
        else
            Base.display_error(repl.t.err_stream, err, Base.catch_backtrace())
        end
    end
end

function on_done(s, buf, ok, repl)
    ok || return REPL.transition(s, :abort)
    input = String(take!(buf))
    REPL.reset(repl)
    # Mark this task as the foreground task while running the Pkg command so that
    # interactive features (e.g. the precompile keyboard menu) recognize it as the
    # task currently owning stdin. See JuliaLang/julia#61698.
    Base.@as_foreground_task do_cmds(repl, input)
    REPL.prepare_next(repl)
    REPL.reset_state(s)
    # The command may have changed the active project (e.g. `activate`), so
    # recompute the prompt on the next render.
    invalidate_prompt!()
    return s.current_mode.sticky || REPL.transition(s, main)
end

# Set up the repl Pkg REPLMode
function create_mode(repl::REPL.AbstractREPL, main::LineEdit.Prompt)
    pkg_mode = LineEdit.Prompt(
        promptf;
        prompt_prefix = repl.options.hascolor ? Base.text_colors[:blue] : "",
        prompt_suffix = "",
        complete = PkgCompletionProvider(),
        sticky = true
    )

    pkg_mode.repl = repl
    hp = main.hist
    hp.mode_mapping[:pkg] = pkg_mode
    pkg_mode.hist = hp

    skeymap = if !isdefined(REPL, :History)
        last(LineEdit.setup_search_keymap(hp)) # TODO: Remove
    end
    prefix_prompt, prefix_keymap = LineEdit.setup_prefix_keymap(hp, pkg_mode)

    pkg_mode.on_done = (s, buf, ok) -> Base.@invokelatest(on_done(s, buf, ok, repl))

    mk = REPL.mode_keymap(main)

    shell_mode = nothing
    for mode in repl.interface.modes
        if mode isa LineEdit.Prompt
            mode.prompt == "shell> " && (shell_mode = mode)
        end
    end

    repl_keymap = Dict()
    if shell_mode !== nothing
        let shell_mode = shell_mode
            repl_keymap[';'] = function (s, o...)
                return if isempty(s) || position(LineEdit.buffer(s)) == 0
                    buf = copy(LineEdit.buffer(s))
                    LineEdit.transition(s, shell_mode) do
                        LineEdit.state(s, shell_mode).input_buffer = buf
                    end
                else
                    LineEdit.edit_insert(s, ';')
                    LineEdit.check_show_hint(s)
                end
            end
        end
    end

    b = Dict{Any, Any}[]
    if !isdefined(REPL, :History)
        push!(b, skeymap)
    end
    push!(b, repl_keymap)
    if BRACKET_INSERT_SUPPORTED && repl.options.auto_insert_closing_bracket
        push!(b, LineEdit.bracket_insert_keymap)
    end
    push!(b, mk, prefix_keymap, LineEdit.history_keymap, LineEdit.default_keymap, LineEdit.escape_defaults)
    pkg_mode.keymap_dict = LineEdit.keymap(b)
    return pkg_mode
end

function repl_init(repl::REPL.LineEditREPL)
    main_mode = repl.interface.modes[1]
    pkg_mode = create_mode(repl, main_mode)
    push!(repl.interface.modes, pkg_mode)
    keymap = Dict{Any, Any}(
        ']' => function (s, args...)
            if isempty(s) || position(LineEdit.buffer(s)) == 0
                buf = copy(LineEdit.buffer(s))
                # Active project may have changed in julia mode (e.g. via
                # `Pkg.activate`), so force a fresh prompt computation.
                invalidate_prompt!()
                return LineEdit.transition(s, pkg_mode) do
                    LineEdit.state(s, pkg_mode).input_buffer = buf
                end
            else
                if BRACKET_INSERT_SUPPORTED && repl.options.auto_insert_closing_bracket
                    return LineEdit.bracket_insert_keymap[']'](s, args...)
                else
                    LineEdit.edit_insert(s, ']')
                    return LineEdit.check_show_hint(s)
                end
            end
        end
    )
    main_mode.keymap_dict = LineEdit.keymap_merge(main_mode.keymap_dict, keymap)
    return
end

const REG_WARNED = Ref{Bool}(false)

# Suggest similar names for packages that are not in any registry (#3337)
function print_pkg_suggestions(ctx::Context, pkgs::Vector{Symbol})
    all_names = Types.available_names(ctx)
    for pkg in pkgs
        name = String(pkg)
        ranked, any_good = Types.FuzzySorting.fuzzysort(name, filter(!=(name), all_names))
        any_good || continue
        printstyled(ctx.io, " │ "; color = :green)
        println(ctx.io, "Package $name not found in any registry.")
        printstyled(ctx.io, " └ "; color = :green)
        prefix = "Suggestions:"
        printstyled(ctx.io, prefix; color = Base.info_color())
        Types.FuzzySorting.printmatches(ctx.io, name, ranked; cols = displaysize(ctx.io)[2] - length(" └ ") - length(prefix))
        println(ctx.io, "\n")
    end
    return
end

function try_prompt_pkg_add(pkgs::Vector{Symbol})
    ctx = try
        Context()
    catch
        # Context() will error if there isn't an active project.
        # If we can't even do that, exit early.
        return false
    end
    if isempty(ctx.registries)
        if !REG_WARNED[]
            printstyled(ctx.io, " │ "; color = :green)
            printstyled(ctx.io, "Attempted to find missing packages in package registries but no registries are installed.\n")
            printstyled(ctx.io, " └ "; color = :green)
            printstyled(ctx.io, "Use package mode to install a registry. `pkg> registry add` will install the default registries.\n\n")
            REG_WARNED[] = true
        end
        return false
    end
    available_uuids = [Types.registered_uuids(ctx.registries, String(pkg)) for pkg in pkgs] # vector of vectors
    foreach(u -> delete!(u, Operations.JULIA_UUID), available_uuids) # "julia" is in General but not installable
    available_pkgs = pkgs[isempty.(available_uuids) .== false]
    if isempty(available_pkgs)
        print_pkg_suggestions(ctx, filter(!=(:julia), pkgs))
        return false
    end
    resp = try
        plural1 = length(pkgs) == 1 ? "" : "s"
        plural2 = length(available_pkgs) == 1 ? "a package" : "packages"
        plural3 = length(available_pkgs) == 1 ? "is" : "are"
        plural4 = length(available_pkgs) == 1 ? "" : "s"
        missing_pkg_list = length(pkgs) == 1 ? String(pkgs[1]) : "[$(join(pkgs, ", "))]"
        available_pkg_list = length(available_pkgs) == 1 ? String(available_pkgs[1]) : "[$(join(available_pkgs, ", "))]"
        reg_names = unique(reg.name for reg in ctx.registries for uuids in available_uuids for uuid in uuids if haskey(reg, uuid))
        reg_str = length(reg_names) == 1 ? "the $(only(reg_names)) registry" : "the registries $(join(reg_names, ", ", " and "))"
        msg1 = "Package$(plural1) $(missing_pkg_list) not found, but $(plural2) named $(available_pkg_list) $(plural3) available from $(reg_str)."
        for line in linewrap(msg1, io = ctx.io, padding = length(" │ "))
            printstyled(ctx.io, " │ "; color = :green)
            println(ctx.io, line)
        end
        printstyled(ctx.io, " │ "; color = :green)
        println(ctx.io, "Install package$(plural4)?")
        msg2 = string("add ", join(available_pkgs, ' '))
        for (i, line) in pairs(linewrap(msg2; io = ctx.io, padding = length(string(" |   ", promptf()))))
            printstyled(ctx.io, " │   "; color = :green)
            if i == 1
                printstyled(ctx.io, promptf(); color = :blue)
            else
                print(ctx.io, " "^length(promptf()))
            end
            println(ctx.io, line)
        end
        printstyled(ctx.io, " └ "; color = :green)
        Base.prompt(stdin, ctx.io, "(y/n/o)", default = "y")
    catch err
        if err isa InterruptException # if ^C is entered
            println(ctx.io)
            return false
        end
        rethrow()
    end
    if isnothing(resp) # if ^D is entered
        println(ctx.io)
        return false
    end
    resp = strip(resp)
    lower_resp = lowercase(resp)
    if lower_resp in ["y", "yes"]
        API.add(string.(available_pkgs); allow_autoprecomp = false)
    elseif lower_resp in ["o"]
        editable_envs = filter(v -> v != "@stdlib", LOAD_PATH)
        option_list = String[]
        keybindings = Char[]
        shown_envs = String[]
        # We use digits 1-9 as keybindings in the env selection menu
        # That's why we can display at most 9 items in the menu
        for i in 1:min(length(editable_envs), 9)
            env = editable_envs[i]
            expanded_env = Base.load_path_expand(env)

            isnothing(expanded_env) && continue

            n = length(option_list) + 1
            push!(option_list, "$(n): $(pathrepr(expanded_env)) ($(env))")
            push!(keybindings, only("$n"))
            push!(shown_envs, expanded_env)
        end
        menu = TerminalMenus.RadioMenu(option_list; keybindings = keybindings, pagesize = length(option_list), charset = :ascii)
        default = something(
            # select the first non-default env by default, if possible
            findfirst(!=(Base.active_project()), shown_envs),
            1
        )
        print(ctx.io, "\e[1A\e[1G\e[0J") # go up one line, to the start, and clear it
        printstyled(ctx.io, " └ "; color = :green)
        choice = try
            TerminalMenus.request("Select environment:", menu, cursor = default)
        catch err
            if err isa InterruptException # if ^C is entered
                println(ctx.io)
                return false
            end
            rethrow()
        end
        choice == -1 && return false
        API.activate(shown_envs[choice]) do
            API.add(string.(available_pkgs); allow_autoprecomp = false)
        end
    elseif (lower_resp in ["n"])
        return false
    else
        println(ctx.io, "Selection not recognized")
        return false
    end
    if length(available_pkgs) < length(pkgs)
        return false # declare that some pkgs couldn't be installed
    else
        return true
    end
end

function prompt_to_disambiguate_name(name, repo_infos)
    isinteractive() && stdin isa Base.TTY && stdout isa Base.TTY || return nothing
    width = displaysize(stdout)[2] - 4 # a wrapped option garbles the menu
    options = [rtruncate("UUID: $uuid - Registry: $registry - Repo: $repo", width) for (registry, repo, uuid) in repo_infos]
    menu = TerminalMenus.RadioMenu(options; charset = :ascii)
    choice = TerminalMenus.request("There are multiple registered `$name` packages, choose one:", menu)
    return choice == -1 ? nothing : repo_infos[choice]
end

# A named function, unlike a closure in `__init__`, can have a precompile directive in precompile.jl
function repl_init_hook(repl)
    if isinteractive() && repl isa REPL.LineEditREPL
        isdefined(repl, :interface) || (repl.interface = REPL.setup_interface(repl))
        repl_init(repl)
    end
    return
end

function __init__()
    # Clear any cached prompt baked in during precompilation.
    invalidate_prompt!()
    if isdefined(Base, :active_repl)
        if Base.active_repl isa REPL.LineEditREPL
            repl_init(Base.active_repl)
        else
            # TODO: not sure what to do here..
            # LineEditREPL Is the only type of REPL that has the `interface` field that
            # init_repl accesses.
        end
    else
        atreplinit(repl_init_hook)
    end
    Pkg.Types.name_disambiguation_hook[] = prompt_to_disambiguate_name
    return if !in(try_prompt_pkg_add, REPL.install_packages_hooks)
        push!(REPL.install_packages_hooks, try_prompt_pkg_add)
    end
end

include("precompile.jl")

end
