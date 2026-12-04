# This file is a part of Julia. License is MIT: https://julialang.org/license

module ForceLatestCompatibleVersionTests

import ..Pkg # ensure we are using the correct Pkg
import ..Utils
using Test

get_exception_message(ex::Pkg.Resolve.ResolverError) = ex.msg

function get_exception_and_message(f::Function)
    ex = try
        f()
    catch ex
        ex
    end
    msg = get_exception_message(ex)
    return ex, msg
end

const exception_type_1 = Pkg.Resolve.ResolverError
const message_1 = "Unsatisfiable requirements detected"
const message_2 = "Dependency does not have a [compat] entry"

const test_package_parent_dir = joinpath(
    @__DIR__,
    "test_packages",
    "force_latest_compatible_version",
)

# Check that `Pkg.test` with the given kwargs fails to resolve, with a message
# about unsatisfiable requirements.
function test_unsatisfiable(; kwargs...)
    ex, msg = get_exception_and_message() do
        Pkg.test(; kwargs...)
    end
    @test ex isa exception_type_1
    @test occursin(message_1, msg)
    return
end

# Every `Pkg.test` call below that succeeds runs the package's tests in a
# subprocess, so the combinations are kept to the ones that make a
# difference: `force_latest_compatible_version = false` ignores
# `allow_earlier_backwards_compatible_versions` entirely.
@testset "check_force_latest_compatible_version" begin
    @testset "get_earliest_backwards_compatible_version" begin
        @test Pkg.Operations.get_earliest_backwards_compatible_version(v"1.2.3") == v"1.0.0"
        @test Pkg.Operations.get_earliest_backwards_compatible_version(v"0.2.3") == v"0.2.0"
        @test Pkg.Operations.get_earliest_backwards_compatible_version(v"0.0.3") == v"0.0.3"
    end

    # Versions that don't support the Julia version in use are not forced (#4349)
    @testset "get_latest_compatible_version respects julia compat" begin
        mktempdir() do dir
            uuid = Base.UUID("434900a5-6b1e-4b8a-9b0e-7d3c3c1d4349")
            write(
                joinpath(dir, "Registry.toml"), """
                name = "JuliaCompatRegistry"
                uuid = "4349c0a5-6b1e-4b8a-9b0e-7d3c3c1d4349"
                [packages]
                $uuid = { name = "SomePkg", path = "SomePkg" }
                """
            )
            mkpath(joinpath(dir, "SomePkg"))
            write(joinpath(dir, "SomePkg", "Package.toml"), "name = \"SomePkg\"\nuuid = \"$uuid\"\nrepo = \"https://example.com/SomePkg.jl.git\"\n")
            write(
                joinpath(dir, "SomePkg", "Versions.toml"), """
                ["0.1.0"]
                git-tree-sha1 = "0000000000000000000000000000000000000001"
                ["0.2.0"]
                git-tree-sha1 = "0000000000000000000000000000000000000002"
                """
            )
            write(
                joinpath(dir, "SomePkg", "Compat.toml"), """
                ["0.1"]
                julia = "1.10.0-1"
                ["0.2"]
                julia = "1.12.0-1"
                """
            )
            registries = [Pkg.Registry.RegistryInstance(dir)]
            spec = Pkg.Types.semver_spec("0.1, 0.2")
            latest(julia_version) = Pkg.Operations.get_latest_compatible_version(
                Pkg.Types.Context(; registries, julia_version), uuid, spec
            )
            @test latest(v"1.11.0") == v"0.1.0"
            @test latest(v"1.12.0") == v"0.2.0"
            @test latest(nothing) == v"0.2.0"
        end
    end

    # Dependencies without a registered version in their compat range, such as
    # unregistered ones, are left as they are instead of erroring (#3684)
    @testset "dependencies without compatible registered versions" begin
        mktempdir() do dir
            uuid = Base.UUID("36840a5a-6b1e-4b8a-9b0e-7d3c3c1d3684")
            unregistered_uuid = Base.UUID("36840a5b-6b1e-4b8a-9b0e-7d3c3c1d3684")
            registry = joinpath(dir, "Registry")
            mkpath(joinpath(registry, "SomePkg"))
            write(
                joinpath(registry, "Registry.toml"), """
                name = "UnregisteredDepRegistry"
                uuid = "3684c0a5-6b1e-4b8a-9b0e-7d3c3c1d3684"
                [packages]
                $uuid = { name = "SomePkg", path = "SomePkg" }
                """
            )
            write(joinpath(registry, "SomePkg", "Package.toml"), "name = \"SomePkg\"\nuuid = \"$uuid\"\nrepo = \"https://example.com/SomePkg.jl.git\"\n")
            write(
                joinpath(registry, "SomePkg", "Versions.toml"), """
                ["0.1.0"]
                git-tree-sha1 = "0000000000000000000000000000000000000001"
                """
            )
            project_file = joinpath(dir, "Project.toml")
            write(
                project_file, """
                [deps]
                SomePkg = "$uuid"
                Unregistered = "$unregistered_uuid"

                [compat]
                SomePkg = "0.2"
                Unregistered = "1"
                """
            )
            ctx = Pkg.Types.Context(;
                env = Pkg.Types.EnvCache(project_file),
                registries = [Pkg.Registry.RegistryInstance(registry)],
            )
            compat = ctx.env.project.compat
            @test Pkg.Operations.get_latest_compatible_version(ctx, unregistered_uuid, compat["Unregistered"].val) === nothing
            @test Pkg.Operations.get_latest_compatible_version(ctx, uuid, compat["SomePkg"].val) === nothing
            for (name, dep_uuid, spec) in (("Unregistered", unregistered_uuid, "1"), ("SomePkg", uuid, "0.2"))
                @test_logs (:warn, r"no registered version compatible") Pkg.Operations.apply_force_latest_compatible_version!(
                    ctx, (; name, uuid = dep_uuid)
                )
                @test compat[name].str == spec
                @test compat[name].val == Pkg.Types.semver_spec(spec)
            end
        end
    end

    @testset "`force_latest_compatible_version` kwarg to `Pkg.test`" begin
        @testset "OldOnly1: `SomePkg = \"=0.1.0\"`" begin
            mktempdir() do tmp_dir
                test_package = joinpath(tmp_dir, "OldOnly1")
                Utils.copy_test_fixture(joinpath(test_package_parent_dir, "OldOnly1"), test_package; force = true)
                Utils.isolate(loaded_depot = true) do
                    Pkg.activate(test_package)
                    Pkg.instantiate()
                    Pkg.build()

                    # The compat entry pins a single version, so forcing the
                    # latest compatible version never changes anything.
                    @test Pkg.test(; force_latest_compatible_version = false) == nothing
                    @test Pkg.test(; force_latest_compatible_version = true) == nothing
                    for allow_earlier_backwards_compatible_versions in [false, true]
                        @test(
                            Pkg.test(;
                                force_latest_compatible_version = true,
                                allow_earlier_backwards_compatible_versions,
                            ) == nothing
                        )
                    end
                end
            end
        end

        @testset "OldOnly2: `SomePkg = \"0.1\"`" begin
            mktempdir() do tmp_dir
                test_package = joinpath(tmp_dir, "OldOnly2")
                Utils.copy_test_fixture(joinpath(test_package_parent_dir, "OldOnly2"), test_package; force = true)
                Utils.isolate(loaded_depot = true) do
                    Pkg.activate(test_package)
                    Pkg.instantiate()
                    Pkg.build()

                    @test Pkg.test(; force_latest_compatible_version = false) == nothing

                    @testset "default value of `allow_earlier_backwards_compatible_versions`" begin
                        @test Pkg.test(; force_latest_compatible_version = true) == nothing
                    end

                    @testset "`allow_earlier_backwards_compatible_versions` = false" begin
                        test_unsatisfiable(;
                            force_latest_compatible_version = true,
                            allow_earlier_backwards_compatible_versions = false,
                        )
                    end

                    @testset "`allow_earlier_backwards_compatible_versions` = true" begin
                        @test(
                            Pkg.test(;
                                force_latest_compatible_version = true,
                                allow_earlier_backwards_compatible_versions = true,
                            ) == nothing
                        )
                    end
                end
            end
        end

        @testset "BothOldAndNew: `SomePkg = \"0.1, 0.2\"`" begin
            mktempdir() do tmp_dir
                test_package = joinpath(tmp_dir, "BothOldAndNew")
                Utils.copy_test_fixture(joinpath(test_package_parent_dir, "BothOldAndNew"), test_package; force = true)
                Utils.isolate(loaded_depot = true) do
                    Pkg.activate(test_package)
                    Pkg.instantiate()
                    Pkg.build()

                    @test Pkg.test(; force_latest_compatible_version = false) == nothing

                    @testset "default value of `allow_earlier_backwards_compatible_versions`" begin
                        test_unsatisfiable(; force_latest_compatible_version = true)
                    end

                    @testset "provide a value for `allow_earlier_backwards_compatible_versions`" begin
                        for allow_earlier_backwards_compatible_versions in [false, true]
                            test_unsatisfiable(;
                                force_latest_compatible_version = true,
                                allow_earlier_backwards_compatible_versions,
                            )
                        end
                    end
                end
            end
        end

        @testset "temporarily narrowed compat with an artifact selector (#4902)" begin
            Utils.isolate(loaded_depot = true) do
                mktempdir() do dir
                    write(
                        joinpath(dir, "Project.toml"), """
                        name = "SelectorTest"
                        uuid = "49020000-7aae-4f33-ae67-a450f8984902"
                        version = "0.1.0"

                        [deps]
                        Example = "7876af07-990d-54b4-ab0e-23690620f79a"

                        [compat]
                        Example = "0.4, 0.5"
                        """
                    )
                    mkpath(joinpath(dir, "src"))
                    write(joinpath(dir, "src", "SelectorTest.jl"), "module SelectorTest end\n")
                    mkpath(joinpath(dir, "test"))
                    write(
                        joinpath(dir, "test", "runtests.jl"), """
                        using Example
                        @assert pkgversion(Example) >= v"0.5"
                        """
                    )
                    mkpath(joinpath(dir, ".pkg"))
                    write(joinpath(dir, ".pkg", "select_artifacts.jl"), "nothing\n")
                    write(joinpath(dir, "Artifacts.toml"), "")
                    Pkg.activate(dir)
                    Pkg.add(; name = "Example", version = "0.4")
                    @test Pkg.test(; force_latest_compatible_version = true) === nothing
                end
            end
        end

        @testset "NewOnly: `SomePkg = \"0.2\"`" begin
            mktempdir() do tmp_dir
                test_package = joinpath(tmp_dir, "NewOnly")
                Utils.copy_test_fixture(joinpath(test_package_parent_dir, "NewOnly"), test_package; force = true)
                Utils.isolate(loaded_depot = true) do
                    Pkg.activate(test_package)
                    # The `[compat]` entry for the `[extras]` package constrains the
                    # project's own resolve too, so instantiating already fails
                    ex, msg = get_exception_and_message() do
                        Pkg.instantiate()
                    end
                    @test ex isa exception_type_1
                    @test occursin(message_1, msg)

                    # And `Pkg.test` is unsatisfiable regardless of the kwargs
                    for force_latest_compatible_version in [false, true]
                        @testset "default value of `allow_earlier_backwards_compatible_versions`" begin
                            test_unsatisfiable(; force_latest_compatible_version)
                        end
                        @testset "provide a value for `allow_earlier_backwards_compatible_versions`" begin
                            for allow_earlier_backwards_compatible_versions in [false, true]
                                test_unsatisfiable(;
                                    force_latest_compatible_version,
                                    allow_earlier_backwards_compatible_versions,
                                )
                            end
                        end
                    end
                end
            end
        end

        @testset "DirectDepWithoutCompatEntry" begin
            mktempdir() do tmp_dir
                test_package = joinpath(tmp_dir, "DirectDepWithoutCompatEntry")
                Utils.copy_test_fixture(joinpath(test_package_parent_dir, "DirectDepWithoutCompatEntry"), test_package; force = true)

                # Because this test involves instantiating a project that has
                # a direct dependency that does not have a `[compat]` entry,
                # it is possible that future commits to the General registry
                # will break this test. Therefore, we intentionally run this
                # test using a fixed version of the General registry.
                registry_url = "https://github.com/JuliaRegistries/General.git"
                registry_commit = "8129a7701ba2bd95bd83b90178114dd3aa2d3295"
                Utils.isolate_and_pin_registry(; registry_url, registry_commit) do
                    Pkg.activate(test_package)
                    Pkg.instantiate()
                    Pkg.build()

                    @testset "force_latest_compatible_version = false" begin
                        @test Pkg.test(; force_latest_compatible_version = false) == nothing
                    end

                    @testset "force_latest_compatible_version = true" begin
                        @testset "default value of `allow_earlier_backwards_compatible_versions`" begin
                            @test(
                                @test_logs(
                                    (:warn, message_2),
                                    match_mode = :any,
                                    Pkg.test(;
                                        force_latest_compatible_version = true,
                                    ),
                                ) == nothing
                            )
                        end

                        @testset "provide a value for `allow_earlier_backwards_compatible_versions`" begin
                            for allow_earlier_backwards_compatible_versions in [false, true]
                                @test(
                                    @test_logs(
                                        (:warn, message_2),
                                        match_mode = :any,
                                        Pkg.test(;
                                            force_latest_compatible_version = true,
                                            allow_earlier_backwards_compatible_versions,
                                        ),
                                    ) == nothing
                                )
                            end
                        end
                    end
                end
            end
        end
    end
end

end # module
