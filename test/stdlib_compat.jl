module StdlibCompatTests

using Test, UUIDs
import ..Pkg
using Pkg.Types
using ..Utils

@testset "Non-upgradable stdlib compat handling" begin
    mktempdir() do dir
        cd(dir) do
            Pkg.activate(dir) do
                # Create a project with incompatible compat for LibCURL (non-upgradable stdlib)
                write(
                    "Project.toml", """
                    name = "TestProject"
                    uuid = "12345678-1234-1234-1234-123456789012"

                    [deps]
                    LibCURL = "b27032c2-a3e7-50c8-80cd-2d36dbcbfd21"

                    [compat]
                    LibCURL = "0.6"
                    """
                )
                Pkg.activate(dir)

                # The compat entry is incompatible with current version
                # This should trigger a warning but not error
                @test_logs (:warn, r"Ignoring incompatible compat entry") Pkg.resolve()
            end
        end
    end
end

@testset "registry dep on non-upgradable stdlib with incompatible compat #4801" begin
    # A registered package whose compat on a non-upgradable stdlib excludes the
    # current stdlib version must still get that stdlib in its manifest deps.
    isolate(loaded_depot = true) do
        dp = DEPOT_PATH[1]
        newreg = joinpath(dp, "registries", "NewReg")
        mkpath(newreg)
        write(
            joinpath(newreg, "Registry.toml"), """
            name = "NewReg"
            uuid = "320f72be-406f-4b9c-8809-89f2889d2a3e"
            repo = "whydoineedthis?"

            [packages]
            7876af07-990d-54b4-ab0e-23690620f79a = { name = "Example", path = "E/Example" }
            """
        )
        example_path = joinpath(newreg, "E", "Example")
        mkpath(example_path)
        write(
            joinpath(example_path, "Package.toml"), """
            name = "Example"
            uuid = "7876af07-990d-54b4-ab0e-23690620f79a"
            repo = "https://github.com/JuliaLang/Example.jl.git"
            """
        )
        write(
            joinpath(example_path, "Versions.toml"), """
            ["0.99.99"]
            git-tree-sha1 = "46e44e869b4d90b96bd8ed1fdcf32244fddfb6cc"
            """
        )
        write(
            joinpath(example_path, "Deps.toml"), """
            ["0"]
            LibCURL = "b27032c2-a3e7-50c8-80cd-2d36dbcbfd21"
            """
        )
        # No LibCURL version has ever been 0.0.1, so this is incompatible on every Julia
        write(
            joinpath(example_path, "Compat.toml"), """
            ["0"]
            LibCURL = "0.0.1"
            """
        )

        Pkg.add("Example")
        example_uuid = UUID("7876af07-990d-54b4-ab0e-23690620f79a")
        libcurl_uuid = UUID("b27032c2-a3e7-50c8-80cd-2d36dbcbfd21")
        manifest = Pkg.Types.EnvCache().manifest
        @test manifest[example_uuid].version == v"0.99.99"
        @test haskey(manifest, libcurl_uuid)
        @test manifest[example_uuid].deps["LibCURL"] == libcurl_uuid
    end
end

# Run `f` as if Julia was distributed with an additional stdlib
function with_extra_stdlib(f, name::String, project::String)
    old_stdlib = Sys.STDLIB
    mktempdir() do dir
        for stdlib in readdir(old_stdlib)
            projfile = joinpath(old_stdlib, stdlib, "Project.toml")
            isfile(projfile) || continue
            mkdir(joinpath(dir, stdlib))
            write(joinpath(dir, stdlib, "Project.toml"), read(projfile))
        end
        mkpath(joinpath(dir, name, "src"))
        write(joinpath(dir, name, "Project.toml"), project)
        write(joinpath(dir, name, "src", "$name.jl"), "module $name end")
        try
            Core.eval(Sys, :(STDLIB = $dir))
            Pkg.Types.STDLIB[] = nothing
            f()
        finally
            Core.eval(Sys, :(STDLIB = $old_stdlib))
            Pkg.Types.STDLIB[] = nothing
        end
    end
    return
end

@testset "compat of a stdlib on registered packages" begin
    example_uuid = UUID("7876af07-990d-54b4-ab0e-23690620f79a")
    extra_uuid = UUID("6d1c9f0e-3d5c-4d0e-9a43-1f2f6a1b7c55")
    project(section) = """
    name = "ExtraStdlib"
    uuid = "$extra_uuid"
    version = "1.2.0"

    [deps]
    LibCURL = "b27032c2-a3e7-50c8-80cd-2d36dbcbfd21"

    [$section]
    Example = "$example_uuid"

    [compat]
    Example = "=0.5.3"
    LibCURL = "0.0.1"
    julia = "0.1"
    """
    example_version() = Pkg.Types.EnvCache().manifest[example_uuid].version
    outdated() = sprint(io -> Pkg.status(; outdated = true, mode = Pkg.PKGMODE_MANIFEST, io))

    @testset "$resolver" for resolver in ("sat", "maxsum")
        withenv("JULIA_PKG_RESOLVER" => resolver, "JULIA_PKG_PRECOMPILE_AUTO" => "0") do
            # the incompatible compat on julia and on another stdlib is ignored
            strong = replace(project("deps"), "\n[deps]\nExample" => "Example")
            with_extra_stdlib("ExtraStdlib", strong) do
                isolate(loaded_depot = true) do
                    Pkg.add("ExtraStdlib")
                    @test example_version() == v"0.5.3"
                    @test occursin(r"⌅.*Example v0\.5\.3.*ExtraStdlib", outdated())
                    @test_throws Pkg.Resolve.ResolverError Pkg.add(name = "Example", version = "0.5.5")
                end
            end
            with_extra_stdlib("ExtraStdlib", project("weakdeps")) do
                isolate(loaded_depot = true) do
                    Pkg.add("ExtraStdlib")
                    @test !haskey(Pkg.Types.EnvCache().manifest, example_uuid)
                    Pkg.add("Example")
                    @test example_version() == v"0.5.3"
                    @test occursin(r"⌅.*Example v0\.5\.3.*ExtraStdlib", outdated())
                end
            end
        end
    end
end

end # module
