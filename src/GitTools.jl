# This file is a part of Julia. License is MIT: https://julialang.org/license

module GitTools

using ..Pkg
using ..MiniProgressBars
import ..can_fancyprint, ..printpkgstyle, ..stdout_f, ..ispath_nothrow
using SHA
import Base: SHA1
import LibGit2
using Printf

use_cli_git() = Base.get_bool_env("JULIA_PKG_USE_CLI_GIT", false)
const RESOLVING_DELTAS_HEADER = "Resolving Deltas:"

# Check if LibGit2 supports shallow clones (requires LibGit2 >= 1.7.0)
# We check both the LibGit2 version and the existence of `isshallow` to ensure
# the shallow clone functionality is available
function supports_shallow_clone()
    # This seems buggy on Windows? Get some weird CI errors with it.
    if Sys.iswindows()
        return false
    end
    has_version = @static if isdefined(LibGit2, :VERSION)
        LibGit2.VERSION >= v"1.7.0"
    else
        false
    end
    has_isshallow = isdefined(LibGit2, :isshallow)
    return has_version && has_isshallow
end

# Check if a URL is a local path or file:// URL
# Shallow clones are only supported for network protocols (HTTP, HTTPS, Git, SSH)
function is_local_repo(url::AbstractString)
    # Check if it's a local filesystem path
    ispath_nothrow(url) && return true
    # Check if it uses file:// protocol
    startswith(url, "file://") && return true
    return false
end

# Some git servers (e.g. JGit-based ones such as Gerrit and googlesource.com) fail libgit2's
# shallow negotiation with a `Net` error ("invalid packet line", see #4771) even though full
# clones and fetches work fine. Such failures are retried without `depth`.
function is_shallow_fallback_error(err)
    return err isa LibGit2.GitError && err.class == LibGit2.Error.Net && err.code == LibGit2.Error.ERROR
end

# Check if a repository is a shallow clone
function isshallow(repo::LibGit2.GitRepo)
    if supports_shallow_clone() && isdefined(LibGit2, :isshallow)
        return LibGit2.isshallow(repo)
    else
        # Fallback: check for the shallow file in the repository's git dir.
        # LibGit2.path(repo) is the worktree path for non-bare repositories.
        shallow_file = joinpath(LibGit2.gitdir(repo), "shallow")
        return isfile(shallow_file)
    end
end

function transfer_progress(progress::Ptr{LibGit2.TransferProgress}, p::Any)
    progress = unsafe_load(progress)
    @assert haskey(p, :transfer_progress)
    bar = p[:transfer_progress]
    @assert typeof(bar) == MiniProgressBar
    if progress.total_deltas != 0
        if bar.header != RESOLVING_DELTAS_HEADER
            bar.header = RESOLVING_DELTAS_HEADER
            bar.prev = 0
        end
        bar.max = progress.total_deltas
        bar.current = progress.indexed_deltas
    else
        bar.max = progress.total_objects
        bar.current = progress.received_objects
    end
    show_progress(stdout_f(), bar)
    return Cint(0)
end

const GIT_REGEX =
    r"^(?:(?<proto>git|ssh|https)://)?(?:[\w\.\+\-:]+@)?(?<hostname>.+?)(?(<proto>)/|:)(?<path>.+?)(?:\.git)?$"
const GIT_PROTOCOLS = Dict{String, Union{Nothing, String}}()
const GIT_USERS = Dict{String, Union{Nothing, String}}()

@deprecate setprotocol!(proto::Union{Nothing, AbstractString}) setprotocol!(protocol = proto) false

function setprotocol!(;
        domain::AbstractString = "github.com",
        protocol::Union{Nothing, AbstractString} = nothing,
        user::Union{Nothing, AbstractString} = (protocol == "ssh" ? "git" : nothing)
    )
    domain = lowercase(domain)
    GIT_PROTOCOLS[domain] = protocol
    return GIT_USERS[domain] = user
end

function normalize_url(url::AbstractString)
    # LibGit2 is fussy about trailing slash. Make sure there is none.
    url = rstrip(url, '/')
    m = match(GIT_REGEX, url)
    m === nothing && return url

    host = m[:hostname]
    path = "$(m[:path]).git"

    proto = get(GIT_PROTOCOLS, lowercase(host), nothing)

    return if proto === nothing
        url
    else
        user = get(GIT_USERS, lowercase(host), nothing)
        user = user === nothing ? "" : "$user@"

        "$proto://$user$host/$path"
    end
end

function ensure_clone(io::IO, target_path, url; kwargs...)
    if ispath(target_path)
        return LibGit2.GitRepo(target_path)
    else
        return GitTools.clone(io, url, target_path; kwargs...)
    end
end

function checkout_tree_to_path(repo::LibGit2.GitRepo, tree::LibGit2.GitObject, path::String)
    # Compare against the empty tree rather than the repo's HEAD/index, which can make
    # libgit2 fail with "null OID cannot exist" (#4842); `path` is a fresh directory anyway.
    # libgit2 knows the empty tree without it being in the object database.
    return LibGit2.with(LibGit2.GitTree(repo, "4b825dc642cb6eb9a060e54bf8d69288fbee4904")) do baseline
        GC.@preserve path baseline begin
            opts = LibGit2.CheckoutOptions(
                checkout_strategy = LibGit2.Consts.CHECKOUT_FORCE,
                target_directory = Base.unsafe_convert(Cstring, path),
                baseline = baseline.ptr
            )
            try
                LibGit2.checkout_tree(repo, tree, options = opts)
            catch err
                err isa LibGit2.GitError && err.class == LibGit2.Error.Submodule || rethrow()
                Pkg.Types.pkgerror(
                    "cannot check out a git tree that contains git submodules ($(err.msg)). ",
                    "Packages with submodules cannot be added, only developed with `Pkg.develop`. ",
                    "To make the package addable, replace the submodules with their content (e.g. with `git subtree`) or use artifacts."
                )
            end
        end
    end
end

# libgit2 does not show the message the server sends with an authentication failure (#2701)
function auth_hint(err::LibGit2.GitError)
    auth_failed = err.code == LibGit2.Error.EAUTH ||
        (err.class == LibGit2.Error.HTTP && occursin(r"\b40[13]\b", err.msg))
    auth_failed || return ""
    return "\nAuthentication failed or access was denied. Note that GitHub and other hosts do not accept \
        account passwords for git over HTTPS: use a personal access token as the password, use an SSH URL, \
        or set `JULIA_PKG_USE_CLI_GIT=true` to use the `git` command line client and its credential helpers."
end

function clone(io::IO, url, source_path; @nospecialize(header::Union{Nothing, AbstractString} = nothing), credentials = nothing, isbare = false, depth::Integer = 0, kwargs...)
    url = String(url)::String
    source_path = String(source_path)::String
    @assert !isdir(source_path) || isempty(readdir(source_path))
    url = normalize_url(url)

    # Disable shallow clones for local repos (not supported) or if LibGit2 doesn't support it
    if depth > 0 && (is_local_repo(url) || !supports_shallow_clone())
        depth = 0
    end

    printpkgstyle(io, :Cloning, header === nothing ? "git-repo `$url`" : header)
    bar = MiniProgressBar(header = "Cloning:", color = Base.info_color())
    fancyprint = can_fancyprint(io)
    fancyprint && start_progress(io, bar)
    if credentials === nothing
        credentials = LibGit2.CachedCredentials()
    end
    return try
        if use_cli_git()
            args = ["--quiet"]
            depth > 0 && push!(args, "--depth=$depth")
            isbare && push!(args, "--bare")
            push!(args, url, source_path)
            cmd = `git clone $args`
            try
                run(pipeline(cmd; stdout = devnull))
            catch err
                Pkg.Types.pkgerror("The command $(cmd) failed, error: $err")
            end
            return LibGit2.GitRepo(source_path)
        else
            callbacks = if fancyprint
                LibGit2.Callbacks(
                    :transfer_progress => (
                        @cfunction(transfer_progress, Cint, (Ptr{LibGit2.TransferProgress}, Any)),
                        bar,
                    )
                )
            else
                LibGit2.Callbacks()
            end
            mkpath(source_path)
            # Only pass depth if shallow clones are supported and depth > 0
            if depth > 0
                try
                    # `LibGit2.clone` stores the credentials in `callbacks`, so pass a copy in case we retry
                    return LibGit2.clone(url, source_path; callbacks = copy(callbacks), credentials, isbare, depth, kwargs...)
                catch err
                    is_shallow_fallback_error(err) || rethrow()
                    @debug "Shallow clone of `$url` failed, retrying with a full clone" exception = err
                    rm(source_path; force = true, recursive = true)
                    mkpath(source_path)
                end
            end
            return LibGit2.clone(url, source_path; callbacks, credentials, isbare, kwargs...)
        end
    catch err
        rm(source_path; force = true, recursive = true)
        err isa LibGit2.GitError || err isa InterruptException || rethrow()
        if err isa InterruptException
            Pkg.Types.pkgerror("git clone of `$url` interrupted")
        elseif (err.class == LibGit2.Error.Net && err.code == LibGit2.Error.EINVALIDSPEC) ||
                (err.class == LibGit2.Error.Repository && err.code == LibGit2.Error.ENOTFOUND)
            Pkg.Types.pkgerror("git repository not found at `$(url)`: ($(err.msg))")
        else
            Pkg.Types.pkgerror("failed to clone from $(url): ($(err.msg))", auth_hint(err))
        end
    finally
        Base.shred!(credentials)
        fancyprint && end_progress(io, bar)
    end
end

function geturl(repo)
    return LibGit2.with(LibGit2.get(LibGit2.GitRemote, repo, "origin")) do remote
        LibGit2.url(remote)
    end
end

function fetch(io::IO, repo::LibGit2.GitRepo, @nospecialize(remoteurl::Union{Nothing, AbstractString} = nothing); @nospecialize(header::Union{Nothing, AbstractString} = nothing), credentials = nothing, refspecs::Vector{String} = [""], depth::Integer = 0, kwargs...)
    remoteurl = remoteurl === nothing ? geturl(repo) : String(remoteurl)::String

    # Disable shallow fetches for local repos (not supported) or if LibGit2 doesn't support it
    if depth > 0 && (is_local_repo(remoteurl) || !supports_shallow_clone())
        depth = 0
    end

    fancyprint = can_fancyprint(io)
    remoteurl = normalize_url(remoteurl)
    printpkgstyle(io, :Updating, header === nothing ? "git-repo `$remoteurl`" : header)
    bar = MiniProgressBar(header = "Fetching:", color = Base.info_color())
    callbacks = if fancyprint
        LibGit2.Callbacks(
            :transfer_progress => (
                @cfunction(transfer_progress, Cint, (Ptr{LibGit2.TransferProgress}, Any)),
                bar,
            )
        )
    else
        LibGit2.Callbacks()
    end
    fancyprint && start_progress(io, bar)
    if credentials === nothing
        credentials = LibGit2.CachedCredentials()
    end
    return try
        if use_cli_git()
            let remoteurl = remoteurl
                args = ["-C", LibGit2.path(repo), "fetch", "-q"]
                depth > 0 && push!(args, "--depth=$depth")
                push!(args, remoteurl, only(refspecs))
                cmd = `git $args`
                errbuf = IOBuffer()
                try
                    run(pipeline(cmd; stdout = devnull, stderr = errbuf))
                catch err
                    git_err = strip(String(take!(errbuf)))
                    msg = "The command $(cmd) failed, error: $err"
                    isempty(git_err) || (msg *= "\n$(git_err)")
                    Pkg.Types.pkgerror(msg)
                end
            end
        else
            # Only pass depth if shallow clones are supported and depth > 0
            if depth > 0
                try
                    # `LibGit2.fetch` stores the credentials in `callbacks`, so pass a copy in case we retry
                    return LibGit2.fetch(repo; remoteurl, callbacks = copy(callbacks), credentials, refspecs, depth, kwargs...)
                catch err
                    is_shallow_fallback_error(err) || rethrow()
                    @debug "Shallow fetch from `$remoteurl` failed, retrying with a full fetch" exception = err
                end
            end
            return LibGit2.fetch(repo; remoteurl, callbacks, credentials, refspecs, kwargs...)
        end
    catch err
        err isa LibGit2.GitError || rethrow()
        if (err.class == LibGit2.Error.Repository && err.code == LibGit2.Error.ERROR)
            Pkg.Types.pkgerror("Git repository not found at '$(remoteurl)': ($(err.msg))")
        else
            Pkg.Types.pkgerror("failed to fetch from $(remoteurl): ($(err.msg))", auth_hint(err))
        end
    finally
        Base.shred!(credentials)
        fancyprint && end_progress(io, bar)
    end
end


# This code gratefully adapted from https://github.com/simonbyrne/GitX.jl
@enum GitMode mode_dir = 0o040000 mode_normal = 0o100644 mode_executable = 0o100755 mode_symlink = 0o120000 mode_submodule = 0o160000
Base.string(mode::GitMode) = string(UInt32(mode); base = 8)
Base.print(io::IO, mode::GitMode) = print(io, string(mode))

function gitmode(path::AbstractString)
    # Windows doesn't deal with executable permissions in quite the same way,
    # `stat()` gives a different answer than we actually want, so we use
    # `isexecutable()` which uses `uv_fs_access()` internally.  On other
    # platforms however, we just want to check via `stat()`.
    function isexec(p)
        @static if Sys.iswindows()
            return Sys.isexecutable(p)
        end
        return !iszero(filemode(p) & 0o100)
    end
    if islink(path)
        return mode_symlink
    elseif isdir(path)
        return mode_dir
    elseif isexec(path)
        return mode_executable
    else
        return mode_normal
    end
end

"""
    blob_hash(HashType::Type, path::AbstractString)

Calculate the git blob hash of a given path.
"""
function blob_hash(::Type{HashType}, path::AbstractString) where {HashType}
    ctx = HashType()
    if islink(path)
        datalen = length(readlink(path))
    else
        datalen = filesize(path)
    end

    # First, the header
    SHA.update!(ctx, Vector{UInt8}("blob $(datalen)\0"))

    # Next, read data in in chunks of 4KB
    buff = Vector{UInt8}(undef, 4 * 1024)

    try
        if islink(path)
            update!(ctx, Vector{UInt8}(readlink(path)))
        else
            open(path, "r") do io
                while !eof(io)
                    num_read = readbytes!(io, buff)
                    update!(ctx, buff, num_read)
                end
            end
        end
    catch e
        if isa(e, InterruptException)
            rethrow(e)
        end
        @warn("Unable to open $(path) for hashing; git-tree-sha1 likely suspect")
    end

    # Finish it off and return the digest!
    return SHA.digest!(ctx)
end
blob_hash(path::AbstractString) = blob_hash(SHA1_CTX, path)

"""
    contains_files(root::AbstractString)

Helper function to determine whether a directory contains files; e.g. it is a
direct parent of a file or it contains some other directory that itself is a
direct parent of a file. This is used to exclude directories from tree hashing.
"""
function contains_files(path::AbstractString)
    st = lstat(path)
    ispath(st) || throw(ArgumentError("non-existent path: $(repr(path))"))
    isdir(st) || return isfile(st) || islink(st)
    for p in readdir(path)
        contains_files(joinpath(path, p)) && return true
    end
    return false
end


"""
    tree_hash(HashType::Type, root::AbstractString)

Calculate the git tree hash of a given path.
"""
function tree_hash(::Type{HashType}, root::AbstractString; debug_out::Union{IO, Nothing} = nothing, indent::Int = 0) where {HashType}
    entries = Tuple{String, Vector{UInt8}, GitMode}[]
    for f in sort(readdir(root; join = true); by = f -> gitmode(f) == mode_dir ? f * "/" : f)
        # Skip `.git` directories
        if basename(f) == ".git"
            continue
        end
        # Like git, skip special files (devices, FIFOs, sockets)
        st = lstat(f)
        isfile(st) || isdir(st) || islink(st) || continue

        filepath = abspath(f)
        mode = gitmode(filepath)
        if mode == mode_dir
            # If this directory contains no files, then skip it
            contains_files(filepath) || continue

            # Otherwise, hash it up!
            child_stream = nothing
            if debug_out !== nothing
                child_stream = IOBuffer()
            end
            hash = tree_hash(HashType, filepath; debug_out = child_stream, indent = indent + 1)
            if debug_out !== nothing
                indent_str = "| "^indent
                println(debug_out, "$(indent_str)+ [D] $(basename(filepath)) - $(bytes2hex(hash))")
                print(debug_out, String(take!(child_stream::IOBuffer)))
                println(debug_out, indent_str)
            end
        else
            hash = blob_hash(HashType, filepath)
            if debug_out !== nothing
                indent_str = "| "^indent
                mode_str = mode == mode_normal ? "F" : "X"
                println(debug_out, "$(indent_str)[$(mode_str)] $(basename(filepath)) - $(bytes2hex(hash))")
            end
        end
        push!(entries, (basename(filepath), hash, mode))
    end

    content_size = 0
    for (n, h, m) in entries
        content_size += ndigits(UInt32(m); base = 8) + 1 + sizeof(n) + 1 + sizeof(h)
    end

    # Return the hash of these entries
    ctx = HashType()
    SHA.update!(ctx, Vector{UInt8}("tree $(content_size)\0"))
    for (name, hash, mode) in entries
        SHA.update!(ctx, Vector{UInt8}("$(mode) $(name)\0"))
        SHA.update!(ctx, hash)
    end
    return SHA.digest!(ctx)
end
tree_hash(root::AbstractString; debug_out::Union{IO, Nothing} = nothing) = tree_hash(SHA.SHA1_CTX, root; debug_out)

# The name of the default branch of the remote at `url`, or `nothing` if it cannot be determined
function remote_default_branch(repo::LibGit2.GitRepo, url::AbstractString)
    url = normalize_url(url)
    if use_cli_git()
        out = try
            read(pipeline(`git -C $(LibGit2.path(repo)) ls-remote --symref $url HEAD`; stderr = devnull), String)
        catch
            return nothing
        end
        m = match(r"^ref: refs/heads/(\S+)\s+HEAD$"m, out)
        return m === nothing ? nothing : String(m[1])
    end
    credentials = LibGit2.CachedCredentials()
    return try
        LibGit2.with(LibGit2.GitRemoteAnon(repo, url)) do remote
            LibGit2.connect(remote, LibGit2.Consts.DIRECTION_FETCH; credentials)
            try
                branch = LibGit2.default_branch(remote)
                startswith(branch, "refs/heads/") ? String(chopprefix(branch, "refs/heads/")) : nothing
            finally
                LibGit2.disconnect(remote)
            end
        end
    catch err
        err isa LibGit2.GitError || rethrow()
        nothing
    finally
        Base.shred!(credentials)
    end
end

function check_valid_HEAD(repo)
    return try
        LibGit2.head(repo)
    catch err
        url = try
            geturl(repo)
        catch
            "(unknown url)"
        end
        Pkg.Types.pkgerror("invalid git HEAD in $url ($(err.msg))")
    end
end

function git_file_stream(repo::LibGit2.GitRepo, spec::String; fakeit::Bool = false)::IO
    blob = try
        LibGit2.GitBlob(repo, spec)
    catch err
        err isa LibGit2.GitError && err.code == LibGit2.Error.ENOTFOUND || rethrow()
        fakeit && return devnull
    end
    iob = IOBuffer(LibGit2.content(blob))
    close(blob)
    return iob
end

end # module
