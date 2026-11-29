# The filesystem functions of Base that read C structures (libuv's requests and dirents) or
# use regular expressions or tasks, patched to call the runtime (`runtime/fs.jl`), whose
# functions natively still do what Base does (the original methods, in the world before the
# patches), and in Wasm what the host does (methods of `WASM_METHODS`). Applied with juliac's
# trim patches (see `patches.jl`).

let T = WasmCodegen.Runtime.BaseFS, E = WasmCodegen.Runtime.Errno
    @eval Base begin
        # libuv's and the C library's messages: tables (the same as native)
        struverror(err::Int32) = $(E.uv_message)(err)
        uverrorname(err::Int32) = $(E.uv_name)(err)
        Libc.strerror(e::Integer) = $(T.libc_strerror)(Int32(e))
    end

    @eval Base.Filesystem begin
        function _readdir(dir::AbstractString; return_objects::Bool=false, join::Bool=false, sort::Bool=true)
            raw = $(T.dir_entries)(String(dir))
            if return_objects
                objs = DirEntry[DirEntry(dir, name, rawtype) for (name, rawtype) in raw]
                sort && sort!(objs)
                return objs
            end
            names = String[join ? joinpath(dir, name) : name for (name, _) in raw]
            sort && sort!(names)
            return names
        end
        readlink(path::AbstractString) = $(T.readlink)(String(path))
        realpath(path::AbstractString) = $(T.realpath)(String(path))
        pwd() = $(T.pwd)()
        cd(dir::AbstractString) = $(T.cd)(String(dir))
        # (Base's, the working directory saved and restored by the runtime: an fd natively, its
        # path in Wasm)
        function cd(f::Function, dir::AbstractString)
            h = $(T.cwd_save)()
            try
                cd(dir)
                f()
            finally
                $(T.cwd_restore)(h)
            end
        end
        tempdir() = $(T.tempdir)()
        homedir() = $(T.homedir)()
        _rand_filename(len = 10) = $(T.rand_filename)(Int(len))
        # (without the regular expression of the separator)
        function mktempdir(parent::AbstractString=tempdir(); prefix::AbstractString=temp_prefix, cleanup::Bool=true)
            path = $(T.mkdtemp)(String(parent), String(prefix))
            cleanup && temp_cleanup_later(path)
            return path
        end
        function mktemp(parent::AbstractString=tempdir(); cleanup::Bool=true)
            path, io = $(T.mkstemp)(String(parent))
            cleanup && temp_cleanup_later(path)
            return (path, io)
        end

        @static if VERSION >= v"1.14-"
            function sendfile(src::AbstractString, dst::AbstractString; force::Bool=true)
                $(T.sendfile_path)(src, dst, force)
                return nothing
            end
        else
            sendfile(src::AbstractString, dst::AbstractString) = $(T.sendfile_path)(src, dst, true)
        end
        # (without a task: see `Runtime.Walkdir`)
        walkdir(path = pwd(); topdown=true, follow_symlinks=false, onerror=throw) =
            $(WasmCodegen.Runtime.Walkdir)(String(path), topdown, follow_symlinks, onerror)
    end
end
