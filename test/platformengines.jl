module PlatformEngineTests
import ..Pkg # ensure we are using the correct Pkg

using Test, Pkg.PlatformEngines, Pkg.BinaryPlatforms, SHA, Sockets
using ..Utils: list_tarball_files, http_server, stalling_http_server

function auth_refresh_server(response::String)
    server = listen(Sockets.localhost, 0)
    base_url = "http://$(Sockets.localhost):$(Int(last(getsockname(server))))"
    request = Ref("")
    headers = Ref(String[])
    socket = Ref{Union{Nothing, TCPSocket}}(nothing)
    task = @async begin
        try
            sock = socket[] = accept(server)
            request[] = rstrip(readline(sock))
            header_lines = String[]
            while true
                line = rstrip(readline(sock))
                isempty(line) && break
                push!(header_lines, line)
            end
            headers[] = header_lines
            write(sock, "HTTP/1.1 200 OK\r\n")
            write(sock, "Content-Type: application/toml\r\n")
            write(sock, "Content-Length: $(ncodeunits(response))\r\n")
            write(sock, "Connection: close\r\n\r\n")
            write(sock, response)
            flush(sock)
        finally
            socket[] !== nothing && close(socket[])
            close(server)
        end
    end
    return (; server, task, socket, request, headers, base_url, refresh_url = "$base_url/auth-refresh")
end

@testset "Packaging" begin
    # Gotta set this guy up beforehand
    tarball_path = nothing
    tarball_hash = nothing

    mktempdir() do prefix
        # Create random files
        mkpath(joinpath(prefix, "bin"))
        mkpath(joinpath(prefix, "lib"))
        mkpath(joinpath(prefix, "etc"))
        bar_path = joinpath(prefix, "bin", "bar.sh")
        open(bar_path, "w") do f
            write(f, "#!/bin/sh\n")
            write(f, "echo yolo\n")
        end
        baz_path = joinpath(prefix, "lib", "baz.so")
        open(baz_path, "w") do f
            write(f, "this is not an actual .so\n")
        end

        qux_path = joinpath(prefix, "etc", "qux.conf")
        open(qux_path, "w") do f
            write(f, "use_julia=true\n")
        end

        # Next, package it up as a .tar.gz file
        mktempdir() do output_dir
            tarball_path = joinpath(output_dir, "foo.tar.gz")
            package(prefix, tarball_path)
            @test isfile(tarball_path)

            # Test that we can inspect the contents of the tarball
            contents = list_tarball_files(tarball_path)
            @test "bin/bar.sh" in contents
            @test "lib/baz.so" in contents
            @test "etc/qux.conf" in contents
        end
    end

end

@testset "lz4-compressed tarballs are rejected with a clear error (#4875)" begin
    mktempdir() do dir
        # An lz4 frame: magic number, frame descriptor, then an empty end mark
        tarball_path = joinpath(dir, "a.tar.lz4")
        write(tarball_path, UInt8[0x04, 0x22, 0x4d, 0x18, 0x64, 0x40, 0xa7, 0x00, 0x00, 0x00, 0x00])
        @test detect_archive_format(tarball_path) == "lz4"
        @test_throws "lz4-compressed archives are not supported" unpack(tarball_path, joinpath(dir, "dest"))
        @test !ispath(joinpath(dir, "dest"))
    end
end

@testset "Uncompressed tarballs" begin
    mktempdir() do dir
        src = mkpath(joinpath(dir, "src"))
        write(joinpath(src, "hello.txt"), "hi\n")
        tarball_path = joinpath(dir, "hello.tar")
        PlatformEngines.Tar.create(src, tarball_path)
        @test detect_archive_format(tarball_path) == "tar"

        dest = joinpath(dir, "dest")
        unpack(tarball_path, dest)
        @test read(joinpath(dest, "hello.txt"), String) == "hi\n"

        tree_hash = Base.SHA1(Pkg.GitTools.tree_hash(src))
        @test PlatformEngines.verify_archive_tree_hash(tarball_path, tree_hash)

        tarball_hash = bytes2hex(open(sha256, tarball_path))
        dest2 = joinpath(dir, "dest2")
        @test download_verify_unpack("file://" * tarball_path, tarball_hash, dest2)
        @test read(joinpath(dest2, "hello.txt"), String) == "hi\n"
    end
end

@testset "install_archive with symlinks unpacked as regular files (#4950)" begin
    mktempdir() do dir
        # Source tree mimicking JuliaFormatter: CLAUDE.md is a symlink to AGENTS.md
        src = mkpath(joinpath(dir, "src"))
        write(joinpath(src, "AGENTS.md"), "# Agent instructions\n")
        symlink("AGENTS.md", joinpath(src, "CLAUDE.md"))

        expected = Base.SHA1(Pkg.GitTools.tree_hash(src))
        tarball_path = joinpath(dir, "testpkg.tar.gz")
        package(src, tarball_path)
        @test PlatformEngines.verify_archive_tree_hash(tarball_path, expected)

        install_pkg(tarball_url, hash, version_path) =
            Pkg.Operations.install_archive([tarball_url => true], hash, version_path; name = "TestPkg")

        # A genuinely tampered tarball (different content, same layout) is rejected,
        # also on Windows without symlink privileges: its own tree hash mismatches
        tampered_src = mkpath(joinpath(dir, "tampered_src"))
        write(joinpath(tampered_src, "AGENTS.md"), "# Tampered instructions\n")
        symlink("AGENTS.md", joinpath(tampered_src, "CLAUDE.md"))
        tampered_tarball = joinpath(dir, "tampered.tar.gz")
        package(tampered_src, tampered_tarball)
        tampered_path = joinpath(dir, "depot", "packages", "TestPkg", "1.0.0")
        @test_logs (:warn, r"does not match expected hash") match_mode = :any begin
            @test !install_pkg("file://" * tampered_tarball, expected, tampered_path)
        end
        @test !isdir(tampered_path)

        # An authentic tarball installs fine
        version_path = joinpath(dir, "depot", "packages", "TestPkg", "1.0.0")
        @test install_pkg("file://" * tarball_path, expected, version_path)
        @test read(joinpath(version_path, "CLAUDE.md"), String) == "# Agent instructions\n"
        if mktempdir(PlatformEngines.Tar.can_symlink, dir)
            @test islink(joinpath(version_path, "CLAUDE.md"))
        end

        # Symlinks unpacked as regular files, as on Windows without symlink
        # privileges (simulated with BINARYPROVIDER_COPYDEREF=true, cf. the
        # artifact test "installing artifacts when symlinks are copied"):
        # the unpacked tree hash mismatches although the tarball is authentic.
        withenv("BINARYPROVIDER_COPYDEREF" => "true") do
            copyderef_path = joinpath(dir, "depot", "packages", "TestPkg", "1.0.1")
            if Sys.iswindows() && !mktempdir(PlatformEngines.Tar.can_symlink, dir)
                # Windows without symlink privileges: the mismatch is excused
                # because the tarball itself matches the expected hash (#4950),
                # silently — there is nothing for the user to act on
                @test_logs begin
                    @test install_pkg("file://" * tarball_path, expected, copyderef_path)
                end
                @test isdir(copyderef_path)
                @test !islink(joinpath(copyderef_path, "CLAUDE.md"))
            else
                # Otherwise (non-Windows, or Windows with symlink privileges)
                # the mismatch is still rejected
                @test_logs (:warn, r"does not match expected hash") match_mode = :any begin
                    @test !install_pkg("file://" * tarball_path, expected, copyderef_path)
                end
                @test !isdir(copyderef_path)
            end
        end
    end
end

@testset "Verification" begin
    mktempdir() do prefix
        foo_path = joinpath(prefix, "foo")
        open(foo_path, "w") do file
            write(file, "test")
        end
        foo_hash = bytes2hex(sha256("test"))

        # Check that verifying with the right hash works
        @test_logs (:info, r"No hash cache found") match_mode = :any begin
            ret, status = verify(foo_path, foo_hash; verbose = true, report_cache_status = true)
            @test ret == true
            @test status == :hash_cache_missing
        end

        # Check that it created a .sha256 file
        @test isfile("$(foo_path).sha256")

        # Check that it verifies the second time around properly
        @test_logs (:info, r"Hash cache is consistent") match_mode = :any begin
            ret, status = verify(foo_path, foo_hash; verbose = true, report_cache_status = true)
            @test ret == true
            @test status == :hash_cache_consistent
        end

        # Sleep for imprecise filesystems
        sleep(2)

        # Get coverage of messing with different parts of the verification chain
        touch(foo_path)
        @test_logs (:info, r"File has been modified") match_mode = :any begin
            ret, status = verify(foo_path, foo_hash; verbose = true, report_cache_status = true)
            @test ret == true
            @test status == :file_modified
        end

        # Ensure that we print an error when verification fails
        rm("$(foo_path).sha256"; force = true)
        @test_logs (:error, r"Hash Mismatch!") match_mode = :any begin
            @test !verify(foo_path, "0"^64; verbose = true)
        end

        # Ensure that incorrect lengths cause an exception
        @test_throws ErrorException verify(foo_path, "0"^65; verbose = true)

        # Ensure that messing with the hash file works properly
        touch(foo_path)
        @test verify(foo_path, foo_hash; verbose = true)
        open("$(foo_path).sha256", "w") do file
            write(file, "this is not the right hash")
        end
        @test_logs (:info, r"hash cache invalidated") match_mode = :any begin
            ret, status = verify(foo_path, foo_hash; verbose = true, report_cache_status = true)
            @test ret == true
            @test status == :hash_cache_mismatch
        end

        # Ensure that messing with the actual file works properly
        open("$(foo_path)", "w") do file
            write(file, "this is not the right content")
        end

        # Delete hash cache file to force re-verification
        rm("$(foo_path).sha256"; force = true)
        @test_logs (:error, r"Hash Mismatch!") match_mode = :any begin
            ret, status = verify(foo_path, foo_hash; verbose = true, report_cache_status = true)
            @test ret == false
            @test status == :hash_mismatch
        end
    end
end


const socrates_urls = [
    "https://github.com/staticfloat/small_bin/raw/f1a92f5eafbd30a0c6a8efb6947485b0f6d1bec3/socrates.tar.gz" =>
        "e65d2f13f2085f2c279830e863292312a72930fee5ba3c792b14c33ce5c5cc58",
    "https://github.com/staticfloat/small_bin/raw/f1a92f5eafbd30a0c6a8efb6947485b0f6d1bec3/socrates.tar.bz2" =>
        "13fc17b97be41763b02cbb80e9d048302cec3bd3d446c2ed6e8210bddcd3ac76",
    "https://github.com/staticfloat/small_bin/raw/f1a92f5eafbd30a0c6a8efb6947485b0f6d1bec3/socrates.tar.xz" =>
        "61bcf109fcb749ee7b6a570a6057602c08c836b6f81091eab7aa5f5870ec6475",
]
const socrates_hash = "adcbcf15674eafe8905093183d9ab997cbfba9056fc7dde8bfa5a22dfcfb4967"

@testset "Downloading" begin
    for (url, hash) in socrates_urls
        mktempdir() do prefix
            tarball_path = joinpath(prefix, "download_target.tar$(splitext(url)[2])")

            target_dir = joinpath(prefix, "target")
            download_verify_unpack(url, hash, target_dir; tarball_path = tarball_path, verbose = true)

            # Test downloading a second time, to get the "already exists" path
            download_verify_unpack(url, hash, target_dir; tarball_path = tarball_path, verbose = true)

            # And a third time, after corrupting it, to get the "redownloading" path
            open(tarball_path, "w") do io
                println(io, "corruptify")
            end
            download_verify_unpack(url, hash, target_dir; tarball_path = tarball_path, verbose = true, force = true)

            # Test that it has the contents we expect
            socrates_path = joinpath(target_dir, "bin", "socrates")
            @test isfile(socrates_path)
            unpacked_hash = open(socrates_path) do f
                bytes2hex(sha256(f))
            end
            @test unpacked_hash == socrates_hash
        end
    end
end

const collapse_url = "https://github.com/staticfloat/small_bin/raw/master/collapse_the_symlink/collapse_the_symlink.tar.gz"
const collapse_hash = "956c1201405f64d3465cc28cb0dec9d63c11a08cad28c381e13bb22e1fc469d3"
@testset "Copyderef unpacking" begin
    withenv("BINARYPROVIDER_COPYDEREF" => "true") do
        mktempdir() do prefix
            target_dir = joinpath(prefix, "target")
            download_verify_unpack(collapse_url, collapse_hash, target_dir; verbose = true)

            # Test that we get the files we expect
            @test isfile(joinpath(target_dir, "collapse_the_symlink", "foo"))
            @test isfile(joinpath(target_dir, "collapse_the_symlink", "foo.1"))
            @test isfile(joinpath(target_dir, "collapse_the_symlink", "foo.1.1"))

            # Test that these are definitely not links
            @test !islink(joinpath(target_dir, "collapse_the_symlink", "foo"))
            @test !islink(joinpath(target_dir, "collapse_the_symlink", "foo.1.1"))

            # Test that broken symlinks get transparently dropped
            @test !ispath(joinpath(target_dir, "collapse_the_symlink", "broken"))
        end
    end
end

@testset "Download GitHub API #88" begin
    mktempdir() do tmp
        PlatformEngines.download("https://api.github.com/repos/JuliaPackaging/BinaryProvider.jl/tarball/c2a4fc38f29eb81d66e3322e585d0199722e5d71", joinpath(tmp, "BinaryProvider"); verbose = true)
        @test isfile(joinpath(tmp, "BinaryProvider"))
    end
end

# `download` runs on top of `Downloads.request` so that it can be cancelled, and has to
# turn the response into the same result `Downloads.download` would give.
@testset "download response handling" begin
    Downloads = PlatformEngines.Downloads
    body = "artifact bytes"
    srv = http_server() do sock, target
        if target == "/found"
            write(sock, "HTTP/1.1 200 OK\r\nContent-Length: $(ncodeunits(body))\r\nConnection: close\r\n\r\n", body)
        else
            write(sock, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
        end
    end
    try
        mktempdir() do dir
            dest = joinpath(dir, "download")
            @test PlatformEngines.download("$(srv.url)/found", dest) == dest
            @test read(dest, String) == body
            err = try
                PlatformEngines.download("$(srv.url)/missing", dest)
            catch e
                e
            end
            @test err isa Downloads.RequestError
            @test err.response.status == 404
            @test !isfile(dest) # the partial download is removed
        end
    finally
        srv.close()
    end
    mktempdir() do dir
        # nothing is listening on that port anymore
        dest = joinpath(dir, "download")
        @test_throws Downloads.RequestError PlatformEngines.download("$(srv.url)/found", dest)
        @test !isfile(dest)
    end
end

@testset "Download cancellation" begin
    Downloads = PlatformEngines.Downloads
    srv = stalling_http_server()
    try
        mktempdir() do dir
            dest = joinpath(dir, "download")
            cancellation = PlatformEngines.DownloadCancellation()
            # like the artifact download jobs, the download runs on a task spawned in the scope
            t = PlatformEngines.with_download_cancellation(cancellation) do
                Threads.@spawn PlatformEngines.download(srv.url, dest)
            end
            take!(srv.requested) # the transfer is under way
            @test length(cancellation.events) == 1

            PlatformEngines.cancel_downloads(cancellation)
            @test timedwait(() -> istaskdone(t), 60) == :ok
            err = try
                fetch(t)
            catch e
                e
            end
            @test err isa TaskFailedException && err.task.result isa Downloads.RequestError
            @test !isfile(dest)
            @test isempty(cancellation.events)
            # the server sees the client go away rather than a transfer that runs on
            @test timedwait(() -> isready(srv.disconnected), 60) == :ok

            # a download started in the scope after the cancellation fails instead of
            # beginning a transfer that nobody is waiting for
            t = PlatformEngines.with_download_cancellation(cancellation) do
                Threads.@spawn PlatformEngines.download(srv.url, dest)
            end
            @test timedwait(() -> istaskdone(t), 60) == :ok
            err = try
                fetch(t)
            catch e
                e
            end
            @test err isa TaskFailedException && err.task.result isa Downloads.RequestError
            @test !isfile(dest)
            @test isempty(cancellation.events)
        end
    finally
        srv.close()
    end
end

@testset "Authentication Header Hooks" begin
    @test PlatformEngines.get_auth_header("https://foo.bar/baz") == nothing

    old = nothing
    haskey(ENV, "JULIA_PKG_SERVER") && (old = ENV["JULIA_PKG_SERVER"])

    push!(Base.DEPOT_PATH, ".")

    ENV["JULIA_PKG_SERVER"] = ""

    function test_server_dir(url, server, ::Nothing)
        observed = PlatformEngines.get_server_dir(url, server)
        expected = nothing
        @test observed === expected
    end
    function test_server_dir(url, server, expected_directory::AbstractString)
        observed = PlatformEngines.get_server_dir(url, server)
        expected = joinpath(Pkg.depots1(), "servers", expected_directory)
        @debug "" url server expected_directory observed expected
        if observed != expected
            @error "Test failure" url server expected_directory observed expected
        end

        @test observed == expected

        # Test for Windows drive letter shenanigans
        @test startswith(observed, Pkg.depots1())
        @test startswith(observed, joinpath(Pkg.depots1(), "servers"))
    end

    @testset "get_server_dir" begin
        test_server_dir("https://foo.bar/baz/a", nothing, nothing)
        test_server_dir("https://foo.bar/baz/a", "https://bar", nothing)
        test_server_dir("https://foo.bar/baz/a", "foo.bar", nothing)
        test_server_dir("https://foo.bar/bazx", "https://foo.bar/baz", nothing)

        for host in ["localhost", "foo", "foo.bar", "foo.bar.baz"]
            for protocol in ["http", "https"]
                for port in [("", ""), (":1234", "_1234")]
                    port_original, port_transformed = port

                    for server_suffix in ["", "/hello", "/hello/world"]
                        server = "$(protocol)://$(host)$(port_original)$(server_suffix)"
                        for url_suffix in ["/", "/foo", "/foo/bar", "/foo/bar/baz"]
                            url = "$(server)$(url_suffix)"
                            test_server_dir(url, server, "$(host)$(port_transformed)")
                        end
                    end
                end
            end
        end

        # file:// URLs (issue #4640)
        for (path, expected) in [("/some/local/path", "some"), ("/srv/pkg", "srv"), ("/c%3A/foo/bar", "c%3A")]
            server = "file://$(path)"
            url = "$(server)/foo"
            test_server_dir(url, server, expected)
        end
    end

    called = 0
    dispose = PlatformEngines.register_auth_error_handler(
        "https://foo.bar/baz", function (url, svr, err)
            called += 1
            return true, called < 3
        end
    )

    @test PlatformEngines.get_auth_header("https://foo.bar/baz") == nothing
    @test called == 0

    ENV["JULIA_PKG_SERVER"] = "https://foo.bar"

    @test PlatformEngines.get_auth_header("https://foo.bar/baz") == nothing
    @test called == 3

    dispose()

    @test PlatformEngines.get_auth_header("https://foo.bar/baz") == nothing
    @test called == 3

    dispose()

    ENV["JULIA_PKG_SERVER"] = "https://foo.bar/baz"

    @test PlatformEngines.get_auth_header("https://foo.bar/baz/a") == nothing
    @test called == 3

    old === nothing ? delete!(ENV, "JULIA_PKG_SERVER") : (ENV["JULIA_PKG_SERVER"] = old)
    pop!(Base.DEPOT_PATH)
end

# Ensure refreshed token downloads use a private temporary file.
@testset "Authentication token refresh file mode" begin
    mktempdir() do depot
        mktempdir() do temp
            old_depot_path = copy(Base.DEPOT_PATH)
            refresh = nothing
            try
                empty!(Base.DEPOT_PATH)
                push!(Base.DEPOT_PATH, depot)

                fresh_token = "fresh-$(basename(depot))"
                refresh = auth_refresh_server(
                    """
                    access_token = "$(fresh_token)"
                    expires_in = 3600
                    """
                )

                withenv(
                    "JULIA_PKG_SERVER" => refresh.base_url,
                    "TMPDIR" => temp,
                    "TMP" => temp,
                    "TEMP" => temp,
                    "TEMPDIR" => temp,
                ) do
                    server_dir = PlatformEngines.get_server_dir("$(refresh.base_url)/baz")
                    mkpath(server_dir)
                    auth_file = joinpath(server_dir, "auth.toml")
                    write(
                        auth_file, """
                        access_token = "expired"
                        expires_at = 0
                        refresh_token = "refresh"
                        refresh_url = "$(refresh.refresh_url)"
                        """
                    )

                    before = Set(readdir(temp; join = true))
                    @test PlatformEngines.get_auth_header("$(refresh.base_url)/baz") == ("Authorization" => "Bearer $fresh_token")
                    fetch(refresh.task)

                    @test startswith(refresh.request[], "GET /auth-refresh ")
                    @test any(header -> lowercase(header) == "authorization: bearer refresh", refresh.headers[])

                    new_files = setdiff(Set(readdir(temp; join = true)), before)
                    token_files = filter(collect(new_files)) do file
                        isfile(file) && occursin(fresh_token, read(file, String))
                    end
                    @test length(token_files) == 1
                    expected_mode = Sys.iswindows() ? 0o666 : 0o600
                    @test filemode(only(token_files)) & 0o777 == expected_mode
                end
            finally
                if refresh !== nothing && !istaskdone(refresh.task)
                    refresh.socket[] !== nothing && close(refresh.socket[])
                    close(refresh.server)
                    try
                        wait(refresh.task)
                    catch
                    end
                end
                empty!(Base.DEPOT_PATH)
                append!(Base.DEPOT_PATH, old_depot_path)
            end
        end
    end
end

end # module
