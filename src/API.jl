# This file is a part of Julia. License is MIT: https://julialang.org/license

module API

using UUIDs
using Printf
import Random
using Dates
import LibGit2
import Logging
import FileWatching

import Base: StaleCacheKey

import ..depots, ..depots1, ..logdir, ..devdir, ..printpkgstyle, .._autoprecompilation_enabled_scoped, ..manifest_rel_path
import ..Operations, ..GitTools, ..Pkg, ..Registry
import ..can_fancyprint, ..pathrepr, ..isurl, ..PREV_ENV_PATH, ..atomic_toml_write, ..safe_realpath
using ..Types, ..TOML
using ..Types: VersionTypes
using Base.BinaryPlatforms
import ..stderr_f, ..stdout_f
using ..Artifacts: artifact_paths
using ..MiniProgressBars
import ..Resolve: ResolverError, ResolverTimeoutError

include("generate.jl")

Base.@kwdef struct PackageInfo
    name::String
    version::Union{Nothing, VersionNumber}
    tree_hash::Union{Nothing, String}
    is_direct_dep::Bool
    is_pinned::Bool
    is_tracking_path::Bool
    is_tracking_repo::Bool
    is_tracking_registry::Bool
    git_revision::Union{Nothing, String}
    git_source::Union{Nothing, String}
    source::String
    dependencies::Dict{String, UUID}
end

function Base.:(==)(a::PackageInfo, b::PackageInfo)
    return a.name == b.name && a.version == b.version && a.tree_hash == b.tree_hash &&
        a.is_direct_dep == b.is_direct_dep &&
        a.is_pinned == b.is_pinned && a.is_tracking_path == b.is_tracking_path &&
        a.is_tracking_repo == b.is_tracking_repo &&
        a.is_tracking_registry == b.is_tracking_registry &&
        a.git_revision == b.git_revision && a.git_source == b.git_source &&
        a.source == b.source && a.dependencies == b.dependencies
end

function package_info(env::EnvCache, pkg::PackageSpec)::PackageInfo
    entry = manifest_info(env.manifest, pkg.uuid)
    if entry === nothing
        pkgerror(
            "expected package $(err_rep(pkg)) to exist in the manifest",
            " (use `resolve` to populate the manifest)"
        )
    end
    return package_info(env, pkg, entry)
end

function package_info(env::EnvCache, pkg::PackageSpec, entry::PackageEntry)::PackageInfo
    git_source = pkg.repo.source === nothing ? nothing :
        isurl(pkg.repo.source::String) ? pkg.repo.source::String :
        safe_realpath(manifest_rel_path(env, pkg.repo.source::String))
    _source_path = Operations.source_path(env.manifest_file, pkg)
    if _source_path === nothing
        @debug "Manifest file $(env.manifest_file) contents:\n$(read(env.manifest_file, String))"
        pkgerror("could not find source path for package $(err_rep(pkg)) based on $(env.manifest_file)")
    end
    info = PackageInfo(
        name = pkg.name,
        version = pkg.version != VersionSpec() ? pkg.version : nothing,
        tree_hash = pkg.tree_hash === nothing ? nothing : string(pkg.tree_hash), # TODO or should it just be a SHA?
        is_direct_dep = pkg.uuid in values(env.project.deps),
        is_pinned = pkg.pinned,
        is_tracking_path = pkg.path !== nothing,
        is_tracking_repo = pkg.repo.rev !== nothing || pkg.repo.source !== nothing,
        is_tracking_registry = Operations.is_tracking_registry(pkg),
        git_revision = pkg.repo.rev,
        git_source = git_source,
        source = _source_path,
        dependencies = copy(entry.deps), #TODO is copy needed?
    )
    return info
end

dependencies() = dependencies(EnvCache())
function dependencies(env::EnvCache)
    pkgs = Operations.load_all_deps_loadable(env)
    return Dict(pkg.uuid::UUID => package_info(env, pkg) for pkg in pkgs)
end
function dependencies(fn::Function, uuid::UUID)
    dep = get(dependencies(), uuid, nothing)
    if dep === nothing
        pkgerror("dependency with UUID `$uuid` does not exist")
    end
    return fn(dep)
end


Base.@kwdef struct ProjectInfo
    name::Union{Nothing, String}
    uuid::Union{Nothing, UUID}
    version::Union{Nothing, VersionNumber}
    ispackage::Bool
    dependencies::Dict{String, UUID}
    sources::Dict{String, Dict{String, String}}
    path::String
end

project() = project(EnvCache())
function project(env::EnvCache)::ProjectInfo
    pkg = env.pkg
    return ProjectInfo(
        name = pkg === nothing ? nothing : pkg.name,
        uuid = pkg === nothing ? nothing : pkg.uuid,
        version = pkg === nothing ? nothing : pkg.version::VersionNumber,
        ispackage = pkg !== nothing,
        dependencies = env.project.deps,
        sources = env.project.sources,
        path = env.project_file
    )
end

function check_package_name(x::AbstractString, mode::Union{Nothing, String, Symbol} = nothing)
    if !Base.isidentifier(x)
        message = sprint() do iostr
            print(iostr, "`$x` is not a valid package name")
            if endswith(lowercase(x), ".jl")
                print(iostr, ". Perhaps you meant `$(chop(x; tail = 3))`")
            end
            if mode !== nothing && any(occursin.(['\\', '/'], x)) # maybe a url or a path
                print(
                    iostr, "\nThe argument appears to be a URL or path, perhaps you meant ",
                    "`Pkg.$mode(url=\"...\")` or `Pkg.$mode(path=\"...\")`."
                )
            end
        end
        pkgerror(message)
    end
    return
end
check_package_name(::Nothing, ::Any) = nothing

function require_not_empty(pkgs, f::Symbol)
    return isempty(pkgs) && pkgerror("$f requires at least one package")
end

function check_readonly(ctx::Context)
    return ctx.env.project.readonly && pkgerror("Cannot modify a readonly environment. The project at $(ctx.env.project_file) is marked as readonly.")
end

# Provide some convenience calls
for f in (:develop, :add, :rm, :up, :pin, :free, :test, :build, :status, :why, :precompile)
    @eval begin
        $f(pkg::Union{AbstractString, PackageSpec}; kwargs...) = $f([pkg]; kwargs...)
        $f(pkgs::Vector{<:AbstractString}; kwargs...) = $f([PackageSpec(pkg) for pkg in pkgs]; kwargs...)
        function $f(pkgs::Vector{PackageSpec}; io::IO = $(f === :status ? :stdout_f : :stderr_f)(), kwargs...)
            $(f != :precompile) && Registry.download_default_registries(io)
            ctx = Context()
            # Save initial environment for undo/redo functionality. Read it fresh from
            # disk, `ctx.env` is mutated in place by the operation.
            if $(f != :precompile) && !saved_initial_snapshot[]
                add_snapshot_to_undo()
                saved_initial_snapshot[] = true
            end
            kwargs = merge((; kwargs...), (:io => io,))
            pkgs = map(copy, pkgs) # don't mutate input
            foreach(handle_package_input!, pkgs)
            ret = $f(ctx, pkgs; kwargs...)
            lazy = get(kwargs, :lazy, false)
            $(f in (:up, :pin, :free, :build)) && !lazy && Pkg._auto_precompile(ctx)
            $(f in (:up, :pin, :free, :rm)) && !lazy && Pkg._auto_gc(ctx)
            return ret
        end
        $f(ctx::Context; kwargs...) = $f(ctx, PackageSpec[]; kwargs...)
        function $f(;
                name::Union{Nothing, AbstractString} = nothing, uuid::Union{Nothing, String, UUID} = nothing,
                version::Union{VersionNumber, String, VersionSpec, Nothing} = nothing,
                url = nothing, rev = nothing, path = nothing, mode = PKGMODE_PROJECT, subdir = nothing, kwargs...
            )
            pkg = PackageSpec(; name, uuid, version, url, rev, path, subdir)
            if $f === status || $f === rm || $f === up
                kwargs = merge((; kwargs...), (:mode => mode,))
            end
            # Handle $f() case
            return if all(isnothing, [name, uuid, version, url, rev, path, subdir])
                $f(PackageSpec[]; kwargs...)
            else
                $f(pkg; kwargs...)
            end
        end
        function $f(pkgs::Vector{<:NamedTuple}; kwargs...)
            return $f([PackageSpec(; pkg...) for pkg in pkgs]; kwargs...)
        end
    end
end

function update_source_if_set(env, pkg)
    project = env.project
    source = get(project.sources, pkg.name, nothing)
    if source !== nothing
        if pkg.repo == GitRepo()
            delete!(project.sources, pkg.name)
        else
            # This should probably not modify the dicts directly...
            if pkg.repo.source !== nothing
                source["url"] = pkg.repo.source
                delete!(source, "path")
            end
            if pkg.repo.rev !== nothing
                source["rev"] = pkg.repo.rev
                delete!(source, "path")
            end
            if pkg.repo.subdir !== nothing
                source["subdir"] = pkg.repo.subdir
            end
            if pkg.path !== nothing
                source["path"] = pkg.path
                delete!(source, "url")
                delete!(source, "rev")
            end
        end
        if pkg.subdir !== nothing
            source["subdir"] = pkg.subdir
        end
        path, repo = get_path_repo(project, env.project_file, env.manifest_file, pkg.name)
        if path !== nothing
            pkg.path = path
        end
        if repo.source !== nothing
            pkg.repo.source = repo.source
        end
        if repo.rev !== nothing
            pkg.repo.rev = repo.rev
        end
        if repo.subdir !== nothing
            pkg.repo.subdir = repo.subdir
        end
    end

    # Packages in manifest should have their paths set to the path in the manifest
    for (path, wproj) in env.workspace
        if wproj.uuid == pkg.uuid
            pkg.path = Types.relative_project_path(env.manifest_file, dirname(path))
            break
        end
    end
    return
end

# Normalize relative paths from user input (pwd-relative) to internal representation (manifest-relative)
# This ensures all relative paths in Pkg are consistently relative to the manifest file
function normalize_package_paths!(ctx::Context, pkgs::Vector{PackageSpec})
    for pkg in pkgs
        if pkg.repo.source !== nothing && !isurl(pkg.repo.source) && !isabspath(pkg.repo.source)
            # User provided a relative path (relative to pwd), convert to manifest-relative
            absolute_path = abspath(pkg.repo.source)
            pkg.repo.source = Types.relative_project_path(ctx.env.manifest_file, absolute_path)
        end
    end
    return
end

function develop(
        ctx::Context, pkgs::Vector{PackageSpec}; shared::Bool = true,
        preserve::PreserveLevel = Operations.default_preserve(), platform::AbstractPlatform = HostPlatform(), kwargs...
    )
    require_not_empty(pkgs, :develop)
    Context!(ctx; kwargs...)
    Operations.ensure_manifest_registries!(ctx)
    check_readonly(ctx)

    for pkg in pkgs
        check_package_name(pkg.name, "develop")
        if pkg.name == "julia" # if julia is passed as a package the solver gets tricked
            pkgerror("`julia` is not a valid package name")
        end
        if pkg.name === nothing && pkg.uuid === nothing && pkg.repo.source === nothing
            pkgerror("name, UUID, URL, or filesystem path specification required when calling `develop`")
        end
        if pkg.repo.rev !== nothing
            pkgerror("rev argument not supported by `develop`; consider using `add` instead")
        end
        if pkg.version != VersionSpec()
            pkgerror(
                "version specification invalid when calling `develop`:",
                " `$(pkg.version)` specified for package $(err_rep(pkg))"
            )
        end
        # not strictly necessary to check these fields early, but it is more efficient
        if pkg.name !== nothing && (length(findall(x -> x.name == pkg.name, pkgs)) > 1)
            pkgerror("it is invalid to specify multiple packages with the same name: $(err_rep(pkg))")
        end
        if pkg.uuid !== nothing && (length(findall(x -> x.uuid == pkg.uuid, pkgs)) > 1)
            pkgerror("it is invalid to specify multiple packages with the same UUID: $(err_rep(pkg))")
        end
    end

    normalize_package_paths!(ctx, pkgs)

    new_git = handle_repos_develop!(ctx, pkgs, shared)

    Operations.update_registries(ctx; force = false, update_cooldown = Day(1))

    for pkg in pkgs
        if Types.collides_with_project(ctx.env, pkg)
            pkgerror("package $(err_rep(pkg)) has the same name or UUID as the active project")
        end
        if length(findall(x -> x.uuid == pkg.uuid, pkgs)) > 1
            pkgerror("it is invalid to specify multiple packages with the same UUID: $(err_rep(pkg))")
        end
        update_source_if_set(ctx.env, pkg)
    end

    Operations.develop(ctx, pkgs, new_git; preserve = preserve, platform = platform)
    return
end

# `add --from`: resolve a reference to another environment (`@name`, a project file, or
# a directory containing one) to its project file.
function project_ref_file(ref::String)
    if startswith(ref, '@')
        # Not `Base.load_path_expand`, which creates a missing named environment.
        name = ref[2:end]
        path = nothing
        for depot in Pkg.depots()
            candidate = joinpath(Pkg.envdir(depot), name)
            if isdir(candidate) && basename(abspath(candidate)) == name
                path = candidate
                break
            end
        end
        path === nothing && pkgerror("shared environment `$ref` does not exist")
    else
        path = abspath(expanduser(ref))
    end
    if isdir(path)
        project_file = projectfile_path(path; strict = true)
        project_file === nothing && pkgerror(
            "could not find project file (Project.toml or JuliaProject.toml) in $(pathrepr(path))"
        )
        return project_file
    elseif isfile(path)
        return path
    else
        pkgerror("environment `$ref` does not exist at $(pathrepr(path))")
    end
end

# Expand references to other environments into `PackageSpec`s for their direct
# dependencies, skipping any package already in `pkgs`. Packages tracked by a git
# repository keep their source, packages tracked by path are skipped since `add`
# cannot reproduce a `develop`.
function project_deps_specs(ctx::Context, refs::Vector{String}, pkgs::Vector{PackageSpec})
    pkgs = copy(pkgs)
    first_new = length(pkgs) + 1
    for ref in refs
        project_file = project_ref_file(ref)
        if isfile(ctx.env.project_file) && Base.samefile(project_file, ctx.env.project_file)
            pkgerror("cannot add the dependencies of the active project $(pathrepr(project_file)) to itself")
        end
        project = read_project(project_file)
        env_dir = dirname(project_file)
        manifest_file = project.manifest !== nothing ?
            (isabspath(project.manifest) ? project.manifest : abspath(env_dir, project.manifest)) :
            manifestfile_path(env_dir; strict = true)
        manifest = manifest_file === nothing ? Manifest() : read_manifest(manifest_file)
        manifest_dir = manifest_file === nothing ? env_dir : dirname(manifest_file)
        isempty(project.deps) && @warn "The environment at $(pathrepr(project_file)) has no dependencies"
        for (name, uuid) in project.deps
            any(pkg -> pkg.uuid == uuid || pkg.name == name, pkgs) && continue
            pkg = PackageSpec(; name, uuid)
            entry = manifest_info(manifest, uuid)
            source_entry = get(project.sources, name, nothing)
            if entry !== nothing && entry.path !== nothing
                @warn "Skipping $name which is tracked by path at $(pathrepr(abspath(manifest_dir, entry.path))) in $(pathrepr(project_file)), use `develop` to add it"
                continue
            elseif entry !== nothing && entry.repo.source !== nothing
                pkg.repo = GitRepo(source = entry.repo.source, rev = entry.repo.rev, subdir = entry.repo.subdir)
                base_dir = manifest_dir
            elseif source_entry !== nothing && haskey(source_entry, "path")
                @warn "Skipping $name which is tracked by path at $(pathrepr(abspath(env_dir, source_entry["path"]))) in $(pathrepr(project_file)), use `develop` to add it"
                continue
            elseif source_entry !== nothing
                pkg.repo = GitRepo(
                    source = get(source_entry, "url", nothing),
                    rev = get(source_entry, "rev", nothing),
                    subdir = get(source_entry, "subdir", nothing),
                )
                base_dir = env_dir
            end
            if pkg.repo.source !== nothing && !isurl(pkg.repo.source) && !isabspath(pkg.repo.source)
                pkg.repo.source = abspath(base_dir, pkg.repo.source)
            end
            push!(pkgs, pkg)
        end
    end
    length(pkgs) < first_new && pkgerror("no dependencies to add")
    return pkgs
end

function add(
        ctx::Context, pkgs::Vector{PackageSpec}; preserve::PreserveLevel = Operations.default_preserve(),
        platform::AbstractPlatform = HostPlatform(), target::Symbol = :deps, allow_autoprecomp::Bool = true,
        prefer_loaded_versions::Bool = Pkg.in_repl_mode(), lazy::Bool = false,
        from::Union{Nothing, AbstractString, AbstractVector{<:AbstractString}} = nothing, kwargs...
    )
    from === nothing && require_not_empty(pkgs, :add)
    Context!(ctx; kwargs...)
    Operations.ensure_manifest_registries!(ctx)
    check_readonly(ctx)
    if from !== nothing
        refs = from isa AbstractString ? [String(from)] : String[String(x) for x in from]
        pkgs = project_deps_specs(ctx, refs, pkgs)
    end

    for pkg in pkgs
        check_package_name(pkg.name, "add")
        if pkg.name == "julia" # if julia is passed as a package the solver gets tricked
            pkgerror("`julia` is not a valid package name")
        end
        if pkg.name === nothing && pkg.uuid === nothing && pkg.repo.source === nothing
            pkgerror("name, UUID, URL, or filesystem path specification required when calling `add`")
        end
        if pkg.repo.source !== nothing || pkg.repo.rev !== nothing
            if pkg.version != VersionSpec()
                pkgerror(
                    "version specification invalid when tracking a repository:",
                    " `$(pkg.version)` specified for package $(err_rep(pkg))"
                )
            end
        end
        # not strictly necessary to check these fields early, but it is more efficient
        if pkg.name !== nothing && (length(findall(x -> x.name == pkg.name, pkgs)) > 1)
            pkgerror("it is invalid to specify multiple packages with the same name: $(err_rep(pkg))")
        end
        if pkg.uuid !== nothing && (length(findall(x -> x.uuid == pkg.uuid, pkgs)) > 1)
            pkgerror("it is invalid to specify multiple packages with the same UUID: $(err_rep(pkg))")
        end
    end

    normalize_package_paths!(ctx, pkgs)

    repo_pkgs = PackageSpec[pkg for pkg in pkgs if (pkg.repo.source !== nothing || pkg.repo.rev !== nothing)]
    new_git = handle_repos_add!(ctx, repo_pkgs)
    # repo + unpinned -> name, uuid, repo.rev, repo.source, tree_hash
    # repo + pinned -> name, uuid, tree_hash

    try
        Operations.update_registries(ctx; force = false, update_cooldown = Day(1))

        project_deps_resolve!(ctx.env, pkgs)
        registry_resolve!(ctx.registries, pkgs)
        stdlib_resolve!(pkgs)
        ensure_resolved(ctx, ctx.env.manifest, pkgs, registry = true)

        for pkg in pkgs
            if Types.collides_with_project(ctx.env, pkg)
                pkgerror("package $(err_rep(pkg)) has same name or UUID as the active project")
            end
            if length(findall(x -> x.uuid == pkg.uuid, pkgs)) > 1
                pkgerror("it is invalid to specify multiple packages with the same UUID: $(err_rep(pkg))")
            end
            update_source_if_set(ctx.env, pkg)
        end

        Operations.add(ctx, pkgs, new_git; allow_autoprecomp, preserve, platform, target, prefer_loaded_versions, lazy)
    catch
        remove_unused_checkouts(ctx, repo_pkgs, new_git)
        rethrow()
    end
    return
end

# Remove the checkouts made by a failed `add` that the environment does not use: a later
# `add` would find them installed and skip building them (#1236)
function remove_unused_checkouts(ctx::Context, repo_pkgs::Vector{PackageSpec}, new_git::Set{UUID})
    isempty(new_git) && return
    try
        manifest = isfile(ctx.env.manifest_file) ? Types.read_manifest(ctx.env.manifest_file) : nothing
        for pkg in repo_pkgs
            pkg.uuid in new_git || continue
            entry = manifest === nothing ? nothing : manifest_info(manifest, pkg.uuid)
            entry !== nothing && entry.tree_hash == pkg.tree_hash && continue
            path = Operations.source_path(ctx.env.project_file, pkg, ctx.julia_version)
            path === nothing && continue
            Base.Filesystem.prepare_for_deletion(path)
            Base.rm(path; recursive = true, force = true)
        end
    catch err
        # don't hide the error of the failed `add`
        @debug "Failed to remove new checkouts" exception = err
    end
    return
end

function rm(ctx::Context, pkgs::Vector{PackageSpec}; mode = PKGMODE_PROJECT, all_pkgs::Bool = false, kwargs...)
    Context!(ctx; kwargs...)
    Operations.ensure_manifest_registries!(ctx)
    check_readonly(ctx)
    if all_pkgs
        !isempty(pkgs) && pkgerror("cannot specify packages when operating on all packages")
        append_all_pkgs!(pkgs, ctx, mode)
    else
        require_not_empty(pkgs, :rm)
    end

    for pkg in pkgs
        if pkg.name === nothing && pkg.uuid === nothing
            pkgerror("name or UUID specification required when calling `rm`")
        end
        if !(
                pkg.version == VersionSpec() && pkg.pinned == false &&
                    pkg.tree_hash === nothing && pkg.repo.source === nothing &&
                    pkg.repo.rev === nothing && pkg.path === nothing
            )
            pkgerror("packages may only be specified by name or UUID when calling `rm`")
        end
    end

    mode == PKGMODE_PROJECT && project_deps_resolve!(ctx.env, pkgs)
    mode == PKGMODE_MANIFEST && manifest_resolve!(ctx.env.manifest, pkgs)
    manifest_only_hint = "\nTo remove a package that is only in the manifest, and the packages that require it, \
        use `pkg> rm --manifest <name>` or `Pkg.rm(<name>; mode = PKGMODE_MANIFEST)`."
    ensure_resolved(ctx, ctx.env.manifest, pkgs; manifest_only_hint)

    Operations.rm(ctx, pkgs; mode)

    return
end


function append_all_pkgs!(pkgs, ctx, mode; workspace::Bool = false)
    if mode == PKGMODE_PROJECT || mode == PKGMODE_COMBINED
        for (name::String, uuid::UUID) in ctx.env.project.deps
            path, repo = get_path_repo(ctx.env.project, ctx.env.project_file, ctx.env.manifest_file, name)
            push!(pkgs, PackageSpec(name = name, uuid = uuid, path = path, repo = repo))
        end
        if workspace
            uuid_to_idx = Dict{UUID, Int}()
            for (i, pkg) in pairs(pkgs)
                isnothing(pkg.uuid) || get!(uuid_to_idx, pkg.uuid, i)
            end
            for (project_file, project) in ctx.env.workspace
                for (name::String, uuid::UUID) in project.deps
                    path, repo = get_path_repo(project, project_file, ctx.env.manifest_file, name)
                    existing = get(uuid_to_idx, uuid, nothing)
                    if existing !== nothing
                        Operations.merge_pkg_source!(pkgs[existing], path, repo)
                        continue
                    end
                    push!(pkgs, PackageSpec(name = name, uuid = uuid, path = path, repo = repo))
                    uuid_to_idx[uuid] = length(pkgs)
                end
            end
        end
    end
    if mode == PKGMODE_MANIFEST || mode == PKGMODE_COMBINED
        for (uuid, entry) in ctx.env.manifest
            path, repo = get_path_repo(ctx.env.project, ctx.env.project_file, ctx.env.manifest_file, entry.name)
            push!(pkgs, PackageSpec(name = entry.name, uuid = uuid, path = path, repo = repo))
        end
    end
    return
end

function up(
        ctx::Context, pkgs::Vector{PackageSpec};
        level::UpgradeLevel = UPLEVEL_MAJOR, mode::PackageMode = PKGMODE_PROJECT,
        preserve::Union{Nothing, PreserveLevel} = isempty(pkgs) ? nothing : PRESERVE_ALL,
        update_registry::Bool = true,
        skip_writing_project::Bool = false,
        workspace::Bool = false,
        lazy::Bool = false,
        kwargs...
    )
    Context!(ctx; kwargs...)
    check_readonly(ctx)
    if Operations.is_fully_pinned(ctx)
        printpkgstyle(ctx.io, :Update, "All dependencies are pinned - nothing to update.", color = Base.info_color())
        return
    end
    if update_registry
        Operations.ensure_manifest_registries!(ctx)
        Registry.download_default_registries(ctx.io)
        Operations.update_registries(ctx; force = true)
    end
    Operations.prune_manifest(ctx.env)
    if isempty(pkgs)
        append_all_pkgs!(pkgs, ctx, mode; workspace)
    else
        mode == PKGMODE_PROJECT && project_deps_resolve!(ctx.env, pkgs)
        mode == PKGMODE_MANIFEST && manifest_resolve!(ctx.env.manifest, pkgs)
        project_deps_resolve!(ctx.env, pkgs)
        manifest_resolve!(ctx.env.manifest, pkgs)
        ensure_resolved(ctx, ctx.env.manifest, pkgs)
    end
    for pkg in pkgs
        update_source_if_set(ctx.env, pkg)
    end
    Operations.up(ctx, pkgs, level; skip_writing_project, preserve, lazy)
    return
end

function resolve(; io::IO = stderr_f(), kwargs...)
    # Save initial environment for undo/redo functionality, see the convenience calls above
    if !saved_initial_snapshot[]
        add_snapshot_to_undo()
        saved_initial_snapshot[] = true
    end
    return resolve(Context(; io); kwargs...)
end
function resolve(ctx::Context; skip_writing_project::Bool = false, kwargs...)
    up(ctx; level = UPLEVEL_FIXED, mode = PKGMODE_MANIFEST, update_registry = false, skip_writing_project, kwargs...)
    return nothing
end

function pin(ctx::Context, pkgs::Vector{PackageSpec}; all_pkgs::Bool = false, workspace::Bool = false, kwargs...)
    Context!(ctx; kwargs...)
    Operations.ensure_manifest_registries!(ctx)
    check_readonly(ctx)
    if all_pkgs
        !isempty(pkgs) && pkgerror("cannot specify packages when operating on all packages")
        append_all_pkgs!(pkgs, ctx, PKGMODE_MANIFEST; workspace)
    else
        require_not_empty(pkgs, :pin)
    end

    for pkg in pkgs
        if pkg.name === nothing && pkg.uuid === nothing
            pkgerror("name or UUID specification required when calling `pin`")
        end
        if pkg.repo.source !== nothing
            pkgerror(
                "repository specification invalid when calling `pin`:",
                " `$(pkg.repo.source)` specified for package $(err_rep(pkg))"
            )
        end
        if pkg.repo.rev !== nothing
            pkgerror(
                "git revision specification invalid when calling `pin`:",
                " `$(pkg.repo.rev)` specified for package $(err_rep(pkg))"
            )
        end
        version = pkg.version
        if version isa VersionSpec
            if version.ranges[1].lower != version.ranges[1].upper # TODO test this
                pkgerror("pinning a package requires a single version, not a versionrange")
            end
        end
        update_source_if_set(ctx.env, pkg)
    end

    project_deps_resolve!(ctx.env, pkgs)
    ensure_resolved(ctx, ctx.env.manifest, pkgs)
    Operations.pin(ctx, pkgs)
    return
end

function free(ctx::Context, pkgs::Vector{PackageSpec}; all_pkgs::Bool = false, workspace::Bool = false, kwargs...)
    Context!(ctx; kwargs...)
    Operations.ensure_manifest_registries!(ctx)
    check_readonly(ctx)
    if all_pkgs
        !isempty(pkgs) && pkgerror("cannot specify packages when operating on all packages")
        append_all_pkgs!(pkgs, ctx, PKGMODE_MANIFEST; workspace)
        # the projects themselves cannot be freed
        workspace_uuids = Set(p.uuid for p in values(ctx.env.workspace))
        filter!(pkg -> !(Types.is_project_uuid(ctx.env, pkg.uuid) || pkg.uuid in workspace_uuids), pkgs)
        # the path or repo filled in from [sources] is what gets freed, so only keep name and uuid
        map!(pkg -> PackageSpec(name = pkg.name, uuid = pkg.uuid), pkgs, pkgs)
    else
        require_not_empty(pkgs, :free)
    end

    for pkg in pkgs
        if pkg.name === nothing && pkg.uuid === nothing
            pkgerror("name or UUID specification required when calling `free`")
        end
        if !(
                pkg.version == VersionSpec() && pkg.pinned == false &&
                    pkg.tree_hash === nothing && pkg.repo.source === nothing &&
                    pkg.repo.rev === nothing && pkg.path === nothing
            )
            pkgerror("packages may only be specified by name or UUID when calling `free`")
        end
    end

    manifest_resolve!(ctx.env.manifest, pkgs)
    ensure_resolved(ctx, ctx.env.manifest, pkgs)

    # Freeing a package that tracks a path or repo moves it to a registered version, which
    # may only be in a newer registry, so update it like `add` and `develop` do (#3546)
    if any(pkgs) do pkg
            entry = manifest_info(ctx.env.manifest, pkg.uuid)
            entry !== nothing && !entry.pinned && (entry.path !== nothing || entry.repo.source !== nothing)
        end
        Operations.update_registries(ctx; force = false, update_cooldown = Day(1))
    end

    Operations.free(ctx, pkgs; err_if_free = !all_pkgs)
    return
end

function test(
        ctx::Context, pkgs::Vector{PackageSpec};
        coverage = false, test_fn = nothing,
        julia_args::Union{Cmd, AbstractVector{<:AbstractString}} = ``,
        test_args::Union{Cmd, AbstractVector{<:AbstractString}} = ``,
        force_latest_compatible_version::Bool = false,
        allow_earlier_backwards_compatible_versions::Bool = true,
        allow_reresolve::Bool = true,
        kwargs...
    )
    julia_args = Cmd(julia_args)
    test_args = Cmd(test_args)
    Context!(ctx; kwargs...)
    Operations.ensure_manifest_registries!(ctx)

    if isempty(pkgs)
        ctx.env.pkg === nothing && pkgerror("The Project.toml of the package being tested must have a name and a UUID entry") #TODO Allow this?
        push!(pkgs, ctx.env.pkg)
    else
        project_resolve!(ctx.env, pkgs)
        project_deps_resolve!(ctx.env, pkgs)
        manifest_resolve!(ctx.env.manifest, pkgs)
        ensure_resolved(ctx, ctx.env.manifest, pkgs)
    end
    Operations.test(
        ctx,
        pkgs;
        coverage,
        test_fn,
        julia_args,
        test_args,
        force_latest_compatible_version,
        allow_earlier_backwards_compatible_versions,
        allow_reresolve,
    )
    return
end

is_manifest_current(ctx::Context) = Operations.is_manifest_current(ctx.env)
function is_manifest_current(path::AbstractString)
    project_file = projectfile_path(path, strict = true)
    if project_file === nothing
        pkgerror("could not find project file at `$path`")
    end
    env = EnvCache(project_file)
    return Operations.is_manifest_current(env)
end

const UsageDict = Dict{String, DateTime}
const UsageByDepotDict = Dict{String, UsageDict}

# Share path collection across usage logs without nested generator types.
@noinline function unique_usage_paths(usage_by_depot::UsageByDepotDict)
    paths = String[]
    seen = Set{String}()
    for usage in values(usage_by_depot), path in keys(usage)
        path in seen && continue
        push!(seen, path)
        push!(paths, path)
    end
    return paths
end

# What `gc` deletes: the paths that are unreachable from any manifest, `Artifacts.toml` or
# scratch space parent that is still in use, and the cache files that can never load again.
struct GCPlan
    active_manifests::Set{String}
    active_artifact_tomls::Set{String}
    active_spaces::Set{String}
    packages::Vector{String}
    repos::Vector{String}
    artifacts::Vector{String}
    spaces::Vector{String}
    caches::Vector{String}
    # the Julia builds that the cache files that stay were compiled with
    live_builds::Set{UInt128}
end

"""
    gc_plan(gc_depots; condense_usage, builds) -> GCPlan

Work out what `gc` would delete from the depots `gc_depots` without deleting anything.
With `condense_usage`, the usage logs are rewritten with only their still existing entries.
`builds` (see `CompiledCaches.julia_builds`) gets the builds found to be superseded added.
"""
function gc_plan(
        gc_depots::Vector{String}; condense_usage::Bool,
        builds::Dict{UInt128, Pkg.CompiledCaches.BuildStatus} = Pkg.CompiledCaches.julia_builds(depots()),
    )
    # First, we load in our `manifest_usage.toml` files which will tell us when our
    # "index files" (`Manifest.toml`, `Artifacts.toml`) were last used.  We will combine
    # this knowledge across depots, condensing it all down to a single entry per extant
    # index file, to manage index file growth with would otherwise continue unbounded. We
    # keep the lists of index files separated by depot so that we can write back condensed
    # versions that are only ever subsets of what we read out of them in the first place.

    # Collect last known usage dates of manifest and artifacts toml files, split by depot
    manifest_usage_by_depot = UsageByDepotDict()
    artifact_usage_by_depot = UsageByDepotDict()

    # Collect both last known usage dates, as well as parent projects for each scratch space
    scratch_usage_by_depot = UsageByDepotDict()
    scratch_parents_by_depot = Dict{String, Dict{String, Set{String}}}()

    # Load manifest files from all depots
    for depot in gc_depots
        # When a manifest/artifact.toml is installed/used, we log it within the
        # `manifest_usage.toml` files within `write_env_usage()` and `bind_artifact!()`
        function reduce_usage!(f::Function, usage_filepath)
            if !isfile(usage_filepath)
                return
            end

            for (filename, infos) in parse_toml(usage_filepath)
                for info in infos::Vector{Any}
                    f(filename, info::Dict{String, Any})
                end
            end
            return
        end

        # Extract usage data from this depot, (taking only the latest state for each
        # tracked manifest/artifact.toml), then merge the usage values from each file
        # into the overall list across depots to create a single, coherent view across
        # all depots.
        usage = UsageDict()
        let usage = usage
            reduce_usage!(joinpath(logdir(depot), "manifest_usage.toml")) do filename, info
                # For Manifest usage, store only the last DateTime for each filename found
                usage[filename] = max(get(usage, filename, DateTime(0)), DateTime(info["time"])::DateTime)
            end
        end
        manifest_usage_by_depot[depot] = usage

        usage = UsageDict()
        let usage = usage
            reduce_usage!(joinpath(logdir(depot), "artifact_usage.toml")) do filename, info
                # For Artifact usage, store only the last DateTime for each filename found
                usage[filename] = max(get(usage, filename, DateTime(0)), DateTime(info["time"])::DateTime)
            end
        end
        artifact_usage_by_depot[depot] = usage

        # track last-used
        usage = UsageDict()
        parents = Dict{String, Set{String}}()
        let usage = usage
            reduce_usage!(joinpath(logdir(depot), "scratch_usage.toml")) do filename, info
                # For Artifact usage, store only the last DateTime for each filename found
                usage[filename] = max(get(usage, filename, DateTime(0)), DateTime(info["time"])::DateTime)
                if !haskey(parents, filename)
                    parents[filename] = Set{String}()
                end
                for parent in info["parent_projects"]
                    push!(parents[filename], parent)
                end
            end
        end
        scratch_usage_by_depot[depot] = usage
        scratch_parents_by_depot[depot] = parents
    end

    # Next, figure out which files are still existent
    all_manifest_tomls = unique_usage_paths(manifest_usage_by_depot)
    all_artifact_tomls = unique_usage_paths(artifact_usage_by_depot)
    all_scratch_dirs = unique_usage_paths(scratch_usage_by_depot)
    all_scratch_parents = Set{String}()
    for (depot, parents) in scratch_parents_by_depot
        for parent in values(parents)
            union!(all_scratch_parents, parent)
        end
    end

    all_manifest_tomls = Set(filter(Pkg.isfile_nothrow, all_manifest_tomls))
    all_artifact_tomls = Set(filter(Pkg.isfile_nothrow, all_artifact_tomls))
    all_scratch_dirs = Set(filter(Pkg.isdir_nothrow, all_scratch_dirs))
    all_scratch_parents = Set(filter(Pkg.isfile_nothrow, all_scratch_parents))

    # Forget the parents of scratch spaces that no longer exist. This decides what is marked
    # below, so it is done whether or not the usage logs are condensed.
    let all_scratch_parents = all_scratch_parents
        for parents in values(scratch_parents_by_depot), ps in values(parents)
            filter!(p -> p in all_scratch_parents, ps)
        end
    end

    if condense_usage
        # Immediately write these back as condensed toml files
        function write_condensed_toml(f::Function, usage_by_depot, fname)
            for (depot, usage) in usage_by_depot
                # Run through user-provided filter/condenser
                usage = f(depot, usage)

                # Write out the TOML file for this depot
                usage_path = joinpath(logdir(depot), fname)
                if !(isempty(usage)::Bool) || isfile(usage_path)
                    let usage = usage
                        atomic_toml_write(usage_path, usage, sorted = true)
                    end
                end
            end
            return
        end

        # Write condensed Manifest usage
        let all_manifest_tomls = all_manifest_tomls
            write_condensed_toml(manifest_usage_by_depot, "manifest_usage.toml") do depot, usage
                # Keep only manifest usage markers that are still existent
                let usage = usage
                    filter!(((k, v),) -> k in all_manifest_tomls, usage)

                    # Expand it back into a dict-of-dicts
                    return Dict(k => [Dict("time" => v)] for (k, v) in usage)
                end
            end
        end

        # Write condensed Artifact usage
        let all_artifact_tomls = all_artifact_tomls
            write_condensed_toml(artifact_usage_by_depot, "artifact_usage.toml") do depot, usage
                let usage = usage
                    filter!(((k, v),) -> k in all_artifact_tomls, usage)
                    return Dict(k => [Dict("time" => v)] for (k, v) in usage)
                end
            end
        end

        # Write condensed scratch space usage
        let all_scratch_parents = all_scratch_parents, all_scratch_dirs = all_scratch_dirs
            write_condensed_toml(scratch_usage_by_depot, "scratch_usage.toml") do depot, usage
                # Keep only scratch directories that still exist
                filter!(((k, v),) -> k in all_scratch_dirs, usage)

                # Expand it back into a dict-of-dicts
                expanded_usage = Dict{String, Vector{Dict}}()
                for (k, v) in usage
                    # Drop scratch spaces whose parents are all non-existent
                    parents = scratch_parents_by_depot[depot][k]
                    if isempty(parents)
                        continue
                    end

                    expanded_usage[k] = [
                        Dict(
                            "time" => v,
                            "parent_projects" => collect(parents),
                        ),
                    ]
                end
                return expanded_usage
            end
        end
    end

    # Each manifest is read once, for both its packages and its repos
    manifests = Dict{String, Union{Manifest, Nothing}}()
    function load_manifest(path)
        return get!(manifests, path) do
            try
                read_manifest(path)
            catch e
                @warn "Reading manifest file at $path failed with error" exception = e
                nothing
            end
        end
    end

    function process_manifest_pkgs(path)
        manifest = load_manifest(path)
        manifest === nothing && return nothing

        # Collect the locations of every package referred to in this manifest
        pkg_dir(uuid, entry) = Operations.find_installed(entry.name, uuid, entry.tree_hash)
        return [pkg_dir(u, e) for (u, e) in manifest if e.tree_hash !== nothing]
    end

    function process_manifest_repos(path)
        manifest = load_manifest(path)
        manifest === nothing && return nothing

        # Collect the locations of every repo referred to in this manifest
        return [
            Types.add_repo_cache_path(
                    isurl(e.repo.source) ? e.repo.source :
                    safe_realpath(
                        isabspath(e.repo.source) ? e.repo.source :
                        normpath(joinpath(dirname(path), e.repo.source))
                    )
                ) for (u, e) in manifest if e.repo.source !== nothing
        ]
    end

    function process_artifacts_toml(path, pkgs_to_delete)
        # Not only do we need to check if this file doesn't exist, we also need to check
        # to see if it this artifact is contained within a package that is going to go
        # away.  This places an implicit ordering between marking packages and marking
        # artifacts; the package marking must be done first so that we can ensure that
        # all artifacts that are solely bound within such packages also get reaped.
        if any(startswith(path, package_dir) for package_dir in pkgs_to_delete)
            return nothing
        end

        artifact_dict = try
            parse_toml(path)
        catch e
            @warn "Reading artifacts file at $path failed with error" exception = e
            return nothing
        end

        artifact_path_list = String[]
        getpaths(meta::Dict{String, Any}) = artifact_paths(SHA1(hex2bytes(meta["git-tree-sha1"]::String)))
        for entry in values(artifact_dict)
            if entry isa Vector
                for platform_meta in entry
                    append!(artifact_path_list, getpaths(platform_meta::Dict{String, Any}))
                end
            else
                append!(artifact_path_list, getpaths(entry::Dict{String, Any}))
            end
        end
        return artifact_path_list
    end

    function process_scratchspace(path, pkgs_to_delete)
        # Find all parents of this path
        parents = String[]

        # It is slightly awkward that we need to reach out to our `*_by_depot`
        # datastructures here; that's because unlike Artifacts and Manifests we're not
        # parsing a TOML file to find paths within it here, we're actually doing the
        # inverse, finding files that point to this directory.
        for (depot, parent_map) in scratch_parents_by_depot
            if haskey(parent_map, path)
                append!(parents, parent_map[path])
            end
        end

        # Look to see if all parents are packages that will be removed, if so, filter
        # this scratchspace out by returning `nothing`
        if all(any(startswith(p, dir) for dir in pkgs_to_delete) for p in parents)
            return nothing
        end
        return [path]
    end

    # Mark packages/artifacts as active by calling the appropriate function on each index
    # file; returns the index files that are still alive and the paths they mark.
    function mark(process_func::Function, index_files)
        marked_paths = Set{String}()
        active_index_files = Set{String}()
        for index_file in index_files
            paths = process_func(index_file)
            if paths !== nothing
                push!(active_index_files, index_file)
                union!(marked_paths, paths)
            end
        end
        return active_index_files, marked_paths
    end

    active_manifests, packages_to_keep = mark(process_manifest_pkgs, all_manifest_tomls)
    active_artifact_tomls, artifacts_to_keep = mark(x -> process_artifacts_toml(x, String[]), all_artifact_tomls)
    _, repos_to_keep = mark(process_manifest_repos, all_manifest_tomls)
    active_spaces, spaces_to_keep = mark(x -> process_scratchspace(x, String[]), all_scratch_dirs)

    # Collect all unreachable paths (packages, artifacts and repos that are not reachable).
    packages_to_delete = String[]
    artifacts_to_delete = String[]
    repos_to_delete = String[]
    spaces_to_delete = String[]

    for depot in gc_depots

        packagedir = abspath(depot, "packages")
        if isdir(packagedir)
            for name in readdir(packagedir)
                !isdir(joinpath(packagedir, name)) && continue

                for slug in readdir(joinpath(packagedir, name))
                    pkg_dir = joinpath(packagedir, name, slug)
                    !isdir(pkg_dir) && continue

                    if !(pkg_dir in packages_to_keep)
                        push!(packages_to_delete, pkg_dir)
                    end
                end
            end
        end

        reposdir = abspath(depot, "clones")
        if isdir(reposdir)
            for repo in readdir(reposdir)
                repo_dir = joinpath(reposdir, repo)
                !isdir(repo_dir) && continue
                if !(repo_dir in repos_to_keep)
                    push!(repos_to_delete, repo_dir)
                end
            end
        end

        artifactsdir = abspath(depot, "artifacts")
        if isdir(artifactsdir)
            for hash in readdir(artifactsdir)
                artifact_path = joinpath(artifactsdir, hash)
                !isdir(artifact_path) && continue

                if !(artifact_path in artifacts_to_keep)
                    push!(artifacts_to_delete, artifact_path)
                end
            end
        end

        scratchdir = abspath(depot, "scratchspaces")
        if isdir(scratchdir)
            for uuid in readdir(scratchdir)
                uuid_dir = joinpath(scratchdir, uuid)
                !isdir(uuid_dir) && continue
                for space in readdir(uuid_dir)
                    space_dir_or_file = joinpath(uuid_dir, space)
                    if isdir(space_dir_or_file)
                        if !(space_dir_or_file in spaces_to_keep)
                            push!(spaces_to_delete, space_dir_or_file)
                        end
                    elseif uuid == Operations.PkgUUID && isfile(space_dir_or_file)
                        # special cleanup for the precompile cache files that Pkg saves
                        if any(prefix -> startswith(basename(space_dir_or_file), prefix), ("suspend_cache_", "pending_cache_"))
                            if mtime(space_dir_or_file) < (time() - (24 * 60 * 60))
                                push!(spaces_to_delete, space_dir_or_file)
                            end
                        end
                    end
                end
            end
        end

    end

    # The precompilation cache files that can never be loaded again: those whose source
    # is in a package version deleted above (or already gone) and, in turn, those compiled
    # against them.
    live_builds = Set{UInt128}()
    caches_to_delete = Pkg.CompiledCaches.dead_cachefiles(depots(), gc_depots; removed = packages_to_delete, builds, live_builds)

    return GCPlan(
        active_manifests, active_artifact_tomls, active_spaces,
        packages_to_delete, repos_to_delete, artifacts_to_delete, spaces_to_delete, caches_to_delete,
        live_builds,
    )
end

"""
    gc(ctx::Context=Context(); verbose=false, force=false, kwargs...)

Garbage-collect package and artifact installations by sweeping over all known
`Manifest.toml` and `Artifacts.toml` files, noting those that have been deleted, and then
finding artifacts and packages that are thereafter not used by any other projects.
Unused packages, artifacts, repos, and scratch spaces are immediately deleted.

Precompilation cache files (in `compiled/`, for any Julia version) that can never be
loaded again are deleted too: those whose package source is gone, as for the package
versions deleted by `gc`, and those compiled against a dependency whose cache file is
gone. Like for packages, this goes by the depots on the depot path when `gc` runs: a cache
file only found in a depot that is not on it counts as gone.

So are the cache files of Julia builds that are gone. Julia records each build it uses in
`logs/julia_usage.toml`, with the system image it started with, and once that image has
been removed or replaced (as when Julia was uninstalled or updated) the caches of the build
are deleted. The caches of a build that was never recorded are kept when a Julia of its
release is installed with juliaup or runs an installed app, and are otherwise deleted
when it is evidently superseded: it has compiled nothing for two weeks, while since then a
newer build of the same minor version (for a prerelease), or of a newer patch release of it
(for a release), has.

Garbage collection is only applied to the "user depot", e.g. the first entry in the
depot path. If you want to run `gc` on all depots set `force=true` (this might require
admin privileges depending on the setup).

Use verbose mode (`verbose=true`) for detailed output.
"""
function gc(ctx::Context = Context(); collect_delay::Union{Period, Nothing} = nothing, verbose = false, force = false, kwargs...)
    Context!(ctx; kwargs...)
    if collect_delay !== nothing
        @warn "The `collect_delay` parameter is no longer used. Packages are now deleted immediately when they become unreachable."
    end
    env = ctx.env

    # Only look at user-depot unless force=true
    gc_depots = force ? depots() : [depots1()]

    builds = Pkg.CompiledCaches.julia_builds(depots())
    plan = gc_plan(gc_depots; condense_usage = true, builds)
    for (files, file_str) in (
            (plan.active_manifests, "manifest files"),
            (plan.active_artifact_tomls, "artifact files"),
            (plan.active_spaces, "scratchspaces"),
        )
        printpkgstyle(ctx.io, :Active, "$(file_str): $(length(files)) found")
        if verbose
            foreach(f -> println(ctx.io, "        $(pathrepr(f))"), files)
        end
    end
    packages_to_delete = plan.packages
    repos_to_delete = plan.repos
    artifacts_to_delete = plan.artifacts
    spaces_to_delete = plan.spaces
    caches_to_delete = plan.caches

    function recursive_dir_size(path)
        size = 0
        try
            for (root, dirs, files) in walkdir(path)
                for file in files
                    path = joinpath(root, file)
                    try
                        size += lstat(path).size
                    catch ex
                        @error("Failed to calculate size of $path", exception = ex)
                    end
                end
            end
        catch ex
            @error("Failed to calculate size of $path", exception = ex)
        end
        return size
    end

    # Delete paths for unreachable package versions and artifacts, and computing size saved
    function delete_path(path)
        path_size = if isfile(path)
            try
                lstat(path).size
            catch ex
                @error("Failed to calculate size of $path", exception = ex)
                0
            end
        else
            recursive_dir_size(path)
        end
        try
            Base.Filesystem.prepare_for_deletion(path)
            Base.rm(path; recursive = true, force = true)
        catch e
            @warn("Failed to delete $path", exception = e)
            return 0
        end
        if verbose
            printpkgstyle(
                ctx.io, :Deleted, pathrepr(path) * " (" *
                    Base.format_bytes(path_size) * ")"
            )
        end
        return path_size
    end

    package_space_freed = 0
    repo_space_freed = 0
    artifact_space_freed = 0
    scratch_space_freed = 0
    for path in packages_to_delete
        package_space_freed += delete_path(path)
    end
    for path in repos_to_delete
        repo_space_freed += delete_path(path)
    end
    for path in artifacts_to_delete
        artifact_space_freed += delete_path(path)
    end
    for path in spaces_to_delete
        scratch_space_freed += delete_path(path)
    end

    # Prune package paths that are now empty
    for depot in gc_depots
        packagedir = abspath(depot, "packages")
        !isdir(packagedir) && continue

        for name in readdir(packagedir)
            name_path = joinpath(packagedir, name)
            !isdir(name_path) && continue
            !isempty(readdir(name_path)) && continue

            Base.rm(name_path)
        end
    end

    cache_space_freed = 0
    for cachefile in caches_to_delete
        for path in Pkg.CompiledCaches.companion_files(cachefile)
            cache_space_freed += delete_path(path)
        end
    end
    # Prune the per-package directories of cache files that are now empty
    for depot in gc_depots
        compiled_dir = abspath(depot, "compiled")
        isdir(compiled_dir) || continue
        for version_dir in readdir(compiled_dir; join = true)
            isdir(version_dir) || continue
            for name_dir in readdir(version_dir; join = true)
                isdir(name_dir) && isempty(readdir(name_dir)) && Base.rm(name_dir)
            end
            isempty(readdir(version_dir)) && Base.rm(version_dir)
        end
    end
    # Forget the builds that are gone once none of their cache files is left
    for depot in gc_depots
        Types.condense_julia_usage(joinpath(logdir(depot), "julia_usage.toml")) do build
            !Pkg.CompiledCaches.is_gone(get(builds, build, Pkg.CompiledCaches.BUILD_UNKNOWN)) ||
                build in plan.live_builds
        end
    end

    # Prune scratch space UUID folders that are now empty
    for depot in gc_depots
        scratch_dir = abspath(depot, "scratchspaces")
        !isdir(scratch_dir) && continue

        for uuid in readdir(scratch_dir)
            uuid_dir = joinpath(scratch_dir, uuid)
            !isdir(uuid_dir) && continue
            if isempty(readdir(uuid_dir))
                Base.rm(uuid_dir)
            end
        end
    end

    # Delete anything that could not be rm-ed and was specially recorded in the delayed delete reference folder.
    # Do this silently because it's out of scope for Pkg.gc() but it's helpful to use this opportunity to do it.
    if isdefined(Base.Filesystem, :delayed_delete_ref)
        delayed_delete_ref_path = Base.Filesystem.delayed_delete_ref()
        if isdir(delayed_delete_ref_path)
            delayed_delete_dirs = Set{String}()
            for f in readdir(delayed_delete_ref_path; join = true)
                try
                    p = readline(f)
                    push!(delayed_delete_dirs, dirname(p))
                    Base.Filesystem.prepare_for_deletion(p)
                    Base.rm(p; recursive = true, force = true, allow_delayed_delete = false)
                    Base.rm(f)
                catch e
                    @debug "Failed to delete $p" exception = e
                end
            end
            for dir in delayed_delete_dirs
                if basename(dir) == "julia_delayed_deletes" && isempty(readdir(dir))
                    Base.Filesystem.prepare_for_deletion(dir)
                    Base.rm(dir; recursive = true)
                end
            end
            if isempty(readdir(delayed_delete_ref_path))
                Base.Filesystem.prepare_for_deletion(delayed_delete_ref_path)
                Base.rm(delayed_delete_ref_path; recursive = true)
            end
        end
    end

    ndel_pkg = length(packages_to_delete)
    ndel_repo = length(repos_to_delete)
    ndel_art = length(artifacts_to_delete)
    ndel_space = length(spaces_to_delete)

    function print_deleted(ndel, freed, name)
        if ndel <= 0
            return
        end

        s = ndel == 1 ? "" : "s"
        bytes_saved_string = Base.format_bytes(freed)
        return printpkgstyle(ctx.io, :Deleted, "$(ndel) $(name)$(s) ($bytes_saved_string)")
    end
    print_deleted(ndel_pkg, package_space_freed, "package installation")
    print_deleted(ndel_repo, repo_space_freed, "repo")
    print_deleted(ndel_art, artifact_space_freed, "artifact installation")
    print_deleted(ndel_space, scratch_space_freed, "scratchspace")
    ndel_cache = length(caches_to_delete)
    print_deleted(ndel_cache, cache_space_freed, "precompilation cache file")

    if ndel_pkg == 0 && ndel_art == 0 && ndel_repo == 0 && ndel_space == 0 && ndel_cache == 0
        printpkgstyle(ctx.io, :Deleted, "no artifacts, repos, packages or scratchspaces")
    end

    # Run git gc on registries if git is available
    if Sys.which("git") !== nothing
        for depot in gc_depots
            reg_dir = joinpath(depot, "registries")
            isdir(reg_dir) || continue

            for reg_name in readdir(reg_dir)
                reg_path = joinpath(reg_dir, reg_name)
                isdir(reg_path) || continue
                git_dir = joinpath(reg_path, ".git")
                isdir(git_dir) || continue

                try
                    if verbose
                        printpkgstyle(ctx.io, :GC, "running git gc on registry $(reg_name)")
                    end
                    # Run git gc quietly, don't error if it fails
                    run(`git -C $reg_path gc --quiet`)
                catch e
                    # Silently ignore errors from git gc
                    if verbose
                        @warn "git gc failed for registry $(reg_name)" exception = e
                    end
                end
            end
        end
    end

    # Record the time of this GC for auto-GC
    Pkg.record_gc(depots1())

    return
end

# Apparent size in bytes of `path` and everything below it, without following symlinks.
function disk_size(path::String)
    st = try
        lstat(path)
    catch e
        e isa Base.IOError || rethrow()
        return 0
    end
    isdir(st) || return Int(st.size)
    total = 0
    for name in try
            readdir(path)
        catch e
            e isa Base.IOError || rethrow(); String[]
        end
        total += disk_size(joinpath(path, name))
    end
    return total
end

struct DUEntry
    name::String
    size::Int
    reclaimable::Int
    children::Vector{DUEntry}
end
DUEntry(name, size, reclaimable) = DUEntry(name, size, reclaimable, DUEntry[])

# How long ago `t` (a Unix time) was, roughly
function time_ago(t::Float64)
    days = (time() - t) / 86400
    return days < 1 ? "today" : days < 2 ? "yesterday" : days < 60 ? "$(round(Int, days)) days ago" :
        days < 730 ? "$(round(Int, days / 30)) months ago" : "$(round(Int, days / 365)) years ago"
end

# The cache files of one Julia build in a `compiled/vX.Y` directory
struct DUGroup
    version::Union{VersionNumber, Nothing}
    commit::String
    size::Int
    reclaimable::Int
    n::Int
    newest::Float64
end

# The cache files of `compiled/vX.Y` grouped by the Julia build (the `Base` build id) they
# were compiled with: the running one first, then the others by size. Each file is stat'ed
# once: a cache file `stem.ji` owns every file in its directory whose name starts with
# `stem.` (its native code image and the debug info of that).
function du_compiled_builds(version_dir::String, dead::Set{String}, builds, versions)
    CC = Pkg.CompiledCaches
    # stem path => (size, newest mtime) of all files of that cache file
    stems = Dict{String, Tuple{Int, Float64}}()
    function account!(dir::String, name::String)
        path = joinpath(dir, name)
        st = try
            lstat(path)
        catch e
            e isa Base.IOError || rethrow()
            return
        end
        stem = joinpath(dir, first(split(name, '.'; limit = 2)))
        size = isdir(st) ? disk_size(path) : Int(st.size)
        mt = endswith(name, ".ji") ? st.mtime : 0.0
        (s0, m0) = get(stems, stem, (0, 0.0))
        stems[stem] = (s0 + size, max(m0, mt))
        return
    end
    for name in readdir_names_nothrow(version_dir)
        path = joinpath(version_dir, name)
        if isdir(path) && !endswith(name, ".dSYM")
            for sub in readdir_names_nothrow(path)
                account!(path, sub)
            end
        else
            account!(version_dir, name)
        end
    end
    # build (`nothing` for unreadable headers) => what its cache files add up to
    groups = Dict{Union{UInt128, Nothing}, DUGroup}()
    orphaned = 0  # files that do not belong to a cache file
    for (stem, (size, newest)) in stems
        ji = stem * ".ji"
        if !isfile(ji)
            orphaned += size
            continue
        end
        h = CC.read_cache_header(ji)
        build = h === nothing ? nothing : CC.base_build_id(h)
        g = get(groups, build) do
            DUGroup(h === nothing ? nothing : h.julia_version, h === nothing ? "" : h.git_commit, 0, 0, 0, 0.0)
        end
        groups[build] = DUGroup(
            g.version, g.commit, g.size + size, g.reclaimable + (ji in dead ? size : 0),
            g.n + 1, max(g.newest, newest),
        )
    end
    status(build) = build === nothing ? nothing : something(get(builds, build, nothing), CC.BUILD_UNKNOWN)
    order(p) = (status(p.first) != CC.BUILD_RUNNING, -p.second.size)
    entries = DUEntry[]
    for (build, g) in sort!(collect(groups); by = order)
        st = status(build)
        what = st === nothing ? "unreadable" :
            st == CC.BUILD_RUNNING ? "this Julia" :
            st == CC.BUILD_INSTALLED ? "installed" :
            st == CC.BUILD_GONE ? "removed" :
            st == CC.BUILD_SUPERSEDED ? "superseded" : "not logged"
        # the full version if the build is recorded, and the commit to tell prereleases apart
        v = build === nothing ? g.version : get(versions, build, g.version)
        version = v === nothing ? "" : string(v)
        if v !== nothing && !isempty(v.prerelease) && length(g.commit) >= 7
            version *= " ($(g.commit[1:7]))"
        end
        version = isempty(version) ? "" : version * " "
        label = "$version[$what] $(g.n) file$(g.n == 1 ? "" : "s"), newest $(time_ago(g.newest))"
        push!(entries, DUEntry(label, g.size, g.reclaimable))
    end
    orphaned > 0 && push!(entries, DUEntry("other files", orphaned, 0))
    return entries
end

readdir_names_nothrow(dir::String) = try
    readdir(dir)
catch e
    e isa Base.IOError || rethrow()
    String[]
end

# The steps of `du`, shown while they run (when `io` can show progress) as one line each
# that gets a check mark and its time once done (or disappears if it was quick), and
# cleared before the result is printed
mutable struct DUProgress
    io::IO
    enabled::Bool
    lines::Int
end
DUProgress(io::IO) = DUProgress(io, can_fancyprint(io), 0)

function du_step(f, p::DUProgress, what::AbstractString)
    p.enabled || return f()
    print(p.io, "  ", what, " ...")
    t0 = time()
    result = f()
    elapsed = time() - t0
    print(p.io, "\r\e[2K")
    # a step that was over in no time leaves no line behind
    elapsed < 0.1 && return result
    print(p.io, "  ", what, " ")
    printstyled(p.io, "✓"; color = :green)
    printstyled(p.io, " ", round(elapsed; digits = 1), " s"; color = :light_black)
    println(p.io)
    p.lines += 1
    return result
end

function du_clear!(p::DUProgress)
    p.enabled && p.lines > 0 && print(p.io, "\e[$(p.lines)A\r\e[J")
    p.lines = 0
    return
end

function du_depot(depot::String, plan::GCPlan, builds, versions, progress::DUProgress; verbose::Bool)
    reclaim = Dict{String, Vector{String}}(
        "packages" => plan.packages, "clones" => plan.repos,
        "artifacts" => plan.artifacts, "scratchspaces" => plan.spaces,
    )
    in_depot(paths) = filter(p -> startswith(p, joinpath(abspath(depot), "")), paths)
    dead_caches = Set(in_depot(plan.caches))
    entries = DUEntry[]
    for name in readdir(depot)
        path = joinpath(depot, name)
        reclaimable = sum(disk_size, in_depot(get(reclaim, name, String[])); init = 0)
        children = DUEntry[]
        size = 0
        if name == "compiled" && isdir(path)
            for vdir in Pkg.CompiledCaches.readdir_nothrow(path)
                if !isdir(vdir)
                    size += disk_size(vdir)
                    continue
                end
                vbuilds = du_step(progress, "Measuring compiled/$(basename(vdir))") do
                    du_compiled_builds(vdir, dead_caches, builds, versions)
                end
                vsize = sum(e -> e.size, vbuilds; init = 0)
                size += vsize
                vreclaim = sum(e -> e.reclaimable, vbuilds; init = 0)
                reclaimable += vreclaim
                push!(children, DUEntry(basename(vdir), vsize, vreclaim, vbuilds))
            end
            sort!(children; by = e -> -e.size)
        else
            size = du_step(() -> disk_size(path), progress, "Measuring $name")
        end
        if verbose && name == "packages" && isdir(path)
            dead = Set(in_depot(plan.packages))
            for pkgdir in readdir(path; join = true)
                isdir(pkgdir) || continue
                pkg_versions = readdir(pkgdir; join = true)
                psize = sum(disk_size, pkg_versions; init = 0)
                preclaim = sum(disk_size, filter(in(dead), pkg_versions); init = 0)
                n = length(pkg_versions)
                push!(children, DUEntry("$(basename(pkgdir)) ($n version$(n == 1 ? "" : "s"))", psize, preclaim))
            end
            sort!(children; by = e -> -e.size)
            length(children) > 10 && resize!(children, 10)
        end
        push!(entries, DUEntry(name, size, reclaimable, children))
    end
    return sort!(entries; by = e -> -e.size)
end

# A size in bytes, with one decimal
function du_bytes(n::Integer)
    n < 1024 && return "$n B"
    units = ("KiB", "MiB", "GiB", "TiB", "PiB")
    x = n / 1024
    i = 1
    while x >= 1024 && i < length(units)
        x /= 1024
        i += 1
    end
    return @sprintf("%.1f %s", x, units[i])
end

# The widest of `f(e)` over `entries` and everything below them
du_widest(f, entries::Vector{DUEntry}) =
    maximum(e -> max(f(e), du_widest(f, e.children)), entries; init = 0)

# A row: the size (in a column `sw` wide), what `gc` would free of it (in a column `rw` wide,
# if anything), then the name. The gap between the size and the name is filled with faint
# dots to guide the eye along the row.
function print_du_row(io::IO, size::Int, reclaimable::Int, name::AbstractString, sw::Int, rw::Int, depth::Int)
    print(io, lpad(du_bytes(size), sw), " ")
    # one unbroken run of dots up to the name (through its indentation), with what `gc`
    # would free right-aligned in its column
    if reclaimable > 0
        freed = du_bytes(reclaimable)
        printstyled(io, "·"^(rw - length(freed) - 1), " "; color = :light_black)
        printstyled(io, freed; color = :yellow)
        depth > 0 && printstyled(io, " ", "·"^(2depth - 1); color = :light_black)
    else
        printstyled(io, "·"^(rw + 2depth); color = :light_black)
    end
    println(io, " ", name)
    return
end

function print_du(io::IO, entries::Vector{DUEntry}, depth::Int, sw::Int, rw::Int)
    for e in entries
        print_du_row(io, e.size, e.reclaimable, e.name, sw, rw, depth)
        print_du(io, e.children, depth + 1, sw, rw)
    end
    return
end

function du(ctx::Context = Context(); verbose::Bool = false, force::Bool = false, kwargs...)
    Context!(ctx; kwargs...)
    io = ctx.io
    du_depots = filter(isdir, force ? depots() : [depots1()])
    progress = DUProgress(io)
    # Nothing is deleted and the usage logs are not condensed
    builds = Pkg.CompiledCaches.julia_builds(depots())
    plan = du_step(progress, "Finding what `gc` would free") do
        gc_plan(du_depots; condense_usage = false, builds)
    end
    versions = Pkg.CompiledCaches.logged_versions(depots())
    results = map(depot -> du_depot(depot, plan, builds, versions, progress; verbose), du_depots)
    du_clear!(progress)
    hint = force ? "`Pkg.gc(force = true)`" : "`pkg> gc`"
    for (i, (depot, entries)) in enumerate(zip(du_depots, results))
        i > 1 && println(io)
        total = sum(e -> e.size, entries; init = 0)
        reclaimable = sum(e -> e.reclaimable, entries; init = 0)
        sw = max(length("size"), length(du_bytes(total)), du_widest(e -> length(du_bytes(e.size)), entries))
        rw = max(length("reclaimable"), length(du_bytes(reclaimable)) + 1)
        printstyled(io, lpad("size", sw), " ", lpad("reclaimable", rw), " "; color = :light_black)
        printstyled(io, Base.contractuser(depot), "\n"; bold = true)
        print_du(io, entries, 0, sw, rw)
        print(io, lpad(du_bytes(total), sw), " ")
        if reclaimable > 0
            printstyled(io, lpad(du_bytes(reclaimable), rw); color = :yellow)
        else
            print(io, " "^rw)
        end
        print(io, " total")
        reclaimable > 0 && printstyled(io, " (run ", hint, " to free it)"; color = :light_black)
        println(io)
    end
    return nothing
end

function build(ctx::Context, pkgs::Vector{PackageSpec}; verbose = false, allow_reresolve::Bool = true, kwargs...)
    Context!(ctx; kwargs...)
    Operations.ensure_manifest_registries!(ctx)

    if isempty(pkgs)
        if ctx.env.pkg !== nothing
            push!(pkgs, ctx.env.pkg)
        else
            for (uuid, entry) in ctx.env.manifest
                push!(pkgs, PackageSpec(entry.name, uuid))
            end
        end
    end
    project_resolve!(ctx.env, pkgs)
    manifest_resolve!(ctx.env.manifest, pkgs)
    ensure_resolved(ctx, ctx.env.manifest, pkgs)
    return Operations.build(ctx, Set{UUID}(pkg.uuid for pkg in pkgs), verbose; allow_reresolve)
end

function get_or_make_pkgspec(pkgspecs::Vector{PackageSpec}, ctx::Context, uuid)
    i = findfirst(ps -> ps.uuid == uuid, pkgspecs)
    if !isnothing(i)
        return pkgspecs[i]
    elseif !isnothing(ctx.env.pkg) && uuid == ctx.env.pkg.uuid
        # uuid is of the active Project
        return ctx.env.pkg
    elseif haskey(ctx.env.manifest, uuid)
        pkgent = ctx.env.manifest[uuid]
        # If we have an unusual situation such as an un-versioned package (like an stdlib that
        # is being overridden) its `version` may be `nothing`.
        pkgver = something(pkgent.version, VersionSpec())
        return PackageSpec(uuid = uuid, name = pkgent.name, version = pkgver, tree_hash = pkgent.tree_hash)
    else
        # this branch should never be hit, so if it is throw a regular error with a stacktrace
        error("UUID $uuid not found. It does not match the Project uuid nor any dependency")
    end
end

function precompile(
        ctx::Context, pkgs::Vector{PackageSpec}; internal_call::Bool = false,
        strict::Bool = false, warn_loaded = true, already_instantiated = false, timing::Bool = false,
        _from_loading::Bool = false, configs::Union{Base.Precompilation.Config, Vector{Base.Precompilation.Config}} = (`` => Base.CacheFlags()),
        workspace::Bool = false, monitor::Bool = false, stop::Bool = false, cancel::Bool = false,
        skip_dependents::Bool = true, force::Bool = false, kwargs...
    )
    # Handle background precompilation control options via Base
    if monitor
        Base.Precompilation.monitor_background_precompile(ctx.io)
        return
    end
    if stop
        if Base.Precompilation.stop_background_precompile(graceful = true)
            printpkgstyle(ctx.io, :Info, "Stopping background precompilation...")
        else
            printpkgstyle(ctx.io, :Info, "No background precompilation is running")
        end
        return
    end
    if cancel
        if Base.Precompilation.stop_background_precompile(graceful = false)
            printpkgstyle(ctx.io, :Info, "Canceling background precompilation...")
        else
            printpkgstyle(ctx.io, :Info, "No background precompilation is running")
        end
        return
    end

    Context!(ctx; kwargs...)
    if !already_instantiated
        instantiate(ctx; allow_autoprecomp = false, workspace, kwargs...)
        @debug "precompile: instantiated"
    end

    # TODO: Maybe this should be done in Base?

    if !isfile(ctx.env.project_file)
        return
    end

    # Resolve the names here rather than in Base: `Base.identify_package` only knows
    # the deps of the active project, not the ones of the other workspace projects.
    if !isempty(pkgs)
        project_resolve!(ctx.env, pkgs)
        project_deps_resolve!(ctx.env, pkgs)
        manifest_resolve!(ctx.env.manifest, pkgs)
        ensure_resolved(ctx, ctx.env.manifest, pkgs)
    end
    pkgids = Base.PkgId[Base.PkgId(pkg.uuid, pkg.name) for pkg in pkgs]

    return activate(dirname(ctx.env.project_file)) do
        # Since JuliaLang/julia#62970 the driver in Base is compiled for a single
        # `IOContext{IO}` and takes `ctx.io` as is. Before that it specialized on the
        # stream, and only the unwrapped variants come precompiled, apart from a pipe,
        # which keeps the wrapper for its colour.
        io = if isdefined(Base.Precompilation, :unstable_iocontext) ||
                !(ctx.io isa IOContext{IO}) || ctx.io.io isa Base.PipeEndpoint
            ctx.io
        else
            ctx.io.io
        end
        # Allow user to press 'd' to detach when running interactively
        detachable = isinteractive()
        # since JuliaLang/julia#59765 the driver returns the cache files it found or
        # made, for code loading; that is not part of `Pkg.precompile`'s API
        Base.Precompilation.precompilepkgs(
            pkgids; internal_call, strict, warn_loaded, timing, _from_loading, configs, manifest = workspace, io, detachable,
            skip_dependents, force
        )
        return nothing
    end
end

function precompile(f, args...; kwargs...)
    return Base.ScopedValues.@with _autoprecompilation_enabled_scoped => false begin
        f()
        Pkg.precompile(args...; kwargs...)
    end
end

function tree_hash(repo::LibGit2.GitRepo, tree_hash::String)
    try
        return LibGit2.GitObject(repo, tree_hash)
    catch err
        err isa LibGit2.GitError && err.code == LibGit2.Error.ENOTFOUND || rethrow()
    end
    return nothing
end

instantiate(; kwargs...) = instantiate(Context(); kwargs...)
function instantiate(
        ctx::Context; manifest::Union{Bool, Nothing} = nothing,
        update_registry::Bool = true, verbose::Bool = false,
        platform::AbstractPlatform = HostPlatform(), allow_build::Bool = true, allow_autoprecomp::Bool = true,
        workspace::Bool = false, julia_version_strict::Bool = false,
        update_on_mismatch::Bool = false, kwargs...
    )
    Context!(ctx; kwargs...)
    if Registry.download_default_registries(ctx.io)
        copy!(ctx.registries, Registry.reachable_registries())
    end
    Operations.ensure_manifest_registries!(ctx)
    if !isfile(ctx.env.project_file) && isfile(ctx.env.manifest_file)
        _manifest = Pkg.Types.read_manifest(ctx.env.manifest_file)
        # Skip the version check when update_on_mismatch is set; the recursion below
        # will detect the mismatch via manifest_is_mismatched and fall back to update.
        update_on_mismatch || Types.check_manifest_julia_version_compat(_manifest, ctx.env.manifest_file; julia_version_strict)
        deps = Dict{String, String}()
        for (uuid, pkg) in _manifest
            if pkg.name in keys(deps)
                # TODO, query what package to put in Project when in interactive mode?
                pkgerror("cannot instantiate a manifest without project file when the manifest has multiple packages with the same name ($(pkg.name))")
            end
            deps[pkg.name] = string(uuid)
        end
        Types.write_project(Dict("deps" => deps), ctx.env.project_file)
        return instantiate(Context(); manifest = manifest, update_registry = update_registry, verbose = verbose, platform = platform, allow_build = allow_build, allow_autoprecomp = allow_autoprecomp, workspace = workspace, julia_version_strict = julia_version_strict, update_on_mismatch = update_on_mismatch, kwargs...)
    end
    if (!isfile(ctx.env.manifest_file) && manifest === nothing) || manifest == false
        # given no manifest exists, only allow invoking a registry update if there are project deps
        allow_registry_update = isfile(ctx.env.project_file) && !isempty(ctx.env.project.deps)
        # `up` always updates the registries; skip that if done earlier in this session
        update_registry && allow_registry_update && Operations.update_registries(ctx; force = false)
        up(ctx; update_registry = false)
        allow_autoprecomp && Pkg._auto_precompile(ctx; already_instantiated = true, workspace)
        return
    end
    if !isfile(ctx.env.manifest_file) && manifest == true
        pkgerror("expected manifest file at `$(ctx.env.manifest_file)` but it does not exist")
    end

    if update_on_mismatch && Operations.manifest_is_mismatched(ctx.env)
        # We're about to mutate the manifest via `up`, so save a pre-mutation snapshot
        # for `Pkg.undo` to revert to (the convenience macro at the top of this file
        # does this for other mutating ops, but `instantiate` is not in its list).
        # Call with no args so the snapshot reads fresh state from disk; passing
        # `ctx.env` would share the manifest reference that `up` mutates in place.
        if !saved_initial_snapshot[]
            add_snapshot_to_undo()
            saved_initial_snapshot[] = true
        end
        printpkgstyle(ctx.io, :Update, "manifest does not match project or Julia version, falling back to `Pkg.update()`", color = Base.info_color())
        up(ctx; update_registry, mode = workspace ? PKGMODE_MANIFEST : PKGMODE_PROJECT)
        allow_autoprecomp && Pkg._auto_precompile(ctx; already_instantiated = true, workspace)
        return
    end

    Types.check_manifest_julia_version_compat(ctx.env.manifest, ctx.env.manifest_file; julia_version_strict)

    if Operations.is_manifest_current(ctx.env) === false
        resolve_cmd = Pkg.in_repl_mode() ? "pkg> resolve" : "Pkg.resolve()"
        update_cmd = Pkg.in_repl_mode() ? "pkg> update" : "Pkg.update()"
        @warn """The project dependencies or compat requirements have changed since the manifest was last resolved.
        It is recommended to `$resolve_cmd` or consider `$update_cmd` if necessary."""
    end

    Operations.prune_manifest(ctx.env)
    for (name, uuid) in ctx.env.project.deps
        get(ctx.env.manifest, uuid, nothing) === nothing || continue
        resolve_cmd = Pkg.in_repl_mode() ? "pkg> resolve" : "Pkg.resolve()"
        rm_cmd = Pkg.in_repl_mode() ? "pkg> rm $name" : "Pkg.rm(\"$name\")"
        instantiate_cmd = Pkg.in_repl_mode() ? "pkg> instantiate" : "Pkg.instantiate()"
        pkgerror(
            "`$name` is a direct dependency, but does not appear in the manifest.",
            " If you intend `$name` to be a direct dependency, run `$resolve_cmd` to populate the manifest.",
            " Otherwise, remove `$name` with `$rm_cmd`.",
            " Finally, run `$instantiate_cmd` again."
        )
    end
    # check if all source code and artifacts are downloaded to exit early
    if Operations.is_instantiated(ctx.env, workspace; platform)
        allow_autoprecomp && Pkg._auto_precompile(ctx; already_instantiated = true, workspace)
        return
    end

    if workspace
        pkgs = Operations.load_all_deps(ctx.env)
    else
        pkgs = Operations.load_all_deps_loadable(ctx.env)
    end
    try
        # First try without updating the registry
        Operations.check_registered(ctx.registries, pkgs)
    catch e
        if !(e isa PkgError) || update_registry == false
            rethrow(e)
        end
        Operations.update_registries(ctx; force = false)
        Operations.check_registered(ctx.registries, pkgs)
    end
    new_git = UUID[]
    # Handling packages tracking repos
    for pkg in pkgs
        repo_source = pkg.repo.source
        repo_source !== nothing || continue
        sourcepath = Operations.source_path(ctx.env.manifest_file, pkg, ctx.julia_version)
        if sourcepath === nothing
            # `source_path` returns `nothing` when the package tracks a repo but the
            # manifest entry has no recorded tree hash. This happens when a `[sources]`
            # entry is changed (e.g. from a `path` to a `url`) without re-resolving, so
            # the manifest is stale and we cannot determine which tree to check out.
            resolve_cmd = Pkg.in_repl_mode() ? "pkg> resolve" : "Pkg.resolve()"
            update_cmd = Pkg.in_repl_mode() ? "pkg> update" : "Pkg.update()"
            pkgerror(
                "The source of $(err_rep(pkg)) has changed but the manifest has not been updated to match.",
                " Run `$resolve_cmd` (or `$update_cmd`) to update the manifest, then try again."
            )
        end
        isdir(sourcepath) && continue
        ## Download repo at tree hash
        # determine canonical form of repo source
        if !isurl(repo_source)
            repo_source = manifest_rel_path(ctx.env, repo_source)
        end
        if !isurl(repo_source) && !isdir(repo_source)
            pkgerror("Did not find path `$(repo_source)` for $(err_rep(pkg))")
        end
        repo_path = Types.add_repo_cache_path(repo_source)
        let repo_source = repo_source
            LibGit2.with(GitTools.ensure_clone(ctx.io, repo_path, repo_source; isbare = true, depth = 1)) do repo
                # We only update the clone if the tree hash can't be found
                tree_hash_object = tree_hash(repo, string(pkg.tree_hash))
                if tree_hash_object === nothing
                    GitTools.fetch(ctx.io, repo, repo_source; refspecs = Types.refspecs, depth = LibGit2.Consts.FETCH_DEPTH_UNSHALLOW)
                    tree_hash_object = tree_hash(repo, string(pkg.tree_hash))
                end
                if tree_hash_object === nothing
                    pkgerror("Did not find tree_hash $(pkg.tree_hash) for $(err_rep(pkg))")
                end
                mkpath(sourcepath)
                GitTools.checkout_tree_to_path(repo, tree_hash_object, sourcepath)
                push!(new_git, pkg.uuid)
            end
        end
    end

    # Install all packages
    new_apply = Operations.download_source(ctx, pkgs)
    # Install all artifacts
    Operations.download_artifacts(ctx, pkgs; platform, verbose)
    # Run build scripts
    allow_build && Operations.build_versions(ctx, union(new_apply, new_git); verbose = verbose)

    return allow_autoprecomp && Pkg._auto_precompile(ctx; already_instantiated = true, workspace)
end


@deprecate status(mode::PackageMode) status(mode = mode)

# The environment as `up` (`up --workspace`) would leave it: the update is resolved on a copy
# of the environment, without fetching or installing anything. `nothing` if it does not resolve.
function update_preview(ctx::Context; workspace::Bool = false)
    preview = Context(; env = copy(ctx.env), io = devnull, registries = ctx.registries, julia_version = ctx.julia_version)
    pkgs = PackageSpec[]
    append_all_pkgs!(pkgs, preview, PKGMODE_PROJECT; workspace)
    try
        Logging.with_logger(Logging.NullLogger()) do
            Operations.up_resolve!(preview, pkgs, UPLEVEL_MAJOR; fetch_sources = false)
        end
    catch err
        err isa InterruptException && rethrow()
        return nothing
    end
    return preview.env
end

function status(ctx::Context, pkgs::Vector{PackageSpec}; diff::Bool = false, mode = PKGMODE_PROJECT, workspace::Bool = false, outdated::Bool = false, deprecated::Bool = false, compat::Bool = false, extensions::Bool = false, io::IO = stdout_f())
    if compat
        diff && pkgerror("Compat status has no `diff` mode")
        outdated && pkgerror("Compat status has no `outdated` mode")
        deprecated && pkgerror("Compat status has no `deprecated` mode")
        extensions && pkgerror("Compat status has no `extensions` mode")
        Operations.print_compat(ctx, pkgs; io)
    else
        # `outdated` says what an update would do, which takes resolving one
        updated_env = outdated ? update_preview(ctx; workspace) : nothing
        # `Base.isprecompiled` answers for the active project
        active_project = Base.active_project()
        precompile_status = active_project !== nothing && safe_realpath(active_project) == ctx.env.project_file
        Operations.status(ctx.env, ctx.registries, pkgs; mode, git_diff = diff, io, outdated, deprecated, extensions, workspace, updated_env, precompile_status)
    end
    return nothing
end


# Tracks (project_path, pkgid) pairs already warned about so re-activating the
# same project does not re-emit the same warnings during a session.
const _ACTIVATE_WARNED_LOADED = Set{Tuple{String, Base.PkgId}}()

# A package directory inside a depot is `<depot>/packages/<Name>/<slug>/...`,
# where `<slug>` is derived from the package's tree hash. Two paths whose
# package-dir slugs agree therefore correspond to the same source tree, even if
# they live in different depots. This lets us suppress noisy warnings when a
# package is loaded from a different depot but is byte-identical content.
function _depot_package_slug(path::AbstractString)
    parts = splitpath(path)
    for i in (length(parts) - 1):-1:2
        parts[i - 1] == "packages" || continue
        # parts: [..., "packages", "<Name>", "<slug>", ...]
        return parts[i + 1]
    end
    return nothing
end

"""
    _warn_loaded_module_path_mismatch(io::IO)

After activation, warn if any already-loaded module is recorded in the new
environment's manifest but is loaded from a different path than the one the new
environment would resolve. Reports a version mismatch when the loaded version
differs from the manifest entry, otherwise reports the path difference.

Designed to be lightweight: the manifest is parsed at most once per call, and
each `(project, package)` pair is warned about at most once per session.
"""
function _warn_loaded_module_path_mismatch(io::IO)
    p = Base.active_project()
    p === nothing && return
    isfile(p) || return
    loaded = Base.loaded_modules
    isempty(loaded) && return

    # (a) Use the manifest's full dep set (transitive) rather than only direct
    # project deps, since most precompile thrash comes from transitive deps.
    # If the manifest cannot be parsed, fall back to the project's [deps].
    env_uuids = Dict{UUID, Union{VersionNumber, Nothing}}()
    manifest_file = manifestfile_path(dirname(p); strict = true)
    if manifest_file !== nothing
        # Normalize via realpath so this matches the path used by EnvCache
        # (which goes through `find_project_file` → `safe_realpath`). Otherwise
        # the same manifest can be read under two different paths (e.g.
        # `/var/...` vs `/private/var/...` on macOS), defeating the `maxlog=1`
        # `_id`-keyed suppression of the unknown-manifest-format warning.
        manifest_file = Pkg.safe_realpath(manifest_file)
        try
            manifest = read_manifest(manifest_file)
            for (uuid, entry) in manifest.deps
                env_uuids[uuid] = entry.version
            end
        catch
            # fall through to project-only filter
        end
    end
    if isempty(env_uuids)
        project_deps = try
            get(parse_toml(p), "deps", nothing)
        catch
            nothing
        end
        (project_deps isa Dict) && !isempty(project_deps) || return
        for (_, uuid_str) in project_deps
            uuid_str isa AbstractString || continue
            u = tryparse(UUID, uuid_str)
            u === nothing || (env_uuids[u] = nothing)
        end
        isempty(env_uuids) && return
    end

    mismatches = Tuple{Base.PkgId, String, String, Union{VersionNumber, Nothing}}[]
    for (pkgid, m) in loaded
        m isa Module || continue
        pkgid.uuid === nothing && continue
        haskey(env_uuids, pkgid.uuid) || continue
        # (b) skip pairs we've already warned about for this project
        (p, pkgid) in _ACTIVATE_WARNED_LOADED && continue
        loaded_path = pathof(m)
        loaded_path === nothing && continue
        env_path = try
            Base.locate_package(pkgid)
        catch
            nothing
        end
        env_path === nothing && continue
        same = try
            Base.samefile(loaded_path, env_path)
        catch
            loaded_path == env_path
        end
        same && continue
        # (c) suppress when the depot package slugs match: same tree hash,
        # different depot.
        loaded_slug = _depot_package_slug(loaded_path)
        env_slug = _depot_package_slug(env_path)
        loaded_slug !== nothing && loaded_slug == env_slug && continue
        push!(mismatches, (pkgid, loaded_path, env_path, pkgversion(m)))
    end
    isempty(mismatches) && return

    printpkgstyle(io, :Warning, "Some loaded packages differ from the active environment, which may affect reproducibility and trigger recompilation:"; color = Base.warn_color())
    for (pkgid, loaded_path, env_path, loaded_ver) in mismatches
        env_ver = get(env_uuids, pkgid.uuid, nothing)
        if loaded_ver !== nothing && env_ver !== nothing && loaded_ver != env_ver
            println(io, "  $(pkgid.name): loaded v$loaded_ver, environment specifies v$env_ver")
        else
            ver_str = loaded_ver === nothing ? "" : " (v$loaded_ver)"
            println(io, "  $(pkgid.name)$ver_str")
            println(io, "    loaded:      $loaded_path")
            println(io, "    environment: $env_path")
        end
        push!(_ACTIVATE_WARNED_LOADED, (p, pkgid))
    end
    return
end

function activate(; temp = false, shared = false, prev = false, io::IO = stderr_f())
    shared && pkgerror("Must give a name for a shared environment")
    temp && return activate(mktempdir(); io = io)
    if prev
        if isempty(PREV_ENV_PATH[])
            pkgerror("No previously active environment found")
        else
            return activate(PREV_ENV_PATH[]; io = io)
        end
    end
    if !isnothing(Base.active_project())
        PREV_ENV_PATH[] = Base.active_project()
    end
    Base.ACTIVE_PROJECT[] = nothing
    p = Base.active_project()
    p === nothing || printpkgstyle(io, :Activating, "project at $(pathrepr(dirname(p)))")
    _warn_loaded_module_path_mismatch(io)
    add_snapshot_to_undo()
    return nothing
end
function _activate_dep(dep_name::AbstractString)
    Base.active_project() === nothing && return
    ctx = nothing
    try
        ctx = Context()
    catch err
        err isa PkgError || rethrow()
        return
    end
    uuid = get(ctx.env.project.deps, dep_name, nothing)
    return if uuid !== nothing
        entry = manifest_info(ctx.env.manifest, uuid)
        if entry.path !== nothing
            return joinpath(dirname(ctx.env.manifest_file), entry.path::String)
        end
    end
end
function activate(path::AbstractString; shared::Bool = false, temp::Bool = false, io::IO = stderr_f())
    temp && pkgerror("Can not give `path` argument when creating a temporary environment")
    if !shared
        # `pkg> activate path`/`Pkg.activate(path)` does the following
        # 1. if path exists, activate that
        # 2. if path exists in deps, and the dep is deved, activate that path (`devpath` above)
        # 3. activate the non-existing directory (e.g. as in `pkg> activate .` for initing a new env)
        if Pkg.isdir_nothrow(path)
            fullpath = abspath(path)
        else
            fullpath = _activate_dep(path)
            if fullpath === nothing
                fullpath = abspath(path)
            end
        end
    else
        # initialize `fullpath` in case of empty `Pkg.depots()`
        fullpath = ""
        # loop over all depots to check if the shared environment already exists
        for depot in Pkg.depots()
            fullpath = joinpath(Pkg.envdir(depot), path)
            isdir(fullpath) && break
        end
        # this disallows names such as "Foo/bar", ".", "..", etc
        if basename(abspath(fullpath)) != path
            pkgerror("not a valid name for a shared environment: $(path)")
        end
        # unless the shared environment already exists, place it in the first depots
        if !isdir(fullpath)
            fullpath = joinpath(Pkg.envdir(Pkg.depots1()), path)
        end
    end
    if !isnothing(Base.active_project())
        PREV_ENV_PATH[] = Base.active_project()
    end
    Base.ACTIVE_PROJECT[] = Base.load_path_expand(fullpath)
    p = Base.active_project()
    if p !== nothing
        n = ispath(p) ? "" : "new "
        printpkgstyle(io, :Activating, "$(n)project at $(pathrepr(dirname(p)))")
    end
    _warn_loaded_module_path_mismatch(io)
    add_snapshot_to_undo()
    return nothing
end
function activate(f::Function, new_project::AbstractString)
    old = Base.ACTIVE_PROJECT[]
    Base.ACTIVE_PROJECT[] = new_project
    return try
        f()
    finally
        Base.ACTIVE_PROJECT[] = old
    end
end

function _compat(ctx::Context, pkg::String, compat_str::Union{Nothing, String}; current::Bool = false, lazy::Bool = false, io = nothing, kwargs...)
    if current
        if compat_str !== nothing
            pkgerror("`current` is true, but `compat_str` is not nothing. This is not allowed.")
        end
        return set_current_compat(ctx, pkg; io = io)
    end
    io = something(io, ctx.io)
    pkg = pkg == "Julia" ? "julia" : pkg
    isnothing(compat_str) || (compat_str = string(strip(compat_str, '"')))
    existing_compat = Operations.get_compat_str(ctx.env.project, pkg)
    # Double check before deleting a compat entry issue/3567
    if isinteractive() && (isnothing(compat_str) || isempty(compat_str))
        if !isnothing(existing_compat)
            ans = Base.prompt(stdin, ctx.io, "No compat string was given. Delete existing compat entry `$pkg = $(repr(existing_compat))`? [y]/n", default = "y")
            if lowercase(ans) !== "y"
                return
            end
        end
    end
    if haskey(ctx.env.project.deps, pkg) || pkg == "julia"
        success = Operations.set_compat(ctx.env.project, pkg, isnothing(compat_str) ? nothing : isempty(compat_str) ? nothing : compat_str)
        success === false && pkgerror("invalid compat version specifier \"$(compat_str)\"")
        write_env(ctx.env)
        if isnothing(compat_str) || isempty(compat_str)
            printpkgstyle(io, :Compat, "entry removed:\n  $pkg = $(repr(existing_compat))")
        else
            printpkgstyle(io, :Compat, "entry set:\n  $(pkg) = $(repr(compat_str))")
        end
        printpkgstyle(io, :Resolve, "checking for compliance with the new compat rules...")
        try
            resolve(ctx; lazy)
        catch e
            if e isa ResolverError || e isa ResolverTimeoutError
                printpkgstyle(io, :Error, string(e.msg), color = Base.warn_color())
                printpkgstyle(io, :Suggestion, "Call `update` to attempt to meet the compatibility requirements.", color = Base.info_color())
            else
                rethrow()
            end
        end
        return
    else
        pkgerror("No package named $pkg in current Project")
    end
end
function compat(ctx::Context = Context(); current::Bool = false, kwargs...)
    if current
        return set_current_compat(ctx; kwargs...)
    end
    return _compat(ctx; kwargs...)
end
compat(pkg::String, compat_str::Union{Nothing, String} = nothing; kwargs...) = _compat(Context(), pkg, compat_str; kwargs...)


function set_current_compat(ctx::Context, target_pkg::Union{Nothing, String} = nothing; io = nothing)
    io = something(io, ctx.io)
    updated_deps = String[]

    deps_to_process = if target_pkg !== nothing
        # Process only the specified package
        if haskey(ctx.env.project.deps, target_pkg)
            [(target_pkg, ctx.env.project.deps[target_pkg])]
        else
            pkgerror("Package $(target_pkg) not found in project dependencies")
        end
    else
        # Process all packages (existing behavior)
        collect(ctx.env.project.deps)
    end

    # Process regular package dependencies
    for (dep, uuid) in deps_to_process
        compat_str = Operations.get_compat_str(ctx.env.project, dep)
        if target_pkg !== nothing || isnothing(compat_str)
            entry = get(ctx.env.manifest, uuid, nothing)
            entry === nothing && continue
            v = entry.version
            v === nothing && continue
            pkgversion = string(Base.thispatch(v))
            Operations.set_compat(ctx.env.project, dep, pkgversion) ||
                pkgerror("invalid compat version specifier \"$(pkgversion)\"")
            push!(updated_deps, dep)
        end
    end

    # Also handle Julia compat entry when processing all packages (not when targeting a specific package)
    if target_pkg === nothing
        julia_compat_str = Operations.get_compat_str(ctx.env.project, "julia")
        if isnothing(julia_compat_str)
            # Set julia compat to current running version
            julia_version = string(Base.thispatch(VERSION))
            Operations.set_compat(ctx.env.project, "julia", julia_version) ||
                pkgerror("invalid compat version specifier \"$(julia_version)\"")
            push!(updated_deps, "julia")
        end
    end

    # Update messaging
    if isempty(updated_deps)
        if target_pkg !== nothing
            printpkgstyle(io, :Info, "$(target_pkg) already has a compat entry or is not in manifest. No changes made.", color = Base.info_color())
        else
            printpkgstyle(io, :Info, "no missing compat entries found. No changes made.", color = Base.info_color())
        end
    elseif length(updated_deps) == 1
        printpkgstyle(io, :Info, "new entry set for $(only(updated_deps)) based on its current version", color = Base.info_color())
    else
        printpkgstyle(io, :Info, "new entries set for $(join(updated_deps, ", ", " and ")) based on their current versions", color = Base.info_color())
    end

    write_env(ctx.env)
    return Operations.print_compat(ctx; io)
end
set_current_compat(; kwargs...) = set_current_compat(Context(); kwargs...)

#######
# why #
#######

# Print `uuid` and, recursively, its neighbors in `adjacency` as a tree. A subtree
# is only printed the first time its node is seen; later occurrences are marked
# with `(*)`. Only children satisfying `keep` are shown. The connector to each
# child ends in `arrow`, which points in the direction of the dependency: `→`
# when the parent depends on the child and `←` when the child depends on the parent.
function why_print_tree!(
        io::IO, seen::Set{UUID}, uuid::UUID, prefix::String, child_prefix::String;
        manifest, adjacency, keep, project_deps, arrow::String
    )
    pkg = manifest[uuid]
    children = sort!(
        filter(keep, get(adjacency, uuid, UUID[])),
        by = u -> (is_stdlib(u), endswith(manifest[u].name, "_jll"), manifest[u].name)
    )
    print(io, prefix)
    if uuid in project_deps
        printstyled(io, pkg.name; bold = true, color = :light_green)
    else
        print(io, pkg.name)
    end
    repeated = uuid in seen && !isempty(children)
    repeated && printstyled(io, " (*)"; color = :light_black)
    println(io)
    push!(seen, uuid)
    repeated && return
    for (i, child) in enumerate(children)
        last = i == length(children)
        why_print_tree!(
            io, seen, child, child_prefix * (last ? "└─" : "├─") * arrow * " ", child_prefix * (last ? "    " : "│   ");
            manifest, adjacency, keep, project_deps, arrow
        )
    end
    return
end

# All nodes reachable from `roots` by following `adjacency`, restricted to `within`
function why_closure(roots, adjacency, within)
    closure = Set{UUID}()
    queue = collect(roots)
    while !isempty(queue)
        uuid = pop!(queue)
        (uuid in closure || !(uuid in within)) && continue
        push!(closure, uuid)
        append!(queue, get(adjacency, uuid, UUID[]))
    end
    return closure
end

function why(ctx::Context, pkgs::Vector{PackageSpec}; io::IO, workspace::Bool = false, forward::Bool = false, kwargs...)
    require_not_empty(pkgs, :why)

    manifest_resolve!(ctx.env.manifest, pkgs)
    project_deps_resolve!(ctx.env, pkgs)
    ensure_resolved(ctx, ctx.env.manifest, pkgs)

    manifest = ctx.env.manifest
    outgoing = Dict{UUID, Vector{UUID}}() # the dependencies of each package
    incoming = Dict{UUID, Vector{UUID}}() # the packages that depend on each package
    for (uuid, entry) in manifest
        outgoing[uuid] = collect(values(entry.deps))
        for dep_uuid in values(entry.deps)
            push!(get!(Vector{UUID}, incoming, dep_uuid), uuid)
        end
    end

    project_deps = Set(values(ctx.env.project.deps))
    if workspace
        for (_, project) in ctx.env.workspace
            union!(project_deps, values(project.deps))
        end
    end

    # Everything the project (transitively) depends on
    reachable = why_closure(project_deps, outgoing, keys(manifest))

    first = true
    for pkg in pkgs
        !first && println(io)
        first = false
        pkg.uuid in reachable || continue # not depended on by the project
        seen = Set{UUID}()
        if forward
            # Top-down: start at the direct dependencies and only follow edges that lead to the package
            ancestors = why_closure([pkg.uuid], incoming, reachable)
            roots = sort!(filter(in(ancestors), collect(project_deps)); by = u -> manifest[u].name)
            for root in roots
                why_print_tree!(io, seen, root, "  ", "  "; manifest, adjacency = outgoing, keep = in(ancestors), project_deps, arrow = "→")
            end
        else
            # Bottom-up: start at the package and show what depends on it
            why_print_tree!(io, seen, pkg.uuid, "  ", "  "; manifest, adjacency = incoming, keep = in(reachable), project_deps, arrow = "←")
        end
    end
    return
end


########
# Undo #
########

struct UndoSnapshot
    date::DateTime
    project::Types.Project
    manifest::Types.Manifest
end
mutable struct UndoState
    idx::Int
    entries::Vector{UndoSnapshot}
end
UndoState() = UndoState(0, UndoSnapshot[])
const undo_entries = Dict{String, UndoState}()
const max_undo_limit = 50
const saved_initial_snapshot = Ref(false)

function add_snapshot_to_undo(env = nothing)
    # only attempt to take a snapshot if there is
    # an active project to be found
    if env === nothing
        if Base.active_project() === nothing
            return
        else
            env = EnvCache()
        end
    end
    state = get!(undo_entries, env.project_file) do
        UndoState()
    end
    # Is the current state the same as the previous one, do nothing
    if !isempty(state.entries) && env.project == env.original_project && env.manifest.deps == env.original_manifest.deps
        return
    end
    snapshot = UndoSnapshot(now(), env.project, env.manifest)
    deleteat!(state.entries, 1:(state.idx - 1))
    pushfirst!(state.entries, snapshot)
    state.idx = 1

    return resize!(state.entries, min(length(state.entries), max_undo_limit))
end

undo(ctx = Context()) = redo_undo(ctx, :undo, 1)
redo(ctx = Context()) = redo_undo(ctx, :redo, -1)
function redo_undo(ctx, mode::Symbol, direction::Int)
    @assert direction == 1 || direction == -1
    state = get(undo_entries, ctx.env.project_file, nothing)
    state === nothing && pkgerror("no undo state for current project")
    state.idx == (mode === :redo ? 1 : length(state.entries)) && pkgerror("$mode: no more states left")

    state.idx += direction
    snapshot = state.entries[state.idx]
    ctx.env.manifest, ctx.env.project = snapshot.manifest, snapshot.project
    write_env(ctx.env; update_undo = false)
    return Operations.show_update(ctx.env, ctx.registries; io = ctx.io)
end


function setprotocol!(;
        domain::AbstractString = "github.com",
        protocol::Union{Nothing, AbstractString} = nothing
    )
    GitTools.setprotocol!(domain = domain, protocol = protocol)
    return nothing
end

@deprecate setprotocol!(proto::Union{Nothing, AbstractString}) setprotocol!(protocol = proto) false

function handle_package_input!(pkg::PackageSpec)
    if pkg.path !== nothing && pkg.url !== nothing
        pkgerror("Conflicting `path` and `url` in PackageSpec")
    end
    if pkg.repo.source !== nothing || pkg.repo.rev !== nothing || pkg.repo.subdir !== nothing
        pkgerror("`repo` is a private field of PackageSpec and should not be set directly")
    end
    # `url#rev` is only understood by the Pkg REPL; git ignores or rejects URL fragments
    source = something(pkg.url, pkg.path, Some(nothing))
    if source !== nothing && isurl(source) && occursin('#', source)
        url, rev = split(source, '#'; limit = 2)
        pkgerror(
            "`$source` is not a valid repository URL. To track a branch, tag or commit, ",
            "give it as `rev`: `url = \"$url\", rev = \"$rev\"`."
        )
    end
    pkg.repo = Types.GitRepo(
        rev = pkg.rev, source = pkg.url !== nothing ? pkg.url : pkg.path,
        subdir = pkg.subdir
    )
    pkg.path = nothing
    pkg.tree_hash = nothing
    if pkg.version === nothing
        pkg.version = VersionSpec()
    end
    # build metadata, e.g. `2024.2.0+0` of a JLL, is not part of version specifiers
    # so treat it as an exact version number
    if pkg.version isa AbstractString && occursin('+', pkg.version)
        v = tryparse(VersionNumber, pkg.version)
        v === nothing && pkgerror("invalid version `$(pkg.version)`: build metadata (`+...`) requires an exact version number")
        pkg.version = v
    end
    if !(pkg.version isa VersionNumber)
        pkg.version = VersionSpec(pkg.version)
    end
    return pkg.uuid = pkg.uuid isa String ? UUID(pkg.uuid) : pkg.uuid
end

"""
    auto_gc(on::Bool)

Enable or disable automatic garbage collection of packages and artifacts.
Return the previous state.
"""
function auto_gc(on::Bool)
    pstate = _auto_gc_enabled[]
    _auto_gc_enabled[] = on

    return pstate
end

"""
    readonly()

Return whether the current environment is readonly.
"""
function readonly(ctx::Context = Context())
    return ctx.env.project.readonly
end

"""
    readonly(on::Bool)

Enable or disable readonly mode for the current environment.
Return the previous state.
"""
function readonly(on::Bool, ctx::Context = Context())
    previous_state = ctx.env.project.readonly
    ctx.env.project.readonly = on
    Types.write_env(ctx.env; skip_readonly_check = true)

    mode_str = on ? "enabled" : "disabled"
    printpkgstyle(ctx.io, :Updated, "Readonly mode $mode_str for project at $(ctx.env.project_file)")

    return previous_state
end

end # module
