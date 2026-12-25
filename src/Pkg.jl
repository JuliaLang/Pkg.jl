# This file is a part of Julia. License is MIT: https://julialang.org/license

module Pkg

# In Pkg tests we want to avoid Pkg being re-precompiled by subprocesses, so this is enabled in the test suite
if Base.get_bool_env("JULIA_PKG_DISALLOW_PKG_PRECOMPILATION", false) == true
    error("Precompililing Pkg is disallowed. JULIA_PKG_DISALLOW_PKG_PRECOMPILATION=$(ENV["JULIA_PKG_DISALLOW_PKG_PRECOMPILATION"])")
end

if isdefined(Base, :Experimental) && isdefined(Base.Experimental, Symbol("@max_methods"))
    @eval Base.Experimental.@max_methods 1
end

import Random
import TOML
using Dates

export @pkg_str
export PackageSpec
export PackageMode, PKGMODE_MANIFEST, PKGMODE_PROJECT
export UpgradeLevel, UPLEVEL_MAJOR, UPLEVEL_MINOR, UPLEVEL_PATCH
export PreserveLevel, PRESERVE_TIERED_INSTALLED, PRESERVE_TIERED, PRESERVE_ALL_INSTALLED, PRESERVE_ALL, PRESERVE_DIRECT, PRESERVE_SEMVER, PRESERVE_NONE
export Registry, RegistrySpec, Apps

public activate, add, build, compat, develop, free, gc, generate, instantiate,
    pin, precompile, readonly, redo, rm, resolve, status, test, undo, update, why

depots() = Base.DEPOT_PATH
function depots1(depot_list::Union{String, Vector{String}} = depots())
    # Get the first depot from a list, with proper error handling
    if depot_list isa String
        return depot_list
    else
        isempty(depot_list) && Pkg.Types.pkgerror("no depots provided")
        return depot_list[1]
    end
end

function pkg_server()
    server = get(ENV, "JULIA_PKG_SERVER", "https://pkg.julialang.org")
    isempty(server) && return nothing
    startswith(server, r"\w+://") || (server = "https://$server")
    return rstrip(server, '/')
end

logdir(depot = depots1()) = joinpath(depot, "logs")
devdir(depot = depots1()) = get(ENV, "JULIA_PKG_DEVDIR", joinpath(depot, "dev"))
envdir(depot = depots1()) = joinpath(depot, "environments")

function create_cachedir_tag(cache_dir::AbstractString)
    return try
        tag_file = joinpath(cache_dir, "CACHEDIR.TAG")
        if !isfile(tag_file)
            write(tag_file, "Signature: 8a477f597d28d172789f06886806bc55\n# This file is a cache directory tag created by Julia Pkg.\n# See https://bford.info/cachedir/\n")
        end
    catch
        # Ignore errors to avoid failing operations on read-only filesystems
    end
end
const UPDATED_REGISTRY_THIS_SESSION = Ref(false)
const OFFLINE_MODE = Ref(false)
const RESPECT_SYSIMAGE_VERSIONS = Ref(true)
# For globally overriding in e.g. tests
const DEFAULT_IO = Base.ScopedValues.ScopedValue{IO}()

# ScopedValue to track whether we're currently in REPL mode
const IN_REPL_MODE = Base.ScopedValues.ScopedValue{Bool}()

# See discussion in https://github.com/JuliaLang/julia/pull/52249
function unstableio(@nospecialize(io::IO))
    # Needed to prevent specialization https://github.com/JuliaLang/julia/pull/52249#discussion_r1401199265
    _io = Base.inferencebarrier(io)
    return IOContext{IO}(
        _io,
        get(_io, :color, false) ? Base.ImmutableDict{Symbol, Any}(:color, true) : Base.ImmutableDict{Symbol, Any}()
    )
end
stderr_f() = something(Base.ScopedValues.get(DEFAULT_IO), unstableio(stderr))
stdout_f() = something(Base.ScopedValues.get(DEFAULT_IO), unstableio(stdout))
const PREV_ENV_PATH = Ref{String}("")

usable_io(io) = (io isa Base.TTY) || (io isa IOContext{IO} && io.io isa Base.TTY)
can_fancyprint(io::IO) = (usable_io(io)) && (get(ENV, "CI", nothing) != "true")

@static if isdefined(Base, :CancellationRequest)
    # `^C` cancels the scope the evaluation runs in: waits and I/O in that scope throw
    # `Base.CancellationRequest`, also when attempted again, unless cancellation is masked.
    is_interrupt(@nospecialize(e)) = e isa InterruptException || e isa Base.CancellationRequest
    # Call `f(args...)` with cancellation masked, for cleanup that has to complete.
    shield_cancellation(f, args...) = Base.ScopedValues.with(() -> f(args...), Base.CANCEL_TOKEN => nothing)
else
    is_interrupt(@nospecialize(e)) = e isa InterruptException
    shield_cancellation(f, args...) = f(args...)
end

_autoprecompilation_enabled::Bool = true
const _autoprecompilation_enabled_scoped = Base.ScopedValues.ScopedValue{Bool}(true)
autoprecompilation_enabled(state::Bool) = (global _autoprecompilation_enabled = state)
function should_autoprecompile()
    if Base.JLOptions().use_compiled_modules == 1 &&
            _autoprecompilation_enabled &&
            _autoprecompilation_enabled_scoped[] &&
            Base.get_bool_env("JULIA_PKG_PRECOMPILE_AUTO", true)
        return true
    else
        return false
    end
end

"""
    in_repl_mode()

Check if we're currently executing in REPL mode. This is used to determine
whether to show tips in REPL format (`pkg> add Foo`) or API format (`Pkg.add("Foo")`).
"""
in_repl_mode() = @something(Base.ScopedValues.get(IN_REPL_MODE), false)

include("utils.jl")
include("MiniProgressBars.jl")
include("GitTools.jl")
include("PlatformEngines.jl")
include("Versions.jl")
include("Registry/Registry.jl")
include("Types.jl")
include("Resolve/Resolve.jl")
# Resolver.jl, vendored by vendor/update_resolver.sh
include("../vendor/Resolver/src/Resolver.jl")
include("SATResolve.jl")
include("BinaryPlatformsCompat.jl")
include("Artifacts.jl")
const Artifacts = PkgArtifacts
include("Operations.jl")
include("CompiledCaches.jl")
include("API.jl")
include("Apps/Apps.jl")
include("REPLMode/REPLMode.jl")

import .REPLMode: @pkg_str
import .Types: UPLEVEL_MAJOR, UPLEVEL_MINOR, UPLEVEL_PATCH, UPLEVEL_FIXED
import .Types: PKGMODE_MANIFEST, PKGMODE_PROJECT
import .Types: PRESERVE_TIERED_INSTALLED, PRESERVE_TIERED, PRESERVE_ALL_INSTALLED, PRESERVE_ALL, PRESERVE_DIRECT, PRESERVE_SEMVER, PRESERVE_NONE

# Import artifacts API
using .Artifacts, .PlatformEngines


"""
    PackageMode

An enum with the instances

  * `PKGMODE_MANIFEST`
  * `PKGMODE_PROJECT`

Determines if operations should be made on a project or manifest level.
Used as an argument to [`Pkg.rm`](@ref), [`Pkg.update`](@ref) and [`Pkg.status`](@ref).
"""
const PackageMode = Types.PackageMode


"""
    UpgradeLevel

An enum with the instances

  * `UPLEVEL_FIXED`
  * `UPLEVEL_PATCH`
  * `UPLEVEL_MINOR`
  * `UPLEVEL_MAJOR`

Determines how much a package is allowed to be updated.
Used as an argument to  [`PackageSpec`](@ref) or as an argument to [`Pkg.update`](@ref).
"""
const UpgradeLevel = Types.UpgradeLevel

const PreserveLevel = Types.PreserveLevel

# Define new variables so tab completing Pkg. works.
# Those that are also REPL commands get their docstrings from the command declarations
# in REPLMode/command_declarations.jl, see below.
const add = API.add

const precompile = API.precompile

"""
    Pkg.autoprecompilation_enabled(state::Bool)

Enable or disable automatic precompilation for Pkg operations.

When `state` is `true` (default), Pkg operations that modify the project environment
will automatically trigger precompilation of affected packages. When `state` is `false`,
automatic precompilation is disabled and packages will only be precompiled when
explicitly requested via [`Pkg.precompile`](@ref).

This setting affects the global state and persists across Pkg operations in the same
Julia session. It can be used in combination with [`Pkg.precompile`](@ref) do-syntax
for more fine-grained control over when precompilation occurs.

!!! compat "Julia 1.13"
    This function requires at least Julia 1.13.

# Examples
```julia
# Disable automatic precompilation
Pkg.autoprecompilation_enabled(false)
Pkg.add("Example")  # Will not trigger auto-precompilation
Pkg.precompile()    # Manual precompilation

# Re-enable automatic precompilation
Pkg.autoprecompilation_enabled(true)
Pkg.add("AnotherPackage")  # Will trigger auto-precompilation
```

See also [`Pkg.precompile`](@ref).
"""
autoprecompilation_enabled

const rm = API.rm

const why = API.why

const update = API.up

const test = API.test

const gc = API.gc


const build = API.build

const pin = API.pin

const free = API.free


const develop = API.develop

const generate = API.generate

"""
    Pkg.dependencies()::Dict{UUID, PackageInfo}

This feature is considered experimental.

Query the dependency graph of the active project.
The result is a `Dict` that maps a package UUID to a `PackageInfo` struct representing the dependency (a package).

# `PackageInfo` fields

| Field                 | Description                                                                       |
|:------------------    |:----------------------------------------------------------------------------------|
| `name`                | The name of the package                                                           |
| `version`             | The version of the package (this is `Nothing` for stdlibs)                        |
| `tree_hash`           | A file hash of the package directory tree                                         |
| `is_direct_dep`       | The package is a direct dependency                                                |
| `is_pinned`           | Whether a package is pinned                                                       |
| `is_tracking_path`    | Whether a package is tracking a path                                              |
| `is_tracking_repo`    | Whether a package is tracking a repository                                        |
| `is_tracking_registry`| Whether a package is being tracked by registry i.e. not by path nor by repository |
| `git_revision`        | The git revision when tracking by repository                                      |
| `git_source`          | The git source when tracking by repository                                        |
| `source`              | The directory containing the source code for that package                         |
| `dependencies`        | The dependencies of that package as a vector of UUIDs                             |
"""
const dependencies = API.dependencies

"""
    Pkg.project()::ProjectInfo

This feature is considered experimental.

Request a `ProjectInfo` struct which contains information about the active project.

# `ProjectInfo` fields

| Field          | Description                                                                                 |
|:---------------|:--------------------------------------------------------------------------------------------|
| `name`         | The project's name                                                                          |
| `uuid`         | The project's UUID                                                                          |
| `version`      | The project's version                                                                       |
| `ispackage`    | Whether the project is a package (has a name and uuid)                                      |
| `dependencies` | The project's direct dependencies as a `Dict` which maps dependency name to dependency UUID |
| `path`         | The location of the project file which defines the active project                           |
"""
const project = API.project

const instantiate = API.instantiate

const resolve = API.resolve

const status = API.status

const compat = API.compat

const activate = API.activate

"""
    Pkg.offline(b::Bool=true)

Enable (`b=true`) or disable (`b=false`) offline mode.

In offline mode Pkg tries to do as much as possible without connecting
to internet. For example, when adding a package Pkg only considers
versions that are already downloaded in version resolution.

To work in offline mode across Julia sessions you can set the environment
variable `JULIA_PKG_OFFLINE` to `"true"` before starting Julia.
"""
offline(b::Bool = true) = (OFFLINE_MODE[] = b; nothing)

"""
    Pkg.respect_sysimage_versions(b::Bool=true)

Enable (`b=true`) or disable (`b=false`) respecting versions that are in the
sysimage (enabled by default).

If this option is enabled, Pkg will only install packages that have been put into the sysimage
(e.g. via PackageCompiler) at the version of the package in the sysimage.
Also, trying to add a package at a URL or `develop` a package that is in the sysimage
will error.
"""
respect_sysimage_versions(b::Bool = true) = (RESPECT_SYSIMAGE_VERSIONS[] = b; nothing)

"""
    PackageSpec(name::String, [uuid::UUID, version::VersionNumber])
    PackageSpec(; name, url, path, subdir, rev, version, mode, level)

A `PackageSpec` is a representation of a package with various metadata.
This includes:

  * The `name` of the package.
  * The package's unique `uuid`.
  * A `version` (for example when adding a package). When upgrading, can also be an instance of
    the enum [`UpgradeLevel`](@ref). If the version is given as a `String` this means that unspecified versions
    are "free", for example `version="0.5"` allows any version `0.5.x` to be installed. If given as a `VersionNumber`,
    the exact version is used, for example `version=v"0.5.3"`.
  * A `url` and an optional git `rev`ision. `rev` can be a branch name or a git commit SHA1.
  * A local `path`. This is equivalent to using the `url` argument but can be more descriptive.
  * A `subdir` which can be used when adding a package that is not in the root of a repository.

Most functions in Pkg take a `Vector` of `PackageSpec` and do the operation on all the packages
in the vector.

Many functions that take a `PackageSpec` or a `Vector{PackageSpec}` can be called with a more concise notation with `NamedTuple`s.
For example, `Pkg.add` can be called either as the explicit or concise versions as:

| Explicit                                                            | Concise                                        |
|:--------------------------------------------------------------------|:-----------------------------------------------|
| `Pkg.add(PackageSpec(name="Package"))`                              | `Pkg.add(name = "Package")`                    |
| `Pkg.add(PackageSpec(url="www.myhost.com/MyPkg")))`                 | `Pkg.add(url="www.myhost.com/MyPkg")`                    |
|` Pkg.add([PackageSpec(name="Package"), PackageSpec(path="/MyPkg"])` | `Pkg.add([(;name="Package"), (;path="/MyPkg")])`|

Below is a comparison between the REPL mode and the functional API:

| `REPL`               | `API`                                                 |
|:---------------------|:------------------------------------------------------|
| `Package`            | `PackageSpec("Package")`                              |
| `Package@0.2`        | `PackageSpec(name="Package", version="0.2")`          |
| -                    | `PackageSpec(name="Package", version=v"0.2.1")`       |
| `Package=a67d...`    | `PackageSpec(name="Package", uuid="a67d...")`         |
| `Package#master`     | `PackageSpec(name="Package", rev="master")`           |
| `local/path#feature` | `PackageSpec(path="local/path"; rev="feature")`       |
| `www.mypkg.com`      | `PackageSpec(url="www.mypkg.com")`                    |
| `--major Package`    | `PackageSpec(name="Package", version=UPLEVEL_MAJOR)` |

"""
const PackageSpec = Types.PackageSpec

"""
    setprotocol!(;
        domain::AbstractString = "github.com",
        protocol::Union{Nothing, AbstractString}=nothing
    )

Set the protocol used to access hosted packages when `add`ing a url or `develop`ing a package.
Defaults to delegating the choice to the package developer (`protocol === nothing`).
Other choices for `protocol` are `"https"` or `"git"`.

# Examples
```julia-repl
julia> Pkg.setprotocol!(domain = "github.com", protocol = "ssh")

# Use HTTPS for GitHub (default, good for most users)
julia> Pkg.setprotocol!(domain = "github.com", protocol = "https")

# Reset to default (let package developer decide)
julia> Pkg.setprotocol!(domain = "github.com", protocol = nothing)

# Set protocol for custom domain without specifying protocol
julia> Pkg.setprotocol!(domain = "gitlab.mycompany.com")

# Use Git protocol for a custom domain
julia> Pkg.setprotocol!(domain = "gitlab.mycompany.com", protocol = "git")
```
"""
const setprotocol! = API.setprotocol!

const undo = API.undo

const redo = API.redo

"""
    RegistrySpec(name::String)
    RegistrySpec(; name, uuid, url, path)

A `RegistrySpec` is a representation of a registry with various metadata, much like
[`PackageSpec`](@ref).
This includes:

  * The `name` of the registry.
  * The registry's unique `uuid`.
  * The `url` to the registry.
  * A local `path`.

Most registry functions in Pkg take a `Vector` of `RegistrySpec` and do the operation
on all the registries in the vector.

Many functions that take a `RegistrySpec` can be called with a more concise notation with keyword arguments.
For example, `Pkg.Registry.add` can be called either as the explicit or concise versions as:

| Explicit                                                            | Concise                                        |
|:--------------------------------------------------------------------|:-----------------------------------------------|
| `Pkg.Registry.add(RegistrySpec(name="General"))`                                        | `Pkg.Registry.add(name = "General")`                                      |
| `Pkg.Registry.add(RegistrySpec(url="https://github.com/JuliaRegistries/General.git")))` | `Pkg.Registry.add(url = "https://github.com/JuliaRegistries/General.git")`|

Below is a comparison between the REPL mode and the functional API::

| `REPL`               | `API`                                             |
|:---------------------|:--------------------------------------------------|
| `MyRegistry`         | `RegistrySpec("MyRegistry")`                      |
| `MyRegistry=a67d...` | `RegistrySpec(name="MyRegistry", uuid="a67d...")` |
| `local/path`         | `RegistrySpec(path="local/path")`                 |
| `www.myregistry.com` | `RegistrySpec(url="www.myregistry.com")`          |
"""
const RegistrySpec = Registry.RegistrySpec

"""
    is_manifest_current(path::AbstractString)

Returns whether the manifest for the project at `path` was resolved from the current project file.
For instance, if the project had compat entries changed, but the manifest wasn't re-resolved, this would return false.
It also returns false when a package tracked by path (e.g. a developed package) changed its dependencies,
or has compat entries that the versions in the manifest do not satisfy.

If the manifest doesn't have the project hash recorded, or if there is no manifest file, `nothing` is returned.

This function can be used in tests to verify that the manifest is synchronized with the project file:

```julia
using Pkg, Test
@test Pkg.is_manifest_current(pwd())  # Check current project
@test Pkg.is_manifest_current("/path/to/project")  # Check specific project
```
"""
const is_manifest_current = API.is_manifest_current

"""
    readonly([state::Bool], [ctx::Context])

Get or set the readonly state of the current environment.

# Examples
```julia-repl
julia> Pkg.readonly()  # check current readonly state
false

julia> Pkg.readonly(true)  # enable readonly mode
false  # returns previous state

julia> Pkg.readonly()
true

julia> Pkg.readonly(false)  # disable readonly mode
true
```
"""
const readonly = API.readonly

# Attach the docstrings generated from the command declarations to the API functions
let file = Symbol(joinpath(@__DIR__, "REPLMode", "command_declarations.jl"))
    for specs in values(REPLMode.SPECS), spec in unique(values(specs))
        spec.api_doc === nothing && continue
        mod, name = REPLMode.api_binding(spec.api)
        Core.eval(mod, Expr(:macrocall, GlobalRef(Core, Symbol("@doc")), LineNumberNode(1, file), spec.api_doc, name))
    end
end

function __init__()
    OFFLINE_MODE[] = Base.get_bool_env("JULIA_PKG_OFFLINE", false)
    _auto_gc_enabled[] = Base.get_bool_env("JULIA_PKG_GC_AUTO", true)
    return nothing
end

################
# Deprecations #
################

function installed()
    @warn "`Pkg.installed()` is deprecated. Use `Pkg.dependencies()` instead." maxlog = 1
    deps = dependencies()
    installs = Dict{String, VersionNumber}()
    for (uuid, dep) in deps
        dep.is_direct_dep || continue
        dep.version === nothing && continue
        installs[dep.name] = dep.version::VersionNumber
    end
    return installs
end

function dir(pkg::String, paths::AbstractString...)
    @warn "`Pkg.dir(pkgname, paths...)` is deprecated; instead, do `import $pkg; joinpath(dirname(pathof($pkg)), \"..\", paths...)`." maxlog = 1
    pkgid = Base.identify_package(pkg)
    pkgid === nothing && return nothing
    path = Base.locate_package(pkgid)
    path === nothing && return nothing
    return abspath(path, "..", "..", paths...)
end

###########
# AUTO GC #
###########

const DEPOT_LAST_GC_TIMESTAMPS = Dict{String, Float64}()
const _auto_gc_enabled = Ref{Bool}(true)

# Marker file whose mtime records when `Pkg.gc` last ran in `depot`
last_gc_path(depot::String) = joinpath(logdir(depot), "last_gc")

function record_gc(depot::String)
    path = last_gc_path(depot)
    try
        mkpath(dirname(path))
        touch(path)
    catch
        # e.g. read-only depot
    end
    return
end

function _auto_gc(ctx::Types.Context)
    if !_auto_gc_enabled[]
        return
    end

    # If we don't know the last time this depot was GC'ed (because this is the
    # first time we've looked this session), or it looks like we might want to
    # collect; let's go ahead and hit the filesystem to find the mtime of the
    # `last_gc` file, which tells us how long since the last time we GC'ed.
    depot = depots1()
    delay_secs = Second(Day(7)).value  # Run auto-GC at most once every 7 days
    curr_time = time()
    if curr_time - get(DEPOT_LAST_GC_TIMESTAMPS, depot, 0.0) >= delay_secs
        last_gc = mtime(last_gc_path(depot))
        if last_gc == 0.0
            # No record (new depot, or last GC'ed by an older Pkg): start the clock now
            record_gc(depot)
            last_gc = curr_time
        end
        DEPOT_LAST_GC_TIMESTAMPS[depot] = last_gc
    end

    return if curr_time - DEPOT_LAST_GC_TIMESTAMPS[depot] > delay_secs
        printpkgstyle(ctx.io, :Info, "We haven't cleaned this depot up for a bit, running Pkg.gc()...", color = Base.info_color())
        try
            Pkg.gc(ctx)
            DEPOT_LAST_GC_TIMESTAMPS[depot] = curr_time
        catch ex
            @error("GC failed", exception = ex)
        end
    end
end


##################
# Precompilation #
##################

function _auto_precompile(ctx::Types.Context, pkgs::Vector{PackageSpec} = PackageSpec[]; warn_loaded = true, already_instantiated = false, workspace = false)
    return if should_autoprecompile()
        # Auto precompile runs in foreground with detachable support
        Pkg.precompile(ctx, pkgs; internal_call = true, warn_loaded = warn_loaded, already_instantiated = already_instantiated, workspace = workspace)
    end
end

include("precompile.jl")

# Reset globals that might have been mutated during precompilation.
Pkg.UPDATED_REGISTRY_THIS_SESSION[] = false
PREV_ENV_PATH[] = ""
Types.STDLIB[] = nothing
empty!(Registry.REGISTRY_CACHE)
empty!(API.undo_entries)
API.saved_initial_snapshot[] = false

end # module
