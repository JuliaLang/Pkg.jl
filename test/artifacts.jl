module ArtifactTests
import ..Pkg # ensure we are using the correct Pkg

using Test, Random, Pkg.Artifacts, Base.BinaryPlatforms, Pkg.PlatformEngines
import Pkg.Artifacts: pack_platform!, unpack_platform, with_artifacts_directory, ensure_all_artifacts_installed, extract_all_hashes
import Pkg.Operations: count_artifacts, artifact_suffix
using TOML, Dates, SHA
import Base: SHA1
import LibGit2

using ..Utils
using Preferences

# Helper function to create an artifact, then chmod() the whole thing to 0o644.  This is
# important to keep hashes stable across platforms that have different umasks, changing
# the permissions within a tree hash, breaking our tests.
function create_artifact_chmod(f::Function)
    return create_artifact() do path
        f(path)

        # Change all files to have 644 permissions, leave directories alone
        for (root, dirs, files) in walkdir(path)
            for f in files
                f = joinpath(root, f)
                islink(f) || chmod(f, 0o644)
            end
        end
    end
end

@testset "Artifact Creation" begin
    # We're going to ensure that our artifact creation does in fact give git-tree-sha1's.
    creators = [
        # First test the empty artifact
        (
            path -> begin
                # add no contents
            end, "4b825dc642cb6eb9a060e54bf8d69288fbee4904",
        ),

        # Next test creating a single file
        (
            path -> begin
                open(joinpath(path, "foo"), "w") do io
                    print(io, "Hello, world!")
                end
            end, "339aad93c0f854604248ea3b7c5b7edea20625a9",
        ),

        # Next we will test creating multiple files
        (
            path -> begin
                open(joinpath(path, "foo1"), "w") do io
                    print(io, "Hello")
                end
                open(joinpath(path, "foo2"), "w") do io
                    print(io, "world!")
                end
            end, "98cda294312216b19e2a973e9c291c0f5181c98c",
        ),

        # Finally, we will have nested directories and all that good stuff
        (
            path -> begin
                mkpath(joinpath(path, "bar", "bar"))
                open(joinpath(path, "bar", "bar", "foo1"), "w") do io
                    print(io, "Hello")
                end
                open(joinpath(path, "bar", "foo2"), "w") do io
                    print(io, "world!")
                end
                open(joinpath(path, "foo3"), "w") do io
                    print(io, "baz!")
                end

                # Empty directories do nothing to effect the hash, so we create one with a
                # random name to prove that it does not get hashed into the rest.  Also, it
                # turns out that life is cxomplex enough that we need to test the nested
                # empty directories case as well.
                rand_dir = joinpath(path, Random.randstring(8), "inner")
                mkpath(rand_dir)

                # Symlinks are not followed, even if they point to directories
                symlink("foo3", joinpath(path, "foo3_link"))
                symlink("../bar", joinpath(path, "bar", "infinite_link"))
            end, "86a1ce580587d5851fdfa841aeb3c8d55663f6f9",
        ),
    ]

    # Enable the following code snippet to figure out the correct gitsha's:
    if false
        for (creator, blah) in creators
            mktempdir() do path
                creator(path)
                for (root, dirs, files) in walkdir(path)
                    for f in files
                        chmod(joinpath(root, f), 0o644)
                    end
                end
                cd(path) do
                    read(`git init .`)
                    read(`git add . `)
                    read(`git commit --allow-empty -m "foo"`)
                    hash = chomp(String(read(`git log -1 --pretty='%T' HEAD`)))
                    println(hash)
                end
            end
        end
    end

    # Use a fresh artifacts directory: `create_artifact` keeps an existing directory
    # for the same hash, so the verification below would otherwise inspect whatever
    # an earlier run (or a restored CI cache) left in the depot.
    mktempdir() do artifacts_dir
        with_artifacts_directory(artifacts_dir) do
            for (creator, known_hash) in creators
                # Create artifact
                hash = create_artifact_chmod(creator)

                # Ensure it hashes to the correct gitsha:
                @test all(hash.bytes .== hex2bytes(known_hash))

                # Test that we can look it up and that it sits in the right place
                @test dirname(artifact_path(hash)) == artifacts_dir
                @test basename(artifact_path(hash)) == known_hash
                @test artifact_exists(hash)

                # Test that the artifact verifies
                @test verify_artifact(hash)
            end
        end
    end

    @testset "File permissions" begin
        mktempdir() do artifacts_dir
            with_artifacts_directory(artifacts_dir) do
                subdir = "subdir"
                file1 = "file1"
                file2 = "file2"
                dir_link = "dir_link"
                file_link = "file_link"
                hash = create_artifact() do dir
                    # Create files, links, and directories
                    mkpath(joinpath(dir, subdir))
                    touch(joinpath(dir, subdir, file1))
                    touch(joinpath(dir, subdir, file2))
                    symlink(basename(subdir), joinpath(dir, dir_link))
                    symlink(basename(file1), joinpath(dir, subdir, file_link))
                end
                artifact_dir = artifact_path(hash)
                # Make sure only files are read-only
                @test iszero(filemode(joinpath(artifact_dir, file1)) & 0o222)
                @test iszero(filemode(joinpath(artifact_dir, file2)) & 0o222)
                @test iszero(filemode(joinpath(artifact_dir, file_link)) & 0o222)
                @test !iszero(filemode(joinpath(artifact_dir, subdir)) & 0o222)
                @test !iszero(filemode(joinpath(artifact_dir, dir_link)) & 0o222)
                # Make sure we can delete the artifact directory without having
                # to manually change permissions
                rm(artifact_dir; recursive = true)
            end
        end
    end
end

@testset "all selected artifacts must be installed" begin
    mktempdir() do root
        with_artifacts_directory(joinpath(root, "artifacts")) do
            hashes = map(("first", "second")) do name
                create_artifact() do dir
                    write(joinpath(dir, "name"), name)
                end
            end
            toml = joinpath(root, "Artifacts.toml")
            for (name, hash) in zip(("first", "second"), hashes)
                bind_artifact!(toml, name, hash; download_info = [("file:///unused", "0"^64)])
            end
            @test Pkg.Operations.check_artifacts_downloaded(root)
            # Delete whichever entry is visited second, so the check cannot pass after
            # inspecting only the first artifact in the dictionary.
            artifacts = only(Pkg.Operations.collect_artifacts(root))[2]
            missing = last(collect(values(artifacts)))["git-tree-sha1"]
            remove_artifact(SHA1(missing))
            @test !Pkg.Operations.check_artifacts_downloaded(root)
        end
    end
end

@testset "artifact selector environment relocation" begin
    isolate() do
        mktempdir() do root
            uuid = "b8df255f-45df-4e3b-8d04-6a7f7496dbd4"
            manifest = joinpath(root, "custom-manifest.toml")
            write(
                manifest, """
                manifest_format = "2.0"
                [[deps.ArtifactSelectorDependency]]
                uuid = "$uuid"
                version = "0.1.0"
                path = "dependency"
                """
            )
            write(
                joinpath(root, "Project.toml"), """
                manifest = $(repr(manifest))
                [deps]
                ArtifactSelectorDependency = "$uuid"
                [preferences.ArtifactSelectorDependency]
                inherited = "root"
                overridden = "root"
                """
            )
            pkgroot = joinpath(root, "Consumer")
            mkpath(joinpath(pkgroot, ".pkg"))
            write(joinpath(pkgroot, "Project.toml"), "[deps]\nArtifactSelectorDependency = \"$uuid\"\n")
            script = joinpath(pkgroot, ".pkg", "select_artifacts.jl")
            artifacts = joinpath(pkgroot, "Artifacts.toml")
            write(artifacts, "")
            write(
                script, """
                using TOML
                manifest = TOML.parsefile(Base.project_file_manifest_path(Base.active_project()))
                TOML.print(Dict(
                    "version" => only(manifest["deps"]["ArtifactSelectorDependency"])["version"],
                    "preferences" => Base.get_preferences(Base.UUID("$uuid")),
                ))
                """
            )
            function select(env)
                Pkg.Operations.with_resolved_artifact_env(env) do project
                    Pkg.Operations.run_artifact_selector(script, artifacts, HostPlatform(); selector_project = project, env_key = nothing)
                end
            end

            env = Pkg.Types.EnvCache(joinpath(root, "Project.toml"))
            env.manifest[Base.UUID(uuid)].version = v"0.2.0"
            @test select(env)["version"] == "0.2.0"
            @test only(TOML.parsefile(manifest)["deps"]["ArtifactSelectorDependency"])["version"] == "0.1.0"

            # A workspace member shares its parent's manifest and inherits its preferences.
            child = joinpath(root, "member")
            mkpath(child)
            open(joinpath(root, "Project.toml"), "a") do io
                println(io, "\n[workspace]\nprojects = [\"member\"]")
            end
            cp(manifest, joinpath(root, "Manifest.toml"))
            write(
                joinpath(child, "Project.toml"), """
                [deps]
                ArtifactSelectorDependency = "$uuid"
                """
            )
            write(
                joinpath(child, "LocalPreferences.toml"), """
                [ArtifactSelectorDependency]
                overridden = "child"
                """
            )
            env = Pkg.Types.EnvCache(joinpath(child, "Project.toml"))
            env.manifest[Base.UUID(uuid)].version = v"0.2.0"
            selected = select(env)
            @test selected["version"] == "0.2.0"
            @test selected["preferences"] == Dict("inherited" => "root", "overridden" => "child")
            key = Pkg.Operations.selector_env_key(env)
            write(
                joinpath(root, "LocalPreferences.toml"), """
                [ArtifactSelectorDependency]
                inherited = "changed"
                """
            )
            @test Pkg.Operations.selector_env_key(env) != key
            @test select(env)["preferences"]["inherited"] == "changed"
        end
    end
end

@testset "artifact selector dependency identity" begin
    isolate() do
        mktempdir() do root
            # Two packages share a name. The active project depends on one and the hook's
            # package on the other; the hook must get the one from its own [deps].
            function write_dependency(dir, uuid, origin)
                mkpath(joinpath(dir, "src"))
                write(joinpath(dir, "Project.toml"), "name = \"Dep\"\nuuid = \"$uuid\"\n")
                return write(joinpath(dir, "src", "Dep.jl"), "module Dep\nconst origin = $(repr(origin))\nend\n")
            end
            user_uuid = "1e8a6f17-4a4f-4b6c-9a4b-2f4a0b2a5d01"
            hook_uuid = "5c3d2b21-8f2e-4d1a-b6e5-7a9c0d1e2f02"
            write_dependency(joinpath(root, "user"), user_uuid, "user")
            write_dependency(joinpath(root, "hook"), hook_uuid, "hook")
            write(joinpath(root, "Project.toml"), "[deps]\nDep = \"$user_uuid\"\n")
            write(
                joinpath(root, "Manifest.toml"), """
                manifest_format = "2.0"
                [[deps.Dep]]
                uuid = "$user_uuid"
                path = "user"
                [[deps.Dep]]
                uuid = "$hook_uuid"
                path = "hook"
                """
            )
            consumer = joinpath(root, "Consumer")
            mkpath(joinpath(consumer, ".pkg"))
            write(
                joinpath(consumer, "Project.toml"), """
                name = "Consumer"
                uuid = "9b7e6d5c-4a3b-4c2d-8e1f-0a9b8c7d6e03"
                [deps]
                Dep = "$hook_uuid"
                """
            )
            artifacts_toml = joinpath(consumer, "Artifacts.toml")
            write(artifacts_toml, "")
            selector = joinpath(consumer, ".pkg", "select_artifacts.jl")
            write(selector, "using Dep, TOML\nTOML.print(Dict(\"origin\" => Dep.origin))\n")
            env = Pkg.Types.EnvCache(joinpath(root, "Project.toml"))
            selected = Pkg.Operations.with_resolved_artifact_env(env) do project
                Pkg.Operations.run_artifact_selector(
                    selector, artifacts_toml, HostPlatform(); selector_project = project, env_key = nothing
                )
            end
            @test selected["origin"] == "hook"
        end
    end
end

@testset "artifact selectors cannot load their own package" begin
    isolate() do
        mktempdir() do root
            # The active project makes the hook's package loadable, but its artifacts are
            # selected by that very hook, so loading it must fail rather than pick up
            # whatever artifacts happen to be installed.
            pkg = joinpath(root, "SelfLoader")
            pkg_uuid = "2a1b3c4d-5e6f-4a7b-8c9d-0e1f2a3b4c05"
            mkpath(joinpath(pkg, "src"))
            mkpath(joinpath(pkg, ".pkg"))
            write(
                joinpath(pkg, "Project.toml"), """
                name = "SelfLoader"
                uuid = "$pkg_uuid"
                [deps]
                TOML = "fa267f1f-6049-4f14-aa54-33bafae1ed76"
                """
            )
            write(joinpath(pkg, "src", "SelfLoader.jl"), "module SelfLoader end\n")
            artifacts_toml = joinpath(pkg, "Artifacts.toml")
            write(artifacts_toml, "")
            selector = joinpath(pkg, ".pkg", "select_artifacts.jl")
            write(joinpath(root, "Project.toml"), "[deps]\nSelfLoader = \"$pkg_uuid\"\n")
            write(
                joinpath(root, "Manifest.toml"), """
                manifest_format = "2.0"
                [[deps.SelfLoader]]
                uuid = "$pkg_uuid"
                path = "SelfLoader"
                """
            )
            env = Pkg.Types.EnvCache(joinpath(root, "Project.toml"))
            function select(hook)
                write(selector, hook)
                return Pkg.Operations.with_resolved_artifact_env(env) do project
                    Pkg.Operations.run_artifact_selector(
                        selector, artifacts_toml, HostPlatform(); selector_project = project, env_key = nothing
                    )
                end
            end
            @test select("using TOML\nTOML.print(Dict(\"ok\" => true))\n") == Dict("ok" => true)
            @test_throws ProcessFailedException select("using SelfLoader, TOML\nTOML.print(Dict(\"ok\" => true))\n")
        end
    end
end

@testset "artifact selectors use resolved dependencies" begin
    temp_pkg_dir() do project_path
        for package in (
                "ArtifactSelectorDependencyOld",
                "ArtifactSelectorDependencyNew",
                "ArtifactSelectorWithDependency",
            )
            copy_test_package(project_path, package)
        end

        old_dependency = joinpath(project_path, "ArtifactSelectorDependencyOld")
        new_dependency = joinpath(project_path, "ArtifactSelectorDependencyNew")
        selector = joinpath(project_path, "ArtifactSelectorWithDependency")

        # The selector appends a line to this file on every run
        selector_runs_file = joinpath(selector, "selector_runs")
        selector_runs() = isfile(selector_runs_file) ? countlines(selector_runs_file) : 0

        function downloadable_artifact(name, selection)
            hash = create_artifact() do path
                write(joinpath(path, "selection"), selection)
                write(joinpath(path, "artifact"), name)
            end
            tarball = joinpath(project_path, "$name.tar.gz")
            archive_artifact(hash, tarball)
            sha256 = bytes2hex(open(SHA.sha256, tarball))
            remove_artifact(hash)
            return (; hash, url = make_file_url(tarball), sha256)
        end

        bootstrap = downloadable_artifact("bootstrap", "new")
        bind_artifact!(
            joinpath(new_dependency, "Artifacts.toml"), "bootstrap", bootstrap.hash;
            download_info = [(bootstrap.url, bootstrap.sha256)],
        )

        selected = Dict(
            selection => downloadable_artifact("selected-$selection", selection)
                for selection in ("old", "new")
        )
        for selection in ("old", "new")
            platform = HostPlatform()
            platform["selection"] = selection
            artifact = selected[selection]
            bind_artifact!(
                joinpath(selector, "Artifacts.toml"), "selected", artifact.hash;
                download_info = [(artifact.url, artifact.sha256)], platform,
            )
        end

        @test !artifact_exists(bootstrap.hash)
        @test !artifact_exists(selected["old"].hash)
        @test !artifact_exists(selected["new"].hash)

        Pkg.activate(project_path)
        Pkg.develop(path = old_dependency)

        # Update the dependency and add its consumer in one resolution. The selector must
        # see the new version even though the old version is still recorded on disk, and
        # the new version's artifact must be installed before its module can be loaded.
        Pkg.develop(
            [
                Pkg.Types.PackageSpec(path = new_dependency),
                Pkg.Types.PackageSpec(path = selector),
            ]
        )

        @test artifact_exists(bootstrap.hash)
        @test artifact_exists(selected["new"].hash)
        @test !artifact_exists(selected["old"].hash)

        # The selector ran once for the resolution. Instantiating the environment written
        # to disk reuses the cached result rather than running it again.
        @test selector_runs() == 1
        Pkg.instantiate()
        @test selector_runs() == 1

        # Status never runs selectors, whether or not a result is cached, and reports the
        # package as downloaded as soon as its source is present.
        Pkg.Operations.clear_selector_cache!()
        remove_artifact(selected["new"].hash)
        status = sprint(io -> Pkg.status(; io))
        @test selector_runs() == 1
        @test !occursin("not downloaded", status)
        Pkg.instantiate()
        @test selector_runs() == 2
        @test artifact_exists(selected["new"].hash)

        # Editing a development hook invalidates the cached result in the same session.
        selector_path = joinpath(selector, ".pkg", "select_artifacts.jl")
        open(selector_path, "a") do io
            println(io)
        end
        Pkg.instantiate()
        @test selector_runs() == 3
        Pkg.instantiate()
        @test selector_runs() == 3

        # Loading the dependency from the selector precompiled it. That cache must be
        # usable at the default optimization level, or it is recompiled on first use.
        dependency_id = "Base.PkgId(Base.UUID(\"b8df255f-45df-4e3b-8d04-6a7f7496dbd4\"), \"ArtifactSelectorDependency\")"
        cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(project_path) -e "print(Base.isprecompiled($dependency_id))"`
        @test read(cmd, String) == "true"

        # Instantiation checks a dependency's static artifacts before running the
        # selectors that may load it. A missing bootstrap artifact must make that check
        # fail without running the dependent selector, which then runs exactly once
        # during the dependency-first download.
        remove_artifact(bootstrap.hash)
        remove_artifact(selected["new"].hash)
        Pkg.Operations.clear_selector_cache!()
        runs_before = selector_runs()
        Pkg.instantiate()
        @test artifact_exists(bootstrap.hash)
        @test artifact_exists(selected["new"].hash)
        @test selector_runs() == runs_before + 1

        cmd = `$(Base.julia_cmd()) --startup-file=no --project=$(project_path) -e 'using ArtifactSelectorWithDependency; print(ArtifactSelectorWithDependency.selected_artifact())'`
        @test chomp(read(cmd, String)) == "new"

        # Exercise loading through the consumer's [deps], without a direct dependency
        # in the active project providing the name-to-UUID mapping.
        Pkg.rm("ArtifactSelectorDependency")
        @test !haskey(Pkg.project().dependencies, "ArtifactSelectorDependency")

        # The checkout's manifest must not redirect the dependency to the old version,
        # and its LocalPreferences.toml must not reach the hook.
        write(
            joinpath(selector, "Manifest.toml"), """
            manifest_format = "2.0"
            [[deps.ArtifactSelectorDependency]]
            uuid = "b8df255f-45df-4e3b-8d04-6a7f7496dbd4"
            version = "0.1.0"
            path = $(repr(old_dependency))
            """
        )
        write(
            joinpath(selector, "LocalPreferences.toml"), """
            [ArtifactSelectorDependency]
            leaked = "checkout"
            """
        )
        write(
            selector_path, """
            open(io -> println(io, join(ARGS, " ")), joinpath(dirname(@__DIR__), "selector_runs"), "a")
            using ArtifactSelectorDependency
            using Artifacts, TOML
            using Base.BinaryPlatforms
            isempty(Base.get_preferences(Base.PkgId(ArtifactSelectorDependency).uuid)) ||
                error("checkout preferences leaked into the selector")
            platform = HostPlatform(parse(Platform, only(ARGS)))
            platform["selection"] = ArtifactSelectorDependency.selection
            TOML.print(stdout, select_downloadable_artifacts(joinpath(@__DIR__, "..", "Artifacts.toml"); platform))
            """
        )
        remove_artifact(selected["new"].hash)
        Pkg.Operations.clear_selector_cache!()
        Pkg.instantiate()
        @test artifact_exists(selected["new"].hash)
        @test !artifact_exists(selected["old"].hash)
        rm(joinpath(selector, "Manifest.toml"))
        rm(joinpath(selector, "LocalPreferences.toml"))

        # The bootstrap dependency can itself have a selector. Its artifacts must be
        # installed before the consumer runs, including on a cold selector cache.
        mkpath(joinpath(new_dependency, ".pkg"))
        write(
            joinpath(new_dependency, ".pkg", "select_artifacts.jl"), """
            using Artifacts, TOML
            TOML.print(select_downloadable_artifacts(joinpath(@__DIR__, "..", "Artifacts.toml")))
            """
        )
        remove_artifact(bootstrap.hash)
        remove_artifact(selected["new"].hash)
        Pkg.Operations.clear_selector_cache!()
        runs_before = selector_runs()
        Pkg.instantiate()
        @test artifact_exists(bootstrap.hash)
        @test artifact_exists(selected["new"].hash)
        @test selector_runs() == runs_before + 1
    end
end
@testset "offline resolution does not run artifact selectors" begin
    temp_pkg_dir() do project_path
        # A registered package with a selector that records every run
        pkg_uuid = "7c1e3b2a-9d4f-4e6b-8a5c-2f0d1e9b3c04"
        pkg_repo_path = joinpath(project_path, "OfflineSelector")
        mkpath(joinpath(pkg_repo_path, "src"))
        mkpath(joinpath(pkg_repo_path, ".pkg"))
        write(
            joinpath(pkg_repo_path, "Project.toml"), """
            name = "OfflineSelector"
            uuid = "$pkg_uuid"
            version = "0.1.0"
            """
        )
        write(joinpath(pkg_repo_path, "src", "OfflineSelector.jl"), "module OfflineSelector end\n")
        write(joinpath(pkg_repo_path, "Artifacts.toml"), "")
        selector_runs_file = joinpath(project_path, "selector_runs")
        selector_runs() = isfile(selector_runs_file) ? countlines(selector_runs_file) : 0
        write(
            joinpath(pkg_repo_path, ".pkg", "select_artifacts.jl"), """
            open($(repr(selector_runs_file)), "a") do io
                println(io, "run")
            end
            """
        )
        git_init_and_commit(pkg_repo_path)
        pkg_tree_hash = LibGit2.with(LibGit2.GitRepo(pkg_repo_path)) do repo
            string(LibGit2.GitHash(LibGit2.peel(LibGit2.GitTree, LibGit2.head(repo))))
        end

        regpath = joinpath(project_path, "OfflineReg")
        mkpath(joinpath(regpath, "OfflineSelector"))
        regpath_toml = replace(regpath, "\\" => "/")
        pkg_repo_path_toml = replace(pkg_repo_path, "\\" => "/")
        write(
            joinpath(regpath, "Registry.toml"), """
            name = "OfflineReg"
            uuid = "3a2b1c0d-4e5f-4a6b-9c8d-7e6f5a4b3c05"
            repo = "$regpath_toml"
            [packages]
            $pkg_uuid = { name = "OfflineSelector", path = "OfflineSelector" }
            """
        )
        write(
            joinpath(regpath, "OfflineSelector", "Package.toml"), """
            name = "OfflineSelector"
            uuid = "$pkg_uuid"
            repo = "$pkg_repo_path_toml"
            """
        )
        write(
            joinpath(regpath, "OfflineSelector", "Versions.toml"), """
            ["0.1.0"]
            git-tree-sha1 = "$pkg_tree_hash"
            """
        )
        git_init_and_commit(regpath)
        Pkg.Registry.add(url = regpath)

        Pkg.activate(project_path)
        Pkg.add("OfflineSelector")
        @test selector_runs() == 1

        # Offline resolution only considers installed versions. Deciding whether a
        # registered version is installed must not run its selector, which would
        # execute outside any resolved environment. The environment does not change,
        # so the installation check afterwards reuses the cached selection.
        Pkg.offline()
        try
            Pkg.update()
        finally
            Pkg.offline(false)
        end
        @test Pkg.dependencies()[Base.UUID(pkg_uuid)].version == v"0.1.0"
        @test selector_runs() == 1
    end
end


@testset "with_artifacts_directory()" begin
    mktempdir() do art_dir
        with_artifacts_directory(art_dir) do
            hash = create_artifact() do path
                touch(joinpath(path, "foo"))
            end
            @test startswith(artifact_path(hash), art_dir)
        end
    end
end

@testset "Artifacts.toml Utilities" begin
    # First, let's test our ability to find Artifacts.toml files;
    ATS = joinpath(@__DIR__, "test_packages", "ArtifactTOMLSearch")
    test_modules = [
        joinpath(ATS, "pkg.jl") => joinpath(ATS, "Artifacts.toml"),
        joinpath(ATS, "sub_module", "pkg.jl") => joinpath(ATS, "Artifacts.toml"),
        joinpath(ATS, "sub_package", "pkg.jl") => joinpath(ATS, "sub_package", "Artifacts.toml"),
        joinpath(ATS, "julia_artifacts_test", "pkg.jl") => joinpath(ATS, "julia_artifacts_test", "JuliaArtifacts.toml"),
        joinpath(@__DIR__, "test_packages", "BasicSandbox", "src", "Foo.jl") => nothing,
    ]
    for (test_src, artifacts_toml) in test_modules
        temp_pkg_dir() do pkg_dir
            # Test that the Artifacts.toml that was found is what we expected
            @test find_artifacts_toml(test_src) == artifacts_toml

            # Load `arty` and check its gitsha
            if artifacts_toml !== nothing
                arty_hash = SHA1("43563e7631a7eafae1f9f8d9d332e3de44ad7239")
                @test artifact_hash("arty", artifacts_toml) == arty_hash

                @test arty_hash in extract_all_hashes(artifacts_toml)

                # Ensure it's installable (we uninstall first, to make sure)
                @test !artifact_exists(arty_hash)

                @test ensure_artifact_installed("arty", artifacts_toml) == artifact_path(arty_hash)
                @test verify_artifact(arty_hash)

                # Make sure doing it twice "just works"
                @test ensure_artifact_installed("arty", artifacts_toml) == artifact_path(arty_hash)

                # clean up after thyself
                remove_artifact(arty_hash)
                @test !verify_artifact(arty_hash)
            end
        end
    end

    # Test binding/unbinding
    temp_pkg_dir() do path
        hash = create_artifact() do path
            open(joinpath(path, "foo.txt"), "w") do io
                print(io, "hello, world!")
            end
        end

        # Bind this artifact to something
        artifacts_toml = joinpath(path, "Artifacts.toml")
        @test artifact_hash("foo_txt", artifacts_toml) == nothing
        bind_artifact!(artifacts_toml, "foo_txt", hash)

        # Test that this binding worked
        @test artifact_hash("foo_txt", artifacts_toml) == hash
        @test ensure_artifact_installed("foo_txt", artifacts_toml) == artifact_path(hash)

        # Test that binding caused an entry in the manifest_usage.toml
        usage = TOML.parsefile(joinpath(Pkg.logdir(), "artifact_usage.toml"))
        @test any(x -> startswith(x, artifacts_toml), keys(usage))

        # Test that we can overwrite bindings
        hash2 = create_artifact() do path
            open(joinpath(path, "foo.txt"), "w") do io
                print(io, "goodbye, world!")
            end
        end
        @test_throws ErrorException bind_artifact!(artifacts_toml, "foo_txt", hash2)
        @test artifact_hash("foo_txt", artifacts_toml) == hash
        bind_artifact!(artifacts_toml, "foo_txt", hash2; force = true)
        @test artifact_hash("foo_txt", artifacts_toml) == hash2

        # Test that we can un-bind
        unbind_artifact!(artifacts_toml, "foo_txt")
        @test artifact_hash("foo_txt", artifacts_toml) == nothing

        # Test platform-specific binding and providing download_info
        download_info = [
            ArtifactDownloadInfo("http://google.com/hello_world", "0"^64),
            ArtifactDownloadInfo("http://microsoft.com/hello_world", "a"^64, 1),
        ]

        # First, test the binding of things with various platforms and overwriting and such works properly
        linux64 = Platform("x86_64", "linux")
        win32 = Platform("i686", "windows")
        bind_artifact!(artifacts_toml, "foo_txt", hash; download_info = download_info, platform = linux64)
        @test artifact_hash("foo_txt", artifacts_toml; platform = linux64) == hash
        @test artifact_hash("foo_txt", artifacts_toml; platform = Platform("x86_64", "macos")) == nothing
        @test_throws ErrorException bind_artifact!(artifacts_toml, "foo_txt", hash2; download_info = download_info, platform = linux64)
        bind_artifact!(artifacts_toml, "foo_txt", hash; download_info = download_info, platform = win32)
        bind_artifact!(artifacts_toml, "foo_txt", hash2; download_info = download_info, platform = linux64, force = true)
        @test artifact_hash("foo_txt", artifacts_toml; platform = linux64) == hash2
        @test artifact_hash("foo_txt", artifacts_toml; platform = win32) == hash
        @test ensure_artifact_installed("foo_txt", artifacts_toml; platform = linux64) == artifact_path(hash2)
        @test ensure_artifact_installed("foo_txt", artifacts_toml; platform = win32) == artifact_path(hash)
        # No mapping for the requested platform (#1465)
        @test_throws r"Artifact 'foo_txt' in .* has no mapping for platform x86_64-apple-darwin; available platforms: .*x86_64-linux-gnu" ensure_artifact_installed("foo_txt", artifacts_toml; platform = Platform("x86_64", "macos"))

        # Default HostPlatform() adds a compare_strategy key that doesn't get picked up from
        # the Artifacts.toml
        testhost = Platform("x86_64", "linux", Dict("libstdcxx_version" => "1.2.3"))
        # Newer Julia translates the `libstdcxx_version` tag into `cxxlib_version`
        # (with `cxxlib=libstdcxx`), so set the compare strategy on whichever version
        # tag the platform actually ended up with.
        version_key = haskey(tags(testhost), "libstdcxx_version") ? "libstdcxx_version" : "cxxlib_version"
        BinaryPlatforms.set_compare_strategy!(testhost, version_key, BinaryPlatforms.compare_version_cap)
        @test_throws ErrorException bind_artifact!(artifacts_toml, "foo_txt", hash; download_info = download_info, platform = testhost)

        # Next, check that we can get the download_info properly:
        meta = artifact_meta("foo_txt", artifacts_toml; platform = win32)
        @test meta["download"][1]["url"] == "http://google.com/hello_world"
        @test !haskey(meta["download"][1], "size")
        @test meta["download"][2]["sha256"] == "a"^64
        @test meta["download"][2]["size"] == 1

        rm(artifacts_toml)

        # test relative Artifacts.toml paths (https://github.com/simeonschaub/ArtifactUtils.jl/issues/19)
        cd(path) do
            hash3 = create_artifact() do path
                open(joinpath(path, "foo.txt"), "w") do io
                    print(io, "bla bla")
                end
            end

            # Bind this artifact to something
            artifacts_toml = "Artifacts.toml" # no parent dir specified
            @test artifact_hash("foo_txt", artifacts_toml) == nothing
            bind_artifact!(artifacts_toml, "foo_txt", hash3)

            # Test that this binding worked
            @test artifact_hash("foo_txt", artifacts_toml) == hash3
            @test ensure_artifact_installed("foo_txt", artifacts_toml) == artifact_path(hash3)
        end
    end

    # Let's test some known-bad Artifacts.toml files
    badifact_dir = joinpath(@__DIR__, "artifacts", "bad")

    # First, parsing errors
    @test_logs (:error, r"contains no `git-tree-sha1`") artifact_meta("broken_artifact", joinpath(badifact_dir, "no_gitsha.toml"))
    @test_logs (:error, r"malformed, must be array or dict!") artifact_meta("broken_artifact", joinpath(badifact_dir, "not_a_table.toml"))

    # Next, test incorrect download errors
    for ignore_hash in (false, true)
        withenv("JULIA_PKG_IGNORE_HASHES" => ignore_hash ? "1" : nothing) do;
            mktempdir() do dir
                with_artifacts_directory(dir) do
                    @test artifact_meta("broken_artifact", joinpath(badifact_dir, "incorrect_gitsha.toml")) != nothing
                    if !ignore_hash
                        @test_throws ErrorException ensure_artifact_installed("broken_artifact", joinpath(badifact_dir, "incorrect_gitsha.toml"))
                    else
                        @test_logs (:error, r"Tree Hash Mismatch!") match_mode = :any  begin
                            path = ensure_artifact_installed("broken_artifact", joinpath(badifact_dir, "incorrect_gitsha.toml"))
                            @test endswith(path, "0000000000000000000000000000000000000000")
                            @test isdir(path)
                        end
                    end
                end
            end
        end
    end

    mktempdir() do dir
        with_artifacts_directory(dir) do
            @test artifact_meta("broken_artifact", joinpath(badifact_dir, "incorrect_sha256.toml")) != nothing
            @test_throws r"Hash Mismatch!" ensure_artifact_installed("broken_artifact", joinpath(badifact_dir, "incorrect_sha256.toml"))

            artifact_toml = joinpath(badifact_dir, "doesnotexist.toml")
            @test_throws ErrorException ensure_artifact_installed("does_not_exist", artifact_toml)
        end
    end
end


@testset "Artifact archival" begin
    mktempdir() do art_dir
        with_artifacts_directory(art_dir) do
            hash = create_artifact(p -> touch(joinpath(p, "foo")))
            tarball_path = joinpath(art_dir, "foo.tar.gz")
            archive_artifact(hash, tarball_path)
            @test "foo" in list_tarball_files(tarball_path)

            # Test archiving something that doesn't exist fails
            remove_artifact(hash)
            @test_throws ErrorException archive_artifact(hash, tarball_path)
        end
    end
end

@testset "Artifact Usage" begin
    # Don't use `temp_pkg_dir()` here because we need `Pkg.test()` to run in the
    # same package context as the one we're running in right now.  Yes, this pollutes
    # the global artifact namespace and package list, but it should be harmless.
    mktempdir() do project_path
        with_pkg_env(project_path) do
            path = git_init_package(project_path, joinpath(@__DIR__, "test_packages", "ArtifactInstallation"))
            add_this_pkg()
            Pkg.add(
                Pkg.Types.PackageSpec(
                    name = "ArtifactInstallation",
                    uuid = Base.UUID("02111abe-2050-1119-117e-b30112b5bdc4"),
                    path = path,
                )
            )

            # Run test harness
            Pkg.test("ArtifactInstallation")

            # Also manually do it
            run_in_subprocess("using ArtifactInstallation; do_test()")
        end
    end

    # Ensure that `instantiate()` installs artifacts:
    temp_pkg_dir() do project_path
        copy_test_package(project_path, "ArtifactInstallation")
        Pkg.activate(joinpath(project_path, "ArtifactInstallation"))
        add_this_pkg()
        Pkg.instantiate(; verbose = true)

        # Manual test that artifact is installed by instantiate()
        artifacts_toml = joinpath(project_path, "ArtifactInstallation", "Artifacts.toml")
        hwc_hash = artifact_hash("HelloWorldC", artifacts_toml)
        @test artifact_exists(hwc_hash)
    end

    # Ensure that porous platform coverage works with ensure_all_installed()
    temp_pkg_dir() do project_path
        copy_test_package(project_path, "ArtifactInstallation")
        artifacts_toml = joinpath(project_path, "ArtifactInstallation", "Artifacts.toml")

        # Try to install all artifacts for the given platform, knowing full well that
        # HelloWorldC will fail to match any artifact to this bogus platform
        bogus_platform = Platform("bogus", "linux")
        artifacts = select_downloadable_artifacts(artifacts_toml; platform = bogus_platform)
        for name in keys(artifacts)
            ensure_artifact_installed(name, artifacts[name], artifacts_toml; platform = bogus_platform)
        end

        # Test that HelloWorldC doesn't even show up
        hwc_hash = artifact_hash("HelloWorldC", artifacts_toml; platform = bogus_platform)
        @test hwc_hash === nothing

        # Test that socrates shows up, but is not installed, because it's lazy
        socrates_hash = artifact_hash("socrates", artifacts_toml; platform = bogus_platform)
        @test !artifact_exists(socrates_hash)

        # Test that collapse_the_symlink is installed
        cts_hash = artifact_hash("collapse_the_symlink", artifacts_toml; platform = bogus_platform)
        @test artifact_exists(cts_hash)
    end

    # Ensure that platform augmentation hooks work.  We will switch between two arbitrary artifacts for this,
    # by inspecting an environment variable in our package hook.
    engaged_hash = SHA1("a5f8161ca1ab2e94fedd3578586fe06d7906177c")
    engaged_url = "https://github.com/JuliaBinaryWrappers/HelloWorldGo_jll.jl/releases/download/HelloWorldGo-v1.0.4+0/HelloWorldGo.v1.0.4.aarch64-linux-musl.tar.gz"
    engaged_sha256 = "9b66d6b02a370d0170a8c217a872cd1f3d53de267d4e63c22a40b49f04367f8a"
    disengaged_hash = SHA1("ea8ea92ecd57aa602d254ca6c637309642202768")
    disengaged_url = "https://github.com/JuliaBinaryWrappers/HelloWorldGo_jll.jl/releases/download/HelloWorldGo-v1.0.4+0/HelloWorldGo.v1.0.4.i686-w64-mingw32.tar.gz"
    disengaged_sha256 = "5c96a327fc6f0dc71d533373bc6cc6719a1e477c72319b800f29abf1b1e7d812"

    function generate_flooblegrank_artifacts(ap_path)
        # Bind both "engaged" and "disengaged" variants of our `gooblebox` artifact to generate an Artifacts.toml file
        artifacts_toml = joinpath(ap_path, "Artifacts.toml")
        engaged_platform = HostPlatform()
        engaged_platform["flooblecrank"] = "engaged"
        Pkg.Artifacts.bind_artifact!(
            artifacts_toml,
            "gooblebox",
            engaged_hash;
            download_info = [(engaged_url, engaged_sha256)],
            platform = engaged_platform,
        )
        disengaged_platform = HostPlatform()
        disengaged_platform["flooblecrank"] = "disengaged"
        disengaged_adi = ArtifactDownloadInfo(disengaged_url, disengaged_sha256)
        Pkg.Artifacts.bind_artifact!(
            artifacts_toml,
            "gooblebox",
            disengaged_hash;
            download_info = [disengaged_adi],
            platform = disengaged_platform,
        )
    end

    for flooblecrank_status in ("engaged", "disengaged")
        # Ensure that they're both missing at first so tests can fail properly
        temp_pkg_dir() do project_path
            copy_test_package(project_path, "AugmentedPlatform")
            ap_path = joinpath(project_path, "AugmentedPlatform")
            generate_flooblegrank_artifacts(ap_path)

            Pkg.activate(ap_path)

            @test !isdir(artifact_path(engaged_hash))
            @test !isdir(artifact_path(disengaged_hash))

            if flooblecrank_status == "engaged"
                right_hash = engaged_hash
                wrong_hash = disengaged_hash
            else
                right_hash = disengaged_hash
                wrong_hash = engaged_hash
            end

            # Set the flooblecrank via its preference
            set_preferences!(
                joinpath(ap_path, "LocalPreferences.toml"),
                "AugmentedPlatform",
                "flooblecrank" => flooblecrank_status,
            )

            add_this_pkg()
            @test isdir(artifact_path(right_hash))
            @test !isdir(artifact_path(wrong_hash))

            # Manual test that artifact is installed by instantiate()
            artifacts_toml = joinpath(ap_path, "Artifacts.toml")
            p = HostPlatform()
            p["flooblecrank"] = flooblecrank_status
            flooblecrank_hash = artifact_hash("gooblebox", artifacts_toml; platform = p)
            @test flooblecrank_hash == right_hash
            @test artifact_exists(flooblecrank_hash)

            # Test that if we load the package, it knows how to find its own artifact,
            # because it feeds the right `Platform` object through to `@artifact_str()`
            cmd = addenv(
                `$(Base.julia_cmd()) --color=yes --code-coverage=none --project=$(ap_path) -e 'using AugmentedPlatform; print(get_artifact_dir("gooblebox"))'`,
                "FLOOBLECRANK" => flooblecrank_status
            )
            using_output = chomp(String(read(cmd)))
            @test success(cmd)
            @test artifact_path(right_hash) == using_output

            tmpdir = mktempdir()
            mkpath("$tmpdir/foo/$(flooblecrank_status)")
            rm("$tmpdir/foo/$(flooblecrank_status)"; recursive = true, force = true)
            cp(project_path, "$tmpdir/foo/$(flooblecrank_status)")
            cp(Base.DEPOT_PATH[1], "$tmpdir/foo/$(flooblecrank_status)/depot")
        end
    end

    # Also run a test of "cross-installation"
    temp_pkg_dir() do project_path
        copy_test_package(project_path, "AugmentedPlatform")
        ap_path = joinpath(project_path, "AugmentedPlatform")
        generate_flooblegrank_artifacts(ap_path)

        Pkg.activate(ap_path)
        @test !isdir(artifact_path(engaged_hash))
        @test !isdir(artifact_path(disengaged_hash))

        # Set the flooblecrank via its preference
        set_preferences!(
            joinpath(ap_path, "LocalPreferences.toml"),
            "AugmentedPlatform",
            "flooblecrank" => "disengaged",
        )

        p = HostPlatform()
        p["flooblecrank"] = "engaged"
        add_this_pkg(; platform = p)
        @test isdir(artifact_path(engaged_hash))
        @test !isdir(artifact_path(disengaged_hash))
    end

    # Also run a test of "cross-installation" use `Pkg.API.instantiate(;platform)`
    temp_pkg_dir() do project_path
        copy_test_package(project_path, "AugmentedPlatform")
        ap_path = joinpath(project_path, "AugmentedPlatform")
        generate_flooblegrank_artifacts(ap_path)

        Pkg.activate(ap_path)
        @test !isdir(artifact_path(engaged_hash))
        @test !isdir(artifact_path(disengaged_hash))

        # Set the flooblecrank via its preference
        set_preferences!(
            joinpath(ap_path, "LocalPreferences.toml"),
            "AugmentedPlatform",
            "flooblecrank" => "disengaged",
        )

        add_this_pkg()

        p = HostPlatform()
        p["flooblecrank"] = "engaged"
        Pkg.API.instantiate(; platform = p)

        @test isdir(artifact_path(engaged_hash))
        @test isdir(artifact_path(disengaged_hash))
    end
end

@testset "Artifact GC collect delay" begin
    temp_pkg_dir() do tmpdir
        live_hash = create_artifact_chmod() do path
            open(joinpath(path, "README.md"), "w") do io
                print(io, "I will not go quietly into that dark night.")
            end
            open(joinpath(path, "binary.data"), "w") do io
                write(io, rand(UInt8, 1024))
            end
        end
        die_hash = create_artifact_chmod() do path
            open(joinpath(path, "README.md"), "w") do io
                print(io, "Let me sleep!")
            end
            open(joinpath(path, "binary.data"), "w") do io
                write(io, rand(UInt8, 1024))
            end
        end

        # We have created two separate artifacts
        @test live_hash != die_hash

        # Test that artifact_usage.toml does not exist
        usage_path = joinpath(Pkg.logdir(), "artifact_usage.toml")
        @test !isfile(usage_path)

        # We bind them here and now
        artifacts_toml = joinpath(tmpdir, "Artifacts.toml")
        bind_artifact!(artifacts_toml, "live", live_hash)
        bind_artifact!(artifacts_toml, "die", die_hash)

        # Now test that the usage file exists, and contains our Artifacts.toml
        usage = TOML.parsefile(usage_path)
        @test any(x -> startswith(x, artifacts_toml), keys(usage))

        # Test that a gc() doesn't remove anything
        @test artifact_exists(live_hash)
        @test artifact_exists(die_hash)
        Pkg.gc()
        @test artifact_exists(live_hash)
        @test artifact_exists(die_hash)

        # Test that unbinding the `die_hash` and running `gc()` again still doesn't
        # remove it, but it does add it to the orphan list
        unbind_artifact!(artifacts_toml, "die")
        # Test that unbound artifacts are cleaned up
        Pkg.gc()
        @test artifact_exists(live_hash)
        @test !artifact_exists(die_hash)

        # Test cleanup of the remaining artifact
        unbind_artifact!(artifacts_toml, "live")
        Pkg.gc()
        @test !artifact_exists(live_hash)
        @test !artifact_exists(die_hash)
    end
end

@testset "Override.toml" begin
    # We are going to test artifact overrides by creating an overlapping set of depots,
    # each with some artifacts installed within, then checking via things like
    # `artifact_path()` to ensure that our overrides are actually working.

    mktempdir() do depot_container
        depot1 = joinpath(depot_container, "depot1")
        depot2 = joinpath(depot_container, "depot2")
        depot3 = joinpath(depot_container, "depot3")

        make_foo(dir) = open(io -> print(io, "foo"), joinpath(dir, "foo"), "w")
        make_bar(dir) = open(io -> print(io, "bar"), joinpath(dir, "bar"), "w")
        make_baz(dir) = open(io -> print(io, "baz"), joinpath(dir, "baz"), "w")

        foo_hash = SHA1("2f42e2c1c1afd4ef8c66a2aaba5d5e1baddcab33")
        bar_hash = SHA1("64d0b4f8d9c004b862b38c4acfbd74988226995c")
        baz_hash = SHA1("087d8c93bff2f2b05f016bcd6ec653c8def76568")

        # First, create artifacts in each depot, with some overlap
        with_artifacts_directory(joinpath(depot3, "artifacts")) do
            @test create_artifact_chmod(make_foo) == foo_hash
            @test create_artifact_chmod(make_bar) == bar_hash
            @test create_artifact_chmod(make_baz) == baz_hash
        end
        with_artifacts_directory(joinpath(depot2, "artifacts")) do
            @test create_artifact_chmod(make_bar) == bar_hash
            @test create_artifact_chmod(make_baz) == baz_hash
        end
        with_artifacts_directory(joinpath(depot1, "artifacts")) do
            @test create_artifact_chmod(make_baz) == baz_hash
        end

        # Next, set up our depot path, with `depot1` as the "innermost" depot.
        old_depot_path = copy(DEPOT_PATH)
        empty!(DEPOT_PATH)
        append!(DEPOT_PATH, [depot1, depot2, depot3])
        Base.append_bundled_depot_path!(DEPOT_PATH)

        # First sanity check; does our depot path searching code actually work properly?
        @test startswith(artifact_path(foo_hash), depot3)
        @test startswith(artifact_path(bar_hash), depot2)
        @test startswith(artifact_path(baz_hash), depot1)

        # Our `test/test_packages/ArtifactOverrideLoading` package contains some artifacts
        # that will not load unless they are properly overridden
        aol_uuid = Base.UUID("7b879065-7f74-5fa4-bdd5-9b7a15df8941")

        # Create an arbitrary absolute path for `barty`
        barty_override_path = abspath(joinpath(depot_container, "a_wild_barty_appears"))
        mkpath(barty_override_path)

        # Next, let's start spitting out some Overrides.toml files.  We'll make
        # one in `depot2`, then eventually create one in `depot1` to override these
        # overrides!
        open(joinpath(depot2, "artifacts", "Overrides.toml"), "w") do io
            overrides = Dict(
                # Override baz_hash to point to `bar_hash`
                bytes2hex(baz_hash.bytes) => bytes2hex(bar_hash.bytes),

                # Override "ArtifactOverrideLoading.arty" to point to `bar_hash` as well.
                # Override "ArtifactOverrideLoading.barty" to point to a location on disk
                string(aol_uuid) => Dict(
                    "arty" => bytes2hex(bar_hash.bytes),
                    "barty" => barty_override_path,
                )
            )
            TOML.print(io, overrides)
        end

        # Force Pkg to reload what it knows about artifact overrides
        @inferred Union{Nothing, Dict{Symbol, Any}} Pkg.Artifacts.load_overrides(; force = true)

        # Verify that the hash-based override worked
        @test artifact_path(baz_hash) == artifact_path(bar_hash)
        @test !endswith(artifact_path(baz_hash), bytes2hex(baz_hash.bytes))

        # Verify that the name-based override worked; extract paths from module that
        # loads overridden package artifacts.
        Pkg.activate(depot_container) do
            copy_test_package(depot_container, "ArtifactOverrideLoading")
            Pkg.develop(
                Pkg.Types.PackageSpec(
                    name = "ArtifactOverrideLoading",
                    uuid = aol_uuid,
                    path = joinpath(depot_container, "ArtifactOverrideLoading"),
                )
            )

            arty_path, barty_path = split(run_in_subprocess("using ArtifactOverrideLoading; println(arty_path); print(barty_path)"), '\n')

            @test arty_path == artifact_path(bar_hash)
            @test barty_path == barty_override_path
        end

        # Excellent.  Let's add another Overrides.toml, this time in `depot1`, to muck
        # with the two overrides we put in previously, as well as `foo_hash`.
        open(joinpath(depot1, "artifacts", "Overrides.toml"), "w") do io
            overrides = Dict(
                # Override `foo` to an absolute path, then remove all overrides on `baz`
                bytes2hex(foo_hash.bytes) => barty_override_path,
                bytes2hex(baz_hash.bytes) => "",

                # Override "ArtifactOverrideLoading.arty" to point to `barty_override_path` as well.
                string(aol_uuid) => Dict(
                    "arty" => barty_override_path,
                )
            )
            TOML.print(io, overrides)
        end

        # Force Pkg to reload what it knows about artifact overrides
        Pkg.Artifacts.load_overrides(; force = true)

        # Verify that the hash-based overrides (and clears) worked
        @test artifact_path(foo_hash) == barty_override_path
        @test endswith(artifact_path(baz_hash), bytes2hex(baz_hash.bytes))

        # Verify that the name-based override worked; extract paths from module that
        # loads overridden package artifacts.
        Pkg.activate(depot_container) do
            arty_path, barty_path = split(run_in_subprocess("using ArtifactOverrideLoading; println(arty_path); print(barty_path)"), '\n')

            @test arty_path == barty_override_path
            @test barty_path == barty_override_path
        end

        # Finally, let's test some invalid overrides:
        function test_invalid_override(overrides::Dict, msg)
            open(joinpath(depot1, "artifacts", "Overrides.toml"), "w") do io
                TOML.print(io, overrides)
            end
            @test_logs (:error, msg) match_mode = :any Pkg.Artifacts.load_overrides(; force = true)
        end

        # Mapping to a non-absolute path or SHA1 hash
        test_invalid_override(
            Dict("0"^40 => "invalid override target"),
            r"must map to an absolute path or SHA1 hash!",
        )
        test_invalid_override(
            Dict("0"^41 => "1"^40),
            r"Invalid SHA1 hash",
        )
        test_invalid_override(
            Dict("invalid UUID" => Dict("0"^40 => "1"^40)),
            r"Invalid UUID",
        )
        test_invalid_override(
            Dict("0"^40 => ["not", "a", "string", "or", "dict"]),
            # Newer Julia versions report a target that is not a string like any other invalid one
            r"failed to parse entry|must map to an absolute path or SHA1 hash!",
        )

        # reset DEPOT_PATH and force Pkg to reload what it knows about artifact overrides
        empty!(DEPOT_PATH)
        append!(DEPOT_PATH, old_depot_path)
        Base.append_bundled_depot_path!(DEPOT_PATH)
        Pkg.Artifacts.load_overrides(; force = true)
    end
end

@testset "artifacts overridden by package UUID are not installed (#2664)" begin
    for use_selector in (false, true)
        isolate() do
            mktempdir() do tmp
                overridden_hash, regular_hash = map(("overridden", "regular")) do name
                    hash = create_artifact(dir -> write(joinpath(dir, "name"), name))
                    remove_artifact(hash)
                    hash
                end
                override_path = mkdir(joinpath(tmp, "override"))
                uuid = "4a3c4d0f-5a1c-4d58-9f0c-0a2b6d1c7e55"
                overrides_toml = joinpath(DEPOT_PATH[1], "artifacts", "Overrides.toml")
                mkpath(dirname(overrides_toml))
                write(overrides_toml, "[$uuid]\noverridden = $(repr(override_path))\n")

                pkg_root = joinpath(tmp, "OverriddenArtifact")
                mkpath(joinpath(pkg_root, "src"))
                write(joinpath(pkg_root, "src", "OverriddenArtifact.jl"), "module OverriddenArtifact end\n")
                write(
                    joinpath(pkg_root, "Project.toml"),
                    "name = \"OverriddenArtifact\"\nuuid = \"$uuid\"\nversion = \"0.1.0\"\n"
                )
                # The download source does not exist, so trying to install the artifact is an error
                toml = joinpath(pkg_root, "Artifacts.toml")
                bind_artifact!(toml, "overridden", overridden_hash; download_info = [("file:///unused", "0"^64)])
                if use_selector
                    mkpath(joinpath(pkg_root, ".pkg"))
                    write(
                        joinpath(pkg_root, ".pkg", "select_artifacts.jl"),
                        "print(read(joinpath(dirname(@__DIR__), \"Artifacts.toml\"), String))\n"
                    )
                end

                try
                    Pkg.Artifacts.load_overrides(; force = true)
                    Pkg.activate(joinpath(tmp, "env"))
                    Pkg.develop(path = pkg_root)
                    @test !isdir(joinpath(DEPOT_PATH[1], "artifacts", string(overridden_hash)))
                    @test Pkg.Operations.is_instantiated(Pkg.Types.EnvCache())

                    # Other artifacts of the package are still required
                    bind_artifact!(toml, "regular", regular_hash; download_info = [("file:///unused", "0"^64)])
                    @test !Pkg.Operations.is_instantiated(Pkg.Types.EnvCache())
                finally
                    # Drop the overrides of this depot, they are loaded again when needed
                    Pkg.Artifacts.ARTIFACT_OVERRIDES[] = nothing
                end
            end
        end
    end
end

@testset "artifacts for non package project" begin
    temp_pkg_dir() do tmpdir
        artifacts_toml = joinpath(tmpdir, "Artifacts.toml")
        copy_test_fixture(joinpath(@__DIR__, "test_packages", "ArtifactInstallation", "Artifacts.toml"), artifacts_toml)
        Pkg.activate(tmpdir)
        cts_hash = artifact_hash("collapse_the_symlink", artifacts_toml)
        @test !artifact_exists(cts_hash)
        Pkg.instantiate()
        @test artifact_exists(cts_hash)
    end
end

@testset "no pkg server request when all artifacts are installed (#4580)" begin
    requests = String[]
    srv = http_server() do sock, target
        push!(requests, target)
        write(sock, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
    end
    try
        temp_pkg_dir() do tmpdir
            artifacts_toml = joinpath(tmpdir, "Artifacts.toml")
            hash = create_artifact(dir -> write(joinpath(dir, "file"), "content"))
            bind_artifact!(artifacts_toml, "local", hash)
            Pkg.activate(tmpdir)
            withenv("JULIA_PKG_SERVER" => srv.url) do
                Pkg.instantiate()
            end
            # registry requests are fine, only artifact queries are unwanted
            @test !any(startswith("/artifact"), requests)
        end
    finally
        srv.close()
    end
end

# Pkg only draws progress bars on a terminal. This stands in for one, capturing the output
# in a buffer that can be inspected; the lock is there because the progress bar is drawn
# from its own task.
struct CapturedIO <: IO
    fancy::Bool
    displaysize::Tuple{Int, Int}
    buf::IOBuffer
    lock::ReentrantLock
end
CapturedIO(; fancy::Bool, displaysize = (24, 80)) = CapturedIO(fancy, displaysize, IOBuffer(), ReentrantLock())
Base.displaysize(io::CapturedIO) = io.displaysize
Base.write(io::CapturedIO, b::UInt8) = @lock io.lock write(io.buf, b)
Base.unsafe_write(io::CapturedIO, p::Ptr{UInt8}, n::UInt) = @lock io.lock unsafe_write(io.buf, p, n)
Base.take!(io::CapturedIO) = @lock io.lock take!(io.buf)
Pkg.can_fancyprint(io::CapturedIO) = io.fancy

@testset "interrupting artifact installation" begin
    ansi_enablecursor = "\e[?25h"
    @testset "fancyprint = $fancy" for fancy in (false, true)
        srv = stalling_http_server()
        temp_pkg_dir() do project_path
            write(
                joinpath(project_path, "Artifacts.toml"), """
                [stalled]
                git-tree-sha1 = "$("0"^40)"

                    [[stalled.download]]
                    sha256 = "$("0"^64)"
                    url = "$(srv.url)/stalled.tar.gz"
                """
            )
            Pkg.activate(project_path)
            # narrower than the default width of 80 (#3996)
            io = CapturedIO(; fancy, displaysize = (24, 50))
            t = @async Pkg.instantiate(; io)
            @test timedwait(() -> isready(srv.requested) || istaskdone(t), 120) == :ok
            istaskdone(t) && wait(t) # failed before reaching the download; show why
            # `t` is now parked waiting for the download. This is what `^C` does to it.
            @test istaskstarted(t) && !istaskdone(t)
            schedule(t, InterruptException(); error = true)

            @test timedwait(() -> istaskdone(t), 60) == :ok
            err = try
                wait(t)
            catch e
                e
            end
            @test err isa TaskFailedException && err.task.result isa InterruptException
            output = String(take!(io))
            if fancy
                @test occursin("Installing artifacts", output)
                # the progress bars fit the terminal (other output, e.g. paths, may be wider)
                lines = split(replace(output, r"\e\[[0-9;?]*[A-Za-z]" => ""), r"[\r\n]")
                bar_lines = filter(l -> occursin("Installing artifacts", l), lines)
                @test !isempty(bar_lines)
                @test maximum(textwidth, bar_lines) <= 50
                # the progress bar was torn down, cursor restored, before the interrupt propagated
                @test endswith(output, ansi_enablecursor)
            end
            # and nothing keeps redrawing it over the prompt
            sleep(0.5)
            @test isempty(take!(io))
            # the transfer itself was aborted rather than left running in the background
            @test timedwait(() -> isready(srv.disconnected), 60) == :ok
            srv.close()
            # the abandoned download job winds down and cleans up after itself
            artifacts_dir = joinpath(DEPOT_PATH[1], "artifacts")
            leftovers() = isdir(artifacts_dir) ? filter(!=("CACHEDIR.TAG"), readdir(artifacts_dir)) : String[]
            @test timedwait(() -> isempty(leftovers()), 60) == :ok
        end
    end
end

@testset "installing artifacts when symlinks are copied" begin
    # copy symlinks to simulate the typical Microsoft Windows user experience where
    # developer mode is not enabled (no admin rights)
    withenv("BINARYPROVIDER_COPYDEREF" => "true", "JULIA_PKG_IGNORE_HASHES" => "true") do
        temp_pkg_dir() do tmpdir
            artifacts_toml = joinpath(tmpdir, "Artifacts.toml")
            copy_test_fixture(joinpath(@__DIR__, "test_packages", "ArtifactInstallation", "Artifacts.toml"), artifacts_toml)
            Pkg.activate(tmpdir)
            cts_real_hash = create_artifact() do dir
                local meta = Pkg.Artifacts.artifact_meta("collapse_the_symlink", artifacts_toml)
                local collapse_url = meta["download"][1]["url"]
                local collapse_hash = meta["download"][1]["sha256"]
                # Because "BINARYPROVIDER_COPYDEREF"=>"true", this will copy symlinks.
                download_verify_unpack(collapse_url, collapse_hash, dir; verbose = true, ignore_existence = true)
            end
            cts_hash = artifact_hash("collapse_the_symlink", artifacts_toml)
            @test !artifact_exists(cts_hash)
            @test artifact_exists(cts_real_hash)
            @test_logs (:error, r"Tree Hash Mismatch!") match_mode = :any Pkg.instantiate()
            @test artifact_exists(cts_hash)
            # Make sure existing artifacts don't get deleted.
            @test artifact_exists(cts_real_hash)
        end
    end
end

@testset "count_artifacts and artifact_suffix" begin
    artifacts_toml_dir = joinpath(@__DIR__, "test_packages", "ArtifactInstallation")
    bogus_platform = Platform("bogus", "linux")

    # No Artifacts.toml → nothing, no suffix
    mktempdir() do empty_dir
        @test count_artifacts(empty_dir) === nothing
        @test artifact_suffix(nothing) == ""
    end

    # Platform with no matching artifacts → (0, 0), warning suffix
    # Use a temp dir with a platform-specific-only Artifacts.toml (no platform-independent entries)
    # so that the bogus platform genuinely matches nothing.
    mktempdir() do platform_specific_dir
        write(
            joinpath(platform_specific_dir, "Artifacts.toml"), """
            [[HelloWorldC]]
            arch = "x86_64"
            os = "linux"
            git-tree-sha1 = "0000000000000000000000000000000000000000"

                [[HelloWorldC.download]]
                sha256 = "0000000000000000000000000000000000000000000000000000000000000000"
                url = "https://example.com/HelloWorldC.tar.gz"
            """
        )
        result = count_artifacts(platform_specific_dir; platform = bogus_platform)
        @test result === (0, 0)
        @test artifact_suffix(result) == " (no artifacts on this platform)"
    end

    # HostPlatform → at least one eager match (HelloWorldC) and one lazy (socrates)
    host_result = count_artifacts(artifacts_toml_dir; platform = HostPlatform())
    @test host_result !== nothing
    n_eager, n_lazy = host_result
    @test n_eager >= 1
    @test n_lazy >= 1   # socrates is lazy = true
    @test artifact_suffix(host_result) == ""
end


if Sys.iswindows()
    @testset "filemode(dir) non-executable on windows" begin
        mktempdir() do dir
            touch(joinpath(dir, "foo"))
            @test !isempty(readdir(dir))
            # This technically should be true, the fact that it's not is
            # a wrinkle of libuv, it would be nice to fix it and so if we
            # do, this test will let us know.
            @test filemode(dir) & 0o001 == 0
        end
    end
end
end # module
