# The exceptions of the code generator's own checks, where a program reads the exceptions
# it catches (see `exceptions.jl`): those Julia's C runtime throws for the same errors.

@noinline throw_bounds_error(@nospecialize(a), i::Int) = throw(BoundsError(a, i))
@noinline throw_divide_error() = throw(DivideError())
@noinline throw_undefref_error() = throw(UndefRefError())
@noinline throw_undefvar_error(s::Symbol) = throw(UndefVarError(s))
@noinline throw_undefvar_error(s::Symbol, m::Module) = throw(UndefVarError(s, m))
@noinline throw_type_error(@nospecialize(expected), @nospecialize(got)) =
    throw(TypeError(:typeassert, "", expected::Type, got))
# (an argument of the builtin `f` of a type it does not take: a field index that is neither
# an Int nor a Symbol, a value that is not a type)
@noinline throw_builtin_type_error(f::Symbol, @nospecialize(expected), @nospecialize(got)) =
    throw(TypeError(f, "", expected::Type, got))
# (`getfield` of a field index that is neither an Int nor a Symbol: of a module, `getglobal`'s error)
@noinline throw_getfield_index_error(@nospecialize(x), @nospecialize(i)) =
    x isa Module ? throw(TypeError(:getglobal, "", Symbol, i)) : throw(TypeError(:getfield, "", Union{Int,Symbol}, i))
@noinline throw_error_message(msg::String) = throw(ErrorException(msg))
@noinline throw_method_error(@nospecialize(f), @nospecialize(args)) = throw(MethodError(f, args))
@noinline throw_field_error(@nospecialize(T), s::Symbol) = throw(FieldError(T::DataType, s))
@noinline throw_rethrow_error() = error("rethrow() not allowed outside a catch block")
@noinline throw_rethrow_other_error() = error("rethrow(exc) not allowed outside a catch block")
@noinline throw_not_cfunction() = error("a ccall through a pointer that is not a cfunction of the call's signature")
@noinline throw_not_c_ref() = throw(ArgumentError("a cfunction's Ref argument that is not a pointer to a Ref of its type"))
@noinline throw_concurrency_error(msg::String) = throw(ConcurrencyViolationError(msg))
@noinline throw_argument_error(msg::String) = throw(ArgumentError(msg))

# whether the ordering of a store to a field (`setfield!`) is atomic; nothing for one that is
# none (as the C runtime's `jl_get_atomic_order_checked`: a store alone does not acquire)
store_order(order::Symbol) = order === :not_atomic ? false :
    (order === :unordered || order === :monotonic || order === :release ||
     order === :sequentially_consistent) ? true : nothing
function checked_store_order(order::Symbol)
    atomic = store_order(order)
    atomic === nothing && throw(ConcurrencyViolationError("invalid atomic ordering"))
    return atomic
end

# Failure orderings are loads and cannot rank above the successful update.
function global_order(order::Symbol, load::Bool, store::Bool)::Int32
    order === :not_atomic && return 0
    order === :unordered && load != store && return 1
    order === :monotonic && return 2
    order === :acquire && load && return 3
    order === :release && store && return 4
    order === :acquire_release && load && store && return 5
    order === :sequentially_consistent && return 6
    return -1
end

function checked_global_order(order::Symbol, load::Bool, store::Bool)
    rank = global_order(order, load, store)
    rank < 0 && throw_concurrency_error("invalid atomic ordering")
    return rank
end

# a Memory of `n` elements: negative, or larger than a Wasm array
@noinline throw_memory_size_error(n::Int) = n < 0 ?
    throw(ArgumentError("invalid GenericMemory size: the number of elements is either negative or too large for system address width")) :
    throw(OutOfMemoryError())

"The C runtime's `jl_gc_have_pending_finalizers`, as code reads it: none ever are."
const PENDING_FINALIZERS = Ref{Cint}(0)
