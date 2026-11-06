module PkgMisc
using ..Pkg
using Test
using Pkg.Types: PkgError
using UUIDs

@testset "inference" begin
    f1() = Pkg.Types.STDLIBS_BY_VERSION
    @inferred f1()
    f2() = Pkg.Types.UNREGISTERED_STDLIBS
    @inferred f2()
end

@testset "hashing" begin
    @test hash(Pkg.Types.Project()) == hash(Pkg.Types.Project())
    @test hash(Pkg.Types.VersionBound()) == hash(Pkg.Types.VersionBound())
    @test hash(Pkg.Resolve.Fixed(VersionNumber(0, 1, 0))) == hash(Pkg.Resolve.Fixed(VersionNumber(0, 1, 0)))

    hash(Pkg.Types.VersionSpec()) # hash isn't stable
    hash(Pkg.Types.PackageEntry()) # hash isn't stable because the internal `repo` field is a mutable struct
end

@testset "safe_realpath" begin
    realpath(Sys.BINDIR) == Pkg.safe_realpath(Sys.BINDIR)
    # issue #3085
    for p in ("", "some-non-existing-path", "some-non-existing-drive:")
        @test p == Pkg.safe_realpath(p)
    end
    # issue #4919: a path under a directory that cannot be traversed must not throw
    if !Sys.iswindows() && !(Sys.isunix() && ccall(:geteuid, Cuint, ()) == 0)
        mktempdir() do dir
            denied = joinpath(dir, "denied")
            mkdir(denied)
            chmod(denied, 0o000)
            try
                p = joinpath(denied, "Dep.jl")
                @test Pkg.safe_realpath(p) == joinpath(realpath(denied), "Dep.jl")
            finally
                chmod(denied, 0o755)
            end
        end
    end
end

@testset "normalize_path_for_toml" begin
    # Test that relative paths with backslashes are normalized to forward slashes on Windows
    # and left unchanged on other platforms
    if Sys.iswindows()
        @test Pkg.normalize_path_for_toml("foo\\bar\\baz") == "foo/bar/baz"
        @test Pkg.normalize_path_for_toml("..\\parent\\dir") == "../parent/dir"
        @test Pkg.normalize_path_for_toml(".\\current") == "./current"
        # Absolute paths should not be normalized (they're platform-specific)
        @test Pkg.normalize_path_for_toml("C:\\absolute\\path") == "C:\\absolute\\path"
        @test Pkg.normalize_path_for_toml("\\\\network\\share") == "\\\\network\\share"
    else
        # On Unix-like systems, paths should be unchanged
        @test Pkg.normalize_path_for_toml("foo/bar/baz") == "foo/bar/baz"
        @test Pkg.normalize_path_for_toml("../parent/dir") == "../parent/dir"
        @test Pkg.normalize_path_for_toml("./current") == "./current"
        @test Pkg.normalize_path_for_toml("/absolute/path") == "/absolute/path"
    end
end

@test eltype([PackageSpec(a) for a in []]) == PackageSpec

@testset "PackageSpec version default" begin
    # Test that PackageSpec without explicit version gets set to VersionSpec("*")
    # This behavior is relied upon by BinaryBuilderBase.jl for dependency filtering
    # See: https://github.com/JuliaPackaging/BinaryBuilderBase.jl/blob/master/src/Prefix.jl
    ps = PackageSpec(name = "Example")
    @test ps.version == Pkg.Types.VersionSpec("*")

    # Test with UUID as well
    ps_uuid = PackageSpec(name = "Example", uuid = Base.UUID("7876af07-990d-54b4-ab0e-23690620f79a"))
    @test ps_uuid.version == Pkg.Types.VersionSpec("*")

    # Test that explicitly set version is preserved
    ps_versioned = PackageSpec(name = "Example", version = v"1.0.0")
    @test ps_versioned.version == v"1.0.0"

    # Test that explicitly set versionspec (string format) is preserved
    ps_versioned = PackageSpec(name = "Example", version = "1.0.0")
    @test ps_versioned.version == "1.0.0"
end

@testset "semver notation" begin
    @test Pkg.Types.semver_spec("^1.2.3") == Pkg.Types.VersionSpec("1.2.3-1")
    @test Pkg.Types.semver_spec("^1.2") == Pkg.Types.VersionSpec("1.2.0-1")
    @test Pkg.Types.semver_spec("^1") == Pkg.Types.VersionSpec("1.0.0-1")
    @test Pkg.Types.semver_spec("^0.2.3") == Pkg.Types.VersionSpec("0.2.3-0.2")
    @test Pkg.Types.semver_spec("^0.0.3") == Pkg.Types.VersionSpec("0.0.3-0.0.3")
    @test Pkg.Types.semver_spec("^0.0") == Pkg.Types.VersionSpec("0.0.0-0.0")
    @test Pkg.Types.semver_spec("^0") == Pkg.Types.VersionSpec("0.0.0-0")
    @test Pkg.Types.semver_spec("~1.2.3") == Pkg.Types.VersionSpec("1.2.3-1.2")
    @test Pkg.Types.semver_spec("~1.2") == Pkg.Types.VersionSpec("1.2.0-1.2")
    @test Pkg.Types.semver_spec("~1") == Pkg.Types.VersionSpec("1.0.0-1")
    @test Pkg.Types.semver_spec("1.2.3") == Pkg.Types.semver_spec("^1.2.3")
    @test Pkg.Types.semver_spec("1.2") == Pkg.Types.semver_spec("^1.2")
    @test Pkg.Types.semver_spec("1") == Pkg.Types.semver_spec("^1")
    @test Pkg.Types.semver_spec("0.0.3") == Pkg.Types.semver_spec("^0.0.3")
    @test Pkg.Types.semver_spec("0") == Pkg.Types.semver_spec("^0")

    @test Pkg.Types.semver_spec("0.0.3, 1.2") == Pkg.Types.VersionSpec(["0.0.3-0.0.3", "1.2.0-1"])
    @test Pkg.Types.semver_spec("~1.2.3, ~v1") == Pkg.Types.VersionSpec(["1.2.3-1.2", "1.0.0-1"])

    @test   v"1.5.2" in Pkg.Types.semver_spec("1.2.3")
    @test   v"1.2.3" in Pkg.Types.semver_spec("1.2.3")
    @test !(v"2.0.0" in Pkg.Types.semver_spec("1.2.3"))
    @test !(v"1.2.2" in Pkg.Types.semver_spec("1.2.3"))
    @test   v"1.2.99" in Pkg.Types.semver_spec("~1.2.3")
    @test   v"1.2.3" in Pkg.Types.semver_spec("~1.2.3")
    @test !(v"1.3" in Pkg.Types.semver_spec("~1.2.3"))
    @test  v"1.2.0" in Pkg.Types.semver_spec("1.2")
    @test  v"1.9.9" in Pkg.Types.semver_spec("1.2")
    @test !(v"2.0.0" in Pkg.Types.semver_spec("1.2"))
    @test !(v"1.1.9" in Pkg.Types.semver_spec("1.2"))
    @test   v"0.2.3" in Pkg.Types.semver_spec("0.2.3")
    @test !(v"0.3.0" in Pkg.Types.semver_spec("0.2.3"))
    @test !(v"0.2.2" in Pkg.Types.semver_spec("0.2.3"))
    @test   v"0.0.0" in Pkg.Types.semver_spec("0")
    @test  v"0.99.0" in Pkg.Types.semver_spec("0")
    @test !(v"1.0.0" in Pkg.Types.semver_spec("0"))
    @test  v"0.0.0" in Pkg.Types.semver_spec("0.0")
    @test  v"0.0.99" in Pkg.Types.semver_spec("0.0")
    @test !(v"0.1.0" in Pkg.Types.semver_spec("0.0"))

    @test Pkg.Types.semver_spec("<1.2.3") == Pkg.Types.VersionSpec("0.0.0 - 1.2.2")
    @test Pkg.Types.semver_spec("<1.2") == Pkg.Types.VersionSpec("0.0.0 - 1.1")
    @test Pkg.Types.semver_spec("<1") == Pkg.Types.VersionSpec("0.0.0 - 0")
    @test Pkg.Types.semver_spec("<2") == Pkg.Types.VersionSpec("0.0.0 - 1")
    @test Pkg.Types.semver_spec("<0.2.3") == Pkg.Types.VersionSpec("0.0.0 - 0.2.2")
    @test Pkg.Types.semver_spec("<2.0.3") == Pkg.Types.VersionSpec("0.0.0 - 2.0.2")
    @test   v"0.2.3" in Pkg.Types.semver_spec("<0.2.4")
    @test !(v"0.2.4" in Pkg.Types.semver_spec("<0.2.4"))

    @test Pkg.Types.semver_spec("=1.2.3") == Pkg.Types.VersionSpec("1.2.3")
    @test Pkg.Types.semver_spec("=1.2") == Pkg.Types.VersionSpec("1.2.0")
    @test Pkg.Types.semver_spec("  =1") == Pkg.Types.VersionSpec("1.0.0")
    @test   v"1.2.3" in Pkg.Types.semver_spec("=1.2.3")
    @test !(v"1.2.4" in Pkg.Types.semver_spec("=1.2.3"))
    @test !(v"1.2.2" in Pkg.Types.semver_spec("=1.2.3"))

    @test Pkg.Types.semver_spec("≥1.3.0") == Pkg.Types.semver_spec(">=1.3.0")

    @test Pkg.Types.semver_spec(">=   1.2.3") == Pkg.Types.VersionSpec("1.2.3-*")
    @test Pkg.Types.semver_spec(">=1.2  ") == Pkg.Types.VersionSpec("1.2.0-*")
    @test Pkg.Types.semver_spec("  >=  1") == Pkg.Types.VersionSpec("1.0.0-*")
    @test   v"1.0.0" in Pkg.Types.semver_spec(">=1")
    @test   v"0.0.1" in Pkg.Types.semver_spec(">=0")
    @test   v"1.2.3" in Pkg.Types.semver_spec(">=1.2.3")
    @test !(v"1.2.2" in Pkg.Types.semver_spec(">=1.2.3"))

    @test_throws ErrorException Pkg.Types.semver_spec("0.1.0-0.2.2")
    @test Pkg.Types.semver_spec("0.1.0 - 0.2.2") == Pkg.Types.VersionSpec("0.1.0 - 0.2.2")
    @test Pkg.Types.semver_spec("1.2.3 - 4.5.6") == Pkg.Types.semver_spec("1.2.3  - 4.5.6") == Pkg.Types.semver_spec("1.2.3 -  4.5.6") == Pkg.Types.semver_spec("1.2.3  -  4.5.6")
    @test Pkg.Types.semver_spec("0.0.1 - 0.0.2") == Pkg.Types.VersionSpec("0.0.1 - 0.0.2")
    @test Pkg.Types.semver_spec("0.0.1 - 0.1.0") == Pkg.Types.VersionSpec("0.0.1 - 0.1.0")
    @test Pkg.Types.semver_spec("0.0.1 - 0.1") == Pkg.Types.VersionSpec("0.0.1 - 0.1")
    @test Pkg.Types.semver_spec("0.0.1 - 1") == Pkg.Types.VersionSpec("0.0.1 - 1")
    @test Pkg.Types.semver_spec("0.1 - 0.2") == Pkg.Types.VersionSpec("0.1 - 0.2")
    @test Pkg.Types.semver_spec("0.1.0 - 0.2") == Pkg.Types.VersionSpec("0.1.0 - 0.2")
    @test Pkg.Types.semver_spec("0.1 - 0.2.0") == Pkg.Types.VersionSpec("0.1 - 0.2.0")
    @test Pkg.Types.semver_spec("0.1.0 - 0.2.0") == Pkg.Types.VersionSpec("0.1.0 - 0.2.0")
    @test Pkg.Types.semver_spec("0.1.1 - 0.2") == Pkg.Types.VersionSpec("0.1.1 - 0.2")
    @test Pkg.Types.semver_spec("0.1 - 0.2.1") == Pkg.Types.VersionSpec("0.1 - 0.2.1")
    @test Pkg.Types.semver_spec("0.1.1 - 0.2.1") == Pkg.Types.VersionSpec("0.1.1 - 0.2.1")
    @test Pkg.Types.semver_spec("1 - 2") == Pkg.Types.VersionSpec("1 - 2")
    @test Pkg.Types.semver_spec("1.0 - 2") == Pkg.Types.VersionSpec("1.0 - 2")
    @test Pkg.Types.semver_spec("1 - 2.0") == Pkg.Types.VersionSpec("1 - 2.0")
    @test Pkg.Types.semver_spec("1.0 - 2.0") == Pkg.Types.VersionSpec("1.0 - 2.0")
    @test Pkg.Types.semver_spec("1.0.0 - 2.0") == Pkg.Types.VersionSpec("1.0.0 - 2.0")
    @test Pkg.Types.semver_spec("1.0 - 2.0.0") == Pkg.Types.VersionSpec("1.0 - 2.0.0")
    @test Pkg.Types.semver_spec("1.0.0 - 2.0.0") == Pkg.Types.VersionSpec("1.0.0 - 2.0.0")
    @test Pkg.Types.semver_spec("1.0.1 - 2") == Pkg.Types.VersionSpec("1.0.1 - 2")
    @test Pkg.Types.semver_spec("1.0.1 - 2.0") == Pkg.Types.VersionSpec("1.0.1 - 2.0")
    @test Pkg.Types.semver_spec("1.0.1 - 2.0.0") == Pkg.Types.VersionSpec("1.0.1 - 2.0.0")
    @test Pkg.Types.semver_spec("1.0.1 - 2.0.1") == Pkg.Types.VersionSpec("1.0.1 - 2.0.1")
    @test Pkg.Types.semver_spec("1.0.1 - 2.1.0") == Pkg.Types.VersionSpec("1.0.1 - 2.1.0")
    @test Pkg.Types.semver_spec("1.0.1 - 2.1.1") == Pkg.Types.VersionSpec("1.0.1 - 2.1.1")
    @test Pkg.Types.semver_spec("1.1 - 2") == Pkg.Types.VersionSpec("1.1 - 2")
    @test Pkg.Types.semver_spec("1.1 - 2.0") == Pkg.Types.VersionSpec("1.1 - 2.0")
    @test Pkg.Types.semver_spec("1.1 - 2.0.0") == Pkg.Types.VersionSpec("1.1 - 2.0.0")
    @test Pkg.Types.semver_spec("1.1 - 2.0.1") == Pkg.Types.VersionSpec("1.1 - 2.0.1")
    @test Pkg.Types.semver_spec("1.1 - 2.1.0") == Pkg.Types.VersionSpec("1.1 - 2.1.0")
    @test Pkg.Types.semver_spec("1.1 - 2.1.1") == Pkg.Types.VersionSpec("1.1 - 2.1.1")
    @test Pkg.Types.semver_spec("1.1.0 - 2") == Pkg.Types.VersionSpec("1.1.0 - 2")
    @test Pkg.Types.semver_spec("1.1.0 - 2.0") == Pkg.Types.VersionSpec("1.1.0 - 2.0")
    @test Pkg.Types.semver_spec("1.1.0 - 2.0.0") == Pkg.Types.VersionSpec("1.1.0 - 2.0.0")
    @test Pkg.Types.semver_spec("1.1.0 - 2.0.1") == Pkg.Types.VersionSpec("1.1.0 - 2.0.1")
    @test Pkg.Types.semver_spec("1.1.0 - 2.1.0") == Pkg.Types.VersionSpec("1.1.0 - 2.1.0")
    @test Pkg.Types.semver_spec("1.1.0 - 2.1.1") == Pkg.Types.VersionSpec("1.1.0 - 2.1.1")
    @test Pkg.Types.semver_spec("1.1.1 - 2") == Pkg.Types.VersionSpec("1.1.1 - 2")
    @test Pkg.Types.semver_spec("1.1.1 - 2.0") == Pkg.Types.VersionSpec("1.1.1 - 2.0")
    @test Pkg.Types.semver_spec("1.1.1 - 2.0.0") == Pkg.Types.VersionSpec("1.1.1 - 2.0.0")
    @test Pkg.Types.semver_spec("1.1.1 - 2.0.1") == Pkg.Types.VersionSpec("1.1.1 - 2.0.1")
    @test Pkg.Types.semver_spec("1.1.1 - 2.1.0") == Pkg.Types.VersionSpec("1.1.1 - 2.1.0")
    @test Pkg.Types.semver_spec("1.1.1 - 2.1.1") == Pkg.Types.VersionSpec("1.1.1 - 2.1.1")

    @test Pkg.Types.semver_spec("0.1.0 - 0.2.2, 1.2") == Pkg.Types.VersionSpec(["0.1.0 - 0.2.2", "1.2.0-1"])
    @test Pkg.Types.semver_spec("0.1.0 - 0.2.2, >=1.2") == Pkg.Types.VersionSpec(["0.1.0 - 0.2.2", "1.2.0-*"])
    @test !(v"0.3" in Pkg.Types.semver_spec("0.1 - 0.2"))
    @test v"0.2.99" in Pkg.Types.semver_spec("0.1 - 0.2")
    @test v"0.3" in Pkg.Types.semver_spec("0.1 - 0")
    @test Pkg.Types.semver_spec(string(Pkg.Types.VersionSpec("1-2"))) == Pkg.Types.VersionSpec("1-2")

    @test_throws ErrorException Pkg.Types.semver_spec("^^0.2.3")
    @test_throws ErrorException Pkg.Types.semver_spec("^^0.2.3.4")
    @test_throws ErrorException Pkg.Types.semver_spec("0.0.0")
    @test_throws ErrorException Pkg.Types.semver_spec("0.7 1.0")

    @test Pkg.Types.isjoinable(Pkg.Pkg.Types.VersionBound((1, 5)), Pkg.Pkg.Types.VersionBound((1, 6)))
    @test !(Pkg.Types.isjoinable(Pkg.Pkg.Types.VersionBound((1, 5)), Pkg.Pkg.Types.VersionBound((1, 6, 0))))
end
# TODO: Should rewrite these tests not to rely on internals like field names
@testset "union, isjoinable" begin
    @test sprint(print, Pkg.Types.VersionRange("0-0.3.2")) == "0 - 0.3.2"
    # test missing paths on union! and isjoinable
    # there's no == for VersionBound or VersionRange
    unified_vr = union!([Pkg.Types.VersionRange("1.5-2.8"), Pkg.Types.VersionRange("2.5-3")])[1]
    @test unified_vr.lower.t == (UInt32(1), UInt32(5), UInt32(0))
    @test unified_vr.upper.t == (UInt32(3), UInt32(0), UInt32(0))
    unified_vr = union!([Pkg.Types.VersionRange("2.5-3"), Pkg.Types.VersionRange("1.5-2.8")])[1]
    @test unified_vr.lower.t == (UInt32(1), UInt32(5), UInt32(0))
    @test unified_vr.upper.t == (UInt32(3), UInt32(0), UInt32(0))
    unified_vr = union!([Pkg.Types.VersionRange("1.5-2.2"), Pkg.Types.VersionRange("2.5-3")])[1]
    @test unified_vr.lower.t == (UInt32(1), UInt32(5), UInt32(0))
    @test unified_vr.upper.t == (UInt32(2), UInt32(2), UInt32(0))
    unified_vr = union!([Pkg.Types.VersionRange("1.5-2.2"), Pkg.Types.VersionRange("2.5-3")])[2]
    @test unified_vr.lower.t == (UInt32(2), UInt32(5), UInt32(0))
    @test unified_vr.upper.t == (UInt32(3), UInt32(0), UInt32(0))
    unified_vb = Pkg.Types.VersionBound(union!([v"1.5", v"1.6"])[1])
    @test unified_vb.t == (UInt32(1), UInt32(5), UInt32(0))
    unified_vb = Pkg.Types.VersionBound(union!([v"1.5", v"1.6"])[2])
    @test unified_vb.t == (UInt32(1), UInt32(6), UInt32(0))
    unified_vb = Pkg.Types.VersionBound(union!([v"1.5", v"1.5"])[1])
    @test unified_vb.t == (UInt32(1), UInt32(5), UInt32(0))
end

@testset "printing of stdlib paths, issue #605" begin
    path = Pkg.Types.stdlib_path("Test")
    @test Pkg.pathrepr(path) == "`@stdlib/Test`"
end

@testset "printing of relative paths" begin
    # a path relative to a project is not taken to be relative to the working directory
    mktempdir() do home
        withenv("HOME" => home, "USERPROFILE" => home) do
            cd(mkpath(joinpath(home, "a", "b"))) do
                path = joinpath("..", "..", "Dep")
                @test Pkg.pathrepr(path) == "`$path`"
                Sys.iswindows() || @test Pkg.pathrepr(joinpath(home, "Dep")) == "`~/Dep`"
            end
        end
    end
end

@testset "stdlib_resolve!" begin
    a = Pkg.Types.PackageSpec(name = "Markdown")
    b = Pkg.Types.PackageSpec(uuid = UUID("9abbd945-dff8-562f-b5e8-e1ebf5ef1b79"))
    Pkg.Types.stdlib_resolve!([a, b])
    @test a.uuid == UUID("d6f4376e-aef5-505a-96c1-9c027394607a")
    @test b.name == "Profile"

    x = Pkg.Types.PackageSpec(name = "Markdown", uuid = UUID("d6f4376e-aef5-505a-96c1-9c027394607a"))
    Pkg.Types.stdlib_resolve!([x])
    @test x.name == "Markdown"
    @test x.uuid == UUID("d6f4376e-aef5-505a-96c1-9c027394607a")
end

@testset "PkgError printing" begin
    err = Pkg.Types.PkgError("foobar")
    @test occursin("Pkg.Types.PkgError(\"foobar\")", sprint(show, err))
    @test sprint(showerror, err) == "foobar"
end

@testset "range_compressed_versionspec" begin
    pool = [v"1.0.0", v"1.1.0", v"1.2.0", v"1.2.1", v"2.0.0", v"2.0.1", v"3.0.0", v"3.1.0"]
    @test (
        Pkg.Resolve.range_compressed_versionspec(pool)
            == Pkg.Resolve.range_compressed_versionspec(pool, pool)
            == Pkg.Types.VersionSpec("1.0.0-3.1.0")
    )

    @test isequal(
        Pkg.Resolve.range_compressed_versionspec(pool, [v"1.2.0", v"1.2.1", v"2.0.0", v"2.0.1", v"3.0.0"]),
        Pkg.Types.VersionSpec("1.2.0-3.0.0")
    )

    @test isequal(  # subset has 1.x and 3.x, but not 2.x
        Pkg.Resolve.range_compressed_versionspec(
            pool, [v"1.0.0", v"1.1.0", v"1.2.0", v"1.2.1", v"3.0.0", v"3.1.0"]
        ),
        Pkg.Types.VersionSpec([Pkg.Types.VersionRange(v"1.0.0", v"1.2.1"), Pkg.Types.VersionRange(v"3.0.0", v"3.1.0")])
    )

    @test Pkg.Resolve.range_compressed_versionspec(pool, [v"1.1.0"]) == Pkg.Types.VersionSpec("1.1.0")
end

@testset "versionspec with v" begin
    v = Pkg.Types.VersionSpec("v1.2.3")
    @test !(v"1.2.2" in v)
    @test   v"1.2.3" in v
    @test !(v"1.2.4" in v)
end

@testset "atomic_toml_write" begin
    mktempdir() do dir
        path = joinpath(dir, "Foo.toml")
        Pkg.atomic_toml_write(path, Dict("a" => "b"))
        @test Pkg.TOML.parsefile(path) == Dict("a" => "b")
        # no temporary files or directories are left behind
        @test readdir(dir) == ["Foo.toml"]

        # files are written with the default permissions of the process, not with
        # `mktemp`'s 0o600, since e.g. registry files may need to be readable by others
        reference = joinpath(dir, "reference")
        close(open(reference, "w"))
        @test filemode(path) & 0o777 == filemode(reference) & 0o777

        private_path = joinpath(dir, "Private.toml")
        Pkg.atomic_toml_write(private_path, Dict("a" => "b"), private = true)
        # Windows has no real file modes, `chmod` there only toggles the read-only bit
        if !Sys.iswindows()
            @test filemode(private_path) & 0o777 == 0o600

            # the permissions of an existing file are preserved
            chmod(path, 0o664)
            Pkg.atomic_toml_write(path, Dict("a" => "c"))
            @test filemode(path) & 0o777 == 0o664
            @test Pkg.TOML.parsefile(path) == Dict("a" => "c")
        end
    end
end

@testset "is_local_repo" begin
    is_local_repo = Pkg.GitTools.is_local_repo

    @test is_local_repo(@__DIR__)
    @test is_local_repo("file:///tmp/some/repo")

    @test !is_local_repo("https://github.com/JuliaLang/Pkg.jl")
    @test !is_local_repo("git@github.com:JuliaLang/Pkg.jl.git")

    # Longer than PATH_MAX: must answer, not raise
    @test !is_local_repo("https://user:" * "x"^5000 * "@example.com/repo.git")
end

@testset "closures capture concretely typed values" begin
    # A closure's type has a parameter for each captured variable, so when a captured variable
    # is not concretely inferred (e.g. a `Union`) the closure's type can only be computed at
    # run time, which ahead-of-time compilation (e.g. `juliac --trim`) cannot do.
    function closures_built_at_runtime(@nospecialize(f), argtypes::Tuple, kwargtypes::Tuple = ())
        tt = if isempty(kwargtypes)
            Tuple{typeof(f), argtypes...}
        else
            Tuple{typeof(Base.bodyfunction(which(f, argtypes))), kwargtypes..., typeof(f), argtypes...}
        end
        types = Any[]
        for (ci, _) in Base.code_typed_by_type(tt; optimize = false)
            for stmt in ci.code
                Meta.isexpr(stmt, :(=)) && (stmt = stmt.args[2])
                Meta.isexpr(stmt, :new) || continue
                T = stmt.args[1]
                T isa Core.SSAValue && !(ci.ssavaluetypes[T.id] isa Core.Const) && push!(types, ci.ssavaluetypes[T.id])
            end
        end
        return types
    end
    Ops = Pkg.Operations
    Context, PackageSpec = Pkg.Types.Context, Pkg.Types.PackageSpec
    Platform = Base.BinaryPlatforms.Platform
    DownloadJob = NamedTuple{(:pkg, :urls, :path), Tuple{Ops.DownloadPkg, Set{String}, String}}
    @test isempty(closures_built_at_runtime(Pkg.Resolve.build_eq_classes1!, (Pkg.Resolve.Graph, Int, BitMatrix, Vector{BitVector})))
    @test isempty(closures_built_at_runtime(Pkg.Types.handle_repo_add!, (Context, PackageSpec)))
    @test isempty(closures_built_at_runtime(Ops.download_source, (Context, Vector{DownloadJob}, Bool, Int, Symbol)))
    @test isempty(closures_built_at_runtime(Ops.add, (Context, Vector{PackageSpec}, Set{UUID}), (Bool, Pkg.Types.PreserveLevel, Platform, Symbol, Bool, Bool)))
    @test isempty(closures_built_at_runtime(Ops.print_compat, (Context, Vector{PackageSpec}), (Nothing,)))
    @test isempty(closures_built_at_runtime(Ops.download_artifacts, (Context, Vector{PackageSpec}), (Platform, VersionNumber, Bool, IOContext{IO}, Bool, Bool)))
    @test isempty(closures_built_at_runtime(Ops.sandbox, (typeof(identity), Context, PackageSpec, String, Nothing), (Nothing, Bool, Bool, Bool)))
    @test isempty(closures_built_at_runtime(Ops.collect_project, (Union{PackageSpec, Nothing}, String, String, Union{VersionNumber, Nothing}), (Union{Nothing, Tuple{String, Pkg.Types.Project}},)))
    @test isempty(closures_built_at_runtime(Pkg.PlatformEngines.download, (String, String), (Bool, Vector{Pair{String, String}}, Nothing, IOContext{IO}, Nothing)))
end

end # module
