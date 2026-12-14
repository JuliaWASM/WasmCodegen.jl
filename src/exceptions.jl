# Exceptions: Julia's `throw` and try/catch on Wasm's exception handling (a tag carrying
# the exception object, `throw`, `try_table`).
#
# What a program needs is decided for its closed world (`exception_mode`):
#
# - `:none`: nothing catches an exception, so a throw traps (`unreachable`), the exception
#   it would throw is never built, and the handlers of try/finally are dropped;
# - `:control`: something catches, but nothing reads the exception: throws unwind to the
#   handlers, with no exception object (null);
# - `:values`: some handler reads the exception (`catch e` that uses `e`): throws carry
#   the exception objects, and the code generator's own checks throw the exceptions Julia's
#   C runtime throws (`BoundsError`, `DivideError`, ...).
#
# The current exception (what `catch e` binds and `rethrow()` throws) is a global: a
# handler sets it, `pop_exception` restores the one at the handler's `try`.

const EXCEPTION_MODES = Dict(:none => 0, :control => 1, :values => 2)

"""
    exception_mode(world) -> Symbol

How the program `world` uses exceptions: `:none`, `:control` or `:values` (see above).
"""
function exception_mode(w::ClosedWorld)
    mode = :none
    for (_, (_, src)) in w.sources
        for stmt in src.code
            if stmt isa Core.EnterNode && stmt.catch_dest != 0
                mode = :control
            elseif stmt isa Expr && (stmt.head === :the_exception ||
                                     (stmt.head === :foreigncall &&
                                      foreigncall_name(stmt.args[1]) === :jl_current_exception))
                return :values
            end
        end
    end
    return mode
end

"The tag of Julia exceptions: one parameter, the exception object (null where none is made)."
exception_tag!(cgm::CGModule) =
    get!(() -> add_tag!(cgm.mod, ValType[jlvalue_ref(cgm.types)]), cgm.helpers, :exception_tag)

"The global holding the current exception."
current_exception_global!(cgm::CGModule) = get!(cgm.helpers, :current_exception) do
    jl = jlvalue_ref(cgm.types)
    add_global!(cgm.mod, "jl_current_exception", jl, true, Inst[Inst(:ref_null, jl.heap)])
end

"""
    emit_throw!(fc, x) -> CGVal

`throw(x)`: a trap where nothing catches, else a Wasm exception carrying `x` (the
exception object, where handlers read it).
"""
function emit_throw!(fc::FnCtx, x)
    mode = fc.cgm.exceptions
    if mode === :none
        unreachable!(fc.b)
        return bottom()
    end
    if mode === :values && x isa CGVal && x.kind !== Bottom
        v = convert_repr(fc, x, Any)
        v.kind === Bottom && return v
        push_val!(fc, v)
    else
        emit!(fc.b, :ref_null, fc.cgm.types.jlvalue)
    end
    throw!(fc.b, exception_tag!(fc.cgm))
    return bottom()
end

"""
    throw_error!(fc, f, args...) -> CGVal

An error found by the code generator's own checks (bounds, division by zero, ...): a trap
where nothing catches, else the exception the runtime function `f(args...)` throws (the
one Julia's C runtime throws), or an exception without object where none is read. An
argument may be a function computing it, called only when the exception is built.
"""
function throw_error!(fc::FnCtx, @nospecialize(f), args...)
    mode = fc.cgm.exceptions
    if mode === :values
        # (arguments given as functions are computed only here)
        call_runtime!(fc, f, CGVal[a isa CGVal ? a : a() for a in args])
        is_unreachable(fc.b) || unreachable!(fc.b)
        return bottom()
    end
    return emit_throw!(fc, nothing)
end

"""
`rethrow()` (`e === nothing`): the current exception, thrown again; `rethrow(e)`: `e`
instead. Outside a handler (no current exception) an error, as natively.
"""
function emit_rethrow!(fc::FnCtx, e=nothing)
    fc.cgm.exceptions === :none && (unreachable!(fc.b); return bottom())
    exc = current_exception_global!(fc.cgm)
    emit!(fc.b, :global_get, exc); emit!(fc.b, :ref_is_null)
    if!(fc.b)
    throw_error!(fc, e === nothing ? Runtime.throw_rethrow_error : Runtime.throw_rethrow_other_error)
    end!(fc.b)
    e === nothing || return emit_throw!(fc, e)
    # (in `:control` mode the object standing for the caught exception: nothing reads it)
    emit!(fc.b, :global_get, exc)
    throw!(fc.b, exception_tag!(fc.cgm))
    return bottom()
end

"`Expr(:the_exception)`: the current exception."
function emit_the_exception!(fc::FnCtx)
    fc.cgm.exceptions === :none && (unreachable!(fc.b); return bottom())
    emit!(fc.b, :global_get, current_exception_global!(fc.cgm))
    return pop_val!(fc, Any)
end

"Restore the exception saved on entry to the named `try`."
function emit_pop_exception!(fc::FnCtx, op::R.Op)
    t = R.operand(fc.ir, op, :handler)::R.Token
    saved = get(fc.excsaved, t.op, nothing)
    saved === nothing && return
    emit!(fc.b, :local_get, saved)
    emit!(fc.b, :global_set, current_exception_global!(fc.cgm))
    return
end

"""
Allocate locals for a handler's cell using its inferred content type. Stores
can precede the `try`. A throw leaves the latest values in those locals.
"""
emit_cell!(fc::FnCtx, op::R.Op) =
    (c = R.result(fc.ir, op); fc.vals[c] = new_val!(fc, R.cell_content(fc.ir, c)))

"""
Copy the cell into fresh locals so a later store cannot change the result.
The read can have a narrower type than the cell.
"""
function emit_cell_get!(fc::FnCtx, op::R.Op)
    ir = fc.ir
    s = operand(fc, R.operand(ir, op, :cell))
    v = R.result(ir, op)
    T = static_type(fc, v)
    if s.kind === Bottom
        fc.vals[v] = s
        return
    end
    res = new_val!(fc, T)
    assign!(fc, res, narrowed_value!(fc, s, T))
    fc.vals[v] = res
    return
end

"""
    narrowing_test_type(T)

Choose a nonthrowing test for a cell store or an edge into a narrower phi.
For some tuple types with type variables, the closed world cannot decide
`isa` from the element types and would call `Runtime.throw_isa_unknown`.
Test the variables' bounds instead. This accepts every value of `T` but can
also accept tuples that violate a relationship between type variables.
"""
function narrowing_test_type(@nospecialize(T))
    T isa Union && return Union{narrowing_test_type(T.a),narrowing_test_type(T.b)}
    test(P) = P isa Core.TypeofVararg ?
        (isdefined(P, :N) ? Vararg{narrowing_test_type(P.T),P.N} : isdefined(P, :T) ? Vararg{narrowing_test_type(P.T)} : P) :
        P isa Type ? narrowing_test_type(P) : P
    if T isa UnionAll
        has_tuple_members(T) || return T
        U = Base.unwrap_unionall(T)
        U isa Union && return Union{narrowing_test_type(Base.rewrap_unionall(U.a, T)),
                                    narrowing_test_type(Base.rewrap_unionall(U.b, T))}
        D = tuple_datatype(T)
        if D === nothing
            sh = bound_tuple_shape(T)
            (sh === nothing || !all(v -> narrowing_test_type(v.ub) == v.ub, sh.vars)) &&
                return narrowing_test_type(tuple_bounds_type(T))
            # (decided by its elements' types: its variables' elements, by bounds whose tests
            # are, and its other members, which have none of its variables)
            return Base.rewrap_unionall(Tuple{Any[test(P) for P in U.parameters]...}, T)
        end
        T = D
    end
    (T isa DataType && T.name === Tuple.name) || return T
    return Tuple{Any[test(P) for P in T.parameters]...}
end

"""
Store a value only if the handler can observe it. A write after the last
operation that can throw may fall outside the inferred cell type. As in
Julia's `emit_upsilonnode`, skip incompatible stores. A missing input
requires no store because Julia tracks definedness separately.
"""
function emit_cell_set!(fc::FnCtx, op::R.Op)
    ir = fc.ir
    dst = operand(fc, R.operand(ir, op, :cell))
    vs = R.operands(ir, op, :value)
    (dst.kind === Bottom || isempty(vs)) && return
    v = operand(fc, only(vs))
    S, T = v.typ, dst.typ
    if !(S <: T)
        typeintersect(S, T) === Union{} && return
        # A tuple that satisfies the bounds but fails the full type relation
        # can still trap on conversion. See narrowing_test_type.
        l = layout(fc, S)
        if (v.kind === Boxed && (l.wtype == fc.cgm.types.jlvalue || l.elements !== nothing)) || is_union_tuple(S)
            t = emit_isa!(fc, v, narrowing_test_type(T))
            if !isconstant(t)
                push_val!(fc, t)
                if!(fc.b)
                assign!(fc, dst, v)
                end!(fc.b)
                return
            end
            constant_value(t) || return
        end
    end
    assign!(fc, dst, v)
end

"""
    emit_try!(fc, op)

    block \$exit
      block \$handler (result exception)
        try_table (catch \$tag \$handler)
          body          ;; yield: results assigned, br \$exit
        end
        unreachable
      end
      current exception := the caught one
      handler           ;; yield: results assigned
    end

A branch out of `try_table` removes the handler. Julia's `pop_exception`
restores the exception saved on entry. If the operation only sets a scope
or the module has no handlers, emit a plain block.
"""
function emit_try!(fc::FnCtx, op::R.Op)
    ir = fc.ir
    rs = R.results(ir, op)
    results = slot_vals!(fc, rs)
    fc.results[op] = results
    catches = length(R.regions(ir, op)) == 2 && fc.cgm.exceptions !== :none
    cgm = fc.cgm
    if catches
        exc = current_exception_global!(cgm)
        saved = new_local!(fc, jlvalue_ref(cgm.types))
        emit!(fc.b, :global_get, exc)
        emit!(fc.b, :local_set, saved)
        fc.excsaved[op] = saved
    end
    block!(fc.b); exit = fc.exits[op] = open_label!(fc)
    if catches
        block!(fc.b, jlvalue_ref(cgm.types)); open_label!(fc)
        try_table!(fc.b, :empty, [(0, exception_tag!(cgm), 0)]); open_label!(fc)
    end
    emit_region!(fc, R.region(ir, op, :body))
    is_unreachable(fc.b) || (br!(fc.b, br_depth(fc, exit)); push!(fc.broken, op))
    if catches
        end!(fc.b); close_label!(fc)
        unreachable!(fc.b)
        end!(fc.b); close_label!(fc)
        if cgm.exceptions === :control
            # (no exception objects: an object standing for the caught exception, so that a
            # handler is seen to be running)
            emit!(fc.b, :drop)
            push_val!(fc, convert_repr(fc, const_value(fc, nothing), Any))
        end
        emit!(fc.b, :global_set, exc)
        emit_region!(fc, R.region(ir, op, :handler))
    end
    end_structured!(fc, op, !is_unreachable(fc.b))
    bind_vals!(fc, rs, results)
end
