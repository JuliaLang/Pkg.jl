module RegistryTests
import ..Pkg # ensure we are using the correct Pkg

using Pkg, UUIDs, LibGit2, Test
using Pkg: depots1
using Pkg.REPLMode: pkgstr
using Pkg.Types: PkgError, manifest_info, PackageSpec, EnvCache
using Pkg.Operations: get_pkg_deprecation_info

using Dates: Second

using ..Utils


function setup_test_registries(dir = pwd())
    # Set up two registries with the same name, with different uuid
    pkg_uuids = ["c5f1542f-b8aa-45da-ab42-05303d706c66", "d7897d3a-8e65-4b65-bdc8-28ce4e859565"]
    reg_uuids = ["e9fceed0-5623-4384-aff0-6db4c442647a", "a8e078ad-b4bd-4e09-a52f-c464826eef9d"]
    for i in 1:2
        regpath = joinpath(dir, "RegistryFoo$(i)")
        mkpath(joinpath(regpath, "Example"))
        write(
            joinpath(regpath, "Registry.toml"), """
            name = "RegistryFoo"
            uuid = "$(reg_uuids[i])"
            repo = "https://github.com"
            [packages]
            $(pkg_uuids[i]) = { name = "Example$(i)", path = "Example" }
            """
        )
        write(
            joinpath(regpath, "Example", "Package.toml"), """
            name = "Example$(i)"
            uuid = "$(pkg_uuids[i])"
            repo = "https://github.com/JuliaLang/Example.jl.git"
            """
        )
        write(
            joinpath(regpath, "Example", "Versions.toml"), """
            ["0.5.1"]
            git-tree-sha1 = "8eb7b4d4ca487caade9ba3e85932e28ce6d6e1f8"
            """
        )
        write(
            joinpath(regpath, "Example", "Deps.toml"), """
            """
        )
        write(
            joinpath(regpath, "Example", "Compat.toml"), """
            ["0.5"]
            julia = "0.6-1.0"
            """
        )
        git_init_and_commit(regpath)
    end
    return
end

function test_installed(registries)
    return @test setdiff(
        UUID[r.uuid for r in registries],
        UUID[r.uuid for r in Pkg.Registry.reachable_registries()]
    ) == UUID[]
end

function is_pkg_available(pkg::PackageSpec)
    uuids = Set{UUID}()
    for registry in Pkg.Registry.reachable_registries()
        union!(uuids, keys(registry))
    end
    return in(pkg.uuid, uuids)
end

function with_depot2(f)
    Base.DEPOT_PATH[1:2] .= Base.DEPOT_PATH[2:-1:1]
    f()
    return Base.DEPOT_PATH[1:2] .= Base.DEPOT_PATH[2:-1:1]
end

@testset "registries" begin
    temp_pkg_dir() do depot
        mktempdir() do depot2
            insert!(Base.DEPOT_PATH, 2, depot2)
            # set up registries
            regdir = mktempdir()
            setup_test_registries(regdir)
            general_url = Pkg.Registry.DEFAULT_REGISTRIES[1].url
            general_path = Pkg.Registry.DEFAULT_REGISTRIES[1].path
            general_linked = Pkg.Registry.DEFAULT_REGISTRIES[1].linked
            General = RegistrySpec(
                name = "General", uuid = "23338594-aafe-5451-b93e-139f81909106",
                url = general_url, path = general_path, linked = general_linked
            )
            Foo1 = RegistrySpec(
                name = "RegistryFoo", uuid = "e9fceed0-5623-4384-aff0-6db4c442647a",
                url = joinpath(regdir, "RegistryFoo1")
            )
            Foo2 = RegistrySpec(
                name = "RegistryFoo", uuid = "a8e078ad-b4bd-4e09-a52f-c464826eef9d",
                url = joinpath(regdir, "RegistryFoo2")
            )

            # Packages in registries
            Example = PackageSpec(name = "Example", uuid = UUID("7876af07-990d-54b4-ab0e-23690620f79a"))
            Example1 = PackageSpec(name = "Example1", uuid = UUID("c5f1542f-b8aa-45da-ab42-05303d706c66"))
            Example2 = PackageSpec(name = "Example2", uuid = UUID("d7897d3a-8e65-4b65-bdc8-28ce4e859565"))

            # Add General registry
            ## Pkg REPL
            for reg in (
                    "General",
                    "23338594-aafe-5451-b93e-139f81909106",
                    "General=23338594-aafe-5451-b93e-139f81909106",
                )
                pkgstr("registry add $(reg)")
                test_installed([General])

                pkgstr("registry up $(reg)")
                test_installed([General])
                pkgstr("registry rm $(reg)")
                test_installed([])
            end

            ## Pkg REPL without argument
            pkgstr("registry add")
            test_installed([General])
            pkgstr("registry rm General")
            test_installed([])

            ## Registry API
            for reg in (
                    "General",
                    SubString("General"), # #3420
                    [SubString("General")],
                    RegistrySpec("General"),
                    RegistrySpec(name = "General"),
                    RegistrySpec(name = "General", path = general_path),
                    RegistrySpec(uuid = "23338594-aafe-5451-b93e-139f81909106"),
                    RegistrySpec(name = "General", uuid = "23338594-aafe-5451-b93e-139f81909106"),
                )
                Pkg.Registry.add(reg)
                test_installed([General])
                @test is_pkg_available(Example)
                Pkg.Registry.update(reg)
                test_installed([General])
                Pkg.Registry.rm(reg)
                test_installed([])
                @test !is_pkg_available(Example)
            end

            # Add registry from URL/local path.
            pkgstr("registry add $(Foo1.url)")
            test_installed([Foo1])
            @test is_pkg_available(Example1)
            @test !is_pkg_available(Example2)
            with_depot2(() -> pkgstr("registry add $(Foo2.url)"))
            test_installed([Foo1, Foo2])
            @test is_pkg_available(Example1)
            @test is_pkg_available(Example2)

            # reset installed registries
            rm.(joinpath.(Base.DEPOT_PATH[1:2], "registries"); force = true, recursive = true)

            Registry.add(url = Foo1.url)
            test_installed([Foo1])
            @test is_pkg_available(Example1)
            @test !is_pkg_available(Example2)
            with_depot2(() -> Registry.add(url = Foo2.url))
            test_installed([Foo1, Foo2])
            @test is_pkg_available(Example1)
            @test is_pkg_available(Example2)


            pkgstr("registry up $(Foo1.uuid)")
            pkgstr("registry update $(Foo1.name)=$(Foo1.uuid)")
            Registry.update(uuid = Foo1.uuid)
            Registry.update(name = Foo1.name, uuid = Foo1.uuid)

            test_installed([Foo1, Foo2])
            pkgstr("registry rm $(Foo1.uuid)")
            test_installed([Foo2])
            @test !is_pkg_available(Example1)
            @test is_pkg_available(Example2)
            Registry.add(url = Foo1.url)
            test_installed([Foo1, Foo2])
            @test is_pkg_available(Example1)
            @test is_pkg_available(Example2)
            pkgstr("registry rm $(Foo1.name)=$(Foo1.uuid)")
            test_installed([Foo2])
            @test !is_pkg_available(Example1)
            @test is_pkg_available(Example2)
            with_depot2() do
                pkgstr("registry rm $(Foo2.name)")
            end
            test_installed([])
            @test !is_pkg_available(Example1)
            @test !is_pkg_available(Example2)

            Registry.add(url = Foo1.url)
            with_depot2(() -> Registry.add(url = Foo2.url))
            test_installed([Foo1, Foo2])
            @test is_pkg_available(Example1)
            @test is_pkg_available(Example2)
            Registry.rm(uuid = Foo1.uuid)
            test_installed([Foo2])
            @test !is_pkg_available(Example1)
            @test is_pkg_available(Example2)
            Registry.add(url = Foo1.url)
            test_installed([Foo1, Foo2])
            @test is_pkg_available(Example1)
            @test is_pkg_available(Example2)
            Registry.rm(name = Foo1.name, uuid = Foo1.uuid)
            test_installed([Foo2])
            @test !is_pkg_available(Example1)
            @test is_pkg_available(Example2)
            with_depot2() do
                Registry.rm(Foo2.name)
            end
            test_installed([])
            @test !is_pkg_available(Example1)
            @test !is_pkg_available(Example2)

            # multiple registries on the same time
            pkgstr("registry add General $(Foo1.url)")
            with_depot2(() -> pkgstr("registry add $(Foo2.url)"))
            test_installed([General, Foo1, Foo2])
            @test is_pkg_available(Example)
            @test is_pkg_available(Example1)
            @test is_pkg_available(Example2)
            pkgstr("registry up General $(Foo1.uuid) $(Foo2.name)=$(Foo2.uuid)")
            pkgstr("registry rm General $(Foo1.uuid)")
            with_depot2() do
                pkgstr("registry rm General $(Foo2.name)=$(Foo2.uuid)")
            end
            test_installed([])
            @test !is_pkg_available(Example)
            @test !is_pkg_available(Example1)
            @test !is_pkg_available(Example2)

            Registry.add(
                [
                    RegistrySpec("General"),
                    RegistrySpec(url = Foo1.url),
                ]
            )
            with_depot2(() -> Registry.add([RegistrySpec(url = Foo2.url)]))
            test_installed([General, Foo1, Foo2])
            @test is_pkg_available(Example)
            @test is_pkg_available(Example1)
            @test is_pkg_available(Example2)
            Registry.update(
                [
                    RegistrySpec("General"),
                    RegistrySpec(uuid = Foo1.uuid),
                    RegistrySpec(name = Foo2.name, uuid = Foo2.uuid),
                ]
            )
            Registry.rm(
                [
                    RegistrySpec("General"),
                    RegistrySpec(uuid = Foo1.uuid),
                ]
            )
            with_depot2() do
                Registry.rm(name = Foo2.name, uuid = Foo2.uuid)
            end
            test_installed([])
            @test !is_pkg_available(Example)
            @test !is_pkg_available(Example1)
            @test !is_pkg_available(Example2)

            # Trying to add a registry with the same name as existing one
            pkgstr("registry add $(Foo1.url)")
            @test_throws PkgError pkgstr("registry add $(Foo2.url)")
            @test_throws PkgError Registry.add([RegistrySpec(url = Foo2.url)])

        end
    end

    # issue #711
    temp_pkg_dir() do depot
        mktempdir() do depot2
            insert!(Base.DEPOT_PATH, 2, depot2)
            Registry.add("General")
            with_depot2(() -> Registry.add("General"))
            # This add should not error because depot/Example and depot2/Example have the same uuid
            Pkg.add("Example")
            @test isinstalled((name = "Example", uuid = UUID("7876af07-990d-54b4-ab0e-23690620f79a")))
        end
    end

    # Test Registry.add and Registry.update with explicit depot values
    temp_pkg_dir(; linked_reg = false) do depot_on_path # starts without registries
        mktempdir() do depot_off_path
            # No registries anywhere
            @test isempty(Registry.reachable_registries())
            @test isempty(Registry.reachable_registries(; depots = [depot_off_path]))

            # After this, we have depots only in the depot that's off the path
            Registry.add("General"; depots = depot_off_path)
            @test isempty(Registry.reachable_registries())
            @test length(Registry.reachable_registries(; depots = [depot_off_path])) == 1

            # Test that `update()` with `depots` runs
            io = Base.BufferStream()
            Registry.update(; depots = [depot_off_path], io, update_cooldown = Second(0))
            closewrite(io)
            output = read(io, String)
            @test occursin("registry at `$(Base.contractuser(depot_off_path))", output)

            # Show that we can install `Example` off of that depot
            empty!(Base.DEPOT_PATH)
            push!(Base.DEPOT_PATH, depot_off_path)
            Pkg.add("Example")
            @test isinstalled((name = "Example", uuid = UUID("7876af07-990d-54b4-ab0e-23690620f79a")))
        end
    end

    # Registry status. Mostly verify that it runs without errors but
    # also make some sanity checks on the output. We can't really know
    # whether it was installed as a git clone or a tarball, so that
    # limits how much information we are guaranteed to get from
    # status.
    temp_pkg_dir(; linked_reg = false) do depot # starts without registries
        Registry.add("General")
        buf = IOBuffer()
        Pkg.Registry.status(buf)
        status = String(take!(buf))
        @test contains(status, "[23338594] General (https://github.com/JuliaRegistries/General.git)")
        @test contains(status, "last updated")
    end

    # only clone default registry if there are no registries installed at all
    temp_pkg_dir(; linked_reg = false) do depot1 # starts without registries
        mktempdir() do depot2
            append!(empty!(DEPOT_PATH), [depot1, depot2])
            Base.append_bundled_depot_path!(DEPOT_PATH)
            @test length(Pkg.Registry.reachable_registries()) == 0
            Pkg.add("Example")
            @test length(Pkg.Registry.reachable_registries()) == 1
            Pkg.rm("Example")
            DEPOT_PATH[1:2] .= DEPOT_PATH[2:-1:1]
            Pkg.add("Example") # should not trigger a clone of default registries
            @test length(Pkg.Registry.reachable_registries()) == 1
        end
    end

    @testset "hint to add General when a package cannot be found (#2978)" begin
        temp_pkg_dir(; linked_reg = false) do depot # starts without registries
            regdir = mktempdir()
            setup_test_registries(regdir)
            Pkg.Registry.add(url = joinpath(regdir, "RegistryFoo1"))
            @test_throws r"General registry is not installed; add it with `pkg> registry add General`" Pkg.add("Example")
        end
    end

    @testset "deprecated package" begin
        temp_pkg_dir() do depot
            # Set up test registries with an extra deprecated package
            regdir = mktempdir()
            setup_test_registries(regdir)

            # Add a deprecated package to the first registry
            regpath = joinpath(regdir, "RegistryFoo1")
            mkpath(joinpath(regpath, "DeprecatedExample"))

            # Add the deprecated package to Registry.toml
            registry_toml = read(joinpath(regpath, "Registry.toml"), String)
            registry_toml = replace(
                registry_toml,
                "[packages]" =>
                    "[packages]\n11111111-1111-1111-1111-111111111111 = { name = \"DeprecatedExample\", path = \"DeprecatedExample\" }"
            )
            write(joinpath(regpath, "Registry.toml"), registry_toml)

            # Create deprecated package with [metadata.deprecated] table
            write(
                joinpath(regpath, "DeprecatedExample", "Package.toml"), """
                name = "DeprecatedExample"
                uuid = "11111111-1111-1111-1111-111111111111"
                repo = "https://github.com/test/DeprecatedExample.jl.git"

                [metadata.deprecated]
                reason = "This package is no longer maintained"
                alternative = "Example"
                """
            )

            write(
                joinpath(regpath, "DeprecatedExample", "Versions.toml"), """
                ["1.0.0"]
                git-tree-sha1 = "1234567890abcdef1234567890abcdef12345678"
                """
            )

            git_init_and_commit(regpath)

            # Add the test registry
            Pkg.Registry.add(url = regpath)

            # Test that the package is marked as deprecated
            registries = Pkg.Registry.reachable_registries()
            reg_idx = findfirst(r -> r.name == "RegistryFoo", registries)
            @test reg_idx !== nothing

            reg = registries[reg_idx]
            pkg_uuid = UUID("11111111-1111-1111-1111-111111111111")
            @test haskey(reg, pkg_uuid)

            pkg_entry = reg[pkg_uuid]
            pkg_info = Pkg.Registry.registry_info(reg, pkg_entry)

            # Test that deprecated info is loaded correctly
            @test Pkg.Registry.isdeprecated(pkg_info)
            @test pkg_info.deprecated !== nothing
            @test pkg_info.deprecated["reason"] == "This package is no longer maintained"
            @test pkg_info.deprecated["alternative"] == "Example"

            # Test that non-deprecated package is not marked as deprecated
            example1_uuid = UUID("c5f1542f-b8aa-45da-ab42-05303d706c66")
            example1_entry = reg[example1_uuid]
            example1_info = Pkg.Registry.registry_info(reg, example1_entry)
            @test !Pkg.Registry.isdeprecated(example1_info)
            @test example1_info.deprecated === nothing

            # Test get_pkg_deprecation_info function
            deprecated_pkg_spec = Pkg.Types.PackageSpec(name = "DeprecatedExample", uuid = pkg_uuid)
            normal_pkg_spec = Pkg.Types.PackageSpec(name = "Example1", uuid = example1_uuid)

            dep_info = get_pkg_deprecation_info(deprecated_pkg_spec, registries)
            @test dep_info !== nothing
            @test dep_info["reason"] == "This package is no longer maintained"
            @test dep_info["alternative"] == "Example"

            normal_info = get_pkg_deprecation_info(normal_pkg_spec, registries)
            @test normal_info === nothing
        end
    end

    @testset "yanking" begin
        uuid = Base.UUID("7876af07-990d-54b4-ab0e-23690620f79a") # Example
        # Tests that Example@0.5.1 does not get installed
        temp_pkg_dir(; linked_reg = false) do env # starts without registries
            Pkg.Registry.add(url = "https://github.com/JuliaRegistries/Test")
            Pkg.add("Example")
            @test manifest_info(EnvCache().manifest, uuid).version == v"0.5.0"
            Pkg.update() # should not update Example
            @test manifest_info(EnvCache().manifest, uuid).version == v"0.5.0"
            @test_throws Pkg.Resolve.ResolverError Pkg.add(PackageSpec(name = "Example", version = v"0.5.1"))
            Pkg.rm("Example")
            Pkg.add("JSON") # depends on Example
            @test manifest_info(EnvCache().manifest, uuid).version == v"0.5.0"
            Pkg.update()
            @test manifest_info(EnvCache().manifest, uuid).version == v"0.5.0"
        end
        # Test that Example@0.5.1 can be obtained from an existing manifest
        temp_pkg_dir(; linked_reg = false) do env # starts without registries
            Pkg.Registry.add(url = "https://github.com/JuliaRegistries/Test")
            write(
                joinpath(env, "Project.toml"), """
                [deps]
                Example = "7876af07-990d-54b4-ab0e-23690620f79a"
                """
            )
            write(
                joinpath(env, "Manifest.toml"), """
                [[Example]]
                git-tree-sha1 = "8eb7b4d4ca487caade9ba3e85932e28ce6d6e1f8"
                uuid = "7876af07-990d-54b4-ab0e-23690620f79a"
                version = "0.5.1"
                """
            )
            Pkg.activate(env)
            Pkg.instantiate()
            @test manifest_info(EnvCache().manifest, uuid).version == v"0.5.1"
        end
        temp_pkg_dir(; linked_reg = false) do env # starts without registries
            Pkg.Registry.add(url = "https://github.com/JuliaRegistries/Test")
            write(
                joinpath(env, "Project.toml"), """
                [deps]
                JSON = "682c06a0-de6a-54ab-a142-c8b1cf79cde6"
                """
            )
            write(
                joinpath(env, "Manifest.toml"), """
                [[Example]]
                git-tree-sha1 = "8eb7b4d4ca487caade9ba3e85932e28ce6d6e1f8"
                uuid = "7876af07-990d-54b4-ab0e-23690620f79a"
                version = "0.5.1"

                [[JSON]]
                deps = ["Example"]
                git-tree-sha1 = "1f7a25b53ec67f5e9422f1f551ee216503f4a0fa"
                uuid = "682c06a0-de6a-54ab-a142-c8b1cf79cde6"
                version = "0.20.0"
                """
            )
            Pkg.activate(env)
            Pkg.instantiate()
            @test manifest_info(EnvCache().manifest, uuid).version == v"0.5.1"
        end
    end
end

if Pkg.Registry.registry_use_pkg_server()
    function general_registry_uses_cache()
        reg = only(filter(r -> r.name == "General", Pkg.Registry.reachable_registries()))
        return reg.cache !== nothing && reg.in_memory_registry === nothing &&
            Pkg.Registry.get_registry_type(reg) == :packed
    end

    @testset "compressed registry" begin
        # Unpacking the General registry takes minutes on Windows (three
        # times here: two adds and one update), so only the compressed
        # variant runs there; the unpacked code path is platform independent.
        variants = Sys.iswindows() ? ((nothing, nothing),) : ((true, nothing), (nothing, nothing), (nothing, false))
        for (unpack, use_cache) in variants
            withenv("JULIA_PKG_UNPACK_REGISTRY" => unpack, "JULIA_PKG_REGISTRY_CACHE" => use_cache) do
                temp_pkg_dir(; linked_reg = false) do depot
                    # These get restored by temp_pkg_dir
                    Pkg.Registry.DEFAULT_REGISTRIES[1].path = nothing
                    Pkg.Registry.DEFAULT_REGISTRIES[1].url = "https://github.com/JuliaRegistries/General.git"

                    # This should not uncompress the registry
                    Registry.add(uuid = UUID("23338594-aafe-5451-b93e-139f81909106"))
                    # the server may serve the registry gzip- or zstd-compressed
                    tarballs = filter(isfile, [joinpath(DEPOT_PATH[1], "registries", "General$ext") for ext in (".tar.gz", ".tar.zst")])
                    @test !isempty(tarballs) != something(unpack, false)
                    # Compressed registries are read through an on-disk cache of the uncompressed contents
                    cache_dir = joinpath(DEPOT_PATH[1], "registries", ".cache")
                    if unpack === nothing && use_cache === nothing
                        # A cache with a corrupt blob offset is rejected and rebuilt.
                        reg_info = Pkg.TOML.parsefile(joinpath(DEPOT_PATH[1], "registries", "General.toml"))
                        tree_hash = Base.SHA1(reg_info["git-tree-sha1"])
                        cache_path = Pkg.Registry.registry_cache_path(only(tarballs), tree_hash)
                        @test Pkg.Registry.load_or_build_registry_cache(only(tarballs), tree_hash) !== nothing
                        open(cache_path, "r+") do io
                            seek(io, 36) # registry name offset
                            write(io, typemax(UInt32))
                        end
                        @test Pkg.Registry.load_registry_cache(cache_path, tree_hash) === nothing
                    end
                    Pkg.add("Example")
                    if unpack == true || use_cache == false
                        @test !isdir(cache_dir)
                    else
                        @test general_registry_uses_cache()
                        @test readdir(cache_dir) == [basename(cache_path)]
                        @test filesize(cache_path) > 7
                    end

                    # Write some bad git-tree-sha1 here so that Pkg.update will have to update the registry
                    if unpack == true
                        write(
                            joinpath(DEPOT_PATH[1], "registries", "General", ".tree_info.toml"),
                            """
                            git-tree-sha1 = "179182faa6a80b3cf24445e6f55c954938d57941"
                            """
                        )
                    else
                        write(
                            joinpath(DEPOT_PATH[1], "registries", "General.toml"),
                            """
                            git-tree-sha1 = "179182faa6a80b3cf24445e6f55c954938d57941"
                            uuid = "23338594-aafe-5451-b93e-139f81909106"
                            path = "$(basename(only(tarballs)))"
                            """
                        )
                    end
                    Pkg.update()
                    if unpack === nothing && use_cache === nothing
                        # The updated registry uses a cache too
                        @test general_registry_uses_cache()
                        @test length(filter(startswith("General-"), readdir(cache_dir))) == 1
                    end
                    Pkg.Registry.rm(name = "General")
                    @test isempty(filter(x -> x != "CACHEDIR.TAG", readdir(joinpath(DEPOT_PATH[1], "registries"))))
                end
            end
        end
    end
end

@testset "registry cache filenames" begin
    mktempdir() do dir
        cache_dir = joinpath(dir, ".cache")
        mkpath(cache_dir)
        hash = "0123456789abcdef0123456789abcdef01234567"
        foo_tar = joinpath(dir, "Foo.tar.gz")
        dotted_tar = joinpath(dir, "My.A.tar.zst")
        @test basename(Pkg.Registry.registry_cache_path(dotted_tar, Base.SHA1(hash))) ==
            "My.A-$hash.v$(Pkg.Registry.CACHE_VERSION).bin"

        foo_cache = joinpath(cache_dir, "Foo-$hash.v$(Pkg.Registry.CACHE_VERSION).bin")
        foo_temp = foo_cache * ".tmp-123-456"
        foo_other_version = joinpath(cache_dir, "Foo-$hash.v999.bin")
        foo_bar_cache = joinpath(cache_dir, "Foo-Bar-$hash.v$(Pkg.Registry.CACHE_VERSION).bin")
        foreach(touch, (foo_cache, foo_temp, foo_other_version, foo_bar_cache))

        Pkg.Registry.remove_registry_cache(foo_tar)
        @test !isfile(foo_cache)
        @test !isfile(foo_temp)
        @test isfile(foo_other_version)
        @test isfile(foo_bar_cache)
    end
end

@testset "corrupt registry tarball (#2743)" begin
    mktempdir() do dir
        reg_uuid = "e9fceed0-5623-4384-aff0-6db4c442647a"
        src = joinpath(dir, "src")
        mkpath(src)
        write(joinpath(src, "Registry.toml"), "name = \"Foo\"\nuuid = \"$reg_uuid\"\n\n[packages]\n")
        write(joinpath(src, "filler.txt"), rand(UInt8, 100_000))
        tarball = joinpath(dir, "Foo.tar.gz")
        Pkg.PlatformEngines.package(src, tarball)
        data = read(tarball)
        write(tarball, data[1:div(end, 2)])
        reg_toml = joinpath(dir, "Foo.toml")
        write(reg_toml, "git-tree-sha1 = \"$("0"^40)\"\nuuid = \"$reg_uuid\"\npath = \"Foo.tar.gz\"\n")
        reg = Pkg.Registry.RegistryInstance(reg_toml)
        err = try
            reg.name
        catch e
            e
        end
        @test err isa PkgError
        @test occursin("may be corrupt", err.msg)
        @test occursin("Pkg.Registry.rm(\"Foo\")", err.msg)
    end

    # A registry that cannot be read can still be removed, also when it is not the only one
    foo_uuid, bar_uuid = "e9fceed0-5623-4384-aff0-6db4c442647a", "a8e078ad-b4bd-4e09-a52f-c464826eef9d"
    temp_pkg_dir(; linked_reg = false) do _
        withenv("JULIA_PKG_SERVER" => nothing, "JULIA_PKG_UNPACK_REGISTRY" => nothing) do
            regdir = mkpath(joinpath(depots1(), "registries"))
            for (name, uuid) in ("Foo" => foo_uuid, "Bar" => bar_uuid)
                write(joinpath(regdir, "$name.tar.gz"), "not a tarball")
                write(joinpath(regdir, "$name.toml"), "git-tree-sha1 = \"$("0"^40)\"\nuuid = \"$uuid\"\npath = \"$name.tar.gz\"\n")
            end
            Pkg.Registry.rm("Foo"; io = devnull)
            @test readdir(regdir) == ["Bar.tar.gz", "Bar.toml"]
            Pkg.Registry.rm(uuid = bar_uuid, io = devnull)
            @test isempty(readdir(regdir))
        end
    end
end

@testset "registries are staged next to where they are installed (#2584, #2743)" begin
    temp_pkg_dir(; linked_reg = false) do dir
        regdir = mkpath(joinpath(depots1(), "registries"))
        staging = Pkg.Registry.registry_staging_dir(regdir)
        src = mkpath(joinpath(dir, "Foo"))
        write(joinpath(src, "Registry.toml"), "name = \"Foo\"\nuuid = \"e9fceed0-5623-4384-aff0-6db4c442647a\"\n\n[packages]\n")
        git_init_and_commit(src)

        # What a killed process left behind is not taken for a registry, and is removed by the next operation
        cp(src, joinpath(mkpath(joinpath(staging, "jl_killed")), "registry"))
        @test isempty(Pkg.Registry.reachable_registries(; depots = depots1()))

        for spec in (RegistrySpec(url = src), RegistrySpec(path = src))
            Pkg.Registry.add([spec]; io = devnull)
            @test only(Pkg.Registry.reachable_registries(; depots = depots1())).name == "Foo"
            @test !ispath(staging)
            Pkg.Registry.rm("Foo"; io = devnull)
        end

        # A failed installation leaves nothing behind
        rm(joinpath(src, "Registry.toml"))
        git_init_and_commit(src)
        @test_throws PkgError Pkg.Registry.add(url = src, io = devnull)
        @test isempty(filter(!=("CACHEDIR.TAG"), readdir(regdir)))
    end
end

@testset "only the first copy of a registry is used (#3463, #3939)" begin
    mktempdir() do dir
        depots = [joinpath(dir, "depot1"), joinpath(dir, "depot2")]
        for depot in depots
            regpath = joinpath(depot, "registries", "Foo")
            mkpath(regpath)
            write(joinpath(regpath, "Registry.toml"), "name = \"Foo\"\nuuid = \"e9fceed0-5623-4384-aff0-6db4c442647a\"\n\n[packages]\n")
        end
        old_depot_path = copy(DEPOT_PATH)
        offline = Pkg.OFFLINE_MODE[]
        try
            append!(empty!(DEPOT_PATH), depots)
            Pkg.offline(true)
            io = IOBuffer()
            Pkg.Registry.status(io)
            str = String(take!(io))
            @test count("[e9fceed0] Foo", str) == 1
            @test occursin("2 copies of this registry are installed, only the first one is used", str)
            @test occursin(Pkg.pathrepr(joinpath(depots[1], "registries", "Foo")) * ": bare registry\n", str)
            @test occursin(Pkg.pathrepr(joinpath(depots[2], "registries", "Foo")) * ": bare registry (ignored)", str)
            # only the first copy is used, e.g. for resolving
            regs = Pkg.Registry.reachable_registries()
            @test length(regs) == 1
            @test only(regs).path == joinpath(depots[1], "registries", "Foo")
            @test length(Pkg.Registry.reachable_registries(; all_copies = true)) == 2
            # a registry only in a lower depot is not updated by `registry up` (#3939)
            @test !occursin("not updated by `registry up`", str)
            rm(joinpath(depots[1], "registries"); recursive = true)
            Pkg.Registry.status(io)
            str = String(take!(io))
            @test occursin("in $(Pkg.pathrepr(depots[2])), not updated by `registry up`", str)
        finally
            append!(empty!(DEPOT_PATH), old_depot_path)
            Pkg.offline(offline)
        end
    end
end

@testset "gc runs git gc on registries" begin
    # Only run this test if git is available
    if Sys.which("git") !== nothing
        temp_pkg_dir() do depot
            # Set up a test registry that is a git repository
            regdir = mktempdir()
            regpath = joinpath(regdir, "TestReg")
            mkpath(joinpath(regpath, "TestPkg"))
            write(
                joinpath(regpath, "Registry.toml"), """
                name = "TestReg"
                uuid = "$(uuid4())"
                repo = "https://github.com/test/test.git"
                """
            )
            write(
                joinpath(regpath, "TestPkg", "Package.toml"), """
                name = "TestPkg"
                uuid = "$(uuid4())"
                repo = "https://github.com/test/TestPkg.git"
                """
            )
            git_init_and_commit(regpath)

            # Install the registry
            target_reg_path = joinpath(depot, "registries", "TestReg")
            mkpath(dirname(target_reg_path))
            cp(regpath, target_reg_path)

            # Verify the registry is a git repository
            @test isdir(joinpath(target_reg_path, ".git"))

            # Run Pkg.gc() - it should run git gc on the registry without errors
            # We can't easily verify that git gc was run, but we can verify
            # that Pkg.gc() completes without errors
            @test_nowarn Pkg.gc(verbose = false)

            # The registry should still exist after gc
            @test isdir(target_reg_path)
            @test isdir(joinpath(target_reg_path, ".git"))
        end
    end
end

@testset "add and update a registry on a branch (#3918)" begin
    for cli_git in (false, true)
        cli_git && Sys.which("git") === nothing && continue
        temp_pkg_dir(; linked_reg = false) do dir
            setup_test_registries(dir)
            upstream = joinpath(dir, "RegistryFoo1")
            url = make_file_url(upstream)
            branch = "bb2/bb2"
            installed = joinpath(depots1(), "registries", "RegistryFoo")
            function advance_branch(content)
                return LibGit2.with(LibGit2.GitRepo(upstream)) do repo
                    default = LibGit2.headname(repo)
                    LibGit2.branch!(repo, branch)
                    write(joinpath(upstream, "README.md"), content)
                    LibGit2.add!(repo, "README.md")
                    commit = LibGit2.commit(repo, content; author = TEST_SIG, committer = TEST_SIG)
                    LibGit2.branch!(repo, default)
                    return commit
                end
            end
            withenv("JULIA_PKG_USE_CLI_GIT" => cli_git, "JULIA_PKG_SERVER" => "") do
                first_commit = advance_branch("first")
                pkgstr("registry add \"$url#$branch\"")
                LibGit2.with(LibGit2.GitRepo(installed)) do repo
                    @test Pkg.GitTools.geturl(repo) == url
                    @test LibGit2.headname(repo) == branch
                    @test LibGit2.head_oid(repo) == first_commit
                end

                next_commit = advance_branch("second")
                @test_logs Registry.update("RegistryFoo"; io = devnull, update_cooldown = Second(0))
                LibGit2.with(LibGit2.GitRepo(installed)) do repo
                    @test LibGit2.head_oid(repo) == next_commit
                end
                @test read(joinpath(installed, "README.md"), String) == "second"

                # A tag would leave the registry detached and prevent future updates.
                Registry.rm("RegistryFoo"; io = devnull)
                LibGit2.with(LibGit2.GitRepo(upstream)) do repo
                    LibGit2.tag_create(repo, "v1", first_commit; sig = TEST_SIG)
                end
                @test_throws PkgError Registry.add(; url, branch = "v1", io = devnull)
                @test !ispath(installed)
            end
        end
    end
    @test_throws PkgError("A registry branch requires a repository URL.") Registry.add(branch = "testing")
    @test_throws r"Specify the registry branch separately" Registry.add(url = "https://example.com/Registry.git#testing")
    @test_throws PkgError("The registry branch name cannot be empty.") pkgstr("registry add https://example.com/Registry.git#")
end

@testset "update of a shallow git registry" begin
    # Registries are cloned with depth 1 and updated with depth-1 fetches. In
    # a shallow clone the new tip is then disconnected from the local HEAD, so
    # it cannot be fast-forwarded to, and rebasing the old tip onto it fails.
    # Local transports do not support shallow fetches, so the shape of such a
    # clone is recreated here by hand through the `.git/shallow` graft file.
    temp_pkg_dir() do depot
        regdir = mktempdir()
        setup_test_registries(regdir)
        upstream = joinpath(regdir, "RegistryFoo1")
        Registry.add(url = upstream; io = devnull)
        installed = joinpath(depots1(), "registries", "RegistryFoo")
        @test isdir(joinpath(installed, ".git"))
        old_head, branch = LibGit2.with(LibGit2.GitRepo(installed)) do repo
            LibGit2.head_oid(repo), LibGit2.headname(repo)
        end

        # A new commit upstream
        write(joinpath(upstream, "README.md"), "updated\n")
        new_head = LibGit2.with(LibGit2.GitRepo(upstream)) do repo
            LibGit2.add!(repo, "README.md")
            LibGit2.commit(repo, "update"; author = Utils.TEST_SIG, committer = Utils.TEST_SIG)
        end

        # Fetch it as a depth-1 fetch would: the new tip is present but grafted
        # to have no parent, and so is the old HEAD.
        LibGit2.with(LibGit2.GitRepo(installed)) do repo
            LibGit2.fetch(repo; refspecs = ["+refs/heads/$branch:refs/remotes/origin/$branch"])
        end
        write(joinpath(installed, ".git", "shallow"), string(old_head) * "\n" * string(new_head) * "\n")
        LibGit2.with(LibGit2.GitRepo(installed)) do repo
            @test LibGit2.isshallow(repo)
            @test !(@test_logs (:warn, "Cannot perform fast-forward merge") LibGit2.merge!(repo; branch = "refs/remotes/origin/$branch", fastforward = true))
        end

        @test_logs Registry.update(; io = devnull, update_cooldown = Second(0))
        LibGit2.with(LibGit2.GitRepo(installed)) do repo
            @test LibGit2.head_oid(repo) == new_head
            @test !LibGit2.isdirty(repo)
            @test LibGit2.isattached(repo)
        end
        # The checkout follows `core.autocrlf`, which is on by default with Git for Windows
        @test replace(read(joinpath(installed, "README.md"), String), "\r\n" => "\n") == "updated\n"
    end
end

# Without a manifest, `instantiate` does not update a registry that was already updated in
# this session (#3555)
@testset "instantiate without a manifest updates registries once per session" begin
    temp_pkg_dir() do depot
        regdir = mktempdir()
        setup_test_registries(regdir)
        Registry.add(url = joinpath(regdir, "RegistryFoo1"); io = devnull)
        env = mktempdir()
        write(joinpath(env, "Project.toml"), "[deps]\nRandom = \"9a3f8284-a2c9-5f02-9a11-845980a1fd5c\"\n")
        Pkg.activate(env)
        old_updated = Pkg.UPDATED_REGISTRY_THIS_SESSION[]
        try
            io = IOBuffer()
            Pkg.UPDATED_REGISTRY_THIS_SESSION[] = true
            Pkg.instantiate(; io)
            @test !occursin("Updating registry", String(take!(io)))
            @test isfile(joinpath(env, "Manifest.toml"))
        finally
            Pkg.UPDATED_REGISTRY_THIS_SESSION[] = old_updated
        end
    end
end

@testset "Offline registry operations" begin
    mktempdir() do dir
        setup_test_registries(dir)
        regpath = joinpath(dir, "RegistryFoo1")
        reg_uuid = UUID("e9fceed0-5623-4384-aff0-6db4c442647a")
        depot = joinpath(dir, "depot")
        project_file = joinpath(mkpath(joinpath(dir, "env")), "Project.toml")
        write(project_file, "[deps]\n")
        installed_regpath = joinpath(depot, "registries", "RegistryFoo")
        requests = String[]
        server = http_server() do sock, target
            push!(requests, target)
            write(sock, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        end
        old_depots = copy(DEPOT_PATH)
        old_defaults = copy(Pkg.Registry.DEFAULT_REGISTRIES)
        old_offline = Pkg.OFFLINE_MODE[]
        try
            empty!(DEPOT_PATH)
            push!(DEPOT_PATH, depot)
            empty!(Pkg.Registry.DEFAULT_REGISTRIES)
            push!(Pkg.Registry.DEFAULT_REGISTRIES, RegistrySpec(name = "RegistryFoo", uuid = reg_uuid, url = regpath))
            withenv("JULIA_PKG_SERVER" => server.url) do
                Pkg.offline(true)
                for only_if_empty in (true, false)
                    @test Pkg.Registry.download_default_registries(devnull; only_if_empty) === false
                end
                @test_logs Pkg.Registry.update(; io = devnull)
                @test !isdir(joinpath(depot, "registries"))
                @test isempty(requests)
                rm(joinpath(depot, "registries"); recursive = true, force = true)
                empty!(requests)

                # Each operation gets a fresh context because resolving rewrites the manifest.
                for (offline, operation) in (
                        (true, Pkg.Operations.ensure_manifest_registries!),
                        (true, Pkg.resolve),
                        (true, Pkg.update),
                        (true, ctx -> Pkg.instantiate(ctx; allow_autoprecomp = false)),
                        (false, ctx -> Pkg.update(ctx; update_registry = false)),
                        (false, Pkg.resolve),
                    )
                    Pkg.offline(offline)
                    ctx = Pkg.Types.Context(env = EnvCache(project_file), io = devnull)
                    ctx.env.manifest.registries["RegistryFoo"] = Pkg.Types.ManifestRegistryEntry(
                        id = "RegistryFoo", uuid = reg_uuid, url = regpath
                    )
                    @test_logs operation(ctx)
                    @test isempty(Pkg.Registry.reachable_registries())
                    @test isempty(requests)
                    rm(installed_regpath; recursive = true, force = true)
                    empty!(requests)
                end

                # Going online must still install missing manifest and default registries.
                Pkg.offline(false)
                ctx = Pkg.Types.Context(env = EnvCache(project_file), io = devnull)
                ctx.env.manifest.registries["RegistryFoo"] = Pkg.Types.ManifestRegistryEntry(
                    id = "RegistryFoo", uuid = reg_uuid, url = regpath
                )
                @test_logs Pkg.Operations.ensure_manifest_registries!(ctx)
                @test any(reg -> reg.uuid == reg_uuid, ctx.registries)
                @test isdir(installed_regpath)
                Pkg.Registry.rm(; uuid = reg_uuid, io = devnull)
                @test Pkg.Registry.download_default_registries(devnull) === true
                @test !isempty(requests)
                empty!(requests)

                # An offline update must neither query the server nor fetch the git remote.
                write(joinpath(regpath, "update_marker"), "new registry revision")
                git_init_and_commit(regpath; msg = "update registry")
                update_log = Pkg.Registry.get_registry_update_log()
                Pkg.offline(true)
                @test_logs Pkg.Registry.update(; io = devnull, update_cooldown = Second(0))
                @test !isfile(joinpath(installed_regpath, "update_marker"))
                @test Pkg.Registry.get_registry_update_log() == update_log
                @test isempty(requests)

                Pkg.offline(false)
                @test_logs Pkg.Registry.update(; io = devnull, update_cooldown = Second(0))
                @test isfile(joinpath(installed_regpath, "update_marker"))
                # Updating a git-only registry does not need to query the package server.
                @test isempty(requests)
            end
        finally
            Pkg.offline(old_offline)
            copy!(DEPOT_PATH, old_depots)
            empty!(Pkg.Registry.DEFAULT_REGISTRIES)
            append!(Pkg.Registry.DEFAULT_REGISTRIES, old_defaults)
            server.close()
        end
    end
end

end # module
