# Renders the `:doc` of a command declaration into the help of the REPL command and the
# docstring of its API function. The format is described in `command_declarations.jl`.

# The public binding of the API function of a command, e.g. `(Pkg, :update)` for `API.up`
function api_binding(f::Function)
    mod, name = parentmodule(f), nameof(f)
    mod === API || return mod, name
    return parentmodule(API), name === :up ? :update : name
end
api_name(f::Function) = join(api_binding(f), '.')

# `--manifest` -> `mode=PKGMODE_MANIFEST`, `--preserve=all` -> `preserve=PRESERVE_ALL`
function api_option(opt::OptionSpec, arg::Union{Nothing, AbstractString})
    key, val = opt.api
    if opt.takes_arg
        arg === nothing && return string(key)
        val = val(String(arg))
    end
    return string(key, '=', val isa Enum ? string(val) : repr(val))
end

# A code span with an option: `--name`, `-n`, `-n`/`--name` or `--name=arg`
const OPTION_SPAN = r"(?:`-\w`/)?`--?([\w-]+)(?:=([^`\s]+))?`"
# A code span with a command: `pkg> cmd`, `pkg> ?cmd` or `pkg> cmd --opt`
const COMMAND_SPAN = r"`pkg> (\??)([^`]+)`"

function translate_option(span::AbstractString, spec::CommandSpec)
    m = match(OPTION_SPAN, span)::RegexMatch
    opt = get(spec.option_specs, m[1], nothing)
    # other things that look like options, e.g. those of `julia`, are left alone
    (opt === nothing || (m[2] !== nothing && !opt.takes_arg)) && return span
    return string('`', api_option(opt, m[2]), '`')
end

function translate_command(span::AbstractString, specs::Dict{String, Dict{String, CommandSpec}}, api::Bool)
    m = match(COMMAND_SPAN, span)::RegexMatch
    words = split(m[2])
    super = length(words) > 1 && haskey(specs, words[1]) ? popfirst!(words) : "package"
    spec = get(specs[super], popfirst!(words), nothing)
    spec === nothing && error("unknown command in documentation: $span")
    api || return span
    isempty(words) && return string("[`", api_name(spec.api), "`](@ref)")
    kwargs = String[]
    for word in words
        o = match(r"^--?([\w-]+)(?:=(.+))?$", word)
        opt = o === nothing ? nothing : get(spec.option_specs, o[1], nothing)
        # commands with arguments have no simple API counterpart
        (opt === nothing || !isempty(m[1])) && return span
        push!(kwargs, api_option(opt, o[2]))
    end
    return string('`', api_name(spec.api), '(', join(kwargs, ", "), ")`")
end

function render_doc(parts::Vector, spec::CommandSpec, specs::Dict{String, Dict{String, CommandSpec}}, api::Bool)
    texts = String[]
    for part in parts
        if part isa Pair
            part.first in (:api, :repl) || error("unknown documentation part `$(part.first)`")
            (part.first === :api) == api || continue
        end
        text = (part isa Pair ? part.second : part)::String
        if !(part isa Pair && api)
            text = replace(
                text,
                COMMAND_SPAN => (s -> translate_command(s, specs, api)),
                OPTION_SPAN => (s -> api ? translate_option(s, spec) : s),
            )
        end
        push!(texts, text)
    end
    return join(texts, '\n')
end

function render_docs!(specs::Dict{String, Dict{String, CommandSpec}}, declarations)
    for (super, decs) in declarations, dec in decs
        d = Dict{Symbol, Any}(dec)
        parts = get(d, :doc, nothing)
        parts === nothing && continue
        spec = specs[super][d[:name]]
        spec.help = Markdown.parse(render_doc(parts, spec, specs, false))
        if any(part -> part isa Pair && part.first === :api, parts)
            spec.api_doc = render_doc(parts, spec, specs, true)
        end
    end
    return
end
