# `PSA[k => v, ...]` builds a `Vector{Pair{Symbol, Any}}` without specializing on the
# types of the entries, as a typed array literal would for every declaration.
struct PSABuilder end
const PSA = PSABuilder()
function Base.getindex(::PSABuilder, @nospecialize(xs::Pair...))
    v = Vector{Pair{Symbol, Any}}(undef, length(xs))
    for i in 1:length(xs)
        x = xs[i]
        v[i] = Pair{Symbol, Any}(getfield(x, :first)::Symbol, getfield(x, :second))
    end
    return v
end

# Each command is documented once, in `:doc`, from which both the help of the REPL command
# (`pkg> ?add`) and the docstring of its API function (`Pkg.add`) are generated, see
# `command_docs.jl`. A `:doc` is a list of Markdown strings:
#
# - `:repl => "..."` is only in the REPL help and `:api => "..."` only in the API docstring.
#   They are used for the synopsis and the signature, for examples, and for what only
#   exists in one of the two (e.g. keyword arguments without an option).
# - A plain string is in both. It is written in terms of the REPL mode and translated for
#   the API docstring, using the `:option_spec` of the command:
#
#       `--workspace`, `-m`/`--manifest`  ->  `workspace=true`, `mode=PKGMODE_MANIFEST`
#       `--preserve=all`, `--preserve`    ->  `preserve=PRESERVE_ALL`, `preserve`
#       `pkg> update`, `pkg> ?update`     ->  [`Pkg.update`](@ref)
#       `pkg> status --outdated`          ->  `Pkg.status(outdated=true)`
#
#   For this an option has to be a code span of its own.

compound_declarations = [
    "package" => CommandDeclaration[
        PSA[
            :name => "test",
            :api => API.test,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :arg_parser => parse_package,
            :option_spec => [
                PSA[:name => "coverage", :api => :coverage => true],
            ],
            :completions => :complete_test_packages,
            :description => "run tests for packages",
            :doc => [
                :repl => """
                        test [--coverage] [pkg[=uuid]] ...
                    """,
                :api => """
                        Pkg.test(; kwargs...)
                        Pkg.test(pkg::Union{String, Vector{String}}; kwargs...)
                        Pkg.test(pkgs::Union{PackageSpec, Vector{PackageSpec}}; kwargs...)
                    """,
                """
                Run the `test/runtests.jl` file of each of the given packages. If no packages are given, the active
                project is tested, which then needs to be a package. With `--coverage`, coverage statistics are
                generated for the tested package.
                """,
                :api => """
                    **Keyword arguments:**
                      - `coverage::Union{Bool,String}=false`: generate coverage statistics for the tested package.
                        A string is passed directly to `--code-coverage` in the test process, so e.g. `"user"` covers all user code.
                      - `allow_reresolve::Bool=true`: allow Pkg to reresolve the package versions in the test environment.
                      - `julia_args::Union{Cmd, Vector{String}}`: options passed to the test process.
                      - `test_args::Union{Cmd, Vector{String}}`: test arguments (`ARGS`) available in the test process.
                    """,
                """
                The tests are run in a temporary environment that also includes the test-specific dependencies
                of the package. These are declared either in a `test/Project.toml` file or in the `[extras]`
                section together with a `test` target in the project file of the package:

                ```toml
                [extras]
                Test = "8dfed614-e22c-5e08-85e1-65c5234f0b40"

                [targets]
                test = ["Test"]
                ```

                The versions of the dependencies in the active project are used in the test environment, unless
                they are incompatible with the test-specific dependencies, in which case a feasible set of versions
                is resolved.
                """,
                :api => """
                    With `allow_reresolve=false` an error is thrown instead.
                    """,
                """
                The tests are executed in a new process with the same `check-bounds`, `inline`, `track-allocation` and
                `color` settings as the current Julia session, with `--depwarn=yes` (unless the session uses
                `--depwarn=error`), `--warn-overwrite=yes`, and with `--startup-file=no` unless julia is started with
                `--startup-file=yes`. Inlining can be disabled, for better coverage accuracy, by starting julia with
                `--inline=no`.
                """,
                :api => """
                    Options in `julia_args` take precedence over the ones above, e.g.

                    ```julia
                    Pkg.test("foo"; julia_args=["--inline=no", "--warn-overwrite=no"])
                    ```

                    The arguments in `test_args` are available as `ARGS` in the tests and can for example be used to
                    enable optional tests:
                    ```julia
                    if "--extended" in ARGS
                        @test some_function()
                    end
                    ```
                    which are then run with
                    ```julia
                    Pkg.test("foo"; test_args=["--extended"])
                    ```

                    !!! compat "Julia 1.9"
                        `allow_reresolve` and passing a string to `coverage` require at least Julia 1.9.
                    """,
            ],
        ],
        PSA[
            :name => "help",
            :short_name => "?",
            :api => identity, # dummy API function
            :arg_count => 0 => Inf,
            :arg_parser => ((x, y) -> x),
            :completions => :complete_help,
            :description => "show this message",
            :doc => [
                """
                    [?|help]

                List available commands along with short descriptions.

                    [?|help] cmd

                If `cmd` is a partial command, display help for all subcommands.
                If `cmd` is a full command, display help for `cmd`.
                """,
            ],
        ],
        PSA[
            :name => "instantiate",
            :api => API.instantiate,
            :option_spec => [
                PSA[:name => "project", :short_name => "p", :api => :manifest => false],
                PSA[:name => "manifest", :short_name => "m", :api => :manifest => true],
                PSA[:name => "verbose", :short_name => "v", :api => :verbose => true],
                PSA[:name => "workspace", :api => :workspace => true],
                PSA[:name => "julia_version_strict", :api => :julia_version_strict => true],
                PSA[:name => "update_on_mismatch", :short_name => "u", :api => :update_on_mismatch => true],
            ],
            :description => "downloads all the dependencies for the project",
            :doc => [
                :repl => """
                        instantiate [-v|--verbose] [--workspace] [--julia_version_strict] [-u|--update_on_mismatch] [-m|--manifest|-p|--project]
                    """,
                :api => """
                        Pkg.instantiate(; manifest=nothing, verbose=false, workspace=false, julia_version_strict=false, update_on_mismatch=false, io::IO=stderr)
                    """,
                """
                Download and install the dependencies of the active project at the versions recorded in its manifest.
                Only the packages that the active project depends on, directly or indirectly, are installed. For a
                project in a workspace this can be far fewer than the packages in the manifest, which is shared by
                the whole workspace. With `--workspace`, the dependencies of all the projects in the workspace are installed.

                If there is no manifest, the dependencies are resolved from the project file, as by `pkg> update`,
                and a manifest is written. With `-p`/`--project` this is done even if a manifest exists, and
                with `-m`/`--manifest` it is an error if there is no manifest. If there is a manifest but no project
                file, a project file with all the packages in the manifest as dependencies is created.

                The manifest is used as it is and is not resolved again. A warning is shown if the dependencies or
                compat entries of the project have changed since the manifest was resolved (it is an error if a
                dependency of the project is missing from the manifest); use `pkg> resolve` to bring the manifest up
                to date. A warning is also shown if the manifest was resolved with another minor version of Julia,
                which `--julia_version_strict` turns into an error.

                With `-u`/`--update_on_mismatch`, a manifest that does not match the project or the Julia version is
                not used. The environment is updated instead, as by `pkg> update`. This is meant for tooling
                environments where any set of versions compatible with the project will do.

                With `-v`/`--verbose`, the output of build scripts is printed instead of written to the `build.log` files.

                After packages have been installed the project is precompiled, see `pkg> ?precompile`.

                !!! compat "Julia 1.12"
                    `--julia_version_strict` requires at least Julia 1.12.

                !!! compat "Julia 1.14"
                    `-u`/`--update_on_mismatch` requires at least Julia 1.14.
                """,
            ],
        ],
        PSA[
            :name => "remove",
            :short_name => "rm",
            :api => API.rm,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :arg_parser => parse_package,
            :option_spec => [
                PSA[:name => "project", :short_name => "p", :api => :mode => PKGMODE_PROJECT],
                PSA[:name => "manifest", :short_name => "m", :api => :mode => PKGMODE_MANIFEST],
                PSA[:name => "all", :api => :all_pkgs => true],
            ],
            :completions => :complete_installed_packages,
            :description => "remove packages from project or manifest",
            :doc => [
                :repl => """
                        [rm|remove] [-p|--project] pkg[=uuid] ...
                        [rm|remove] -m|--manifest pkg[=uuid] ...
                        [rm|remove] [-p|--project|-m|--manifest] --all
                    """,
                :api => """
                        Pkg.rm(pkg::Union{String, Vector{String}}; mode::PackageMode = PKGMODE_PROJECT)
                        Pkg.rm(pkg::Union{PackageSpec, Vector{PackageSpec}}; mode::PackageMode = PKGMODE_PROJECT)
                        Pkg.rm(; all_pkgs::Bool, mode::PackageMode = PKGMODE_PROJECT)
                    """,
                """
                Remove packages from the project (`-p`/`--project`, the default). A removed package stays in the
                manifest if some other package in the project depends on it, and packages that are no longer needed
                by the project are removed from the manifest.

                With `-m`/`--manifest`, the packages are removed from the manifest together with all the packages
                that depend on them, directly or indirectly, including those in the project.

                With `--all`, all packages are removed.
                """,
                :repl => """
                    A name can only refer to one package in a project, but in the manifest a `uuid` may be needed to tell
                    packages with the same name apart.
                    """,
                :api => """
                    See also [`PackageSpec`](@ref), [`PackageMode`](@ref).
                    """,
            ],
        ],
        PSA[
            :name => "add",
            :api => API.add,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :arg_parser => parse_add,
            :option_spec => [
                PSA[:name => "preserve", :takes_arg => true, :api => :preserve => do_preserve],
                PSA[:name => "weak", :short_name => "w", :api => :target => :weakdeps],
                PSA[:name => "extra", :short_name => "e", :api => :target => :extras],
                PSA[:name => "from", :api => :from => true],
                PSA[:name => "lazy", :api => :lazy => true],
            ],
            :completions => :complete_add_dev,
            :description => "add packages to project",
            :doc => [
                :repl => """
                        add [--preserve=<opt>] [-w|--weak] [-e|--extra] [--lazy] pkg[=uuid] [@version] [#rev] ...
                        add [--preserve=<opt>] [-w|--weak] [-e|--extra] [--lazy] --from env ...
                    """,
                :api => """
                        Pkg.add(pkg::Union{String, Vector{String}}; preserve=PRESERVE_TIERED, target::Symbol=:deps, prefer_loaded_versions::Bool=Pkg.in_repl_mode(), lazy::Bool=false)
                        Pkg.add(pkg::Union{PackageSpec, Vector{PackageSpec}}; preserve=PRESERVE_TIERED, target::Symbol=:deps, prefer_loaded_versions::Bool=Pkg.in_repl_mode(), lazy::Bool=false)
                        Pkg.add(; from::Union{String, Vector{String}}, kwargs...)
                    """,
                """
                Add packages to the active project. They can then be loaded with `import` and `using` in the Julia
                REPL and, if the project is a package, in that package.

                If the project is a package (it has both a `name` and a `uuid`), compat entries with the added
                version as lower bound are added automatically.

                With `-w`/`--weak` the packages are added as weak dependencies (the `[weakdeps]` section) and with
                `-e`/`--extra` as extras (the `[extras]` section).
                """,
                :repl => """
                    If `pkg` could refer to multiple packages, `uuid` tells them apart. `@version` restricts the versions
                    to add and is of the form `@1`, `@1.2` or `@1.2.3`, allowing any version with a matching prefix, or a
                    range such as `@1.2-3.4.5`. A git revision to track is given by `#branch` or `#commit`.

                    `pkg` can also be the URL or the local path of a git repository, which the project then tracks. If the
                    package is not at the top of the repository, the subdirectory is given as `path:subdir/path`.
                    """,
                :api => """
                    A version or a git repository to track is given with a [`PackageSpec`](@ref), see the examples below.
                    A local path needs to be a git repository.
                    """,
                """
                ## Adding the dependencies of another environment
                """,
                :repl => """
                    With `--from`, each argument names another environment instead of a package.
                    """,
                :api => """
                    The `from` keyword argument names other environments and can be combined with packages given
                    positionally.
                    """,
                """
                An environment is given as `@name` for a shared environment (e.g. `@v1.13`), as the path to a
                `Project.toml`, or as a directory containing one. The direct dependencies of the environments are
                added and resolved afresh for the active environment, which makes it easy to populate a new default
                environment from the one of the previous Julia version. Packages that track a git repository in the
                source environment keep tracking it. Packages that track a path (see `pkg> develop`) are
                skipped with a warning.

                ## Loaded versions

                In the Pkg REPL mode, the versions of packages (and their dependencies) that are already loaded in the
                Julia session are preferred, since code using them is already running. Use `pkg> update` afterwards to
                get the latest compatible versions. When `Pkg.add` is called from code the default is the opposite:
                versions are resolved independently of what is loaded, which is more reproducible.
                """,
                :api => """
                    Pass `prefer_loaded_versions=true`/`false` to override the default.
                    """,
                """
                ## Lazy

                With `--lazy`, dependencies are resolved and the project and manifest are updated, but nothing new
                is installed: the result is the same as copying in the project and manifest from elsewhere. The
                manifest is the same as without `--lazy`. The manifest records information (such as extensions) from
                the project file of each package. For a package version that is already in the manifest that
                information is reused. For other versions the source of the package is downloaded to a temporary
                directory to read the project file, and then discarded. Packages from a git repository are the
                exception: they are checked out into the depot, so they and their dependencies are installed fully.
                Use `pkg> instantiate` to finish installing. The same option is accepted by `pkg> update` and `pkg>
                resolve`.

                ## Resolution tiers

                The versions of the packages in the environment are resolved using a tiered algorithm, where
                `--preserve` selects a specific tier. The tiers are, in order of strictness:

                | Tier                          | Description                                                                        |
                |:------------------------------|:-----------------------------------------------------------------------------------|
                | `--preserve=installed`        | Like `--preserve=all` and only add versions that are already installed             |
                | `--preserve=all`              | Preserve the state of all existing dependencies (including recursive dependencies) |
                | `--preserve=direct`           | Preserve the state of all existing direct dependencies                             |
                | `--preserve=semver`           | Preserve semver-compatible versions of direct dependencies                         |
                | `--preserve=none`             | Do not attempt to preserve any version information                                 |
                | `--preserve=tiered_installed` | Like `--preserve=tiered` except that `--preserve=installed` is tried first         |
                | `--preserve=tiered`           | Use the strictest tier from `--preserve=all` to `--preserve=none` that resolves (this is the default) |

                To make `--preserve=tiered_installed` the default, set the environment variable
                `JULIA_PKG_PRESERVE_TIERED_INSTALLED` to `true`.

                After the installation of new packages the project is precompiled, see `pkg> ?precompile`.
                With `--preserve=installed` the added packages are likely to already be precompiled. If not, either this
                combination of package versions has not been precompiled before, or the precompile cache has been
                deleted by the LRU cache storage (see `JULIA_MAX_NUM_PRECOMPILE_FILES`).

                !!! compat "Julia 1.9"
                    `--preserve=installed` and `--preserve=tiered_installed` require at least Julia 1.9.

                !!! compat "Julia 1.11"
                    `-w`/`--weak` and `-e`/`--extra` require at least Julia 1.11.

                !!! compat "Julia 1.14"
                    `--lazy` and adding from another environment require at least Julia 1.14.
                """,
                :api => """
                    !!! compat "Julia 1.13"
                        The `prefer_loaded_versions` keyword argument requires at least Julia 1.13.

                    # Examples
                    ```julia
                    Pkg.add("Example") # Add a package from registry
                    Pkg.add("Example", target=:weakdeps) # Add a package as a weak dependency
                    Pkg.add("Example", target=:extras) # Add a package to the `[extras]` list
                    Pkg.add("Example"; prefer_loaded_versions=true) # Prefer the version of Example already loaded in this session, if any
                    Pkg.add("Example"; lazy=true) # Update the project and manifest without installing anything
                    Pkg.add("Example"; preserve=Pkg.PRESERVE_ALL) # Add the `Example` package and strictly preserve existing dependencies
                    Pkg.add(name="Example", version="0.3") # Specify version; latest release in the 0.3 series
                    Pkg.add(name="Example", version="0.3.1") # Specify version; exact release
                    Pkg.add(url="https://github.com/JuliaLang/Example.jl", rev="master") # From url to remote gitrepo
                    Pkg.add(url="/remote/mycompany/juliapackages/OurPackage") # From path to local gitrepo
                    Pkg.add(url="https://github.com/Company/MonoRepo", subdir="juliapkgs/Package.jl") # With subdir
                    Pkg.add(from="@v1.13") # Add the dependencies of the `v1.13` shared environment
                    Pkg.add(from="~/myproject/Project.toml") # Add the dependencies of another project
                    ```

                    See also [`PackageSpec`](@ref), [`Pkg.develop`](@ref).
                    """,
                :repl => """
                    **Examples**
                    ```
                    pkg> add Example
                    pkg> add --preserve=all Example
                    pkg> add --weak Example
                    pkg> add --extra Example
                    pkg> add --lazy Example
                    pkg> add Example@0.5
                    pkg> add Example#master
                    pkg> add Example#c37b675
                    pkg> add https://github.com/JuliaLang/Example.jl#master
                    pkg> add git@github.com:JuliaLang/Example.jl.git
                    pkg> add "git@github.com:JuliaLang/Example.jl.git"#master
                    pkg> add https://github.com/Company/MonoRepo:juliapkgs/Package.jl
                    pkg> add Example=7876af07-990d-54b4-ab0e-23690620f79a
                    pkg> add --from @v1.13
                    pkg> add --from ~/myproject/Project.toml
                    ```
                    """,
            ],
        ],
        PSA[
            :name => "develop",
            :short_name => "dev",
            :api => API.develop,
            :should_splat => false,
            :arg_count => 1 => Inf,
            :arg_parser => ((x, y) -> parse_package(x, y; add_or_dev = true)),
            :option_spec => [
                PSA[:name => "local", :api => :shared => false],
                PSA[:name => "shared", :api => :shared => true],
                PSA[:name => "preserve", :takes_arg => true, :api => :preserve => do_preserve],
            ],
            :completions => :complete_add_dev,
            :description => "clone the full package repo locally for development",
            :doc => [
                :repl => """
                        [dev|develop] [--preserve=<opt>] [--shared|--local] pkg[=uuid] ...
                        [dev|develop] [--preserve=<opt>] path
                    """,
                :api => """
                        Pkg.develop(pkg::Union{String, Vector{String}}; shared::Bool=true, preserve=PRESERVE_TIERED, io::IO=stderr)
                        Pkg.develop(pkgs::Union{PackageSpec, Vector{PackageSpec}}; shared::Bool=true, preserve=PRESERVE_TIERED, io::IO=stderr)
                    """,
                """
                Make packages available for development by tracking them by path.

                If a package is given as an existing local path, that path is tracked. If it is given by name or by
                URL, a full git clone of it is made and tracked, or an existing clone is used if there already is
                one. With `--shared` (the default) the clone is in the directory given by the environment variable
                `JULIA_PKG_DEVDIR`, which defaults to the `dev` directory of the first depot (usually
                `~/.julia/dev`). With `--local` it is in a `dev` directory in the active project.

                Developing a package is undone by `pkg> free`.

                The `--preserve` tiers of `pkg> add` are also available here.
                """,
                :api => """
                    # Examples
                    ```julia
                    # By name
                    Pkg.develop("Example")

                    # By url
                    Pkg.develop(url="https://github.com/JuliaLang/Compat.jl")

                    # By path
                    Pkg.develop(path="MyJuliaPackages/Package.jl")

                    # Clone into the `dev` directory of the active project
                    Pkg.develop("Example"; shared=false)
                    ```

                    See also [`PackageSpec`](@ref).
                    """,
                :repl => """
                    **Examples**
                    ```
                    pkg> develop Example
                    pkg> develop https://github.com/JuliaLang/Example.jl
                    pkg> develop ~/mypackages/Example
                    pkg> develop --local Example
                    ```
                    """,
            ],
        ],
        PSA[
            :name => "free",
            :api => API.free,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :option_spec => [
                PSA[:name => "all", :api => :all_pkgs => true],
                PSA[:name => "workspace", :api => :workspace => true],
            ],
            :arg_parser => parse_package,
            :completions => :complete_fixed_packages,
            :description => "undoes a `pin`, `develop`, or stops tracking a repo",
            :doc => [
                :repl => """
                        free pkg[=uuid] ...
                        free [--workspace] --all
                    """,
                :api => """
                        Pkg.free(pkg::Union{String, Vector{String}}; io::IO=stderr)
                        Pkg.free(pkgs::Union{PackageSpec, Vector{PackageSpec}}; io::IO=stderr)
                        Pkg.free(; all_pkgs::Bool, workspace::Bool=false, io::IO=stderr)
                    """,
                """
                Free packages. If a package is pinned, the pin is removed so that it can be upgraded and downgraded
                again. Otherwise, if it tracks a path or a repository (see `pkg> develop` and `pkg> add`), it goes
                back to tracking registered versions, which requires it to be registered.

                With `--all`, all packages in the manifest are freed, including indirect dependencies. In a
                workspace the manifest is shared by all the projects, so `--workspace` makes no difference.
                """,
                :api => """
                    !!! compat "Julia 1.7"
                        The `all_pkgs` keyword argument requires at least Julia 1.7.

                    # Examples
                    ```julia
                    # Free a single package (remove pin or stop tracking path)
                    Pkg.free("Package")

                    # Free multiple packages
                    Pkg.free(["PackageA", "PackageB"])

                    # Free all packages in the manifest
                    Pkg.free(all_pkgs = true)
                    ```
                    """,
                :repl => """
                    **Examples**
                    ```
                    pkg> free Example
                    pkg> free --all
                    ```
                    """,
            ],
        ],
        PSA[
            :name => "why",
            :api => API.why,
            :should_splat => false,
            :arg_count => 1 => 1,
            :option_spec => [
                PSA[:name => "workspace", :api => :workspace => true],
                PSA[:name => "forward", :short_name => "f", :api => :forward => true],
            ],
            :arg_parser => parse_package,
            :completions => :complete_all_installed_packages,
            :description => "shows why a package is in the manifest",
            :doc => [
                :repl => """
                        why [--workspace] [-f|--forward] pkg[=uuid] ...
                    """,
                :api => """
                        Pkg.why(pkg::Union{String, Vector{String}}; workspace::Bool=false, forward::Bool=false)
                        Pkg.why(pkg::Union{PackageSpec, Vector{PackageSpec}}; workspace::Bool=false, forward::Bool=false)
                    """,
                """
                Show why packages are in the manifest. The output is a tree with the package at the root and the
                packages that depend on it below, down to the direct dependencies of the project, which are
                highlighted. With `-f`/`--forward` the tree is instead printed top-down: the direct dependencies
                are the roots and only the paths that lead to the package are shown. The arrows on the tree
                branches point from a package to the package it depends on. A subtree that has already been shown
                elsewhere in the tree is marked with `(*)` and not repeated.

                With `--workspace`, the dependencies of all the projects in the workspace are considered and not
                only those of the active project.

                !!! compat "Julia 1.9"
                    This requires at least Julia 1.9.
                """,
            ],
        ],
        PSA[
            :name => "pin",
            :api => API.pin,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :option_spec => [
                PSA[:name => "all", :api => :all_pkgs => true],
                PSA[:name => "workspace", :api => :workspace => true],
            ],
            :arg_parser => parse_package,
            :completions => :complete_installed_packages,
            :description => "pins the version of packages",
            :doc => [
                :repl => """
                        pin pkg[=uuid][@version] ...
                        pin [--workspace] --all
                    """,
                :api => """
                        Pkg.pin(pkg::Union{String, Vector{String}}; io::IO=stderr)
                        Pkg.pin(pkgs::Union{PackageSpec, Vector{PackageSpec}}; io::IO=stderr)
                        Pkg.pin(; all_pkgs::Bool, workspace::Bool=false, io::IO=stderr)
                    """,
                """
                Pin packages to the given version, or to their current version if no version is given. A pinned
                package keeps its version: it is not upgraded or downgraded by other commands. A package that tracks
                a path or a repository keeps tracking it but is not updated from there. Use `pkg> free` to remove
                the pin. Pinned packages are marked with `⚲` in the status output.

                With `--all`, all packages in the manifest are pinned, including indirect dependencies. In a
                workspace the manifest is shared by all the projects, so `--workspace` makes no difference.
                """,
                :api => """
                    !!! compat "Julia 1.7"
                        The `all_pkgs` keyword argument requires at least Julia 1.7.

                    # Examples
                    ```julia
                    # Pin a package to its current version
                    Pkg.pin("Example")

                    # Pin a package to a specific version
                    Pkg.pin(name="Example", version="0.3.1")

                    # Pin all packages in the manifest
                    Pkg.pin(all_pkgs = true)
                    ```
                    """,
                :repl => """
                    **Examples**
                    ```
                    pkg> pin Example
                    pkg> pin Example@0.5.0
                    pkg> pin Example=7876af07-990d-54b4-ab0e-23690620f79a@0.5.0
                    pkg> pin --all
                    ```
                    """,
            ],
        ],
        PSA[
            :name => "build",
            :api => API.build,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :arg_parser => parse_package,
            :option_spec => [
                PSA[:name => "verbose", :short_name => "v", :api => :verbose => true],
            ],
            :completions => :complete_installed_packages,
            :description => "run the build script for packages",
            :doc => [
                :repl => """
                        build [-v|--verbose] [pkg[=uuid] ...]
                    """,
                :api => """
                        Pkg.build(; verbose::Bool=false, allow_reresolve::Bool=true, io::IO=stderr)
                        Pkg.build(pkg::Union{String, Vector{String}}; kwargs...)
                        Pkg.build(pkgs::Union{PackageSpec, Vector{PackageSpec}}; kwargs...)
                    """,
                """
                Run the build script `deps/build.jl` of the given packages and of all their dependencies, in
                depth-first recursive order. If no packages are given, the active project is built if it is a package,
                and otherwise all the packages in the manifest. Packages are also built automatically when they are
                installed for the first time.

                With `-v`/`--verbose`, the output of the build is printed instead of written to the `build.log` file.

                The build scripts run in a new julia process with optimizations turned off (`-O0`), and with
                `--startup-file=no` unless julia is started with `--startup-file=yes`.
                """,
                :api => """
                    `allow_reresolve=false` disallows Pkg from reresolving the package versions in the build environment.

                    !!! compat "Julia 1.13"
                        `allow_reresolve` requires at least Julia 1.13.
                    """,
            ],
        ],
        PSA[
            :name => "resolve",
            :api => API.resolve,
            :option_spec => [
                PSA[:name => "lazy", :api => :lazy => true],
            ],
            :description => "resolves to update the manifest from changes in dependencies of developed packages",
            :doc => [
                :repl => """
                        resolve [--lazy]
                    """,
                :api => """
                        Pkg.resolve(; lazy::Bool=false, io::IO=stderr)
                    """,
                """
                Run package resolution and update the manifest to match the project, keeping the versions of the
                packages that are already in the manifest. Commands like `pkg> add` and `pkg> rm` do this
                automatically, but it is needed when the manifest is out of sync, e.g. after editing
                `Project.toml` by hand or when the dependencies of a package that tracks a path
                (see `pkg> develop`) have changed.

                With `--lazy`, the manifest is updated but installing is left for later (`pkg> ?add` has the
                details). Use `pkg> instantiate` to finish installing.

                !!! compat "Julia 1.14"
                    `--lazy` requires at least Julia 1.14.
                """,
            ],
        ],
        PSA[
            :name => "activate",
            :api => API.activate,
            :arg_count => 0 => 1,
            :arg_parser => parse_activate,
            :option_spec => [
                PSA[:name => "shared", :api => :shared => true],
                PSA[:name => "temp", :api => :temp => true],
            ],
            :completions => :complete_activate,
            :description => "set the primary environment the package manager manipulates",
            :doc => [
                :repl => """
                        activate
                        activate [--shared] path
                        activate @name
                        activate --temp
                        activate -
                    """,
                :api => """
                        Pkg.activate([s::String]; shared::Bool=false, io::IO=stderr)
                        Pkg.activate(; temp::Bool=false, prev::Bool=false, io::IO=stderr)
                    """,
                """
                Activate the environment at the given path, or return to the default environment if no path is given.
                The active environment is the environment that is modified by executing package commands.
                Activating an environment only affects the current Julia session and does not persist when
                you restart Julia (unless you use the `--project` startup flag).

                With no arguments, no project is explicitly active anymore and the active environment is the first
                one in `LOAD_PATH`, which by default is the shared environment `@v#.#` in
                `~/.julia/environments/v#.#/`. This is the way to "deactivate" a project environment; there is no
                separate `deactivate` command.

                What a path activates is decided as follows:

                  * With `--shared`, it is the name of a shared environment: the first existing environment with
                    that name in the `environments` directories of the depots, or else a new one in the first depot.
                  * If it is an existing directory, the environment there is activated.
                  * If it is the name of a dependency of the active project that tracks a path
                    (see `pkg> develop`), the environment at the tracked path is activated.
                  * Otherwise the environment at the path is activated, even though it does not exist yet. It is
                    created by the first command that modifies it.

                With `--temp`, a temporary environment is created and activated. It is removed when the julia
                process exits.
                """,
                :repl => """
                    `activate @name` is the same as `activate --shared name`, and `activate -` activates the
                    previously active environment.
                    """,
                :api => """
                    With `prev=true`, the previously active environment is activated.

                    # Examples
                    ```julia
                    # Return to default environment (deactivate current project)
                    Pkg.activate()

                    # Activate a project in a specific directory
                    Pkg.activate("local/path")

                    # Activate a developed package by name
                    Pkg.activate("MyDependency")

                    # Create and activate a temporary environment
                    Pkg.activate(; temp=true)
                    ```

                    See also [`LOAD_PATH`](https://docs.julialang.org/en/v1/base/constants/#Base.LOAD_PATH).
                    """,
            ],
        ],
        PSA[
            :name => "update",
            :short_name => "up",
            :api => API.up,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :arg_parser => parse_package,
            :option_spec => [
                PSA[:name => "project", :short_name => "p", :api => :mode => PKGMODE_PROJECT],
                PSA[:name => "manifest", :short_name => "m", :api => :mode => PKGMODE_MANIFEST],
                PSA[:name => "major", :api => :level => UPLEVEL_MAJOR],
                PSA[:name => "minor", :api => :level => UPLEVEL_MINOR],
                PSA[:name => "patch", :api => :level => UPLEVEL_PATCH],
                PSA[:name => "fixed", :api => :level => UPLEVEL_FIXED],
                PSA[:name => "preserve", :takes_arg => true, :api => :preserve => do_preserve],
                PSA[:name => "workspace", :api => :workspace => true],
                PSA[:name => "lazy", :api => :lazy => true],
            ],
            :completions => :complete_installed_packages,
            :description => "update packages in manifest",
            :doc => [
                :repl => """
                        [up|update] [-p|--project]  [--workspace] [opts] [pkg[=uuid] ...]
                        [up|update] [-m|--manifest] [--workspace] [opts] [pkg[=uuid] ...]

                        opts: --major | --minor | --patch | --fixed
                              --preserve=<all/direct/none>
                              --lazy
                    """,
                :api => """
                        Pkg.update(; level::UpgradeLevel=UPLEVEL_MAJOR, mode::PackageMode = PKGMODE_PROJECT, preserve::PreserveLevel, workspace::Bool = false, lazy::Bool = false)
                        Pkg.update(pkg::Union{String, Vector{String}}; kwargs...)
                        Pkg.update(pkg::Union{PackageSpec, Vector{PackageSpec}}; kwargs...)
                    """,
                """
                Update the given packages, or all packages if none are given, to newer versions compatible
                with the project.

                How far packages may be upgraded is limited by:

                  * `--major` (the default): any newer version is allowed.
                  * `--minor`: the major version is kept.
                  * `--patch`: the major and minor versions are kept.
                  * `--fixed`: the version is kept.

                When no packages are given, the limit by default (`-p`/`--project`) only applies to the direct
                dependencies of the project, while with `-m`/`--manifest` it applies to every package in the
                manifest.

                The given packages can be any packages in the manifest. By default (`--preserve=all`) only they
                are updated. With `--preserve=direct` their dependencies that are not direct dependencies of the project
                may be updated as well, and with `--preserve=none` all their dependencies may be.

                With `--workspace`, the packages of all the projects in the workspace are updated when no packages are given.

                With `--lazy`, the project and manifest are updated but installing is left for later (`pkg> ?add`
                has the details), and automatic garbage collection is skipped. Use `pkg> instantiate` to finish
                installing. Otherwise the project is precompiled after the update, see `pkg> ?precompile`.

                !!! compat "Julia 1.14"
                    `--lazy` requires at least Julia 1.14.
                """,
                :api => """
                    See also [`PackageSpec`](@ref), [`PackageMode`](@ref), [`UpgradeLevel`](@ref).
                    """,
            ],
        ],
        PSA[
            :name => "generate",
            :api => API.generate,
            :arg_count => 1 => 1,
            :arg_parser => ((x, y) -> map(expanduser, unwrap(x))),
            :description => "generate files for a new project",
            :doc => [
                :repl => """
                        generate pkgname
                    """,
                :api => """
                        Pkg.generate(pkgname::String)
                    """,
                """
                Create a minimal project called `pkgname` in the current folder. For more featureful package creation, please see `PkgTemplates.jl`.
                """,
            ],
        ],
        PSA[
            :name => "precompile",
            :api => API.precompile,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :completions => :complete_installed_packages,
            :description => "precompile all the project dependencies",
            :option_spec => [
                PSA[:name => "workspace", :api => :workspace => true],
                PSA[:name => "noskip", :api => :skip_dependents => false],
                PSA[:name => "force", :api => :force => true],
                PSA[:name => "monitor", :api => :monitor => true],
                PSA[:name => "stop", :api => :stop => true],
                PSA[:name => "cancel", :api => :cancel => true],
            ],
            :doc => [
                :repl => """
                        precompile [--workspace] [--noskip] [--force] [pkgs...]
                        precompile --monitor | --stop | --cancel
                    """,
                :api => """
                        Pkg.precompile(; strict::Bool=false, timing::Bool=false, workspace::Bool=false, skip_dependents::Bool=true, force::Bool=false)
                        Pkg.precompile(pkg; kwargs...)
                        Pkg.precompile(pkgs; kwargs...)
                        Pkg.precompile(f, args...; kwargs...)
                    """,
                """
                Precompile the given packages, or all the dependencies of the project if none are given, in parallel.
                With `--workspace`, the packages of all the projects in the workspace are precompiled and not
                only those of the active project.

                When a package fails to precompile, the packages that depend on it are skipped rather than
                attempted, since loading the failed dependency would fail again. With `--noskip` they are
                attempted anyway, for example when a package only loads that dependency on some platforms.

                With `--force`, packages are recompiled even if their cache files are already up to date. Standard
                libraries are never recompiled by this.

                A failure to precompile is only an error for the direct dependencies of the project, since a package
                further down in the manifest may never be loaded on this system.
                """,
                :api => """
                    Set `strict=true` to make a failure in any package an error, and `timing=true` to show how long each
                    package takes to precompile.

                    To delay the automatic precompilation of several Pkg actions until the end, which is more efficient
                    when manipulating the environment in multiple steps, use

                    ```julia
                    Pkg.precompile() do
                        # Pkg actions here
                    end
                    ```
                    """,
                """
                Precompilation runs automatically after Pkg commands that install or update packages (unless they
                are lazy). Packages that have errored during precompilation are then not retried until they have
                changed. To disable automatic precompilation set the environment variable
                `JULIA_PKG_PRECOMPILE_AUTO` to `0`. The number of tasks used is controlled by the environment
                variable `JULIA_NUM_PRECOMPILE_TASKS`. The `startup.jl` file is disabled during precompilation
                unless julia is started with `--startup-file=yes`.

                During interactive precompilation the following keyboard controls are available:

                  * `d`/`q`/`]`: Detach. Return to the REPL while precompilation continues in the background.
                  * `c`: Cancel. Kills all subprocesses, after a confirmation.
                  * `i`: Info. Sends a profiling signal to subprocesses for a profile peek.
                  * `v`: Toggle verbose mode, which shows timing, worker PID, CPU% and memory per compiling package.
                  * `?`/`h`: Show keyboard shortcut help.
                  * `Ctrl-C`: Interrupt. Sends SIGINT to subprocesses and shows their output.

                A detached precompilation is controlled with:

                  * `--monitor`: Reattach to it.
                  * `--stop`: Stop it gracefully, waiting for the active jobs to finish.
                  * `--cancel`: Cancel it immediately, interrupting the active jobs.
                """,
                :api => """
                    !!! compat "Julia 1.8"
                        Specifying packages to precompile requires at least Julia 1.8.

                    !!! compat "Julia 1.9"
                        `timing` requires at least Julia 1.9.

                    !!! compat "Julia 1.13"
                        The `Pkg.precompile(f, args...; kwargs...)` do-block syntax requires at least Julia 1.13.

                    !!! compat "Julia 1.14"
                        `skip_dependents`, `force` and the keyboard controls require at least Julia 1.14.

                    # Examples
                    ```julia
                    Pkg.precompile()
                    Pkg.precompile("Foo")
                    Pkg.precompile(["Foo", "Bar"])
                    ```
                    """,
            ],
        ],
        PSA[
            :name => "status",
            :short_name => "st",
            :api => API.status,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :arg_parser => parse_package,
            :option_spec => [
                PSA[:name => "project", :short_name => "p", :api => :mode => PKGMODE_PROJECT],
                PSA[:name => "manifest", :short_name => "m", :api => :mode => PKGMODE_MANIFEST],
                PSA[:name => "diff", :short_name => "d", :api => :diff => true],
                PSA[:name => "outdated", :short_name => "o", :api => :outdated => true],
                PSA[:name => "deprecated", :api => :deprecated => true],
                PSA[:name => "compat", :short_name => "c", :api => :compat => true],
                PSA[:name => "extensions", :short_name => "e", :api => :extensions => true],
                PSA[:name => "workspace", :api => :workspace => true],
            ],
            :completions => :complete_installed_packages,
            :description => "summarize contents of and changes to environment",
            :doc => [
                :repl => """
                        [st|status] [-p|--project|-m|--manifest] [-d|--diff] [--workspace] [-o|--outdated] [--deprecated] [pkgs...]
                        [st|status] [-p|--project|-m|--manifest] [-d|--diff] [--workspace] [-e|--extensions] [pkgs...]
                        [st|status] [-c|--compat] [pkgs...]
                    """,
                :api => """
                        Pkg.status([pkgs...]; mode::PackageMode=PKGMODE_PROJECT, diff::Bool=false, workspace::Bool=false,
                                   outdated::Bool=false, deprecated::Bool=false, extensions::Bool=false, compat::Bool=false, io::IO=stdout)
                    """,
                """
                Show the status of the active environment. By default (`-p`/`--project`) the packages in the project
                are shown, and with `-m`/`--manifest` also their recursive dependencies in the manifest. If packages
                are given, the output is limited to those.

                Packages marked with `⌃` have new versions available. Whether a new version can be installed, e.g. with
                `pkg> update`, depends on the other packages in the environment, see `-o`/`--outdated` below.
                Packages marked with `○` are not precompiled yet, see `pkg> precompile`.
                Packages marked with `[yanked]` are at versions that have been yanked from the registry and should be
                updated or removed, as they may contain bugs or security vulnerabilities.
                Packages marked with `[deprecated]` are no longer maintained.

                With `-o`/`--outdated`, only the packages that are not at their latest version are shown, together
                with their latest version and what keeps them from it: other packages or the compat entries of the
                project. To find this out, Pkg resolves what `pkg> update` would do, without changing or downloading
                anything. Here `⌃` marks the packages that an update would upgrade and `⌅` those that it would leave
                at their version. A package is listed as holding another one back if the version it would have after
                the update is not compatible with the latest version of the other package. As an example, the output

                ```
                ⌃ [a8cc5b0e] Crayons v2.0.0 [<v3.0.0], (<v4.0.4) [compat]
                ⌅ [b8a86587] NearestNeighbors v0.4.8 (<v0.4.9) [compat]
                ⌅ [2ab3a3ac] LogExpFunctions v0.2.5 (<v0.3.0): SpecialFunctions
                ```

                means that the latest version of Crayons is 4.0.4 but an update only upgrades it to 3.0.0,
                the latest version compatible with the `[compat]` section of the project.
                The latest version of NearestNeighbors is 0.4.9 but the compat entries of the project
                hold it back at 0.4.8.
                The latest version of LogExpFunctions is 0.3.0 but SpecialFunctions holds it back at 0.2.5.

                With `--deprecated`, only the deprecated packages are shown, along with the reason and the alternative
                packages if the registry gives them.

                With `-e`/`--extensions`, the dependencies that have extensions are shown, with their extensions and
                which of the extension dependencies are loaded.

                With `-d`/`--diff`, if the environment is in a git repository, the output is limited to the difference
                from the last git commit.

                With `-c`/`--compat`, the compat entries of the project are shown instead. This cannot be combined with
                the options above.

                With `--workspace`, the merged status of all the projects in the workspace is shown.
                """,
                :api => """
                    See [`Pkg.project`](@ref) and [`Pkg.dependencies`](@ref) to get the status of the project and manifest
                    as a Julia object instead of printing it.
                    """,
                """
                !!! compat "Julia 1.8"
                    The `⌃` and `⌅` indicators, `-o`/`--outdated` and `-c`/`--compat` require at least Julia 1.8.

                !!! compat "Julia 1.14"
                    As of Julia 1.14 the `⌅` indicator is only shown with `-o`/`--outdated`, where the
                    indicators say what an update does.
                """,
            ],
        ],
        PSA[
            :name => "compat",
            :api => API.compat,
            :arg_count => 0 => 2,
            :completions => :complete_installed_packages_and_compat,
            :option_spec => [
                PSA[:name => "current", :api => :current => true],
            ],
            :description => "edit compat entries in the current Project and re-resolve",
            :doc => [
                :repl => """
                        compat
                        compat pkg [compat_string]
                        compat [pkg] --current
                    """,
                :api => """
                        Pkg.compat()
                        Pkg.compat(pkg::String, compat::Union{Nothing, String} = nothing; lazy::Bool = false)
                        Pkg.compat(; current::Bool)
                        Pkg.compat(pkg::String; current::Bool)
                    """,
                """
                Edit the `[compat]` entries of the active project.

                With no arguments, the entries are edited in an interactive menu. Given a package and a compat
                string, the entry of that package is set, and given only a package its entry is removed.
                After a change the environment is resolved, as by `pkg> resolve`, to check that it is compatible
                with the new entries.

                With `--current`, all packages without a compat entry (and `julia`) get an entry with their current
                version. If a package is given, the entry of only that package is set to its current version, replacing
                an existing one.
                """,
                :repl => """
                    When giving a package, use tab to complete its name and any existing compat entry.
                    """,
                :api => """
                    With `lazy=true`, nothing new is installed by that resolve, see [`Pkg.add`](@ref).

                    See [Compatibility](@ref) for more information on the `[compat]` section.
                    """,
            ],
        ],
        PSA[
            :name => "gc",
            :api => API.gc,
            :option_spec => [
                PSA[:name => "all", :api => :collect_delay => nothing],
                PSA[:name => "verbose", :short_name => "v", :api => :verbose => true],
            ],
            :description => "garbage collect packages not used by any project",
            :doc => [
                :repl => """
                        gc [-v|--verbose]
                    """,
                :api => """
                        Pkg.gc(; verbose::Bool=false, force::Bool=false, io::IO=stderr)
                    """,
                """
                Free disk space by deleting the packages, artifacts, repos and scratch spaces that are not used by
                any existing project. These are found by going through all known `Manifest.toml` and `Artifacts.toml`
                files, forgetting those that have been deleted. What is unused is deleted immediately.

                Precompilation cache files that can never be loaded again are deleted too: those of deleted package
                versions, those compiled against a cache file that is gone, and those of Julia builds that are gone.
                The Julia builds in use are recorded in `logs/julia_usage.toml`, and a build counts as gone when Julia
                was uninstalled or updated. A build that was never recorded is kept when a Julia of its release is
                installed with juliaup or used by an installed app, and otherwise deleted when a newer build has
                replaced it and it has not compiled anything for two weeks.

                With `-v`/`--verbose`, more detailed output is shown. Use `pkg> du` to see how much would be freed.
                """,
                :repl => """
                    The `--all` option is accepted for backwards compatibility but has no effect.
                    """,
                :api => """
                    Only the user depot (the first entry in the depot path) is collected unless `force=true`.
                    """,
                """
                Garbage collection also runs automatically, at most once a week. To disable that, set the environment
                variable `JULIA_PKG_GC_AUTO` to `false` before starting Julia.
                """,
            ],
        ],
        PSA[
            :name => "du",
            :api => API.du,
            :option_spec => [
                PSA[:name => "all", :api => :force => true],
                PSA[:name => "verbose", :short_name => "v", :api => :verbose => true],
            ],
            :description => "show the disk usage of the depot and what `gc` would free",
            :doc => [
                :repl => """
                        du [-v|--verbose] [--all]
                    """,
                :api => """
                        Pkg.du(; verbose::Bool=false, force::Bool=false, io::IO=stderr)
                    """,
                """
                Show how much disk space each part of the user depot (packages, artifacts, precompilation
                caches, ...) uses, and how much of it `pkg> gc` would free. The precompilation caches are split
                up by Julia version and by the Julia build they were compiled with. Nothing is deleted.

                With `--all`, every depot in the depot path is shown. With `-v`/`--verbose`, the largest
                packages are also listed.
                """,
                :api => """
                    !!! compat "Julia 1.14"
                        This function requires at least Julia 1.14.
                    """,
            ],
        ],
        PSA[
            :name => "undo",
            :api => API.undo,
            :description => "undo the latest change to the active project",
            :doc => [
                :repl => """
                        undo
                    """,
                :api => """
                        Pkg.undo()
                    """,
                """
                Undo the latest change to the active project. Only the changes made in the current Julia session
                can be undone, up to a maximum of $(API.max_undo_limit) states.

                See also `pkg> redo`.
                """,
            ],
        ],
        PSA[
            :name => "redo",
            :api => API.redo,
            :description => "redo the latest change to the active project",
            :doc => [
                :repl => """
                        redo
                    """,
                :api => """
                        Pkg.redo()
                    """,
                """
                Redo the change that was undone by the latest `pkg> undo`.
                """,
            ],
        ],
    ], #package
    "registry" => CommandDeclaration[
        PSA[
            :name => "add",
            :api => Registry.add,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :arg_parser => ((x, y) -> parse_registry(x, y; add = true)),
            :completions => :complete_registry_add,
            :description => "add package registries",
            :doc => [
                :repl => """
                        registry add [reg...]
                    """,
                :api => """
                        Pkg.Registry.add()
                        Pkg.Registry.add(registry::Union{String, Vector{String}})
                        Pkg.Registry.add(registry::Union{RegistrySpec, Vector{RegistrySpec}})
                    """,
                """
                Add package registries to the user depot. If no registries are given, the default registries are
                added, i.e. the General registry and the registries served by the configured package server.
                """,
                :repl => """
                    **Examples**
                    ```
                    pkg> registry add General
                    pkg> registry add https://www.my-custom-registry.com
                    pkg> registry add
                    ```
                    """,
                :api => """
                    # Examples
                    ```julia
                    Pkg.Registry.add("General")
                    Pkg.Registry.add(uuid = "23338594-aafe-5451-b93e-139f81909106")
                    Pkg.Registry.add(url = "https://github.com/JuliaRegistries/General.git")
                    Pkg.Registry.add()
                    ```

                    See also [`RegistrySpec`](@ref Pkg.RegistrySpec).
                    """,
            ],
        ],
        PSA[
            :name => "remove",
            :short_name => "rm",
            :api => Registry.rm,
            :should_splat => false,
            :arg_count => 1 => Inf,
            :arg_parser => parse_registry,
            :description => "remove package registries",
            :doc => [
                :repl => """
                        registry [rm|remove] reg...
                    """,
                :api => """
                        Pkg.Registry.rm(registry::Union{String, Vector{String}})
                        Pkg.Registry.rm(registry::Union{RegistrySpec, Vector{RegistrySpec}})
                    """,
                """
                Remove package registries.
                """,
                :repl => """
                    **Examples**
                    ```
                    pkg> registry rm General
                    ```
                    """,
                :api => """
                    # Examples
                    ```julia
                    Pkg.Registry.rm("General")
                    Pkg.Registry.rm(uuid = "23338594-aafe-5451-b93e-139f81909106")
                    ```
                    """,
            ],
        ],
        PSA[
            :name => "update",
            :short_name => "up",
            :api => Registry.update,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :arg_parser => parse_registry,
            :description => "update package registries",
            :doc => [
                :repl => """
                        registry [up|update] [reg...]
                    """,
                :api => """
                        Pkg.Registry.update()
                        Pkg.Registry.update(registry::Union{String, Vector{String}})
                        Pkg.Registry.update(registry::Union{RegistrySpec, Vector{RegistrySpec}})
                    """,
                """
                Update the given package registries, or all registries if none are given.
                """,
                :repl => """
                    **Examples**
                    ```
                    pkg> registry up
                    pkg> registry up General
                    ```
                    """,
                :api => """
                    # Examples
                    ```julia
                    Pkg.Registry.update()
                    Pkg.Registry.update("General")
                    Pkg.Registry.update(uuid = "23338594-aafe-5451-b93e-139f81909106")
                    ```
                    """,
            ],
        ],
        PSA[
            :name => "status",
            :short_name => "st",
            :api => Registry.status,
            :description => "information about installed registries",
            :doc => [
                :repl => """
                        registry [st|status]
                    """,
                :api => """
                        Pkg.Registry.status()
                    """,
                """
                Show information about the installed registries.
                """,
            ],
        ],
    ], #registry
    "app" => CommandDeclaration[
        PSA[
            :name => "status",
            :short_name => "st",
            :api => Apps.status,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :arg_parser => parse_app,
            :completions => :complete_installed_apps,
            :description => "show status of apps",
            :doc => [
                :repl => """
                        app [st|status] [app|pkg] ...
                    """,
                :api => """
                        Pkg.Apps.status(name::Union{Nothing, String} = nothing)
                    """,
                """
                Show the installed apps, the version of their package, and the julia command that runs them.
                If apps or packages are given, the output is limited to those.
                """,
            ],
        ],
        PSA[
            :name => "add",
            :api => Apps.add,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :arg_parser => parse_app_add,
            :completions => :complete_add_dev,
            :description => "add app",
            :doc => [
                :repl => """
                        app add pkg[=uuid] [@version] [#rev] ...
                    """,
                :api => """
                        Pkg.Apps.add(pkg::Union{String, PackageSpec})
                        Pkg.Apps.add(; name, uuid, version, url, rev, path, subdir)
                    """,
                """
                Install the apps of the given packages. Each package is installed into an environment of its own
                and executables for its apps are created in `~/.julia/bin` (which should be added to `PATH`).
                Packages can be added from a registry, a git URL, or a local path (which needs to be a git repository).

                A package that is already installed is replaced, and all of its apps are installed again.
                The previous installation is kept if the new one fails.
                """,
                :repl => """
                    **Examples**
                    ```
                    pkg> app add Example
                    pkg> app add Example@0.5.0
                    pkg> app add https://github.com/JuliaLang/Example.jl
                    ```
                    """,
                :api => """
                    # Examples
                    ```julia
                    Pkg.Apps.add("Runic")
                    Pkg.Apps.add(name = "Runic", version = "1.5")
                    Pkg.Apps.add(url = "https://github.com/fredrikekre/Runic.jl", rev = "master")
                    Pkg.Apps.add(path = "path/to/Package")
                    ```
                    """,
            ],
        ],
        PSA[
            :name => "remove",
            :short_name => "rm",
            :api => Apps.rm,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :arg_parser => parse_app,
            :completions => :complete_installed_apps,
            :description => "remove apps",
            :doc => [
                :repl => """
                        app [rm|remove] app|pkg ...
                    """,
                :api => """
                        Pkg.Apps.rm(name::String)
                    """,
                """
                Remove the given apps, or all the apps of the given packages. Their executables are removed from
                `~/.julia/bin` and, when the last app of a package is removed, so is the environment of the package.
                """,
                :repl => """
                    **Examples**
                    ```
                    pkg> app rm Example
                    pkg> app rm exampleapp
                    ```
                    """,
            ],
        ],
        PSA[
            :name => "develop",
            :short_name => "dev",
            :api => Apps.develop,
            :should_splat => false,
            :arg_count => 1 => Inf,
            :arg_parser => (x, y) -> parse_package(x, y; add_or_dev = true),
            :completions => :complete_add_dev,
            :description => "develop a package and install all the apps in it",
            :doc => [
                :repl => """
                        app [dev|develop] pkg[=uuid] ...
                        app [dev|develop] path
                    """,
                :api => """
                        Pkg.Apps.develop(pkg::Union{String, PackageSpec})
                        Pkg.Apps.develop(; name, uuid, version, url, rev, path, subdir)
                    """,
                """
                Like `pkg> app add`, but the apps run directly from the developed package (see `pkg> develop`),
                so that changes made to it are immediately reflected in the apps.
                """,
                :repl => """
                    **Examples**
                    ```
                    pkg> app develop Example
                    pkg> app develop https://github.com/JuliaLang/Example.jl
                    pkg> app develop ~/mypackages/Example
                    ```
                    """,
                :api => """
                    # Examples
                    ```julia
                    Pkg.Apps.develop("Runic")
                    Pkg.Apps.develop(path = "path/to/Package")
                    ```
                    """,
            ],
        ],
        PSA[
            :name => "update",
            :short_name => "up",
            :api => Apps.update,
            :completions => :complete_installed_apps,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :arg_parser => parse_app,
            :description => "update app",
            :doc => [
                :repl => """
                        app [up|update] [app|pkg] ...
                    """,
                :api => """
                        Pkg.Apps.update(name::Union{Nothing, String} = nothing)
                    """,
                """
                Update the packages providing the given apps (or the given packages) to the latest compatible
                version, or all installed apps if none are given. For developed packages the dependencies of
                the project are updated instead.

                Apps of a package that have been removed with `pkg> app rm` are not installed again.
                """,
                :repl => """
                    **Examples**
                    ```
                    pkg> app update
                    pkg> app update Example
                    ```
                    """,
            ],
        ],
        PSA[
            :name => "relink",
            :api => Apps.relink,
            :completions => :complete_installed_apps,
            :should_splat => false,
            :arg_count => 0 => Inf,
            :arg_parser => parse_app,
            :description => "make apps use the running julia",
            :doc => [
                :repl => """
                        app relink [app|pkg] ...
                    """,
                :api => """
                        Pkg.Apps.relink(name::Union{Nothing, String} = nothing)
                    """,
                """
                Make apps use the julia that is running now instead of the julia they were installed with. This
                applies to the given apps (or the apps of the given packages), or to all installed apps if none are
                given. The versions of the packages are kept, but the app environments are resolved again for the
                running julia when needed.

                Use this when the julia an app was installed with was removed (for example by juliaup) or to move
                apps to a newer julia. Apps whose package does not support the running julia according to its
                `julia` compat are skipped with a warning.
                """,
                :repl => """
                    **Examples**
                    ```
                    pkg> app relink
                    pkg> app relink Example
                    ```
                    """,
            ],
        ], # app
    ],
] #command_declarations
