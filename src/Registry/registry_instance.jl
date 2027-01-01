using Base: UUID, SHA1
using TOML
using Dates
using Tar
import Mmap
import SHA
using ..Versions: VersionSpec, VersionRange

# The content of a registry is assumed to be constant during the
# lifetime of a `Registry`. Create a new `Registry` if you want to have
# a new view on the current registry.

function to_tar_path_format(file::AbstractString)
    @static if Sys.iswindows()
        file = replace(file, "\\" => "/")
    end
    return file
end

# See loading.jl
const TOML_CACHE = Base.TOMLCache(Base.TOML.Parser{Dates}())
const TOML_LOCK = ReentrantLock()
_parsefile(toml_file::AbstractString) = Base.parsed_toml(toml_file, TOML_CACHE, TOML_LOCK)
function parsefile(in_memory_registry::Union{Dict, Nothing}, folder::AbstractString, file::AbstractString)
    if in_memory_registry === nothing
        return _parsefile(joinpath(folder, file))
    else
        content = in_memory_registry[to_tar_path_format(file)]
        parser = Base.TOML.Parser{Dates}(content; filepath = file)
        return Base.TOML.parse(parser)
    end
end

custom_isfile(in_memory_registry::Union{Dict, Nothing}, folder::AbstractString, file::AbstractString) =
    in_memory_registry === nothing ? isfile(joinpath(folder, file)) : haskey(in_memory_registry, to_tar_path_format(file))

# Info about each version of a package
mutable struct VersionInfo
    const git_tree_sha1::Base.SHA1
    const yanked::Bool
end

# This is the information that exists in e.g. General/A/ACME
struct PkgInfo
    # Package.toml:
    repo::Union{String, Nothing}
    subdir::Union{String, Nothing}

    # Package.toml [metadata.deprecated]:
    deprecated::Union{Dict{String, Any}, Nothing}

    # Versions.toml:
    version_info::Dict{VersionNumber, VersionInfo}

    # Deps.toml - which dependencies exist
    deps::Dict{VersionRange, Set{UUID}}

    # Compat.toml - version constraints on deps
    compat::Dict{VersionRange, Dict{UUID, VersionSpec}}

    # WeakDeps.toml - which weak dependencies exist
    weak_deps::Dict{VersionRange, Set{UUID}}

    # WeakCompat.toml - version constraints on weak deps
    weak_compat::Dict{VersionRange, Dict{UUID, VersionSpec}}
end

isyanked(pkg::PkgInfo, v::VersionNumber) = pkg.version_info[v].yanked
treehash(pkg::PkgInfo, v::VersionNumber) = pkg.version_info[v].git_tree_sha1
isdeprecated(pkg::PkgInfo) = pkg.deprecated !== nothing

const JULIA_UUID = UUID("1222c4b2-2114-5bfd-aeef-88e4692bbb3e")


mutable struct PkgEntry
    # Registry.toml:
    const path::String
    const registry_path::String
    const name::String
    const uuid::UUID

    # Index of this package's record in the on-disk registry cache (0 if none)
    const cache_idx::Int

    # Version.toml / (Compat.toml / Deps.toml):
    info::PkgInfo # lazily initialized

    PkgEntry(path, registry_path, name, uuid, cache_idx::Int = 0) = new(path, registry_path, name, uuid, cache_idx #= undef =#)
end

# Helper to load deps data from Deps.toml or WeakDeps.toml
# Returns Dict{VersionRange, Set{UUID}} - just lists which deps exist
function load_deps_data(deps_data_toml::Dict{String, Any}, name_to_uuid)
    deps = Dict{VersionRange, Set{UUID}}()
    for (v, data) in deps_data_toml
        data = data::Dict{String, Any}
        vr = VersionRange(v)
        d = Set{UUID}()
        for (dep, uuid_str) in data
            uuid_val = UUID(uuid_str::String)
            push!(d, uuid_val)
            name_to_uuid[dep] = uuid_val
        end
        deps[vr] = d
    end
    return deps
end

# Helper to load compat data from Compat.toml or WeakCompat.toml
function load_compat_data(compat_data_toml::Dict{String, Any}, name_to_uuid)
    compat = Dict{VersionRange, Dict{UUID, VersionSpec}}()
    for (v, data) in compat_data_toml
        data = data::Dict{String, Any}
        vr = VersionRange(v)
        d = Dict{UUID, VersionSpec}()
        for (dep, vr_dep::Union{String, Vector{String}}) in data
            d[name_to_uuid[dep]] = VersionSpec(vr_dep)
        end
        compat[vr] = d
    end
    return compat
end

# Helper function to query just the dependencies (without compat specs) for a version
# Returns Set{UUID} of all dependencies (both strong and weak) for the given version
function query_deps_for_version(
        deps_compressed::Dict{VersionRange, Set{UUID}},
        weak_deps_compressed::Dict{VersionRange, Set{UUID}},
        version::VersionNumber
    )::Set{UUID}
    result = Set{UUID}()
    for compressed in (deps_compressed, weak_deps_compressed)
        for (vrange, deps_set) in compressed
            if version in vrange
                union!(result, deps_set)
            end
        end
    end
    return result
end

# Helper function to query deps for a specific version from multi-registry maps
# Only queries a registry if the version actually exists in that registry, so that
# a registry's deps ranges are never applied to versions it does not contain
function query_deps_for_version(
        deps_map::Dict{UUID, Vector{Dict{VersionRange, Set{UUID}}}},
        weak_deps_map::Dict{UUID, Vector{Dict{VersionRange, Set{UUID}}}},
        versions_per_registry_map::Dict{UUID, Vector{Set{VersionNumber}}},
        uuid::UUID,
        version::VersionNumber
    )::Set{UUID}
    result = Set{UUID}()
    deps_list = get(Vector{Dict{VersionRange, Set{UUID}}}, deps_map, uuid)
    weak_deps_list = get(Vector{Dict{VersionRange, Set{UUID}}}, weak_deps_map, uuid)
    versions_per_registry = get(Vector{Set{VersionNumber}}, versions_per_registry_map, uuid)

    # Query each registry's data
    for i in eachindex(deps_list)
        version in versions_per_registry[i] || continue
        deps_compressed = deps_list[i]
        weak_deps_compressed = weak_deps_list[i]
        union!(result, query_deps_for_version(deps_compressed, weak_deps_compressed, version))
    end

    return result
end

# Helper function to query compressed compat data from PkgInfo
# Convenience wrapper that uses PkgInfo's compressed data directly
# Returns Dict{UUID, VersionSpec} if target_uuid is nothing
# Returns Union{VersionSpec, Nothing} if target_uuid is provided
function query_compat_for_version(
        pkg_info::PkgInfo,
        version::VersionNumber,
        target_uuid::Union{UUID, Nothing} = nothing
    )
    return query_compat_for_version(pkg_info.deps, pkg_info.compat, pkg_info.weak_deps, pkg_info.weak_compat, version, target_uuid)
end

# Mutating helper function to query compressed compat data for a specific version
# Merges deps (which dependencies exist) with compat (version constraints on those deps)
# Dependencies without explicit compat entries get VersionSpec() (any version)
# Includes both strong and weak dependencies
# If target_uuid is provided, only includes that UUID if it exists
# The result dictionary is emptied before populating
function query_compat_for_version!(
        result::Dict{UUID, VersionSpec},
        deps_compressed::Dict{VersionRange, Set{UUID}},
        compat_compressed::Dict{VersionRange, Dict{UUID, VersionSpec}},
        weak_deps_compressed::Dict{VersionRange, Set{UUID}},
        weak_compat_compressed::Dict{VersionRange, Dict{UUID, VersionSpec}},
        version::VersionNumber,
        target_uuid::Union{UUID, Nothing} = nothing
    )
    empty!(result)

    for deps_dict in (deps_compressed, weak_deps_compressed)
        for (vrange, deps_set) in deps_dict
            if version in vrange
                for dep_uuid in deps_set
                    if target_uuid === nothing || dep_uuid == target_uuid
                        result[dep_uuid] = VersionSpec()  # Default: any version
                    end
                end
            end
        end
    end

    # Override with explicit compat specs from regular and weak compat
    for compat_dict in (compat_compressed, weak_compat_compressed)
        for (vrange, compat_entries) in compat_dict
            if version in vrange
                for (dep_uuid, vspec) in compat_entries
                    if target_uuid === nothing || dep_uuid == target_uuid
                        result[dep_uuid] = vspec
                    end
                end
            end
        end
    end

    return nothing
end

# Non-mutating wrapper for backwards compatibility
# If target_uuid is provided, returns VersionSpec or nothing for that specific UUID
# If target_uuid is nothing, returns Dict{UUID, VersionSpec} for all dependencies
function query_compat_for_version(
        deps_compressed::Dict{VersionRange, Set{UUID}},
        compat_compressed::Dict{VersionRange, Dict{UUID, VersionSpec}},
        weak_deps_compressed::Dict{VersionRange, Set{UUID}},
        weak_compat_compressed::Dict{VersionRange, Dict{UUID, VersionSpec}},
        version::VersionNumber,
        target_uuid::Union{UUID, Nothing} = nothing
    )
    result = Dict{UUID, VersionSpec}()
    query_compat_for_version!(result, deps_compressed, compat_compressed, weak_deps_compressed, weak_compat_compressed, version, target_uuid)

    # If a specific UUID was requested, return just its VersionSpec (or nothing)
    if target_uuid !== nothing
        return get(result, target_uuid, nothing)
    end

    return result
end

# Helper to check if a UUID is in the weak deps for a specific version
function is_weak_dep(
        weak_compressed::Dict{VersionRange, Set{UUID}},
        version::VersionNumber,
        dep_uuid::UUID
    )::Bool
    for (vrange, weak_set) in weak_compressed
        if version in vrange && (dep_uuid in weak_set)
            return true
        end
    end
    return false
end

# Query compat across multiple registries, only using the registries that have the version.
# A dependency's compat is the intersection of what those registries say.
function query_compat_for_version_multi_registry!(
        result::Dict{UUID, VersionSpec},
        reg_result::Dict{UUID, VersionSpec},
        deps_list::Vector{Dict{VersionRange, Set{UUID}}},
        compat_list::Vector{Dict{VersionRange, Dict{UUID, VersionSpec}}},
        weak_deps_list::Vector{Dict{VersionRange, Set{UUID}}},
        weak_compat_list::Vector{Dict{VersionRange, Dict{UUID, VersionSpec}}},
        versions_per_registry::Vector{Set{VersionNumber}},
        version::VersionNumber
    )
    empty!(result)

    # Query each registry's data separately
    for i in eachindex(deps_list)
        # CRITICAL: Only query this registry if the version exists in it!
        if !(version in versions_per_registry[i])
            continue
        end

        reg_deps = deps_list[i]
        reg_compat = compat_list[i]
        reg_weak_deps = weak_deps_list[i]
        reg_weak_compat = weak_compat_list[i]

        # Use the mutating query function to avoid allocation
        query_compat_for_version!(reg_result, reg_deps, reg_compat, reg_weak_deps, reg_weak_compat, version)

        # Registries can disagree on compat for the same version (e.g. a retroactive
        # compat fix that a mirror lacks), so every registry's bound applies
        for (uuid, vspec) in reg_result
            result[uuid] = haskey(result, uuid) ? result[uuid] ∩ vspec : vspec
        end
    end

    return nothing
end

# Validate that no version ranges overlap for the same dependency
# This enforces the registry invariant that each dependency should be specified
# at most once for any given version
# Works with any collection type (Set, Dict, etc.) and any key type (UUID, String, etc.)
function validate_no_overlapping_ranges(
        compressed::Dict{VersionRange, T},
        versions::Vector{VersionNumber},
        pkg_name::String,
        data_type::String, # "Deps", "WeakDeps", "Compat", or "WeakCompat"
        name_to_uuid::Dict{String, UUID}
    ) where {T}
    # Build inverse mapping for better error messages
    uuid_to_name = Dict{UUID, String}(uuid => name for (name, uuid) in name_to_uuid)

    # For each version, check that no dependency UUID appears in multiple ranges
    for v in versions
        seen_deps = Dict{UUID, VersionRange}()
        for (vrange, dep_collection) in compressed
            if v in vrange
                # Works for both Set{UUID} (iterate directly) and Dict{UUID,...} (iterate keys)
                for dep_uuid in (dep_collection isa AbstractDict ? keys(dep_collection) : dep_collection)
                    if haskey(seen_deps, dep_uuid)
                        dep_name = get(uuid_to_name, dep_uuid, string(dep_uuid))
                        error(
                            "Overlapping ranges for dependency $(dep_name) in $(pkg_name) $(data_type).toml: " *
                                "version $v is covered by both $(seen_deps[dep_uuid]) and $(vrange)"
                        )
                    end
                    seen_deps[dep_uuid] = vrange
                end
            end
        end
    end
    return
end

# Simplified tarball reader without path tracking overhead
function read_tarball_simple(
        callback::Function,
        predicate::Function,
        tar::IO;
        buf::Vector{UInt8} = Vector{UInt8}(undef, Tar.DEFAULT_BUFFER_SIZE),
    )
    globals = Dict{String, String}()
    while !eof(tar)
        hdr = Tar.read_header(tar, globals = globals, buf = buf)
        hdr === nothing && break
        predicate(hdr)::Bool || continue
        Tar.check_header(hdr)
        before = applicable(position, tar) ? position(tar) : 0
        callback(hdr)
        applicable(position, tar) || continue
        advanced = position(tar) - before
        expected = Tar.round_up(hdr.size)
        advanced == expected ||
            error("callback read $advanced bytes instead of $expected")
    end
    return
end

function uncompress_registry(compressed_tar::AbstractString)
    if !isfile(compressed_tar)
        error("$(repr(compressed_tar)): No such file")
    end
    data = Dict{String, String}()
    buf = Vector{UInt8}(undef, Tar.DEFAULT_BUFFER_SIZE)
    io = IOBuffer()
    open(get_extract_cmd(compressed_tar)) do tar
        read_tarball_simple(x -> true, tar; buf = buf) do hdr
            Tar.read_data(tar, io; size = hdr.size, buf = buf)
            data[hdr.path] = String(take!(io))
        end
    end
    return data
end

function git_blob_hash(content::String)
    ctx = SHA.SHA1_CTX()
    SHA.update!(ctx, codeunits("blob $(sizeof(content))\0"))
    SHA.update!(ctx, codeunits(content))
    return SHA.digest!(ctx)
end

# Like `uncompress_registry`, but also computes the git tree hash of the tarball as
# `Tar.tree_hash` does, in the same pass. Returns the files and the hash, or `nothing`
# instead of the hash if the tarball has entries other than files and directories.
function uncompress_registry_tree_hash(compressed_tar::AbstractString)
    data = Dict{String, String}()
    buf = Vector{UInt8}(undef, Tar.DEFAULT_BUFFER_SIZE)
    io = IOBuffer()
    tree = Tar.GitTree()
    supported = Ref(true)
    open(get_extract_cmd(compressed_tar)) do tar
        read_tarball_simple(x -> true, tar; buf = buf) do hdr
            Tar.read_data(tar, io; size = hdr.size, buf = buf)
            content = data[hdr.path] = String(take!(io))
            # mirrors `Tar.git_tree_hash`
            parts = filter!(part -> !isempty(part) && part != ".", split(hdr.path, '/'))
            isempty(parts) && return
            name = pop!(parts)
            node = tree
            for part in parts
                child = get(node.children, part, nothing)
                if !(child isa Tar.GitTree)
                    child = node.children[part] = Tar.GitTree()
                end
                node = child
            end
            if hdr.type == :directory
                if !(get(node.children, name, nothing) isa Tar.GitTree)
                    node.children[name] = Tar.GitTree()
                end
            elseif hdr.type == :file
                mode = iszero(hdr.mode & 0o100) ? "100644" : "100755"
                node.children[name] = Tar.GitLeaf(mode, git_blob_hash(content))
            else
                supported[] = false
            end
        end
    end
    supported[] || return data, nothing
    return data, SHA1(Tar.hash_git_tree(tree, SHA.SHA1_CTX)[end])
end


###
### On-disk cache of a compressed (tarball) registry
###
# Reading the registry tarball means decompressing it and walking ~75k tar
# entries on every Julia session that touches the registry. Instead, the
# uncompressed contents are cached once in a single file with a per-package
# index, which is memory mapped (read into memory on Windows) so that a session
# only pays for the packages it touches.
#
# Layout (all integers little-endian UInt32 unless noted):
#   0   magic "JLREGC\0\0" (8 bytes)
#   8   format version
#   12  npkgs
#   16  git-tree-sha1 of the registry (20 bytes)
#   36  4 × (offset, length) of the registry name, uuid, repo, description
#   68  npkgs records of RECORD_SIZE bytes:
#         uuid (16 bytes), (offset, length) of name, path and each of PKG_FILES
#   ..  blob of string data referenced by the offsets above (offset from file start)
# A length of typemax(UInt32) marks a missing string/file.
#
# Cache files are named by the registry's tree hash and never overwritten.

const CACHE_MAGIC = b"JLREGC\0\0"
const CACHE_VERSION = UInt32(1)
const CACHE_MISSING = typemax(UInt32)
const PKG_FILES = ("Package.toml", "Versions.toml", "Deps.toml", "WeakDeps.toml", "Compat.toml", "WeakCompat.toml")
const CACHE_HEADER_SIZE = 36 + 4 * 8
const RECORD_SIZE = 16 + 8 * (2 + length(PKG_FILES))

struct RegistryCache
    data::Vector{UInt8} # file contents (memory mapped, except on Windows)
    npkgs::Int
end

registry_cache_enabled() = Base.get_bool_env("JULIA_PKG_REGISTRY_CACHE", true)
registry_cache_dir(compressed_tar::AbstractString) = joinpath(dirname(compressed_tar), ".cache")
function registry_cache_name(compressed_tar::AbstractString)
    name = basename(compressed_tar)
    for suffix in (".tar.gz", ".tar.zst", ".tar.bz2", ".tar.xz", ".tar.lz4")
        endswith(name, suffix) && return chopsuffix(name, suffix)
    end
    return splitext(name)[1]
end
function registry_cache_path(compressed_tar::AbstractString, tree_hash::SHA1)
    name = registry_cache_name(compressed_tar)
    return joinpath(registry_cache_dir(compressed_tar), "$(name)-$(tree_hash).v$(CACHE_VERSION).bin")
end

function is_registry_cache_file(file::AbstractString, compressed_tar::AbstractString)
    name = basename(file)
    prefix = registry_cache_name(compressed_tar) * "-"
    suffix = ".v$(CACHE_VERSION).bin"
    startswith(name, prefix) && endswith(name, suffix) || return false
    hash = chopsuffix(chopprefix(name, prefix), suffix)
    return ncodeunits(hash) == 40 && all(c -> '0' <= c <= '9' || 'a' <= c <= 'f', hash)
end

function is_registry_cache_temp(file::AbstractString, compressed_tar::AbstractString)
    parts = split(basename(file), ".tmp-"; limit = 2)
    return length(parts) == 2 && is_registry_cache_file(first(parts), compressed_tar)
end

@inline function _cache_u32(c::RegistryCache, off::Int)
    data = c.data
    @boundscheck checkbounds(data, off + 4)
    return GC.@preserve data unsafe_load(Ptr{UInt32}(pointer(data, off + 1)))
end
function _cache_string(c::RegistryCache, off::Int)
    soff, slen = _cache_u32(c, off), _cache_u32(c, off + 4)
    slen == CACHE_MISSING && return nothing
    data = c.data
    checkbounds(data, Int(soff) + Int(slen))
    return GC.@preserve data unsafe_string(pointer(data, Int(soff) + 1), Int(slen))
end
cache_header_string(c::RegistryCache, i::Int) = _cache_string(c, 36 + 8 * (i - 1))
record_offset(idx::Int) = CACHE_HEADER_SIZE + RECORD_SIZE * (idx - 1)
function cache_pkg_uuid(c::RegistryCache, idx::Int)
    off = record_offset(idx)
    data = c.data
    checkbounds(data, off + 16)
    return UUID(GC.@preserve data unsafe_load(Ptr{UInt128}(pointer(data, off + 1))))
end
cache_pkg_name(c::RegistryCache, idx::Int) = _cache_string(c, record_offset(idx) + 16)::String
cache_pkg_path(c::RegistryCache, idx::Int) = _cache_string(c, record_offset(idx) + 24)::String
# `fileno` indexes into `PKG_FILES`
cache_pkg_file(c::RegistryCache, idx::Int, fileno::Int) = _cache_string(c, record_offset(idx) + 32 + 8 * (fileno - 1))

function cache_string_isvalid(c::RegistryCache, off::Int, blob_start::Int; required::Bool = false)
    soff, slen = _cache_u32(c, off), _cache_u32(c, off + 4)
    slen == CACHE_MISSING && return !required
    required && iszero(slen) && return false
    return UInt64(soff) >= UInt64(blob_start) &&
        UInt64(soff) + UInt64(slen) <= UInt64(length(c.data))
end

function validate_registry_cache(c::RegistryCache)
    blob_start = CACHE_HEADER_SIZE + RECORD_SIZE * c.npkgs
    # Registry name and UUID are required; repo and description are optional.
    cache_string_isvalid(c, 36, blob_start; required = true) || return false
    cache_string_isvalid(c, 44, blob_start; required = true) || return false
    cache_string_isvalid(c, 52, blob_start) || return false
    cache_string_isvalid(c, 60, blob_start) || return false
    for idx in 1:c.npkgs
        off = record_offset(idx)
        # Package name and path are required; package metadata files may be absent.
        cache_string_isvalid(c, off + 16, blob_start; required = true) || return false
        cache_string_isvalid(c, off + 24, blob_start; required = true) || return false
        for fileno in eachindex(PKG_FILES)
            cache_string_isvalid(c, off + 32 + 8 * (fileno - 1), blob_start) || return false
        end
    end
    return true
end

function load_registry_cache(path::AbstractString, tree_hash::SHA1)
    isfile(path) || return nothing
    data = try
        open(path) do io
            if Sys.iswindows()
                # A mapped file can neither be removed nor replaced on Windows, which would
                # break `registry rm`, registry updates and removing the registries directory.
                read(io)
            else
                Mmap.mmap(io, Vector{UInt8}, filesize(io); grow = false, shared = false)
            end
        end
    catch err
        err isa InterruptException && rethrow()
        @debug "Failed to read registry cache" path exception = (err, catch_backtrace())
        return nothing
    end
    length(data) >= CACHE_HEADER_SIZE || return nothing
    c = RegistryCache(data, 0)
    view(data, 1:8) == CACHE_MAGIC || return nothing
    _cache_u32(c, 8) == CACHE_VERSION || return nothing
    npkgs_u32 = _cache_u32(c, 12)
    all(i -> data[16 + i] == tree_hash.bytes[i], 1:20) || return nothing
    UInt64(CACHE_HEADER_SIZE) + UInt64(RECORD_SIZE) * UInt64(npkgs_u32) <= UInt64(length(data)) || return nothing
    npkgs = Int(npkgs_u32) # safe after checking that all records fit in the vector
    c = RegistryCache(data, npkgs)
    validate_registry_cache(c) || return nothing
    return c
end

function write_registry_cache(io::IO, files::Dict{String, String}, tree_hash::SHA1)
    d = Base.TOML.parse(Base.TOML.Parser{Dates}(files["Registry.toml"]; filepath = "Registry.toml"))
    pkgs = d["packages"]::Dict{String, Any}
    npkgs = length(pkgs)
    # The blob holds (almost) all files, so reserve their total size up front.
    blob = IOBuffer(; sizehint = sum(sizeof, values(files); init = 0))
    blob_start = CACHE_HEADER_SIZE + RECORD_SIZE * npkgs
    # Everything after the first 36 bytes of the header is a sequence of UInt32s
    words = UInt32[]
    sizehint!(words, (blob_start - 36) ÷ 4)
    # appends the (offset, length) pair for `str` to `words`
    function put!(str::Union{String, Nothing})
        if str === nothing
            push!(words, UInt32(0), CACHE_MISSING)
        else
            push!(words, UInt32(blob_start + position(blob)), UInt32(sizeof(str)))
            write(blob, str)
        end
        return
    end
    for key in ("name", "uuid", "repo", "description")
        put!(get(d, key, nothing)::Union{String, Nothing})
    end
    for (uuid, info) in pkgs
        info::Dict{String, Any}
        name = info["name"]::String
        path = info["path"]::String
        uuid_value = UUID(uuid::String).value
        for i in 0:3
            push!(words, (uuid_value >> (32 * i)) % UInt32)
        end
        put!(name)
        put!(path)
        for file in PKG_FILES
            put!(get(files, path * "/" * file, nothing))
        end
    end
    @assert 36 + 4 * length(words) == blob_start
    write(io, CACHE_MAGIC, CACHE_VERSION, UInt32(npkgs), Ref(tree_hash.bytes))
    write(io, words)
    write(io, take!(blob))
    return
end

function fsync_registry_cache(io::IOStream)
    flush(io)
    result = @static if Sys.iswindows()
        ccall(:_commit, Cint, (Cint,), fd(io))
    else
        ccall(:fsync, Cint, (Cint,), fd(io))
    end
    Base.systemerror("unable to sync registry cache", result != 0)
    return
end

function build_registry_cache(
        compressed_tar::AbstractString, tree_hash::SHA1, cache_path::AbstractString;
        files::Dict{String, String} = uncompress_registry(compressed_tar)
    )
    cache_dir = dirname(cache_path)
    mkpath(cache_dir)
    tmp = cache_path * ".tmp-$(getpid())-$(time_ns())"
    try
        open(tmp, "w") do io
            write_registry_cache(io, files, tree_hash)
            fsync_registry_cache(io)
        end
        # `rename` publishes the complete cache atomically on platforms where replacement
        # is supported. The per-registry pid lock prevents replacement on Windows.
        Base.Filesystem.rename(tmp, cache_path)
    finally
        Base.rm(tmp; force = true)
    end
    # Remove caches for older tree hashes and temporary files of this format version.
    for f in readdir(cache_dir; join = true)
        (
            (is_registry_cache_file(f, compressed_tar) && f != cache_path) ||
                is_registry_cache_temp(f, compressed_tar)
        ) || continue
        try
            Base.rm(f; force = true)
        catch err
            err isa InterruptException && rethrow()
            @debug "Failed to remove stale registry cache" f exception = (err, catch_backtrace())
        end
    end
    return
end

# Remove all cache files for the registry stored in `compressed_tar`
function remove_registry_cache(compressed_tar::AbstractString)
    cache_dir = registry_cache_dir(compressed_tar)
    isdir(cache_dir) || return
    try
        for f in readdir(cache_dir; join = true)
            (is_registry_cache_file(f, compressed_tar) || is_registry_cache_temp(f, compressed_tar)) &&
                Base.rm(f; force = true)
        end
        isempty(readdir(cache_dir)) && Base.rm(cache_dir)
    catch err
        err isa InterruptException && rethrow()
        @debug "Failed to remove registry cache" cache_dir exception = (err, catch_backtrace())
    end
    return
end

# Returns a `RegistryCache` for the tarball, building it if necessary, or
# `nothing` if the cache cannot be created (e.g. read-only depot). `files` are
# the contents of the tarball, if the caller has already read them.
function load_or_build_registry_cache(
        compressed_tar::AbstractString, tree_hash::SHA1;
        files::Union{Dict{String, String}, Nothing} = nothing
    )
    registry_cache_enabled() || return nothing
    cache_path = registry_cache_path(compressed_tar, tree_hash)
    cache = load_registry_cache(cache_path, tree_hash)
    cache === nothing || return cache
    try
        cache_dir = dirname(cache_path)
        mkpath(cache_dir)
        lock_path = joinpath(cache_dir, ".$(registry_cache_name(compressed_tar)).pid")
        cache = FileWatching.mkpidlock(lock_path, stale_age = 10) do
            # Another process may have built the cache while we waited for the lock.
            locked_cache = load_registry_cache(cache_path, tree_hash)
            locked_cache === nothing || return locked_cache
            # Invalid caches must be removed because the name is content-addressed and
            # would otherwise remain broken across Julia sessions.
            Base.rm(cache_path; force = true)
            if files === nothing
                build_registry_cache(compressed_tar, tree_hash, cache_path)
            else
                build_registry_cache(compressed_tar, tree_hash, cache_path; files)
            end
            return load_registry_cache(cache_path, tree_hash)
        end
    catch err
        err isa InterruptException && rethrow()
        # Another process may have built the cache in the meantime; that one is as good as ours
        cache = load_registry_cache(cache_path, tree_hash)
        cache === nothing && @debug "Failed to build registry cache" cache_path exception = (err, catch_backtrace())
        return cache
    end
    return cache
end

mutable struct RegistryInstance
    path::String
    tree_info::Union{Base.SHA1, Nothing}
    compressed_file::Union{String, Nothing}
    const load_lock::ReentrantLock # Lock for thread-safe lazy loading

    # Lazily loaded fields
    name::String
    uuid::UUID
    repo::Union{String, Nothing}
    description::Union{String, Nothing}
    pkgs::Dict{UUID, PkgEntry}
    in_memory_registry::Union{Nothing, Dict{String, String}}
    cache::Union{Nothing, RegistryCache}
    # various caches
    name_to_uuids::Dict{String, Vector{UUID}}

    # Inner constructor for lazy loading - leaves fields undefined
    function RegistryInstance(path::String, tree_info::Union{Base.SHA1, Nothing}, compressed_file::Union{String, Nothing})
        return new(path, tree_info, compressed_file, ReentrantLock())
    end

    # Full constructor for when all fields are known
    function RegistryInstance(
            path::String, tree_info::Union{Base.SHA1, Nothing}, compressed_file::Union{String, Nothing},
            name::String, uuid::UUID, repo::Union{String, Nothing}, description::Union{String, Nothing},
            pkgs::Dict{UUID, PkgEntry}, in_memory_registry::Union{Nothing, Dict{String, String}},
            name_to_uuids::Dict{String, Vector{UUID}}
        )
        return new(path, tree_info, compressed_file, ReentrantLock(), name, uuid, repo, description, pkgs, in_memory_registry, nothing, name_to_uuids)
    end
end

const REGISTRY_CACHE = Dict{String, Tuple{Base.SHA1, Bool, RegistryInstance}}()

# Parse the `fileno`th file of `PKG_FILES` for `pkg`, or return `nothing` if it does not exist
function parse_pkg_file(registry::RegistryInstance, pkg::PkgEntry, fileno::Int)
    filename = PKG_FILES[fileno]
    cache = registry.cache
    if cache !== nothing
        content = cache_pkg_file(cache, pkg.cache_idx, fileno)
        content === nothing && return nothing
        parser = Base.TOML.Parser{Dates}(content; filepath = joinpath(pkg.path, filename))
        return Base.TOML.parse(parser)
    end
    in_memory_registry = registry.in_memory_registry
    file = joinpath(pkg.path, filename)
    custom_isfile(in_memory_registry, pkg.registry_path, file) || return nothing
    return parsefile(in_memory_registry, pkg.registry_path, file)
end

function init_package_info!(registry::RegistryInstance, pkg::PkgEntry)
    # Thread-safe lazy loading with double-check pattern
    # Use the registry's load_lock to protect lazy loading of package info
    return @lock registry.load_lock begin
        # Double-check: if another thread loaded while we were waiting for the lock
        isdefined(pkg, :info) && return pkg.info

        path = pkg.registry_path
        in_memory_registry = registry.in_memory_registry

        d_p = something(parse_pkg_file(registry, pkg, 1), Dict{String, Any}())
        name = d_p["name"]::String
        name != pkg.name && error("inconsistent name in Registry.toml ($(name)) and Package.toml ($(pkg.name)) for pkg at $(path)")
        repo = get(d_p, "repo", nothing)::Union{Nothing, String}
        subdir = get(d_p, "subdir", nothing)::Union{Nothing, String}

        # The presence of a [metadata.deprecated] table indicates the package is deprecated
        # We store the raw table to allow other tools to use the metadata
        metadata = get(d_p, "metadata", nothing)::Union{Nothing, Dict{String, Any}}
        deprecated = metadata !== nothing ? get(metadata, "deprecated", nothing)::Union{Nothing, Dict{String, Any}} : nothing

        # Versions.toml
        d_v = something(parse_pkg_file(registry, pkg, 2), Dict{String, Any}())
        version_info = Dict{VersionNumber, VersionInfo}()
        sizehint!(version_info, length(d_v))
        for (k, v) in d_v
            v = v::Dict{String, Any}
            version_info[VersionNumber(k)] = VersionInfo(SHA1(v["git-tree-sha1"]::String), get(v, "yanked", false)::Bool)
        end

        # Deps.toml (load first to build name -> UUID mapping)
        name_to_uuid = Dict{String, UUID}()
        deps = load_deps_data(something(parse_pkg_file(registry, pkg, 3), Dict{String, Any}()), name_to_uuid)
        # All packages depend on julia
        deps[VersionRange()] = Set([JULIA_UUID])
        name_to_uuid["julia"] = JULIA_UUID

        # WeakDeps.toml (load to extend name -> UUID mapping)
        weak_deps = load_deps_data(something(parse_pkg_file(registry, pkg, 4), Dict{String, Any}()), name_to_uuid)

        # Compat.toml (convert names to UUIDs using the mapping)
        compat = load_compat_data(something(parse_pkg_file(registry, pkg, 5), Dict{String, Any}()), name_to_uuid)

        # WeakCompat.toml (convert names to UUIDs using the mapping)
        weak_compat = load_compat_data(something(parse_pkg_file(registry, pkg, 6), Dict{String, Any}()), name_to_uuid)

        #=
        # These validations are a bit too expensive
        # RegistryTools does this already: https://github.com/JuliaRegistries/RegistryTools.jl/blob/b5ff4d541b0aad2261ac21416113cee9718e28b3/src/Compress.jl#L64
        # Validate that no ranges overlap for the same dependency (registry invariant)
        versions_list = sort!(collect(keys(version_info)))
        if !isempty(deps)
            validate_no_overlapping_ranges(deps, versions_list, pkg.name, "Deps", name_to_uuid)
        end
        if !isempty(weak_deps)
            validate_no_overlapping_ranges(weak_deps, versions_list, pkg.name, "WeakDeps", name_to_uuid)
        end
        if !isempty(compat)
            validate_no_overlapping_ranges(compat, versions_list, pkg.name, "Compat", name_to_uuid)
        end
        if !isempty(weak_compat)
            validate_no_overlapping_ranges(weak_compat, versions_list, pkg.name, "WeakCompat", name_to_uuid)
        end
        =#

        @assert !isdefined(pkg, :info)
        pkg.info = PkgInfo(repo, subdir, deprecated, version_info, deps, compat, weak_deps, weak_compat)

        # Free memory: delete the package's files from in_memory_registry since we've fully parsed them
        if in_memory_registry !== nothing
            for filename in PKG_FILES
                delete!(in_memory_registry, to_tar_path_format(joinpath(pkg.path, filename)))
            end
        end

        return pkg.info
    end
end

registry_info(registry::RegistryInstance, pkg::PkgEntry) = init_package_info!(registry, pkg)

@noinline function _ensure_registry_loaded_slow!(r::RegistryInstance)
    return @lock r.load_lock begin
        # Double-check pattern: if another thread loaded while we were waiting for the lock
        isdefined(r, :pkgs) && return r

        compressed_file = getfield(r, :compressed_file)
        tree_info = getfield(r, :tree_info)
        r.cache = nothing
        r.in_memory_registry = nothing
        if compressed_file !== nothing
            compressed_tar = joinpath(dirname(getfield(r, :path)), compressed_file)
            if tree_info !== nothing
                r.cache = load_or_build_registry_cache(compressed_tar, tree_info)
            end
            if r.cache === nothing
                r.in_memory_registry = try
                    uncompress_registry(compressed_tar)
                catch err
                    err isa InterruptException && rethrow()
                    reg_toml = getfield(r, :path)
                    Pkg.Types.pkgerror(
                        "failed to read the registry tarball `$(compressed_tar)`, it may be corrupt: ",
                        sprint(showerror, err), ". Remove the registry with ",
                        "`Pkg.Registry.rm(\"$(registry_name(r))\")`, or by deleting `$(compressed_tar)` ",
                        "and `$(reg_toml)`, and add it again with `Pkg.Registry.add`."
                    )
                end
            end
        end

        cache = r.cache
        if cache !== nothing
            r.name = cache_header_string(cache, 1)::String
            r.uuid = UUID(cache_header_string(cache, 2)::String)
            r.repo = cache_header_string(cache, 3)
            r.description = cache_header_string(cache, 4)
            pkgs = Dict{UUID, PkgEntry}()
            sizehint!(pkgs, cache.npkgs)
            for idx in 1:cache.npkgs
                uuid = cache_pkg_uuid(cache, idx)
                pkgs[uuid] = PkgEntry(cache_pkg_path(cache, idx), getfield(r, :path), cache_pkg_name(cache, idx), uuid, idx)
            end
            r.pkgs = pkgs
        else
            d = parsefile(r.in_memory_registry, getfield(r, :path), "Registry.toml")
            r.name = d["name"]::String
            r.uuid = UUID(d["uuid"]::String)
            r.repo = get(d, "repo", nothing)::Union{String, Nothing}
            r.description = get(d, "description", nothing)::Union{String, Nothing}

            pkgs = Dict{UUID, PkgEntry}()
            for (uuid, info) in d["packages"]::Dict{String, Any}
                uuid = UUID(uuid::String)
                info::Dict{String, Any}
                name = info["name"]::String
                pkgpath = info["path"]::String
                pkg = PkgEntry(pkgpath, getfield(r, :path), name, uuid)
                pkgs[uuid] = pkg
            end
            r.pkgs = pkgs
        end

        r.name_to_uuids = Dict{String, Vector{UUID}}()

        return r
    end
end

# Property accessors that trigger lazy loading
@inline function Base.getproperty(r::RegistryInstance, f::Symbol)
    if f === :name || f === :uuid || f === :repo || f === :description || f === :pkgs || f === :name_to_uuids
        _ensure_registry_loaded_slow!(r) # Takes a lock to ensure thread safety
    end
    return getfield(r, f)
end

# For a compressed registry, the UUID and name are taken from its TOML file. This works also when
# the tarball cannot be read, so that e.g. `Registry.rm` can remove such a registry.
function registry_uuid(r::RegistryInstance)
    r.compressed_file === nothing && return r.uuid
    return UUID(parsefile(nothing, dirname(r.path), basename(r.path))["uuid"]::String)
end
registry_name(r::RegistryInstance) = r.compressed_file === nothing ? r.name : String(splitext(basename(r.path))[1])

function get_cached_registry(path, tree_info::Base.SHA1, compressed::Bool)
    if !ispath(path)
        delete!(REGISTRY_CACHE, path)
        return nothing
    end
    v = get(REGISTRY_CACHE, path, nothing)
    if v !== nothing
        cached_tree_info, cached_compressed, reg = v
        if cached_tree_info == tree_info && cached_compressed == compressed
            return reg
        end
    end
    # Prevent hogging up memory indefinitely
    length(REGISTRY_CACHE) > 20 && empty!(REGISTRY_CACHE)
    return nothing
end

function RegistryInstance(path::AbstractString)
    compressed_file = nothing
    if isfile(path)
        @assert splitext(path)[2] == ".toml"
        d_reg_info = parsefile(nothing, dirname(path), basename(path))
        compressed_file = d_reg_info["path"]::String
        tree_info = Base.SHA1(d_reg_info["git-tree-sha1"]::String)
    else
        tree_info_file = joinpath(path, ".tree_info.toml")
        tree_info = if isfile(tree_info_file)
            Base.SHA1(parsefile(nothing, path, ".tree_info.toml")["git-tree-sha1"]::String)
        else
            nothing
        end
    end
    # Reuse an existing cached registry if it exists for this content
    if tree_info !== nothing
        reg = get_cached_registry(path, tree_info, compressed_file !== nothing)
        if reg isa RegistryInstance
            return reg
        end
    end

    # Create partially initialized registry - defer expensive operations
    reg = RegistryInstance(path, tree_info, compressed_file)

    if tree_info !== nothing
        REGISTRY_CACHE[path] = (tree_info, compressed_file !== nothing, reg)
    end
    return reg
end

function Base.show(io::IO, ::MIME"text/plain", r::RegistryInstance)
    println(io, "Registry: $(repr(r.name)) at $(repr(r.path)):")
    println(io, "  uuid: ", r.uuid)
    println(io, "  repo: ", r.repo)
    if r.tree_info !== nothing
        println(io, "  git-tree-sha1: ", r.tree_info)
    end
    return println(io, "  packages: ", length(r.pkgs))
end
Base.show(io::IO, r::RegistryInstance) = Base.show(io, MIME"text/plain"(), r)

function uuids_from_name(r::RegistryInstance, name::String)
    create_name_uuid_mapping!(r)
    return get(Vector{UUID}, r.name_to_uuids, name)
end

function create_name_uuid_mapping!(r::RegistryInstance)
    isempty(r.name_to_uuids) || return
    for (uuid, pkg) in r.pkgs
        uuids = get!(Vector{UUID}, r.name_to_uuids, pkg.name)
        push!(uuids, pkg.uuid)
    end
    return
end

function verify_compressed_registry_toml(path::String)
    d = TOML.tryparsefile(path)
    if d isa TOML.ParserError
        @warn "Failed to parse registry TOML file at $(repr(path))" exception = d
        return false
    end
    for key in ("git-tree-sha1", "uuid", "path")
        if !haskey(d, key)
            @warn "Expected key $(repr(key)) to exist in registry TOML file at $(repr(path))"
            return false
        end
    end
    compressed_file = joinpath(dirname(path), d["path"]::String)
    if !isfile(compressed_file)
        @warn "Expected the compressed registry for $(repr(path)) to exist at $(repr(compressed_file))"
        return false
    end
    return true
end

# Only the first copy of a registry (in `DEPOT_PATH` order) is used; other copies with
# the same UUID are usually stale and would otherwise leak old compat and yanked
# versions into resolution (#3463). `all_copies = true` also returns those.
function reachable_registries(; depots::Union{String, Vector{String}} = Base.DEPOT_PATH, all_copies::Bool = false)
    # collect registries
    if depots isa String
        depots = [depots]
    end
    registries = RegistryInstance[]
    for d in depots
        isdir(d) || continue
        reg_dir = joinpath(d, "registries")
        isdir(reg_dir) || continue
        reg_paths = readdir(reg_dir; join = true)
        candidate_registries = String[]
        # All folders could be registries
        append!(candidate_registries, filter(isdir, reg_paths))
        if registry_read_from_tarball()
            compressed_registries = filter(endswith(".toml"), reg_paths)
            # if we are reading compressed registries, ignore compressed registries
            # with the same name
            compressed_registry_names = Set([splitext(basename(file))[1] for file in compressed_registries])
            filter!(x -> !(basename(x) in compressed_registry_names), candidate_registries)
            for compressed_registry in compressed_registries
                if verify_compressed_registry_toml(compressed_registry)
                    push!(candidate_registries, compressed_registry)
                end
            end
        end

        for candidate in candidate_registries
            # candidate can be either a folder or a TOML file
            if isfile(joinpath(candidate, "Registry.toml")) || isfile(candidate)
                push!(registries, RegistryInstance(candidate))
            end
        end
    end
    all_copies || unique!(registry_uuid, registries)
    return registries
end

# Dict interface

function Base.haskey(r::RegistryInstance, uuid::UUID)
    return haskey(r.pkgs, uuid)
end

function Base.keys(r::RegistryInstance)
    return keys(r.pkgs)
end

Base.getindex(r::RegistryInstance, uuid::UUID) = r.pkgs[uuid]

Base.get(r::RegistryInstance, uuid::UUID, default) = get(r.pkgs, uuid, default)

Base.iterate(r::RegistryInstance) = iterate(r.pkgs)
Base.iterate(r::RegistryInstance, state) = iterate(r.pkgs, state)
