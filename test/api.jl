# This file is a part of Julia. License is MIT: https://julialang.org/license

module APITests
import ..Pkg # ensure we are using the correct Pkg

using Pkg, Test, REPL
import Pkg.Types.PkgError, Pkg.Resolve.ResolverError
using Pkg: stdout_f, stderr_f
using UUIDs

using ..Utils
@testset "Pkg.activate" begin
    isolate() do;
        cd_tempdir() do tmp
            path = pwd()
            Pkg.activate(".")
            mkdir("Foo")
            cd(mkdir("modules")) do
                Pkg.generate("Foo")
            end
            Pkg.develop(Pkg.PackageSpec(path = "modules/Foo")) # to avoid issue #542
            Pkg.activate("Foo") # activate path Foo over deps Foo
            @test Base.active_project() == joinpath(path, "Foo", "Project.toml")
            Pkg.activate(".")
            rm("Foo"; force = true, recursive = true)
            Pkg.activate("Foo") # activate path from developed Foo
            @test Base.active_project() == joinpath(path, "modules", "Foo", "Project.toml")
            Pkg.activate(".")
            Pkg.activate("./Foo") # activate empty directory Foo (sidestep the developed Foo)
            @test Base.active_project() == joinpath(path, "Foo", "Project.toml")
            Pkg.activate(".")
            Pkg.activate("Bar") # activate empty directory Bar
            @test Base.active_project() == joinpath(path, "Bar", "Project.toml")
            Pkg.activate(".")
            Pkg.add("Example") # non-deved deps should not be activated
            Pkg.activate("Example")
            @test Base.active_project() == joinpath(path, "Example", "Project.toml")
            Pkg.activate(".")
            cd(mkdir("tests"))
            Pkg.activate("Foo") # activate developed Foo from another directory
            @test Base.active_project() == joinpath(path, "modules", "Foo", "Project.toml")
            Pkg.activate() # activate LOAD_PATH project
            @test Base.ACTIVE_PROJECT[] === nothing
        end
    end
end

include("FakeTerminals.jl")
import .FakeTerminals.FakeTerminal

@testset "Pkg.precompile" begin
    # sequential precompile, depth-first
    isolate(loaded_depot = true) do;
        cd_tempdir() do tmp
            Pkg.activate(".")
            cd(mkdir("packages")) do
                Pkg.generate("Dep1")
                Pkg.generate("Dep2")
                Pkg.generate("Dep3")
                Pkg.generate("Dep4")
                Pkg.generate("Dep5")
                Pkg.generate("Dep6")
                Pkg.generate("Dep7")
                Pkg.generate("Dep8")
                Pkg.generate("NoVersion")
                open(joinpath("NoVersion", "Project.toml"), "w") do io
                    write(io, "name = \"NoVersion\"\nuuid = \"$(UUIDs.uuid4())\"")
                end
                Pkg.generate("BrokenDep")
                open(joinpath("BrokenDep", "src", "BrokenDep.jl"), "w") do io
                    write(io, "module BrokenDep\nerror()\nend")
                end
                Pkg.generate("TrailingTaskDep")
                open(joinpath("TrailingTaskDep", "src", "TrailingTaskDep.jl"), "w") do io
                    write(
                        io, """
                        module TrailingTaskDep
                        println(stderr, "waiting for IO to finish") # pretend to be a warning
                        sleep(2)
                        end"""
                    )
                end
                Pkg.generate("SlowPrecompile")
                open(joinpath("SlowPrecompile", "src", "SlowPrecompile.jl"), "w") do io
                    write(
                        io, """
                        module SlowPrecompile
                        sleep(10)
                        end"""
                    )
                end
            end
            Pkg.develop(Pkg.PackageSpec(path = "packages/Dep1"))

            Pkg.activate("Dep1")
            Pkg.develop(Pkg.PackageSpec(path = "packages/Dep2"))
            Pkg.activate("Dep2")
            Pkg.develop(Pkg.PackageSpec(path = "packages/Dep3"))

            Pkg.activate(".")
            Pkg.resolve()
            Pkg.precompile()

            iob = IOBuffer()
            ENV["JULIA_PKG_PRECOMPILE_AUTO"] = 1
            @info "Auto precompilation enabled"
            Pkg.develop(Pkg.PackageSpec(path = "packages/Dep4"))
            Pkg.develop(Pkg.PackageSpec(path = "packages/NoVersion")) # a package with no version number
            Pkg.build(io = iob) # should trigger auto-precomp
            @test occursin("Precompiling", String(take!(iob)))
            Pkg.precompile(io = iob)
            @test !occursin("Precompiling", String(take!(iob))) # test that the previous precompile was a no-op

            Pkg.precompile("Dep4", io = iob)
            @test !occursin("Precompiling", String(take!(iob))) # should be a no-op
            Pkg.precompile(["Dep4", "NoVersion"], io = iob)
            @test !occursin("Precompiling", String(take!(iob))) # should be a no-op

            Pkg.precompile(Pkg.PackageSpec(name = "Dep4"))
            @test !occursin("Precompiling", String(take!(iob))) # should be a no-op
            Pkg.precompile([Pkg.PackageSpec(name = "Dep4"), Pkg.PackageSpec(name = "NoVersion")])
            @test !occursin("Precompiling", String(take!(iob))) # should be a no-op

            ENV["JULIA_PKG_PRECOMPILE_AUTO"] = 0
            @info "Auto precompilation disabled"
            Pkg.develop(Pkg.PackageSpec(path = "packages/Dep5"))
            Pkg.precompile(io = iob)
            @test occursin("Precompiling", String(take!(iob)))

            ENV["JULIA_PKG_PRECOMPILE_AUTO"] = 1
            Pkg.develop(Pkg.PackageSpec(path = "packages/BrokenDep"))
            Pkg.build(io = iob) # should trigger auto-precomp and soft-error
            @test occursin("Precompiling", String(take!(iob)))

            ptoml = joinpath("packages", "BrokenDep", "Project.toml")
            lines = readlines(ptoml)
            open(joinpath("packages", "BrokenDep", "src", "BrokenDep.jl"), "w") do io
                write(io, "module BrokenDep\n\nend") # remove error
            end
            open(ptoml, "w") do io
                for line in lines
                    if startswith(line, "version = \"0.1.0\"")
                        println(io, replace(line, "version = \"0.1.0\"" => "version = \"0.1.1\"", count = 1)) # up version
                    else
                        println(io, line)
                    end
                end
            end
            Pkg.update("BrokenDep") # should trigger auto-precomp including the fixed BrokenDep
            Pkg.precompile(io = iob)
            @test !occursin("Precompiling", String(take!(iob))) # test that the previous precompile was a no-op

            # https://github.com/JuliaLang/Pkg.jl/pull/2142
            Pkg.build(; verbose = true)

            @testset "timing mode" begin
                iob = IOBuffer()
                Pkg.develop(Pkg.PackageSpec(path = "packages/Dep6"))
                Pkg.precompile(io = iob, timing = true)
                str = String(take!(iob))
                @test occursin("Precompiling", str)
                @test occursin(r"\d+\.\d+ s\b", str)
                @test occursin("Dep6", str)
                Pkg.precompile(io = iob)
                @test !occursin("Precompiling", String(take!(iob))) # test that the previous precompile was a no-op
            end

            dep8_path = git_init_package(tmp, joinpath("packages", "Dep8"))
            function clear_dep8_cache()
                rm(joinpath(Pkg.depots1(), "compiled", "v$(VERSION.major).$(VERSION.minor)", "Dep8"), force = true, recursive = true)
            end
            @testset "delayed precompilation with do-syntax" begin
                iob = IOBuffer()
                # Test that operations inside Pkg.precompile() do block don't trigger auto-precompilation
                Pkg.precompile(io = iob) do
                    Pkg.add(Pkg.PackageSpec(path = dep8_path))
                    Pkg.rm("Dep8")
                    clear_dep8_cache()
                    Pkg.add(Pkg.PackageSpec(path = dep8_path))
                end

                # The precompile should happen once at the end
                @test count(r"Precompiling", String(take!(iob))) == 1 # should only precompile once

                # Verify it was precompiled by checking a second call is a no-op
                Pkg.precompile(io = iob)
                @test !occursin("Precompiling", String(take!(iob)))
            end

            Pkg.rm("Dep8")

            @testset "autoprecompilation_enabled global control" begin
                iob = IOBuffer()
                withenv("JULIA_PKG_PRECOMPILE_AUTO" => nothing) do
                    original_state = Pkg._autoprecompilation_enabled
                    try
                        Pkg.autoprecompilation_enabled(false)
                        @test Pkg._autoprecompilation_enabled == false

                        # Operations should not trigger autoprecompilation when globally disabled
                        clear_dep8_cache()
                        Pkg.add(Pkg.PackageSpec(path = dep8_path), io = iob)
                        @test !occursin("Precompiling", String(take!(iob)))

                        # Manual precompile should still work
                        @test Base.isprecompiled(Base.identify_package("Dep8")) == false
                        Pkg.precompile(io = iob)
                        @test occursin("Precompiling", String(take!(iob)))
                        @test Base.isprecompiled(Base.identify_package("Dep8"))

                        # Re-enable autoprecompilation
                        Pkg.autoprecompilation_enabled(true)
                        @test Pkg._autoprecompilation_enabled == true

                        # Operations should now trigger autoprecompilation again
                        Pkg.rm("Dep8", io = iob)
                        clear_dep8_cache()
                        Pkg.add(Pkg.PackageSpec(path = dep8_path), io = iob)
                        @test Base.isprecompiled(Base.identify_package("Dep8"))
                        @test occursin("Precompiling", String(take!(iob)))

                    finally
                        # Restore original state
                        Pkg.autoprecompilation_enabled(original_state)
                    end
                end
            end

            @testset "instantiate" begin
                iob = IOBuffer()
                Pkg.activate("packages/Dep7")
                Pkg.resolve()
                @test isfile("packages/Dep7/Project.toml")
                @test isfile("packages/Dep7/Manifest.toml")
                Pkg.instantiate(io = iob) # with a Project.toml and Manifest.toml
                @test occursin("Precompiling", String(take!(iob)))

                Pkg.activate("packages/Dep8")
                @test isfile("packages/Dep8/Project.toml")
                @test !isfile("packages/Dep8/Manifest.toml")
                Pkg.instantiate(io = iob) # with only a Project.toml
                @test occursin("Precompiling", String(take!(iob)))
            end

            @testset "instantiate empty environment" begin
                cd_tempdir() do tmp
                    iob = IOBuffer()
                    # Test with empty Project.toml (no deps)
                    mkdir("empty_env1")
                    cd("empty_env1") do
                        write(
                            "Project.toml", """
                            name = "EmptyEnv"
                            uuid = "00000000-0000-0000-0000-000000000001"
                            """
                        )
                        Pkg.activate(".")
                        Pkg.instantiate(io = iob)
                        output = String(take!(iob))
                        @test occursin("Instantiate", output)
                        @test occursin("called on an empty environment", output)
                    end

                    # Test with empty Project.toml and empty Manifest.toml
                    mkdir("empty_env2")
                    cd("empty_env2") do
                        write(
                            "Project.toml", """
                            name = "EmptyEnv2"
                            uuid = "00000000-0000-0000-0000-000000000002"
                            """
                        )
                        write(
                            "Manifest.toml", """
                            julia_version = "$(VERSION)"
                            manifest_format = "2.0"
                            """
                        )
                        Pkg.activate(".")
                        Pkg.instantiate(io = iob)
                        output = String(take!(iob))
                        @test occursin("Instantiate", output)
                        @test occursin("called on an empty environment", output)
                    end
                end
            end

            ENV["JULIA_PKG_PRECOMPILE_AUTO"] = 0

            @testset "waiting for trailing tasks" begin
                Pkg.activate("packages/TrailingTaskDep")
                iob = IOBuffer()
                Pkg.precompile(io = iob)
                str = String(take!(iob))
                @test occursin("Precompiling", str)
                @test occursin("waiting for IO to finish", str) || occursin("Waiting for background task / IO / timer.", str)
            end

            @testset "pidlocked precompile" begin
                proj = joinpath(pwd(), "packages", "SlowPrecompile")
                # The two processes must both reach `Pkg.precompile` while the
                # 10 s precompilation of `SlowPrecompile` is running. Without
                # `--code-coverage=none`, a coverage run (as on CI) makes each
                # process compile Pkg from scratch, which takes long enough
                # under load that the second one arrives after the first has
                # finished.
                cmd = addenv(
                    `$(Base.julia_cmd()) --color=no --startup-file=no --code-coverage=none --project="$(pkgdir(Pkg))" -e "
                using Pkg
                Pkg.activate(\"$(escape_string(proj))\")
                Pkg.precompile()
            "`,
                    "JULIA_PKG_PRECOMPILE_AUTO" => "0",
                    "JULIA_DEPOT_PATH" => join(Base.DEPOT_PATH, Sys.iswindows() ? ";" : ":"),
                )
                iob1 = IOBuffer()
                iob2 = IOBuffer()
                try
                    Base.Experimental.@sync begin
                        @async run(pipeline(cmd, stderr = iob1, stdout = iob1))
                        @async run(pipeline(cmd, stderr = iob2, stdout = iob2))
                    end
                catch
                    println("pidlocked precompile tests failed:")
                    println("process 1:\n", String(take!(iob1)))
                    println("process 2:\n", String(take!(iob2)))
                    rethrow()
                end
                s1 = String(take!(iob1))
                s2 = String(take!(iob2))
                @test occursin("Precompiling", s1)
                @test occursin("Precompiling", s2)
                @test any(contains("Being precompiled by another process (pid: "), (s1, s2))
            end

        end
    end
    # ignoring circular deps, to avoid deadlock
    isolate() do;
        cd_tempdir() do tmp
            Pkg.activate(".")
            cd(mkdir("packages")) do
                Pkg.generate("CircularDep1")
                Pkg.generate("CircularDep2")
                Pkg.generate("CircularDep3")
            end
            Pkg.develop(Pkg.PackageSpec(path = "packages/CircularDep1"))
            Pkg.develop(Pkg.PackageSpec(path = "packages/CircularDep2"))
            Pkg.develop(Pkg.PackageSpec(path = "packages/CircularDep3"))

            Pkg.activate("CircularDep1")
            Pkg.develop(Pkg.PackageSpec(path = "packages/CircularDep2"))
            Pkg.activate("CircularDep2")
            Pkg.develop(Pkg.PackageSpec(path = "packages/CircularDep3"))
            Pkg.activate("CircularDep3")
            Pkg.develop(Pkg.PackageSpec(path = "packages/CircularDep1"))

            Pkg.activate(".")
            Pkg.resolve()

            ## Tests when circularity is in dependencies
            iob = IOBuffer()
            Pkg.precompile(io = iob)
            @test occursin("Circular dependency detected", String(take!(iob)))

            ## Tests when circularity goes through the active project
            Pkg.activate("CircularDep1")
            Pkg.resolve() # necessary because resolving in `Pkg.precompile` has been removed
            Pkg.precompile(io = iob)
            @test occursin("Circular dependency detected", String(take!(iob)))
            Pkg.activate(".")
            Pkg.activate("CircularDep2")
            Pkg.resolve() # necessary because resolving in `Pkg.precompile` has been removed
            Pkg.precompile(io = iob)
            @test occursin("Circular dependency detected", String(take!(iob)))
            Pkg.activate(".")
            Pkg.activate("CircularDep3")
            Pkg.resolve() # necessary because resolving in `Pkg.precompile` has been removed
            Pkg.precompile(io = iob)
            @test occursin("Circular dependency detected", String(take!(iob)))

            Pkg.activate(temp = true)
            Pkg.precompile() # precompile an empty env should be a no-op
            @test_throws PkgError Pkg.precompile("DoesNotExist") # fail to find a nonexistant dep in an empty env

            Pkg.add("Random")
            @test_throws PkgError Pkg.precompile("DoesNotExist")
            @test Pkg.precompile() === nothing # should be a no-op
        end
    end
end

@testset "add precompiles the dependents of packages it changes" begin
    isolate() do
        cd_tempdir() do tmp
            Pkg.activate(".")
            Pkg.add(name = "Example", version = "0.5.3")
            mkpath(joinpath("UsesExample", "src"))
            write(
                joinpath("UsesExample", "Project.toml"), """
                name = "UsesExample"
                uuid = "5d3e2b35-6a3c-4c1e-9d1f-0b6a4e7c2f11"
                version = "0.1.0"

                [deps]
                Example = "7876af07-990d-54b4-ab0e-23690620f79a"
                """
            )
            write(joinpath("UsesExample", "src", "UsesExample.jl"), "module UsesExample\nimport Example\nend\n")
            Pkg.develop(path = "UsesExample")
            Pkg.precompile()
            iob = IOBuffer()
            withenv("JULIA_PKG_PRECOMPILE_AUTO" => 1) do
                Pkg.add(name = "Example", version = "0.5.1"; io = iob)
            end
            @test occursin("UsesExample", String(take!(iob)))
            @test Base.isprecompiled(Base.identify_package("UsesExample"))
            Pkg.precompile(io = iob)
            @test !occursin("Precompiling", String(take!(iob)))
        end
    end
end

@testset "add precompiles the dependents of indirect dependencies it changes" begin
    isolate() do
        cd_tempdir() do tmp
            Pkg.activate(".")
            mkpath(joinpath("UsesExample", "src"))
            write(
                joinpath("UsesExample", "Project.toml"), """
                name = "UsesExample"
                uuid = "5d3e2b35-6a3c-4c1e-9d1f-0b6a4e7c2f11"
                version = "0.1.0"

                [deps]
                Example = "7876af07-990d-54b4-ab0e-23690620f79a"
                """
            )
            write(joinpath("UsesExample", "src", "UsesExample.jl"), "module UsesExample\nimport Example\nend\n")
            Pkg.develop(path = "UsesExample")
            Pkg.precompile()
            mkpath(joinpath("PinsExample", "src"))
            write(
                joinpath("PinsExample", "Project.toml"), """
                name = "PinsExample"
                uuid = "0c3f61a2-8f0e-4c5e-b6a4-3f6d2a9c1e77"
                version = "0.1.0"

                [deps]
                Example = "7876af07-990d-54b4-ab0e-23690620f79a"

                [compat]
                Example = "=0.5.1"
                """
            )
            write(joinpath("PinsExample", "src", "PinsExample.jl"), "module PinsExample\nimport Example\nend\n")
            git_init_and_commit("PinsExample")
            iob = IOBuffer()
            withenv("JULIA_PKG_PRECOMPILE_AUTO" => 1) do
                Pkg.add(path = "PinsExample"; io = iob)
            end
            @test Pkg.dependencies()[UUID("7876af07-990d-54b4-ab0e-23690620f79a")].version == v"0.5.1"
            @test occursin("UsesExample", String(take!(iob)))
            @test Base.isprecompiled(Base.identify_package("UsesExample"))
        end
    end
end

@testset "Pkg.API.check_package_name: Error message if package name ends in .jl" begin
    @test_throws Pkg.Types.PkgError("`Example.jl` is not a valid package name. Perhaps you meant `Example`") Pkg.API.check_package_name("Example.jl")
end

@testset "issue #2587, PR #2589: `Pkg.PackageSpec` accepts `Union{UUID, AbstractString, Nothing}` for `uuid`" begin
    @testset begin
        xs = [
            Pkg.PackageSpec(uuid = Base.UUID(0)),
            Pkg.PackageSpec(uuid = Base.UUID("00000000-0000-0000-0000-000000000000")),
            Pkg.PackageSpec(uuid = "00000000-0000-0000-0000-000000000000"),
            Pkg.PackageSpec(uuid = strip("00000000-0000-0000-0000-000000000000")), # `strip` returns a `SubString{String}`, which is an `AbstractString` but is not a `String`
        ]
        for x in xs
            @test x isa Pkg.PackageSpec
            @test x.uuid isa Base.UUID
            @test x.uuid == Base.UUID(0)
        end
    end

    @testset begin
        xs = [
            Pkg.PackageSpec(),
            Pkg.PackageSpec(uuid = nothing),
        ]
        for x in xs
            @test x isa Pkg.PackageSpec
            @test x.uuid === nothing
        end
    end
end

@testset "version strings with build metadata (#3335, #4063)" begin
    pkg = Pkg.PackageSpec(name = "Foo_jll", version = "2024.2.0+0")
    Pkg.API.handle_package_input!(pkg)
    @test pkg.version === v"2024.2.0+0"
    pkg = Pkg.PackageSpec(name = "Foo_jll", version = "2024.x+0")
    @test_throws PkgError Pkg.API.handle_package_input!(pkg)
end

@testset "set number of concurrent requests" begin
    @test Pkg.Types.num_concurrent_downloads() == 8
    withenv("JULIA_PKG_CONCURRENT_DOWNLOADS" => "5") do
        @test Pkg.Types.num_concurrent_downloads() == 5
    end
    withenv("JULIA_PKG_CONCURRENT_DOWNLOADS" => "0") do
        @test_throws ErrorException Pkg.Types.num_concurrent_downloads()
    end
end

@testset "`[compat]` entries for `julia`" begin
    isolate(loaded_depot = true) do;
        mktempdir() do tempdir
            pathf = git_init_package(tempdir, joinpath(@__DIR__, "test_packages", "FarFuture"))
            pathp = git_init_package(tempdir, joinpath(@__DIR__, "test_packages", "FarPast"))
            @test_throws "julia version requirement for package" Pkg.add(path = pathf)
            @test_throws "julia version requirement for package" Pkg.add(path = pathp)
        end
    end
end

@testset "allow_reresolve parameter" begin
    isolate(loaded_depot = false, linked_reg = false) do; # starts without registries
        mktempdir() do tempdir
            Pkg.Registry.add(url = "https://github.com/JuliaRegistries/Test")
            # AllowReresolveTest has Example v0.5.1 which is yanked in the test registry.
            test_dir = joinpath(tempdir, "AllowReresolveTest")

            # Test that we can build and test with allow_reresolve=true
            copy_test_package(tempdir, "AllowReresolveTest")
            Pkg.activate(joinpath(tempdir, "AllowReresolveTest"))
            @test Pkg.build(; allow_reresolve = true) == nothing

            rm(test_dir, force = true, recursive = true)
            copy_test_package(tempdir, "AllowReresolveTest")
            Pkg.activate(joinpath(tempdir, "AllowReresolveTest"))
            @test Pkg.test(; allow_reresolve = true) == nothing

            # Test that allow_reresolve=false fails with the broken manifest
            rm(test_dir, force = true, recursive = true)
            copy_test_package(tempdir, "AllowReresolveTest")
            Pkg.activate(joinpath(tempdir, "AllowReresolveTest"))
            @test_throws Pkg.Resolve.ResolverError Pkg.build(; allow_reresolve = false)

            rm(test_dir, force = true, recursive = true)
            copy_test_package(tempdir, "AllowReresolveTest")
            Pkg.activate(joinpath(tempdir, "AllowReresolveTest"))
            @test_throws Pkg.Resolve.ResolverError Pkg.test(; allow_reresolve = false)
        end
    end
end

@testset "Yanked package handling" begin
    isolate() do;
        mktempdir() do tempdir
            # Copy the yanked test environment
            test_env_dir = joinpath(tempdir, "yanked_test")
            copy_test_fixture(joinpath(@__DIR__, "manifest", "yanked"), test_env_dir)
            Pkg.activate(test_env_dir)

            @testset "status shows yanked packages" begin
                iob = IOBuffer()
                Pkg.status(io = iob)
                status_output = String(take!(iob))

                @test occursin("Mocking v0.7.4 [yanked]", status_output)
                @test occursin("Package versions marked with [yanked] have been pulled from their registry.", status_output)
            end
            @testset "resolve error shows yanked packages warning" begin
                # Try to add a package that will cause resolve conflicts with yanked package
                iob = IOBuffer()
                @test_throws Pkg.Resolve.ResolverError Pkg.add("Example"; preserve = Pkg.PRESERVE_ALL, io = iob)
                error_output = String(take!(iob))

                @test occursin("The following package versions were yanked from their registry and are not resolvable:", error_output)
                @test occursin("Mocking [78c3b35d] 0.7.4", error_output)
            end
        end
    end
end

@testset "Pkg.activate warns on loaded module mismatch" begin
    isolate(loaded_depot = true) do
        mktempdir() do tmp
            uuid = string(UUIDs.uuid4())
            # Two sibling source trees for a package "MyDep" with the same
            # UUID but distinct content / paths.
            function make_pkg(dir, marker)
                mkpath(joinpath(dir, "src"))
                write(
                    joinpath(dir, "Project.toml"),
                    """
                    name = "MyDep"
                    uuid = "$uuid"
                    version = "0.1.0"
                    """,
                )
                return write(
                    joinpath(dir, "src", "MyDep.jl"),
                    "module MyDep\nconst MARKER = $(repr(marker))\nend\n",
                )
            end
            pkg_a = joinpath(tmp, "a", "MyDep")
            pkg_b = joinpath(tmp, "b", "MyDep")
            make_pkg(pkg_a, "A")
            make_pkg(pkg_b, "B")

            function make_env(dir, src)
                mkpath(dir)
                write(
                    joinpath(dir, "Project.toml"),
                    """
                    [deps]
                    MyDep = "$uuid"
                    """,
                )
                return write(
                    joinpath(dir, "Manifest.toml"),
                    """
                    julia_version = "$(VERSION)"
                    manifest_format = "2.0"

                    [[deps.MyDep]]
                    path = $(repr(src))
                    uuid = "$uuid"
                    version = "0.1.0"
                    """,
                )
            end
            env_a = joinpath(tmp, "envA")
            env_b = joinpath(tmp, "envB")
            make_env(env_a, pkg_a)
            make_env(env_b, pkg_b)

            depot_path = join(Base.DEPOT_PATH, Sys.iswindows() ? ";" : ":")
            function run_script(script)
                cmd = addenv(
                    `$(Base.julia_cmd()) --color=no --startup-file=no --project=$(pkgdir(Pkg)) -e $script`,
                    "JULIA_DEPOT_PATH" => depot_path,
                    "JULIA_LOAD_PATH" => nothing,
                    "JULIA_PROJECT" => nothing,
                    "JULIA_PKG_PRECOMPILE_AUTO" => "0",
                )
                iob = IOBuffer()
                proc = run(pipeline(ignorestatus(cmd), stdout = iob, stderr = iob))
                out = String(take!(iob))
                if !success(proc)
                    @info "subprocess failed" exit = proc.exitcode output = out
                end
                return success(proc), out
            end

            @testset "warns on path mismatch" begin
                ok, out = run_script(
                    """
                    using Pkg
                    Pkg.activate($(repr(env_a)); io = devnull)
                    using MyDep
                    Pkg.activate($(repr(env_b)))
                    """
                )
                @test ok
                @test occursin("Some loaded packages differ", out)
                @test occursin("MyDep", out)
            end

            @testset "no warning when re-activating same env" begin
                ok, out = run_script(
                    """
                    using Pkg
                    Pkg.activate($(repr(env_a)); io = devnull)
                    using MyDep
                    Pkg.activate($(repr(env_a)))
                    """
                )
                @test ok
                @test !occursin("Some loaded packages differ", out)
            end

            @testset "warning suppressed on repeated activation" begin
                ok, out = run_script(
                    """
                    using Pkg
                    Pkg.activate($(repr(env_a)); io = devnull)
                    using MyDep
                    Pkg.activate($(repr(env_b)); io = devnull)  # primes the warned-set
                    Pkg.activate($(repr(env_a)); io = devnull)
                    Pkg.activate($(repr(env_b)))                # should not warn again
                    """
                )
                @test ok
                @test !occursin("Some loaded packages differ", out)
            end
        end
    end
end

@testset "Pkg.API._depot_package_slug" begin
    sep = Base.Filesystem.path_separator
    base = join(["", "home", "user", ".julia", "packages", "Foo", "abcd1234", "src", "Foo.jl"], sep)
    @test Pkg.API._depot_package_slug(base) == "abcd1234"
    @test Pkg.API._depot_package_slug(join(["", "tmp", "Foo", "src", "Foo.jl"], sep)) === nothing
end

@testset "resolver backends" begin
    isolate(loaded_depot = true) do
        # the legacy maxsum resolver stays selectable
        withenv("JULIA_PKG_RESOLVER" => "maxsum") do
            Pkg.add(TEST_PKG.name)
            @test haskey(Pkg.dependencies(), TEST_PKG.uuid)
            Pkg.rm(TEST_PKG.name)
        end
        # unknown backends error
        withenv("JULIA_PKG_RESOLVER" => "bogus") do
            @test_throws PkgError Pkg.add(TEST_PKG.name)
        end
        # requirements matching no available version are reported directly
        err = try
            Pkg.add(PackageSpec(name = TEST_PKG.name, version = "99"))
            nothing
        catch e
            e
        end
        @test err isa ResolverError
        @test occursin("no available version matches the requirement `99`", err.msg)
        @test occursin("available versions are:", err.msg)
        # a requirement newer than every version suggests updating the registries (#3713)
        @test occursin("registry up", err.msg)
        err = try
            Pkg.add(PackageSpec(name = TEST_PKG.name, version = "0.4.99"))
            nothing
        catch e
            e
        end
        @test err isa ResolverError
        @test occursin("no available version matches the requirement `0.4.99`", err.msg)
        @test !occursin("registry up", err.msg)
        # conflicting requirements get a diagnosis with verified fixes
        err = try
            Pkg.add(
                [
                    PackageSpec(name = "DataFrames", version = "1.7"),
                    PackageSpec(name = "PrettyTables", version = "1"),
                ]
            )
            nothing
        catch e
            e
        end
        @test err isa ResolverError
        @test occursin("Unsatisfiable requirements detected — 1 conflict", err.msg)
        @test occursin("your compat restricts DataFrames", err.msg)
        @test occursin("relax your compat on PrettyTables", err.msg)
        @test occursin("→ allows: DataFrames", err.msg)
    end
end

end # module APITests
