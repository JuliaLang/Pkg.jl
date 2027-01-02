module ManifestTests

using Test, UUIDs, Dates, TOML
import ..Pkg, LibGit2
using ..Utils

# used with the reference manifests in `test/manifest/formats`
# ensures the manifests are valid and restored after test
function reference_manifest_isolated_test(f, dir::String; v1::Bool = false)
    source_env_dir = joinpath(@__DIR__, "manifest", "formats", dir)

    # Create a temporary directory for the test files
    temp_base_dir = mktempdir()
    return try
        # Copy entire directory structure to preserve paths that tests expect
        env_dir = joinpath(temp_base_dir, dir)
        copy_test_fixture(source_env_dir, env_dir)

        env_manifest = joinpath(env_dir, "Manifest.toml")

        isfile(env_manifest) || error("Reference manifest is missing")
        if Base.is_v1_format_manifest(Base.parsed_toml(env_manifest)) == !v1
            error("Reference manifest file at $(env_manifest) is invalid")
        end
        isolate(loaded_depot = true) do
            f(env_dir, env_manifest)
        end
    finally
        # Clean up temporary directory
        rm(temp_base_dir, recursive = true)
    end
end

##

@testset "Manifest.toml formats" begin
    @testset "Default manifest format is v2.2" begin
        isolate(loaded_depot = true) do
            io = IOBuffer()
            Pkg.activate(; io = io, temp = true)
            output = String(take!(io))
            @test occursin(r"Activating.*project at.*", output)
            Pkg.add("Profile")
            env_manifest = Pkg.Types.Context().env.manifest_file
            @test Base.is_v1_format_manifest(Base.parsed_toml(env_manifest)) == false
            @test Pkg.Types.Context().env.manifest.manifest_format == v"2.2.0"
        end
    end

    @testset "Empty manifest file is automatically upgraded to v2" begin
        isolate(loaded_depot = true) do
            io = IOBuffer()
            d = mktempdir()
            manifest = joinpath(d, "Manifest.toml")
            touch(manifest)
            Pkg.activate(d; io = io)
            output = String(take!(io))
            @test occursin(r"Activating.*project at.*", output)
            env_manifest = Pkg.Types.Context().env.manifest_file
            @test samefile(env_manifest, manifest)
            # an empty manifest is still technically considered to be v1 manifest
            @test Base.is_v1_format_manifest(Base.parsed_toml(env_manifest))
            @test Pkg.Types.Context().env.manifest.manifest_format == v"2.0.0"

            Pkg.add("Profile"; io = io)
            env_manifest = Pkg.Types.Context().env.manifest_file
            @test samefile(env_manifest, manifest)
            @test Base.is_v1_format_manifest(Base.parsed_toml(env_manifest)) == false
            @test Pkg.Types.Context().env.manifest.manifest_format == v"2.2.0"

            # check that having a Project with deps, and an empty manifest file doesn't error
            rm(manifest)
            touch(manifest)
            Pkg.activate(d; io = io)
            Pkg.add("Example"; io = io)
        end
    end

    @testset "v1.0: activate and read, upgrade on write" begin
        reference_manifest_isolated_test("v1.0", v1 = true) do env_dir, env_manifest
            io = IOBuffer()
            Pkg.activate(env_dir; io = io)
            output = String(take!(io))
            @test occursin(r"Activating.*project at.*`.*v1.0`", output)
            # Can read v1.0 format
            @test Base.is_v1_format_manifest(Base.parsed_toml(env_manifest))

            # Operations upgrade to v2.2
            Pkg.add("Profile")
            @test Base.is_v1_format_manifest(Base.parsed_toml(env_manifest)) == false
            @test Pkg.Types.Context().env.manifest.manifest_format == v"2.2.0"

            Pkg.rm("Profile")
            @test Base.is_v1_format_manifest(Base.parsed_toml(env_manifest)) == false
            @test Pkg.Types.Context().env.manifest.manifest_format == v"2.2.0"
        end
    end

    @testset "v2.0: activate and read, upgrade on write" begin
        reference_manifest_isolated_test("v2.0") do env_dir, env_manifest
            io = IOBuffer()
            Pkg.activate(env_dir; io = io)
            output = String(take!(io))
            @test occursin(r"Activating.*project at.*`.*v2.0`", output)
            @test Base.is_v1_format_manifest(Base.parsed_toml(env_manifest)) == false

            # Operations upgrade to v2.2
            Pkg.add("Profile")
            @test Base.is_v1_format_manifest(Base.parsed_toml(env_manifest)) == false
            @test Pkg.Types.Context().env.manifest.manifest_format == v"2.2.0"

            Pkg.rm("Profile")
            @test Base.is_v1_format_manifest(Base.parsed_toml(env_manifest)) == false
            @test Pkg.Types.Context().env.manifest.manifest_format == v"2.2.0"

            m = Pkg.Types.read_manifest(env_manifest)
            @test m.other["some_other_field"] == "other"
            @test m.other["some_other_data"] == [1, 2, 3, 4]

            mktemp() do path, io
                Pkg.Types.write_manifest(io, m)
                m2 = Pkg.Types.read_manifest(env_manifest)
                @test m.deps == m2.deps
                @test m.julia_version == m2.julia_version
                @test m.manifest_format == m2.manifest_format
                @test m.other == m2.other
            end
        end
        reference_manifest_isolated_test("v2.0") do env_dir, env_manifest
            m = Pkg.Types.read_manifest(env_manifest)
            m.julia_version = v"1.5.0"
            msg = r"The active manifest file has dependencies that were resolved with a different julia version"
            @test_logs (:warn, msg) Pkg.Types.check_manifest_julia_version_compat(m, env_manifest)
            @test_throws Pkg.Types.PkgError Pkg.Types.check_manifest_julia_version_compat(m, env_manifest, julia_version_strict = true)

            m.julia_version = nothing
            msg = r"The active manifest file is missing a julia version entry"
            @test_logs (:warn, msg) Pkg.Types.check_manifest_julia_version_compat(m, env_manifest)
            @test_throws Pkg.Types.PkgError Pkg.Types.check_manifest_julia_version_compat(m, env_manifest, julia_version_strict = true)
        end
    end

    @testset "v2.1: activate, change, maintain manifest format with registries" begin
        reference_manifest_isolated_test("v2.1") do env_dir, env_manifest
            io = IOBuffer()
            Pkg.activate(env_dir; io = io)
            output = String(take!(io))
            @test occursin(r"Activating.*project at.*`.*v2.1`", output)
            @test Base.is_v1_format_manifest(Base.parsed_toml(env_manifest)) == false

            m = Pkg.Types.read_manifest(env_manifest)
            @test m.manifest_format == v"2.1.0"
            @test m.other["some_other_field"] == "other"
            @test m.other["some_other_data"] == [1, 2, 3, 4]

            # Check that registries are present
            @test !isempty(m.registries)
            @test haskey(m.registries, "General")
            @test m.registries["General"].uuid == UUID("23338594-aafe-5451-b93e-139f81909106")
            @test m.registries["General"].url == "https://github.com/JuliaRegistries/General.git"

            # Check that Example has registry field
            example_uuid = UUID("7876af07-990d-54b4-ab0e-23690620f79a")
            @test haskey(m, example_uuid)
            @test !isempty(m[example_uuid].registries)
            @test "General" in m[example_uuid].registries

            # Write and read back to verify round-trip
            mktemp() do path, io
                Pkg.Types.write_manifest(io, m)
                close(io)
                m2 = Pkg.Types.read_manifest(path)
                @test m.deps == m2.deps
                @test m.julia_version == m2.julia_version
                @test m.manifest_format == m2.manifest_format
                @test m.other == m2.other
                @test m.registries == m2.registries
            end

            Pkg.add("Profile")
            @test Base.is_v1_format_manifest(Base.parsed_toml(env_manifest)) == false
            # Operations upgrade to 2.2 (environment_id is recorded)
            @test Pkg.Types.read_manifest(env_manifest).manifest_format == v"2.2.0"

            Pkg.rm("Profile")
            @test Base.is_v1_format_manifest(Base.parsed_toml(env_manifest)) == false
        end
    end

    @testset "v2.2: activate, change, maintain manifest format with environment info" begin
        reference_manifest_isolated_test("v2.2") do env_dir, env_manifest
            m = Pkg.Types.read_manifest(env_manifest)
            @test m.manifest_format == v"2.2.0"
            @test m.environment_id == UUID("1f2e3d4c-5b6a-4798-8a9b-0c1d2e3f4a5b")
            @test m.environment_name == "Reference"
            @test m.other["some_other_field"] == "other"
            @test !haskey(m.other, "environment_id")

            # Write and read back to verify round-trip
            mktemp() do path, io
                Pkg.Types.write_manifest(io, m)
                close(io)
                @test Pkg.Types.read_manifest(path) == m
            end

            # The project has no uuid or name: the recorded id is kept, the name dropped
            Pkg.activate(env_dir)
            Pkg.add("Profile")
            m = Pkg.Types.read_manifest(env_manifest)
            @test m.manifest_format == v"2.2.0"
            @test m.environment_id == UUID("1f2e3d4c-5b6a-4798-8a9b-0c1d2e3f4a5b")
            @test m.environment_name === nothing
        end
    end

    @testset "v3.0: unknown format, warn" begin
        # the reference file here is not actually v3.0. It just represents an unknown manifest format
        reference_manifest_isolated_test("v3.0_unknown") do env_dir, env_manifest
            io = IOBuffer()
            @test_logs (:warn,) Pkg.activate(env_dir; io = io)
        end
    end

end

@testset "Manifest metadata" begin
    @testset "julia_version" begin
        @testset "dropbuild" begin
            @test Pkg.Operations.dropbuild(v"1.2.3-DEV.2134") == v"1.2.3-DEV"
            @test Pkg.Operations.dropbuild(v"1.2.3-DEV") == v"1.2.3-DEV"
            @test Pkg.Operations.dropbuild(v"1.2.3") == v"1.2.3"
            @test Pkg.Operations.dropbuild(v"1.2.3-rc1") == v"1.2.3-rc1"
        end
        @testset "new environment: value is `nothing`, then ~`VERSION` after resolve" begin
            isolate(loaded_depot = true) do
                Pkg.activate(; temp = true)
                @test Pkg.Types.Context().env.manifest.julia_version == nothing
                Pkg.add("Profile")
                @test Pkg.Types.Context().env.manifest.julia_version == Pkg.Operations.dropbuild(VERSION)
            end
        end
        @testset "activating old environment: maintains old version, then ~`VERSION` after resolve" begin
            reference_manifest_isolated_test("v2.0") do env_dir, env_manifest
                Pkg.activate(env_dir)
                @test Pkg.Types.Context().env.manifest.julia_version == v"1.7.0-DEV"

                Pkg.add("Profile")
                @test Pkg.Types.Context().env.manifest.julia_version == Pkg.Operations.dropbuild(VERSION)
            end
        end
        @testset "instantiate manifest from different julia_version" begin
            reference_manifest_isolated_test("v1.0", v1 = true) do env_dir, env_manifest
                Pkg.activate(env_dir)
                @test_logs (:warn, r"The active manifest file") Pkg.instantiate()
                @test Pkg.Types.Context().env.manifest.julia_version == nothing
            end
            if VERSION >= v"1.8"
                reference_manifest_isolated_test("v2.0") do env_dir, env_manifest
                    Pkg.activate(env_dir)
                    @test_logs (:warn, r"The active manifest file") Pkg.instantiate()
                    @test Pkg.Types.Context().env.manifest.julia_version == v"1.7.0-DEV"
                end
            end
        end
        @testset "changes to developed packages make the manifest out of sync (#4103)" begin
            isolate(loaded_depot = true) do
                mktempdir() do dir
                    dev_path = joinpath(dir, "DevedDep")
                    Pkg.generate(dev_path; io = devnull)
                    Pkg.activate(joinpath(dir, "Project"))
                    Pkg.develop(path = dev_path)
                    @test Pkg.is_manifest_current(Pkg.Types.Context()) === true

                    # A new dependency of the developed package
                    Pkg.activate(dev_path)
                    Pkg.add(name = "Example", version = "0.5.3")
                    Pkg.activate(joinpath(dir, "Project"))
                    @test Pkg.is_manifest_current(Pkg.Types.Context()) === false
                    Pkg.resolve()
                    @test Pkg.is_manifest_current(Pkg.Types.Context()) === true

                    # A compat entry of the developed package that the manifest does not satisfy
                    Pkg.activate(dev_path)
                    Pkg.compat("Example", "0.4")
                    Pkg.activate(joinpath(dir, "Project"))
                    @test Pkg.is_manifest_current(Pkg.Types.Context()) === false
                    Pkg.update()
                    @test Pkg.is_manifest_current(Pkg.Types.Context()) === true

                    # A compat entry that the manifest satisfies does not need a resolve
                    Pkg.activate(dev_path)
                    Pkg.compat("Example", "0.4, 0.5")
                    Pkg.activate(joinpath(dir, "Project"))
                    @test Pkg.is_manifest_current(Pkg.Types.Context()) === true
                end
            end
        end
        @testset "a developed package with an invalid project file does not block other operations (#4988)" begin
            isolate(loaded_depot = true) do
                mktempdir() do dir
                    for name in ("Inner", "Outer")
                        Pkg.generate(joinpath(dir, name); io = devnull)
                    end
                    Pkg.activate(joinpath(dir, "Outer"))
                    Pkg.develop(path = joinpath(dir, "Inner"))
                    Pkg.activate(joinpath(dir, "Project"))
                    Pkg.develop([Pkg.PackageSpec(path = joinpath(dir, "Outer")), Pkg.PackageSpec(path = joinpath(dir, "Inner"))])

                    # A compat entry for something that is not a dependency
                    open(joinpath(dir, "Inner", "Project.toml"), "a") do io
                        println(io, "\n[compat]\nLazyArtifacts = \"1\"")
                    end
                    @test Pkg.is_manifest_current(Pkg.Types.Context()) === true
                    Pkg.status(io = IOBuffer())
                    # `Inner` stays in the manifest as a dependency of `Outer`
                    Pkg.rm("Inner")
                    @test !haskey(Pkg.project().dependencies, "Inner")
                    @test any(info -> info.name == "Inner", values(Pkg.dependencies()))
                    Pkg.instantiate()
                end
            end
        end
        @testset "project_hash for identifying out of sync manifest" begin
            isolate(loaded_depot = true) do
                iob = IOBuffer()

                Pkg.activate(; temp = true)
                Pkg.add("Example")
                @test Pkg.is_manifest_current(Pkg.Types.Context()) === true

                # The hash is kept in the `project_hash` field only (#4873)
                env = Pkg.Types.Context().env
                @test !haskey(env.manifest.other, "project_hash")
                @test string(env.manifest.project_hash) == Pkg.Types.workspace_resolve_hash(env)
                @test TOML.parsefile(env.manifest_file)["project_hash"] == string(env.manifest.project_hash)

                Pkg.compat("Example", "0.4")
                @test Pkg.is_manifest_current(Pkg.Types.Context()) === false
                Pkg.status(io = iob)
                sync_msg_str = r"The project dependencies or compat requirements have changed since the manifest was last resolved."
                @test occursin(sync_msg_str, String(take!(iob)))
                @test_logs (:warn, sync_msg_str) Pkg.instantiate()

                Pkg.update()
                @test Pkg.is_manifest_current(Pkg.Types.Context()) === true
                Pkg.status(io = iob)
                @test !occursin(sync_msg_str, String(take!(iob)))

                Pkg.compat("Example", "0.5")
                Pkg.status(io = iob)
                @test occursin(sync_msg_str, String(take!(iob)))
                @test_logs (:warn, sync_msg_str) Pkg.instantiate()

                Pkg.rm("Example")
                @test Pkg.is_manifest_current(Pkg.Types.Context()) === true
                Pkg.status(io = iob)
                @test !occursin(sync_msg_str, String(take!(iob)))
            end
        end
        @testset "environment_id and environment_name follow the project" begin
            isolate(loaded_depot = true) do
                manifest() = Pkg.Types.Context().env.manifest
                raw_manifest() = TOML.parsefile(Pkg.Types.Context().env.manifest_file)

                # no project uuid: an id is generated once and then kept
                Pkg.activate(; temp = true)
                Pkg.add("Example")
                id = manifest().environment_id
                @test id isa UUID
                @test manifest().environment_name === nothing
                raw = raw_manifest()
                @test raw["environment_id"] == string(id)
                @test !haskey(raw, "environment_name")
                @test manifest().manifest_format == v"2.2.0"
                @test raw["manifest_format"] == "2.2"
                manifest_text() = read(Pkg.Types.Context().env.manifest_file, String)
                @test occursin("environment_id = \"$id\"  # generated\n", manifest_text())
                Pkg.compat("Example", "0.4")
                @test manifest().environment_id == id
                Pkg.update()
                @test manifest().environment_id == id
                Pkg.rm("Example")
                @test manifest().environment_id == id

                # the project gains a uuid and a name: the manifest follows on the next write
                project_file = Pkg.Types.Context().env.project_file
                project_uuid = UUID("6d9c8a4e-0f3b-4d5a-9e2c-1b7f8a3c5d61")
                write(
                    project_file, """
                    name = "MyEnv"
                    uuid = "$project_uuid"
                    """ * read(project_file, String)
                )
                @test manifest().environment_id == id
                Pkg.add("Example")
                @test manifest().environment_id == project_uuid
                @test manifest().environment_name == "MyEnv"
                @test raw_manifest()["environment_name"] == "MyEnv"
                @test occursin("environment_id = \"$project_uuid\"\n", manifest_text())

                # the name is dropped again when the project loses it
                write(project_file, replace(read(project_file, String), "name = \"MyEnv\"\n" => ""))
                Pkg.rm("Example")
                @test manifest().environment_id == project_uuid
                @test manifest().environment_name === nothing
                @test !haskey(raw_manifest(), "environment_name")

                # a manifest from before the entry existed picks it up on the next write
                write(
                    Pkg.Types.Context().env.manifest_file,
                    replace(read(Pkg.Types.Context().env.manifest_file, String), r"environment_id = .*\n" => "")
                )
                @test manifest().environment_id === nothing
                Pkg.add("Example")
                @test manifest().environment_id == project_uuid

                # the entries round-trip through read and write
                m = Pkg.Types.read_manifest(Pkg.Types.Context().env.manifest_file)
                io = IOBuffer()
                Pkg.Types.write_manifest(io, m)
                seekstart(io)
                @test Pkg.Types.read_manifest(io) == m
            end
        end
        @testset "environment_id in a workspace comes from the root project" begin
            isolate(loaded_depot = true) do
                mktempdir() do dir
                    root_uuid = UUID("7e1f2a3b-4c5d-4e6f-8a9b-0c1d2e3f4a5b")
                    write(
                        joinpath(dir, "Project.toml"), """
                        name = "Root"
                        uuid = "$root_uuid"
                        [workspace]
                        projects = ["sub"]
                        """
                    )
                    mkpath(joinpath(dir, "sub"))
                    write(
                        joinpath(dir, "sub", "Project.toml"), """
                        name = "Sub"
                        uuid = "8f2a3b4c-5d6e-4f70-9a8b-1c2d3e4f5a6b"
                        """
                    )
                    Pkg.activate(joinpath(dir, "sub"))
                    Pkg.add("Example")
                    m = Pkg.Types.read_manifest(joinpath(dir, "Manifest.toml"))
                    @test m.environment_id == root_uuid
                    @test m.environment_name == "Root"
                end
            end
        end
    end
    @testset "edition" begin
        @testset "defaults to the oldest edition" begin
            # as Base does for a package with neither julia.edition nor a julia compat
            p = Pkg.Types.Project()
            @test Pkg.Operations.get_project_edition(p) == VersionNumber(Base.OLDEST_EDITION...)
        end
        @testset "is written as julia.edition" begin
            # `withversion.toml` records editions under the old name `syntax.julia_version`
            m = Pkg.Types.read_manifest(joinpath(@__DIR__, "manifest", "good", "withversion.toml"))
            m.manifest_format = v"2.2.0"
            entry = only(Pkg.Types.destructure(m)["deps"]["VersionedDep2"])
            @test entry["julia"] == Dict("edition" => "1.14")
            @test !haskey(entry, "syntax")
            m2 = Pkg.Types.read_manifest(IOBuffer(sprint(Pkg.Types.write_manifest, m)))
            @test m2[UUID("e127e659-a899-4a00-b565-5b74face18ba")].julia_edition == v"1.14"
        end
        @testset "julia.edition has to be a supported edition" begin
            manifest = read(joinpath(@__DIR__, "manifest", "good", "withversion.toml"), String)
            next = string(Base.LATEST_EDITION[1], '.', Base.LATEST_EDITION[2] + 1)
            for v in ("1.13.0", next)
                invalid = replace(manifest, "syntax.julia_version = \"1.13.0\"" => "julia.edition = \"$v\"")
                @test invalid != manifest
                @test_throws Pkg.Types.PkgError Pkg.Types.read_manifest(IOBuffer(invalid))
            end
        end
    end

    @testset "instantiate: manifest recording a package as a stdlib that no longer is one" begin
        jllwrappers = UUID("692b3bcd-3c85-4b1f-b108-f13ce0eb3210")
        # Record JLLWrappers the way a stdlib is recorded, as with `OpenLibm_jll` once it is removed
        function record_as_stdlib!(manifest_file)
            raw = TOML.parsefile(manifest_file)
            entry = only(raw["deps"]["JLLWrappers"])
            delete!(entry, "git-tree-sha1")
            delete!(entry, "registries")
            open(io -> TOML.print(io, raw; sorted = true), manifest_file, "w")
            return
        end
        @testset "errors and points to resolve" begin
            isolate(loaded_depot = true) do
                Pkg.activate(; temp = true)
                Pkg.add(name = "JLLWrappers", version = "1.7.0")
                manifest_file = Pkg.Types.Context().env.manifest_file
                record_as_stdlib!(manifest_file)
                contents = read(manifest_file, String)
                @test_throws r"JLLWrappers.*no longer ships.*Pkg\.resolve\(\)" Pkg.instantiate(; update_registry = false)
                @test read(manifest_file, String) == contents
                Pkg.resolve(; update_registry = false)
                Pkg.instantiate(; update_registry = false)
                @test Pkg.Types.Context().env.manifest[jllwrappers].tree_hash !== nothing
            end
        end
        @testset "errors for a dependency of another project in the workspace" begin
            isolate(loaded_depot = true) do
                mktempdir() do dir
                    write(joinpath(dir, "Project.toml"), "[workspace]\nprojects = [\"docs\"]\n")
                    write(joinpath(mkpath(joinpath(dir, "docs")), "Project.toml"), "")
                    Pkg.activate(joinpath(dir, "docs"))
                    Pkg.add(name = "JLLWrappers", version = "1.7.0")
                    record_as_stdlib!(joinpath(dir, "Manifest.toml"))
                    Pkg.activate(dir)
                    Pkg.instantiate(; update_registry = false)
                    @test_throws r"JLLWrappers.*no longer ships" Pkg.instantiate(; update_registry = false, workspace = true)
                end
            end
        end
        @testset "is ignored if only the recorded deps of a stdlib lead to it" begin
            # e.g. `MbedTLS_jll`, recorded as a dep of `LibCURL_jll` by Julia versions before 1.12
            isolate(loaded_depot = true) do
                Pkg.activate(; temp = true)
                Pkg.add("Dates")
                Pkg.add(name = "JLLWrappers", version = "1.7.0")
                env = Pkg.Types.Context().env
                manifest_file, project_file = env.manifest_file, env.project_file
                record_as_stdlib!(manifest_file)
                raw = TOML.parsefile(manifest_file)
                push!(only(raw["deps"]["Dates"])["deps"], "JLLWrappers")
                open(io -> TOML.print(io, raw; sorted = true), manifest_file, "w")
                project = TOML.parsefile(project_file)
                delete!(project["deps"], "JLLWrappers")
                open(io -> TOML.print(io, project; sorted = true), project_file, "w")
                @test_logs (:warn, r"The project dependencies or compat requirements") Pkg.instantiate(; update_registry = false)
            end
        end
    end

    @testset "update_on_mismatch" begin
        @testset "manifest from a different julia minor version" begin
            if VERSION >= v"1.8"
                # Without the flag, just warns and keeps the stale manifest
                reference_manifest_isolated_test("v2.0") do env_dir, env_manifest
                    Pkg.activate(env_dir)
                    @test_logs (:warn, r"The active manifest file") Pkg.instantiate()
                    @test Pkg.Types.Context().env.manifest.julia_version == v"1.7.0-DEV"
                end
                # With update_on_mismatch=true, falls back to update so the manifest
                # is regenerated for the current Julia version
                reference_manifest_isolated_test("v2.0") do env_dir, env_manifest
                    Pkg.activate(env_dir)
                    Pkg.instantiate(update_on_mismatch = true)
                    @test Pkg.Types.Context().env.manifest.julia_version == Pkg.Operations.dropbuild(VERSION)
                end
            end
        end

        @testset "manifest stale due to compat change" begin
            sync_msg_str = r"The project dependencies or compat requirements have changed since the manifest was last resolved."

            # Default: instantiate just warns, manifest stays stale
            isolate(loaded_depot = true) do
                Pkg.activate(; temp = true)
                Pkg.add("Example")
                Pkg.compat("Example", "0.4")
                @test Pkg.is_manifest_current(Pkg.Types.Context()) === false
                @test_logs (:warn, sync_msg_str) Pkg.instantiate()
                @test Pkg.is_manifest_current(Pkg.Types.Context()) === false
            end

            # update_on_mismatch=true: falls back to update, manifest becomes current
            isolate(loaded_depot = true) do
                Pkg.activate(; temp = true)
                Pkg.add("Example")
                Pkg.compat("Example", "0.4")
                @test Pkg.is_manifest_current(Pkg.Types.Context()) === false
                Pkg.instantiate(update_on_mismatch = true)
                @test Pkg.is_manifest_current(Pkg.Types.Context()) === true
            end
        end

        @testset "no mismatch: update_on_mismatch=true is a no-op" begin
            isolate(loaded_depot = true) do
                Pkg.activate(; temp = true)
                Pkg.add("Example")
                ex_uuid = UUID("7876af07-990d-54b4-ab0e-23690620f79a")
                version_before = Pkg.Types.Context().env.manifest[ex_uuid].version
                Pkg.instantiate(update_on_mismatch = true)
                @test Pkg.is_manifest_current(Pkg.Types.Context()) === true
                @test Pkg.Types.Context().env.manifest[ex_uuid].version == version_before
            end
        end

        @testset "undo reverts the fallback even as first op" begin
            # If instantiate(update_on_mismatch=true) is the first op in a session and
            # triggers the fallback, the pre-update state must be snapshotted so that
            # Pkg.undo can revert to it.
            isolate(loaded_depot = true) do
                cd_tempdir() do tmp
                    Pkg.activate(".")
                    Pkg.add("Example")
                    Pkg.compat("Example", "0.4")
                    proj_file = Pkg.Types.Context().env.project_file
                    # Simulate "fresh session" by clearing undo state
                    delete!(Pkg.API.undo_entries, proj_file)
                    Pkg.API.saved_initial_snapshot[] = false
                    ex_uuid = UUID("7876af07-990d-54b4-ab0e-23690620f79a")
                    version_pre = Pkg.Types.Context().env.manifest[ex_uuid].version
                    Pkg.instantiate(update_on_mismatch = true)
                    version_post = Pkg.Types.Context().env.manifest[ex_uuid].version
                    @test version_post != version_pre
                    Pkg.undo()
                    @test Pkg.Types.Context().env.manifest[ex_uuid].version == version_pre
                end
            end
        end
    end
end

@testset "entryfile survives reading and writing a manifest" begin
    uuid = UUID("7876af07-990d-54b4-ab0e-23690620f79a")
    m = Pkg.Types.Manifest()
    m[uuid] = Pkg.Types.PackageEntry(; name = "Example", uuid, path = "Example", entryfile = "src/Custom.jl")
    m2 = Pkg.Types.read_manifest(IOBuffer(sprint(Pkg.Types.write_manifest, m)))
    @test m2[uuid].entryfile == "src/Custom.jl"
end

@testset "Manifest registry tracking" begin
    @testset "Manifest format upgraded to 2.1 when registries tracked" begin
        isolate(loaded_depot = true) do
            Pkg.activate(; temp = true)
            Pkg.add("Example")
            ctx = Pkg.Types.Context()

            # Check that manifest format is 2.1 when registries are tracked
            @test ctx.env.manifest.manifest_format >= v"2.1.0"

            # Check that registries section exists and has General registry
            @test !isempty(ctx.env.manifest.registries)
            @test any(reg -> reg.uuid == UUID("23338594-aafe-5451-b93e-139f81909106"), values(ctx.env.manifest.registries))

            # Check that Example package has registry field
            example_uuid = UUID("7876af07-990d-54b4-ab0e-23690620f79a")
            example_entry = ctx.env.manifest[example_uuid]
            @test !isempty(example_entry.registries)
            @test "General" in example_entry.registries
        end
    end

    @testset "Registries written and read from manifest" begin
        isolate(loaded_depot = true) do
            Pkg.activate(; temp = true)
            Pkg.add("Example")

            env_manifest = Pkg.Types.Context().env.manifest_file

            # Read the TOML and check structure
            manifest_toml = TOML.parsefile(env_manifest)
            @test haskey(manifest_toml, "registries")
            @test haskey(manifest_toml["registries"], "General")

            general_entry = manifest_toml["registries"]["General"]
            @test haskey(general_entry, "uuid")
            @test general_entry["uuid"] == "23338594-aafe-5451-b93e-139f81909106"
            @test haskey(general_entry, "url")

            # Check that packages have registry field
            @test haskey(manifest_toml, "deps")
            @test haskey(manifest_toml["deps"], "Example")
            example_entries = manifest_toml["deps"]["Example"]
            @test example_entries isa Vector
            @test length(example_entries) > 0
            # Check that at least one entry has registries field
            @test any(e -> haskey(e, "registries") || haskey(e, "registry"), example_entries)

            # Read it back with Pkg API and verify
            manifest = Pkg.Types.read_manifest(env_manifest)
            @test !isempty(manifest.registries)
            example_uuid = UUID("7876af07-990d-54b4-ab0e-23690620f79a")
            @test haskey(manifest, example_uuid)
            @test !isempty(manifest[example_uuid].registries)
        end
    end

    @testset "Instantiate with non-default registry from manifest" begin
        isolate(loaded_depot = true) do
            mktempdir() do test_dir
                # Create a test package git repository
                pkg_repo_path = joinpath(test_dir, "TestPkg.git")
                mkpath(joinpath(pkg_repo_path, "src"))
                pkg_uuid = uuid4()

                write(
                    joinpath(pkg_repo_path, "Project.toml"), """
                    name = "TestPkg"
                    uuid = "$pkg_uuid"
                    version = "0.1.0"
                    """
                )
                write(
                    joinpath(pkg_repo_path, "src", "TestPkg.jl"), """
                    module TestPkg
                    greet() = "Hello from TestPkg!"
                    end
                    """
                )
                Utils.git_init_and_commit(pkg_repo_path)

                # Get the git tree hash for the package
                pkg_tree_hash = cd(pkg_repo_path) do
                    return LibGit2.with(LibGit2.GitRepo(pkg_repo_path)) do repo
                        return string(LibGit2.GitHash(LibGit2.peel(LibGit2.GitTree, LibGit2.head(repo))))
                    end
                end

                # Create a custom registry
                regpath = joinpath(test_dir, "CustomReg")
                reg_uuid = uuid4()

                # Convert paths to forward slashes for TOML (works on Windows too)
                regpath_toml = replace(regpath, "\\" => "/")
                pkg_repo_path_toml = replace(pkg_repo_path, "\\" => "/")

                mkpath(joinpath(regpath, "TestPkg"))
                write(
                    joinpath(regpath, "Registry.toml"), """
                    name = "CustomReg"
                    uuid = "$reg_uuid"
                    repo = "$(regpath_toml)"
                    [packages]
                    $pkg_uuid = { name = "TestPkg", path = "TestPkg" }
                    """
                )
                write(
                    joinpath(regpath, "TestPkg", "Package.toml"), """
                    name = "TestPkg"
                    uuid = "$pkg_uuid"
                    repo = "$pkg_repo_path_toml"
                    """
                )
                write(
                    joinpath(regpath, "TestPkg", "Versions.toml"), """
                    ["0.1.0"]
                    git-tree-sha1 = "$pkg_tree_hash"
                    """
                )
                write(
                    joinpath(regpath, "TestPkg", "Compat.toml"), """
                    ["0.1"]
                    julia = "1.0-2"
                    """
                )
                Utils.git_init_and_commit(regpath)

                # Add the registry and a package from it
                Pkg.Registry.add(url = regpath)
                Pkg.activate(; temp = true)
                Pkg.add(Pkg.Types.PackageSpec(name = "TestPkg", uuid = pkg_uuid))

                # Get the manifest content
                manifest_file = Pkg.Types.Context().env.manifest_file
                manifest_content = read(manifest_file, String)

                # Now create a new isolated environment and copy the manifest
                isolate(loaded_depot = true) do
                    # Verify the custom registry is not installed
                    @test !any(r -> r.uuid == reg_uuid, Pkg.Registry.reachable_registries())

                    # Create a new temp environment with the manifest
                    mktempdir() do env_dir
                        project_file = joinpath(env_dir, "Project.toml")
                        new_manifest_file = joinpath(env_dir, "Manifest.toml")

                        write(
                            project_file, """
                            [deps]
                            TestPkg = "$pkg_uuid"
                            """
                        )
                        write(new_manifest_file, manifest_content)

                        Pkg.activate(env_dir)

                        # Before instantiate, registry should not be installed
                        @test !any(r -> r.uuid == reg_uuid, Pkg.Registry.reachable_registries())

                        # Instantiate should automatically install the registry from manifest
                        Pkg.instantiate()

                        # After instantiate, registry should be installed
                        @test any(r -> r.uuid == reg_uuid, Pkg.Registry.reachable_registries())
                    end
                end
            end
        end
    end

    @testset "Non-registry packages do not have registry field" begin
        isolate(loaded_depot = true) do
            mktempdir() do test_dir
                # Create a simple package to develop
                dev_pkg_dir = joinpath(test_dir, "DevPkg")
                mkpath(joinpath(dev_pkg_dir, "src"))
                dev_pkg_uuid = uuid4()

                write(
                    joinpath(dev_pkg_dir, "Project.toml"), """
                    name = "DevPkg"
                    uuid = "$dev_pkg_uuid"
                    version = "0.1.0"
                    """
                )
                write(
                    joinpath(dev_pkg_dir, "src", "DevPkg.jl"), """
                    module DevPkg
                    greet() = "Hello from DevPkg!"
                    end
                    """
                )

                # Create a git package
                git_pkg_dir = joinpath(test_dir, "GitPkg")
                mkpath(joinpath(git_pkg_dir, "src"))
                git_pkg_uuid = uuid4()

                write(
                    joinpath(git_pkg_dir, "Project.toml"), """
                    name = "GitPkg"
                    uuid = "$git_pkg_uuid"
                    version = "0.1.0"
                    """
                )
                write(
                    joinpath(git_pkg_dir, "src", "GitPkg.jl"), """
                    module GitPkg
                    greet() = "Hello from GitPkg!"
                    end
                    """
                )

                Utils.git_init_and_commit(git_pkg_dir)

                Pkg.activate(; temp = true)
                Pkg.develop(path = dev_pkg_dir)
                Pkg.add(url = git_pkg_dir)

                ctx = Pkg.Types.Context()

                # Developed package should not have registry field
                @test haskey(ctx.env.manifest, dev_pkg_uuid)
                dev_entry = ctx.env.manifest[dev_pkg_uuid]
                @test isempty(dev_entry.registries)

                # Git package should not have registry field
                @test haskey(ctx.env.manifest, git_pkg_uuid)
                git_entry = ctx.env.manifest[git_pkg_uuid]
                @test isempty(git_entry.registries)

                # Manifest format is always 2.2 now
                @test ctx.env.manifest.manifest_format == v"2.2.0"
                # Registries section should be empty since no registry packages
                @test isempty(ctx.env.manifest.registries)
            end
        end
    end

    @testset "Package in multiple registries records all" begin
        isolate(loaded_depot = true) do
            mktempdir() do test_dir
                # Create a test package git repository
                pkg_repo_path = joinpath(test_dir, "SharedPkg.git")
                mkpath(joinpath(pkg_repo_path, "src"))
                pkg_uuid = uuid4()

                write(
                    joinpath(pkg_repo_path, "Project.toml"), """
                    name = "SharedPkg"
                    uuid = "$pkg_uuid"
                    version = "1.0.0"
                    """
                )
                write(
                    joinpath(pkg_repo_path, "src", "SharedPkg.jl"), """
                    module SharedPkg
                    greet() = "Hello from SharedPkg!"
                    end
                    """
                )
                Utils.git_init_and_commit(pkg_repo_path)

                # Get the git tree hash for the package
                pkg_tree_hash = cd(pkg_repo_path) do
                    return LibGit2.with(LibGit2.GitRepo(pkg_repo_path)) do repo
                        return string(LibGit2.GitHash(LibGit2.peel(LibGit2.GitTree, LibGit2.head(repo))))
                    end
                end

                # Create two registries with the same package
                reg1_uuid = uuid4()
                reg1_path = joinpath(test_dir, "Registry1")
                reg1_path_toml = replace(reg1_path, "\\" => "/")
                pkg_repo_path_toml = replace(pkg_repo_path, "\\" => "/")

                mkpath(joinpath(reg1_path, "SharedPkg"))
                write(
                    joinpath(reg1_path, "Registry.toml"), """
                    name = "Registry1"
                    uuid = "$reg1_uuid"
                    repo = "$(reg1_path_toml)"
                    [packages]
                    $pkg_uuid = { name = "SharedPkg", path = "SharedPkg" }
                    """
                )
                write(
                    joinpath(reg1_path, "SharedPkg", "Package.toml"), """
                    name = "SharedPkg"
                    uuid = "$pkg_uuid"
                    repo = "$pkg_repo_path_toml"
                    """
                )
                write(
                    joinpath(reg1_path, "SharedPkg", "Versions.toml"), """
                    ["1.0.0"]
                    git-tree-sha1 = "$pkg_tree_hash"
                    """
                )
                write(
                    joinpath(reg1_path, "SharedPkg", "Compat.toml"), """
                    ["1"]
                    julia = "1.0-2"
                    """
                )
                Utils.git_init_and_commit(reg1_path)

                reg2_uuid = uuid4()
                reg2_path = joinpath(test_dir, "Registry2")
                reg2_path_toml = replace(reg2_path, "\\" => "/")

                mkpath(joinpath(reg2_path, "SharedPkg"))
                write(
                    joinpath(reg2_path, "Registry.toml"), """
                    name = "Registry2"
                    uuid = "$reg2_uuid"
                    repo = "$(reg2_path_toml)"
                    [packages]
                    $pkg_uuid = { name = "SharedPkg", path = "SharedPkg" }
                    """
                )
                write(
                    joinpath(reg2_path, "SharedPkg", "Package.toml"), """
                    name = "SharedPkg"
                    uuid = "$pkg_uuid"
                    repo = "$pkg_repo_path_toml"
                    """
                )
                write(
                    joinpath(reg2_path, "SharedPkg", "Versions.toml"), """
                    ["1.0.0"]
                    git-tree-sha1 = "$pkg_tree_hash"
                    """
                )
                write(
                    joinpath(reg2_path, "SharedPkg", "Compat.toml"), """
                    ["1"]
                    julia = "1.0-2"
                    """
                )
                Utils.git_init_and_commit(reg2_path)

                # Add both registries
                Pkg.Registry.add(url = reg1_path)
                Pkg.Registry.add(url = reg2_path)

                # Add the package
                Pkg.activate(; temp = true)
                Pkg.add(Pkg.Types.PackageSpec(name = "SharedPkg", uuid = pkg_uuid))

                ctx = Pkg.Types.Context()
                @test haskey(ctx.env.manifest, pkg_uuid)
                pkg_entry = ctx.env.manifest[pkg_uuid]

                # Package should reference both registries
                @test length(pkg_entry.registries) == 2
                @test "Registry1" in pkg_entry.registries
                @test "Registry2" in pkg_entry.registries

                # Both registries should be in the manifest
                @test haskey(ctx.env.manifest.registries, "Registry1")
                @test haskey(ctx.env.manifest.registries, "Registry2")

                # Check TOML output
                manifest_toml = TOML.parsefile(ctx.env.manifest_file)
                shared_pkg_entries = manifest_toml["deps"]["SharedPkg"]
                @test shared_pkg_entries isa Vector
                @test length(shared_pkg_entries) == 1
                registries_field = shared_pkg_entries[1]["registries"]
                @test registries_field isa Vector
                @test length(registries_field) == 2
                @test "Registry1" in registries_field
                @test "Registry2" in registries_field
            end
        end
    end
end

end # module
