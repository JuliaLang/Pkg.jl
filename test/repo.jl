module RepoTests

using Test, UUIDs
import ..Pkg
import LibGit2
using Pkg.Types: PkgError
using ..Utils

# Note: these tests should be run on clean depots
for v in (nothing, "true")
    # On CI when JULIA_PKG_USE_CLI_GIT=true we need to tell the cli git to not prompt for credentials
    # GIT_ASKPASS=true forces the credential provider to return "" https://stackoverflow.com/a/71057440
    # GIT_TERMINAL_PROMPT=0 is also supposed to avoid the prompt but doesn't reliably https://github.com/JuliaLang/Pkg.jl/issues/3774
    withenv("JULIA_PKG_USE_CLI_GIT" => v, "GIT_TERMINAL_PROMPT" => 0, "GIT_ASKPASS" => "true") do
        @testset "downloads with JULIA_PKG_USE_CLI_GIT = $v" begin
            isolate() do
                @testset "via name" begin
                    Pkg.add(TEST_PKG.name; use_git_for_all_downloads = true)
                    @test haskey(Pkg.dependencies(), TEST_PKG.uuid)
                    source = Base.locate_package(Base.PkgId(TEST_PKG.uuid, TEST_PKG.name))
                    @test_throws SystemError open(source, "w") do io end  # check read-only
                    Pkg.rm(TEST_PKG.name)
                end
                if (Base.get_bool_env("JULIA_PKG_USE_CLI_GIT", false) == false) && !Sys.iswindows()
                    # TODO: fix. On GH windows runners cli git will prompt for credentials and hang.
                    # On other runners git cli is noisy when an url is given.
                    @testset "via url" begin
                        Pkg.add(url = "https://github.com/JuliaLang/Example.jl", use_git_for_all_downloads = true)
                        @test haskey(Pkg.dependencies(), TEST_PKG.uuid)
                        Pkg.rm(TEST_PKG.name)
                    end
                    @testset "failures" begin
                        doesnotexist = "https://github.com/DoesNotExist/DoesNotExist.jl"
                        @test_throws Pkg.Types.PkgError Pkg.add(url = doesnotexist, use_git_for_all_downloads = true)
                        @test_throws Pkg.Types.PkgError Pkg.Registry.add(url = doesnotexist)
                    end
                end
                @testset "tarball downloads" begin
                    Pkg.add("JSON"; use_only_tarballs_for_downloads = true)
                    @test "JSON" in [pkg.name for (uuid, pkg) in Pkg.dependencies()]
                    Pkg.rm("JSON")
                end
            end
            # `up` follows a pull request, whose ref is not under `refs/heads`
            isolate() do
                mktempdir() do tmp
                    @testset "update a package tracking a pull request" begin
                        uuid = UUID("26187899-7657-4a90-a2f6-e79e0214bedc")
                        pkg_path = git_init_package(tmp, joinpath(@__DIR__, "test_packages", "EmptyPackage"))
                        function push_to_pr(content)
                            write(joinpath(pkg_path, "pr.txt"), content)
                            return LibGit2.with(LibGit2.GitRepo(pkg_path)) do repo
                                LibGit2.add!(repo, "pr.txt")
                                commit = LibGit2.commit(repo, content; author = TEST_SIG, committer = TEST_SIG)
                                close(LibGit2.GitReference(repo, commit, "refs/pull/1/head"; force = true))
                                string(LibGit2.GitHash(LibGit2.peel(LibGit2.GitTree, LibGit2.GitObject(repo, commit))))
                            end
                        end
                        tree = push_to_pr("first")
                        Pkg.add(url = pkg_path, rev = "pull/1/head")
                        @test Pkg.dependencies()[uuid].tree_hash == tree
                        tree = push_to_pr("second")
                        Pkg.update()
                        info = Pkg.dependencies()[uuid]
                        @test info.tree_hash == tree
                        @test info.git_revision == "pull/1/head"
                        @test read(joinpath(info.source, "pr.txt"), String) == "second"
                    end
                end
            end
            # https://github.com/JuliaLang/Pkg.jl/issues/4779
            # A tag `rev` is first fetched with a `refs/heads/<rev>` refspec. When that ref does not
            # exist on the remote, CLI git fails the fetch (LibGit2 treats it as a no-op), which used
            # to abort the add before the broader fallback fetch could find the tag.
            isolate() do
                mktempdir() do tmp
                    @testset "tag rev missing from clone cache" begin
                        pkg_path = joinpath(tmp, "TagRevPkg")
                        pkg_uuid = UUID("0ab8ec4e-4c3a-4d5b-9a5c-2c6f2a0d1e11")
                        mkpath(joinpath(pkg_path, "src"))
                        write(
                            joinpath(pkg_path, "Project.toml"), """
                            name = "TagRevPkg"
                            uuid = "$(pkg_uuid)"
                            version = "0.1.0"
                            """
                        )
                        write(joinpath(pkg_path, "src", "TagRevPkg.jl"), "module TagRevPkg\nend\n")
                        git_init_and_commit(pkg_path)
                        # Populate the clone cache while the tag does not exist yet
                        Pkg.add(url = pkg_path)
                        @test haskey(Pkg.dependencies(), pkg_uuid)
                        # Tag a new upstream commit, so the cached clone has to fetch the tag
                        write(joinpath(pkg_path, "src", "TagRevPkg.jl"), "module TagRevPkg\nconst TAGGED = true\nend\n")
                        tagged_commit = LibGit2.with(LibGit2.GitRepo(pkg_path)) do repo
                            LibGit2.add!(repo, "*")
                            commit = LibGit2.commit(repo, "tagged commit"; author = TEST_SIG, committer = TEST_SIG)
                            LibGit2.tag_create(repo, "v1.0.0", commit; sig = TEST_SIG)
                            commit
                        end
                        tagged_tree = LibGit2.with(LibGit2.GitRepo(pkg_path)) do repo
                            string(LibGit2.GitHash(LibGit2.peel(LibGit2.GitTree, LibGit2.GitObject(repo, tagged_commit))))
                        end
                        Pkg.add(url = pkg_path, rev = "v1.0.0")
                        info = Pkg.dependencies()[pkg_uuid]
                        @test info.git_revision == "v1.0.0"
                        @test string(info.tree_hash) == tagged_tree
                        # A rev that exists nowhere must still be reported as such
                        @test_throws PkgError Pkg.add(url = pkg_path, rev = "does-not-exist")
                        Pkg.rm("TagRevPkg")
                    end
                end
            end
            # https://github.com/JuliaLang/Pkg.jl/issues/3434
            # Adding without a rev tracks the default branch of the remote, also when the
            # default branch changed after the repo was cloned into the clone cache.
            isolate() do
                mktempdir() do tmp
                    @testset "default branch changed after caching the clone" begin
                        pkg_path = joinpath(tmp, "DefaultBranchPkg")
                        pkg_uuid = UUID("6c1b3f0e-8e0a-4f7b-9d6e-3a4f5b6c7d81")
                        mkpath(joinpath(pkg_path, "src"))
                        write(
                            joinpath(pkg_path, "Project.toml"), """
                            name = "DefaultBranchPkg"
                            uuid = "$(pkg_uuid)"
                            version = "0.1.0"
                            """
                        )
                        write(joinpath(pkg_path, "src", "DefaultBranchPkg.jl"), "module DefaultBranchPkg\nend\n")
                        git_init_and_commit(pkg_path)
                        old_branch = LibGit2.with(LibGit2.branch, LibGit2.GitRepo(pkg_path))
                        Pkg.add(url = pkg_path)
                        @test Pkg.dependencies()[pkg_uuid].git_revision == old_branch
                        Pkg.rm("DefaultBranchPkg")
                        # Rename the default branch and commit to it
                        new_tree = LibGit2.with(LibGit2.GitRepo(pkg_path)) do repo
                            head = LibGit2.GitHash(LibGit2.head(repo))
                            LibGit2.with(LibGit2.create_branch(repo, "new-default", LibGit2.GitCommit(repo, head))) do ref
                                LibGit2.head!(repo, ref)
                            end
                            LibGit2.with(LibGit2.delete_branch, LibGit2.lookup_branch(repo, old_branch))
                            write(joinpath(pkg_path, "src", "DefaultBranchPkg.jl"), "module DefaultBranchPkg\nconst NEW = true\nend\n")
                            LibGit2.add!(repo, "*")
                            commit = LibGit2.commit(repo, "on the new default branch"; author = TEST_SIG, committer = TEST_SIG)
                            string(LibGit2.GitHash(LibGit2.peel(LibGit2.GitTree, LibGit2.GitObject(repo, commit))))
                        end
                        Pkg.add(url = pkg_path)
                        info = Pkg.dependencies()[pkg_uuid]
                        @test info.git_revision == "new-default"
                        @test string(info.tree_hash) == new_tree
                        Pkg.rm("DefaultBranchPkg")
                    end
                end
            end
        end
    end
end

tree_hash(root::AbstractString; kwargs...) = bytes2hex(@inferred Pkg.GitTools.tree_hash(root; kwargs...))

@testset "git tree hash computation" begin
    mktempdir() do dir
        # test "well known" empty tree hash
        @test "4b825dc642cb6eb9a060e54bf8d69288fbee4904" == tree_hash(dir)
        # create a text file
        file = joinpath(dir, "hello.txt")
        open(file, write = true) do io
            println(io, "Hello, world.")
        end
        chmod(file, 0o644)
        # reference hash generated with command-line git
        @test "0a890bd10328d68f6d85efd2535e3a4c588ee8e6" == tree_hash(dir)
        # test with various executable bits set
        chmod(file, 0o645) # other x bit doesn't matter
        @test "0a890bd10328d68f6d85efd2535e3a4c588ee8e6" == tree_hash(dir)
        chmod(file, 0o654) # group x bit doesn't matter
        @test "0a890bd10328d68f6d85efd2535e3a4c588ee8e6" == tree_hash(dir)
        chmod(file, 0o744) # user x bit matters
        @test "952cfce0fb589c02736482fa75f9f9bb492242f8" == tree_hash(dir)
    end

    # Test for empty directory hashing
    mktempdir() do dir
        @test "4b825dc642cb6eb9a060e54bf8d69288fbee4904" == tree_hash(dir)

        # Directories containing other empty directories are also empty
        mkdir(joinpath(dir, "foo"))
        mkdir(joinpath(dir, "foo", "bar"))
        @test "4b825dc642cb6eb9a060e54bf8d69288fbee4904" == tree_hash(dir)

        # Directories containing symlinks (even if they point to other directories)
        # are NOT empty:
        if !Sys.iswindows()
            symlink("bar", joinpath(dir, "foo", "bar_link"))
            @test "8bc80be82b2ae4bd69f50a1a077a81b8678c9024" == tree_hash(dir)
        end
    end

    # Test for directory with .git hashing
    mktempdir() do dir
        mkdir(joinpath(dir, "Foo"))
        mkdir(joinpath(dir, "FooGit"))
        mkdir(joinpath(dir, "FooGit", ".git"))
        write(joinpath(dir, "Foo", "foo"), "foo")
        chmod(joinpath(dir, "Foo", "foo"), 0o644)
        write(joinpath(dir, "FooGit", "foo"), "foo")
        chmod(joinpath(dir, "FooGit", "foo"), 0o644)
        write(joinpath(dir, "FooGit", ".git", "foo"), "foo")
        chmod(joinpath(dir, "FooGit", ".git", "foo"), 0o644)
        @test tree_hash(joinpath(dir, "Foo")) ==
            tree_hash(joinpath(dir, "FooGit")) ==
            "2f42e2c1c1afd4ef8c66a2aaba5d5e1baddcab33"
    end

    # Test for symlinks that are a prefix of another directory, causing sorting issues
    if !Sys.iswindows()
        mktempdir() do dir
            mkdir(joinpath(dir, "5.28.1"))
            write(joinpath(dir, "5.28.1", "foo"), "")
            chmod(joinpath(dir, "5.28.1", "foo"), 0o644)
            symlink("5.28.1", joinpath(dir, "5.28"))

            @test tree_hash(dir) == "5e50a4254773a7c689bebca79e2954630cab9c04"
        end
    end

    # Special files (here FIFOs) are skipped, like git does (#3365)
    if !Sys.iswindows()
        mktempdir() do dir
            write(joinpath(dir, "foo"), "foo")
            chmod(joinpath(dir, "foo"), 0o644)
            expected = tree_hash(dir)
            run(`mkfifo $(joinpath(dir, "fifo"))`)
            mkdir(joinpath(dir, "sub"))
            run(`mkfifo $(joinpath(dir, "sub", "fifo"))`)
            @test tree_hash(dir) == expected
        end
    end
end

@testset "relative depot path" begin
    isolate(loaded_depot = false) do
        mktempdir() do tmp
            withenv("JULIA_DEPOT_PATH" => tmp * (Sys.iswindows() ? ";" : ":")) do
                Base.init_depot_path()
                copy_test_fixture(joinpath(@__DIR__, "test_packages", "BasicSandbox"), joinpath(tmp, "BasicSandbox"))
                git_init_and_commit(joinpath(tmp, "BasicSandbox"))
                cd(tmp) do
                    Pkg.add(path = "BasicSandbox")
                end
            end
        end
    end
end

@testset "protocols" begin
    isolate() do
        mktempdir() do devdir
            withenv("JULIA_PKG_DEVDIR" => devdir) do
                try
                    # Test below commented out because it is really slow, https://github.com/JuliaLang/Pkg.jl/issues/1291
                    #Pkg.setprotocol!(domain = "github.com", protocol = "notarealprotocol")
                    #@test_throws PkgError Pkg.develop("Example")
                    Pkg.setprotocol!(domain = "github.com", protocol = "https")
                    Pkg.develop("Example")
                    @test isinstalled(TEST_PKG)
                finally
                    Pkg.setprotocol!(domain = "github.com")
                end
            end
        end
        try
            https_url = "https://github.com/JuliaLang/Example.jl.git"
            ssh_url = "ssh://git@github.com/JuliaLang/Example.jl.git"
            @test Pkg.GitTools.normalize_url(https_url) == https_url
            Pkg.setprotocol!(domain = "github.com", protocol = "ssh")
            @test Pkg.GitTools.normalize_url(https_url) == ssh_url
            # TODO: figure out how to test this without
            #       having to deploy a ssh key on github
            #Pkg.develop("Example")
            #@test isinstalled(TEST_PKG)

            https_url = "https://gitlab.example.com/example/Example.jl.git"
            ssh_url = "ssh://git@gitlab.example.com/example/Example.jl.git"

            @test Pkg.GitTools.normalize_url(https_url) == https_url
            Pkg.setprotocol!(domain = "gitlab.example.com", protocol = "ssh")
            @test Pkg.GitTools.normalize_url(https_url) == ssh_url

            @test_deprecated Pkg.setprotocol!("ssh")
            @test_deprecated Pkg.GitTools.setprotocol!("ssh")

        finally
            Pkg.setprotocol!(domain = "github.com")
            Pkg.setprotocol!(domain = "gitlab.example.com")
        end
    end
end

end # module
