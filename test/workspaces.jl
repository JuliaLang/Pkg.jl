module WorkspaceTest

import ..Pkg # ensure we are using the correct Pkg
using Test
using TOML
using UUIDs
using ..Utils
using ..Pkg.Resolve: ResolverError

temp_pkg_dir() do project_path
    cd(project_path) do;
        with_temp_env() do
            name = "MonorepoSub"
            rm(name, force = true, recursive = true)
            Pkg.generate(name)
            cd("MonorepoSub") do
                Pkg.activate(".")
                # Add Example, Crayons, PrivatePackage to the "MonorepoSub" package
                Pkg.add("Example")
                Pkg.add(; name = "Crayons", version = "v4.0.3")
                Pkg.compat("Crayons", "=4.0.0, =4.0.1, =4.0.2, =4.0.3")
                Pkg.generate("PrivatePackage")
                Pkg.develop(path = "PrivatePackage")
                d = TOML.parsefile("Project.toml")
                d["workspace"] = Dict("projects" => ["test", "docs", "benchmarks", "PrivatePackage"])
                d["sources"] = Dict("PrivatePackage" => Dict("path" => "PrivatePackage"))
                Pkg.Types.write_project(d, "Project.toml")
                write(
                    "src/MonorepoSub.jl", """
                        module MonorepoSub
                        using Example, Crayons, PrivatePackage
                        end
                    """
                )

                # Add some deps to PrivatePackage
                Pkg.activate("PrivatePackage")
                Pkg.add(; name = "Chairmarks", version = v"1.1.2")
                @test !isfile("PrivatePackage/Manifest.toml")
                d = TOML.parsefile("PrivatePackage/Project.toml")
                d["workspace"] = Dict("projects" => ["test"])
                Pkg.Types.write_project(d, "PrivatePackage/Project.toml")
                write(
                    "PrivatePackage/src/PrivatePackage.jl", """
                    module PrivatePackage
                        using Chairmarks
                    end
                    """
                )
                io = IOBuffer()
                Pkg.status(; io)
                status = String(take!(io))
                for pkg in ["Crayons v", "Example v", "TestSpecificPackage v"]
                    @test !occursin(pkg, status)
                end
                @test occursin("Chairmarks v", status)

                # Make a test subproject in PrivatePackage
                # Note that this is a "nested subproject" since in this environment
                # PrivatePackage is a subproject of MonorepoSub
                mkdir("PrivatePackage/test")
                Pkg.activate("PrivatePackage/test")
                # This adds too many packages to the Project file...
                Pkg.add("Test")
                Pkg.develop(path = "PrivatePackage")
                @test length(Pkg.project().dependencies) == 2
                write(
                    "PrivatePackage/test/runtests.jl", """
                        using Test
                        using PrivatePackage
                    """
                )
                # A nested subproject should still use the root base manifest
                @test !isfile("PrivatePackage/test/Manifest.toml")
                # Test status shows deps in test-subproject + base (MonoRepoSub)
                io = IOBuffer()
                Pkg.status(; io)
                status = String(take!(io))
                for pkg in ["Crayons", "Example", "TestSpecificPackage"]
                    @test !occursin(pkg, status)
                end
                @test occursin("Test v", status)

                Pkg.status(; io, workspace = true)
                status = String(take!(io))
                for pkg in ["Crayons", "Example", "Test"]
                    @test occursin(pkg, status)
                end

                # Add tests to MonorepoSub
                mkdir("test")
                Pkg.activate("test")
                # Test specific deps
                Pkg.add("Test")
                Pkg.add("Crayons")
                Pkg.compat("Crayons", "=4.0.1, =4.0.2, =4.0.3, =4.0.4")
                Pkg.develop(; path = ".")
                # Compat in base package should prevent updating to 4.0.4
                Pkg.update()
                @test Pkg.dependencies()[UUID("a8cc5b0e-0ffa-5ad4-8c14-923d3ee1735f")].version == v"4.0.3"
                Pkg.generate("TestSpecificPackage")
                Pkg.develop(path = "TestSpecificPackage")
                d = TOML.parsefile("test/Project.toml")
                d["sources"] = Dict("TestSpecificPackage" => Dict("path" => "../TestSpecificPackage"))
                Pkg.Types.write_project(d, "test/Project.toml")

                @test !isfile("test/Manifest.toml")
                write(
                    "test/runtests.jl", """
                        using Test
                        using Crayons
                        using TestSpecificPackage
                        using MonorepoSub
                    """
                )

                Pkg.activate(".")
                env = Pkg.Types.EnvCache()
                hash_1 = Pkg.Types.workspace_resolve_hash(env)
                Pkg.activate("PrivatePackage")
                env = Pkg.Types.EnvCache()
                hash_2 = Pkg.Types.workspace_resolve_hash(env)
                Pkg.activate("test")
                env = Pkg.Types.EnvCache()
                hash_3 = Pkg.Types.workspace_resolve_hash(env)
                Pkg.activate("PrivatePackage/test")
                env = Pkg.Types.EnvCache()
                hash_4 = Pkg.Types.workspace_resolve_hash(env)

                @test hash_1 == hash_2 == hash_3 == hash_4

                # Test workspace option for update, pin, free
                Pkg.activate(".")
                # Chairmarks is only a dep of the PrivatePackage subproject, not the root
                all_deps = Pkg.dependencies()
                chairmarks_uuid = only([uuid for (uuid, info) in all_deps if info.name == "Chairmarks"])
                @test all_deps[chairmarks_uuid].version == v"1.1.2"

                # update without workspace should not touch Chairmarks (not a root dep)
                Pkg.update()
                Pkg.dependencies(chairmarks_uuid) do pkg
                    @test pkg.version == v"1.1.2"
                end

                # update with workspace=true should update Chairmarks from the subproject
                Pkg.update(; workspace = true)
                Pkg.dependencies(chairmarks_uuid) do pkg
                    @test pkg.version > v"1.1.2"
                end

                # Test that the subprojects are working
                # The subprocesses run no Pkg code; with coverage enabled they
                # could not use native code for the packages they load.
                julia = `$(Base.julia_cmd()) --startup-file=no --code-coverage=none`
                @test success(run(`$(julia) --project="test" test/runtests.jl`))
                @test success(run(`$(julia) --project -e 'using MonorepoSub'`))
                @test success(run(`$(julia) --project="PrivatePackage" -e 'using PrivatePackage'`))
                @test success(run(`$(julia) --project="PrivatePackage/test" PrivatePackage/test/runtests.jl`))

                rm("Manifest.toml")
                Pkg.activate(".")
                Pkg.resolve()
                # Resolve should have fixed the manifest so that everything above works from the existing project files
                @test success(run(`$(julia) --project="test" test/runtests.jl`))
                @test success(run(`$(julia) --project -e 'using MonorepoSub'`))
                @test success(run(`$(julia) --project="PrivatePackage" -e 'using PrivatePackage'`))
                @test success(run(`$(julia) --project="PrivatePackage/test" PrivatePackage/test/runtests.jl`))
            end
        end
    end
end

@testset "test resolve with tree hash" begin
    isolate() do
        mktempdir() do dir
            path = copy_test_package(dir, "WorkspaceTestInstantiate")
            cd(path) do
                with_current_env() do
                    withenv("JULIA_PKG_PRECOMPILE_AUTO" => "1") do
                        @test !isfile("Manifest.toml")
                        @test !isfile("test/Manifest.toml")
                        Pkg.test()
                        @test isfile("Manifest.toml")
                        @test !isfile("test/Manifest.toml")
                        rm(joinpath(DEPOT_PATH[1], "packages", "Example"); recursive = true)
                        Pkg.test()
                    end
                end
            end
        end
    end
end

@testset "resolver errors name the workspace project file" begin
    isolate(loaded_depot = true) do
        mktempdir() do dir
            function workspace(members)
                root = joinpath(dir, "ws")
                rm(root; force = true, recursive = true)
                mkpath(root)
                write(joinpath(root, "Project.toml"), "[workspace]\nprojects = [\"Sub1\", \"Sub2\"]\n")
                for (name, toml) in members
                    mkpath(joinpath(root, name))
                    write(joinpath(root, name, "Project.toml"), toml)
                end
                Pkg.activate(root)
                return try
                    Pkg.resolve()
                    nothing
                catch e
                    e
                end
            end
            # the files are named with the platform's path separator
            sub1 = joinpath("Sub1", "Project.toml")
            sub2 = joinpath("Sub2", "Project.toml")
            # compat entries in different members conflict: the diagnosis
            # attributes each one to the line of the file it is written on, and
            # the fixes say which entry to relax
            err = workspace(
                [
                    "Sub1" => """
                        [deps]
                        DataFrames = "a93c6f00-e57d-5684-b7b6-d8193f3e46c0"

                        [compat]
                        DataFrames = "1.7"
                        """,
                    "Sub2" => """
                        [deps]
                        PrettyTables = "08abe8d2-0d0c-5749-adfa-8a2ac140af0d"

                        [compat]
                        PrettyTables = "1"
                        """,
                ]
            )
            @test err isa ResolverError
            @test occursin("Conflict 1: DataFrames ($sub1:2)", err.msg)
            @test occursin("your compat ($sub1:5) restricts DataFrames", err.msg)
            @test occursin("your compat ($sub2:5) restricts PrettyTables", err.msg)
            @test occursin("relax your compat on PrettyTables ($sub2:5)", err.msg)
            @test occursin("relax your compat on DataFrames ($sub1:5)", err.msg)
            @test occursin("drop dependency DataFrames ($sub1:2)", err.msg)
            @test !occursin("your compat restricts", err.msg)
            # entries on the same package that admit nothing in common are
            # caught before resolving, and listed per file
            err = workspace(
                [
                    "Sub1" => """
                        [deps]
                        JSON = "682c06a0-de6a-54ab-a142-c8b1cf79cde6"

                        [compat]
                        JSON = "0.21"
                        """,
                    "Sub2" => """
                        [deps]
                        JSON = "682c06a0-de6a-54ab-a142-c8b1cf79cde6"

                        [compat]
                        JSON = "1"
                        """,
                ]
            )
            @test err isa ResolverError
            @test occursin("workspace compatibility", err.msg)
            @test occursin("* $sub1: JSON = \"0.21\"", err.msg)
            @test occursin("* $sub2: JSON = \"1\"", err.msg)
        end
    end
end

@testset "workspace path resolution issue #4222" begin
    isolate() do
        mktempdir() do dir
            path = copy_test_package(dir, "WorkspacePathResolution")
            cd(path) do
                with_current_env() do
                    # First resolve SubProjectB (non-root project) without existing Manifest
                    Pkg.activate("SubProjectB")
                    @test !isfile("Manifest.toml")
                    # Should be able to find SubProjectA and succeed
                    Pkg.update()
                end
            end
        end
    end
end

@testset "precompile deps of other workspace projects" begin
    isolate() do
        mktempdir() do dir
            path = copy_test_package(dir, "WorkspaceTestInstantiate")
            cd(path) do
                with_current_env() do
                    Pkg.instantiate(workspace = true)
                    # Example is only a dep of the `test` project of the workspace
                    io = IOBuffer()
                    Pkg.precompile("Example"; workspace = true, io)
                    @test occursin("Example", String(take!(io)))
                    @test_throws Pkg.Types.PkgError Pkg.precompile("DoesNotExist"; workspace = true)
                end
            end
        end
    end
end

# Test that workspace child projects with [sources] pointing to parent work correctly
# This was broken in 1.12.3 due to stale assertions after #4539
@testset "workspace sources pointing to parent package" begin
    mktempdir() do dir
        path = copy_test_package(dir, "WorkspaceSourcesParent")
        cd(path) do
            with_current_env() do
                # Activate the docs subproject which has [sources] WorkspaceSourcesParent = {path = ".."}
                Pkg.activate("docs")
                @test !isfile("Manifest.toml")
                # This should succeed without AssertionError
                Pkg.instantiate()
                @test isfile("Manifest.toml")
                # Verify the manifest has the correct path for the parent package
                manifest = TOML.parsefile("Manifest.toml")
                parent_entry = only(manifest["deps"]["WorkspaceSourcesParent"])
                @test parent_entry["path"] == "."
                # Verify the Project.toml sources path was NOT corrupted (issue #4575)
                # The path should remain ".." (project-relative), not "." (manifest-relative)
                project = TOML.parsefile("docs/Project.toml")
                @test project["sources"]["WorkspaceSourcesParent"]["path"] == ".."
            end
        end
    end
end

# Operations in a workspace project must not copy the base project's `[sources]` into
# it, nor add a source for the base project itself (#4237)
@testset "sources are not duplicated into workspace projects" begin
    mktempdir() do dir
        cd(dir) do
            with_current_env() do
                Pkg.generate("PathDep")
                Pkg.generate("Extra")
                Pkg.generate("BasePkg")
                base_uuid = TOML.parsefile("BasePkg/Project.toml")["uuid"]
                pathdep_uuid = TOML.parsefile("PathDep/Project.toml")["uuid"]
                Pkg.activate("BasePkg")
                Pkg.develop(path = "PathDep")
                d = TOML.parsefile("BasePkg/Project.toml")
                d["workspace"] = Dict("projects" => ["test"])
                Pkg.Types.write_project(d, "BasePkg/Project.toml")
                mkdir("BasePkg/test")
                Pkg.Types.write_project(
                    Dict("deps" => Dict("BasePkg" => base_uuid, "PathDep" => pathdep_uuid)),
                    "BasePkg/test/Project.toml"
                )
                Pkg.activate("BasePkg/test")
                Pkg.develop(path = "Extra")
                @test Pkg.is_manifest_current(Pkg.Types.Context()) === true
                project = TOML.parsefile("BasePkg/test/Project.toml")
                @test collect(keys(project["sources"])) == ["Extra"]
                base_project = TOML.parsefile("BasePkg/Project.toml")
                @test base_project["sources"] == Dict("PathDep" => Dict("path" => "../PathDep"))
                # Resolving keeps things as they are
                Pkg.resolve()
                project = TOML.parsefile("BasePkg/test/Project.toml")
                @test collect(keys(project["sources"])) == ["Extra"]
                # A source that differs from the one in the base project is still recorded
                cp("PathDep", "PathDep2")
                Pkg.develop(path = "PathDep2")
                project = TOML.parsefile("BasePkg/test/Project.toml")
                @test project["sources"]["PathDep"]["path"] == "../../PathDep2"
            end
        end
    end
end

@testset "Pkg.test does not rewrite a workspace member's project (#4356)" begin
    isolate() do
        mktempdir() do dir
            cd(dir) do
                with_current_env() do
                    Pkg.generate("A")
                    Pkg.generate("B")

                    a_uuid = TOML.parsefile("A/Project.toml")["uuid"]
                    b_project_file = "B/Project.toml"
                    b_project = TOML.parsefile(b_project_file)
                    b_project["deps"] = Dict("A" => a_uuid)
                    b_project["workspace"] = Dict("projects" => ["test"])
                    Pkg.Types.write_project(b_project, b_project_file)

                    mkpath("B/test")
                    write("B/test/runtests.jl", "using B, Test\n@test B isa Module\n")
                    Pkg.Types.write_project(
                        Dict(
                            "deps" => Dict(
                                "B" => b_project["uuid"],
                                "Test" => string(Base.PkgId(Test).uuid),
                            ),
                        ),
                        "B/test/Project.toml",
                    )
                    Pkg.Types.write_project(
                        Dict("workspace" => Dict("projects" => ["A", "B"])),
                        "Project.toml",
                    )

                    project_before = read(b_project_file, String)
                    Pkg.activate("B")
                    Pkg.test()
                    @test read(b_project_file, String) == project_before
                end
            end
        end
    end
end

@testset "selective workspace instantiate" begin
    isolate() do
        mktempdir() do dir
            path = copy_test_package(dir, "WorkspaceTestInstantiate")
            cd(path) do
                with_current_env() do
                    Pkg.activate(".")
                    Pkg.add("Crayons")
                    Pkg.resolve()
                    @test isfile("Manifest.toml")

                    manifest = Pkg.Types.read_manifest("Manifest.toml")
                    example_uuid = UUID("7876af07-990d-54b4-ab0e-23690620f79a")
                    crayons_uuid = UUID("a8cc5b0e-0ffa-5ad4-8c14-923d3ee1735f")
                    @test haskey(manifest.deps, example_uuid)
                    @test haskey(manifest.deps, crayons_uuid)

                    depot_path = first(Pkg.depots())
                    packages_dir = joinpath(depot_path, "packages")
                    for pkg_name in ["Example", "Crayons"]
                        pkg_dir = joinpath(packages_dir, pkg_name)
                        rm(pkg_dir, recursive = true, force = true)
                    end

                    Pkg.instantiate(workspace = false)
                    example_installed = isdir(joinpath(packages_dir, "Example"))
                    crayons_installed = isdir(joinpath(packages_dir, "Crayons"))
                    @test crayons_installed
                    @test !example_installed

                    rm(joinpath(packages_dir, "Crayons"), recursive = true, force = true)
                    Pkg.instantiate(workspace = true)
                    example_installed = isdir(joinpath(packages_dir, "Example"))
                    crayons_installed = isdir(joinpath(packages_dir, "Crayons"))
                    @test crayons_installed
                    @test example_installed

                    rm(joinpath(packages_dir, "Example"), recursive = true, force = true)
                    ctx = Pkg.Types.Context()
                    @test Pkg.Operations.is_instantiated(ctx.env, false)
                    @test !Pkg.Operations.is_instantiated(ctx.env, true)
                end
            end
        end
    end
end

@testset "selective workspace instantiate without manifest" begin
    isolate() do
        mktempdir() do dir
            path = copy_test_package(dir, "WorkspaceTestInstantiate")
            cd(path) do
                with_current_env() do
                    example_uuid = UUID("7876af07-990d-54b4-ab0e-23690620f79a")
                    crayons_uuid = UUID("a8cc5b0e-0ffa-5ad4-8c14-923d3ee1735f")

                    Pkg.activate(".")
                    Pkg.add("Crayons")
                    Pkg.resolve()

                    depot_path = first(Pkg.depots())
                    packages_dir = joinpath(depot_path, "packages")

                    # Exercise instantiate's no-manifest fallback.
                    rm("Manifest.toml", force = true)
                    for pkg_name in ["Example", "Crayons"]
                        rm(joinpath(packages_dir, pkg_name), recursive = true, force = true)
                    end

                    Pkg.activate("test")
                    Pkg.instantiate(workspace = false)
                    @test isdir(joinpath(packages_dir, "Example"))
                    @test !isdir(joinpath(packages_dir, "Crayons"))

                    @test isfile("Manifest.toml")
                    manifest = Pkg.Types.read_manifest("Manifest.toml")
                    @test haskey(manifest.deps, example_uuid)
                    @test haskey(manifest.deps, crayons_uuid)

                    # What is recorded does not depend on what was installed
                    member_manifest = read("Manifest.toml", String)
                    rm("Manifest.toml")
                    Pkg.instantiate(workspace = true)
                    @test isdir(joinpath(packages_dir, "Crayons"))
                    @test read("Manifest.toml", String) == member_manifest
                end
            end
        end
    end
end

@testset "instantiating a workspace project skips weak dependencies needed elsewhere" begin
    isolate() do
        mktempdir() do dir
            # InverseFunctions is a weak dependency of LogExpFunctions
            mkdir(joinpath(dir, "member"))
            write(
                joinpath(dir, "Project.toml"), """
                [deps]
                InverseFunctions = "3587e190-3f89-42d0-90ee-14403ec27112"
                [workspace]
                projects = ["member"]
                """
            )
            write(
                joinpath(dir, "member", "Project.toml"), """
                [deps]
                LogExpFunctions = "2ab3a3ac-af41-5b50-aa03-7779005ae688"
                """
            )
            with_pkg_env(joinpath(dir, "member")) do
                Pkg.instantiate()
                packages_dir = joinpath(first(Pkg.depots()), "packages")
                @test isdir(joinpath(packages_dir, "LogExpFunctions"))
                @test !isdir(joinpath(packages_dir, "InverseFunctions"))
                @test Pkg.Operations.is_instantiated(Pkg.Types.EnvCache())
            end
        end
    end
end

# https://github.com/JuliaLang/Pkg.jl/issues/4726
@testset "workspace precompile reaches every project in the workspace" begin
    isolate(loaded_depot = true) do
        mktempdir() do dir
            path = copy_test_package(dir, "WorkspaceNestedPrecompile")
            cd(path) do
                with_current_env() do
                    Pkg.activate(".")
                    Pkg.resolve()

                    iob = IOBuffer()
                    Pkg.precompile(workspace = true, io = iob)
                    take!(iob)

                    # `Example` is a dependency of the test project of a workspace member,
                    # so it is two levels down from the project that was precompiled.
                    Pkg.activate("Inner/test")
                    @test Base.isprecompiled(Base.identify_package("Example"))
                    @test Base.isprecompiled(Base.identify_package("InnerPkg"))
                    Pkg.precompile(io = iob)
                    @test !occursin("Precompiling", String(take!(iob)))
                end
            end
        end
    end
end

@testset "workspace instantiate precompiles the whole workspace" begin
    isolate(loaded_depot = true) do
        mktempdir() do dir
            path = copy_test_package(dir, "WorkspaceNestedPrecompile")
            cd(path) do
                with_current_env() do
                    Pkg.activate(".")
                    withenv("JULIA_PKG_PRECOMPILE_AUTO" => 1) do
                        Pkg.instantiate(workspace = true)
                    end

                    Pkg.activate("Inner/test")
                    @test Base.isprecompiled(Base.identify_package("Example"))
                    @test Base.isprecompiled(Base.identify_package("InnerPkg"))
                end
            end
        end
    end
end

# `Pkg.test` of a workspace member whose test dependencies come from `[extras]`/`[targets]`
# must resolve the member's relative `[sources]` against the member's own directory, not
# against the active project (here the workspace root).
@testset "Pkg.test of a workspace member with relative [sources] from the workspace root" begin
    isolate() do
        mktempdir() do dir
            path = copy_test_package(dir, "WorkspaceTestMemberSources")
            cd(path) do
                with_current_env() do
                    Pkg.activate(".")
                    Pkg.instantiate()
                    Pkg.test("B")
                    # The member's own project file keeps its relative source path
                    @test TOML.parsefile(joinpath("B", "Project.toml"))["sources"]["A"]["path"] == "../A"
                end
            end
        end
    end
end

# A `subdir` in `[sources]` must be kept when another workspace project depends on the
# same package without a source (#4831)
@testset "workspace keeps the subdir of a source declared in another project" begin
    isolate() do
        mktempdir() do dir
            function write_package(path, name, uuid)
                mkpath(joinpath(path, "src"))
                write(joinpath(path, "Project.toml"), "name = \"$name\"\nuuid = \"$uuid\"\nversion = \"0.1.0\"\n")
                write(joinpath(path, "src", "$name.jl"), "module $name end\n")
            end
            # A repository with one package at the root and one in `lib/Sub`
            repo = joinpath(dir, "Mono")
            write_package(repo, "Mono", "11111111-1111-1111-1111-111111111111")
            write_package(joinpath(repo, "lib", "Sub"), "Sub", "22222222-2222-2222-2222-222222222222")
            git_init_and_commit(repo)

            ws = joinpath(dir, "workspace")
            mkpath(joinpath(ws, "test"))
            write(
                joinpath(ws, "Project.toml"), """
                [deps]
                Sub = "22222222-2222-2222-2222-222222222222"

                [workspace]
                projects = ["test"]
                """
            )
            write(
                joinpath(ws, "test", "Project.toml"), """
                [deps]
                Sub = "22222222-2222-2222-2222-222222222222"

                [sources]
                Sub = {url = $(repr(repo)), subdir = "lib/Sub"}
                """
            )
            with_pkg_env(ws) do
                Pkg.resolve()
                manifest = Pkg.Types.read_manifest(joinpath(ws, "Manifest.toml"))
                @test manifest[UUID("22222222-2222-2222-2222-222222222222")].repo.subdir == "lib/Sub"
            end
        end
    end
end

@testset "workspace sources distinguish packages with the same name (#4907)" begin
    isolate() do
        mktempdir() do dir
            repo = joinpath(dir, "Mono")
            ws = joinpath(dir, "workspace")
            vendored_uuid = UUID("22222222-2222-2222-2222-222222222222")
            member_uuid = UUID("33333333-3333-3333-3333-333333333333")

            for (path, name, uuid) in (
                    (repo, "Mono", UUID("11111111-1111-1111-1111-111111111111")),
                    (joinpath(repo, "lib", "Sub"), "Sub", vendored_uuid),
                    (joinpath(ws, "Sub"), "Sub", member_uuid),
                )
                mkpath(joinpath(path, "src"))
                write(joinpath(path, "Project.toml"), "name = \"$name\"\nuuid = \"$uuid\"\nversion = \"0.1.0\"\n")
                write(joinpath(path, "src", "$name.jl"), "module $name end\n")
            end
            git_init_and_commit(repo)
            write(
                joinpath(ws, "Project.toml"), """
                [deps]
                Sub = "$vendored_uuid"

                [sources]
                Sub = {url = $(repr(repo)), subdir = "lib/Sub"}

                [workspace]
                projects = ["Sub"]
                """
            )

            with_pkg_env(ws) do
                Pkg.instantiate()
                Pkg.add("Dates")
                manifest = Pkg.Types.EnvCache().manifest
                @test manifest[vendored_uuid].repo.subdir == "lib/Sub"
                @test manifest[member_uuid].path == "Sub"
                @test manifest[member_uuid].repo.source === nothing
            end
        end
    end
end

@testset "workspace projects with conflicting [sources] warn (#4590)" begin
    isolate() do
        mktempdir() do dir
            uuid = "7876af07-990d-54b4-ab0e-23690620f79a"
            for (version, name) in (("1.0.0", "FooA"), ("2.0.0", "FooB"))
                mkpath(joinpath(dir, name, "src"))
                write(joinpath(dir, name, "Project.toml"), "name = \"Foo\"\nuuid = \"$uuid\"\nversion = \"$version\"\n")
                write(joinpath(dir, name, "src", "Foo.jl"), "module Foo end\n")
            end
            ws = joinpath(dir, "root")
            mkpath(joinpath(ws, "child"))
            write(joinpath(ws, "Project.toml"), "[deps]\nFoo = \"$uuid\"\n\n[sources]\nFoo = {path = \"../FooA\"}\n\n[workspace]\nprojects = [\"child\"]\n")
            write(joinpath(ws, "child", "Project.toml"), "[deps]\nFoo = \"$uuid\"\n\n[sources]\nFoo = {path = \"../../FooB\"}\n")
            with_pkg_env(ws) do
                @test_logs (:warn, r"conflicting `\[sources\]` for package `Foo`.*FooA.*FooB"s) Pkg.resolve(; io = devnull)
            end
        end
    end
end

@testset "changed [sources] of a workspace member that is not active" begin
    isolate() do
        mktempdir() do dir
            foo_uuid = UUID("7876af07-990d-54b4-ab0e-23690620f79a")
            for v in ("v1", "v2")
                mkpath(joinpath(dir, v, "Foo", "src"))
                write(joinpath(dir, v, "Foo", "Project.toml"), "name = \"Foo\"\nuuid = \"$foo_uuid\"\nversion = \"0.1.0\"\n")
                write(joinpath(dir, v, "Foo", "src", "Foo.jl"), "module Foo end # $v\n")
                git_init_and_commit(joinpath(dir, v, "Foo"))
            end
            url1, url2 = (make_file_url(joinpath(dir, v, "Foo")) for v in ("v1", "v2"))
            write(joinpath(dir, "Project.toml"), "[workspace]\nprojects = [\"A\", \"B\"]\n")
            mkpath(joinpath(dir, "A"))
            mkpath(joinpath(dir, "B"))
            write(joinpath(dir, "B", "Project.toml"), "[deps]\nFoo = \"$foo_uuid\"\n")
            set_source(source) = write(joinpath(dir, "A", "Project.toml"), "[deps]\nFoo = \"$foo_uuid\"\n\n[sources]\nFoo = {$source}\n")
            foo_entry() = Pkg.Types.read_manifest(joinpath(dir, "Manifest.toml"))[foo_uuid]

            # A declares the source of Foo, B is active
            set_source("path = \"../v1/Foo\"")
            Pkg.activate(joinpath(dir, "B"))
            Pkg.resolve()
            @test foo_entry().path == joinpath("v1", "Foo")
            set_source("path = \"../v2/Foo\"")
            Pkg.resolve()
            @test foo_entry().path == joinpath("v2", "Foo")
            set_source("path = \"../v1/Foo\"")
            Pkg.add("Dates")
            @test foo_entry().path == joinpath("v1", "Foo")
            set_source("url = \"$url1\"")
            Pkg.resolve()
            @test foo_entry().path === nothing
            @test foo_entry().repo.source == url1
            tree_hash = foo_entry().tree_hash
            @test tree_hash !== nothing
            set_source("url = \"$url2\"")
            Pkg.resolve()
            @test foo_entry().repo.source == url2
            @test foo_entry().tree_hash != tree_hash

            # with only a `rev` in the source the resolved repo is kept
            repo = foo_entry().repo
            tree_hash = foo_entry().tree_hash
            set_source("rev = \"$(repo.rev)\"")
            Pkg.resolve()
            @test foo_entry().repo == repo
            @test foo_entry().tree_hash == tree_hash

            # a source given explicitly is not overridden by the one of A
            set_source("path = \"../v1/Foo\"")
            Pkg.resolve()
            Pkg.develop(path = joinpath(dir, "v2", "Foo"))
            @test samefile(joinpath(dir, foo_entry().path), joinpath(dir, "v2", "Foo"))
            # nor is the one that B now declares itself
            Pkg.update("Foo")
            @test samefile(joinpath(dir, foo_entry().path), joinpath(dir, "v2", "Foo"))
        end
    end
end

@testset "manifest diff of a workspace member uses the shared manifest (#3891)" begin
    isolate(loaded_depot = true) do
        mktempdir() do ws
            write(joinpath(ws, "Project.toml"), "[workspace]\nprojects = [\"test\"]\n")
            mkpath(joinpath(ws, "test"))
            write(joinpath(ws, "test", "Project.toml"), "")
            Pkg.activate(ws)
            Pkg.add(name = "Example", version = "0.5.3"; io = devnull)
            Pkg.activate(joinpath(ws, "test"))
            # Example is already in the shared manifest, so adding or removing it
            # in the member does not change the manifest
            io = IOBuffer()
            Pkg.add("Example"; io)
            str = String(take!(io))
            @test occursin(r"\+ Example v0\.5\.3", str) # project diff
            @test occursin(r"No packages added to or removed from `.+Manifest\.toml`", str)
            Pkg.rm("Example"; io)
            str = String(take!(io))
            @test occursin(r"- Example v0\.5\.3", str) # project diff
            @test occursin(r"No packages added to or removed from `.+Manifest\.toml`", str)
        end
    end
end

end # module
