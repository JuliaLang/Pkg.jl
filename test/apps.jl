module AppsTests

import ..Pkg # ensure we are using the correct Pkg
using ..Utils

using Test

@testset "Apps" begin

    isolate(loaded_depot = true) do
        sep = Sys.iswindows() ? ';' : ':'
        # the directory with the apps is not in PATH: tells how to add it for the shell in use
        withenv("SHELL" => "/bin/zsh") do
            path_help = Sys.iswindows() ? r"not in PATH" : r"not in PATH(.|\n)*>> ~/\.zshrc"
            @test_logs (:warn, path_help) match_mode = :any Pkg.Apps.develop(path = joinpath(@__DIR__, "test_packages", "Rot13.jl"))
        end
        current_path = ENV["PATH"]
        exename = Sys.iswindows() ? "juliarot13.bat" : "juliarot13"
        cliexename = Sys.iswindows() ? "juliarot13cli.bat" : "juliarot13cli"
        nestedexename = Sys.iswindows() ? "juliarot13nested.bat" : "juliarot13nested"
        flagsexename = Sys.iswindows() ? "juliarot13flags.bat" : "juliarot13flags"
        withenv("PATH" => string(joinpath(first(DEPOT_PATH), "bin"), sep, current_path)) do
            # Test original app
            @test contains(Sys.which("$exename"), first(DEPOT_PATH))
            @test read(`$exename test`, String) == "grfg\n"

            # Test submodule app
            @test contains(Sys.which("$cliexename"), first(DEPOT_PATH))
            @test read(`$cliexename test`, String) == "CLI: grfg\n"

            # Test nested submodule app
            @test contains(Sys.which("$nestedexename"), first(DEPOT_PATH))
            @test read(`$nestedexename test`, String) == "Nested: grfg\n"

            # Test flags app with default julia_flags
            @test contains(Sys.which("$flagsexename"), first(DEPOT_PATH))
            flags_output = read(`$flagsexename arg1 arg2`, String)
            @test contains(flags_output, "Julia flags demo!")
            @test contains(flags_output, "Thread count: 2")  # from --threads=2
            @test contains(flags_output, "Optimization level: 3")  # from --optimize=3
            @test contains(flags_output, "App arguments: arg1 arg2")

            # Test flags app with runtime julia flags (should override defaults)
            runtime_output = read(`$flagsexename --threads=4 -- runtime_arg`, String)
            @test contains(runtime_output, "Thread count: 4")  # overridden by runtime
            @test contains(runtime_output, "App arguments: runtime_arg")

            # Test JULIA_APPS_JULIA_CMD environment variable override
            mktempdir() do tmpdir
                # Create a mock Julia executable that outputs an identifiable string
                mock_julia_path = joinpath(tmpdir, Sys.iswindows() ? "mock-julia.bat" : "mock-julia")
                mock_script = if Sys.iswindows()
                    "@echo off\necho MOCK_JULIA_EXECUTED\n"
                else
                    "#!/bin/sh\necho MOCK_JULIA_EXECUTED\n"
                end
                write(mock_julia_path, mock_script)
                if !Sys.iswindows()
                    chmod(mock_julia_path, 0o755)
                end

                # Test that JULIA_APPS_JULIA_CMD overrides the Julia executable
                withenv("JULIA_APPS_JULIA_CMD" => mock_julia_path) do
                    mock_output = read(`$exename test`, String)
                    @test contains(mock_output, "MOCK_JULIA_EXECUTED")
                end

                # Test that argument boundaries are preserved exactly
                if !Sys.iswindows()
                    argv_mock = joinpath(tmpdir, "argv-julia")
                    write(argv_mock, "#!/bin/sh\nfor a in \"\$@\"; do printf '%s\\n' \"\$a\"; done\n")
                    chmod(argv_mock, 0o755)
                    argv(args) = withenv("JULIA_APPS_JULIA_CMD" => argv_mock) do
                        split(read(`$exename $args`, String), "\n"; keepempty = true)[1:(end - 1)]
                    end
                    # app args with spaces and empty strings
                    @test argv(["a b", "", "c"]) == ["--startup-file=no", "-m", "Rot13", "a b", "", "c"]
                    # julia arg containing a space
                    @test argv(["--project=a b", "--", "z"]) == ["--startup-file=no", "--project=a b", "-m", "Rot13", "z"]
                    # only the first -- is the separator
                    @test argv(["--", "a", "--", "b"]) == ["--startup-file=no", "-m", "Rot13", "a", "--", "b"]
                    # glob characters are not expanded
                    @test argv(["*"]) == ["--startup-file=no", "-m", "Rot13", "*"]
                end
            end

            Pkg.Apps.rm("Rot13")
            @test Sys.which(exename) == nothing
            @test Sys.which(cliexename) == nothing
            @test Sys.which(nestedexename) == nothing
            @test Sys.which(flagsexename) == nothing

            # Removing apps one by one; removing the last one removes the package
            Pkg.Apps.develop(path = joinpath(@__DIR__, "test_packages", "Rot13.jl"))
            for app in ("juliarot13", "juliarot13cli", "juliarot13nested", "juliarot13flags")
                Pkg.Apps.rm(app)
            end
            @test Sys.which(exename) == nothing
            @test Sys.which(flagsexename) == nothing
            manifest = Pkg.Types.read_manifest(joinpath(first(DEPOT_PATH), "environments", "apps", "AppManifest.toml"))
            @test isempty(manifest.deps)
            # Removing something that is not installed errors
            @test_throws Pkg.Types.PkgError Pkg.Apps.rm("juliarot13")
            # add/develop with nothing to add errors
            @test_throws Pkg.Types.PkgError Pkg.Apps.add()
            @test_throws Pkg.Types.PkgError Pkg.Apps.develop()
        end
    end

    isolate(loaded_depot = true) do
        mktempdir() do tmpdir
            sep = Sys.iswindows() ? ';' : ':'
            path = git_init_package(tmpdir, joinpath(@__DIR__, "test_packages", "Rot13.jl"))
            Pkg.Apps.add(path = path)
            exename = Sys.iswindows() ? "juliarot13.bat" : "juliarot13"
            cliexename = Sys.iswindows() ? "juliarot13cli.bat" : "juliarot13cli"
            flagsexename = Sys.iswindows() ? "juliarot13flags.bat" : "juliarot13flags"
            current_path = ENV["PATH"]
            withenv("PATH" => string(joinpath(first(DEPOT_PATH), "bin"), sep, current_path)) do
                # Test original app
                @test contains(Sys.which(exename), first(DEPOT_PATH))
                @test read(`$exename test`, String) == "grfg\n"

                # Test submodule app
                @test contains(Sys.which(cliexename), first(DEPOT_PATH))
                @test read(`$cliexename test`, String) == "CLI: grfg\n"

                # Test flags app functionality
                @test contains(Sys.which(flagsexename), first(DEPOT_PATH))
                flags_output = read(`$flagsexename hello`, String)
                @test contains(flags_output, "Julia flags demo!")
                @test contains(flags_output, "App arguments: hello")

                Pkg.Apps.rm("Rot13")
                @test Sys.which(exename) == nothing
                @test Sys.which(cliexename) == nothing
                @test Sys.which(flagsexename) == nothing

                # A relative path is relative to the working directory (#4893)
                cd(path) do
                    Pkg.REPLMode.pkgstr("app add .")
                end
                @test read(`$exename test`, String) == "grfg\n"
                Pkg.Apps.rm("Rot13")
            end

            # Test both absolute path and relative path "." work for develop
            # https://github.com/JuliaLang/Pkg.jl/issues/4258 and #4480
            for test_path in [path, "."]
                if test_path == "."
                    cd(path) do
                        Pkg.Apps.develop(path = test_path)
                    end
                else
                    Pkg.Apps.develop(path = test_path)
                end

                # Verify that dev does not create an app environment directory
                app_env_dir = joinpath(first(DEPOT_PATH), "environments", "apps", "Rot13")
                @test !isdir(app_env_dir)

                # Verify that changes to the dev'd package are immediately reflected (only test once)
                if test_path == path
                    mv(joinpath(path, "src", "Rot13_edited.jl"), joinpath(path, "src", "Rot13.jl"); force = true)
                    withenv("PATH" => string(joinpath(first(DEPOT_PATH), "bin"), sep, current_path)) do
                        @test read(`$exename test`, String) == "Updated!\n"
                    end
                end

                Pkg.Apps.rm("Rot13")
            end
        end
    end

    isolate(loaded_depot = true) do
        # Relative paths in [sources] of an app's Project.toml (#4532)
        mktempdir() do tmpdir
            sep = Sys.iswindows() ? ';' : ':'
            somedep = joinpath(tmpdir, "SomeDep")
            mkpath(joinpath(somedep, "src"))
            write(
                joinpath(somedep, "Project.toml"), """
                name = "SomeDep"
                uuid = "b5c6e794-171e-4c69-906b-483714562d9a"
                version = "0.1.0"
                """
            )
            write(
                joinpath(somedep, "src", "SomeDep.jl"), """
                module SomeDep
                greet() = println("hello from SomeDep")
                end
                """
            )
            someapp_stage = joinpath(tmpdir, "staging", "SomeApp")
            mkpath(joinpath(someapp_stage, "src"))
            write(
                joinpath(someapp_stage, "Project.toml"), """
                name = "SomeApp"
                uuid = "6fe06ad9-5ce4-4b58-bb0c-29b0d7e1fd75"
                version = "0.1.0"

                [deps]
                SomeDep = "b5c6e794-171e-4c69-906b-483714562d9a"

                [sources]
                SomeDep = {path = "../SomeDep"}

                [apps]
                someapp = {}
                someapp2 = {}
                some-app3 = {}
                """
            )
            write(
                joinpath(someapp_stage, "src", "SomeApp.jl"), """
                module SomeApp
                using SomeDep
                function (@main)(ARGS)
                    SomeDep.greet()
                    return 0
                end
                end
                """
            )
            someapp = git_init_package(tmpdir, someapp_stage)
            Pkg.Apps.add(path = someapp)
            exename = Sys.iswindows() ? "someapp.bat" : "someapp"
            current_path = ENV["PATH"]
            withenv("PATH" => string(joinpath(first(DEPOT_PATH), "bin"), sep, current_path)) do
                @test read(`$exename`, String) == "hello from SomeDep\n"
            end

            # a relocated depot keeps working: shims locate the depot from
            # their own location and the app environment uses relative paths
            relocated = joinpath(mktempdir(), "relocated-depot")
            mkpath(relocated)
            for dir in ("bin", "environments", "packages")
                srcdir = joinpath(first(DEPOT_PATH), dir)
                isdir(srcdir) && cp(srcdir, joinpath(relocated, dir))
            end
            @test read(`$(joinpath(relocated, "bin", exename))`, String) == "hello from SomeDep\n"

            io = IOBuffer()
            Pkg.Apps.status("someapp2"; io)
            @test contains(String(take!(io)), "someapp2")
            @test_throws Pkg.Types.PkgError Pkg.Apps.status("not-installed")

            # a single app is removed by its name
            exename3 = Sys.iswindows() ? "some-app3.bat" : "some-app3"
            @test isfile(joinpath(first(DEPOT_PATH), "bin", exename3))
            Pkg.REPLMode.pkgstr("app rm some-app3")
            @test !isfile(joinpath(first(DEPOT_PATH), "bin", exename3))

            # update of a repo-tracked app fetches the latest commit (#4634),
            # removes shims for apps the new version no longer provides
            # and leaves apps that were removed on their own removed
            exename2 = Sys.iswindows() ? "someapp2.bat" : "someapp2"
            @test isfile(joinpath(first(DEPOT_PATH), "bin", exename2))
            write(
                joinpath(someapp, "src", "SomeApp.jl"), """
                module SomeApp
                using SomeDep
                function (@main)(ARGS)
                    SomeDep.greet()
                    println("v2")
                    return 0
                end
                end
                """
            )
            write(
                joinpath(someapp, "Project.toml"), """
                name = "SomeApp"
                uuid = "6fe06ad9-5ce4-4b58-bb0c-29b0d7e1fd75"
                version = "0.2.0"

                [deps]
                SomeDep = "b5c6e794-171e-4c69-906b-483714562d9a"

                [sources]
                SomeDep = {path = "../SomeDep"}

                [apps]
                someapp = {}
                some-app3 = {}
                """
            )
            git_init_and_commit(someapp; msg = "v2")
            Pkg.Apps.update("SomeApp")
            withenv("PATH" => string(joinpath(first(DEPOT_PATH), "bin"), sep, current_path)) do
                @test read(`$exename`, String) == "hello from SomeDep\nv2\n"
            end
            @test !isfile(joinpath(first(DEPOT_PATH), "bin", exename2))
            @test !isfile(joinpath(first(DEPOT_PATH), "bin", exename3))

            # an update that fails leaves the installed app as it was
            v2_project = read(joinpath(someapp, "Project.toml"), String)
            write(joinpath(someapp, "Project.toml"), replace(v2_project, "[deps]" => "[deps]\nNotRegistered = \"1a2b3c4d-0000-4000-8000-123456789abc\""))
            git_init_and_commit(someapp; msg = "broken")
            @test_throws Pkg.Types.PkgError Pkg.Apps.update("SomeApp")
            withenv("PATH" => string(joinpath(first(DEPOT_PATH), "bin"), sep, current_path)) do
                @test read(`$exename`, String) == "hello from SomeDep\nv2\n"
            end
            @test !ispath(joinpath(first(DEPOT_PATH), "environments", "apps", "SomeApp.old"))
            write(joinpath(someapp, "Project.toml"), v2_project)
            git_init_and_commit(someapp; msg = "v2 again")
            Pkg.Apps.rm("SomeApp")

            # develop of an app with dependencies should give it a resolved
            # manifest so the dependencies can be loaded (#4697)
            Pkg.Apps.develop(path = someapp)
            @test isfile(joinpath(someapp, "Manifest.toml"))
            withenv("PATH" => string(joinpath(first(DEPOT_PATH), "bin"), sep, current_path)) do
                @test read(`$exename`, String) == "hello from SomeDep\nv2\n"
            end
            Pkg.Apps.rm("SomeApp")

            # packages installed in a stacked depot stay loadable from the
            # shim: with a fresh first depot, the app package resolves to the
            # copy already installed in the old depot
            newdepot = mktempdir()
            pushfirst!(DEPOT_PATH, newdepot)
            try
                Pkg.Apps.add(path = someapp)
                exe = joinpath(newdepot, "bin", exename)
                @test read(`$exe`, String) == "hello from SomeDep\nv2\n"
                Pkg.Apps.rm("SomeApp")
            finally
                popfirst!(DEPOT_PATH)
            end
        end
    end

    @testset "apps with their own project" begin
        isolate(loaded_depot = true) do
            mktempdir() do tmpdir
                path = git_init_package(tmpdir, joinpath(@__DIR__, "test_packages", "AppProjects.jl"))
                exe(name) = joinpath(first(DEPOT_PATH), "bin", Sys.iswindows() ? name * ".bat" : name)
                envdir = joinpath(first(DEPOT_PATH), "environments", "apps", "AppProjects")
                run_apps() = [readchomp(`$(exe(name)) world`) for name in ("appprojects", "appprojects-cli", "appprojects-shout")]
                outputs = ["Hello, world!", "CLI: Hello, world! January", "HELLO, WORLD!"]

                Pkg.Apps.add(path = path)
                @test run_apps() == outputs
                # each project used by the apps has its own environment
                manifest_names(dir) = [e.name for e in values(Pkg.Types.read_manifest(joinpath(dir, "Manifest.toml")).deps)]
                @test !("Dates" in manifest_names(envdir))
                @test "Dates" in manifest_names(joinpath(envdir, "cli"))
                @test !("Dates" in manifest_names(joinpath(envdir, "tools", "shout")))

                # an update that fails in one of the projects leaves the installed apps as they were
                cli_project = joinpath(path, "cli", "Project.toml")
                original = read(cli_project, String)
                write(cli_project, replace(original, "[deps]" => "[deps]\nNotRegistered = \"1a2b3c4d-0000-4000-8000-123456789abc\""))
                git_init_and_commit(path; msg = "broken")
                @test_throws Pkg.Types.PkgError Pkg.Apps.update("AppProjects")
                @test run_apps() == outputs
                @test readdir(dirname(envdir)) == ["AppManifest.toml", "AppProjects"]
                write(cli_project, original)

                Pkg.Apps.rm("AppProjects")
                @test !isdir(envdir)

                # manifests shipped with the package: the one of the workspace is used for
                # `cli`, and their paths lead into the installed package
                Pkg.activate(Pkg.resolve, path)
                Pkg.activate(Pkg.resolve, joinpath(path, "tools", "shout"))
                git_init_and_commit(path; msg = "manifests")
                Pkg.Apps.add(path = path)
                @test run_apps() == outputs
                app_manifest = Pkg.Types.read_manifest(joinpath(dirname(envdir), "AppManifest.toml"))
                installed = Pkg.Operations.source_path(joinpath(dirname(envdir), "AppManifest.toml"), only(values(app_manifest.deps)))
                @test Pkg.Apps.bundled_manifest_file(installed, joinpath(installed, "cli")) == joinpath(installed, "Manifest.toml")
                for project in ("cli", joinpath("tools", "shout"))
                    env_manifest = Pkg.Types.read_manifest(joinpath(envdir, project, "Manifest.toml"))
                    entry = only(e for e in values(env_manifest.deps) if e.name == "AppProjects")
                    @test normpath(joinpath(envdir, project, entry.path)) == installed
                end
                Pkg.Apps.rm("AppProjects")

                # developed apps run in the projects of the developed package
                Pkg.Apps.develop(path = path)
                @test run_apps() == outputs
                @test !isdir(envdir)
                Pkg.Apps.rm("AppProjects")
            end
        end
        @test_throws Pkg.Types.PkgError Pkg.Apps.validate_app_project("app", "../outside")
    end

    @testset "manifest shipped with the package" begin
        isolate(loaded_depot = true) do
            mktempdir() do tmpdir
                stage = joinpath(tmpdir, "stage", "LockedApp")
                mkpath(joinpath(stage, "src"))
                mkpath(joinpath(stage, "lib", "Helper", "src"))
                write(
                    joinpath(stage, "Project.toml"), """
                    name = "LockedApp"
                    uuid = "0c3d7f6e-4a3f-4c1e-9d0a-5b7c2e1f8a01"
                    version = "0.1.0"

                    [deps]
                    Example = "7876af07-990d-54b4-ab0e-23690620f79a"
                    Helper = "0c3d7f6e-4a3f-4c1e-9d0a-5b7c2e1f8a02"

                    [apps]
                    lockedapp = {}
                    """
                )
                write(
                    joinpath(stage, "src", "LockedApp.jl"), """
                    module LockedApp
                    using Example, Helper
                    function (@main)(ARGS)
                        println(Helper.greet(), " Example v", pkgversion(Example))
                        return 0
                    end
                    end
                    """
                )
                write(
                    joinpath(stage, "lib", "Helper", "Project.toml"), """
                    name = "Helper"
                    uuid = "0c3d7f6e-4a3f-4c1e-9d0a-5b7c2e1f8a02"
                    version = "0.1.0"
                    """
                )
                write(joinpath(stage, "lib", "Helper", "src", "Helper.jl"), "module Helper\ngreet() = \"helper\"\nend\n")
                # as written by another julia: an older Example than the latest one, and
                # a package of the repository that only the manifest knows the place of
                manifest(example_version) = """
                julia_version = "1.12.7"
                manifest_format = "2.0"

                [[deps.Example]]
                git-tree-sha1 = "46e44e869b4d90b96bd8ed1fdcf32244fddfb6cc"
                uuid = "7876af07-990d-54b4-ab0e-23690620f79a"
                version = "$example_version"

                [[deps.Helper]]
                path = "lib/Helper"
                uuid = "0c3d7f6e-4a3f-4c1e-9d0a-5b7c2e1f8a02"
                version = "0.1.0"

                [[deps.LockedApp]]
                deps = ["Example", "Helper"]
                path = "."
                uuid = "0c3d7f6e-4a3f-4c1e-9d0a-5b7c2e1f8a01"
                version = "0.1.0"
                """
                write(joinpath(stage, "Manifest.toml"), manifest("0.5.3"))
                lockedapp = git_init_package(tmpdir, stage)
                exe = joinpath(first(DEPOT_PATH), "bin", Sys.iswindows() ? "lockedapp.bat" : "lockedapp")
                envdir = joinpath(first(DEPOT_PATH), "environments", "apps", "LockedApp")
                helper_path() = only(e for e in values(Pkg.Types.read_manifest(joinpath(envdir, "Manifest.toml")).deps) if e.name == "Helper").path

                # the app gets the versions of the manifest, also when updated
                Pkg.Apps.add(path = lockedapp)
                @test readchomp(`$exe`) == "helper Example v0.5.3"
                Pkg.Apps.update("LockedApp")
                @test readchomp(`$exe`) == "helper Example v0.5.3"
                # the path of the manifest leads into the installed package, not to where it was added from
                @test startswith(normpath(joinpath(envdir, helper_path())), joinpath(first(DEPOT_PATH), "packages"))

                # versions that can not be used are replaced, with a warning
                write(joinpath(lockedapp, "Manifest.toml"), manifest("0.5.99"))
                git_init_and_commit(lockedapp; msg = "version that does not exist")
                @test_logs (:warn, r"can not be used here") match_mode = :any Pkg.Apps.update("LockedApp")
                @test readchomp(`$exe`) != "helper Example v0.5.3"
                @test startswith(readchomp(`$exe`), "helper Example v0.5.")
                Pkg.Apps.rm("LockedApp")

                # a path out of the package is followed only for a package added from a local path
                outside = mkpath(joinpath(tmpdir, "stage", "Outside"))
                relative = joinpath("..", "Outside")
                @test Pkg.Apps.bundled_path(joinpath("lib", "Helper"), stage, stage, nothing) == joinpath(stage, "lib", "Helper")
                @test Pkg.Apps.bundled_path(relative, stage, stage, nothing) === nothing
                @test Pkg.Apps.bundled_path(outside, stage, stage, nothing) === nothing
                @test Pkg.Apps.bundled_path(relative, stage, stage, stage) == outside
            end
        end
    end

    @testset "windows shim quoting (#4741)" begin
        julia = "C:\\Users\\test user\\.julia\\juliaup\\julia-1.12.6+0.x64.w64.mingw32\\bin\\julia.exe"
        content = Pkg.Apps.windows_shim(julia, "Rot13", pwd(), String[])
        # julia_cmd must be stored unquoted; the call sites add the quotes
        @test occursin("set \"julia_cmd=$julia\"", content)
        @test occursin("\"%julia_cmd%\"", content)
        @test !occursin("julia_cmd=\"", content)
        # a literal `%` is doubled for the batch parser
        content = Pkg.Apps.windows_shim("C:\\julia %20\\bin\\julia.exe", "Rot13", pwd(), String[])
        @test occursin("set \"julia_cmd=C:\\julia %%20\\bin\\julia.exe\"", content)
    end

    if !Sys.iswindows()
        # A shim run through a symlink finds the depot it is in, also after the depot
        # was moved from where it was installed (#4770)
        @testset "shim run through a symlink" begin
            mktempdir() do tmp
                depot = joinpath(tmp, "staging-depot")
                mkpath(joinpath(depot, "bin"))
                mkpath(joinpath(depot, "environments", "apps"))
                touch(joinpath(depot, "environments", "apps", "AppManifest.toml"))
                pushfirst!(DEPOT_PATH, depot)
                shim = try
                    Pkg.Apps.shell_shim("julia", "MyApp", joinpath(depot, "environments", "apps", "MyApp"), String[])
                finally
                    popfirst!(DEPOT_PATH)
                end
                write(joinpath(depot, "bin", "myapp"), shim)
                chmod(joinpath(depot, "bin", "myapp"), 0o755)
                final = joinpath(tmp, "opt", "depot")
                mkpath(dirname(final))
                mv(depot, final)
                bindir = mkpath(joinpath(tmp, "usr", "bin"))
                symlink(relpath(joinpath(final, "bin", "myapp"), bindir), joinpath(bindir, "myapp"))
                symlink(joinpath(bindir, "myapp"), joinpath(tmp, "myapp"))
                printer = joinpath(tmp, "printer.sh")
                write(printer, "#!/bin/sh\necho \"\$JULIA_DEPOT_PATH\"\n")
                chmod(printer, 0o755)
                withenv("JULIA_APPS_JULIA_CMD" => printer) do
                    for exe in (joinpath(bindir, "myapp"), joinpath(tmp, "myapp"))
                        @test startswith(read(`$exe`, String), realpath(final) * ":")
                    end
                end
            end
        end
    end

    if Sys.iswindows()
        # Run a shim whose julia executable path contains a space (#4741)
        isolate(loaded_depot = true) do
            mktempdir() do tmpdir
                mock_dir = joinpath(tmpdir, "dir with space")
                mkpath(mock_dir)
                mock_julia = joinpath(mock_dir, "julia.bat")
                write(mock_julia, "@echo off\r\necho MOCK_JULIA_EXECUTED %*\r\n")
                app = Pkg.Types.AppInfo("spacequote", nothing, nothing, String[], Dict{String, Any}())
                Pkg.Apps.generate_shim("SpaceQuote", app, tmpdir, mock_julia)
                shim = joinpath(first(DEPOT_PATH), "bin", "spacequote.bat")
                @test isfile(shim)
                out = read(`$shim arg1`, String)
                @test contains(out, "MOCK_JULIA_EXECUTED")
                @test contains(out, "arg1")
            end
        end
    end

    if !Sys.iswindows()
        @testset "app whose julia was removed" begin
            isolate(loaded_depot = true) do
                mktempdir() do tmp
                    rot13 = joinpath(tmp, "Rot13.jl")
                    copy_test_fixture(joinpath(@__DIR__, "test_packages", "Rot13.jl"), rot13)
                    Pkg.Apps.develop(path = rot13)
                    exe = joinpath(first(DEPOT_PATH), "bin", "juliarot13")
                    # Pretend that the app was installed with a julia that juliaup has removed since
                    juliaup = mkpath(joinpath(tmp, "juliaup"))
                    touch(joinpath(juliaup, "juliaup.json"))
                    gone = joinpath(juliaup, "julia-1.0.0+0", "bin", "julia")
                    manifest_file = Pkg.Apps.app_manifest_file()
                    write(manifest_file, replace(read(manifest_file, String), Pkg.Apps.julia_executable() => gone))
                    manifest = Pkg.Types.read_manifest(manifest_file)
                    entry = only(values(manifest.deps))
                    Pkg.Apps.generate_shims_for_apps(entry.name, entry.apps, rot13, rot13, gone)

                    # the app runs with the julia in PATH and warns
                    bindir = mkpath(joinpath(tmp, "bin"))
                    symlink(Pkg.Apps.julia_executable(), joinpath(bindir, "julia"))
                    err = IOBuffer()
                    withenv("PATH" => bindir * ":/usr/bin:/bin") do
                        @test read(pipeline(`$exe test`; stderr = err), String) == "grfg\n"
                    end
                    @test contains(String(take!(err)), "$gone does not exist")

                    # status marks it and relinking makes it use the running julia
                    io = IOBuffer()
                    Pkg.Apps.status(; io)
                    @test contains(String(take!(io)), "(missing)")

                    # an app whose julia compat excludes the running julia is not relinked
                    project_file = joinpath(rot13, "Project.toml")
                    project = read(project_file, String)
                    write(project_file, project * "\n[compat]\njulia = \"~1.0\"\n")
                    @test_logs (:warn, r"Not relinking Rot13") match_mode = :any Pkg.Apps.relink()
                    @test contains(read(exe, String), gone)
                    write(project_file, project)

                    Pkg.Apps.relink()
                    Pkg.Apps.status(; io)
                    @test !contains(String(take!(io)), "(missing)")
                    @test all(app -> app.julia_command == Pkg.Apps.julia_executable(), values(only(values(Pkg.Types.read_manifest(manifest_file).deps)).apps))
                    withenv("PATH" => "/usr/bin:/bin") do
                        @test read(pipeline(`$exe test`; stderr = err), String) == "grfg\n"
                    end
                    @test isempty(take!(err))
                end
            end
        end
    end

    isolate(loaded_depot = false) do
        # depot without registries (#4808)
        rm(joinpath(first(DEPOT_PATH), "registries"); force = true, recursive = true)
        @test isempty(Pkg.Registry.reachable_registries())
        Pkg.Apps.add(name = "Runic", version = "1.5.1")
        @test !isempty(Pkg.Registry.reachable_registries())
        app_manifest() = Pkg.Types.read_manifest(joinpath(first(DEPOT_PATH), "environments", "apps", "AppManifest.toml"))
        runic_version() = only(e for e in values(app_manifest().deps) if e.name == "Runic").version
        @test runic_version() == v"1.5.1"
        # updating should bump the app itself to the latest version (#4634)
        Pkg.Apps.update("Runic")
        @test runic_version() > v"1.5.1"
        # update with no arguments updates all apps
        Pkg.Apps.update()
        # updating by app name also works
        Pkg.Apps.update("runic")
        # unknown app/package name errors
        @test_throws Pkg.Types.PkgError Pkg.Apps.update("DoesNotExist")

        # updating a `path = "."` entry as written by Pkg 1.12.6 must not
        # wipe the app manifest (#4805)
        app_manifest_file = joinpath(first(DEPOT_PATH), "environments", "apps", "AppManifest.toml")
        manifest = app_manifest()
        runic_uuid = only(uuid for (uuid, e) in manifest.deps if e.name == "Runic")
        old_entry = manifest.deps[runic_uuid]
        manifest.deps[runic_uuid] = Pkg.Types.PackageEntry(;
            name = "Runic", uuid = runic_uuid, version = v"1.5.1", apps = old_entry.apps, path = "."
        )
        Pkg.Types.write_manifest(manifest, app_manifest_file)
        @test app_manifest().deps[runic_uuid].path == "."
        Pkg.Apps.update()
        @test haskey(app_manifest().deps, runic_uuid)
        entry = app_manifest().deps[runic_uuid]
        @test entry.path === nothing
        @test entry.tree_hash !== nothing
        @test entry.version > v"1.5.1"
        @test haskey(entry.apps, "runic")
    end
end

end # module
