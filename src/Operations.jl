# This file is a part of Julia. License is MIT: https://julialang.org/license

module Operations

using Base: CacheFlags
using FileWatching: FileWatching
using UUIDs
using Random: randstring
import LibGit2, Dates, TOML

using ..Types, ..Resolve, ..PlatformEngines, ..GitTools, ..MiniProgressBars
import ..SATResolve
import ..depots, ..depots1, ..devdir, ..set_readonly, ..Types.PackageEntry
import ..Artifacts: ensure_artifact_installed, artifact_names, extract_all_hashes,
    artifact_exists, select_downloadable_artifacts, mv_temp_dir_retries
using Base.BinaryPlatforms
import ...Pkg
import ...Pkg: pkg_server, Registry, pathrepr, can_fancyprint, printpkgstyle, stderr_f, OFFLINE_MODE
import ...Pkg: UPDATED_REGISTRY_THIS_SESSION, RESPECT_SYSIMAGE_VERSIONS, should_autoprecompile
import ...Pkg: usable_io, discover_repo, create_cachedir_tag, manifest_rel_path

#########
# Utils #
#########

# Helper functions for yanked package checking
function is_pkgversion_yanked(uuid::UUID, version::VersionNumber, registries::Vector{Registry.RegistryInstance} = Registry.reachable_registries())
    for reg in registries
        reg_pkg = get(reg, uuid, nothing)
        if reg_pkg !== nothing
            info = Registry.registry_info(reg, reg_pkg)
            if haskey(info.version_info, version) && Registry.isyanked(info, version)
                return true
            end
        end
    end
    return false
end

function is_pkgversion_yanked(pkg::PackageSpec, registries::Vector{Registry.RegistryInstance} = Registry.reachable_registries())
    if pkg.uuid === nothing || pkg.version === nothing || !(pkg.version isa VersionNumber)
        return false
    end
    return is_pkgversion_yanked(pkg.uuid, pkg.version, registries)
end

function is_pkgversion_yanked(entry::PackageEntry, registries::Vector{Registry.RegistryInstance} = Registry.reachable_registries())
    if entry.version === nothing || !(entry.version isa VersionNumber)
        return false
    end
    return is_pkgversion_yanked(entry.uuid, entry.version, registries)
end

function get_pkg_deprecation_info(pkg::Union{PackageSpec, PackageEntry}, registries::Vector{Registry.RegistryInstance} = Registry.reachable_registries())
    pkg.uuid === nothing && return nothing
    for reg in registries
        reg_pkg = get(reg, pkg.uuid, nothing)
        if reg_pkg !== nothing
            info = Registry.registry_info(reg, reg_pkg)
            if Registry.isdeprecated(info)
                return info.deprecated
            end
        end
    end
    return nothing
end

function default_preserve()
    return if Base.get_bool_env("JULIA_PKG_PRESERVE_TIERED_INSTALLED", false)
        PRESERVE_TIERED_INSTALLED
    else
        PRESERVE_TIERED
    end
end

function find_installed(name::String, uuid::UUID, sha1::SHA1)
    slug_default = Base.version_slug(uuid, sha1)
    # 4 used to be the default so look there first
    for slug in (slug_default, Base.version_slug(uuid, sha1, 4))
        for depot in depots()
            path = abspath(depot, "packages", name, slug)
            ispath(path) && return path
        end
    end
    return abspath(depots1(), "packages", name, slug_default)
end

# The version slugs of every installed version of the package `name` across all depots.
# Checking a slug against this set is much cheaper than `find_installed` when many
# versions of a package have to be checked, as during an installed-only resolve.
function installed_version_slugs(name::String)
    slugs = Set{String}()
    for depot in depots()
        dir = joinpath(depot, "packages", name)
        isdir(dir) || continue
        union!(slugs, readdir(dir))
    end
    return slugs
end
function is_version_installed(slugs::Set{String}, uuid::UUID, sha1::SHA1)
    # 4 used to be the default slug length, see `find_installed`
    return Base.version_slug(uuid, sha1) in slugs || Base.version_slug(uuid, sha1, 4) in slugs
end

# more accurate name is `should_be_tracking_registered_version`
# the only way to know for sure is to key into the registries
tracking_registered_version(pkg::Union{PackageSpec, PackageEntry}, julia_version = VERSION) =
    !is_stdlib(pkg.uuid, julia_version) && pkg.path === nothing && pkg.repo.source === nothing


# Try to download all registries referenced in `ctx.env.manifest.registries`.
# Warn if some fail, but don't error (packages may still work with the registries we have).
function ensure_manifest_registries!(ctx::Context)
    OFFLINE_MODE[] && return
    manifest_regs = ctx.env.manifest.registries
    isempty(manifest_regs) && return

    regs_by_uuid = Dict(reg.uuid => reg for reg in ctx.registries)
    missing = ManifestRegistryEntry[]
    for entry in values(manifest_regs)
        reg = get(regs_by_uuid, entry.uuid, nothing)
        if reg === nothing
            push!(missing, entry)
        end
    end

    isempty(missing) && return

    # Try to install missing registries that have URLs
    specs = Registry.RegistrySpec[]
    for entry in missing
        if entry.url !== nothing
            push!(specs, Registry.RegistrySpec(uuid = entry.uuid, url = entry.url))
        end
    end

    if !isempty(specs)
        try
            Registry.add(specs; io = ctx.io)
            copy!(ctx.registries, Registry.reachable_registries())
        catch e
            # Warn but don't error - packages may still work with available registries
            @warn "Failed to install some registries from manifest" exception = (e, catch_backtrace())
        end
    end

    return
end

function source_path(manifest_file::String, pkg::Union{PackageSpec, PackageEntry}, julia_version = VERSION)
    return pkg.tree_hash !== nothing ? find_installed(pkg.name, pkg.uuid, pkg.tree_hash) :
        pkg.path !== nothing ? normpath(joinpath(dirname(manifest_file), pkg.path)) :
        # a stdlib tracking a repo (a `[sources]` url) lives in the checkout of that repo,
        # which is `nothing` until the repo has been fetched, not the bundled stdlib
        pkg.repo.source !== nothing ? nothing :
        is_or_was_stdlib(pkg.uuid, julia_version) ? Types.stdlib_path(pkg.name) :
        nothing
end

#TODO rename
function load_version(version, fixed, preserve::PreserveLevel)
    if version === nothing
        return VersionSpec() # some stdlibs dont have a version
    elseif fixed
        return version # dont change state if a package is fixed
    elseif preserve == PRESERVE_ALL || preserve == PRESERVE_ALL_INSTALLED || preserve == PRESERVE_DIRECT
        return something(version, VersionSpec())
    elseif preserve == PRESERVE_SEMVER && version != VersionSpec()
        return Types.semver_spec("$(version.major).$(version.minor).$(version.patch)")
    elseif preserve == PRESERVE_NONE
        return VersionSpec()
    end
end

function merge_pkg_source!(pkg::PackageSpec, path::Union{Nothing, String}, repo::GitRepo)
    if pkg.path === nothing && path !== nothing
        pkg.path = path
    elseif pkg.repo.source === nothing && repo.source !== nothing
        pkg.repo.source = repo.source
    end
    if pkg.repo.rev === nothing && repo.rev !== nothing
        pkg.repo.rev = repo.rev
    end
    if pkg.repo.subdir === nothing && repo.subdir !== nothing
        pkg.repo.subdir = repo.subdir
    end
    return
end
merge_pkg_source!(target::PackageSpec, source::PackageSpec) =
    merge_pkg_source!(target, source.path, source.repo)

# The projects of a workspace share one manifest, so they should agree on the `[sources]` of a
# dependency they have in common. Warn when they do not: only the first source is used (#4590).
function check_workspace_sources(env::EnvCache)
    isempty(env.workspace) && return
    seen = Dict{UUID, Tuple{String, Project, Union{Nothing, String}, GitRepo}}()
    for (project_file, project) in Iterators.flatten(((env.project_file => env.project,), env.workspace))
        for (name, uuid) in project.deps
            haskey(project.sources, name) || continue
            path, repo = get_path_repo(project, project_file, env.manifest_file, name)
            path === nothing || (path = normpath(path))
            prev = get(seen, uuid, nothing)
            if prev === nothing
                seen[uuid] = (project_file, project, path, repo)
                continue
            end
            prev_file, prev_project, prev_path, prev_repo = prev
            differ(a, b) = a !== nothing && b !== nothing && a != b
            if differ(prev_path, path) || differ(prev_repo.source, repo.source) ||
                    differ(prev_repo.rev, repo.rev) || differ(prev_repo.subdir, repo.subdir) ||
                    (prev_path !== nothing && repo.source !== nothing) || (path !== nothing && prev_repo.source !== nothing)
                fmt(p) = join(("$k = $(repr(v))" for (k, v) in sort!(collect(p.sources[name]))), ", ")
                @warn """Projects of the workspace have conflicting `[sources]` for package `$name`:
                  $prev_file: {$(fmt(prev_project))}
                  $project_file: {$(fmt(project))}
                Using the one in $prev_file."""
            end
        end
    end
    return
end

# The `[sources]` entry for a dependency: the one of the active project or else the first one
# of the other workspace projects, the same order as in `check_workspace_sources`. None for a
# package that is itself a workspace project, since the workspace already locates it.
function workspace_source(env::EnvCache, name::String, uuid::UUID)
    projects = Iterators.flatten(((env.project_file => env.project,), env.workspace))
    any(((_, project),) -> project.uuid == uuid, projects) && return nothing, GitRepo()
    for (project_file, project) in projects
        haskey(project.sources, name) && get(project.deps, name, nothing) == uuid || continue
        return get_path_repo(project, project_file, env.manifest_file, name)
    end
    return nothing, GitRepo()
end

# A path in the `[sources]` of any workspace project takes precedence over the manifest, which
# may be stale. Changed repo sources have to be fetched, which `up_resolve!` does.
function apply_workspace_path_sources!(env::EnvCache, pkgs)
    for pkg in pkgs
        path, _ = workspace_source(env, pkg.name, pkg.uuid)
        path === nothing && continue
        pkg.path = path
        pkg.repo = GitRepo()
        pkg.tree_hash = nothing
    end
    return
end

function load_direct_deps(
        env::EnvCache, pkgs::Vector{PackageSpec} = PackageSpec[];
        preserve::PreserveLevel = PRESERVE_DIRECT
    )
    pkgs_direct = load_project_deps(env.project, env.project_file, env.manifest, env.manifest_file, pkgs; preserve)

    for (path, project) in env.workspace
        append!(pkgs_direct, load_project_deps(project, path, env.manifest, env.manifest_file, pkgs; preserve))
    end

    # Merge source information for dependencies shared by workspace projects.
    first_idx = Dict{UUID, Int}()
    deduped = PackageSpec[]
    for pkg in pkgs_direct
        idx = get(first_idx, pkg.uuid, nothing)
        if isnothing(idx)
            push!(deduped, pkg)
            first_idx[pkg.uuid] = length(deduped)
        else
            merge_pkg_source!(deduped[idx], pkg) # conflicts are warned about in `check_workspace_sources`
        end
    end

    apply_workspace_path_sources!(env, deduped)

    return vcat(pkgs, deduped)
end

function load_project_deps(
        project::Project, project_file::String, manifest::Manifest, manifest_file::String, pkgs::Vector{PackageSpec} = PackageSpec[];
        preserve::PreserveLevel = PRESERVE_DIRECT
    )
    pkgs_direct = PackageSpec[]
    existing_uuids = Set{UUID}(pkg.uuid for pkg in pkgs if !isnothing(pkg.uuid))
    if !isnothing(project.name) && !isnothing(project.uuid) && !(project.uuid in existing_uuids)
        path = Types.relative_project_path(manifest_file, dirname(project_file))
        pkg = PackageSpec(; name = project.name, uuid = project.uuid, version = project.version, path)
        push!(pkgs_direct, pkg)
    end

    for (name::String, uuid::UUID) in project.deps
        uuid in existing_uuids && continue
        path, repo = get_path_repo(project, project_file, manifest_file, name)
        entry = manifest_info(manifest, uuid)
        if entry === nothing
            push!(pkgs_direct, PackageSpec(; uuid, name, path, repo))
            continue
        end
        # `[sources]` takes precedence over the manifest, which may be stale: a path source
        # discards a recorded tree hash and repo, a repo source discards a recorded path.
        tree_hash = entry.tree_hash
        if path !== nothing
            tree_hash = nothing
            repo = GitRepo()
        else
            repo == GitRepo() && (repo = entry.repo)
            repo.source === nothing && (path = entry.path)
        end
        push!(
            pkgs_direct, PackageSpec(;
                uuid, name, path, repo, tree_hash,
                pinned = entry.pinned,
                version = load_version(entry.version, isfixed(entry), preserve),
            )
        )
    end
    return pkgs_direct
end

function load_manifest_deps(
        manifest::Manifest, pkgs::Vector{PackageSpec} = PackageSpec[];
        preserve::PreserveLevel = PRESERVE_ALL
    )
    pkgs = copy(pkgs)
    seen_uuids = Set{UUID}(pkg.uuid for pkg in pkgs if !isnothing(pkg.uuid))
    for (uuid, entry) in manifest
        uuid in seen_uuids && continue
        push!(
            pkgs, PackageSpec(
                uuid = uuid,
                name = entry.name,
                path = entry.path,
                pinned = entry.pinned,
                repo = entry.repo,
                tree_hash = entry.tree_hash, # TODO should tree_hash be changed too?
                version = load_version(entry.version, isfixed(entry), preserve),
            )
        )
        push!(seen_uuids, uuid)
    end
    return pkgs
end

# Add the pinned packages of `manifest` that are not in `pkgs`, at their pinned version.
# A pin holds for an indirect dependency too, but a resolve of only the project's direct
# dependencies would be free to upgrade it and drop the pin (#4923).
function append_pinned_manifest_deps!(pkgs::Vector{PackageSpec}, manifest::Manifest)
    seen_uuids = Set{UUID}(pkg.uuid for pkg in pkgs if !isnothing(pkg.uuid))
    for (uuid, entry) in manifest
        entry.pinned && !(uuid in seen_uuids) || continue
        push!(
            pkgs, PackageSpec(;
                uuid,
                name = entry.name,
                path = entry.path,
                pinned = true,
                repo = entry.repo,
                tree_hash = entry.tree_hash,
                version = load_version(entry.version, true, PRESERVE_ALL),
            )
        )
    end
    return pkgs
end

function load_all_deps(
        env::EnvCache, pkgs::Vector{PackageSpec} = PackageSpec[];
        preserve::PreserveLevel = PRESERVE_ALL
    )
    pkgs = load_manifest_deps(env.manifest, pkgs; preserve = preserve)
    # Project sources override the manifest only for the declared dependency.
    project = env.project
    for pkg in pkgs
        source_uuid = get(project.deps, pkg.name, get(project.extras, pkg.name, nothing))
        source_uuid !== nothing && source_uuid == pkg.uuid || continue
        path, repo = get_path_repo(project, env.project_file, env.manifest_file, pkg.name)
        if path !== nothing
            # Path from [sources] takes precedence - clear tree_hash and repo from manifest
            pkg.tree_hash = nothing
            pkg.repo = GitRepo()  # Clear any repo info
            pkg.path = path
        end
        if repo.source !== nothing
            # Repo from [sources] takes precedence - clear path from manifest
            pkg.path = nothing
            pkg.repo.source = repo.source
        end
        if repo.rev !== nothing
            pkg.repo.rev = repo.rev
        end
    end
    return load_direct_deps(env, pkgs; preserve = preserve)
end

function load_all_deps_loadable(env::EnvCache)
    deps = load_all_deps(env)
    keep = Set{UUID}(values(env.project.deps))
    prune_deps(env.manifest, keep)
    filtered = filter(pkg -> pkg.uuid in keep, deps)
    return filtered
end


function is_instantiated(env::EnvCache, workspace::Bool = false; platform = HostPlatform())::Bool
    # Load everything
    if workspace
        pkgs = Operations.load_all_deps(env)
    else
        pkgs = Operations.load_all_deps_loadable(env)
    end
    # If the top-level project is a package, ensure it is instantiated as well
    if env.pkg !== nothing
        # Top-level project may already be in the manifest (cyclic deps)
        # so only add it if it isn't there
        idx = findfirst(x -> x.uuid == env.pkg.uuid, pkgs)
        if idx === nothing
            push!(pkgs, Types.PackageSpec(name = env.pkg.name, uuid = env.pkg.uuid, version = env.pkg.version, path = dirname(env.project_file)))
        end
    end
    # Make sure all sources exist before running any artifact selector, since a selector
    # may load a dependency whose source or artifacts are missing.
    for pkg in pkgs
        sourcepath = source_path(env.manifest_file, pkg)
        sourcepath === nothing && return false
        isdir(sourcepath) || return false
    end
    # Make sure artifacts exist, including those of the project even if it is not a package
    pkg_info = artifact_package_info(env, [pkg.uuid => pkg for pkg in pkgs])
    for info in pkg_info
        info.has_selector && continue
        check_artifacts_downloaded(info.root; platform) || return false
    end
    # Run selectors in dependency order and stop at the first missing artifact, so a
    # selector never runs while a dependency it may load cannot initialize.
    levels = selector_levels(env, pkg_info)
    isempty(levels) && return true
    env_key = selector_env_key(env)
    for level in levels
        for info in level
            check_artifacts_downloaded(
                info.root; platform, selector_project = env.project_file, env_key
            ) || return false
        end
    end
    return true
end

function update_manifest!(env::EnvCache, pkgs::Vector{PackageSpec}, deps_map, @nospecialize(julia_version::Union{VersionNumber, Nothing}), registries::Vector{Registry.RegistryInstance})
    manifest = env.manifest
    empty!(manifest)

    # Determine which registries are used by tracking packages
    used_registry_uuids = Set{UUID}()
    pkg_to_registries = Dict{UUID, Vector{UUID}}()

    for pkg in pkgs
        if tracking_registered_version(pkg, julia_version)
            # Find all registries that have this package version
            pkg_reg_uuids = UUID[]
            for reg in registries
                reg_pkg = get(reg, pkg.uuid, nothing)
                reg_pkg === nothing && continue
                pkg_info = Registry.registry_info(reg, reg_pkg)
                version_info = get(pkg_info.version_info, pkg.version, nothing)
                version_info === nothing && continue
                push!(pkg_reg_uuids, reg.uuid)
                push!(used_registry_uuids, reg.uuid)
            end
            if !isempty(pkg_reg_uuids)
                pkg_to_registries[pkg.uuid] = pkg_reg_uuids
            end
        end
    end

    # Build registry entries and name map for used registries only
    uuid_to_name = Dict{UUID, String}()
    registry_entries = Dict{String, ManifestRegistryEntry}()
    for reg in registries
        reg.uuid in used_registry_uuids || continue
        reg_name = getfield(reg, :name)
        uuid_to_name[reg.uuid] = reg_name
        registry_entries[reg_name] = ManifestRegistryEntry(
            id = reg_name,
            uuid = reg.uuid,
            url = getfield(reg, :repo),
        )
    end

    # Build package entries
    for pkg in pkgs
        entry = PackageEntry()
        entry.name = pkg.name
        # PackageEntry requires version::Union{VersionNumber, Nothing}
        # pkg.version may be a VersionSpec in some cases (e.g., when freeing a package)
        # so we convert non-VersionNumber values to nothing
        version = pkg.version
        entry.version = version isa VersionNumber ? version : nothing
        entry.pinned = pkg.pinned
        entry.tree_hash = pkg.tree_hash
        entry.path = pkg.path
        entry.repo = pkg.repo
        entry.uuid = pkg.uuid
        if is_stdlib(pkg.uuid, julia_version)
            # Only set stdlib versions for versioned (external) stdlibs
            entry.version = stdlib_version(pkg.uuid, julia_version)
        end
        entry.deps = deps_map[pkg.uuid]

        # Convert registry UUIDs to names
        if haskey(pkg_to_registries, pkg.uuid)
            reg_names = String[]
            for reg_uuid in pkg_to_registries[pkg.uuid]
                if haskey(uuid_to_name, reg_uuid)
                    push!(reg_names, uuid_to_name[reg_uuid])
                end
            end
            entry.registries = reg_names
        end

        env.manifest[pkg.uuid] = entry
    end
    prune_manifest(env)

    env.manifest.registries = registry_entries
    # Write the manifest the way the Pkg of the Julia version it was resolved for does
    env.manifest.manifest_format = Types.manifest_format_for(julia_version)
    return record_project_hash(env, julia_version)
end

const OLDEST_EDITION = VersionNumber(Base.OLDEST_EDITION...)

"""
    get_project_edition(p::Project) -> VersionNumber

Extract the edition from a Project.

This function determines which edition of Julia a package uses, following
this precedence order:

1. If `julia.edition` (or `syntax.julia_version`, its old name) is present in the
   Project.toml, use that value
2. If `compat.julia` is specified, use the minimum version from the compat range
3. Otherwise, default to the oldest edition.

This information is used to populate the `julia.edition` field in the
Manifest.toml, allowing Base's loading system to parse each package with the
correct edition.
"""
function get_project_edition(p::Project)::VersionNumber
    # First check the julia.edition entry of the project file
    if p.julia_edition !== nothing
        return p.julia_edition
    end

    # If not found, default to minimum(compat["julia"])
    if haskey(p.compat, "julia")
        julia_compat = p.compat["julia"]
        # Get the minimum version from the first range
        if !isempty(julia_compat.val.ranges)
            first_range = first(julia_compat.val.ranges)
            lower_bound = first_range.lower
            return VersionNumber(lower_bound.t[1], lower_bound.t[2], lower_bound.t[3])
        end
    end

    # Finally, if neither of those are set, default to the oldest edition
    return OLDEST_EDITION
end

# This has to be done after the packages have been downloaded
# since we need access to the Project file to read the information
# about extensions
# TODO: the registry could record this so that no download is needed (https://github.com/JuliaLang/Pkg.jl/issues/4833)
function fixups_from_projectfile!(ctx::Context; tmpdir::Union{Nothing, String} = nothing, skip::Set{UUID} = Set{UUID}())
    env = ctx.env
    for pkg in values(env.manifest)
        pkg.uuid in skip && continue
        if ctx.julia_version !== VERSION && is_stdlib(pkg.uuid, ctx.julia_version)
            # Special handling for non-current julia_version resolving given the source for historical stdlibs
            # isn't available at this stage as Pkg thinks it should not be needed, so rely on STDLIBS_BY_VERSION
            stdlibs = Types.get_last_stdlibs(ctx.julia_version)
            p = stdlibs[pkg.uuid]
            pkg.weakdeps = Dict{String, Base.UUID}(stdlibs[uuid].name => uuid for uuid in p.weakdeps)
            # pkg.exts = p.exts # TODO: STDLIBS_BY_VERSION doesn't record this
            # Until it does, keep the extensions and edition of an entry that kept its version
            old = manifest_info(env.original_manifest, pkg.uuid)
            if old !== nothing && old.version == pkg.version
                pkg.exts = old.exts
                pkg.julia_edition = old.julia_edition
            end
            # pkg.entryfile = p.entryfile # TODO: STDLIBS_BY_VERSION doesn't record this
            for (name, uuid) in pkg.weakdeps
                if !(uuid in p.deps)
                    delete!(pkg.deps, name)
                end
            end
        else
            # normal mode based on project files.
            # isfile_casesenstive within locate_project_file used to error on Windows if given a
            # relative path so abspath it to be extra safe https://github.com/JuliaLang/julia/pull/55220
            sourcepath = source_path(env.manifest_file, pkg)
            if tmpdir !== nothing && sourcepath !== nothing && !ispath(sourcepath)
                sourcepath = joinpath(tmpdir, "packages", string(pkg.uuid))
            end
            if sourcepath === nothing
                pkgerror("could not find source path for package $(pkg.name) based on manifest $(env.manifest_file)")
            end
            project_file = Base.locate_project_file(abspath(sourcepath))
            if project_file isa String && isfile(project_file)
                p = Types.read_project(project_file)
                pkg.weakdeps = p.weakdeps
                pkg.exts = p.exts
                pkg.entryfile = p.entryfile
                pkg.julia_edition = get_project_edition(p)

                for (name, _) in p.weakdeps
                    if !haskey(p.deps, name)
                        delete!(pkg.deps, name)
                    end
                end
            end
        end
    end
    return prune_manifest(env)
end

# The lower bound of a package version's julia compat in the registry, which is where its edition
# comes from when the package does not set one.
function registry_julia_compat_lower(registries::Vector{Registry.RegistryInstance}, uuid::UUID, version::VersionNumber)
    for reg in registries
        reg_pkg = get(reg, uuid, nothing)
        reg_pkg === nothing && continue
        info = Registry.registry_info(reg, reg_pkg)
        haskey(info.version_info, version) || continue
        spec = Registry.query_compat_for_version(info, version, JULIA_UUID)
        (spec === nothing || spec == VersionSpec()) && return nothing
        lower = first(spec.ranges).lower
        return VersionNumber(lower.t[1], lower.t[2], lower.t[3])
    end
    return nothing
end

# An unchanged entry can keep what the previous manifest recorded from the package's project file.
# Only a Pkg that records the edition records all of it. The edition can also default to the Julia
# version that wrote the manifest, so it is only kept if it is the julia compat bound it would
# otherwise come from, or if it is the edition it would default to now.
function reuse_project_info!(ctx::Context)
    reused = Set{UUID}()
    for (uuid, entry) in ctx.env.manifest
        tracking_registered_version(entry, ctx.julia_version) || continue
        entry.version isa VersionNumber || continue
        old_entry = manifest_info(ctx.env.original_manifest, uuid)
        old_entry === nothing && continue
        edition = old_entry.julia_edition
        (old_entry.tree_hash == entry.tree_hash && edition !== nothing) || continue
        edition == OLDEST_EDITION ||
            edition == registry_julia_compat_lower(ctx.registries, uuid, entry.version) || continue
        entry.weakdeps = copy(old_entry.weakdeps)
        entry.exts = copy(old_entry.exts)
        entry.entryfile = old_entry.entryfile
        entry.julia_edition = old_entry.julia_edition
        for name in keys(entry.weakdeps)
            haskey(old_entry.deps, name) || delete!(entry.deps, name)
        end
        push!(reused, uuid)
    end
    return reused
end

# Sources that are not installed are only needed for their project files, so they are
# downloaded to a temporary directory and not kept.
# TODO: read this from the registry instead, once it records it (https://github.com/JuliaLang/Pkg.jl/issues/4833)
function lazy_fixups_from_projectfile!(ctx::Context)
    reused = reuse_project_info!(ctx)
    return mktempdir() do tmpdir
        pkgs = [entry for entry in values(ctx.env.manifest) if !(entry.uuid in reused)]
        download_source(ctx, pkgs; readonly = false, tmpdir)
        fixups_from_projectfile!(ctx; tmpdir, skip = reused)
    end
end

####################
# Registry Loading #
####################

function load_tree_hash!(
        registries::Vector{Registry.RegistryInstance},
        pkg::PackageSpec,
        julia_version,
    )
    if is_stdlib(pkg.uuid, julia_version) && pkg.tree_hash !== nothing && pkg.repo.source === nothing
        # manifests from newer julia versions might have stdlibs that are upgradable (FORMER_STDLIBS)
        # that have tree_hash recorded, which we need to clear for this version where they are not upgradable
        # given regular stdlibs don't have tree_hash recorded
        pkg.tree_hash = nothing
        return pkg
    end
    tracking_registered_version(pkg, julia_version) || return pkg
    hash = nothing
    for reg in registries
        reg_pkg = get(reg, pkg.uuid, nothing)
        reg_pkg === nothing && continue
        pkg_info = Registry.registry_info(reg, reg_pkg)
        version_info = get(pkg_info.version_info, pkg.version, nothing)
        version_info === nothing && continue
        hash′ = version_info.git_tree_sha1
        if hash !== nothing
            hash == hash′ || pkgerror("hash mismatch in registries for $(pkg.name) at version $(pkg.version)")
        end
        hash = hash′
    end
    pkg.tree_hash = hash
    return pkg
end

#######################################
# Dependency gathering and resolution #
#######################################
get_compat(proj::Project, name::String) = haskey(proj.compat, name) ? proj.compat[name].val : Types.VersionSpec()
get_compat_str(proj::Project, name::String) = haskey(proj.compat, name) ? proj.compat[name].str : nothing
get_compat_override(proj::Project, name::String) = haskey(proj.compat_overrides, name) ? proj.compat_overrides[name].val : nothing

# Helper to check if compat is compatible with a non-upgradable stdlib, warn if not, and return appropriate VersionSpec
function check_stdlib_compat(name::String, uuid::UUID, compat::VersionSpec, project::Project, project_file::String, julia_version)
    is_stdlib(uuid) && !(uuid in Types.UPGRADABLE_STDLIBS_UUIDS) || return compat

    stdlib_ver = stdlib_version(uuid, julia_version)
    stdlib_ver === nothing && return compat
    isempty(compat) && return compat
    stdlib_ver in compat && return compat

    compat_str = get_compat_str(project, name)
    if compat_str !== nothing
        suggested_compat = string(compat_str, ", ", stdlib_ver.major == 0 ? string(stdlib_ver.major, ".", stdlib_ver.minor) : string(stdlib_ver.major))
        @warn """Ignoring incompatible compat entry `$name = $(repr(compat_str))` in $(repr(project_file)).
        $name is a non-upgradable standard library with version $stdlib_ver in the current Julia version.
        Fix by setting compat to $(repr(suggested_compat)) to mark support of the current version $stdlib_ver.""" maxlog = 1
    end
    return VersionSpec("*")
end

# Get compat for a dependency, checking if it's a non-upgradable stdlib and warning if incompatible
function get_compat_with_stdlib_check(project::Project, project_file::String, name::String, uuid::UUID, julia_version)
    compat = get_compat(project, name)
    return check_stdlib_compat(name, uuid, compat, project, project_file, julia_version)
end

function set_compat(proj::Project, name::String, compat::String)
    semverspec = Types.semver_spec(compat, throw = false)
    isnothing(semverspec) && return false
    proj.compat[name] = Types.Compat(semverspec, compat)
    return true
end
function set_compat(proj::Project, name::String, ::Nothing)
    delete!(proj.compat, name)
    return true
end

function reset_all_compat!(proj::Project)
    for name in keys(proj.compat)
        compat = proj.compat[name]
        if compat.val != Types.semver_spec(compat.str)
            proj.compat[name] = Types.Compat(Types.semver_spec(compat.str), compat.str)
        end
    end
    return nothing
end

function collect_project(
        @nospecialize(pkg::Union{PackageSpec, Nothing}), path::String, manifest_file::String, @nospecialize(julia_version::Union{VersionNumber, Nothing});
        # For projects that are loaded into the env (the active project and the workspace
        # members) the caller passes the in-memory project and its file, since the project
        # may have modifications that have not been written to disk yet.
        @nospecialize(loaded::Union{Nothing, Tuple{String, Project}} = nothing)
    )
    deps = PackageSpec[]
    weakdeps = Set{UUID}()
    project_file, project = if loaded === nothing
        file = projectfile_path(path; strict = true)
        file, file === nothing ? Project() : read_project(file)
    else
        loaded
    end
    julia_compat = get_compat(project, "julia")
    if !isnothing(julia_compat) && !isnothing(julia_version) && !(julia_version in julia_compat)
        pkgerror("julia version requirement for package at `$path` not satisfied: compat entry \"julia = $(get_compat_str(project, "julia"))\" does not include Julia version $julia_version")
    end
    # A `[compat-overrides]` entry replaces every other constraint on the package, including the
    # project's own `[compat]`. Only the projects loaded into the environment apply theirs.
    function constraint(name, uuid)
        override = loaded === nothing ? nothing : get_compat_override(project, name)
        override === nothing || return override
        return get_compat_with_stdlib_check(project, something(project_file, path), name, uuid, julia_version)
    end
    for (name, uuid) in project.deps
        dep_path, repo = get_path_repo(project, project_file, manifest_file, name)
        push!(deps, PackageSpec(name = name, uuid = uuid, version = constraint(name, uuid), path = dep_path, repo = repo))
    end
    for (name, uuid) in project.weakdeps
        push!(deps, PackageSpec(name, uuid, constraint(name, uuid)))
        push!(weakdeps, uuid)
    end
    # `[compat]` for an `[extras]` package of a loaded project constrains it if it is in
    # the environment (e.g. as an indirect dependency) without adding it: a weak requirement.
    if loaded !== nothing
        for (name, uuid) in project.extras
            (haskey(project.deps, name) || haskey(project.weakdeps, name)) && continue
            haskey(project.compat, name) || continue
            vspec = get_compat_with_stdlib_check(project, something(project_file, path), name, uuid, julia_version)
            push!(deps, PackageSpec(name, uuid, vspec))
            push!(weakdeps, uuid)
        end
    end
    if pkg !== nothing
        if project.version !== nothing
            pkg.version = project.version
        else
            # @warn("project file for $(pkg.name) is missing a `version` entry")
            pkg.version = VersionNumber(0)
        end
    end
    return deps, weakdeps
end

is_tracking_path(pkg) = pkg.path !== nothing
is_tracking_repo(pkg) = (pkg.repo.source !== nothing || pkg.repo.rev !== nothing)
is_tracking_registry(pkg) = !is_tracking_path(pkg) && !is_tracking_repo(pkg)
isfixed(pkg) = !is_tracking_registry(pkg) || pkg.pinned

function collect_developed!(env::EnvCache, pkg::PackageSpec, developed::Vector{PackageSpec}, seen::Set{UUID} = Set{UUID}(p.uuid for p in developed if !isnothing(p.uuid)))
    source = source_path(env.manifest_file, pkg)
    source_env = EnvCache(projectfile_path(source))
    pkgs = load_project_deps(source_env.project, source_env.project_file, source_env.manifest, source_env.manifest_file)
    for pkg in pkgs
        if pkg.uuid in seen
            continue
        end
        if is_tracking_path(pkg)
            # normalize path
            # TODO: If path is collected from project, it is relative to the project file
            # otherwise relative to manifest file....
            pkg.path = Types.relative_project_path(
                env.manifest_file,
                source_path(source_env.manifest_file, pkg)
            )
            push!(developed, pkg)
            push!(seen, pkg.uuid)
            collect_developed!(env, pkg, developed, seen)
        elseif is_tracking_repo(pkg)
            push!(developed, pkg)
            push!(seen, pkg.uuid)
        end
    end
    return
end

function collect_developed(env::EnvCache, pkgs::Vector{PackageSpec})
    developed = PackageSpec[]
    seen = Set{UUID}()
    for pkg in filter(is_tracking_path, pkgs)
        collect_developed!(env, pkg, developed, seen)
    end
    return developed
end

function collect_fixed!(
        env::EnvCache, pkgs::Vector{PackageSpec}, names::Dict{UUID, String}, @nospecialize(julia_version::Union{VersionNumber, Nothing});
        # A `[sources]` entry in a dependency's project file must not take over such a
        # package for which the environment already has a source for, see #4750.
        env_uuids::Set{UUID} = Set{UUID}(),
        # Whether a git-tracked package whose source is not installed may be fetched.
        fetch_sources::Bool = true
    )
    deps_map = Dict{UUID, Vector{PackageSpec}}()
    weak_map = Dict{UUID, Set{UUID}}()

    # The active project and the workspace projects are already loaded into the env and may
    # have unwritten modifications (e.g. a dep that `add` just recorded), so their deps must
    # be read from memory rather than from their project files.
    loaded_projects = Dict{UUID, Tuple{String, Project}}(Types.project_uuid(env) => (env.project_file, env.project))
    for (project_file, project) in env.workspace
        loaded_projects[Types.project_uuid(project, project_file)] = (project_file, project)
    end

    uuid = Types.project_uuid(env)
    deps, weakdeps = collect_project(env.pkg, dirname(env.project_file), env.manifest_file, julia_version; loaded = loaded_projects[uuid])
    deps_map[uuid] = deps
    weak_map[uuid] = weakdeps
    names[uuid] = env.pkg === nothing ? "project" : env.pkg.name

    for (project_file, project) in env.workspace
        uuid = Types.project_uuid(project, project_file)
        pkg = project.name === nothing ? nothing : PackageSpec(name = project.name, uuid = uuid)
        deps, weakdeps = collect_project(pkg, dirname(project_file), env.manifest_file, julia_version; loaded = (project_file, project))
        deps_map[uuid] = deps
        weak_map[uuid] = weakdeps
        names[uuid] = project.name === nothing ? "project" : project.name
    end

    pkg_queue = collect(pkgs)
    pkg_by_uuid = Dict{UUID, PackageSpec}()
    for pkg in pkgs
        pkg.uuid === nothing && continue
        pkg_by_uuid[pkg.uuid] = pkg
    end
    new_fixed_pkgs = PackageSpec[]
    seen = Set{UUID}(keys(pkg_by_uuid))
    union!(seen, env_uuids)
    while !isempty(pkg_queue)
        pkg = popfirst!(pkg_queue)
        pkg.uuid === nothing && continue
        # add repo package if necessary
        source = source_path(env.manifest_file, pkg)
        path = source
        if (path === nothing || !isdir(path)) && (pkg.repo.rev !== nothing || pkg.repo.source !== nothing)
            # ensure revved package is installed
            # pkg.tree_hash is set in here
            fetch_sources || pkgerror("the source of package $(err_rep(pkg)) is not installed")
            Types.handle_repo_add!(Types.Context(env = env), pkg)
            # Recompute path
            path = source_path(env.manifest_file, pkg)
        end
        if !isdir(path)
            # Find which packages depend on this missing package for better error reporting
            dependents = String[]
            for (dep_uuid, dep_entry) in env.manifest.deps
                if pkg.uuid in values(dep_entry.deps) || pkg.uuid in values(dep_entry.weakdeps)
                    push!(dependents, dep_entry.name === nothing ? "unknown package [$dep_uuid]" : dep_entry.name)
                end
            end

            error_msg = "expected package $(err_rep(pkg)) to exist at path `$path`"
            error_msg *= "\n\nThis package is referenced in the manifest file: $(env.manifest_file)"

            if !isempty(dependents)
                if length(dependents) == 1
                    error_msg *= "\nIt is required by: $(dependents[1])"
                else
                    error_msg *= "\nIt is required by:\n$(join(["  - $dep" for dep in dependents], "\n"))"
                end
            end
            # An operation that repairs only one of several missing packages fails because of the others,
            # so report all of them (#3233)
            missing_pkgs = PackageSpec[]
            for (uuid, entry) in env.manifest
                (uuid == pkg.uuid || entry.path === nothing) && continue
                # `[sources]` takes precedence over the manifest, which may be stale
                project_path, _ = get_path_repo(env.original_project, env.project_file, env.manifest_file, entry.name)
                missing_pkg = PackageSpec(; name = entry.name, uuid, path = something(project_path, entry.path))
                isdir(source_path(env.manifest_file, missing_pkg)) || push!(missing_pkgs, missing_pkg)
            end
            if isempty(missing_pkgs)
                error_msg *= "\n\nRestore the package at that path or, if it is registered, track a registered version \
                    with `pkg> free $(pkg.name)`. To remove it and the packages that require it, use `pkg> rm --manifest $(pkg.name)`."
            else
                sort!(missing_pkgs; by = missing_pkg -> missing_pkg.name)
                error_msg *= "\n\nThe manifest also has other packages whose path does not exist:"
                for missing_pkg in missing_pkgs
                    error_msg *= "\n  - $(err_rep(missing_pkg)) at `$(source_path(env.manifest_file, missing_pkg))`"
                end
                names_str = join([pkg.name; [missing_pkg.name for missing_pkg in missing_pkgs]], " ")
                error_msg *= "\n\nRestore the packages at those paths or repair all of them in one command: \
                    `pkg> dev <path1> <path2> ...` with their new paths or, if they are registered, `pkg> free $names_str`. \
                    To remove them and the packages that require them, use `pkg> rm --manifest $names_str`."
            end
            pkgerror(error_msg)
        end
        deps, weakdeps = collect_project(pkg, path, env.manifest_file, julia_version; loaded = get(loaded_projects, pkg.uuid, nothing))
        deps_map[pkg.uuid] = deps
        weak_map[pkg.uuid] = weakdeps
        for dep in deps
            names[dep.uuid] = dep.name
            dep_uuid = dep.uuid
            if !is_tracking_registry(dep) && dep_uuid !== nothing && !(dep_uuid in seen)
                # Only recursively collect path sources if the path actually exists
                # Repo sources (with URL/rev) are always collected
                if is_tracking_path(dep)
                    dep_source = source_path(env.manifest_file, dep)
                    if dep_source !== nothing && isdir(dep_source)
                        push!(pkg_queue, dep)
                        push!(new_fixed_pkgs, dep)
                        pkg_by_uuid[dep_uuid] = dep
                        push!(seen, dep_uuid)
                    end
                else
                    # Repo source - always add to queue
                    push!(pkg_queue, dep)
                    push!(new_fixed_pkgs, dep)
                    pkg_by_uuid[dep_uuid] = dep
                    push!(seen, dep_uuid)
                end
            elseif dep_uuid !== nothing && !haskey(pkg_by_uuid, dep_uuid)
                pkg_by_uuid[dep_uuid] = dep
            end
        end
    end

    fixed = Dict{UUID, Resolve.Fixed}()
    # Collect the dependencies for the fixed packages
    for (uuid, deps) in deps_map
        q = Dict{UUID, VersionSpec}()
        for dep in deps
            names[dep.uuid] = dep.name
            dep_version = dep.version
            dep_version === nothing && continue
            q[dep.uuid] = dep_version isa VersionSpec ? dep_version : VersionSpec(dep_version)
        end
        fix_pkg = Types.is_project_uuid(env, uuid) ? env.pkg : get(pkg_by_uuid, uuid, nothing)
        fixpkgversion = fix_pkg === nothing ? v"0.0.0" : fix_pkg.version
        fixed[uuid] = Resolve.Fixed(fixpkgversion, q, get(weak_map, uuid, Set{UUID}()))
    end
    return fixed, new_fixed_pkgs
end

# drops build detail in version but keeps the main prerelease context
# i.e. dropbuild(v"2.0.1-rc1.21321") == v"2.0.1-rc1"
dropbuild(v::VersionNumber) = VersionNumber(v.major, v.minor, v.patch, isempty(v.prerelease) ? () : (v.prerelease[1],))

# The `[compat-overrides]` of the workspace for `name`, or `nothing` if there is none
function get_compat_override_workspace(env, name)
    override = nothing
    for project in Iterators.flatten(((env.project,), values(env.workspace)))
        o = get_compat_override(project, name)
        o === nothing && continue
        override = override === nothing ? o : intersect(override, o)
    end
    return override
end

function get_compat_workspace(env, name)
    # Are we allowing packages with the same name and different uuids
    # in different project files in the same workspace? In that case,
    # need to pass in a UUID here instead of a name.
    override = get_compat_override_workspace(env, name)
    override === nothing || return override
    compat = get_compat(env.project, name)
    for (_, project) in env.workspace
        compat = intersect(compat, get_compat(project, name))
    end

    uuid = get(env.project.deps, name, nothing)
    if uuid !== nothing
        compat = check_stdlib_compat(name, uuid, compat, env.project, env.project_file, VERSION)
    end

    return compat
end

# The directory the workspace is rooted at: the project files below are named
# relative to it, since that is the path a user recognises.
workspace_root(env::EnvCache) =
    dirname(abspath(Types.find_root_base_project(env.project_file)))

# The project files of the workspace, each with its path relative to the
# workspace root, in that order. Empty outside a workspace, where the project's
# own file is the only source there is.
function workspace_project_files(env::EnvCache)
    files = Pair{String, Project}[]
    isempty(env.workspace) && return files
    root = workspace_root(env)
    for (file, project) in Iterators.flatten(((env.project_file => env.project,), env.workspace))
        push!(files, relpath(abspath(file), root) => project)
    end
    return sort!(files; by = first)
end

# The line each of a TOML file's entries is written on, by section and key:
# `lines["compat"]["DataFrames"]`. TOML.parse drops line numbers, and an editor
# opens `path:line`, so the file's text is scanned for its entries -- once per
# file, whatever the number of entries asked about afterwards. A file that
# cannot be read has no entries, and is named by its path alone.
function toml_entry_lines(path::AbstractString)
    entries = Dict{String, Dict{String, Int}}()
    text = try
        readlines(path)
    catch
        return entries
    end
    section = ""
    for (i, line) in enumerate(text)
        header = match(r"^\s*\[\s*([^\[\]]*?)\s*\]", line)
        if header !== nothing
            section = header[1]
            continue
        end
        entry = match(r"^\s*(\"[^\"]*\"|'[^']*'|[^\s=.\[\]#]+)\s*=", line)
        entry === nothing && continue
        key = entry[1]
        if startswith(key, '"') || startswith(key, '\'')
            key = key[nextind(key, 1):prevind(key, lastindex(key))]
        end
        keys_in_section = get!(Dict{String, Int}, entries, section)
        haskey(keys_in_section, key) || (keys_in_section[key] = i)
    end
    return entries
end

# Where an entry is declared, said the way the resolver prints it: the project
# file's path, and the line the entry is on when `lines` has one, so that
# `path:line` is something an editor opens at the line to change. The first of
# `sections` that has an entry for `name` wins; the bare path is the answer
# when none of them does, a generated or unusually written file being no
# reason to say nothing.
function entry_source(file::AbstractString, lines::Dict{String, Dict{String, Int}}, sections, name::AbstractString)
    for section in sections
        keys_in_section = get(lines, section, nothing)
        keys_in_section === nothing && continue
        line = get(keys_in_section, name, nothing)
        line === nothing || return "$file:$line"
    end
    return String(file)
end

# Where the workspace declares each package, by package name: the compat
# entries its project files hold, keyed by the place each is declared, and the
# places that list the package as a dependency. Each project file is read
# once. Empty outside a workspace, where there is one project file and the
# reader is already in it.
function workspace_sources(env::EnvCache)
    compat = Dict{String, Dict{String, VersionSpec}}()
    deps = Dict{String, Vector{String}}()
    isempty(env.workspace) && return compat, deps
    root = workspace_root(env)
    for (file, project) in workspace_project_files(env)
        lines = toml_entry_lines(joinpath(root, file))
        for (name, entry) in project.compat
            source = entry_source(file, lines, ("compat",), name)
            get!(Dict{String, VersionSpec}, compat, name)[source] = entry.val
        end
        for name in keys(project.deps)
            push!(get!(Vector{String}, deps, name), entry_source(file, lines, ("deps", "weakdeps", "extras"), name))
        end
    end
    return compat, deps
end

# The error for a requirement that no version satisfies together with the
# compat of the project(s): say which files declare compat for the package,
# since the intersection alone does not tell which entry to change.
function compat_conflict_message(env::EnvCache, pkg::PackageSpec, compat::VersionSpec)
    origin = version_origin(env, pkg)
    if isempty(env.workspace)
        msg = "empty intersection between $(pkg.name)@$(pkg.version)$(origin) and project compatibility $(compat)"
        str = get_compat_str(env.project, pkg.name)
        str === nothing && return msg
        source = entry_source(env.project_file, toml_entry_lines(env.project_file), ("compat",), pkg.name)
        return msg * "\nThe project has a compat entry for $(pkg.name):\n * $source: $(pkg.name) = $(repr(str))"
    end
    msg = "empty intersection between $(pkg.name)@$(pkg.version)$(origin) and workspace compatibility $(compat)\n"
    msg *= "The following workspace projects have compat entries for $(pkg.name):"
    for (file, project) in workspace_project_files(env)
        str = get_compat_str(project, pkg.name)
        str === nothing && continue
        msg *= "\n * $file: $(pkg.name) = $(repr(str))"
    end
    return msg
end

# Where the version of `pkg` that is checked against compat comes from
function version_origin(env::EnvCache, pkg::PackageSpec)
    is_tracking_path(pkg) && return " (version of the developed package at $(pathrepr(pkg.path)))"
    is_tracking_repo(pkg) && return " (version of the package from $(pkg.repo.source))"
    entry = manifest_info(env.manifest, pkg.uuid)
    recorded = entry === nothing ? nothing : entry.version
    pkg.version == VersionSpec() && return ""
    if pkg.version isa VersionNumber
        recorded == pkg.version || return ""
        return entry.pinned ? " (pinned in the manifest)" : " (recorded in the manifest)"
    elseif recorded !== nothing && pkg.version == Types.semver_spec("$(recorded.major).$(recorded.minor).$(recorded.patch)")
        return " (compatible with v$(recorded) recorded in the manifest)"
    end
    return " (requested)"
end

# Which resolver backend to use: the SAT-based resolver from Resolver.jl
# (default) or the legacy maxsum resolver in `Resolve`.
function resolver_backend()
    backend = get(ENV, "JULIA_PKG_RESOLVER", "sat")
    backend == "sat" && return :sat
    backend == "maxsum" && return :maxsum
    return pkgerror("unknown resolver backend `$(backend)` in JULIA_PKG_RESOLVER; expected `sat` or `maxsum`")
end

function maxsum_resolve_versions(
        deps_map_compressed, compat_map_compressed, weak_deps_map_compressed, weak_compat_map_compressed,
        pkg_versions_map, pkg_versions_per_registry, uuid_to_name, reqs, fixed, julia_version, preferred_versions
    )
    graph = Resolve.Graph(
        deps_map_compressed, compat_map_compressed, weak_deps_map_compressed, weak_compat_map_compressed,
        pkg_versions_map, pkg_versions_per_registry, uuid_to_name, reqs, fixed, false, julia_version, preferred_versions
    )
    Resolve.simplify_graph!(graph)
    return Resolve.resolve(graph)
end

# Resolve a set of versions given package version specs
# looks at uuid, version, repo/path,
# sets version to a VersionNumber
# adds any other packages which may be in the dependency graph
# all versioned packages should have a `tree_hash`
function resolve_versions!(
        env::EnvCache, registries::Vector{Registry.RegistryInstance}, pkgs::Vector{PackageSpec}, @nospecialize(julia_version::Union{VersionNumber, Nothing}),
        installed_only::Bool, preferred_versions::Dict{UUID, VersionNumber} = Dict{UUID, VersionNumber}();
        diagnose_unsat::Bool = true, fetch_sources::Bool = true
    )
    installed_only = installed_only || OFFLINE_MODE[]

    # compatibility
    if julia_version !== nothing
        # only set the manifest julia_version if ctx.julia_version is not nothing
        env.manifest.julia_version = dropbuild(julia_version)
        v = intersect(julia_version, get_compat_workspace(env, "julia"))
        if isempty(v)
            @warn "julia version requirement for project not satisfied" _module = nothing _file = nothing
        end
    end

    jll_fix = Dict{UUID, VersionNumber}()
    for pkg in pkgs
        if !is_stdlib(pkg.uuid, julia_version) && endswith(pkg.name, "_jll") && pkg.version isa VersionNumber
            jll_fix[pkg.uuid] = pkg.version
        end
    end

    names = Dict{UUID, String}(uuid => info.name for (uuid, info) in stdlib_infos())
    # recursive search for packages which are tracking a path
    developed = collect_developed(env, pkgs)
    # But we only want to use information for those packages that we don't know about
    pkg_uuids = Set{UUID}(pkg.uuid for pkg in pkgs if !isnothing(pkg.uuid))
    for pkg in developed
        if !(pkg.uuid in pkg_uuids)
            push!(pkgs, pkg)
            push!(pkg_uuids, pkg.uuid)
        end
    end
    # this also sets pkg.version for fixed packages
    pkgs_fixed = filter(!is_tracking_registry, pkgs)
    env_uuids = Set{UUID}()
    for pkg in pkgs
        pkg.uuid === nothing && continue
        push!(env_uuids, pkg.uuid)
    end
    fixed, new_fixed_pkgs = collect_fixed!(env, pkgs_fixed, names, julia_version; env_uuids, fetch_sources)
    for new_pkg in new_fixed_pkgs
        new_pkg.uuid in pkg_uuids && continue
        push!(pkgs, new_pkg)
        push!(pkg_uuids, new_pkg.uuid)
    end
    # non fixed packages are `add`ed by version: their version is either restricted or free
    # fixed packages are `dev`ed or `add`ed by repo
    # at this point, fixed packages have a version and `deps`

    @assert length(Set(pkg.uuid::UUID for pkg in pkgs)) == length(pkgs)

    # check compat
    # where the workspace declares each package: the compat entries that were
    # intersected into the requirement spec, and the files that list it as a
    # dependency, each naming the line of the entry, so that a failed resolve
    # can say which line of which file to edit
    workspace_compat, workspace_deps = workspace_sources(env)
    compat_sources = Dict{UUID, Dict{String, VersionSpec}}()
    req_sources = Dict{UUID, Vector{String}}()
    for pkg in pkgs
        compat = get_compat_workspace(env, pkg.name)
        v = intersect(pkg.version, compat)
        if isempty(v)
            throw(Resolve.ResolverError(compat_conflict_message(env, pkg, compat)))
        end
        # Work around not clobbering 0.x.y+ for checked out old type of packages
        if !(pkg.version isa VersionNumber)
            pkg.version = v
        end
        entries = get(workspace_compat, pkg.name, nothing)
        entries === nothing || (compat_sources[pkg.uuid] = entries)
        files = get(workspace_deps, pkg.name, nothing)
        files === nothing || (req_sources[pkg.uuid] = files)
    end

    for pkg in pkgs
        names[pkg.uuid] = pkg.name
    end

    # Unless using the unbounded or historical resolver, always allow stdlibs to update. Helps if the previous resolve
    # happened on a different julia version / commit and the stdlib version in the manifest is not the current stdlib version
    unbind_stdlibs = julia_version === VERSION
    reqs = Resolve.Requires(pkg.uuid => is_stdlib(pkg.uuid, julia_version) && unbind_stdlibs ? VersionSpec("*") : VersionSpec(pkg.version) for pkg in pkgs)
    # pinned packages, so that a failed resolve can tell a pin from a compat entry
    pinned = Dict{UUID, VersionNumber}()
    for pkg in pkgs
        if pkg.pinned && pkg.version isa VersionNumber && reqs[pkg.uuid] == VersionSpec(pkg.version)
            pinned[pkg.uuid] = pkg.version
        end
    end
    compat_overrides = Dict{UUID, VersionSpec}()
    for project in Iterators.flatten(((env.project,), values(env.workspace)))
        for name in keys(project.compat_overrides)
            uuid = get(project.deps, name, get(project.weakdeps, name, nothing))
            uuid === nothing && continue
            compat_overrides[uuid] = get_compat_override_workspace(env, name)
        end
    end
    deps_map_compressed, compat_map_compressed, weak_deps_map_compressed, weak_compat_map_compressed, pkg_versions_map, pkg_versions_per_registry, uuid_to_name, reqs, fixed = deps_graph(env, registries, names, reqs, fixed, julia_version, installed_only; compat_overrides)
    if resolver_backend() === :sat
        vers = SATResolve.resolve_versions(
            deps_map_compressed, compat_map_compressed, weak_deps_map_compressed, weak_compat_map_compressed,
            pkg_versions_map, pkg_versions_per_registry, uuid_to_name, reqs, fixed, julia_version, preferred_versions;
            pinned, compat_sources, req_sources, diagnose_unsat
        )
    else
        # behind an inference barrier, so that the precompile workload does not
        # compile the legacy resolver into Pkg's image: it is opt-in, and its
        # first use may take the compile latency
        vers = Base.inferencebarrier(maxsum_resolve_versions)(
            deps_map_compressed, compat_map_compressed, weak_deps_map_compressed, weak_compat_map_compressed,
            pkg_versions_map, pkg_versions_per_registry, uuid_to_name, reqs, fixed, julia_version, preferred_versions
        )::Dict{UUID, VersionNumber}
    end

    # Fixup jlls that got their build numbers stripped
    vers_fix = copy(vers)
    for (uuid, vers) in vers
        old_v = get(jll_fix, uuid, nothing)
        # We only fixup a JLL if the old major/minor/patch matches the new major/minor/patch
        if old_v !== nothing && Base.thispatch(old_v) == Base.thispatch(vers_fix[uuid])
            vers_fix[uuid] = old_v
            # Add old_v to pkg_versions_map so it's considered available
            # even if it was yanked (needed for sysimage compatibility)
            versions_for_pkg = get!(pkg_versions_map, uuid, VersionNumber[])
            if !(old_v in versions_for_pkg)
                push!(versions_for_pkg, old_v)
                sort!(versions_for_pkg)
            end
        end
    end
    vers = vers_fix

    # update vector of package versions
    pkg_index = Dict{UUID, Int}(pkg.uuid => i for (i, pkg) in pairs(pkgs))
    for (uuid, ver) in vers
        idx = get(pkg_index, uuid, nothing)
        if idx !== nothing
            pkg = pkgs[idx]
            # Fixed packages are not returned by resolve (they already have their version set)
            pkg.version = vers[pkg.uuid]
        else
            name = is_stdlib(uuid) ? stdlib_infos()[uuid].name : registered_name(registries, uuid)
            push!(pkgs, PackageSpec(; name = name, uuid = uuid, version = ver))
        end
    end

    # Collect all UUIDs that will be in the manifest
    pkgs_uuids = Set{UUID}(pkg.uuid for pkg in pkgs)

    final_deps_map = Dict{UUID, Dict{String, UUID}}()
    for pkg in pkgs
        load_tree_hash!(registries, pkg, julia_version)
        deps = begin
            if pkg.uuid in keys(fixed)
                deps_fixed = Dict{String, UUID}()
                for dep in keys(fixed[pkg.uuid].requires)
                    # Only include deps that are actually in the manifest
                    dep in pkgs_uuids || continue
                    deps_fixed[names[dep]] = dep
                end
                deps_fixed
            else
                d = Dict{String, UUID}()
                available_versions = get(Vector{VersionNumber}, pkg_versions_map, pkg.uuid)
                if !(pkg.version in available_versions)
                    pkgerror("version $(pkg.version) of package $(pkg.name) is not available. Available versions: $(join(available_versions, ", "))")
                end
                deps_for_version = Registry.query_deps_for_version(
                    deps_map_compressed, weak_deps_map_compressed, pkg_versions_per_registry,
                    pkg.uuid, pkg.version
                )
                for uuid in deps_for_version
                    # Only include deps that are actually in the manifest
                    uuid in pkgs_uuids || continue
                    d[names[uuid]] = uuid
                end
                d
            end
        end
        # julia is an implicit dependency
        filter!(d -> d.first != "julia", deps)
        final_deps_map[pkg.uuid] = deps
    end
    return final_deps_map
end

function collect_preferred_loaded_versions(env::EnvCache)
    preferred = Dict{UUID, VersionNumber}()
    for (pkgid, mod) in Base.loaded_modules
        pkgid isa Base.PkgId || continue
        pkg_uuid = pkgid.uuid
        pkg_uuid isa UUID || continue
        Types.is_stdlib(pkg_uuid) && continue
        haskey(env.manifest, pkg_uuid) && continue
        env.pkg !== nothing && pkg_uuid == env.pkg.uuid && continue
        version = Base.pkgversion(mod)
        version isa VersionNumber || continue
        preferred[pkg_uuid] = version
    end
    return preferred
end

function preferred_loaded_packages_usage(
        pkgs::Vector{PackageSpec}, preferred_versions::Dict{UUID, VersionNumber}, manifest_uuids::Set{UUID},
        direct_requested_uuids::Set{UUID}
    )
    (isempty(preferred_versions) || isempty(pkgs)) && return String[], 0
    direct_names = String[]
    indirect_count = 0
    for pkg in pkgs
        uuid = pkg.uuid
        uuid isa UUID || continue
        uuid in manifest_uuids && continue
        preferred_version = get(preferred_versions, uuid, nothing)
        preferred_version === nothing && continue
        pkg_version = pkg.version
        pkg_version isa VersionNumber || continue
        pkg_version == preferred_version || continue
        pkg.name === nothing && continue
        if uuid in direct_requested_uuids
            push!(direct_names, pkg.name)
        else
            indirect_count += 1
        end
    end
    sort!(direct_names)
    unique!(direct_names)
    return direct_names, indirect_count
end

function maybe_print_preferred_loaded_note(io::IO, direct_names::Vector{String}, indirect_count::Int)
    isempty(direct_names) && indirect_count == 0 && return
    parts = String[]
    if !isempty(direct_names)
        push!(parts, join(direct_names, ", "))
    end
    if indirect_count > 0
        dep_word = indirect_count == 1 ? "dependency" : "dependencies"
        push!(parts, "$(indirect_count) $(dep_word)")
    end
    joined = length(parts) == 2 ? string(parts[1], " and ", parts[2]) : parts[1]
    msg = if length(direct_names) + indirect_count > 1
        "was able to add the versions of $(joined) that are already loaded"
    else
        "was able to add the version of $(joined) that is already loaded"
    end
    printpkgstyle(io, :Resolve, msg; color = Base.info_color())
    return
end

get_or_make!(d::Dict{K, V}, k::K) where {K, V} = get!(d, k) do;
    V()
end

const JULIA_UUID = UUID("1222c4b2-2114-5bfd-aeef-88e4692bbb3e")
const PKGORIGIN_HAVE_VERSION = :version in fieldnames(Base.PkgOrigin)
function deps_graph(
        env::EnvCache, registries::Vector{Registry.RegistryInstance}, uuid_to_name::Dict{UUID, String},
        reqs::Resolve.Requires, fixed::Dict{UUID, Resolve.Fixed}, @nospecialize(julia_version::Union{VersionNumber, Nothing}),
        installed_only::Bool; compat_overrides::Dict{UUID, VersionSpec} = Dict{UUID, VersionSpec}()
    )
    uuids = Set{UUID}()
    union!(uuids, keys(reqs))
    union!(uuids, keys(fixed))
    for fixed_uuids in map(fx -> keys(fx.requires), values(fixed))
        union!(uuids, fixed_uuids)
    end
    # Only used when `installed_only`; computed once instead of per version checked
    platform = installed_only ? HostPlatform() : nothing

    # Collect all weak dependency UUIDs from fixed packages
    # (weak deps of registry packages and stdlibs are added during graph traversal below)
    all_weak_uuids = Set{UUID}()
    for fx in values(fixed)
        union!(all_weak_uuids, fx.weak)
    end

    stdlibs_for_julia_version = Types.get_last_stdlibs(julia_version)
    seen = Set{UUID}()

    # pkg -> vector of (registry data) for handling multiple registries correctly
    # Each element in the vector represents data from one registry
    all_deps_compressed = Dict{UUID, Vector{Dict{VersionRange, Set{UUID}}}}()
    all_compat_compressed = Dict{UUID, Vector{Dict{VersionRange, Dict{UUID, VersionSpec}}}}()
    weak_deps_compressed = Dict{UUID, Vector{Dict{VersionRange, Set{UUID}}}}()
    weak_compat_compressed = Dict{UUID, Vector{Dict{VersionRange, Dict{UUID, VersionSpec}}}}()

    # pkg -> list of valid versions:
    pkg_versions = Dict{UUID, Vector{VersionNumber}}()

    # pkg -> vector of (versions from each registry) - parallel to the compressed data vectors
    # This tracks which versions came from which registry to avoid cross-registry compat pollution
    pkg_versions_per_registry = Dict{UUID, Vector{Set{VersionNumber}}}()

    for (fp, fx) in fixed
        all_deps_compressed[fp] = [Dict{VersionRange, Set{UUID}}()]
        all_compat_compressed[fp] = [Dict{VersionRange, Dict{UUID, VersionSpec}}()]
        weak_deps_compressed[fp] = [Dict{VersionRange, Set{UUID}}()]
        weak_compat_compressed[fp] = [Dict{VersionRange, Dict{UUID, VersionSpec}}()]
        pkg_versions[fp] = [fx.version]
        pkg_versions_per_registry[fp] = [Set([fx.version])]
    end

    while true
        unseen = setdiff(uuids, seen)
        isempty(unseen) && break
        for uuid in unseen
            push!(seen, uuid)
            uuid in keys(fixed) && continue
            uuid_is_stdlib = haskey(stdlibs_for_julia_version, uuid)

            # If we're requesting resolution of a package that is an
            # unregistered stdlib we must special-case it here.  This is further
            # complicated by the fact that we can ask this question relative to
            # a Julia version.
            # CRITICAL: Never resolve stdlibs from registry for target julia_version
            if (julia_version != VERSION && is_unregistered_stdlib(uuid)) || uuid_is_stdlib
                # We use our historical stdlib versioning data to unpack the version, deps and weakdeps of this uuid
                stdlib_info = stdlibs_for_julia_version[uuid]
                v = something(stdlib_info.version, VERSION)

                # For stdlibs, create a single registry entry
                stdlib_deps = Dict{VersionRange, Set{UUID}}()
                stdlib_compat = Dict{VersionRange, Dict{UUID, VersionSpec}}()
                stdlib_weak_deps = Dict{VersionRange, Set{UUID}}()
                stdlib_weak_compat = Dict{VersionRange, Dict{UUID, VersionSpec}}()

                vrange = VersionRange(v, v)
                deps_set = Set{UUID}()
                for other_uuid in stdlib_info.deps
                    push!(uuids, other_uuid)
                    push!(deps_set, other_uuid)
                end
                stdlib_deps[vrange] = deps_set

                # Respect the compat of the stdlib on packages that are resolved from a registry.
                # The stdlibs ship together, so their compat on each other is of no interest.
                stdlib_compat_entries = Dict{UUID, VersionSpec}()
                stdlib_weak_compat_entries = Dict{UUID, VersionSpec}()
                for (dep_uuid, spec) in stdlib_info.compat
                    haskey(stdlibs_for_julia_version, dep_uuid) && continue
                    entries = dep_uuid in stdlib_info.weakdeps ? stdlib_weak_compat_entries : stdlib_compat_entries
                    entries[dep_uuid] = spec
                end
                stdlib_compat[vrange] = stdlib_compat_entries

                if !isempty(stdlib_info.weakdeps)
                    weak_deps_set = Set{UUID}()
                    for other_uuid in stdlib_info.weakdeps
                        push!(uuids, other_uuid)
                        push!(weak_deps_set, other_uuid)
                        push!(all_weak_uuids, other_uuid)
                    end
                    stdlib_weak_deps[vrange] = weak_deps_set
                    stdlib_weak_compat[vrange] = stdlib_weak_compat_entries
                end

                all_deps_compressed[uuid] = [stdlib_deps]
                all_compat_compressed[uuid] = [stdlib_compat]
                weak_deps_compressed[uuid] = [stdlib_weak_deps]
                weak_compat_compressed[uuid] = [stdlib_weak_compat]
                pkg_versions[uuid] = [v]
                pkg_versions_per_registry[uuid] = [Set([v])]
            else
                # Accumulate valid versions from all registries
                valid_versions = VersionNumber[]
                # Store per-registry data separately - don't merge!
                pkg_deps_list = Vector{Dict{VersionRange, Set{UUID}}}()
                pkg_compat_list = Vector{Dict{VersionRange, Dict{UUID, VersionSpec}}}()
                pkg_weak_deps_list = Vector{Dict{VersionRange, Set{UUID}}}()
                pkg_weak_compat_list = Vector{Dict{VersionRange, Dict{UUID, VersionSpec}}}()
                pkg_versions_per_reg = Vector{Set{VersionNumber}}()

                for reg in registries
                    pkg = get(reg, uuid, nothing)
                    pkg === nothing && continue
                    info = Registry.registry_info(reg, pkg)

                    # Build filtered version list for this registry
                    reg_valid_versions = Set{VersionNumber}()
                    # Installed versions of this package, looked up once per package rather than
                    # probing the depots for every version
                    installed_slugs = installed_only ? installed_version_slugs(pkg.name) : nothing
                    # A package in the sysimage only allows its loaded version, or versions
                    # registered with the same tree as it (e.g. a re-registered JLL, #4131)
                    sysimage_version, sysimage_tree = nothing, nothing
                    if PKGORIGIN_HAVE_VERSION && RESPECT_SYSIMAGE_VERSIONS[] && julia_version == VERSION
                        pkgid = Base.PkgId(uuid, pkg.name)
                        if Base.in_sysimage(pkgid)
                            pkgorigin = get(Base.pkgorigins, pkgid, nothing)
                            if pkgorigin !== nothing && pkgorigin.version !== nothing
                                sysimage_version = pkgorigin.version
                                if haskey(info.version_info, sysimage_version)
                                    sysimage_tree = Registry.treehash(info, sysimage_version)
                                end
                            end
                        end
                    end
                    for v in keys(info.version_info)
                        # Filter yanked and if we are in offline mode also downloaded packages
                        Registry.isyanked(info, v) && continue
                        if installed_only
                            tree_hash = Registry.treehash(info, v)
                            is_version_installed(installed_slugs::Set{String}, pkg.uuid, tree_hash) || continue
                            pkg_spec = PackageSpec(name = pkg.name, uuid = pkg.uuid, version = v, tree_hash = tree_hash)
                            # Resolution has not happened yet, so there is no environment to run
                            # artifact selectors in; a version with a selector counts as installed
                            # once its source is present. Installing it still runs the selector.
                            is_package_downloaded(env.manifest_file, pkg_spec; platform = platform::Platform, run_selectors = false) || continue
                        end

                        # Skip package version that are not the same as external packages in sysimage
                        if sysimage_version !== nothing && v != sysimage_version &&
                                (sysimage_tree === nothing || Registry.treehash(info, v) != sysimage_tree)
                            continue
                        end

                        push!(reg_valid_versions, v)
                        push!(valid_versions, v)
                    end

                    # Only add this registry's data if it has valid versions
                    if !isempty(reg_valid_versions)
                        # Store the full compressed data along with which versions are valid
                        # The query function will check version membership to avoid cross-registry pollution
                        push!(pkg_deps_list, info.deps)
                        push!(pkg_compat_list, info.compat)
                        push!(pkg_weak_deps_list, info.weak_deps)
                        push!(pkg_weak_compat_list, info.weak_compat)
                        push!(pkg_versions_per_reg, reg_valid_versions)
                    end

                    # Collect all dependency UUIDs for discovery. Only the dependencies of
                    # versions that passed the filtering above can take part in the resolution,
                    # so dependencies of e.g. yanked or (in offline mode) not installed versions
                    # are not followed. This keeps the graph small when few versions are valid.
                    for (vrange, deps_set) in info.deps
                        any(v -> v in vrange, reg_valid_versions) || continue
                        union!(uuids, deps_set)
                    end
                    for (vrange, deps_set) in info.weak_deps
                        any(v -> v in vrange, reg_valid_versions) || continue
                        union!(uuids, deps_set)
                        union!(all_weak_uuids, deps_set)
                    end
                end

                # After processing all registries, sort and store the accumulated versions
                pkg_versions[uuid] = sort!(unique!(valid_versions))

                # Store the per-registry data
                all_deps_compressed[uuid] = pkg_deps_list
                all_compat_compressed[uuid] = pkg_compat_list
                weak_deps_compressed[uuid] = pkg_weak_deps_list
                weak_compat_compressed[uuid] = pkg_weak_compat_list
                pkg_versions_per_registry[uuid] = pkg_versions_per_reg
            end
        end
    end

    # Track weak dependencies that are not available in any registry
    unavailable_weak_uuids = Set{UUID}()

    for uuid in uuids
        uuid == JULIA_UUID && continue
        if !haskey(uuid_to_name, uuid)
            name = registered_name(registries, uuid)
            if name === nothing
                # Allow weak dependencies to be missing from registries
                if uuid in all_weak_uuids
                    push!(unavailable_weak_uuids, uuid)
                    continue
                end
                pkgerror("cannot find name corresponding to UUID $(uuid) in a registry", Types.general_registry_hint(registries))
            end
            uuid_to_name[uuid] = name
            entry = manifest_info(env.manifest, uuid)
            entry ≡ nothing && continue
            uuid_to_name[uuid] = entry.name
        end
    end

    # Filter out unavailable weak dependencies from fixed packages
    if !isempty(unavailable_weak_uuids)
        fixed_filtered = Dict{UUID, Resolve.Fixed}()
        for (uuid, fx) in fixed
            filtered_requires = Resolve.Requires()
            for (req_uuid, req_spec) in fx.requires
                if !(req_uuid in unavailable_weak_uuids)
                    filtered_requires[req_uuid] = req_spec
                end
            end
            # Also filter the weak set
            filtered_weak = setdiff(fx.weak, unavailable_weak_uuids)
            fixed_filtered[uuid] = Resolve.Fixed(fx.version, filtered_requires, filtered_weak)
        end
        fixed = fixed_filtered
    end

    # `[compat-overrides]` replace the compat that every package has on the overridden packages.
    # The registry data is shared, so the entries are rebuilt rather than mutated.
    if !isempty(compat_overrides)
        override(requires) = Resolve.Requires(uuid => get(compat_overrides, uuid, spec) for (uuid, spec) in requires)
        function override_compat(compressed::Dict{VersionRange, Dict{UUID, VersionSpec}})
            overridden = Dict{VersionRange, Dict{UUID, VersionSpec}}()
            for (vrange, compat) in compressed
                overridden[vrange] = override(compat)
            end
            return overridden
        end
        for compat_compressed in (all_compat_compressed, weak_compat_compressed), uuid in collect(keys(compat_compressed))
            compat_compressed[uuid] = map(override_compat, compat_compressed[uuid])
        end
        fixed_overridden = Dict{UUID, Resolve.Fixed}()
        for (uuid, fx) in fixed
            fixed_overridden[uuid] = Resolve.Fixed(fx.version, override(fx.requires), fx.weak)
        end
        fixed = fixed_overridden
    end

    return all_deps_compressed, all_compat_compressed, weak_deps_compressed, weak_compat_compressed, pkg_versions, pkg_versions_per_registry, uuid_to_name, reqs, fixed
end

########################
# Package installation #
########################

function get_archive_url_for_version(url::String, ref)
    if (m = match(r"https://github.com/(.*?)/(.*?).git", url)) !== nothing
        return "https://api.github.com/repos/$(m.captures[1])/$(m.captures[2])/tarball/$(ref)"
    end
    return nothing
end

# Returns if archive successfully installed. Failed downloads are added to `errors`.
function install_archive(
        urls::Vector{Pair{String, Bool}},
        hash::SHA1,
        version_path::String;
        name::Union{String, Nothing} = nothing,
        io::IO = stderr_f(),
        errors::Vector{Pair{String, Any}} = Pair{String, Any}[]
    )::Bool
    # Because we use `mv_temp_dir_retries` which uses `rename` not `mv` it can fail if the temp
    # files are on a different fs. So use a temp dir in the same depot dir as some systems might
    # be serving different parts of the depot on different filesystems via links i.e. pkgeval does this.
    depot_temp = mkpath(joinpath(dirname(dirname(version_path)), "temp")) # .julia/packages/temp
    create_cachedir_tag(dirname(dirname(version_path)))

    tmp_objects = String[]
    url_success = false
    for (url, top) in urls
        path = tempname() * randstring(6)
        push!(tmp_objects, path) # for cleanup
        url_success = true
        try
            PlatformEngines.download(url, path; verbose = false, io = io)
        catch e
            e isa InterruptException && rethrow()
            push!(errors, url => e)
            url_success = false
        end
        url_success || continue
        # the temp dir should be in the same depot because the `rename` operation in `mv_temp_dir_retries`
        # is possible only if the source and destination are on the same filesystem
        dir = tempname(depot_temp) * randstring(6)
        push!(tmp_objects, dir) # for cleanup
        # Might fail to extract an archive (https://github.com/JuliaPackaging/PkgServer.jl/issues/126)
        try
            unpack(path, dir; verbose = false)
        catch e
            e isa ProcessFailedException || rethrow()
            @warn "failed to extract archive downloaded from $(url)"
            url_success = false
        end
        url_success || continue
        if top
            unpacked = dir
        else
            dirs = readdir(dir)
            # 7z on Win might create this spurious file
            filter!(x -> x != "pax_global_header", dirs)
            @assert length(dirs) == 1
            unpacked = joinpath(dir, dirs[1])
        end
        # Assert that the tarball unpacked to the tree sha we wanted
        computed_hash = GitTools.tree_hash(unpacked)
        if SHA1(computed_hash) != hash
            @warn "Downloaded package content does not match expected hash (git-tree-sha1); skipping this source" package = name url = url expected = hash computed = computed_hash
            url_success = false
        end
        url_success || continue

        # Move content to version path
        !isdir(dirname(version_path)) && mkpath(dirname(version_path))
        mv_temp_dir_retries(unpacked, version_path; set_permissions = false)

        break # successful install
    end
    # Clean up and exit
    foreach(x -> Base.rm(x; force = true, recursive = true), tmp_objects)
    return url_success
end

function archive_errors_string(errors::Vector{Pair{String, Any}})
    isempty(errors) && return ""
    return "\nArchive downloads attempted:" *
        join("\n- $(url)\n    Error: $(sprint(showerror, err))" for (url, err) in errors)
end

const refspecs = ["+refs/*:refs/cache/*"]
function install_git(
        io::IO,
        uuid::UUID,
        name::String,
        hash::SHA1,
        urls::Set{String},
        version_path::String
    )::Nothing
    if isempty(urls)
        pkgerror(
            "Package $name [$uuid] has no repository URL available. This could happen if:\n" *
                "  - The package is not registered in any configured registry\n" *
                "  - The package exists in a registry but lacks repository information\n" *
                "  - Registry files are corrupted or incomplete\n" *
                "  - Network issues prevented registry updates\n" *
                "Please check that the package name is correct and that your registries are up to date."
        )
    end

    repo = nothing
    tree = nothing
    # TODO: Consolidate this with some of the repo handling in Types.jl
    try
        clones_dir = joinpath(depots1(), "clones")
        ispath(clones_dir) || mkpath(clones_dir)
        create_cachedir_tag(clones_dir)
        repo_path = joinpath(clones_dir, string(uuid))
        first_url = first(urls)
        repo = GitTools.ensure_clone(
            io, repo_path, first_url; isbare = true,
            header = "[$uuid] $name from $first_url", depth = 1
        )
        git_hash = LibGit2.GitHash(hash.bytes)
        for url in urls
            try
                LibGit2.with(LibGit2.GitObject, repo, git_hash) do g
                end
                break # object was found, we can stop
            catch err
                err isa LibGit2.GitError && err.code == LibGit2.Error.ENOTFOUND || rethrow()
            end
            GitTools.fetch(io, repo, url, refspecs = refspecs, depth = LibGit2.Consts.FETCH_DEPTH_UNSHALLOW)
        end
        tree = try
            LibGit2.GitObject(repo, git_hash)
        catch err
            err isa LibGit2.GitError && err.code == LibGit2.Error.ENOTFOUND || rethrow()
            error("$name: git object $(string(hash)) could not be found")
        end
        tree isa LibGit2.GitTree ||
            error("$name: git object $(string(hash)) should be a tree, not $(typeof(tree))")
        mkpath(version_path)
        create_cachedir_tag(dirname(dirname(version_path)))
        GitTools.checkout_tree_to_path(repo, tree, version_path)
        return
    finally
        repo !== nothing && LibGit2.close(repo)
        tree !== nothing && LibGit2.close(tree)
    end
end

# Cache successful selections across operations and status checks in this session.
# Key: artifact file path, platform, environment fingerprint, script and artifact hashes.
const SELECTOR_CACHE_LOCK = Base.ReentrantLock()
const SelectorCacheKey = Tuple{String, String, UInt, UInt, UInt}
const SELECTOR_CACHE = Dict{SelectorCacheKey, Base.TOML.TOMLDict}()

clear_selector_cache!() = @lock SELECTOR_CACHE_LOCK empty!(SELECTOR_CACHE)
selector_cache_enabled() = get(ENV, "JULIA_PKG_SELECTOR_CACHE", "1") != "0"

function run_artifact_selector(
        selector_path::String, artifacts_toml::String, platform::AbstractPlatform;
        selector_project::Union{Nothing, String}, env_key::Union{Nothing, UInt}
    )
    cache_key = if selector_project !== nothing && env_key !== nothing && selector_cache_enabled()
        (
            artifacts_toml, triplet(platform), env_key,
            hash(read(selector_path)), hash(read(artifacts_toml)),
        )
    else
        nothing
    end
    if cache_key !== nothing
        cached = @lock SELECTOR_CACHE_LOCK get(SELECTOR_CACHE, cache_key, nothing)
        cached === nothing || return cached
    end

    # Inherit the parent's optimization level so dependency precompilation is reusable.
    # Forcing -O0 would produce caches rejected by an -O2 parent. Keep --compile=min
    # to limit compilation of the hook itself; it is not part of the cache flags.
    meta_toml = mktempdir() do tmp
        project = selector_project === nothing ? Base.active_project() : selector_project
        # Give the hook's dependency names precedence over the active project's.
        # List workspace ancestors explicitly: Julia only inherits ancestor preferences
        # automatically for the first load path entry.
        pkg_root = dirname(dirname(selector_path))
        deps_project = write_selector_deps_project(pkg_root, tmp, project)
        projects = project === nothing ? ["@"] : Base.get_projects_workspace_to_root(project)
        select_cmd = gen_build_code(
            selector_path; inherit_project = selector_project === nothing, project = selector_project,
            load_path = [deps_project; projects; "@stdlib"], optimize = true,
            epilogue = selector_self_load_check(pkg_root)
        )
        select_cmd = Cmd(`$select_cmd --compile=min -t1 --startup-file=no $(triplet(platform))`)
        String(read(select_cmd))
    end
    artifacts = TOML.tryparse(meta_toml)
    if artifacts isa TOML.ParserError
        errstr = sprint(showerror, artifacts; context = stderr)
        pkgerror("failed to parse TOML output from running $(repr(selector_path)), got: \n$errstr")
    end
    # Only successful runs are cached; a failing selector is retried on the next call.
    cache_key === nothing || @lock SELECTOR_CACHE_LOCK SELECTOR_CACHE[cache_key] = artifacts
    return artifacts
end

# A hook runs before its package's artifacts are selected, so loading that package
# cannot work reliably: it fails when the artifacts are missing and silently uses stale
# ones otherwise. The package may be loadable through the active project, so the hook
# process checks after the selection that it did not load the package.
function selector_self_load_check(pkg_root::String)
    project_file = projectfile_path(pkg_root; strict = true)
    project_file === nothing && return ""
    (; name, uuid) = Types.read_project(project_file)
    (name === nothing || uuid === nothing) && return ""
    return """
    if haskey(Base.loaded_modules, Base.PkgId(Base.UUID($(repr(string(uuid)))), $(repr(name))))
        println(stderr, "ERROR: the artifact selector of $name loaded $name itself. Selectors run before the artifacts of their package are selected, so they must not load the package; only its dependencies and standard libraries may be loaded.")
        exit(1)
    end
    """
end

# Combine the package's dependency names with the resolved manifest, excluding any
# manifest or preferences in its checkout. Checkout preferences do not apply at runtime.
function write_selector_deps_project(pkg_root::String, dir::String, project::Union{Nothing, String})
    project_file = projectfile_path(pkg_root; strict = true)
    deps = project_file === nothing ? Dict{String, UUID}() : Types.read_project(project_file).deps
    deps_project = Dict{String, Any}(
        "deps" => Dict{String, Any}(name => string(uuid) for (name, uuid) in deps)
    )
    manifest = project === nothing ? nothing : Base.project_file_manifest_path(project)
    manifest === nothing || (deps_project["manifest"] = manifest)
    deps_project_file = joinpath(dir, "Project.toml")
    Types.write_project(deps_project, deps_project_file)
    return deps_project_file
end

function collect_artifacts(
        pkg_root::String;
        platform::AbstractPlatform = HostPlatform(), include_lazy::Bool = false,
        selector_project::Union{Nothing, String} = nothing,
        env_key::Union{Nothing, UInt} = nothing
    )
    # Check to see if this package has an (Julia)Artifacts.toml
    artifacts_tomls = Tuple{String, Base.TOML.TOMLDict}[]
    for f in artifact_names
        artifacts_toml = joinpath(pkg_root, f)
        if isfile(artifacts_toml)
            selector_path = joinpath(pkg_root, ".pkg", "select_artifacts.jl")

            # If there is a dynamic artifact selector, run that in an appropriate sandbox to select artifacts
            if isfile(selector_path)
                artifacts = run_artifact_selector(
                    selector_path, artifacts_toml, platform; selector_project, env_key
                )
                push!(artifacts_tomls, (artifacts_toml, artifacts))
            else
                # Otherwise, use the standard selector from `Artifacts`
                artifacts = select_downloadable_artifacts(artifacts_toml; platform, include_lazy)
                push!(artifacts_tomls, (artifacts_toml, artifacts))
            end
            break
        end
    end
    return artifacts_tomls
end

mutable struct DownloadState
    state::Symbol # is :ready, :running, :done, or :failed
    status::String
    status_update_time::UInt64 # ns
    status_lock::Base.ReentrantLock
    const bar::MiniProgressBar
end

function install_collected_artifacts!(
        ctx::Context, all_collected_artifacts;
        server_registry_info, verbose::Bool, io::IO
    )
    isempty(all_collected_artifacts) && return

    fancyprint = can_fancyprint(io)
    print_lock = Base.ReentrantLock() # for non-fancyprint printing
    ansi_moveup(n::Int) = string("\e[", n, "A")
    ansi_movecol1 = "\e[1G"
    ansi_cleartoend = "\e[0J"
    ansi_cleartoendofline = "\e[0K"
    ansi_enablecursor = "\e[?25h"
    ansi_disablecursor = "\e[?25l"
    download_jobs = Dict{SHA1, Function}()
    download_states = Dict{SHA1, DownloadState}()
    errors = Channel{Any}(Inf)
    is_done = Ref(false)
    longest_name_length = maximum(all_collected_artifacts; init = 0) do (_, artifacts, _)
        maximum(textwidth, keys(artifacts); init = 0)
    end
    for (artifacts_toml, artifacts, pkg_uuid) in all_collected_artifacts
        # For each Artifacts.toml, install each artifact we've collected from it
        for name in keys(artifacts)
            local rname = rpad(name, longest_name_length)
            local hash = SHA1(artifacts[name]["git-tree-sha1"]::String)
            local bar = MiniProgressBar(; header = rname, main = false, indent = 2, color = Base.info_color()::Symbol, mode = :data, always_reprint = true)
            local dstate = DownloadState(:ready, "", time_ns(), Base.ReentrantLock(), bar)
            function progress(total, current; status = "")
                local t = time_ns()
                if isempty(status)
                    dstate.bar.max = total
                    dstate.bar.current = current
                end
                return lock(dstate.status_lock) do
                    dstate.status = status
                    dstate.status_update_time = t
                end
            end
            # Check if the current package is eligible for PkgServer artifact downloads
            local pkg_server_eligible = pkg_uuid !== nothing && Registry.is_pkg_in_pkgserver_registry(pkg_uuid, server_registry_info, ctx.registries)

            # returns a string if exists, or function that downloads the artifact if not
            local ret = ensure_artifact_installed(
                name, artifacts[name], artifacts_toml;
                pkg_server_eligible, verbose, quiet_download = !(usable_io(io)), io, progress
            )
            if ret isa Function
                download_states[hash] = dstate
                download_jobs[hash] =
                    () -> begin
                    try
                        dstate.state = :running
                        ret()
                        if !fancyprint && dstate.bar.max > 1 # if another process downloaded, then max is never set greater than 1
                            @lock print_lock printpkgstyle(io, :Installed, "artifact $rname $(MiniProgressBars.pkg_format_bytes(dstate.bar.max; sigdigits = 1))")
                        end
                    catch
                        dstate.state = :failed
                        rethrow()
                    else
                        dstate.state = :done
                    end
                end
            end
        end
    end

    if !isempty(download_jobs)
        if fancyprint
            t_print = Threads.@spawn begin
                try
                    print(io, ansi_disablecursor)
                    first = Ref(true)
                    timer = Timer(0, interval = 1 / 10)
                    # TODO: Implement as a new MiniMultiProgressBar
                    main_bar = MiniProgressBar(; indent = 2, header = "Installing artifacts", color = :green, mode = :int, always_reprint = true)
                    main_bar.max = length(download_states)
                    # `sprint` draws into a buffer, which does not know the width of the terminal
                    context = IOContext(io, :displaysize => displaysize(io))
                    while !is_done[]
                        main_bar.current = count(x -> x.state == :done, values(download_states))
                        local str = sprint(; context) do iostr
                            first[] || print(iostr, ansi_cleartoend)
                            n_printed = 1
                            show_progress(iostr, main_bar; carriagereturn = false)
                            println(iostr)
                            for dstate in sort!(collect(values(download_states)), by = v -> v.bar.max, rev = true)
                                local status, status_update_time = lock(() -> (dstate.status, dstate.status_update_time), dstate.status_lock)
                                # only update the bar's status message if it is stalled for at least 0.5 s.
                                # If the new status message is empty, go back to showing the bar without waiting.
                                if isempty(status) || time_ns() - status_update_time > UInt64(500_000_000)
                                    dstate.bar.status = status
                                end
                                dstate.state == :running && (dstate.bar.max > 1000 || !isempty(dstate.bar.status)) || continue
                                show_progress(iostr, dstate.bar; carriagereturn = false)
                                println(iostr)
                                n_printed += 1
                            end
                            is_done[] || print(iostr, ansi_moveup(n_printed), ansi_movecol1)
                            first[] = false
                        end
                        print(io, str)
                        wait(timer)
                    end
                    print(io, ansi_cleartoend)
                    main_bar.current = count(x -> x[2].state == :done, download_states)
                    show_progress(io, main_bar; carriagereturn = false)
                    println(io)
                catch e
                    e isa InterruptException || rethrow()
                finally
                    print(io, ansi_enablecursor)
                end
            end
            Base.errormonitor(t_print)
        else
            printpkgstyle(io, :Installing, "$(length(download_jobs)) artifacts")
        end
        sema = Base.Semaphore(ctx.num_concurrent_downloads)
        interrupted = Ref{Bool}(false)
        cancellation = PlatformEngines.DownloadCancellation()
        try
            PlatformEngines.with_download_cancellation(cancellation) do
                @sync for f in values(download_jobs)
                    interrupted[] && break
                    Base.acquire(sema)
                    Threads.@spawn try
                        f()
                    catch e
                        e isa InterruptException && (interrupted[] = true)
                        put!(errors, e)
                    finally
                        Base.release(sema)
                    end
                end
            end
        finally
            # An interrupt unwinds the task waiting above, but the downloads it spawned
            # would otherwise keep transferring in the background until they finished.
            PlatformEngines.cancel_downloads(cancellation)
            # `t_print` loops until `is_done[]`, so if we leave via an interrupt or an
            # error it would otherwise keep drawing the progress bar over the prompt
            # forever, and never restore the cursor it hid.
            is_done[] = true
            if fancyprint
                try
                    wait(t_print)
                catch
                    # already reported by the `errormonitor` above
                end
            end
        end
        close(errors)

        if !isempty(errors)
            all_errors = collect(errors)
            local str = sprint(context = io) do iostr
                for e in all_errors
                    Base.showerror(iostr, e)
                    length(all_errors) > 1 && println(iostr)
                end
            end
            pkgerror("Failed to install some artifacts:\n\n$(strip(str, '\n'))")
        end
    end
    return
end

# Copy the resolved environment and its workspace ancestors. The ancestors supply
# preferences, but all projects must use the resolved manifest in the temporary tree.
function selector_environment(env::EnvCache)
    manifest = copy(env.manifest)
    abspath!(env, manifest)
    # Selectors don't depend on the environment's identity, and the id may be first written
    # after installation, so leave it out to keep the cached selection valid.
    manifest.environment_id = nothing
    manifest.environment_name = nothing
    projects = map(enumerate(Base.get_projects_workspace_to_root(env.project_file))) do (i, file)
        project = copy(i == 1 ? env.project : env.workspace[file])
        # Test resolution can temporarily narrow compat values. Selectors use the
        # resolved manifest and the project's original compat strings.
        reset_all_compat!(project)
        project.manifest = nothing
        empty!(project.workspace)
        i == 1 || (project.workspace["projects"] = ["child"])
        # Source overrides are resolver inputs; the manifest already records their paths.
        empty!(project.sources)
        preferences = Pair{String, String}[]
        for name in Base.preferences_names
            preferences_file = joinpath(dirname(file), name)
            isfile(preferences_file) && push!(preferences, name => read(preferences_file, String))
        end
        (; project, preferences)
    end
    return (; projects, manifest)
end

# Use content rather than the temporary location so checks after writing the user's
# environment can reuse the selection made during installation.
function selector_env_key(env::EnvCache)
    (; projects, manifest) = selector_environment(env)
    key = hash(sprint(Types.write_manifest, manifest))
    for (; project, preferences) in projects
        key = hash(sprint(Types.write_project, Types.destructure(project)), key)
        for (name, content) in preferences
            key = hash(content, hash(name, key))
        end
    end
    return key
end

function with_resolved_artifact_env(f::Function, env::EnvCache)
    return mktempdir() do tmp
        (; projects, manifest) = selector_environment(env)
        Types.write_manifest(manifest, manifestfile_path(tmp))
        # Recreate the ancestry so Julia merges workspace preferences with its usual
        # UUID mapping and precedence, without exposing unrelated stacked environments.
        for (; project, preferences) in reverse(projects)
            mkpath(tmp)
            Types.write_project(project, projectfile_path(tmp))
            for (name, content) in preferences
                write(joinpath(tmp, name), content)
            end
            tmp = joinpath(tmp, "child")
        end
        return f(projectfile_path(dirname(tmp)))
    end
end

const ArtifactPackageInfo = NamedTuple{
    (:root, :uuid, :has_selector), Tuple{String, Union{UUID, Nothing}, Bool},
}

has_artifact_selector(pkg_root::String) = isfile(joinpath(pkg_root, ".pkg", "select_artifacts.jl"))

# Collect the source roots whose artifacts need to be considered: every package in `pkgs`
# (given as `uuid => pkg` pairs) with a source directory, plus the project itself even if
# it is not a package.
function artifact_package_info(env::EnvCache, pkgs; julia_version = VERSION, include_project::Bool = true)
    pkg_info = ArtifactPackageInfo[]
    for (uuid, pkg) in pkgs
        pkg_root = source_path(env.manifest_file, pkg, julia_version)
        pkg_root === nothing && continue
        push!(pkg_info, (; root = pkg_root, uuid, has_selector = has_artifact_selector(pkg_root)))
    end
    project_root = dirname(env.project_file)
    if include_project && !any(info -> info.root == project_root, pkg_info)
        push!(
            pkg_info, (;
                root = project_root,
                uuid = env.pkg !== nothing ? env.pkg.uuid : nothing,
                has_selector = has_artifact_selector(project_root),
            )
        )
    end
    return pkg_info
end

# Group the packages with an artifact selector into levels such that no selector in a
# level depends on a package with a selector in the same or a later level. A selector
# dependency must be able to initialize before its consumer's hook runs.
function selector_levels(env::EnvCache, pkg_info::Vector{ArtifactPackageInfo})
    levels = Vector{ArtifactPackageInfo}[]
    selector_pkg_info = Dict{Union{UUID, Nothing}, ArtifactPackageInfo}(info.uuid => info for info in pkg_info if info.has_selector)
    isempty(selector_pkg_info) && return levels

    selector_uuids = Set{UUID}(uuid for uuid in keys(selector_pkg_info) if uuid !== nothing)
    selector_dependencies = Dict{Union{UUID, Nothing}, Set{UUID}}()
    for uuid in keys(selector_pkg_info)
        roots = if uuid === nothing || Types.is_project_uuid(env, uuid)
            values(env.project.deps)
        else
            values(manifest_info(env.manifest, uuid).deps)
        end
        dependencies = _get_deps!(Set{UUID}(), env, roots)
        selector_dependencies[uuid] = intersect(dependencies, selector_uuids)
        uuid !== nothing && delete!(selector_dependencies[uuid], uuid)
    end

    remaining = Set(keys(selector_pkg_info))
    completed = Set{Union{UUID, Nothing}}()
    while !isempty(remaining)
        ready = filter(uuid -> selector_dependencies[uuid] ⊆ completed, remaining)
        if isempty(ready)
            names = sort!([selector_pkg_info[uuid].root for uuid in remaining])
            pkgerror("artifact selectors have a cyclic dependency: $(join(names, ", "))")
        end
        push!(levels, sort!([selector_pkg_info[uuid] for uuid in ready]; by = info -> info.root))
        union!(completed, ready)
        setdiff!(remaining, ready)
    end
    return levels
end

const CollectedArtifact = Tuple{String, Base.TOML.TOMLDict, Union{UUID, Nothing}}

function collect_package_artifacts(
        info, used_artifact_tomls;
        platform::AbstractPlatform, include_lazy::Bool,
        selector_project::Union{Nothing, String} = nothing,
        env_key::Union{Nothing, UInt} = nothing
    )
    artifacts = collect_artifacts(info.root; platform, include_lazy, selector_project, env_key)
    union!(used_artifact_tomls, map(first, artifacts))
    # Fixed eltype so that the specializations downstream do not depend on whether the project has a uuid
    return CollectedArtifact[(artifacts_toml, artifacts, info.uuid) for (artifacts_toml, artifacts) in artifacts]
end

function download_artifacts(
        ctx::Context, pkgs;
        platform::AbstractPlatform = HostPlatform(),
        julia_version = VERSION,
        verbose::Bool = false,
        io::IO = stderr_f(),
        include_lazy::Bool = false,
        include_project::Bool = true
    )
    env = ctx.env
    io = ctx.io
    pkg_uuids = Set(pkg.uuid for pkg in pkgs)
    manifest_pkgs = [uuid => manifest_info(env.manifest, uuid) for uuid in keys(env.manifest) if uuid in pkg_uuids]
    pkg_info = artifact_package_info(env, manifest_pkgs; julia_version, include_project)
    used_artifact_tomls = Set{String}()

    # A selector dependency must be able to initialize before its consumer's hook runs.
    # Install all statically selected artifacts first, retaining parallel downloads.
    static_pkg_info = filter(info -> !info.has_selector, pkg_info)
    static_artifacts = reduce(
        vcat,
        map(
            info -> collect_package_artifacts(
                info, used_artifact_tomls; platform, include_lazy
            ),
            static_pkg_info,
        );
        init = CollectedArtifact[]
    )
    levels = selector_levels(env, pkg_info)
    # Check what registries the current pkg server tracks, but don't ask when there is nothing that could be served,
    # e.g. in offline mode with all artifacts installed (#4580)
    all_installed = all(static_artifacts) do (_, artifacts, _)
        all(meta -> artifact_exists(SHA1(meta["git-tree-sha1"]::String)), values(artifacts))
    end
    server_registry_info = if all_installed && isempty(levels)
        nothing
    else
        Registry.pkg_server_registry_info()
    end
    install_collected_artifacts!(ctx, static_artifacts; server_registry_info, verbose, io)

    if !isempty(levels)
        env_key = selector_env_key(env)
        with_resolved_artifact_env(env) do selector_project
            # Run each level's selectors, then download their artifacts concurrently
            # before starting selectors that may load those packages.
            for level in levels
                selected_artifacts = reduce(
                    vcat,
                    [
                        collect_package_artifacts(
                                info, used_artifact_tomls;
                                platform, include_lazy, selector_project, env_key,
                            ) for info in level
                    ];
                    init = CollectedArtifact[]
                )
                install_collected_artifacts!(
                    ctx, selected_artifacts; server_registry_info, verbose, io
                )
            end
        end
    end

    return write_env_usage(used_artifact_tomls, "artifact_usage.toml")
end

function download_artifacts(
        ctx::Context;
        platform::AbstractPlatform = HostPlatform(),
        julia_version = VERSION,
        verbose::Bool = false,
        io::IO = stderr_f(),
        include_lazy::Bool = false
    )
    return download_artifacts(ctx, values(ctx.env.manifest); platform, julia_version, verbose, io, include_lazy)
end

function check_artifacts_downloaded(
        pkg_root::String;
        platform::AbstractPlatform = HostPlatform(), selector_project::Union{Nothing, String} = nothing,
        env_key::Union{Nothing, UInt} = nothing, run_selectors::Bool = true
    )
    # Without running the selector there is no way to know which artifacts it would pick,
    # so callers that opt out treat such packages as downloaded. Installation still runs
    # the selector, so a missing selection is corrected there.
    run_selectors || !has_artifact_selector(pkg_root) || return true
    collected_artifacts = try
        collect_artifacts(pkg_root; platform, selector_project, env_key)
    catch err
        err isa ProcessFailedException || rethrow()
        # Dependencies may be missing, particularly during a status check. Report the
        # package as not downloaded and let installation retry the selector after
        # bootstrapping its dependencies.
        @debug "Artifact selector failed" pkg_root exception = err
        return false
    end
    for (artifacts_toml, artifacts) in collected_artifacts
        for name in keys(artifacts)
            if !artifact_exists(Base.SHA1(artifacts[name]["git-tree-sha1"]))
                return false
            end
        end
    end
    return true
end


function find_urls(registries::Vector{Registry.RegistryInstance}, uuid::UUID)
    urls = Set{String}()
    for reg in registries
        reg_pkg = get(reg, uuid, nothing)
        reg_pkg === nothing && continue
        info = Registry.registry_info(reg, reg_pkg)
        repo = info.repo
        repo === nothing && continue
        push!(urls, repo)
    end
    return urls
end


download_source(ctx::Context; readonly::Bool = true, tmpdir::Union{Nothing, String} = nothing) =
    download_source(ctx, collect(values(ctx.env.manifest)); readonly, tmpdir)

function count_artifacts(pkg_root::String; platform::AbstractPlatform = HostPlatform())
    for f in artifact_names
        artifacts_toml = joinpath(pkg_root, f)
        if isfile(artifacts_toml)
            eager = select_downloadable_artifacts(artifacts_toml; platform, include_lazy = false)
            all_matching = select_downloadable_artifacts(artifacts_toml; platform, include_lazy = true)
            return (length(eager), length(all_matching) - length(eager))
        end
    end
    return nothing
end

function artifact_suffix(artifact_counts)
    artifact_counts === nothing && return ""
    n_eager, n_lazy = artifact_counts
    n_eager + n_lazy == 0 && return " (no artifacts on this platform)"
    return ""
end

# The fields of a `PackageSpec` or `PackageEntry` that downloading uses, so that the
# download code below is compiled once for both.
struct DownloadPkg
    name::Union{Nothing, String}
    uuid::Union{Nothing, UUID}
    version::Union{Nothing, Types.VersionTypes, String}
    tree_hash::Union{Nothing, SHA1}
end

# With `tmpdir`, sources that are not installed are downloaded into it instead of the depot.
function download_source(ctx::Context, pkgs; readonly::Bool = true, tmpdir::Union{Nothing, String} = nothing)
    pidfile_stale_age = 10 # recommended value is about 3-5x an estimated normal download time (i.e. 2-3s)
    pkgs_to_install = NamedTuple{(:pkg, :urls, :path), Tuple{DownloadPkg, Set{String}, String}}[]
    for pkg in pkgs
        tracking_registered_version(pkg, ctx.julia_version) || continue
        path = source_path(ctx.env.manifest_file, pkg, ctx.julia_version)
        path === nothing && continue
        if tmpdir !== nothing
            ispath(path) && continue
            push!(pkgs_to_install, (; pkg = DownloadPkg(pkg.name, pkg.uuid, pkg.version, pkg.tree_hash), urls = find_urls(ctx.registries, pkg.uuid), path = joinpath(tmpdir, "packages", string(pkg.uuid))))
            continue
        end
        if ispath(path) && iswritable(path)
            pidfile = path * ".pid"
        else
            # If the path is not writable, we cannot create a pidfile there so use one in the first depot.
            # (pidlocking probably isn't needed as in this case the package source logically is alredy installed
            # in the readonly depot, but keep the pidfile logic for consistency)
            dir = joinpath(depots1(), "packages", pkg.name)
            mkpath(dir)
            iswritable(dir) || pkgerror("The primary depot is not writable")
            pidfile = joinpath(dir, basename(path) * ".pid")
        end

        FileWatching.mkpidlock(() -> ispath(path), pidfile, stale_age = pidfile_stale_age) && continue
        urls = find_urls(ctx.registries, pkg.uuid)
        push!(pkgs_to_install, (; pkg = DownloadPkg(pkg.name, pkg.uuid, pkg.version, pkg.tree_hash), urls, path))
    end
    done_verb = tmpdir === nothing ? :Installed : :Downloaded
    return download_source(ctx, pkgs_to_install, readonly, pidfile_stale_age, done_verb)
end

function download_source(
        ctx::Context, pkgs_to_install::Vector{NamedTuple{(:pkg, :urls, :path), Tuple{DownloadPkg, Set{String}, String}}},
        readonly::Bool, pidfile_stale_age::Int, done_verb::Symbol
    )
    length(pkgs_to_install) == 0 && return Set{UUID}()

    ########################################
    # Install from archives asynchronously #
    ########################################

    missed_packages = eltype(pkgs_to_install)[]
    # Falling back to git is quiet, so these are reported if that fails as well
    archive_errors = Dict{UUID, Vector{Pair{String, Any}}}()
    widths = [textwidth(pkg.name) for (pkg, _) in pkgs_to_install]
    max_name = maximum(widths; init = 0)

    # Check what registries the current pkg server tracks
    server_registry_info = Registry.pkg_server_registry_info()

    # use eager throw version
    Base.Experimental.@sync begin
        jobs = Channel{eltype(pkgs_to_install)}(ctx.num_concurrent_downloads)
        results = Channel(ctx.num_concurrent_downloads)

        @async begin
            for pkg in pkgs_to_install
                put!(jobs, pkg)
            end
        end

        for i in 1:ctx.num_concurrent_downloads # (default 8)
            @async begin
                for (pkg, urls, path) in jobs
                    mkpath(dirname(path)) # the `packages/Package` dir needs to exist for the pidfile to be created
                    FileWatching.mkpidlock(path * ".pid", stale_age = pidfile_stale_age) do
                        if ispath(path)
                            put!(results, (pkg, nothing, (urls, path)))
                            return
                        end
                        if ctx.use_git_for_all_downloads
                            put!(results, (pkg, false, (urls, path)))
                            return
                        end
                        archive_urls = Pair{String, Bool}[]
                        # Check if the current package is available in one of the registries being tracked by the pkg server
                        # In that case, download from the package server
                        if Registry.is_pkg_in_pkgserver_registry(pkg.uuid, server_registry_info, ctx.registries)
                            server, registry_info = server_registry_info
                            url = "$server/package/$(pkg.uuid)/$(pkg.tree_hash)"
                            push!(archive_urls, url => true)
                        end
                        for repo_url in urls
                            url = get_archive_url_for_version(repo_url, pkg.tree_hash)
                            url !== nothing && push!(archive_urls, url => false)
                        end
                        try
                            errors = archive_errors[pkg.uuid] = Pair{String, Any}[]
                            success = install_archive(archive_urls, pkg.tree_hash, path; name = pkg.name, io = ctx.io, errors)
                            if success && readonly
                                set_readonly(path) # In add mode, files should be read-only
                            end
                            if ctx.use_only_tarballs_for_downloads && !success
                                pkgerror("failed to get tarball from $(urls)", archive_errors_string(errors))
                            end
                            put!(results, (pkg, success, (urls, path)))
                        catch err
                            put!(results, (pkg, err, catch_backtrace()))
                        end
                    end
                end
            end
        end

        bar = MiniProgressBar(;
            indent = 1, header = "Downloading packages", color = Base.info_color(),
            mode = :int, always_reprint = true
        )
        bar.max = length(pkgs_to_install)
        fancyprint = can_fancyprint(ctx.io)
        # `sprint` draws into a buffer, which does not know the width of the terminal
        context = IOContext(ctx.io, :displaysize => displaysize(ctx.io))
        try
            for i in 1:length(pkgs_to_install)
                pkg::DownloadPkg, exc_or_success_or_nothing, bt_or_pathurls = take!(results)
                if exc_or_success_or_nothing isa Exception
                    exc = exc_or_success_or_nothing
                    pkgerror("Error when installing package $(pkg.name):\n", sprint(Base.showerror, exc, bt_or_pathurls))
                end
                if exc_or_success_or_nothing === nothing
                    continue # represents when another process did the install
                end
                success = exc_or_success_or_nothing::Bool
                (urls, path) = bt_or_pathurls::Tuple{Set{String}, String}
                success || push!(missed_packages, (; pkg, urls, path))
                bar.current = i
                str = sprint(; context) do io
                    if success
                        fancyprint && print_progress_bottom(io)
                        vstr = if pkg.version !== nothing
                            "v$(pkg.version)"
                        else
                            short_treehash = string(pkg.tree_hash)[1:16]
                            "[$short_treehash]"
                        end
                        artifact_str = artifact_suffix(count_artifacts(path))
                        printpkgstyle(io, done_verb, string(rpad(pkg.name * " ", max_name + 2, "─"), " ", vstr, artifact_str))
                        fancyprint && show_progress(io, bar)
                    end
                end
                print(ctx.io, str)
            end
        finally
            fancyprint && end_progress(ctx.io, bar)
            close(jobs)
        end
    end

    ##################################################
    # Use LibGit2 to download any remaining packages #
    ##################################################
    for (pkg, urls, path) in missed_packages
        FileWatching.mkpidlock(path * ".pid", stale_age = pidfile_stale_age) do
            ispath(path) && return
            try
                install_git(ctx.io, pkg.uuid, pkg.name, pkg.tree_hash, urls, path)
            catch err
                errors = get(archive_errors, pkg.uuid, Pair{String, Any}[])
                (err isa InterruptException || isempty(errors)) && rethrow()
                pkgerror("Error when installing package $(pkg.name):\n", sprint(showerror, err), archive_errors_string(errors))
            end
            readonly && set_readonly(path)
            vstr = if pkg.version !== nothing
                "v$(pkg.version)"
            else
                short_treehash = string(pkg.tree_hash)[1:16]
                "[$short_treehash]"
            end
            artifact_str = artifact_suffix(count_artifacts(path))
            printpkgstyle(ctx.io, done_verb, string(rpad(pkg.name * " ", max_name + 2, "─"), " ", vstr, artifact_str))
        end
    end

    return Set{UUID}(entry.pkg.uuid for entry in pkgs_to_install)
end

################################
# Manifest update and pruning #
################################

function prune_manifest(env::EnvCache)
    # if project uses another manifest, only prune project entry in manifest
    if isempty(env.workspace) && dirname(env.project_file) != dirname(env.manifest_file)
        proj_entry = env.manifest[env.project.uuid]
        proj_entry.deps = env.project.deps
    else
        keep = Set(values(env.project.deps))
        if env.pkg !== nothing
            push!(keep, env.pkg.uuid)
        end
        for (_, project) in env.workspace
            keep = union(keep, collect(values(project.deps)))
            if project.uuid !== nothing
                push!(keep, project.uuid)
            end
        end
        env.manifest = prune_manifest(env.manifest, keep)
    end
    return env.manifest
end

function prune_manifest(manifest::Manifest, keep::Set{UUID})
    prune_deps(manifest, keep)
    manifest.deps = Dict(uuid => entry for (uuid, entry) in manifest if uuid in keep)
    return manifest
end

function prune_deps(iterator, keep::Set{UUID})
    while !isempty(keep)
        clean = true
        for (uuid, entry) in iterator
            uuid in keep || continue
            for dep in values(entry.deps)
                dep in keep && continue
                push!(keep, dep)
                clean = false
            end
        end
        clean && break
    end
    return
end

function record_project_hash(env::EnvCache, julia_version::Union{Nothing, VersionNumber} = VERSION)
    # `[sources]` is part of the hash, so update it first to match what `write_env` will write
    Types.update_project_sources!(env)
    project_hash = Types.project_resolve_hash(env, julia_version)
    env.manifest.project_hash = SHA1(project_hash)
    return project_hash
end

#########
# Build #
#########
get_deps(env::EnvCache, new_uuids::Set{UUID}) = _get_deps!(Set{UUID}(), env, new_uuids)
function _get_deps!(collected_uuids::Set{UUID}, env::EnvCache, new_uuids)
    for uuid in new_uuids
        is_stdlib(uuid) && continue
        uuid in collected_uuids && continue
        push!(collected_uuids, uuid)
        children_uuids = if Types.is_project_uuid(env, uuid)
            Set(values(env.project.deps))
        else
            info = manifest_info(env.manifest, uuid)
            if info === nothing
                pkgerror("could not find manifest entry for package with uuid $(uuid)")
            end
            Set(values(info.deps))
        end
        _get_deps!(collected_uuids, env, children_uuids)
    end
    return collected_uuids
end

# TODO: This function should be replaceable with `is_instantiated` but
# see https://github.com/JuliaLang/Pkg.jl/issues/2470
function any_package_not_installed(manifest::Manifest)
    for (uuid, entry) in manifest
        if Base.locate_package(Base.PkgId(uuid, entry.name)) === nothing
            return true
        end
    end
    return false
end

function build(ctx::Context, uuids::Set{UUID}, verbose::Bool; allow_reresolve::Bool = true)
    if any_package_not_installed(ctx.env.manifest) || !isfile(ctx.env.manifest_file)
        Pkg.instantiate(ctx, allow_build = false, allow_autoprecomp = false)
    end
    all_uuids = get_deps(ctx.env, uuids)
    return build_versions(ctx, all_uuids; verbose, allow_reresolve)
end

function dependency_order_visit!(
        order::Dict{UUID, Int}, seen::Vector{UUID}, counter::Base.RefValue{Int},
        env::EnvCache, uuid::UUID, cycles::Vector{Vector{UUID}}
    )
    if uuid in seen
        push!(cycles, push!(seen[findfirst(==(uuid), seen):end], uuid))
        return
    end
    haskey(order, uuid) && return
    push!(seen, uuid)
    deps = if Types.is_project_uuid(env, uuid)
        values(env.project.deps)
    else
        entry = manifest_info(env.manifest, uuid)
        values(entry.deps)
    end
    for dep in deps
        dependency_order_visit!(order, seen, counter, env, dep, cycles)
    end
    pop!(seen)
    counter[] += 1
    order[uuid] = counter[]
    return
end

# The dependency cycles found are pushed to `cycles`, each as a path that starts and ends with the same package.
function dependency_order_uuids(env::EnvCache, uuids::Vector{UUID}; cycles::Vector{Vector{UUID}} = Vector{UUID}[])::Dict{UUID, Int}
    order = Dict{UUID, Int}()
    seen = UUID[]
    counter = Ref(0)
    for uuid in uuids
        dependency_order_visit!(order, seen, counter, env, uuid, cycles)
    end
    return order
end

function gen_build_code(
        build_file::String;
        inherit_project::Bool = false,
        project::Union{Nothing, String} = nothing,
        load_path::Union{Nothing, Vector{String}} = nothing,
        optimize::Bool = false,
        epilogue::String = ""
    )
    inherit_project && project !== nothing && error("cannot both inherit and explicitly set a project")
    code = """
    $(Base.load_path_setup_code(false))
    if $(load_path !== nothing)
        append!(empty!(Base.LOAD_PATH), $(repr(load_path)))
    end
    cd($(repr(dirname(build_file))))
    include($(repr(build_file)))
    $epilogue
    """
    # This will make it so that running Pkg.build runs the build in a session with --startup=no
    # *unless* the parent julia session is started with --startup=yes explicitly.
    startup_flag = Base.JLOptions().startupfile == 1 ? "yes" : "no"
    project = inherit_project ? Base.active_project() : project
    return ```
    $(Base.julia_cmd()) $(optimize ? `` : `-O0`) --color=no --history-file=no
    --startup-file=$startup_flag
    $(project === nothing ? `` : `--project=$project`)
    --eval $code
    ```
end

with_load_path(f::Function, new_load_path::String) = with_load_path(f, [new_load_path])
function with_load_path(f::Function, new_load_path::Vector{String})
    old_load_path = copy(Base.LOAD_PATH)
    copy!(Base.LOAD_PATH, new_load_path)
    return try
        f()
    finally
        copy!(LOAD_PATH, old_load_path)
    end
end

const PkgUUID = "44cfe95a-1eb2-52ea-b672-e2afdf69b78f"
pkg_scratchpath() = joinpath(depots1(), "scratchspaces", PkgUUID)

builddir(source_path::String) = joinpath(source_path, "deps")
buildfile(source_path::String) = joinpath(builddir(source_path), "build.jl")

function manifest_deps_closure(env::EnvCache, uuids)
    entries = PackageEntry[]
    for uuid in keys(dependency_order_uuids(env, collect(UUID, uuids)))
        entry = manifest_info(env.manifest, uuid)
        entry === nothing || push!(entries, entry)
    end
    return entries
end

# Repos are checked out into the depot even in lazy mode, so those packages and their dependencies
# are installed fully instead of being left without artifacts or builds.
function install_lazy_checkouts(ctx::Context, new_git::Set{UUID}; platform::AbstractPlatform = HostPlatform())
    uuids = filter(uuid -> haskey(ctx.env.manifest, uuid), new_git)
    # repos can also be checked out while resolving, e.g. for the `[sources]` of another repo
    for (uuid, entry) in ctx.env.manifest
        (entry.repo.source === nothing || entry.tree_hash === nothing) && continue
        old_entry = manifest_info(ctx.env.original_manifest, uuid)
        (old_entry === nothing || old_entry.tree_hash != entry.tree_hash) && push!(uuids, uuid)
    end
    isempty(uuids) && return
    closure = manifest_deps_closure(ctx.env, uuids)
    new_apply = download_source(ctx, closure)
    # the project's own artifacts may need packages outside of this closure
    download_artifacts(ctx, closure; platform, julia_version = ctx.julia_version, include_project = false)
    return build_versions(ctx, union(new_apply, uuids))
end

function print_lazy_note(io::IO)
    cmd = Pkg.in_repl_mode() ? "pkg> instantiate" : "Pkg.instantiate()"
    return printpkgstyle(io, :Info, "Run `$cmd` to finish installing.", color = Base.info_color())
end

function build_versions(ctx::Context, uuids::Set{UUID}; verbose = false, allow_reresolve::Bool = true)
    # collect builds for UUIDs with `deps/build.jl` files
    builds = Tuple{UUID, String, String, VersionNumber}[]
    for uuid in uuids
        is_stdlib(uuid) && continue
        if Types.is_project_uuid(ctx.env, uuid)
            path = dirname(ctx.env.project_file)
            name = ctx.env.pkg.name
            version = ctx.env.pkg.version
        else
            entry = manifest_info(ctx.env.manifest, uuid)
            if entry === nothing
                error("could not find entry with uuid $uuid in manifest $(ctx.env.manifest_file)")
            end
            name = entry.name
            path = source_path(ctx.env.manifest_file, entry)
            if path === nothing
                pkgerror("Failed to find path for package $name")
            end
            version = something(entry.version, v"0.0")
        end
        ispath(path) || error("Build path for $name does not exist: $path")
        ispath(buildfile(path)) && push!(builds, (uuid, name, path, version))
    end
    # toposort builds by dependencies
    build_uuids = UUID[first(build) for build in builds]
    cycles = Vector{UUID}[]
    order = dependency_order_uuids(ctx.env, build_uuids; cycles)
    for cycle in cycles
        any(in(build_uuids), cycle) || continue
        names = map(cycle) do uuid
            Types.is_project_uuid(ctx.env, uuid) ? ctx.env.pkg.name : manifest_info(ctx.env.manifest, uuid).name
        end
        @warn "Dependency cycle `$(join(names, " → "))` involves packages with build scripts, building them in an arbitrary order"
    end
    sort!(builds, by = build -> order[first(build)])
    max_name = maximum(build -> textwidth(build[2]), builds; init = 0)

    bar = MiniProgressBar(;
        indent = 2, header = "Building packages", color = Base.info_color(),
        mode = :int, always_reprint = true
    )
    bar.max = length(builds)
    fancyprint = can_fancyprint(ctx.io)
    fancyprint && start_progress(ctx.io, bar)

    # build each package versions in a child process
    try
        for (n, (uuid, name, source_path, version)) in enumerate(builds)
            pkg = PackageSpec(; uuid = uuid, name = name, version = version)
            build_file = buildfile(source_path)
            # compatibility shim
            local build_project_override
            build_project_preferences = if isfile(projectfile_path(builddir(source_path)))
                build_project_override = nothing
                with_load_path([builddir(source_path), Base.LOAD_PATH...]) do
                    Base.get_preferences()
                end
            else
                build_project_override = gen_target_project(ctx, pkg, source_path, "build")
                with_load_path([something(projectfile_path(source_path)), Base.LOAD_PATH...]) do
                    Base.get_preferences()
                end
            end

            # Put log output in Pkg's scratchspace if the package is content addressed
            # by tree sha and in the build directory if it is tracked by path etc.
            entry = manifest_info(ctx.env.manifest, uuid)
            if entry !== nothing && entry.tree_hash !== nothing
                key = string(entry.tree_hash)
                scratch = joinpath(pkg_scratchpath(), key)
                mkpath(scratch)
                create_cachedir_tag(joinpath(depots1(), "scratchspaces"))
                log_file = joinpath(scratch, "build.log")
                # Associate the logfile with the package being built
                dict = Dict{String, Any}()
                inner_dict = Dict{String, Any}()
                inner_dict["time"] = Dates.now()
                inner_dict["parent_projects"] = [projectfile_path(source_path)]
                dict[scratch] = [inner_dict]
                open(joinpath(depots1(), "logs", "scratch_usage.toml"), "a") do io
                    TOML.print(io, dict)
                end
            else
                log_file = splitext(build_file)[1] * ".log"
            end

            fancyprint && print_progress_bottom(ctx.io)

            printpkgstyle(
                ctx.io, :Building,
                rpad(name * " ", max_name + 1, "─") * "→ " * pathrepr(log_file)
            )
            bar.current = n - 1

            fancyprint && show_progress(ctx.io, bar)

            let log_file = log_file
                sandbox(ctx, pkg, builddir(source_path), build_project_override; preferences = build_project_preferences, allow_reresolve) do
                    flush(ctx.io)
                    ok = open(log_file, "w") do log
                        std = verbose ? ctx.io : log
                        success(
                            pipeline(
                                gen_build_code(buildfile(source_path)),
                                stdout = std, stderr = std
                            )
                        )
                    end
                    ok && return
                    n_lines = isinteractive() ? 100 : 5000
                    # TODO: Extract last n  lines more efficiently
                    log_lines = readlines(log_file)
                    log_show = join(log_lines[max(1, length(log_lines) - n_lines):end], '\n')
                    full_log_at, last_lines =
                    if length(log_lines) > n_lines
                        "\n\nFull log at $log_file",
                            ", showing the last $n_lines of log"
                    else
                        "", ""
                    end
                    pkgerror("Error building `$(pkg.name)`$last_lines: \n$log_show$full_log_at")
                end
            end
        end
    finally
        fancyprint && end_progress(ctx.io, bar)
    end
    return
end

##############
# Operations #
##############
function rm(ctx::Context, pkgs::Vector{PackageSpec}; mode::PackageMode)
    drop = Set{UUID}()
    # find manifest-mode drops
    if mode == PKGMODE_MANIFEST
        for pkg in pkgs
            info = manifest_info(ctx.env.manifest, pkg.uuid)
            if info !== nothing
                push!(drop, pkg.uuid)
            else
                str = has_name(pkg) ? pkg.name : string(pkg.uuid)
                @warn("`$str` not in manifest, ignoring")
            end
        end
    end
    # Drop packages that transitively depend on a removed manifest entry.
    if !isempty(drop)
        dependents = manifest_dependents_map(ctx.env.manifest)
        worklist = collect(drop)
        while !isempty(worklist)
            uuid = pop!(worklist)
            for r in get(dependents, uuid, ())
                if r ∉ drop
                    push!(drop, r)
                    push!(worklist, r)
                end
            end
        end
    end
    # find project-mode drops
    if mode == PKGMODE_PROJECT
        for pkg in pkgs
            found = false
            for (name::String, uuid::UUID) in ctx.env.project.deps
                pkg.name == name || pkg.uuid == uuid || continue
                pkg.name == name ||
                    error("project file name mismatch for `$uuid`: $(pkg.name) ≠ $name")
                pkg.uuid == uuid ||
                    error("project file UUID mismatch for `$name`: $(pkg.uuid) ≠ $uuid")
                push!(drop, uuid)
                found = true
                break
            end
            found && continue
            str = has_name(pkg) ? pkg.name : string(pkg.uuid)
            @warn("`$str` not in project, ignoring")
        end
    end
    # delete drops from project
    n = length(ctx.env.project.deps)
    filter!(ctx.env.project.deps) do (_, uuid)
        uuid ∉ drop
    end
    if length(ctx.env.project.deps) == n
        println(ctx.io, "No changes")
        return
    end
    # only declare `compat` for remaining direct or `extra` dependencies
    # `julia` is always an implicit direct dependency
    filter!(ctx.env.project.compat) do (name, _)
        name == "julia" || name in keys(ctx.env.project.deps) || name in keys(ctx.env.project.extras) || name in keys(ctx.env.project.weakdeps)
    end
    filter!(ctx.env.project.compat_overrides) do (name, _)
        name in keys(ctx.env.project.deps) || name in keys(ctx.env.project.weakdeps)
    end
    filter!(ctx.env.project.sources) do (name, _)
        name in keys(ctx.env.project.deps) || name in keys(ctx.env.project.extras)
    end
    deps_names = union(keys(ctx.env.project.deps), keys(ctx.env.project.extras))
    filter!(ctx.env.project.targets) do (target, deps)
        !isempty(filter!(in(deps_names), deps))
    end
    # the project may have an entry in the manifest (e.g. if something depends back on it),
    # which mirrors the project deps and therefore needs the drops removed as well
    proj_entry = manifest_info(ctx.env.manifest, Types.project_uuid(ctx.env))
    if proj_entry !== nothing
        filter!(proj_entry.deps) do (_, uuid)
            uuid ∉ drop
        end
    end
    # only keep reachable manifest entries
    prune_manifest(ctx.env)
    record_project_hash(ctx.env, ctx.julia_version)
    # update project & manifest
    write_env(ctx.env)
    return show_update(ctx.env, ctx.registries; io = ctx.io)
end

update_package_add(ctx::Context, pkg::PackageSpec, ::Nothing, is_dep::Bool) = pkg
function update_package_add(ctx::Context, pkg::PackageSpec, entry::PackageEntry, is_dep::Bool)
    if entry.pinned
        requested = if (pkg.repo.source !== nothing && pkg.repo.source != entry.repo.source) ||
                (pkg.repo.rev !== nothing && pkg.repo.rev != entry.repo.rev)
            "`$(something(pkg.repo.source, ""))$(pkg.repo.rev === nothing ? "" : "#$(pkg.repo.rev)")`"
        elseif pkg.version != VersionSpec() && !(
                entry.version isa VersionNumber &&
                    (pkg.version isa VersionNumber ? entry.version == pkg.version : entry.version in pkg.version)
            )
            "version `$(pkg.version)`"
        end
        if requested !== nothing
            printpkgstyle(
                ctx.io, :Warning, "`$(pkg.name)` is pinned at `v$(entry.version)`: ignoring the requested $requested. \
                Unpin it with `free $(pkg.name)` first.", color = Base.warn_color()
            )
        elseif pkg.version == VersionSpec()
            println(ctx.io, "`$(pkg.name)` is pinned at `v$(entry.version)`: maintaining pinned version")
        end
        return PackageSpec(;
            uuid = pkg.uuid, name = pkg.name, pinned = true,
            version = entry.version, tree_hash = entry.tree_hash,
            path = entry.path, repo = entry.repo
        )
    end
    if entry.path !== nothing || entry.repo.source !== nothing || pkg.repo.source !== nothing
        return pkg # overwrite everything, nothing to copy over
    end
    if is_stdlib(pkg.uuid, ctx.julia_version)
        return pkg # stdlibs are not versioned like other packages
    elseif is_dep && (
            (isa(pkg.version, VersionNumber) && entry.version == pkg.version) ||
                (!isa(pkg.version, VersionNumber) && entry.version ∈ pkg.version && satisfies_compat(ctx.env, pkg.name, entry))
        )
        # leave the package as is at the installed version
        return PackageSpec(;
            uuid = pkg.uuid, name = pkg.name, version = entry.version,
            tree_hash = entry.tree_hash
        )
    end
    # adding a new version not compatible with the old version, so we just overwrite
    return pkg
end

# Update registries AND read them back in.
function update_registries(ctx::Context; force::Bool = true, kwargs...)
    OFFLINE_MODE[] && return
    !force && UPDATED_REGISTRY_THIS_SESSION[] && return
    Registry.update(; io = ctx.io, kwargs...)
    copy!(ctx.registries, Registry.reachable_registries())
    return UPDATED_REGISTRY_THIS_SESSION[] = true
end

function is_all_registered(registries::Vector{Registry.RegistryInstance}, pkgs::Vector{PackageSpec})
    pkgs = filter(tracking_registered_version, pkgs)
    for pkg in pkgs
        if !any(r -> haskey(r, pkg.uuid), registries)
            return pkg
        end
    end
    return true
end

function check_registered(registries::Vector{Registry.RegistryInstance}, pkgs::Vector{PackageSpec})
    if isempty(registries) && !isempty(pkgs)
        registry_pkgs = filter(tracking_registered_version, pkgs)
        if !isempty(registry_pkgs)
            pkgerror("no registries have been installed. Cannot resolve the following packages:\n$(join(map(pkg -> "  " * err_rep(pkg), registry_pkgs), "\n"))")
        end
    end
    pkg = is_all_registered(registries, pkgs)
    if pkg isa PackageSpec
        msg = "expected package $(err_rep(pkg)) to be registered"
        # check if the name exists in the registry with a different uuid
        if pkg.name !== nothing
            reg_uuid = Pair{String, Vector{UUID}}[]
            for reg in registries
                uuids = Registry.uuids_from_name(reg, pkg.name)
                if !isempty(uuids)
                    push!(reg_uuid, reg.name => uuids)
                end
            end
            if !isempty(reg_uuid)
                msg *= "\n You may have provided the wrong UUID for package $(pkg.name).\n Found the following UUIDs for that name:"
                for (reg, uuids) in reg_uuid
                    msg *= "\n  - $(join(uuids, ", ")) from registry: $reg"
                end
            end
        end
        pkgerror(msg)
    end
    return nothing
end

# A manifest records a stdlib without a tree hash. Error if such an entry is no longer a stdlib
# and something loads it through the manifest. A bundled stdlib only loads its current deps,
# so stale deps recorded for one are ignored.
function check_former_stdlibs(env::EnvCache, pkgs::Vector{PackageSpec}, julia_version; workspace::Bool = false)
    from_manifest(entry) = entry.tree_hash !== nothing || entry.path !== nothing || entry.repo.source !== nothing
    used = Set{UUID}(values(env.project.deps))
    if workspace
        for project in values(env.workspace)
            union!(used, values(project.deps))
        end
    end
    for pkg in pkgs
        entry = manifest_info(env.manifest, pkg.uuid)
        entry !== nothing && from_manifest(entry) && union!(used, values(entry.deps))
    end
    former = filter(pkgs) do pkg
        pkg.uuid in used && !from_manifest(pkg) && !is_or_was_stdlib(pkg.uuid, julia_version)
    end
    isempty(former) && return
    names = join(sort!([err_rep(pkg) for pkg in former]), ", ")
    what = length(former) == 1 ? "a standard library" : "standard libraries"
    written = env.manifest.julia_version === nothing ? "" : " (it was resolved with Julia v$(env.manifest.julia_version))"
    resolve_cmd = Pkg.in_repl_mode() ? "pkg> resolve" : "Pkg.resolve()"
    pkgerror(
        "The manifest records $names as $what that this version of Julia no longer ships$written.",
        " Run `$resolve_cmd` to install them from a registry, then try again."
    )
end

# Check if the package can be added without colliding/overwriting things
function assert_can_add(ctx::Context, pkgs::Vector{PackageSpec})
    for pkg in pkgs
        @assert pkg.name !== nothing && pkg.uuid !== nothing
        # package with the same name exist in the project: assert that they have the same uuid
        existing_uuid = get(ctx.env.project.deps, pkg.name, pkg.uuid)
        existing_uuid == pkg.uuid ||
            pkgerror(
            """Refusing to add package $(err_rep(pkg)).
            Package `$(pkg.name)=$(existing_uuid)` with the same name already exists as a direct dependency.
            To remove the existing package, use `$(Pkg.in_repl_mode() ? """pkg> rm $(pkg.name)""" : """import Pkg; Pkg.rm("$(pkg.name)")""")`.
            """
        )
        # package with the same uuid exist in the project: assert they have the same name
        name = findfirst(==(pkg.uuid), ctx.env.project.deps)
        name === nothing || name == pkg.name ||
            pkgerror(
            """Refusing to add package $(err_rep(pkg)).
            Package `$name=$(pkg.uuid)` with the same UUID already exists as a direct dependency.
            To remove the existing package, use `$(Pkg.in_repl_mode() ? """pkg> rm $name""" : """import Pkg; Pkg.rm("$name")""")`.
            """
        )
        # package with the same uuid exist in the manifest: assert they have the same name
        entry = get(ctx.env.manifest, pkg.uuid, nothing)
        entry === nothing || entry.name == pkg.name ||
            pkgerror(
            """Refusing to add package $(err_rep(pkg)).
            Package `$(entry.name)=$(pkg.uuid)` with the same UUID already exists in the manifest.
            To remove the existing package, use `$(Pkg.in_repl_mode() ? """pkg> rm --manifest $(entry.name)=$(pkg.uuid)""" : """import Pkg; Pkg.rm(Pkg.PackageSpec(uuid="$(pkg.uuid)"); mode=Pkg.PKGMODE_MANIFEST)""")`.
            """
        )
    end
    return
end

function tiered_resolve(
        env::EnvCache, registries::Vector{Registry.RegistryInstance}, pkgs::Vector{PackageSpec}, julia_version,
        try_all_installed::Bool; preferred_versions::Dict{UUID, VersionNumber} = Dict{UUID, VersionNumber}()
    )
    # an unsatisfiable intermediate tier is expected and retried at a looser
    # preserve level, so only diagnose a failure of the final tier
    if try_all_installed
        try # do not modify existing subgraph and only add installed versions of the new packages
            @debug "tiered_resolve: trying PRESERVE_ALL_INSTALLED"
            return targeted_resolve(env, registries, pkgs, PRESERVE_ALL_INSTALLED, julia_version; preferred_versions, diagnose_unsat = false)
        catch err
            err isa Resolve.ResolverError || rethrow()
        end
    end
    try # do not modify existing subgraph
        @debug "tiered_resolve: trying PRESERVE_ALL"
        return targeted_resolve(env, registries, pkgs, PRESERVE_ALL, julia_version; preferred_versions, diagnose_unsat = false)
    catch err
        err isa Resolve.ResolverError || rethrow()
    end
    try # do not modify existing direct deps
        @debug "tiered_resolve: trying PRESERVE_DIRECT"
        return targeted_resolve(env, registries, pkgs, PRESERVE_DIRECT, julia_version; preferred_versions, diagnose_unsat = false)
    catch err
        err isa Resolve.ResolverError || rethrow()
    end
    try
        @debug "tiered_resolve: trying PRESERVE_SEMVER"
        return targeted_resolve(env, registries, pkgs, PRESERVE_SEMVER, julia_version; preferred_versions, diagnose_unsat = false)
    catch err
        err isa Resolve.ResolverError || rethrow()
    end
    @debug "tiered_resolve: trying PRESERVE_NONE"
    return targeted_resolve(env, registries, pkgs, PRESERVE_NONE, julia_version; preferred_versions)
end

function targeted_resolve(
        env::EnvCache, registries::Vector{Registry.RegistryInstance}, pkgs::Vector{PackageSpec}, preserve::PreserveLevel,
        julia_version; preferred_versions::Dict{UUID, VersionNumber} = Dict{UUID, VersionNumber}(),
        diagnose_unsat::Bool = true
    )
    if preserve == PRESERVE_ALL || preserve == PRESERVE_ALL_INSTALLED
        explicit_uuids = Set(pkg.uuid for pkg in pkgs)
        pkgs = load_all_deps(env, pkgs; preserve)
        apply_workspace_path_sources!(env, Iterators.filter(pkg -> !(pkg.uuid in explicit_uuids), pkgs))
    else
        pkgs = load_direct_deps(env, pkgs; preserve)
    end
    check_registered(registries, pkgs)

    deps_map = resolve_versions!(env, registries, pkgs, julia_version, preserve == PRESERVE_ALL_INSTALLED, preferred_versions; diagnose_unsat)
    return pkgs, deps_map
end

function _resolve(
        io::IO, env::EnvCache, registries::Vector{Registry.RegistryInstance},
        pkgs::Vector{PackageSpec}, preserve::PreserveLevel, julia_version;
        preferred_versions::Dict{UUID, VersionNumber} = Dict{UUID, VersionNumber}()
    )
    usingstrategy = preserve != PRESERVE_TIERED ? " using $preserve" : ""
    printpkgstyle(io, :Resolving, "package versions$(usingstrategy)...")
    check_workspace_sources(env)
    return try
        if preserve == PRESERVE_TIERED_INSTALLED
            tiered_resolve(env, registries, pkgs, julia_version, true; preferred_versions)
        elseif preserve == PRESERVE_TIERED
            tiered_resolve(env, registries, pkgs, julia_version, false; preferred_versions)
        else
            targeted_resolve(env, registries, pkgs, preserve, julia_version; preferred_versions)
        end
    catch err

        if err isa Resolve.ResolverError
            yanked_pkgs = filter(pkg -> is_pkgversion_yanked(pkg, registries), load_all_deps(env))
            if !isempty(yanked_pkgs)
                indent = " "^(Pkg.pkgstyle_indent)
                yanked_str = join(map(pkg -> indent * "   - " * err_rep(pkg, quotes = false) * " " * string(pkg.version), yanked_pkgs), "\n")
                printpkgstyle(io, :Warning, """The following package versions were yanked from their registry and \
                are not resolvable:\n$yanked_str""", color = Base.warn_color())
            end
            if !isempty(env.project.deps) && is_default_env(env.project_file)
                printpkgstyle(
                    io, :Tip, """The active environment is the default environment, shared by all your work. \
                    Conflicts are less likely in a separate environment per project, holding only the packages \
                    that project needs: see https://pkgdocs.julialang.org/v1/environments/""", color = Base.info_color()
                )
            end
        end
        rethrow()
    end
end

# whether `project_file` is the default `@v#.#` environment of a depot
function is_default_env(project_file::String)
    env_dir = dirname(project_file)
    name = "v$(VERSION.major).$(VERSION.minor)"
    return any(depot -> env_dir == abspath(depot, "environments", name), DEPOT_PATH)
end

function can_skip_resolve_for_add(env::EnvCache, pkg::PackageSpec, entry::Union{PackageEntry, Nothing})
    # Can't skip if package not in manifest
    entry === nothing && return false

    # Can't skip if pinned (needs special handling in resolution)
    entry.pinned && return false

    # Can't skip if tracking path or repo
    (entry.path !== nothing || entry.repo.source !== nothing || pkg.repo.source !== nothing) && return false

    # Check if requested version is compatible with installed version
    version_compatible = if isa(pkg.version, VersionNumber)
        entry.version == pkg.version
    elseif pkg.version == VersionSpec()
        # No version specified, current version is acceptable
        true
    else
        # VersionSpec range specified, check if current version is in range
        entry.version ∈ pkg.version
    end

    return version_compatible && satisfies_compat(env, pkg.name, entry)
end

# Whether the version in the manifest is one that the `[compat]` of the project (and its workspace) allows
function satisfies_compat(env::EnvCache, name::String, entry::PackageEntry)
    entry.version === nothing && return true # some stdlibs dont have a version
    return entry.version in get_compat_workspace(env, name)
end

function add_compat_entries!(ctx::Context, pkgs::Vector{PackageSpec})
    # Only add compat entries if env is a package
    ctx.env.pkg === nothing && return

    compat_names = String[]
    for pkg in pkgs
        haskey(ctx.env.project.compat, pkg.name) && continue
        v = ctx.env.manifest[pkg.uuid].version
        v === nothing && continue
        pkgversion = string(Base.thispatch(v))
        set_compat(ctx.env.project, pkg.name, pkgversion)
        push!(compat_names, pkg.name)
    end
    if !isempty(compat_names)
        printpkgstyle(ctx.io, :Compat, "entries added for $(join(compat_names, ", "))")
    end
    return
end

# Packages that were already in the manifest and now have another version or source,
# plus everything that depends on them. Their caches no longer match, so an `add` that
# changes them precompiles them too instead of leaving that to the next load.
# Only direct dependencies are returned, since precompilation looks packages up by name
# from the project; the others are reached as their dependencies.
function changed_packages_and_dependents(env::EnvCache)
    affected = Set{UUID}()
    for (uuid, old) in env.original_manifest
        new = get(env.manifest, uuid, nothing)
        new === nothing && continue
        if new.version != old.version || new.tree_hash != old.tree_hash || new.path != old.path
            push!(affected, uuid)
        end
    end
    isempty(affected) && return PackageSpec[]
    grew = true
    while grew
        grew = false
        for (uuid, entry) in env.manifest
            uuid in affected && continue
            if any(in(affected), values(entry.deps))
                push!(affected, uuid)
                grew = true
            end
        end
    end
    direct = Set{UUID}(values(env.project.deps))
    return PackageSpec[PackageSpec(; name = env.manifest[uuid].name, uuid) for uuid in affected if uuid in direct]
end

function add(
        ctx::Context, pkgs::Vector{PackageSpec}, new_git = Set{UUID}();
        allow_autoprecomp::Bool = true, preserve::PreserveLevel = default_preserve(), platform::AbstractPlatform = HostPlatform(),
        target::Symbol = :deps, prefer_loaded_versions::Bool = false, lazy::Bool = false
    )
    assert_can_add(ctx, pkgs)
    # load manifest data
    pkg_entries = Tuple{PackageSpec, Union{PackageEntry, Nothing}, Bool}[]
    for (i, pkg) in pairs(pkgs)
        if target == :deps
            delete!(ctx.env.project.weakdeps, pkg.name)
        end
        entry = manifest_info(ctx.env.manifest, pkg.uuid)
        is_dep = any(uuid -> uuid == pkg.uuid, [uuid for (name, uuid) in ctx.env.project.deps])
        push!(pkg_entries, (pkg, entry, is_dep))
        pkgs[i] = update_package_add(ctx, pkg, entry, is_dep)
    end

    names = (p.name for p in pkgs)
    target_field = if target == :deps
        ctx.env.project.deps
    elseif target == :weakdeps
        ctx.env.project.weakdeps
    elseif target == :extras
        ctx.env.project.extras
    else
        pkgerror("Unrecognized target $(target)")
    end

    # Check if we can skip resolution for all packages
    can_skip_all = target == :deps && all(pkg_entries) do (pkg, entry, _)
        can_skip_resolve_for_add(ctx.env, pkg, entry)
    end

    if can_skip_all
        # All packages are already in manifest with compatible versions
        # Just promote to direct dependencies without resolving
        foreach(pkg -> target_field[pkg.name] = pkg.uuid, pkgs) # update set of deps/weakdeps/extras

        # keep the manifest entry of the project itself (if any) in sync with the project deps
        proj_entry = manifest_info(ctx.env.manifest, Types.project_uuid(ctx.env))
        if proj_entry !== nothing
            foreach(pkg -> proj_entry.deps[pkg.name] = pkg.uuid, pkgs)
        end

        # the packages may be in the manifest without being installed, e.g. after a lazy add
        new_apply = Set{UUID}()
        if !lazy
            closure = manifest_deps_closure(ctx.env, (pkg.uuid for pkg in pkgs))
            if any(entry -> (path = source_path(ctx.env.manifest_file, entry, ctx.julia_version); path !== nothing && !ispath(path)), closure)
                new_apply = download_source(ctx, closure)
                download_artifacts(ctx, closure; platform, julia_version = ctx.julia_version, include_project = false)
            end
        end

        # if env is a package add compat entries
        add_compat_entries!(ctx, pkgs)

        record_project_hash(ctx.env, ctx.julia_version)
        write_env(ctx.env)
        show_update(ctx.env, ctx.registries; io = ctx.io)
        build_versions(ctx, new_apply)

        return
    end

    foreach(pkg -> target_field[pkg.name] = pkg.uuid, pkgs) # update set of deps/weakdeps/extras

    if target == :deps # nothing to resolve/install if it's weak or extras
        # resolve
        preferred_loaded_versions = Dict{UUID, VersionNumber}()
        existing_manifest_uuids = Set{UUID}()
        direct_requested_uuids = Set{UUID}(pkg.uuid for pkg in pkgs if pkg.uuid isa UUID)
        if prefer_loaded_versions
            preferred_loaded_versions = collect_preferred_loaded_versions(ctx.env)
            existing_manifest_uuids = Set(keys(ctx.env.manifest))
        end
        man_pkgs, deps_map = _resolve(
            ctx.io, ctx.env, ctx.registries, pkgs, preserve, ctx.julia_version;
            preferred_versions = preferred_loaded_versions
        )
        direct_names, indirect_count = preferred_loaded_packages_usage(
            man_pkgs, preferred_loaded_versions, existing_manifest_uuids, direct_requested_uuids
        )
        maybe_print_preferred_loaded_note(ctx.io, direct_names, indirect_count)
        update_manifest!(ctx.env, man_pkgs, deps_map, ctx.julia_version, ctx.registries)
        if lazy
            new_apply = Set{UUID}()
            lazy_fixups_from_projectfile!(ctx)
        else
            new_apply = download_source(ctx)
            fixups_from_projectfile!(ctx)
            # After downloading resolutionary packages, search for (Julia)Artifacts.toml files
            # and ensure they are all downloaded and unpacked as well:
            download_artifacts(ctx, platform = platform, julia_version = ctx.julia_version)
        end

        # if env is a package add compat entries
        add_compat_entries!(ctx, pkgs)
        record_project_hash(ctx.env, ctx.julia_version) # compat entries changed the hash after it was last recorded in update_manifest!

        write_env(ctx.env) # write env before building
        show_update(ctx.env, ctx.registries; io = ctx.io)
        if lazy
            install_lazy_checkouts(ctx, new_git; platform)
            print_lazy_note(ctx.io)
            return
        end
        build_versions(ctx, union(new_apply, new_git))
        if allow_autoprecomp
            added = Set(pkg.uuid for pkg in pkgs)
            affected = filter(pkg -> !(pkg.uuid in added), changed_packages_and_dependents(ctx.env))
            Pkg._auto_precompile(ctx, vcat(pkgs, affected))
        end
    else
        record_project_hash(ctx.env, ctx.julia_version)
        write_env(ctx.env)
        names_str = join(names, ", ")
        printpkgstyle(ctx.io, :Added, "$names_str to [$(target)]")
    end
    return
end

# Input: name, uuid, and path
function develop(
        ctx::Context, pkgs::Vector{PackageSpec}, new_git::Set{UUID};
        preserve::PreserveLevel = default_preserve(), platform::AbstractPlatform = HostPlatform()
    )
    assert_can_add(ctx, pkgs)
    # no need to look at manifest.. dev will just nuke whatever is there before
    for pkg in pkgs
        delete!(ctx.env.project.weakdeps, pkg.name)
        ctx.env.project.deps[pkg.name] = pkg.uuid
    end
    # resolve & apply package versions
    pkgs, deps_map = _resolve(ctx.io, ctx.env, ctx.registries, pkgs, preserve, ctx.julia_version)
    update_manifest!(ctx.env, pkgs, deps_map, ctx.julia_version, ctx.registries)
    new_apply = download_source(ctx)
    fixups_from_projectfile!(ctx)
    download_artifacts(ctx; platform = platform, julia_version = ctx.julia_version)
    write_env(ctx.env) # write env before building
    show_update(ctx.env, ctx.registries; io = ctx.io)
    return build_versions(ctx, union(new_apply, new_git))
end

# load version constraint
# if version isa VersionNumber -> set tree_hash too
up_load_versions!(ctx::Context, pkg::PackageSpec, ::Nothing, source_path, source_repo, level::UpgradeLevel; fetch_sources::Bool = true, fetched_branches) = false
# Whether the `[sources]` repo of a package still describes what its manifest entry recorded.
# A `rev` (or `subdir`) that is left out of the source is filled in by `handle_repo_add!`, so
# only compare those when the source specifies them.
function source_repo_matches_entry(source_repo::GitRepo, entry::PackageEntry)
    source_repo.source == entry.repo.source || return false
    source_repo.rev === nothing || source_repo.rev == entry.repo.rev || return false
    source_repo.subdir === nothing || source_repo.subdir == entry.repo.subdir || return false
    return true
end

function up_load_versions!(ctx::Context, pkg::PackageSpec, entry::PackageEntry, source_path, source_repo, level::UpgradeLevel; fetch_sources::Bool = true, fetched_branches::Set{Tuple{String, String}})
    # With [sources], `pkg` can have a path or repo here
    entry.version !== nothing || return false # no version to set
    # `[sources]` are keyed by name, so the entry only applies to `pkg` if a project lists
    # `pkg` under that name (a stale manifest may hold a different package with the same name)
    source_applies = workspace_source(ctx.env, pkg.name, pkg.uuid) == (source_path, source_repo)
    if fetch_sources && source_applies && source_path === nothing && pkg.path === nothing && source_repo.source !== nothing && !source_repo_matches_entry(source_repo, entry)
        # The `[sources]` entry was edited directly (e.g. a new `rev`) so the tree hash recorded
        # in the manifest is stale and the repo has to be re-resolved regardless of `level`, see #4157.
        pkg.repo = source_repo
        pkg.tree_hash = nothing
        new = Types.handle_repo_add!(ctx, pkg; fetched_branches)
        pkg.version = entry.version
        return new
    end
    if entry.pinned || level == UPLEVEL_FIXED
        pkg.version = entry.version
        if pkg.path === nothing
            pkg.tree_hash = entry.tree_hash
        end
    elseif source_path === nothing && pkg.path === nothing && (entry.repo.source !== nothing || source_repo.source !== nothing) # repo packages have a version but are treated specially
        if source_repo.source !== nothing
            pkg.repo = source_repo
        else
            pkg.repo = entry.repo
        end
        if level == UPLEVEL_MAJOR && fetch_sources
            # Updating a repo package is equivalent to adding it
            new = Types.handle_repo_add!(ctx, pkg; fetched_branches)
            pkg.version = entry.version
            if pkg.tree_hash != entry.tree_hash
                # TODO parse find_installed and set new version
            end

            return new
        else
            pkg.version = entry.version
            pkg.tree_hash = entry.tree_hash
        end
    else
        ver = entry.version
        r = level == UPLEVEL_PATCH ? VersionRange(ver.major, ver.minor) :
            level == UPLEVEL_MINOR ? VersionRange(ver.major) :
            level == UPLEVEL_MAJOR ? VersionRange() :
            error("unexpected upgrade level: $level")
        pkg.version = VersionSpec(r)
    end
    return false
end

up_load_manifest_info!(pkg::PackageSpec, ::Nothing) = nothing
function up_load_manifest_info!(pkg::PackageSpec, entry::PackageEntry)
    pkg.name = entry.name # TODO check name is same
    # Only restore repo from manifest if we don't already have a path set
    if pkg.repo == GitRepo() && pkg.path === nothing
        pkg.repo = entry.repo # TODO check that repo is same
    end
    # Only set path if tree_hash is not already set (to avoid invalid state where both are set)
    if pkg.path === nothing && pkg.repo == GitRepo() && pkg.tree_hash === nothing
        pkg.path = entry.path
    end
    return pkg.pinned = entry.pinned
    # `pkg.version` and `pkg.tree_hash` is set by `up_load_versions!`
end


function load_manifest_deps_up(
        env::EnvCache, pkgs::Vector{PackageSpec} = PackageSpec[];
        preserve::PreserveLevel = PRESERVE_ALL
    )
    manifest = env.manifest
    project = env.project
    explicit_upgraded = Set(pkg.uuid for pkg in pkgs)

    recursive_indirect_dependencies_of_explicitly_upgraded = Set{UUID}()
    frontier = copy(explicit_upgraded)
    new_frontier = Set{UUID}()
    while !(isempty(frontier))
        for uuid in frontier
            entry = get(env.manifest, uuid, nothing)
            entry === nothing && continue
            uuid_deps = values(entry.deps)
            for uuid_dep in uuid_deps
                if !(uuid_dep in recursive_indirect_dependencies_of_explicitly_upgraded) #
                    push!(recursive_indirect_dependencies_of_explicitly_upgraded, uuid_dep)
                    push!(new_frontier, uuid_dep)
                end
            end
        end
        copy!(frontier, new_frontier)
        empty!(new_frontier)
    end

    pkgs = copy(pkgs)
    for (uuid, entry) in manifest
        findfirst(pkg -> pkg.uuid == uuid, pkgs) === nothing || continue # do not duplicate packages
        uuid in explicit_upgraded && continue # Allow explicit upgraded packages to upgrade.
        # pinned packages are kept, even as dependencies of an upgraded package (#4923)
        if !entry.pinned && uuid in recursive_indirect_dependencies_of_explicitly_upgraded
            preserve == PRESERVE_NONE && continue
            preserve == PRESERVE_DIRECT && !(uuid in values(project.deps)) && continue
        end

        # The rest of the packages get fixed
        push!(
            pkgs, PackageSpec(
                uuid = uuid,
                name = entry.name,
                path = entry.path,
                pinned = entry.pinned,
                repo = entry.repo,
                tree_hash = entry.tree_hash, # TODO should tree_hash be changed too?
                version = something(entry.version, VersionSpec()),
            )
        )
    end
    return pkgs
end

function targeted_resolve_up(env::EnvCache, registries::Vector{Registry.RegistryInstance}, pkgs::Vector{PackageSpec}, preserve::PreserveLevel, julia_version; fetch_sources::Bool = true)
    pkgs = load_manifest_deps_up(env, pkgs; preserve = preserve)
    check_registered(registries, pkgs)
    deps_map = resolve_versions!(env, registries, pkgs, julia_version, preserve == PRESERVE_ALL_INSTALLED; fetch_sources)
    return pkgs, deps_map
end

# Resolve an update of `pkgs` at `level` and put the result in the manifest of `ctx.env`,
# without installing or writing anything. Returns the git-tracked packages that got a new
# revision. With `fetch_sources = false` nothing is fetched either: git-tracked packages
# stay at the revision they have, and one whose source is not installed is an error.
function up_resolve!(
        ctx::Context, pkgs::Vector{PackageSpec}, level::UpgradeLevel;
        preserve::Union{Nothing, PreserveLevel} = nothing, fetch_sources::Bool = true
    )
    new_git = Set{UUID}()
    # Shared between the packages so that a repo branch tracked by several of them is only fetched once
    fetched_branches = Set{Tuple{String, String}}()
    # TODO check all pkg.version == VersionSpec()
    # set version constraints according to `level`
    for pkg in pkgs
        source_path, source_repo = get_path_repo(ctx.env.project, ctx.env.project_file, ctx.env.manifest_file, pkg.name)
        # Another project of the workspace may declare the source. The active one comes first,
        # also when `up Foo` has dropped its entry (it is written again from the manifest).
        active_declares = any(p -> haskey(p.sources, pkg.name), (ctx.env.project, ctx.env.original_project))
        if !active_declares && pkg.path === nothing && pkg.repo == GitRepo()
            source_path, source_repo = workspace_source(ctx.env, pkg.name, pkg.uuid)
            pkg.path = source_path
        end
        entry = manifest_info(ctx.env.manifest, pkg.uuid)
        new = up_load_versions!(ctx, pkg, entry, source_path, source_repo, level; fetch_sources, fetched_branches)
        new && push!(new_git, pkg.uuid) #TODO put download + push! in utility function
    end
    # load rest of manifest data (except for version info)
    for pkg in pkgs
        entry = manifest_info(ctx.env.manifest, pkg.uuid)
        up_load_manifest_info!(pkg, entry)
    end
    check_workspace_sources(ctx.env)
    if preserve !== nothing
        all_pkgs, deps_map = targeted_resolve_up(ctx.env, ctx.registries, pkgs, preserve, ctx.julia_version; fetch_sources)
    else
        all_pkgs = load_direct_deps(ctx.env, pkgs; preserve = (level == UPLEVEL_FIXED ? PRESERVE_NONE : PRESERVE_DIRECT))
        append_pinned_manifest_deps!(all_pkgs, ctx.env.manifest)
        check_registered(ctx.registries, all_pkgs)
        deps_map = resolve_versions!(ctx.env, ctx.registries, all_pkgs, ctx.julia_version, false; fetch_sources)
    end
    update_manifest!(ctx.env, all_pkgs, deps_map, ctx.julia_version, ctx.registries)
    return new_git
end

function up(
        ctx::Context, pkgs::Vector{PackageSpec}, level::UpgradeLevel;
        skip_writing_project::Bool = false, preserve::Union{Nothing, PreserveLevel} = nothing,
        lazy::Bool = false
    )

    requested_pkgs = pkgs

    new_git = up_resolve!(ctx, pkgs, level; preserve)
    if lazy
        new_apply = Set{UUID}()
        lazy_fixups_from_projectfile!(ctx)
    else
        new_apply = download_source(ctx)
        fixups_from_projectfile!(ctx)
        download_artifacts(ctx, julia_version = ctx.julia_version)
    end
    write_env(ctx.env; skip_writing_project) # write env before building
    show_update(ctx.env, ctx.registries; io = ctx.io)

    if length(requested_pkgs) == 1
        pkg = only(requested_pkgs)
        entry = manifest_info(ctx.env.manifest, pkg.uuid)
        if entry === nothing || (entry.path === nothing && entry.repo.source === nothing)
            # Get current version after the update
            current_version = entry !== nothing ? entry.version : nothing
            original_entry = manifest_info(ctx.env.original_manifest, pkg.uuid)
            original_version = original_entry !== nothing ? original_entry.version : nothing

            # Check if version didn't change and there's a newer version available
            if current_version == original_version && current_version !== nothing
                temp_pkg = PackageSpec(name = pkg.name, uuid = pkg.uuid, version = current_version)
                cinfo = status_compat_info(temp_pkg, ctx.env, ctx.registries)
                if cinfo !== nothing
                    packages_holding_back, max_version, max_version_compat = cinfo
                    if current_version < max_version
                        # version specifiers have no build numbers
                        max_version = VersionNumber(max_version.major, max_version.minor, max_version.patch)
                        printpkgstyle(
                            ctx.io, :Info, "$(pkg.name) can be updated but at the cost of upgrading/downgrading other packages. " *
                                "To force upgrade to the latest version, try `add $(pkg.name)@$(max_version)`", color = Base.info_color()
                        )
                    end
                end
            end
        end
    end

    if lazy
        install_lazy_checkouts(ctx, new_git)
        print_lazy_note(ctx.io)
        return
    end
    return build_versions(ctx, union(new_apply, new_git))
end

function update_package_pin!(ctx::Context, pkg::PackageSpec, entry::Union{Nothing, PackageEntry})
    if entry === nothing
        cmd = Pkg.in_repl_mode() ? "pkg> resolve" : "Pkg.resolve()"
        pkgerror("package $(err_rep(pkg)) not found in the manifest, run `$cmd` and retry.")
    end
    registries = ctx.registries

    #if entry.pinned && pkg.version == VersionSpec()
    #    println(ctx.io, "package $(err_rep(pkg)) already pinned")
    #end
    # update pinned package
    pkg.pinned = true
    if is_stdlib(pkg.uuid, ctx.julia_version)
        return nothing # nothing left to do
    elseif pkg.version == VersionSpec()
        pkg.version = entry.version # pin at current version
        pkg.repo = entry.repo
        pkg.tree_hash = entry.tree_hash
        pkg.path = entry.path
    else # given explicit registered version
        if entry.repo.source !== nothing || entry.path !== nothing
            # A pin in this case includes an implicit `free` to switch to tracking registered versions
            # First, make sure the package is registered so we have something to free to
            if is_all_registered(registries, [pkg]) !== true
                pkgerror("unable to pin unregistered package $(err_rep(pkg)) to an arbitrary version")
            end
        end
    end
end

is_fully_pinned(ctx::Context) = !isempty(ctx.env.manifest.deps) && all(kv -> last(kv).pinned, ctx.env.manifest.deps)

function pin(ctx::Context, pkgs::Vector{PackageSpec})
    foreach(pkg -> update_package_pin!(ctx, pkg, manifest_info(ctx.env.manifest, pkg.uuid)), pkgs)
    pkgs = load_direct_deps(ctx.env, pkgs)

    # TODO: change pin to not take a version and just have it pin on the current version. Then there is no need to resolve after a pin
    pkgs, deps_map = _resolve(ctx.io, ctx.env, ctx.registries, pkgs, PRESERVE_TIERED, ctx.julia_version)

    update_manifest!(ctx.env, pkgs, deps_map, ctx.julia_version, ctx.registries)
    new = download_source(ctx)
    fixups_from_projectfile!(ctx)
    download_artifacts(ctx; julia_version = ctx.julia_version)
    write_env(ctx.env) # write env before building
    show_update(ctx.env, ctx.registries; io = ctx.io)
    return build_versions(ctx, new)
end

function update_package_free!(registries::Vector{Registry.RegistryInstance}, pkg::PackageSpec, entry::PackageEntry, err_if_free::Bool)
    if entry.pinned
        pkg.pinned = false
        is_stdlib(pkg.uuid) && return # nothing left to do
        pkg.version = entry.version
        pkg.repo = entry.repo
        pkg.tree_hash = entry.tree_hash
        return
    end
    if entry.path !== nothing || entry.repo.source !== nothing
        # make sure the package is registered so we have something to free to
        if is_all_registered(registries, [pkg]) !== true
            pkgerror("unable to free unregistered package $(err_rep(pkg))")
        end
        return # -> name, uuid
    end
    if err_if_free
        pkgerror(
            "expected package $(err_rep(pkg)) to be pinned, tracking a path,",
            " or tracking a repository"
        )
    end
    return
end

# TODO: this is two technically different operations with the same name
# split into two subfunctions ...
function free(ctx::Context, pkgs::Vector{PackageSpec}; err_if_free = true)
    for pkg in pkgs
        entry = manifest_info(ctx.env.manifest, pkg.uuid)
        delete!(ctx.env.project.sources, pkg.name)
        update_package_free!(ctx.registries, pkg, entry, err_if_free)
    end

    return if any(pkg -> pkg.version == VersionSpec(), pkgs)
        # Hold the pinned packages and the direct dependencies that do not track a registry.
        # The resolver loads the others, so that their versions can change if they have to (#3550)
        other_pkgs = append_pinned_manifest_deps!(load_direct_deps(ctx.env, pkgs), ctx.env.manifest)[(length(pkgs) + 1):end]
        pkgs = vcat(pkgs, filter(isfixed, other_pkgs))

        # TODO: change free to not take a version and just have it pin on the current version. Then there is no need to resolve after a pin
        pkgs, deps_map = _resolve(ctx.io, ctx.env, ctx.registries, pkgs, PRESERVE_TIERED, ctx.julia_version)

        update_manifest!(ctx.env, pkgs, deps_map, ctx.julia_version, ctx.registries)
        new = download_source(ctx)
        fixups_from_projectfile!(ctx)
        download_artifacts(ctx)
        write_env(ctx.env) # write env before building
        show_update(ctx.env, ctx.registries; io = ctx.io)
        build_versions(ctx, new)
    else
        foreach(pkg -> manifest_info(ctx.env.manifest, pkg.uuid).pinned = false, pkgs)
        write_env(ctx.env)
        show_update(ctx.env, ctx.registries; io = ctx.io)
    end
end

function gen_test_code(source_path::String; test_args::Cmd)
    test_file = testfile(source_path)
    return """
    $(Base.load_path_setup_code(false))
    cd($(repr(dirname(test_file))))
    append!(empty!(ARGS), $(repr(test_args.exec)))
    include($(repr(test_file)))
    """
end


function get_threads_spec()
    return if haskey(ENV, "JULIA_NUM_THREADS")
        if isempty(ENV["JULIA_NUM_THREADS"])
            throw(ArgumentError("JULIA_NUM_THREADS is set to an empty string. It is not clear what Pkg.test should set for `-t` on the test worker."))
        end
        # if set, prefer JULIA_NUM_THREADS because this is passed to the test worker via --threads
        # which takes precedence in the worker
        ENV["JULIA_NUM_THREADS"]
    elseif Threads.nthreads(:interactive) > 0
        "$(Threads.nthreads(:default)),$(Threads.nthreads(:interactive))"
    else
        "$(Threads.nthreads(:default))"
    end
end

function gen_subprocess_flags(source_path::String; coverage, julia_args::Cmd)
    coverage_arg = if coverage isa Bool
        # source_path is the package root, not "src" so "ext" etc. is included
        coverage ? string("@", source_path) : "none"
    elseif coverage isa AbstractString
        coverage
    else
        throw(ArgumentError("coverage should be a boolean or a string."))
    end
    return ```
        --code-coverage=$(coverage_arg)
        --color=$(Base.have_color === nothing ? "auto" : Base.have_color ? "yes" : "no")
        --warn-overwrite=yes
        --depwarn=$(Base.JLOptions().depwarn == 2 ? "error" : "yes")
        --inline=$(Bool(Base.JLOptions().can_inline) ? "yes" : "no")
        --startup-file=$(Base.JLOptions().startupfile == 1 ? "yes" : "no")
        --track-allocation=$(("none", "user", "all")[Base.JLOptions().malloc_log + 1])
        $(julia_args)
    ```
end

function with_temp_env(fn::Function, temp_env::String)
    load_path = copy(LOAD_PATH)
    active_project = Base.ACTIVE_PROJECT[]
    return try
        push!(empty!(LOAD_PATH), "@", temp_env)
        Base.ACTIVE_PROJECT[] = nothing
        fn()
    finally
        append!(empty!(LOAD_PATH), load_path)
        Base.ACTIVE_PROJECT[] = active_project
    end
end

# pick out a set of subgraphs and preserve their versions
function sandbox_preserve(env::EnvCache, target::PackageSpec, test_project::String)
    env = copy(env)
    # include root in manifest (in case any dependencies point back to it)
    if env.pkg !== nothing
        env.manifest[env.pkg.uuid] = PackageEntry(;
            name = env.pkg.name, path = dirname(env.project_file),
            deps = env.project.deps
        )
    end
    # if the source manifest is an old format, upgrade the manifest_format so
    # that warnings aren't thrown for the temp sandbox manifest
    if env.manifest.manifest_format < v"2.0"
        env.manifest.manifest_format = v"2.0"
    end
    # preserve important nodes
    project = read_project(test_project)
    keep = Set([target.uuid])
    union!(keep, values(project.deps))
    record_project_hash(env)
    # prune and return
    return prune_manifest(env.manifest, keep)
end

function abspath!(env::EnvCache, manifest::Manifest)
    for (uuid, entry) in manifest
        if entry.path !== nothing
            entry.path = manifest_rel_path(env, entry.path)
        end
    end
    return manifest
end

function abspath!(env::EnvCache, project::Project)
    for (key, entry) in project.sources
        if haskey(entry, "path")
            # Paths in project sources are project-relative, so join with project_file dir, not manifest_file dir
            entry["path"] = normpath(joinpath(dirname(env.project_file), entry["path"]))
        end
    end
    return project
end

function path_inside(path::String, root::String)
    path, root = normpath(path), normpath(root)
    return path == root || startswith(path, joinpath(root, ""))
end

# An installed package is only its own directory, so a path source that leads out of it
# points at a sibling in its repository (e.g. a monorepo) that isn't there. Use the registry.
function drop_external_path_sources!(project::Project, pkg_root::String)
    filter!(project.sources) do (name, source)
        path = get(source, "path", nothing)
        path === nothing && return true
        inside = path_inside(path, pkg_root)
        inside || @debug "Ignoring `[sources]` path of $name outside the installed package" path
        return inside
    end
    return project
end

# Base maps the names in a preferences file to UUIDs only through the project, so list the
# packages that are only in the manifest as extras for their preferences to apply (#3389)
function add_preference_extras!(env::EnvCache, preferences::Dict{String, Any})
    project = env.project
    for name in keys(preferences)
        (haskey(project.deps, name) || haskey(project.weakdeps, name) || haskey(project.extras, name)) && continue
        uuids = [uuid for (uuid, entry) in env.manifest if entry.name == name]
        length(uuids) == 1 && (project.extras[name] = only(uuids))
    end
    return
end

function sandbox_with_temp_env(
        fn::Function, ctx::Context, target::PackageSpec, tmp::String,
        has_sandbox_project::Bool, sandbox_env::EnvCache;
        preferences::Union{Nothing, Dict{String, Any}},
        installed_root::Union{Nothing, String},
        force_latest_compatible_version::Bool,
        allow_earlier_backwards_compatible_versions::Bool,
        allow_reresolve::Bool
    )
    return with_temp_env(tmp) do
        temp_ctx = Context()
        if has_sandbox_project
            abspath!(sandbox_env, temp_ctx.env.project)
        end
        if installed_root !== nothing
            drop_external_path_sources!(temp_ctx.env.project, installed_root)
        end
        temp_ctx.env.project.deps[target.name] = target.uuid

        if force_latest_compatible_version
            apply_force_latest_compatible_version!(
                temp_ctx;
                target_name = target.name,
                allow_earlier_backwards_compatible_versions,
            )
        end

        try
            Pkg.resolve(temp_ctx; io = devnull, skip_writing_project = true)
            @debug "Using _parent_ dep graph"
        catch err # TODO
            err isa Resolve.ResolverError || rethrow()
            allow_reresolve || rethrow()
            @debug err
            msg = string(
                "Could not use exact versions of packages in manifest, re-resolving. ",
                "Note: if you do not check your manifest file into source control, ",
                "then you can probably ignore this message. ",
                "However, if you do check your manifest file into source control, ",
                "then you probably want to pass the `allow_reresolve = false` kwarg ",
                "when calling the `Pkg.test` function.",
            )
            printpkgstyle(ctx.io, :Test, msg, color = Base.warn_color())
            Pkg.update(temp_ctx; skip_writing_project = true, update_registry = false, io = ctx.io)
            printpkgstyle(ctx.io, :Test, "Successfully re-resolved")
            @debug "Using _clean_ dep graph"
        end

        reset_all_compat!(temp_ctx.env.project)
        preferences === nothing || add_preference_extras!(temp_ctx.env, preferences)
        write_env(temp_ctx.env, update_undo = false)

        # Run sandboxed code
        path_sep = Sys.iswindows() ? ';' : ':'
        withenv(fn, "JULIA_LOAD_PATH" => "@$(path_sep)$(tmp)", "JULIA_PROJECT" => nothing)
    end
end

# ctx + pkg used to compute parent dep graph
function sandbox(
        fn::Function, ctx::Context, target::PackageSpec,
        sandbox_path::String, sandbox_project_override_in;
        preferences::Union{Nothing, Dict{String, Any}} = nothing,
        force_latest_compatible_version::Bool = false,
        allow_earlier_backwards_compatible_versions::Bool = true,
        allow_reresolve::Bool = true
    )
    sandbox_project = projectfile_path(sandbox_path)

    return mktempdir() do tmp
        sandbox_project_override_local = sandbox_project_override_in
        tmp_project = projectfile_path(tmp)
        tmp_manifest = manifestfile_path(tmp)
        tmp_preferences = joinpath(tmp, first(Base.preferences_names))

        # Copy env info over to temp env
        has_sandbox_project = false
        if sandbox_project_override_local === nothing
            if isfile(sandbox_project)
                sandbox_project_override_local = read_project(sandbox_project)
                has_sandbox_project = true
            else
                sandbox_project_override_local = Project()
            end
        end
        if !has_sandbox_project
            abspath!(ctx.env, sandbox_project_override_local)
        end
        Types.write_project(sandbox_project_override_local, tmp_project)

        # create merged manifest
        # - copy over active subgraph
        # - abspath! to maintain location of all deved nodes
        working_manifest = sandbox_preserve(ctx.env, target, tmp_project)
        abspath!(ctx.env, working_manifest)

        # - copy over fixed subgraphs from test subgraph
        # really only need to copy over "special" nodes
        sandbox_env = Types.EnvCache(projectfile_path(sandbox_path))
        abspath!(sandbox_env, sandbox_env.manifest)
        abspath!(sandbox_env, sandbox_env.project)
        target_entry = manifest_info(ctx.env.manifest, target.uuid)
        installed_root = target_entry !== nothing && target_entry.tree_hash !== nothing ?
            dirname(sandbox_path) : nothing
        for (uuid, entry) in sandbox_env.manifest.deps
            # a committed manifest of an installed package can track siblings in its
            # repository by path, like path sources; leave those to the registry too
            if installed_root !== nothing && entry.path !== nothing &&
                    !path_inside(entry.path, installed_root)
                @debug "Ignoring manifest path of $(entry.name) outside the installed package" entry.path
                continue
            end
            entry_working = get(working_manifest, uuid, nothing)
            if entry_working === nothing
                working_manifest[uuid] = entry
            elseif uuid == target.uuid
                # Always test the package as it is in the parent environment, e.g. a dev'd
                # package rather than the version recorded in a stale test manifest (#3991)
                continue
            else # Check for collision between the sandbox manifest and the "parent" manifest
                if entry_working != entry && (ctx.env.pkg !== nothing && ctx.env.pkg.uuid != uuid)
                    @warn "Entry in manifest at \"$sandbox_path\" for package \"$(entry_working.name)\" differs from that in \"$(ctx.env.manifest_file)\""
                else
                    working_manifest[uuid] = entry
                end
            end
        end

        Types.write_manifest(working_manifest, tmp_manifest)
        # Copy over preferences
        if preferences !== nothing
            open(tmp_preferences, "w") do io
                TOML.print(io, preferences::Dict{String, Any})
            end
        end

        # sandbox
        sandbox_with_temp_env(
            fn, ctx, target, tmp, has_sandbox_project, sandbox_env;
            preferences,
            installed_root,
            force_latest_compatible_version,
            allow_earlier_backwards_compatible_versions,
            allow_reresolve,
        )
    end
end


# Mostly here to give PkgEval some more coverage for packages
# that still use test/REQUIRE. Ignores version bounds
function parse_REQUIRE(require_path::String)
    packages = String[]
    for entry in eachline(require_path)
        if startswith(entry, '#') || isempty(entry)
            continue
        end
        # For lines like @osx Foo, ignore @osx
        words = split(entry)
        if startswith(words[1], '@')
            popfirst!(words)
        end
        push!(packages, popfirst!(words))
    end
    return packages
end

# "targets" based test deps -> "test/Project.toml" based deps
function gen_target_project(ctx::Context, pkg::PackageSpec, source_path::String, target::String)
    env = ctx.env
    registries = ctx.registries
    test_project = Types.Project()
    if projectfile_path(source_path; strict = true) === nothing
        # no project file, assuming this is an old REQUIRE package
        test_project.deps = copy(env.manifest[pkg.uuid].deps)
        if target == "test"
            test_REQUIRE_path = joinpath(source_path, "test", "REQUIRE")
            if isfile(test_REQUIRE_path)
                @warn "using test/REQUIRE files is deprecated and current support is lacking in some areas"
                test_pkgs = parse_REQUIRE(test_REQUIRE_path)
                package_specs = [PackageSpec(name = pkg) for pkg in test_pkgs]
                registry_resolve!(registries, package_specs)
                stdlib_resolve!(package_specs)
                ensure_resolved(ctx, env.manifest, package_specs, registry = true)
                for spec in package_specs
                    test_project.deps[spec.name] = spec.uuid
                end
            end
        end
        return test_project
    end
    # collect relevant info from source
    source_env = EnvCache(projectfile_path(source_path))
    # `[sources]` paths are relative to the package's own project file; make them absolute
    # before they move into the sandbox project, which `sandbox` resolves against the active
    # project instead (e.g. the workspace root when testing a workspace member)
    abspath!(source_env, source_env.project)
    # collect regular dependencies
    test_project.deps = source_env.project.deps
    test_project.sources = source_env.project.sources
    # collect test dependencies
    for name in get(source_env.project.targets, target, String[])
        uuid = nothing
        for list in [source_env.project.extras, source_env.project.weakdeps]
            uuid = get(list, name, nothing)
            uuid === nothing || break
        end
        if uuid === nothing
            pkgerror("`$name` declared as a `$target` dependency, but no such entry in `extras` or `weakdeps`")
        end
        test_project.deps[name] = uuid
    end
    # collect compat entries
    for (name, uuid) in test_project.deps
        compat = get_compat_str(source_env.project, name)
        compat === nothing || set_compat(test_project, name, compat)
        override = get(source_env.project.compat_overrides, name, nothing)
        override === nothing || (test_project.compat_overrides[name] = override)
    end
    return test_project
end

testdir(source_path::String) = joinpath(source_path, "test")
testfile(source_path::String) = joinpath(testdir(source_path), "runtests.jl")

function run_test_subprocess(io::IO, flags::Cmd, source_path::String, test_args::Cmd; with_threads::Bool)
    code = gen_test_code(source_path; test_args)
    threads_arg = with_threads ? `--threads=$(get_threads_spec())` : ``
    cmd = `$(Base.julia_cmd()) $threads_arg $(flags) --eval $code`
    return subprocess_handler(cmd, io, "Tests interrupted. Exiting the test process")
end

function run_test_subprocess_in_env(io::IO, flags::Cmd, source_path::String, test_args::Cmd)
    path_sep = Sys.iswindows() ? ';' : ':'
    return withenv("JULIA_LOAD_PATH" => "@$(path_sep)$(testdir(source_path))", "JULIA_PROJECT" => nothing) do
        run_test_subprocess(io, flags, source_path, test_args; with_threads = false)
    end
end

# Common test-running logic shared by the sandboxed and workspace code paths in `test`:
# report status, precompile (if enabled), then run the test subprocess via `run_subprocess`
# and record any failure. `run_subprocess` is called as `run_subprocess(io, flags)` and must
# return `(process, interrupted)`.
function precompile_and_run_tests!(
        run_ctx::Context, pkg::PackageSpec, source_path::String,
        coverage::Union{Bool, AbstractString}, julia_args::Cmd,
        pkgs_errored::Vector{Tuple{String, Base.Process}};
        run_subprocess,
    )
    status(
        run_ctx.env, run_ctx.registries;
        mode = PKGMODE_COMBINED,
        io = run_ctx.io,
        ignore_indent = false,
        show_usagetips = false,
    )
    flags = gen_subprocess_flags(source_path; coverage, julia_args)

    if should_autoprecompile()
        cacheflags = parse(CacheFlags, read(`$(Base.julia_cmd()) $(flags) --eval 'show(Base.CacheFlags())'`, String))
        # Don't warn about already loaded packages, since we are going to run tests in a new
        # subprocess anyway.
        Pkg.precompile(run_ctx; io = run_ctx.io, warn_loaded = false, configs = flags => cacheflags)
    end

    printpkgstyle(run_ctx.io, :Testing, "Running tests...")
    flush(run_ctx.io)
    p, interrupted = run_subprocess(run_ctx.io, flags)
    if success(p)
        printpkgstyle(run_ctx.io, :Testing, pkg.name * " tests passed ")
    elseif !interrupted
        push!(pkgs_errored, (pkg.name, p))
    end
    return
end

function run_sandboxed_tests!(
        ctx::Context, pkg::PackageSpec, source_path::String, test_args::Cmd,
        coverage::Union{Bool, AbstractString}, julia_args::Cmd, test_fn,
        pkgs_errored::Vector{Tuple{String, Base.Process}}
    )
    test_fn !== nothing && test_fn()
    sandbox_ctx = Context(; io = ctx.io)
    precompile_and_run_tests!(
        sandbox_ctx, pkg, source_path, coverage, julia_args, pkgs_errored;
        run_subprocess = (io, flags) -> run_test_subprocess(io, flags, source_path, test_args; with_threads = true),
    )
    return
end

function test(
        ctx::Context, pkgs::Vector{PackageSpec};
        coverage = false, julia_args::Cmd = ``, test_args::Cmd = ``,
        test_fn = nothing,
        force_latest_compatible_version::Bool = false,
        allow_earlier_backwards_compatible_versions::Bool = true,
        allow_reresolve::Bool = true
    )
    Pkg.instantiate(ctx; allow_autoprecomp = false) # do precomp later within sandbox

    # load manifest data
    for pkg in pkgs
        is_stdlib(pkg.uuid) && continue
        if Types.is_project_uuid(ctx.env, pkg.uuid)
            pkg.path = dirname(ctx.env.project_file)
            pkg.version = ctx.env.pkg.version
        else
            entry = manifest_info(ctx.env.manifest, pkg.uuid)
            pkg.version = entry.version
            pkg.tree_hash = entry.tree_hash
            pkg.repo = entry.repo
            pkg.path = entry.path
            pkg.pinned = entry.pinned
        end
    end

    # See if we can find the test files for all packages
    missing_runtests = String[]
    source_paths = String[] # source_path is the package root (not /src)
    for pkg in pkgs
        sourcepath = source_path(ctx.env.manifest_file, pkg, ctx.julia_version)
        !isfile(testfile(sourcepath)) && push!(missing_runtests, pkg.name)
        push!(source_paths, sourcepath)
    end
    if !isempty(missing_runtests)
        pkgerror(
            length(missing_runtests) == 1 ? "Package " : "Packages ",
            join(missing_runtests, ", "),
            " did not provide a `test/runtests.jl` file"
        )
    end

    # sandbox
    pkgs_errored = Tuple{String, Base.Process}[]
    for (pkg, source_path) in zip(pkgs, source_paths)
        # If the test is in our "workspace", no need to create a temp env etc, just activate and run the tests
        if testdir(source_path) in dirname.(keys(ctx.env.workspace))
            proj = Base.locate_project_file(abspath(testdir(source_path)))
            env = EnvCache(proj)
            # Use a Context pointing at the test env so that instantiate and
            # precompile operate on the test project rather than the parent.
            test_ctx = Context(env = env; io = ctx.io)
            Pkg.instantiate(test_ctx; allow_autoprecomp = false)
            precompile_and_run_tests!(
                test_ctx, pkg, source_path, coverage, julia_args, pkgs_errored;
                run_subprocess = (io, flags) -> run_test_subprocess_in_env(io, flags, source_path, test_args),
            )
            continue
        end

        # compatibility shim between "targets" and "test/Project.toml"
        local test_project_override
        test_project_preferences = if isfile(projectfile_path(testdir(source_path)))
            test_project_override = nothing
            with_load_path([testdir(source_path), Base.LOAD_PATH...]) do
                Base.get_preferences()
            end
        else
            test_project_override = gen_target_project(ctx, pkg, source_path, "test")
            with_load_path([something(projectfile_path(source_path)), Base.LOAD_PATH...]) do
                Base.get_preferences()
            end
        end
        # now we sandbox
        printpkgstyle(ctx.io, :Testing, pkg.name)
        sandbox(
            ctx, pkg, testdir(source_path), test_project_override;
            preferences = test_project_preferences,
            force_latest_compatible_version,
            allow_earlier_backwards_compatible_versions,
            allow_reresolve,
        ) do
            run_sandboxed_tests!(
                ctx, pkg, source_path, test_args,
                coverage, julia_args, test_fn, pkgs_errored,
            )
        end
    end

    # TODO: Should be included in Base
    function signal_name(signal::Integer)
        return if signal == Base.SIGHUP
            "HUP"
        elseif signal == Base.SIGINT
            "INT"
        elseif signal == Base.SIGQUIT
            "QUIT"
        elseif signal == Base.SIGKILL
            "KILL"
        elseif signal == Base.SIGPIPE
            "PIPE"
        elseif signal == Base.SIGTERM
            "TERM"
        else
            string(signal)
        end
    end

    # report errors
    return if !isempty(pkgs_errored)
        function reason(p)
            return if Base.process_signaled(p)
                " (received signal: " * signal_name(p.termsignal) * ")"
            elseif Base.process_exited(p) && p.exitcode != 1
                " (exit code: " * string(p.exitcode) * ")"
            else
                ""
            end
        end

        if length(pkgs_errored) == 1
            pkg_name, p = first(pkgs_errored)
            pkgerror("Package $pkg_name errored during testing$(reason(p))")
        else
            failures = ["• $pkg_name$(reason(p))" for (pkg_name, p) in pkgs_errored]
            pkgerror("Packages errored during testing:\n", join(failures, "\n"))
        end
    end
end

# Handles the interrupting of a subprocess gracefully to avoid orphaning
function subprocess_handler(cmd::Cmd, io::IO, error_msg::String)
    stdout = io
    stderr = stderr_f()
    stdout isa IOContext{IO} && (stdout = stdout.io)
    stderr isa IOContext{IO} && (stderr = stderr.io)
    @debug "Running command" cmd
    p = run(pipeline(ignorestatus(cmd); stdout, stderr), wait = false)
    interrupted = false
    try
        wait(p)
    catch e
        if e isa InterruptException
            interrupted = true
            print("\n")
            printpkgstyle(io, :Testing, "$error_msg\n", color = Base.error_color())
            # Give some time for the child interrupt handler to print a stacktrace and exit,
            # then kill the process if still running
            if timedwait(() -> !process_running(p), 4) == :timed_out
                kill(p, Base.SIGKILL)
            end
        else
            rethrow()
        end
    end
    return p, interrupted
end

# Display

function stat_rep(x::PackageSpec; name = true)
    name = name ? "$(x.name)" : ""
    version = x.version == VersionSpec() ? "" : "v$(x.version)"
    rev = ""
    if x.repo.rev !== nothing
        rev = occursin(r"\b([a-f0-9]{40})\b", x.repo.rev) ? x.repo.rev[1:7] : x.repo.rev
    end
    subdir_str = x.repo.subdir === nothing ? "" : ":$(x.repo.subdir)"
    repo = Operations.is_tracking_repo(x) ? "`$(x.repo.source)$(subdir_str)#$(rev)`" : ""
    path = Operations.is_tracking_path(x) ? "$(pathrepr(x.path))" : ""
    pinned = x.pinned ? "⚲" : ""
    return join(filter(!isempty, [name, version, repo, path, pinned]), " ")
end

print_single(io::IO, pkg::PackageSpec) = print(io, stat_rep(pkg))

is_instantiated(::Nothing) = false
is_instantiated(x::PackageSpec) = x.version != VersionSpec() || is_stdlib(x.uuid)
# Compare an old and new node of the dependency graph and print a single line to summarize the change
function print_diff(io::IO, old::Union{Nothing, PackageSpec}, new::Union{Nothing, PackageSpec})
    return if !is_instantiated(old) && is_instantiated(new)
        printstyled(io, "+ $(stat_rep(new))"; color = :light_green)
    elseif !is_instantiated(new)
        printstyled(io, "- $(stat_rep(old))"; color = :light_red)
    elseif is_tracking_registry(old) && is_tracking_registry(new) &&
            new.version isa VersionNumber && old.version isa VersionNumber && new.version != old.version
        if new.version > old.version
            printstyled(io, "↑ $(stat_rep(old)) ⇒ $(stat_rep(new; name = false))"; color = :light_yellow)
        else
            printstyled(io, "↓ $(stat_rep(old)) ⇒ $(stat_rep(new; name = false))"; color = :light_magenta)
        end
    else
        old_str, new_str = stat_rep(old), stat_rep(new; name = false)
        # e.g. a tracked branch that moved: show the tree hashes so the change is visible
        if stat_rep(old; name = false) == new_str && old.tree_hash !== nothing &&
                new.tree_hash !== nothing && old.tree_hash != new.tree_hash
            old_str *= " (tree $(string(old.tree_hash)[1:7]))"
            new_str *= " (tree $(string(new.tree_hash)[1:7]))"
        end
        printstyled(io, "~ $old_str ⇒ $new_str"; color = :light_yellow)
    end
end

function manifest_dependents_map(manifest::Manifest; weakdeps::Bool = false)
    dependents = Dict{UUID, Vector{UUID}}()
    for (uuid, entry) in manifest
        for dep in values(entry.deps)
            push!(get!(() -> UUID[], dependents, dep), uuid)
        end
        weakdeps || continue
        for dep in values(entry.weakdeps)
            push!(get!(() -> UUID[], dependents, dep), uuid)
        end
    end
    return dependents
end

# The compat of a registered package version with its dependencies, merged across
# registries the same way as in the resolver.
function registered_compat(regs::Vector{Registry.RegistryInstance}, uuid::UUID, version::VersionNumber)
    infos = Registry.PkgInfo[]
    for reg in regs
        reg_pkg = get(reg, uuid, nothing)
        reg_pkg === nothing && continue
        info = Registry.registry_info(reg, reg_pkg)
        haskey(info.version_info, version) && push!(infos, info)
    end
    compat = Dict{UUID, VersionSpec}()
    Registry.query_compat_for_version_multi_registry!(
        compat, Dict{UUID, VersionSpec}(),
        [i.deps for i in infos], [i.compat for i in infos],
        [i.weak_deps for i in infos], [i.weak_compat for i in infos],
        fill(Set([version]), length(infos)), version
    )
    return compat
end

# Only looks at the constraints directly on `pkg`; for what an update does, see `status_compat_info_updated`.
function status_compat_info(pkg::PackageSpec, env::EnvCache, regs::Vector{Registry.RegistryInstance}; @nospecialize(dependents::Union{Nothing, Dict{UUID, Vector{UUID}}} = nothing))
    pkg.version isa VersionNumber || return nothing # Can happen when there is no manifest
    manifest, project = env.manifest, env.project
    packages_holding_back = String[]
    max_version, max_version_in_compat = v"0", v"0"
    for reg in regs
        reg_pkg = get(reg, pkg.uuid, nothing)
        reg_pkg === nothing && continue
        info = Registry.registry_info(reg, reg_pkg)
        # Get versions directly from version_info
        versions = keys(info.version_info)
        versions = filter(v -> !Registry.isyanked(info, v), versions)
        max_version_reg = maximum(versions; init = v"0")
        max_version = max(max_version, max_version_reg)
        compat_spec = get_compat_workspace(env, pkg.name)
        versions_in_compat = filter(in(compat_spec), versions)
        max_version_in_compat = max(max_version_in_compat, maximum(versions_in_compat; init = v"0"))
    end
    max_version == v"0" && return nothing
    pkg.version >= max_version && return nothing

    pkgid = Base.PkgId(pkg.uuid, pkg.name)
    if PKGORIGIN_HAVE_VERSION && RESPECT_SYSIMAGE_VERSIONS[] && Base.in_sysimage(pkgid)
        pkgorigin = get(Base.pkgorigins, pkgid, nothing)
        if pkgorigin !== nothing && pkg.version !== nothing && pkg.version == pkgorigin.version
            return ["sysimage"], max_version, max_version_in_compat
        end
    end

    pkg.pinned && return ["pinned"], max_version, max_version_in_compat

    # Check compat of project
    if pkg.version == max_version_in_compat && max_version_in_compat != max_version
        return ["compat"], max_version, max_version_in_compat
    end

    manifest_info = get(manifest, pkg.uuid, nothing)
    manifest_info === nothing && return nothing

    # Check compatibility bounds imposed by dependents.
    isnothing(dependents) && (dependents = manifest_dependents_map(manifest; weakdeps = true))
    for dep_uuid in get(dependents, pkg.uuid, ())
        dep_pkg = get(manifest, dep_uuid, nothing)
        isnothing(dep_pkg) && continue
        if !is_tracking_registry(dep_pkg)
            # a package tracking a path or a repo: its compat is in its project file
            path = source_path(env.manifest_file, dep_pkg)
            file = path === nothing ? nothing : projectfile_path(path; strict = true)
            file === nothing && continue
            max_version in get_compat(read_project(file), pkg.name) || push!(packages_holding_back, dep_pkg.name)
            continue
        end
        if is_stdlib(dep_uuid)
            spec = get(stdlib_infos()[dep_uuid].compat, pkg.uuid, nothing)
        else
            dep_pkg.version === nothing && continue
            spec = get(registered_compat(regs, dep_uuid, dep_pkg.version), pkg.uuid, nothing)
        end
        spec === nothing || max_version in spec || push!(packages_holding_back, dep_pkg.name)
    end

    # Check the compat of the latest version itself, with julia and with the versions its
    # dependencies have in the manifest
    for (dep_uuid, spec) in registered_compat(regs, pkg.uuid, max_version)
        if dep_uuid == JULIA_UUID
            VERSION in spec || push!(packages_holding_back, "julia")
        else
            dep_pkg = get(manifest, dep_uuid, nothing)
            dep_pkg === nothing || dep_pkg.version === nothing || dep_pkg.version in spec || push!(packages_holding_back, dep_pkg.name)
        end
    end

    return sort!(unique!(packages_holding_back)), max_version, max_version_in_compat
end

# `status_compat_info` evaluated in `updated`, the environment after an update.
function status_compat_info_updated(
        pkg::PackageSpec, cinfo, updated::EnvCache, regs::Vector{Registry.RegistryInstance};
        @nospecialize(dependents::Union{Nothing, Dict{UUID, Vector{UUID}}} = nothing)
    )
    _, max_version, _ = cinfo
    entry = manifest_info(updated.manifest, pkg.uuid)
    entry === nothing && return ["removed"], max_version, pkg.version
    entry.version === nothing && return cinfo
    after = PackageSpec(; name = pkg.name, uuid = pkg.uuid, version = entry.version, pinned = entry.pinned)
    info = status_compat_info(after, updated, regs; dependents)
    return info === nothing ? String[] : info[1], max_version, max(entry.version, pkg.version)
end

function diff_array(old_env::Union{EnvCache, Nothing}, new_env::EnvCache; manifest = true, workspace = false)
    function index_by_uuid(pkgs)
        index = Dict{Union{UUID, Nothing}, PackageSpec}()
        for pkg in pkgs
            get!(index, pkg.uuid, pkg)
        end
        return index
    end
    # load deps
    if workspace
        new = manifest ? load_all_deps(new_env) : load_direct_deps(new_env)
    else
        new = manifest ? load_all_deps_loadable(new_env) : load_project_deps(new_env.project, new_env.project_file, new_env.manifest, new_env.manifest_file)
    end

    T, S = Union{UUID, Nothing}, Union{PackageSpec, Nothing}
    if old_env === nothing
        return Tuple{T, S, S}[(pkg.uuid, nothing, pkg)::Tuple{T, S, S} for pkg in new]
    end
    if workspace
        old = manifest ? load_all_deps(old_env) : load_direct_deps(old_env)
    else
        old = manifest ? load_all_deps_loadable(old_env) : load_project_deps(old_env.project, old_env.project_file, old_env.manifest, old_env.manifest_file)
    end
    # merge old and new into single array
    old_index = index_by_uuid(old)
    new_index = index_by_uuid(new)
    if manifest && !workspace
        # In a workspace, an entry can enter or leave the set reachable from the active
        # project while staying in the shared manifest; compare against that entry so it
        # is not shown as added/removed.
        for (index, other, env) in ((old_index, new_index, old_env), (new_index, old_index, new_env))
            missing_uuids = setdiff(keys(other), keys(index))
            isempty(missing_uuids) && continue
            for pkg in load_all_deps(env)
                pkg.uuid in missing_uuids && get!(index, pkg.uuid, pkg)
            end
        end
    end
    all_uuids = union(T[pkg.uuid for pkg in old], T[pkg.uuid for pkg in new])
    return Tuple{T, S, S}[(uuid, get(old_index, uuid, nothing), get(new_index, uuid, nothing))::Tuple{T, S, S} for uuid in all_uuids]
end

function is_package_downloaded(
        manifest_file::String, pkg::PackageSpec;
        platform = HostPlatform(), run_selectors::Bool = true
    )
    sourcepath = source_path(manifest_file, pkg)
    sourcepath === nothing && return false
    isdir(sourcepath) || return false
    check_artifacts_downloaded(sourcepath; platform, run_selectors) || return false
    return true
end

function status_ext_info(pkg::PackageSpec, env::EnvCache)
    manifest = env.manifest
    manifest_info = get(manifest, pkg.uuid, nothing)
    manifest_info === nothing && return nothing
    depses = manifest_info.deps
    weakdepses = manifest_info.weakdeps
    exts = manifest_info.exts
    if !isempty(weakdepses) && !isempty(exts)
        v = ExtInfo[]
        for (ext, extdeps) in exts
            extdeps isa String && (extdeps = String[extdeps])
            # Note: `get_extension` returns nothing for stdlibs that are loaded via `require_stdlib`
            ext_loaded = (Base.get_extension(Base.PkgId(pkg.uuid, pkg.name), Symbol(ext)) !== nothing)
            # Check if deps are loaded
            extdeps_info = Tuple{String, Bool}[]
            for extdep in extdeps
                if !(haskey(weakdepses, extdep) || haskey(depses, extdep))
                    pkgerror(
                        isnothing(pkg.name) ? "M" : "$(pkg.name) has a malformed Project.toml, ",
                        "the extension package $extdep is not listed in [weakdeps] or [deps]"
                    )
                end
                uuid = get(weakdepses, extdep, nothing)
                if uuid === nothing
                    uuid = depses[extdep]
                end
                loaded = haskey(Base.loaded_modules, Base.PkgId(uuid, extdep))
                push!(extdeps_info, (extdep, loaded))
            end
            push!(v, ExtInfo((ext, ext_loaded), extdeps_info))
        end
        return v
    end
    return nothing
end

struct ExtInfo
    ext::Tuple{String, Bool} # name, loaded
    weakdeps::Vector{Tuple{String, Bool}} # name, loaded
end
struct PackageStatusData
    uuid::UUID
    old::Union{Nothing, PackageSpec}
    new::Union{Nothing, PackageSpec}
    downloaded::Bool
    upgradable::Bool
    heldback::Bool
    compat_data::Union{Nothing, Tuple{Vector{String}, VersionNumber, VersionNumber}}
    changed::Bool
    extinfo::Union{Nothing, Vector{ExtInfo}}
    deprecation_info::Union{Nothing, Dict{String, Any}}
end

function print_status(
        env::EnvCache, old_env::Union{Nothing, EnvCache}, registries::Vector{Registry.RegistryInstance}, header::Symbol,
        uuids::Vector, names::Vector; manifest = true, diff = false, ignore_indent::Bool, workspace::Bool, outdated::Bool, deprecated::Bool, extensions::Bool, io::IO,
        mode::PackageMode, show_usagetips::Bool = true, updated_env::Union{Nothing, EnvCache} = nothing,
        precompile_status::Bool = false
    )
    xs = diff_array(old_env, env; manifest, workspace)
    return print_status_entries(
        env, xs, registries, header, uuids, names;
        manifest, diff, ignore_indent, workspace, outdated, deprecated, extensions, io,
        mode, show_usagetips, updated_env, precompile_status
    )
end

# Share output generation between status and environment-diff calls.
@noinline function print_status_entries(
        env::EnvCache, xs, registries::Vector{Registry.RegistryInstance}, header::Symbol,
        uuids::Vector, names::Vector; manifest = true, diff = false, ignore_indent::Bool, workspace::Bool, outdated::Bool, deprecated::Bool, extensions::Bool, io::IO,
        mode::PackageMode, show_usagetips::Bool = true, updated_env::Union{Nothing, EnvCache} = nothing,
        precompile_status::Bool = false
    )
    not_installed_indicator = sprint((io, args) -> printstyled(io, args...; color = Base.error_color()), "→", context = io)
    upgradable_indicator = sprint((io, args) -> printstyled(io, args...; color = :green), "⌃", context = io)
    heldback_indicator = sprint((io, args) -> printstyled(io, args...; color = Base.warn_color()), "⌅", context = io)
    not_precompiled_indicator = sprint((io, args) -> printstyled(io, args...; color = :light_black), "○", context = io)
    filter = !isempty(uuids) || !isempty(names)
    # filter and return early if possible
    if isempty(xs) && !diff
        printpkgstyle(
            io, header, "$(pathrepr(manifest ? env.manifest_file : env.project_file)) (empty " *
                (manifest ? "manifest" : "project") * ")", ignore_indent
        )
        return nothing
    end
    no_changes = all(p -> p[2] == p[3], xs)
    if no_changes
        if manifest
            printpkgstyle(io, :Manifest, "No packages added to or removed from $(pathrepr(env.manifest_file))", ignore_indent; color = Base.info_color())
        else
            printpkgstyle(io, :Project, "No packages added to or removed from $(pathrepr(env.project_file))", ignore_indent; color = Base.info_color())
        end
    else
        if filter
            # Find packages matching the filter
            matching_ids = Set{UUID}()
            for (id, old, new) in xs
                if (id in uuids || something(new, old).name in names)
                    push!(matching_ids, id)
                end
            end
            # In manifest mode, also include all dependencies of matching packages
            if manifest && !isempty(matching_ids)
                deps_to_add = Set{UUID}()
                for id in matching_ids
                    entry = get(env.manifest, id, nothing)
                    if entry !== nothing
                        union!(deps_to_add, values(entry.deps))
                    end
                end
                union!(matching_ids, deps_to_add)
            end
            xs = eltype(xs)[(id, old, new) for (id, old, new) in xs if id in matching_ids]
        end
        if isempty(xs)
            printpkgstyle(
                io, Symbol("No Matches"),
                "in $(diff ? "diff for " : "")$(pathrepr(manifest ? env.manifest_file : env.project_file))", ignore_indent
            )
            return nothing
        end
        # main print
        readonly_suffix = env.project.readonly ? " (readonly)" : ""
        printpkgstyle(io, header, pathrepr(manifest ? env.manifest_file : env.project_file) * readonly_suffix, ignore_indent)
        if workspace && !manifest
            for (path, _) in env.workspace
                relative_path = Types.relative_project_path(env.project_file, path)
                printpkgstyle(io, :Status, relative_path, true)
            end
        end
        # Sort stdlibs and _jlls towards the end in status output
        xs = sort!(xs, by = (x -> (is_stdlib(x[1]), endswith(something(x[3], x[2]).name, "_jll"), something(x[3], x[2]).name, x[1])))
    end

    all_packages_downloaded = true
    no_packages_upgradable = true
    lpadding = 2

    package_statuses = PackageStatusData[]
    manifest_dependents = manifest_dependents_map(env.manifest; weakdeps = true)
    updated_dependents = updated_env === nothing ? nothing : manifest_dependents_map(updated_env.manifest; weakdeps = true)
    for (uuid, old, new) in xs
        if Types.is_project_uuid(env, uuid)
            continue
        end
        changed = old != new
        if diff && !changed
            continue
        end
        latest_version = true
        # Outdated info
        cinfo = nothing
        ext_info = nothing
        if !isnothing(new) && !is_stdlib(new.uuid)
            cinfo = status_compat_info(new, env, registries; dependents = manifest_dependents)
            if cinfo !== nothing
                latest_version = false
                if updated_env !== nothing
                    cinfo = status_compat_info_updated(new, cinfo, updated_env, registries; dependents = updated_dependents)
                end
            end
        end
        # if we are running with outdated, only show packages that are upper bounded
        if outdated && latest_version
            continue
        end

        if !isnothing(new) && !is_stdlib(new.uuid)
            ext_info = status_ext_info(new, env)
        end

        if extensions && ext_info === nothing
            continue
        end

        # Deprecated info
        deprecation_info = nothing
        pkg_deprecated = false
        if !isnothing(new)
            pkg_spec = something(new, old)
            deprecation_info = get_pkg_deprecation_info(pkg_spec, registries)
            pkg_deprecated = deprecation_info !== nothing
        end

        # if we are running with deprecated, only show packages that are deprecated
        if deprecated && !pkg_deprecated
            continue
        end

        # TODO: Show extension deps for project as well?

        # Status must stay cheap, so it never spawns artifact selectors: a package with a
        # selector counts as downloaded once its source is present.
        pkg_downloaded = !is_instantiated(new) ||
            is_package_downloaded(env.manifest_file, new; run_selectors = false)

        new_ver_avail = !latest_version && !Operations.is_tracking_repo(new) && !Operations.is_tracking_path(new)
        if !outdated
            # Whether a new version can be installed takes resolving an update, which is left
            # to `--outdated`: here the marker only says that there is a new version.
            pkg_upgradable = new_ver_avail
            pkg_heldback = false
        elseif updated_env === nothing
            pkg_upgradable = new_ver_avail && cinfo !== nothing && isempty(cinfo[1])
            pkg_heldback = new_ver_avail && cinfo !== nothing && !isempty(cinfo[1])
        else
            # an update was resolved: a package is upgradable when that upgrades it
            pkg_upgradable = new_ver_avail && cinfo !== nothing && cinfo[3] > new.version
            pkg_heldback = new_ver_avail && cinfo !== nothing && !pkg_upgradable && cinfo[1] != ["removed"]
        end

        if !pkg_downloaded && (pkg_upgradable || pkg_heldback)
            # allow space in the gutter for two icons on a single line
            lpadding = 3
        end
        all_packages_downloaded &= (!changed || pkg_downloaded)
        no_packages_upgradable &= (!changed || !pkg_upgradable)

        push!(package_statuses, PackageStatusData(uuid, old, new, pkg_downloaded, pkg_upgradable, pkg_heldback, cinfo, changed, ext_info, deprecation_info))
    end

    # Not for diffs: those are printed right before the new packages get precompiled.
    # Needs the batch method (Julia 1.15), one call per package is too slow.
    precompiled = trues(length(package_statuses))
    if precompile_status && !diff && hasmethod(Base.isprecompiled, Tuple{Vector{Base.PkgId}})
        installed = findall(pkg -> pkg.downloaded, package_statuses)
        pkgids = [Base.PkgId(pkg.uuid, pkg.new.name) for pkg in package_statuses[installed]]
        precompiled[installed] = Base.isprecompiled(pkgids)
        for i in installed
            if !precompiled[i] && (package_statuses[i].upgradable || package_statuses[i].heldback)
                lpadding = 3
            end
        end
    end

    for (pkg, pkg_precompiled) in zip(package_statuses, precompiled)
        pad = Ref(0)
        print_padding(x) = (print(io, x); pad[] += 1)

        if !pkg.downloaded
            print_padding(not_installed_indicator)
        elseif !pkg_precompiled
            print_padding(not_precompiled_indicator)
        elseif lpadding > 2
            print_padding(" ")
        end
        if pkg.upgradable
            print_padding(upgradable_indicator)
        elseif pkg.heldback
            print_padding(heldback_indicator)
        end

        # Fill the remaining padding with spaces
        while pad[] < lpadding
            print_padding(" ")
        end

        printstyled(io, "[", string(pkg.uuid)[1:8], "] "; color = :light_black)

        diff ? print_diff(io, pkg.old, pkg.new) : print_single(io, pkg.new)

        # show if package is yanked
        pkg_spec = something(pkg.new, pkg.old)
        if is_pkgversion_yanked(pkg_spec, registries)
            printstyled(io, " [yanked]"; color = :yellow)
        end

        # show if package is deprecated
        if pkg.deprecation_info !== nothing
            printstyled(io, " [deprecated]"; color = :yellow)
        end

        # show deprecation details when using --deprecated flag
        if deprecated && !diff && pkg.deprecation_info !== nothing
            reason = get(pkg.deprecation_info, "reason", nothing)
            alternative = get(pkg.deprecation_info, "alternative", nothing)
            if reason !== nothing
                printstyled(io, " (reason: ", reason, ")"; color = :yellow)
            end
            if alternative !== nothing
                printstyled(io, " (alternative: ", alternative, ")"; color = :yellow)
            end
        end

        if outdated && !diff && pkg.compat_data !== nothing
            packages_holding_back, max_version, max_version_compat = pkg.compat_data
            if pkg.new.version !== max_version_compat && max_version_compat != max_version
                printstyled(io, " [<v", max_version_compat, "]", color = :light_magenta)
                printstyled(io, ",")
            end
            printstyled(io, " (<v", max_version, ")"; color = Base.warn_color())
            if packages_holding_back == ["compat"]
                printstyled(io, " [compat]"; color = :light_magenta)
            elseif packages_holding_back == ["sysimage"]
                printstyled(io, " [sysimage]"; color = :light_magenta)
            elseif packages_holding_back == ["pinned"]
                printstyled(io, " [pinned]"; color = :light_magenta)
            elseif packages_holding_back == ["removed"]
                printstyled(io, " [removed by update]"; color = :light_magenta)
            else
                pkg_str = isempty(packages_holding_back) ? "" : string(": ", join(packages_holding_back, ", "))
                printstyled(io, pkg_str; color = Base.warn_color())
            end
        end
        # show if loaded version and version in the manifest doesn't match
        pkg_spec = something(pkg.new, pkg.old)
        pkgid = Base.PkgId(pkg.uuid, pkg_spec.name)
        m = get(Base.loaded_modules, pkgid, nothing)
        if m isa Module && pkg_spec.version !== nothing
            loaded_path = pathof(m)
            env_path = Base.locate_package(pkgid) # nothing if not installed
            if loaded_path !== nothing && env_path !== nothing &&!samefile(loaded_path, env_path)
                loaded_version = pkgversion(m)
                env_version = pkg_spec.version
                if loaded_version !== env_version
                    printstyled(io, " [loaded: v$loaded_version]"; color = :light_yellow)
                else
                    loaded_version_str = loaded_version === nothing ? "" : " (v$loaded_version)"
                    env_version_str = env_version === nothing ? "" : " (v$env_version)"
                    printstyled(io, " [loaded: `$loaded_path`$loaded_version_str expected `$env_path`$env_version_str]"; color = :light_yellow)
                end
            end
        end

        if extensions && !diff && pkg.extinfo !== nothing
            println(io)
            for (i, ext) in enumerate(pkg.extinfo)
                sym = i == length(pkg.extinfo) ? '└' : '├'
                function print_ext_entry(io, (name, installed))
                    color = installed ? :light_green : :light_black
                    return printstyled(io, name, ; color)
                end
                print(io, "              ", sym, "─ ")
                print_ext_entry(io, ext.ext)

                print(io, " [")
                join(io, sprint.(print_ext_entry, ext.weakdeps; context = io), ", ")
                print(io, "]")
                if i != length(pkg.extinfo)
                    println(io)
                end
            end
        end

        println(io)
    end

    if !no_changes && !all_packages_downloaded
        printpkgstyle(io, :Info, "Packages marked with $not_installed_indicator are not downloaded, use `instantiate` to download", color = Base.info_color(), ignore_indent)
    end
    if !all(precompiled)
        printpkgstyle(io, :Info, "Packages marked with $not_precompiled_indicator are not precompiled.", color = Base.info_color(), ignore_indent)
    end
    if outdated && updated_env !== nothing
        any_upgradable = any(pkg -> pkg.upgradable, package_statuses)
        any_heldback = any(pkg -> pkg.heldback, package_statuses)
        msg = String[]
        any_upgradable && push!(msg, "An update upgrades the packages marked with $upgradable_indicator, to the version in brackets when that is not the latest.")
        any_heldback && push!(msg, "Packages marked with $heldback_indicator are held back by the packages listed after them.")
        isempty(msg) || printpkgstyle(io, :Info, join(msg, " "), color = Base.info_color(), ignore_indent)
    end
    if !outdated && (mode != PKGMODE_COMBINED || (manifest == true)) && !no_packages_upgradable
        tipend = manifest ? " -m" : ""
        tip = show_usagetips ? " Use `status --outdated$tipend` to see which of them an update upgrades and what holds the others back." : ""
        printpkgstyle(io, :Info, "Packages marked with $upgradable_indicator have new versions available.$tip", color = Base.info_color(), ignore_indent)
    end

    # Check if any packages are yanked for warning message
    any_yanked_packages = any(pkg -> is_pkgversion_yanked(something(pkg.new, pkg.old), registries), package_statuses)

    # Add warning for yanked packages
    if any_yanked_packages
        yanked_str = sprint((io, args) -> printstyled(io, args...; color = :yellow), "[yanked]", context = io)
        printpkgstyle(io, :Warning, """Package versions marked with $yanked_str have been pulled from their registry. \
        It is recommended to update them to resolve a valid version.""", color = Base.warn_color(), ignore_indent)
    end

    # Check if any packages are deprecated for info message
    any_deprecated_packages = any(pkg -> pkg.deprecation_info !== nothing, package_statuses)

    # Add info for deprecated packages (only if not already in deprecated mode)
    if !deprecated && any_deprecated_packages
        deprecated_str = sprint((io, args) -> printstyled(io, args...; color = :yellow), "[deprecated]", context = io)
        tipend = manifest ? " -m" : ""
        tip = show_usagetips ? " Use `status --deprecated$tipend` to see more information." : ""
        printpkgstyle(io, :Info, """Packages marked with $deprecated_str are no longer maintained.$tip""", color = Base.info_color(), ignore_indent)
    end

    return nothing
end

function git_head_env(env, project_dir)
    new_env = EnvCache()
    try
        LibGit2.with(LibGit2.GitRepo(project_dir)) do repo
            git_path = LibGit2.path(repo)
            project_path = relpath(env.project_file, git_path)
            manifest_path = relpath(env.manifest_file, git_path)
            new_env.project = read_project(GitTools.git_file_stream(repo, "HEAD:$project_path", fakeit = true))
            new_env.manifest = read_manifest(GitTools.git_file_stream(repo, "HEAD:$manifest_path", fakeit = true))
            return new_env
        end
    catch err
        err isa PkgError || rethrow(err)
        return nothing
    end
end

# Set to `false` by callers that report the changes of an operation in their own way
const SHOW_UPDATE = Base.ScopedValues.ScopedValue(true)

function show_update(env::EnvCache, registries::Vector{Registry.RegistryInstance}; io::IO)
    SHOW_UPDATE[] || return nothing
    old_env = EnvCache()
    old_env.project = env.original_project
    old_env.manifest = env.original_manifest
    status(env, registries; header = :Updating, mode = PKGMODE_COMBINED, env_diff = old_env, ignore_indent = false, io = io)
    return nothing
end

function status(
        env::EnvCache, registries::Vector{Registry.RegistryInstance}, pkgs::Vector{PackageSpec} = PackageSpec[];
        header = nothing, mode::PackageMode = PKGMODE_PROJECT, git_diff::Bool = false, env_diff = nothing, ignore_indent = true,
        io::IO, workspace::Bool = false, outdated::Bool = false, deprecated::Bool = false, extensions::Bool = false, show_usagetips::Bool = true,
        # for `outdated`: the environment as an update leaves it, when one resolves
        updated_env::Union{Nothing, EnvCache} = nothing,
        # mark packages that are not precompiled, `env` must be the active project
        precompile_status::Bool = false
    )
    io == Base.devnull && return
    # if a package, print header
    if header === nothing && env.pkg !== nothing
        readonly_status = env.project.readonly ? " (readonly)" : ""
        printpkgstyle(io, :Project, string(env.pkg.name, " v", env.pkg.version, readonly_status), true; color = Base.info_color())
    end
    # load old env
    old_env = nothing
    if git_diff
        project_dir = dirname(env.project_file)
        git_repo_dir = discover_repo(project_dir)
        if git_repo_dir == nothing
            @warn "diff option only available for environments in git repositories, ignoring."
        else
            old_env = git_head_env(env, git_repo_dir)
            if old_env === nothing
                @warn "could not read project from HEAD, displaying absolute status instead."
            end
        end
    elseif env_diff !== nothing
        old_env = env_diff
    end
    # display
    filter_uuids = [pkg.uuid::UUID for pkg in pkgs if pkg.uuid !== nothing]
    filter_names = [pkg.name::String for pkg in pkgs if pkg.name !== nothing]

    diff = old_env !== nothing
    header = something(header, diff ? :Diff : :Status)
    if mode == PKGMODE_PROJECT || mode == PKGMODE_COMBINED
        print_status(env, old_env, registries, header, filter_uuids, filter_names; manifest = false, diff, ignore_indent, io, workspace, outdated, deprecated, extensions, mode, show_usagetips, updated_env, precompile_status)
    end
    if mode == PKGMODE_MANIFEST || mode == PKGMODE_COMBINED
        print_status(env, old_env, registries, header, filter_uuids, filter_names; diff, ignore_indent, io, workspace, outdated, deprecated, extensions, mode, show_usagetips, updated_env, precompile_status)
    end
    if outdated && updated_env === nothing && !isempty(env.manifest.deps)
        printpkgstyle(
            io, :Info, "An update of this environment does not resolve, so the ⌃ and ⌅ markers are estimated from the constraints directly on each package.",
            ignore_indent; color = Base.info_color()
        )
    end
    manifest_julia = env.manifest.julia_version
    if !diff && !isempty(env.manifest.deps) && manifest_julia !== nothing && Base.thisminor(manifest_julia) != Base.thisminor(VERSION)
        printpkgstyle(
            io, :Warning, "The manifest was resolved with julia v$(manifest_julia), which differs from the running julia v$(VERSION).",
            ignore_indent; color = Base.warn_color()
        )
    end
    return if is_manifest_current(env) === false
        tip = if show_usagetips
            if Pkg.in_repl_mode()
                " It is recommended to `pkg> resolve` or consider `pkg> update` if necessary."
            else
                " It is recommended to `Pkg.resolve()` or consider `Pkg.update()` if necessary."
            end
        else
            ""
        end
        printpkgstyle(
            io, :Warning, "The project dependencies or compat requirements have changed since the manifest was last resolved.$tip",
            ignore_indent; color = Base.warn_color()
        )
    end
end

function is_manifest_current(env::EnvCache)
    recorded_hash = env.manifest.project_hash
    # Manifest doesn't have a hash of the source Project recorded
    recorded_hash === nothing && return nothing
    string(recorded_hash) == Types.workspace_resolve_hash(env) || return false
    return path_deps_current(env)
end

# Whether the dependencies and compat of the packages tracked by path (e.g. developed packages)
# still match what was resolved into the manifest, their project files are not part of the hash.
function path_deps_current(env::EnvCache)
    for (uuid, entry) in env.manifest
        entry.path === nothing && continue
        project_file = projectfile_path(source_path(env.manifest_file, entry); strict = true)
        project_file === nothing && continue
        project = try
            read_project(project_file)
        catch err
            # An invalid project file is reported by the operations that need to resolve
            err isa PkgError || rethrow()
            continue
        end
        project.deps == entry.deps && project.weakdeps == entry.weakdeps || return false
        for (name, dep_uuid) in project.deps
            compat = get_compat_override_workspace(env, name)
            compat === nothing && (compat = get_compat(project, name))
            dep = get(env.manifest, dep_uuid, nothing)
            dep === nothing && return false
            dep.version isa VersionNumber && !(dep.version in compat) && return false
        end
    end
    return true
end

# Returns true when the manifest cannot be used as-is and would need a re-resolve
# (or update) to match the project and current Julia. Used by `instantiate(update_on_mismatch=true)`
# to decide whether to fall back to `Pkg.update()`.
function manifest_is_mismatched(env::EnvCache)
    manifest = env.manifest
    if !isempty(manifest.deps)
        # v1 format predates the julia_version entry, so the version is unknown;
        # treat as mismatched since we can't verify compatibility with current Julia
        manifest.manifest_format < v"2" && return true
        v = manifest.julia_version
        v === nothing && return true
        Base.thisminor(v) != Base.thisminor(VERSION) && return true
    end
    is_manifest_current(env) === false && return true
    # `project_hash` was added to the v2 format only later, so a v2.0/2.1 manifest
    # may not have it; in that case `is_manifest_current` returns `nothing` and we
    # still need an explicit direct-dep check to catch project drift.
    for (_, uuid) in env.project.deps
        get(manifest, uuid, nothing) === nothing && return true
    end
    return false
end

function compat_line(io, pkg, uuid, compat_str, longest_dep_len; indent = "  ")
    iob = IOBuffer()
    ioc = IOContext(iob, :color => get(io, :color, false)::Bool)
    if isnothing(uuid)
        print(ioc, "$indent           ")
    else
        printstyled(ioc, "$indent[", string(uuid)[1:8], "] "; color = :light_black)
    end
    print(ioc, rpad(pkg, longest_dep_len))
    if isnothing(compat_str)
        printstyled(ioc, " none"; color = :light_black)
    else
        print(ioc, " ", compat_str)
    end
    return String(take!(iob))
end

function print_compat(ctx::Context, pkgs_in::Vector{PackageSpec} = PackageSpec[]; io = nothing)
    io = something(io, ctx.io)
    printpkgstyle(io, :Compat, pathrepr(ctx.env.project_file))
    names = [pkg.name for pkg in pkgs_in]
    pkgs = isempty(pkgs_in) ? ctx.env.project.deps : filter(pkg -> in(first(pkg), names), ctx.env.project.deps)
    add_julia = isempty(pkgs_in) || any(p -> p.name == "julia", pkgs_in)
    longest_dep_len = isempty(pkgs) ? length("julia") : max(reduce(max, map(length, collect(keys(pkgs)))), length("julia"))
    if add_julia
        println(io, compat_line(io, "julia", nothing, get_compat_str(ctx.env.project, "julia"), longest_dep_len))
    end
    for (dep, uuid) in pkgs
        println(io, compat_line(io, dep, uuid, get_compat_str(ctx.env.project, dep), longest_dep_len))
    end
    return
end
print_compat(pkg::String; kwargs...) = print_compat(Context(), pkg; kwargs...)
print_compat(; kwargs...) = print_compat(Context(); kwargs...)

function apply_force_latest_compatible_version!(
        ctx::Types.Context;
        target_name = nothing,
        allow_earlier_backwards_compatible_versions::Bool = true
    )
    deps_from_env = load_direct_deps(ctx.env)
    deps = [(; name = x.name, uuid = x.uuid) for x in deps_from_env]
    for dep in deps
        if !is_stdlib(dep.uuid)
            apply_force_latest_compatible_version!(
                ctx,
                dep;
                target_name,
                allow_earlier_backwards_compatible_versions,
            )
        end
    end
    return nothing
end

function apply_force_latest_compatible_version!(
        ctx::Types.Context,
        dep::NamedTuple{(:name, :uuid), Tuple{String, Base.UUID}};
        target_name = nothing,
        allow_earlier_backwards_compatible_versions::Bool = true
    )
    name, uuid = dep
    has_compat = haskey(ctx.env.project.compat, name)
    if !has_compat
        if name != target_name
            @warn(
                "Dependency does not have a [compat] entry",
                name, uuid, target_name,
            )
        end
        return nothing
    end
    old_compat_spec = ctx.env.project.compat[name].val
    latest_compatible_version = get_latest_compatible_version(
        ctx,
        uuid,
        old_compat_spec,
    )
    earliest_backwards_compatible_version = get_earliest_backwards_compatible_version(latest_compatible_version)
    if allow_earlier_backwards_compatible_versions
        version_for_intersect = only_major_minor_patch(earliest_backwards_compatible_version)
    else
        version_for_intersect = only_major_minor_patch(latest_compatible_version)
    end
    compat_for_intersect = Pkg.Types.semver_spec("≥ $(version_for_intersect)")
    new_compat_spec = Base.intersect(old_compat_spec, compat_for_intersect)
    ctx.env.project.compat[name].val = new_compat_spec
    return nothing
end

function only_major_minor_patch(ver::Base.VersionNumber)
    return Base.VersionNumber(ver.major, ver.minor, ver.patch)
end

function get_earliest_backwards_compatible_version(ver::Base.VersionNumber)
    (ver.major > 0) && return Base.VersionNumber(ver.major, 0, 0)
    (ver.minor > 0) && return Base.VersionNumber(0, ver.minor, 0)
    return Base.VersionNumber(0, 0, ver.patch)
end

function get_latest_compatible_version(
        ctx::Types.Context,
        uuid::Base.UUID,
        compat_spec::VersionSpec
    )
    all_registered_versions = get_all_registered_versions(ctx, uuid)
    compatible_versions = filter(in(compat_spec), all_registered_versions)
    # Versions that don't support the Julia version in use can't be installed
    julia_compatible_versions = filter(v -> supports_julia_version(ctx, uuid, v), compatible_versions)
    isempty(julia_compatible_versions) || (compatible_versions = julia_compatible_versions)
    latest_compatible_version = maximum(compatible_versions)
    return latest_compatible_version
end

function supports_julia_version(ctx::Types.Context, uuid::Base.UUID, version::VersionNumber)
    ctx.julia_version === nothing && return true
    for reg in ctx.registries
        pkg = get(reg, uuid, nothing)
        pkg === nothing && continue
        info = Registry.registry_info(reg, pkg)
        haskey(info.version_info, version) || continue
        julia_compat = Registry.query_compat_for_version(info, version, JULIA_UUID)
        (julia_compat === nothing || ctx.julia_version in julia_compat) && return true
    end
    return false
end

function get_all_registered_versions(
        ctx::Types.Context,
        uuid::Base.UUID
    )
    versions = Set{VersionNumber}()
    for reg in ctx.registries
        pkg = get(reg, uuid, nothing)
        if pkg !== nothing
            info = Registry.registry_info(reg, pkg)
            union!(versions, keys(info.version_info))
        end
    end
    return versions
end

end # module
