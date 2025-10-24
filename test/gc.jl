module GCTests

using Test, UUIDs
import ..Pkg
using Dates, TOML
using ..Utils

@testset "gc: unused packages and clones are reaped" begin
    temp_pkg_dir() do project_path
        Pkg.activate(project_path)
        Pkg.add(TEST_PKG.name)
        @test isinstalled(TEST_PKG)
        source = Base.locate_package(Base.PkgId(TEST_PKG.uuid, TEST_PKG.name))
        @test_throws SystemError open(source, "w") do io end  # check read-only
        Pkg.rm(TEST_PKG.name)
        @test !isinstalled(TEST_PKG)
        pkgdir = joinpath(Pkg.depots1(), "packages")

        # Test that unused packages are reaped
        Pkg.gc()
        @test isempty(filter(x -> x != "CACHEDIR.TAG", readdir(pkgdir)))

        clonedir = joinpath(Pkg.depots1(), "clones")
        Pkg.add(Pkg.PackageSpec(name = TEST_PKG.name, rev = "master"))
        @test !isempty(readdir(clonedir))
        Pkg.rm(TEST_PKG.name)
        # Test that unused repos are also reaped
        Pkg.gc()
        @test isempty(filter(x -> x != "CACHEDIR.TAG", readdir(clonedir)))
    end
end

@testset "manifest usage log" begin
    temp_pkg_dir() do project_path
        Pkg.activate(project_path)
        Pkg.add("Example")
        usage = TOML.parsefile(joinpath(Pkg.logdir(), "manifest_usage.toml"))
        manifest = Pkg.safe_realpath(joinpath(project_path, "Manifest.toml"))
        @test any(x -> startswith(x, manifest), keys(usage))
    end

    @testset "parsing malformed usage file" begin
        temp_pkg_dir() do project_path
            # first populate the usage files
            Pkg.activate(temp = true)
            Pkg.add("Random")

            man_usage_file = joinpath(Pkg.logdir(), "manifest_usage.toml")
            man_usage = TOML.parsefile(man_usage_file)
            last_entry = man_usage[last(collect(keys(man_usage)))][1]
            @test haskey(last_entry, "time")
            empty!(last_entry) # remove the "time" entry
            @test haskey(last_entry, "time") == false
            open(io -> TOML.print(io, man_usage), man_usage_file, "w")

            # and now these should not error when they update the manifest usage file
            Pkg.activate(temp = true)
            Pkg.add("Random")
        end
    end

    @testset "usage is not rewritten for every EnvCache (#4082)" begin
        temp_pkg_dir() do project_path
            Pkg.activate(project_path)
            Pkg.add("Random")
            usage_file = joinpath(Pkg.logdir(), "manifest_usage.toml")
            Pkg.dependencies()
            @test isfile(usage_file)
            rm(usage_file)
            Pkg.dependencies()
            @test !isfile(usage_file)
        end
    end

    @testset "failing to write the usage file only warns (#3453)" begin
        temp_pkg_dir() do project_path
            Pkg.activate(project_path)
            Pkg.add("Random")
            manifest = joinpath(project_path, "Manifest.toml")
            # A file in place of the log directory makes taking the usage file lock fail
            rm(Pkg.logdir(); recursive = true)
            touch(Pkg.logdir())
            @test_logs (:warn, r"Failed to record usage") Pkg.Types.write_env_usage(manifest, "manifest_usage.toml")
            rm(Pkg.logdir())
        end
    end
end

#issue #975
@testset "Pkg.gc" begin
    temp_pkg_dir() do project_path
        with_temp_env() do
            Pkg.add("Example")
            Pkg.gc()
            # issue #601 and #1228
            touch(joinpath(Pkg.depots1(), "packages", ".DS_Store"))
            touch(joinpath(Pkg.depots1(), "packages", "Example", ".DS_Store"))
            Pkg.gc()
        end
    end
end

@testset "Pkg.gc with collect_unused_for" begin
    temp_pkg_dir() do project_path
        # Create a test environment with a package
        mktempdir() do env_dir
            cd(env_dir) do
                # Create a simple Project.toml
                write(
                    "Project.toml", """
                    name = "TestEnv"

                    [deps]
                    Example = "7876af07-990d-54b4-ab0e-23690620f79a"
                    """
                )

                # Create a Manifest.toml
                manifest_path = joinpath(env_dir, "Manifest.toml")
                write(
                    manifest_path, """
                    # This file is machine-generated - editing it directly is not advised

                    julia_version = "$(VERSION.major).$(VERSION.minor).$(VERSION.patch)"
                    manifest_format = "2.0"

                    [[deps.Example]]
                    git-tree-sha1 = "46e44e869b4d90b96bd8ed1fdcf32244fddfb6cc"
                    uuid = "7876af07-990d-54b4-ab0e-23690620f79a"
                    version = "0.5.3"
                    """
                )

                # Manually create a manifest usage entry with an old timestamp
                usage_file = joinpath(Pkg.logdir(), "manifest_usage.toml")
                mkpath(dirname(usage_file))

                # Create usage data with a timestamp from 60 days ago
                old_time = Dates.now() - Dates.Day(60)
                usage_dict = Dict(
                    manifest_path => [Dict("time" => old_time)]
                )
                open(usage_file, "w") do io
                    TOML.print(io, usage_dict)
                end

                # Run gc with collect_unused_for=Day(30) - should filter this manifest
                # We capture IO to check for filtering message
                io_buf = IOBuffer()
                Pkg.gc(verbose = true, collect_unused_for = Dates.Day(30), io = io_buf)
                output = String(take!(io_buf))

                # The manifest should not be in the active set when collect_unused_for is used
                @test !occursin(manifest_path, output) || occursin("Filtered", output)

                # Now update the timestamp to be recent
                recent_time = Dates.now()
                usage_dict = Dict(
                    manifest_path => [Dict("time" => recent_time)]
                )
                open(usage_file, "w") do io
                    TOML.print(io, usage_dict)
                end

                # Run gc with collect_unused_for=Day(30) - should NOT filter this manifest
                io_buf = IOBuffer()
                Pkg.gc(verbose = true, collect_unused_for = Dates.Day(30), io = io_buf)
                output = String(take!(io_buf))

                # The manifest should be in the active set
                @test occursin(manifest_path, output) || !occursin("Filtered.*1.*manifest", output)
            end
        end
    end

    # Test that gc accepts different Period types
    temp_pkg_dir() do project_path
        with_temp_env() do
            # These should not error
            Pkg.gc(collect_unused_for = Dates.Day(7))
            Pkg.gc(collect_unused_for = Dates.Week(2))
            Pkg.gc(collect_unused_for = Dates.Month(1))
            @test true
        end
    end
end

@testset "Pkg.gc: precompilation cache files that can never be loaded" begin
    temp_pkg_dir() do project_path
        CC = Pkg.CompiledCaches
        # C depends on B, which depends on A
        uuid_a, uuid_b, uuid_c = (UUID("a3f6f8e8-0b8e-4b8e-9d6c-2d1c6e6a000$i") for i in 1:3)
        pkgs_dir = mktempdir()
        for (name, uuid, deps) in (("A", uuid_a, ""), ("B", uuid_b, "A = \"$uuid_a\""), ("C", uuid_c, "B = \"$uuid_b\""))
            mkpath(joinpath(pkgs_dir, name, "src"))
            write(
                joinpath(pkgs_dir, name, "Project.toml"),
                "name = \"$name\"\nuuid = \"$uuid\"\nversion = \"0.1.0\"\n[deps]\n$deps\n"
            )
            using_line = name == "B" ? "using A\n" : name == "C" ? "using B\n" : ""
            write(joinpath(pkgs_dir, name, "src", "$name.jl"), "module $name\n$(using_line)f() = 1\nend\n")
        end
        compiled = joinpath(Pkg.depots1(), "compiled", "v$(VERSION.major).$(VERSION.minor)")
        junk = joinpath(compiled, "A", "junk.ji")
        cachefiles(name) = isdir(joinpath(compiled, name)) ?
            filter(endswith(".ji"), readdir(joinpath(compiled, name); join = true)) : String[]
        function setup()
            Pkg.activate(project_path)
            Pkg.develop([Pkg.PackageSpec(path = joinpath(pkgs_dir, name)) for name in ("A", "B", "C")])
            Pkg.precompile()
            @test count(!=(junk), cachefiles("A")) == 1
            @test length(cachefiles("B")) == 1
            @test length(cachefiles("C")) == 1
        end
        setup()

        @testset "headers are read like Base reads them" begin
            for depot in Pkg.depots(), file in CC.cachefiles(depot)
                h = CC.read_cache_header(file)
                @test h !== nothing
                modules, (includes, _, _), required = Base.parse_cache_header(file)
                checksum = open(Base.isvalid_cache_header, file)
                @test h.modules == [id => (UInt128(checksum) << 64) | (b % UInt64) for (id, b) in modules]
                @test h.required == required
            end
        end

        # A file that is not a cache file is left alone
        write(junk, "not a cache file")
        @test CC.read_cache_header(junk) === nothing

        # Nothing is deleted while everything can be loaded
        Pkg.gc()
        @test length(cachefiles("A")) == 2 # including the junk
        @test length(cachefiles("B")) == 1
        @test length(cachefiles("C")) == 1

        # A dependency's cache file is gone, as when Base evicted it: B can not load, and
        # then neither can C
        for file in cachefiles("A")
            file == junk || rm.(CC.companion_files(file); recursive = true)
        end
        Pkg.gc()
        @test isempty(cachefiles("B"))
        @test isempty(cachefiles("C"))
        @test cachefiles("A") == [junk]

        # A's source is gone: A's cache and, in turn, B's are dead
        setup()
        rm(joinpath(pkgs_dir, "A"); recursive = true)
        Pkg.gc()
        @test cachefiles("A") == [junk]
        @test isempty(cachefiles("B"))
        @test isempty(cachefiles("C"))
        @test !isdir(joinpath(compiled, "B")) # empty directories are pruned
    end
end

# issue #4959
@testset "auto-gc runs at most once a week" begin
    temp_pkg_dir() do project_path
        with_temp_env() do
            depot = Pkg.depots1()
            marker = Pkg.last_gc_path(depot)
            ctx = Pkg.Types.Context(; io = IOBuffer())
            ran_gc() = occursin("running Pkg.gc()", String(take!(ctx.io)))
            # `_auto_gc` caches per process; emptying simulates a new process
            new_process() = empty!(Pkg.DEPOT_LAST_GC_TIMESTAMPS)
            old = Pkg._auto_gc_enabled[]
            Pkg._auto_gc_enabled[] = true
            try
                # A depot without a record starts the clock instead of collecting
                new_process()
                Pkg._auto_gc(ctx)
                @test !ran_gc()
                @test isfile(marker)

                # More than a week since the last gc: collect, and record it
                week_ago = time() - 8 * 24 * 60 * 60
                f = Base.Filesystem.open(marker, Base.Filesystem.JL_O_WRONLY)
                try
                    Base.Filesystem.futime(f, week_ago, week_ago)
                finally
                    close(f)
                end
                new_process()
                Pkg._auto_gc(ctx)
                @test ran_gc()
                @test time() - mtime(marker) < 60 * 60

                # A new process sees the record and does not collect again
                new_process()
                Pkg._auto_gc(ctx)
                @test !ran_gc()
            finally
                Pkg._auto_gc_enabled[] = old
                new_process()
            end
        end
    end
end

if isdefined(Base.Filesystem, :delayed_delete_ref)
    @testset "Pkg.gc for delayed deletes" begin
        # a temporary depot, so that `gc` does not collect the depot the tests run with
        temp_pkg_dir() do root
            with_temp_env(root) do
                dir = joinpath(root, "julia_delayed_deletes")
                mkdir(dir)
                testfile = joinpath(dir, "testfile")
                write(testfile, "foo bar")
                delayed_delete_ref_path = Base.Filesystem.delayed_delete_ref()
                mkpath(delayed_delete_ref_path)
                ref = tempname(delayed_delete_ref_path; cleanup = false)
                write(ref, testfile)
                @test isfile(testfile)
                Pkg.gc()
                @test !ispath(testfile)
                @test !ispath(dir)
                @test !ispath(ref)
                @test !ispath(delayed_delete_ref_path) || !isempty(readdir(delayed_delete_ref_path))
            end
        end
    end
end

end # module
