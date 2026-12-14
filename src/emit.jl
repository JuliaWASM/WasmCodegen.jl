# Generating functions: declarations, the walk of the structured IR, statements, calls and
# changes of representation.

## declarations

"""
The Julia argument types of the function of `mi`: its signature, varargs packed in a tuple of
the type native codegen gives them (`va_tuple_type`).
"""
function function_argtypes(mi::Core.MethodInstance)
    sig = Any[Base.unwrap_unionall(mi.specTypes).parameters...]
    m = mi.def
    (m isa Method && m.isva) || return sig
    n = Int(m.nargs)
    return Any[sig[1:n-1]..., va_tuple_type(sig[n:end])]
end

"""
    va_tuple_type(ts) -> Type

The type of the tuple of varargs of the types `ts`, as native codegen has it
(`compute_va_type`) and inference types the argument: an element `Type{X}` of which `X` is
the only value is of the type of `X` (`Tuple{Type{UInt64}, Float64}`, which no value has, is
`Tuple{DataType, Float64}`), another that a type may be of is joined with `Type`.
"""
va_tuple_type(ts) = Tuple{Any[is_uniquerep_Type(T) ? typeof(T.parameters[1]) :
                              ccall(:jl_has_intersect_type_not_kind, Cint, (Any,), T) != 0 ? Union{T,Type} : T
                              for T in ts]...}

# whether `T` is `Type{X}` with `X` its only value (`is_uniquerep_Type` of codegen.cpp)
is_uniquerep_Type(@nospecialize T) = T isa DataType && T.name === Type.body.name && type_has_unique_rep(T.parameters[1])

function type_has_unique_rep(@nospecialize t)
    t === Core.TypeofBottom && return false
    t === Union{} && return true
    t isa TypeVar && return false
    t isa Union{DataType,UnionAll,Union,Core.TypeofBottom} || return true
    isconcretetype(t) && return true
    return t isa DataType && t.name !== Tuple.name && all(type_has_unique_rep, t.parameters)
end

function function_name(cgm::CGModule, mi::Core.MethodInstance)
    m = mi.def
    base = m isa Method ? string(m.name) : "toplevel"
    return string(replace(base, r"[^A-Za-z0-9_!]" => "_"), "_", length(cgm.mod.funcs) + 1)
end

"The most parameters of a Wasm function (the limit of the engines and of wasm-tools)."
const MAX_FUNCTION_PARAMS = 1000

"""
    get_function!(cgm, mi) -> FuncInfo

The function of `mi`, declared on first use and queued for emission. `mi` must be in
the closed world.
"""
function get_function!(cgm::CGModule, mi::Core.MethodInstance)
    info = get(cgm.funcs, mi, nothing)
    if info !== nothing
        img = cgm.image
        if info in img.optional
            if !(img.optional_mode || img.owner in img.optional)
                # an optional function that a program function needs too is no longer optional
                promote_optional!(cgm, info)
            elseif img.owner in img.optional && img.owner !== info
                # one that another optional function needs too: promoted with either
                cs = get!(() -> Any[], img.optional_children, img.owner)
                any(c -> c === info, cs) || push!(cs, info)
            end
        end
        return info
    end
    src = get(cgm.world.sources, mi, nothing)
    src === nothing && unsupported("a call of ", mi, ", which is not in the closed world")
    ci, _ = src
    argtypes = function_argtypes(mi)
    rettype = CC.widenconst(ci.rettype)
    params = ValType[]
    for A in argtypes
        append!(params, valtypes(cgm, A))
    end
    results = layout(cgm, rettype).kind === Bottom ? ValType[] : valtypes(cgm, rettype)
    # (a module with such a function does not validate)
    length(params) > MAX_FUNCTION_PARAMS &&
        unsupported("a function of ", length(params), " Wasm parameters (at most ", MAX_FUNCTION_PARAMS, "): ", mi)
    func = add_func!(cgm.mod, function_name(cgm, mi), params, results)
    info = FuncInfo(mi, func, argtypes, rettype)
    cgm.funcs[mi] = info
    # first needed by an optional function (or while its values are serialized): optional too
    img = cgm.image
    if img.optional_mode || img.owner in img.optional
        push!(img.optional, info)
        img.owner in img.optional && push!(get!(() -> Any[], img.optional_children, img.owner), info)
    end
    push!(cgm.worklist, info)
    return info
end

# The errors an optional function had become the program's (its code stays as compiled: an
# unsupported statement traps), and so do the optional functions it needed first.
function promote_optional!(cgm::CGModule, info::FuncInfo)
    img = cgm.image
    info in img.optional || return
    delete!(img.optional, info)
    errs = pop!(img.suppressed, info, Any[])
    append!(cgm.diagnostics, errs)
    info in img.failed_owners && (img.failed = true)
    for c in pop!(img.optional_children, info, Any[])
        promote_optional!(cgm, c)
    end
end

"""
    process_worklist!(cgm)

Emit the bodies of the queued functions. A function using an unsupported construct is an
error, or with `on_unsupported = :trap`, a function that traps (recorded in
`cgm.diagnostics`).
"""
function process_worklist!(cgm::CGModule)
    img = cgm.image
    while !isempty(cgm.worklist)
        info = popfirst!(cgm.worklist)
        img.optional_mode && push!(img.optional, info)
        if info in img.optional && !img.optional_mode
            with_optional_config(() -> emit_or_trap!(cgm, info), cgm)
        else
            emit_or_trap!(cgm, info)
        end
    end
end

function emit_or_trap!(cgm::CGModule, info::FuncInfo)
    try
        with_image_owner(() -> emit_function!(cgm, info), cgm.image, info)
    catch err
        err isa Unsupported || rethrow()
        push!(err.context, info.mi)
        cgm.config.on_unsupported === :trap || rethrow()
        push!(cgm.diagnostics, info.mi => err)
        empty!(info.func.body)
        empty!(info.func.locals)
        b = Builder(cgm.mod, info.func)
        unreachable!(b)
        finish!(b)
    end
end

"""
    emit_function!(cgm, info)

Emit the body of the function `info` from the structured IR of its method instance.
"""
function emit_function!(cgm::CGModule, info::FuncInfo)
    ir, lk = structured_ir(cgm, info.mi)
    # RegionIR can populate its use index and binding caches during emission.
    lk === nothing ? emit_function!(cgm, info, ir) : @lock lk emit_function!(cgm, info, ir)
end

function emit_function!(cgm::CGModule, info::FuncInfo, ir::R.IR)
    b = Builder(cgm.mod, info.func)
    fc = FnCtx(cgm, info, ir, b)
    transfers = R.transfers(ir)
    analyze_ptr_carries!(fc, transfers)
    analyze_split_unions!(fc, transfers)
    bind_arguments!(fc)
    bind_ptr_views!(fc)
    emit_region!(fc, R.ROOT)
    is_unreachable(b) || unreachable!(b)
    entry_ptr_views!(fc)
    finish!(b)
    return info
end

"""
    structured_ir(cgm, mi) -> (ir, lock)

Return the structured IR for this method and exception mode. With `ir_cache`
enabled, callers must hold the entry's lock while reading the IR. Otherwise
each caller owns a fresh IR and the lock is `nothing`.
"""
function structured_ir(cgm::CGModule, mi::Core.MethodInstance)
    cgm.config.ir_cache || return (structurize_timed(cgm, mi), nothing)
    key = (first(cgm.world.sources[mi]), cgm.exceptions)
    entry = @lock IR_CACHE_LOCK begin
        entry = get(IR_CACHE, key, nothing)
        entry === nothing || (IR_CACHE_STATS.hits += 1)
        entry
    end
    entry === nothing || return entry
    # Allow simultaneous misses to do duplicate work without blocking unrelated lookups.
    t = time_ns()
    entry = (structurize_timed(cgm, mi), ReentrantLock())
    @lock IR_CACHE_LOCK begin
        IR_CACHE_STATS.misses += 1
        IR_CACHE_STATS.miss_ns += time_ns() - t
        IR_CACHE[key] = entry
    end
    return entry
end

structurize_prepared(cgm::CGModule, mi::Core.MethodInstance) =
    structurize_or_unsupported(prepare_ir(cgm.world, mi, cgm.exceptions))

"Report unsupported Julia IR to the caller. Propagate internal errors."
function structurize_or_unsupported(ir::CC.IRCode)
    try
        structurize(ir)
    catch err
        err isa Union{R.ImportError,R.LiftError} || rethrow()
        unsupported("structurizing the IR: ", limited_sprint(showerror, err))
    end
end

function structurize_timed(cgm::CGModule, mi::Core.MethodInstance)
    cgm.config.progress || return structurize_prepared(cgm, mi)
    t = time_ns()
    try
        return structurize_prepared(cgm, mi)
    finally
        cgm.structurize_ns += time_ns() - t
    end
end

# (CodeInstance, exception mode) => (structured IR, its lock), for the session
# Guard the shared table and counters separately from each cached IR.
const IR_CACHE = IdDict{Any,Any}()
const IR_CACHE_LOCK = ReentrantLock()
mutable struct IRCacheStats
    hits::Int
    misses::Int
    miss_ns::UInt64
end
const IR_CACHE_STATS = IRCacheStats(0, 0, 0)

"The structured-IR cache's hits, misses, entries, and the time spent structurizing its misses."
ir_cache_stats() = @lock IR_CACHE_LOCK (; hits = IR_CACHE_STATS.hits, misses = IR_CACHE_STATS.misses,
                                          entries = length(IR_CACHE), miss_s = IR_CACHE_STATS.miss_ns / 1e9)
"Empty the structured-IR cache and its counters."
function empty_ir_cache!()
    @lock IR_CACHE_LOCK begin
        empty!(IR_CACHE)
        IR_CACHE_STATS.hits = 0; IR_CACHE_STATS.misses = 0; IR_CACHE_STATS.miss_ns = 0
    end
    nothing
end

# Wasm branches can target enclosing labels directly. Keep each loop's own
# exit tests and let nested operations read visible values where they are defined.
structurize(ir::CC.IRCode) = R.structurize(ir; profile = :exits)

function bind_arguments!(fc::FnCtx)
    p = 0
    for T in fc.info.argtypes
        l = layout(fc, T)
        if l.kind === Ghost
            push!(fc.args, ghost(T, something(ghost_value(T))))
        else
            n = length(l.leaves)
            push!(fc.args, CGVal(T, l.kind, LeafVal[p:p+n-1;]))
            p += n
        end
    end
    fc.ir === nothing && return
    for (a, v) in zip(R.arguments(fc.ir, R.ROOT), fc.args)
        fc.vals[a] = v
    end
end

## the walk

"""
    operand(fc, x) -> FlowVal

Read an operand from `R.operands` or a reconstructed Julia statement.
The latter already unwraps literals.
"""
function operand(fc::FnCtx, @nospecialize(x))
    if x isa R.Value
        v = fc.vals[x]
        v === nothing && unsupported("a use of the undefined value ", x)
        return v
    elseif x isa R.Literal
        return operand(fc, x.value)
    elseif x isa R.Absent
        unsupported("a use of an absent value")
    elseif x isa GlobalRef
        c = const_global(fc.cgm.world.world, x.mod, x.name)
        c === nothing || return const_value(fc, something(c))
        return nonconst_global(fc, x)
    elseif x isa QuoteNode
        return const_value(fc, x.value)
    elseif x isa Expr
        unsupported("a nested expression ", x.head)
    end
    return const_value(fc, x)
end

# the builtins of globals (and `getfield`/`isdefined` of a module's): their module is
# compile-time information only, never serialized
const GLOBAL_BUILTINS = Any[getfield(Core, s) for s in (:getglobal, :setglobal!, :isdefinedglobal,
                                                         :swapglobal!, :modifyglobal!, :replaceglobal!,
                                                         :setglobalonce!, :get_binding_type, :getfield,
                                                         :isdefined) if isdefined(Core, s)]

# an operand of a builtin of globals: a constant module is a ghost
function builtin_operand(fc::FnCtx, @nospecialize(x))
    m = x isa QuoteNode ? x.value : x
    if m isa GlobalRef
        c = const_global(fc.cgm.world.world, m.mod, m.name)
        c === nothing || (m = something(c))
    end
    m isa Module && return CGVal(Module, Ghost, LeafVal[], Some{Any}(m))
    return operand(fc, x)
end

function const_global(world::UInt, m::Module, s::Symbol)
    Base.invoke_in_world(world, isconst, m, s) || return nothing
    return Some{Any}(Base.invoke_in_world(world, getglobal, m, s))
end

"The result `res` of the statement `stmt` in the representation of its type `typ`."
function convert_result(fc::FnCtx, res::CGVal, @nospecialize(stmt), @nospecialize(typ))
    try
        return convert_repr(fc, res, typ)
    catch err
        err isa Unsupported || rethrow()
        push!(err.context, string("the result of ", diagnostic_statement(stmt, typ)))
        rethrow()
    end
end

"Emit the operations of the region `r`, its terminator last."
function emit_region!(fc::FnCtx, r::R.Region)
    ir = fc.ir
    for op in R.ops(ir, r)
        is_unreachable(fc.b) && return
        k = R.kind(ir, op)
        if k == k"core.if"
            emit_if!(fc, op)
        elseif k == k"core.loop"
            emit_loop!(fc, op)
        elseif k == k"core.block"
            emit_block!(fc, op)
        elseif k == k"core.try"
            emit_try!(fc, op)
        elseif R.isterminator(k)
            emit_terminator!(fc, op, k)
        elseif k == k"core.cell"
            emit_cell!(fc, op)
        elseif k == k"core.cell_set"
            emit_cell_set!(fc, op)
        elseif k == k"core.cell_get"
            emit_cell_get!(fc, op)
        elseif k == k"julia.pop_exception"
            emit_pop_exception!(fc, op)
        elseif k == k"julia.check_bool"
            emit_check_bool!(fc, op)
        elseif R.hasstatement(k)
            v = R.result(ir, op)
            typ = static_type(fc, v)
            stmt = R.statement(ir, op)
            res = emit_stmt_or_trap!(fc, stmt, typ, v)
            if res !== nothing
                if res isa CGVal && res.kind !== Bottom && typ !== Union{}
                    res = convert_result(fc, res, stmt, typ)
                end
                fc.vals[v] = res
            end
            typ === Union{} && !is_unreachable(fc.b) && unreachable!(fc.b)
        else
            unsupported("the operation ", k)
        end
    end
end

function emit_check_bool!(fc::FnCtx, op::R.Op)
    ir = fc.ir
    v = operand(fc, R.operand(ir, op, :value))
    fc.vals[R.result(ir, op)] = checked_value!(fc, :if, Bool, v)
    return
end

function emit_terminator!(fc::FnCtx, t::R.Op, k::R.Kind)
    ir = fc.ir
    if k == k"core.return"
        v = operand(fc, R.operand(ir, t, :value))
        v = convert_repr(fc, v, fc.info.rettype)
        v.kind === Bottom && return
        push_val!(fc, v)
        return!(fc.b)
    elseif k == k"core.unreachable"
        unreachable!(fc.b)
    elseif k == k"core.yield"
        # A yield assigns the results and falls through to the end of the label.
        assign_all!(fc, fc.results[R.owner(ir, parent(ir, t))], R.operands(ir, t, :values))
    elseif k == k"core.break"
        # Branching out of a try_table also removes its handler.
        e = only(R.edges(ir, t))
        o = R.owner(ir, R.target(ir, e))
        assign_all!(fc, fc.results[o], R.arguments(ir, e))
        br!(fc.b, br_depth(fc, fc.exits[o]))
        push!(fc.broken, o)
    elseif k == k"core.continue"
        e = only(R.edges(ir, t))
        o = R.owner(ir, R.target(ir, e))
        assign_all!(fc, fc.carries[o], R.arguments(ir, e))
        br!(fc.b, br_depth(fc, fc.conts[o]))
    else
        unsupported("the terminator ", k)
    end
end

# Push every source before writing any destination. A loop backedge can swap
# two locals. Skip absent inputs, unused destinations and self-assignments.
function assign_all!(fc::FnCtx, dsts::Vector{FlowVal}, vals)
    pairs = [(d, v) for (d, v) in zip(dsts, vals)
             if !(d isa CGVal && d.kind === Bottom) && !(v isa R.Absent) && !same_locals(fc, d, v)]
    srcs = FlowVal[flow_source!(fc, operand(fc, v), d) for (d, v) in pairs]
    for (s, (d, _)) in zip(srcs, pairs)
        if s isa SplitUnion
            # the tag, and the value of each member it may be
            push_leaf!(fc, s.tag)
            foreach(m -> push_val!(fc, s.vals[m]), possible_members(s))
            continue
        end
        s.kind === Bottom && continue
        push_val!(fc, s)
        d.origin === nothing || push_origin_index!(fc, d.origin, s)
    end
    for i in reverse(eachindex(pairs))
        s, d = srcs[i], pairs[i][1]
        if s isa SplitUnion
            foreach(m -> pop_to!(fc, d.vals[m]), reverse(possible_members(s)))
            emit!(fc.b, :local_set, d.tag::Int)
            continue
        end
        s.kind === Bottom && continue
        d.origin === nothing || emit!(fc.b, :local_set, d.origin.index::Int)
        pop_to!(fc, d)
    end
end

# A branch can narrow a value before it reaches a phi. For a split union
# flowing to one of its members, select that member as for a PiNode.
function flow_source!(fc::FnCtx, @nospecialize(v), d::FlowVal)
    d isa SplitUnion && return as_split!(fc, v, d.members)
    v isa SplitUnion && (v = emit_pi!(fc, v, d.typ))
    v isa CGVal || unsupported("a split union as a value of type ", d.typ)
    return narrowed_value!(fc, v, d.typ)
end

# The incoming type can be wider than the destination type. Only cast or
# unbox a generic reference when it is non-null and passes the type test.
# On other paths Julia leaves the destination undefined. Relabelling a
# reference without a runtime conversion needs no guard.
function narrowed_value!(fc::FnCtx, v::CGVal, @nospecialize(T))
    S = v.typ
    ts = fc.cgm.types
    lt = layout(fc, T)
    (S <: T || v.kind !== Boxed || layout(fc, S).wtype != ts.jlvalue || lt.kind === Ghost ||
     (lt.kind === Boxed && lt.wtype == ts.jlvalue)) && return convert_repr(fc, v, T)
    res = new_val!(fc, T)
    push_val!(fc, v)
    emit!(fc.b, :ref_is_null)
    emit!(fc.b, :i32_eqz)
    if!(fc.b)
    t = emit_isa!(fc, v, narrowing_test_type(T))
    if !isconstant(t)
        push_val!(fc, t)
        if!(fc.b)
        assign!(fc, res, v)
        end!(fc.b)
    elseif constant_value(t)
        assign!(fc, res, v)
    end
    end!(fc.b)
    return res
end

# the members a split union may be: those of its type
possible_members(s::SplitUnion) = findall(M -> M <: s.typ, s.members)

# new locals for a split union of type `T`, of the members `ms`
new_split!(fc::FnCtx, @nospecialize(T), ms::Vector{Any}) =
    SplitUnion(T, ms, new_local!(fc, I32), CGVal[new_val!(fc, M) for M in ms])

# the value `v` as a split union of the members `ms`: one already, or a value of a member
# (the tag is a constant, the other members have no value)
function as_split!(fc::FnCtx, @nospecialize(v), ms::Vector{Any})
    if v isa SplitUnion
        v.members == ms || unsupported("a split union of ", v.members, " as one of ", ms)
        return v
    end
    v = v::CGVal
    v.kind === Bottom && return v
    m = findfirst(M -> M === v.typ, ms)
    m === nothing && unsupported("a value of type ", v.typ, " as a split union of ", ms)
    return SplitUnion(v.typ, ms, Inst(:i32_const, m), CGVal[k == m ? v : undef_val(fc, ms[k]) for k in eachindex(ms)])
end

# the members of the split union the value `v` is, or nothing
split_members(fc::FnCtx, v::R.Value) = get(fc.uses.split, v, nothing)

# push the byte offset of the pointer `s` into the array of the origin `o` of a carry: that of
# its own origin into the same array, else the low bits of its address (it points into the same object)
function push_origin_index!(fc::FnCtx, o::PtrOrigin, s::CGVal)
    so = array_origin(s)
    if so !== nothing && so.mem == o.mem && so.array == o.array
        push_leaf!(fc, so.index)
    else
        # an object's addresses are its base (in the high 32 bits) plus the offset
        push_leaf!(fc, s.leaves[1])
        emit!(fc.b, :i32_wrap_i64)
    end
end

# A statement; where it cannot be compiled, a trap, and the error is recorded: with
# `trim = :safe` the compilation fails at the end with every such error (as juliac's
# verifier reports them all), with `trim = :unsafe` the trap stays.
function emit_stmt_or_trap!(fc::FnCtx, @nospecialize(stmt), @nospecialize(typ), v::R.Value)
    # (a statement that fails leaves no partial code: its instructions are dropped)
    mark = length(fc.b.func.body)
    stack = copy(fc.b.stack)
    frames = copy(fc.b.frames)
    inits = copy(fc.b.inits)
    depth = fc.depth
    try
        ms = get(fc.uses.splitfields, v, nothing)
        ms === nothing || return emit_split_field!(fc, stmt, typ, ms)
        return emit_stmt!(fc, stmt, typ)
    catch err
        err isa Unsupported || rethrow()
        resize!(fc.b.func.body, mark)
        fc.b.stack = stack
        fc.b.frames = frames
        fc.b.inits = inits
        fc.depth = depth
        push!(err.context, string("the statement ", diagnostic_statement(stmt, typ)))
        push!(err.context, fc.info.mi)
        push!(fc.cgm.diagnostics, fc.info.mi => err)
        unreachable!(fc.b)
        return bottom()
    end
end

## structured control flow

static_type(fc::FnCtx, v::R.Value) = R.type(fc.ir, v)

# Mark unused results with Bottom so assignments allocate no locals.
slot_vals!(fc::FnCtx, vs) = FlowVal[R.nuses(fc.ir, v) == 0 ? bottom() : slot_val!(fc, v) for v in vs]

function slot_val!(fc::FnCtx, v::R.Value)
    T = static_type(fc, v)
    ms = split_members(fc, v)
    return ms === nothing ? new_val!(fc, T) : new_split!(fc, T, ms)
end

function bind_vals!(fc::FnCtx, vs, vals::Vector{FlowVal})
    for (v, x) in zip(vs, vals)
        fc.vals[v] = x
    end
end

# whether the operand `v` is in the locals of `d` already
function same_locals(fc::FnCtx, d::CGVal, @nospecialize(v))
    x = v isa R.Value ? fc.vals[v] : nothing
    return x isa CGVal && x.typ === d.typ && x.leaves == d.leaves
end
function same_locals(fc::FnCtx, d::SplitUnion, @nospecialize(v))
    x = v isa R.Value ? fc.vals[v] : nothing
    return x isa SplitUnion && x.tag === d.tag
end

"""
    emit_if!(fc, op)

    if (results: locals assigned by the arms' yields)  then  else  end

For a constant condition, emit only the selected arm. Wrap it in a block
so a nested `break` can still target the end of the `if`.
"""
function emit_if!(fc::FnCtx, op::R.Op)
    ir = fc.ir
    rs = R.results(ir, op)
    results = slot_vals!(fc, rs)
    fc.results[op] = results
    c = convert_repr(fc, operand(fc, R.operand(ir, op, :cond)), Bool)
    if isconstant(c)
        block!(fc.b); fc.exits[op] = open_label!(fc)
        emit_region!(fc, R.region(ir, op, constant_value(c) ? :then : :else))
        completes = !is_unreachable(fc.b)
    else
        push_val!(fc, c)
        if!(fc.b); fc.exits[op] = open_label!(fc)
        emit_region!(fc, R.region(ir, op, :then))
        completes = !is_unreachable(fc.b)
        else!(fc.b)
        emit_region!(fc, R.region(ir, op, :else))
        completes |= !is_unreachable(fc.b)
    end
    end_structured!(fc, op, completes)
    bind_vals!(fc, rs, results)
end

# Only fallthrough or a branch to this label can reach the next operation.
# Folding a constant @boundscheck guard can eliminate the last such path.
function end_structured!(fc::FnCtx, op::R.Op, completes::Bool)
    end!(fc.b); close_label!(fc)
    completes || op in fc.broken || unreachable!(fc.b)
    return
end

"Emit a labelled block that nested branches can exit directly."
function emit_block!(fc::FnCtx, op::R.Op)
    ir = fc.ir
    rs = R.results(ir, op)
    results = slot_vals!(fc, rs)
    fc.results[op] = results
    block!(fc.b); fc.exits[op] = open_label!(fc)
    emit_region!(fc, R.region(ir, op, :body))
    end_structured!(fc, op, !is_unreachable(fc.b))
    bind_vals!(fc, rs, results)
end

"""
    emit_loop!(fc, op)

    block \$exit (loop \$cont  body  end) end

Initialize the body arguments before entering the loop. Each `continue`
updates them in parallel. Only a `break` to this loop reaches its results.
"""
function emit_loop!(fc::FnCtx, op::R.Op)
    ir = fc.ir
    body = R.region(ir, op, :body)
    args = R.arguments(ir, body)
    inits = R.operands(ir, op, :init)
    carries = FlowVal[R.nuses(ir, a) == 0 ? bottom() : carry_val!(fc, a, init)
                      for (a, init) in zip(args, inits)]
    assign_all!(fc, carries, inits)
    bind_vals!(fc, args, carries)
    fc.carries[op] = carries
    rs = R.results(ir, op)
    results = slot_vals!(fc, rs)
    fc.results[op] = results
    block!(fc.b); fc.exits[op] = open_label!(fc)
    loop!(fc.b); fc.conts[op] = open_label!(fc)
    emit_region!(fc, body)
    is_unreachable(fc.b) || unreachable!(fc.b)
    end!(fc.b); close_label!(fc)
    end_structured!(fc, op, false)
    bind_vals!(fc, rs, results)
end

# Track a byte offset alongside a pointer that keeps its initial array.
function carry_val!(fc::FnCtx, a::R.Value, @nospecialize(init))
    v = slot_val!(fc, a)
    v isa SplitUnion && return v
    a in fc.uses.ptrcarries || return v
    init isa R.Absent && return v
    x = operand(fc, init)
    o = x isa CGVal ? array_origin(x) : nothing
    o === nothing && return v
    return CGVal(v.typ, v.kind, v.leaves, nothing,
                 PtrOrigin(o.mem, o.array, new_local!(fc, I32), o.eltype, o.terminated))
end

"""
    analyze_split_unions!(fc, transfers)

Keep the members of a union in separate locals when all uses allow it.
Candidates include tuple fields with runtime indices, loop arguments,
structured results outside `try` and refinements to smaller unions.

Values connected by transfers or union refinements must share a representation.
Split a group only if its incoming values are known members and all uses are
transfers within the group, decidable `isa` tests or refinements to members.
An edge into a narrower phi can refine a value just like a `PiNode`.
"""
function analyze_split_unions!(fc::FnCtx, transfers)
    ir = fc.ir
    world = fc.cgm.world.world
    resolve(@nospecialize(x)) = x isa R.Literal ? resolve(x.value) :
        x isa QuoteNode ? Some{Any}(x.value) :
        x isa GlobalRef ? const_global(world, x.mod, x.name) :
        x isa Union{R.Value,R.Absent,R.Token,Expr} ? nothing : Some{Any}(x)
    function optype(@nospecialize(x))
        c = resolve(x)
        return c === nothing ? (x isa R.Value ? static_type(fc, x) : nothing) : Core.Typeof(something(c))
    end
    splittable(@nospecialize(T)) = T isa Union && all(isconcretetype, Base.uniontypes(T))
    # Record candidates and their uses first. Connect them across backedges
    # once all definitions are known.
    nodes = Dict{R.Value,Any}()
    bad = Set{R.Value}()
    isas = Dict{R.Value,Vector{Any}}()
    narrowed = Dict{R.Value,Vector{Any}}()
    links = Tuple{R.Value,R.Value}[]
    flows = Tuple{Any,R.Value}[]
    fields = R.Value[]
    register!(v, @nospecialize(T)) = splittable(T) && (nodes[v] = T; true)
    escape!(@nospecialize(x)) = x isa R.Value && push!(bad, x)
    # a field at a run-time index of an inline tuple of concrete element types, each a member
    function isfield(op, @nospecialize(T))
        R.kind(ir, op) == k"julia.call" && callee_is(ir, op, Core.getfield) || return false
        args = R.operands(ir, op, :args)
        length(args) in (2, 3) || return false
        idx = args[2]
        (resolve(idx) === nothing && splittable(T) && optype(idx) === Int) || return false
        X = optype(args[1])
        ms = Base.uniontypes(T)
        return X isa DataType && X <: Tuple && !Base.isvatuple(X) && isconcretetype(X) &&
               layout(fc, X).kind === Inline && fieldcount(X) > 0 &&
               all(k -> any(M -> M === fieldtype(X, k), ms), 1:fieldcount(X))
    end
    R.walk(ir) do op
        k = R.kind(ir, op)
        if R.isterminator(k)
            # the values of transfers are flows (below); a returned value escapes
            k == k"core.return" && escape!(R.operand(ir, op, :value))
        elseif R.ownsregions(k)
            k == k"core.if" && escape!(R.operand(ir, op, :cond))
            if k == k"core.try"
                foreach(escape!, R.operands(ir, op))
            else
                # the slots transfers bind: results and region arguments
                foreach(v -> register!(v, static_type(fc, v)), R.results(ir, op))
                for r in R.regions(ir, op)
                    foreach(v -> register!(v, static_type(fc, v)), R.arguments(ir, r))
                end
            end
        elseif k == k"julia.call" && callee_is(ir, op, Core.isa) &&
               (args = R.operands(ir, op, :args); length(args) == 2) &&
               args[1] isa R.Value && (S = resolve(args[2])) !== nothing && something(S) isa Type
            push!(get!(Vector{Any}, isas, args[1]), something(S))
        elseif k == k"julia.pi" && (x = R.operand(ir, op, :value)) isa R.Value
            v = R.result(ir, op)
            T = static_type(fc, v)
            if isconcretetype(T)
                push!(get!(Vector{Any}, narrowed, x), T)
            elseif haskey(nodes, x) && register!(v, T)
                push!(links, (v, x))
            else
                push!(bad, x)
            end
        else
            foreach(escape!, R.operands(ir, op))
            rs = R.results(ir, op)
            length(rs) == 1 && isfield(op, static_type(fc, only(rs))) &&
                (register!(only(rs), static_type(fc, only(rs))); push!(fields, only(rs)))
        end
    end
    isempty(nodes) && return
    for tr in transfers, (d, u) in R.bindings(ir, tr)
        u === nothing && continue
        x = R.operand(ir, u)
        if haskey(nodes, d)
            push!(flows, (x, d))
        elseif x isa R.Value && isconcretetype(static_type(fc, d))
            push!(get!(Vector{Any}, narrowed, x), static_type(fc, d))
        else
            escape!(x)
        end
    end
    isempty(isas) && isempty(narrowed) && return
    # the sets of values that flow into one another
    parent = Dict{R.Value,R.Value}(k => k for k in keys(nodes))
    function root(k)
        while parent[k] != k
            k = parent[k]
        end
        return k
    end
    for (a, b) in links
        parent[root(a)] = root(b)
    end
    # Inputs from outside the group must have a concrete member type.
    leaves = Tuple{R.Value,Any}[]
    for (v, d) in flows
        if v isa R.Value && haskey(nodes, v)
            parent[root(v)] = root(d)
        elseif !(v isa R.Absent)
            L = optype(v)
            L !== nothing && isconcretetype(L) ? push!(leaves, (d, L)) : push!(bad, d)
        end
    end
    sets = Dict{R.Value,Vector{R.Value}}()
    for k in keys(nodes)
        push!(get!(Vector{R.Value}, sets, root(k)), k)
    end
    leaftypes = Dict{R.Value,Vector{Any}}()
    for (d, L) in leaves
        push!(get!(Vector{Any}, leaftypes, root(d)), L)
    end
    for (r, ks) in sets
        any(in(bad), ks) && continue
        ms = Base.uniontypes(Union{Any[nodes[k] for k in ks]...})
        ismember(@nospecialize(T)) = any(M -> M === T, ms)
        ts = reduce(vcat, Any[get(isas, k, Any[]) for k in ks])
        ps = reduce(vcat, Any[get(narrowed, k, Any[]) for k in ks])
        isempty(ts) && isempty(ps) && continue
        all(T -> all(M -> M <: T || typeintersect(M, T) === Union{}, ms), ts) || continue
        all(ismember, ps) && all(ismember, get(leaftypes, r, Any[])) || continue
        for k in ks
            fc.uses.split[k] = ms
        end
    end
    for v in fields
        ms = get(fc.uses.split, v, nothing)
        ms === nothing || (fc.uses.splitfields[v] = ms)
    end
end

callee_is(ir::R.IR, op::R.Op, @nospecialize(f)) = (c = R.callee(ir, op); c !== nothing && something(c) === f)

"""
    analyze_ptr_carries!(fc, transfers)

Preserve a loop pointer's array origin if every input derives from the same
pointer through offsets or pointer casts. Carry its byte offset alongside
the pointer so loads and stores can use array accesses.
"""
function analyze_ptr_carries!(fc::FnCtx, transfers)
    ir = fc.ir
    incoming = Dict{R.Value,Vector{Any}}()
    for tr in transfers, (a, u) in R.bindings(ir, tr)
        u !== nothing && R.def(ir, a) isa R.ArgumentOf && is_ptr_type(static_type(fc, a)) || continue
        push!(get!(Vector{Any}, incoming, a), R.operand(ir, u))
    end
    isempty(incoming) && return
    # Propagate roots through mutually dependent carries until the sets stop
    # growing. An absent input contributes an unknown root. Otherwise we may
    # mistake a pointer from a previous iteration for one into the current array.
    bases = Dict(a => Any[ptr_base(fc, x) for x in xs] for (a, xs) in incoming)
    roots = Dict(a => Set{Any}() for a in keys(bases))
    changed = true
    while changed
        changed = false
        for (a, bs) in bases, b in bs
            add = b isa R.Value && haskey(roots, b) ? roots[b] : (b,)
            for r in add
                r in roots[a] && continue
                push!(roots[a], r); changed = true
            end
        end
    end
    for (a, rs) in roots
        length(rs) == 1 && only(rs) !== nothing && push!(fc.uses.ptrcarries, a)
    end
end

# the pointer `v` is derived from through `add_ptr`, `sub_ptr` and pointer-to-pointer
# `bitcast`s (`v` itself if none); `nothing` for a value that is not a known pointer
function ptr_base(fc::FnCtx, @nospecialize(v))
    ir = fc.ir
    while v isa R.Value
        op = R.defining_op(ir, v)
        op !== nothing && R.kind(ir, op) == k"julia.call" || break
        args = R.operands(ir, op, :args)
        length(args) == 2 || break
        f = R.callee(ir, op)
        f === nothing && break
        f = something(f)
        if f === Core.Intrinsics.add_ptr || f === Core.Intrinsics.sub_ptr
            v = args[1]
        elseif f === Core.Intrinsics.bitcast && (y = args[2]) isa R.Value &&
               is_ptr_type(static_type(fc, y))
            v = y
        else
            break
        end
    end
    return v isa R.Value ? v : nothing
end

## statements

const NOOP_HEADS = (:code_coverage_effect, :meta, :inbounds, :loopinfo, :aliasscope,
                    :popaliasscope, :latestworld, :gc_preserve_end)

"""
    emit_stmt!(fc, stmt, typ) -> Union{Nothing,FlowVal}

Emit a (non control flow) statement of type `typ`, returning its value.
"""
function emit_stmt!(fc::FnCtx, @nospecialize(stmt), @nospecialize(typ))
    if stmt isa Expr
        return emit_expr!(fc, stmt, typ)
    elseif stmt isa Core.PiNode
        return emit_pi!(fc, operand(fc, stmt.val), typ)
    elseif stmt === nothing
        return nothing
    else
        return operand(fc, stmt)
    end
end

"""
    emit_pi!(fc, v, T) -> CGVal

A `PiNode`: `v` narrowed to `T`. Julia's optimizer places narrowing as an assumption, not a
check, sometimes where it does not hold (a value forwarded with a flag saying whether it is
`nothing`, read only where it is not): a boxed value is converted only if it is a `T`, and
is otherwise left undefined (not read).
"""
function emit_pi!(fc::FnCtx, v::CGVal, @nospecialize(T))
    S = v.typ
    ((v.kind === Boxed && layout(fc, S).wtype == fc.cgm.types.jlvalue) || is_union_tuple(S)) && !(S <: T) ||
        return convert_repr(fc, v, T)
    layout(fc, T).kind === Ghost && return convert_repr(fc, v, T)
    t = emit_isa!(fc, v, T)
    isconstant(t) && return constant_value(t) ? convert_repr(fc, v, T) : undef_val(fc, T)
    res = new_val!(fc, T)
    push_val!(fc, t)
    if!(fc.b)
    assign!(fc, res, v)
    end!(fc.b)
    return res
end

function emit_pi!(fc::FnCtx, v::SplitUnion, @nospecialize(T))
    m = findfirst(M -> M === T, v.members)
    return m === nothing ? SplitUnion(T, v.members, v.tag, v.vals) : v.vals[m]
end

function emit_expr!(fc::FnCtx, ex::Expr, @nospecialize(typ))
    head = ex.head
    if head === :call
        return emit_call!(fc, ex, typ)
    elseif head === :invoke
        return emit_invoke!(fc, ex, typ)
    elseif head === :invoke_modify
        # `modifyfield!(x, f, op, v, order)` with the method of `op` resolved (or, of the
        # builtin named second, `modifyglobal!(m, s, op, v)`, `memoryrefmodify!(r, op, v, ...)`)
        f = operand(fc, ex.args[2])
        (isconstant(f) && haskey(ATOMIC_BUILTINS, constant_value(f))) ||
            unsupported("an atomic modification by a builtin not known at compile time")
        args = Any[operand(fc, a) for a in ex.args[3:end]]
        return emit_builtin!(fc, constant_value(f), args, typ)
    elseif head === :new
        T = operand(fc, ex.args[1])
        args = CGVal[operand(fc, a) for a in ex.args[2:end]]
        isconstant(T) || return emit_new_rt!(fc, T, args, typ)
        return emit_new!(fc, constant_value(T), args)
    elseif head === :splatnew
        T = operand(fc, ex.args[1])
        tup = operand(fc, ex.args[2])
        # (of a type known only at run time, as `new` of it: `NamedTuple{names}(t)` of a tuple
        # whose element types are, `splatnew(NamedTuple{names, typeof(t)}, t)`)
        isconstant(T) || return emit_splatnew_rt!(fc, T, tuple_elements(fc, tup), typ)
        return emit_new!(fc, constant_value(T), tuple_elements(fc, tup))
    elseif head === :boundscheck
        cb = Base.JLOptions().check_bounds
        cb == 1 && return const_value(fc, true)
        cb == 2 && return const_value(fc, false)
        return const_value(fc, isempty(ex.args) ? true : ex.args[1] !== false)
    elseif head === :static_parameter
        return const_value(fc, fc.info.mi.sparam_vals[ex.args[1]::Int])
    elseif head === :foreigncall
        return emit_foreigncall!(fc, ex, typ)
    elseif head === :cfunction
        return emit_cfunction!(fc, ex, typ)
    elseif head in NOOP_HEADS
        return nothing
    elseif head === :gc_preserve_begin
        return ghost(Nothing, nothing)
    elseif head === :throw_undef_if_not
        c = convert_repr(fc, operand(fc, ex.args[2]), Bool)
        isconstant(c) && constant_value(c) && return nothing
        push_val!(fc, c)
        emit!(fc.b, :i32_eqz)
        if!(fc.b); throw_error!(fc, Runtime.throw_undefvar_error, const_value(fc, ex.args[1]::Symbol)); end!(fc.b)
        return nothing
    elseif head === :isdefined
        x = ex.args[1]
        x isa GlobalRef && return isdefined_global!(fc, x)
        unsupported("isdefined of ", x)
    elseif head === :the_exception
        return emit_the_exception!(fc)
    else
        unsupported("the expression head ", head)
    end
end

## calls

function emit_call!(fc::FnCtx, ex::Expr, @nospecialize(typ))
    f = operand(fc, ex.args[1])
    (f isa CGVal && isconstant(f)) ||
        unsupported("a call of a function value of type ", f isa CGVal ? f.typ : f)
    fv = constant_value(f)
    # finalizers never run (WasmGC has no way to run code when an object dies): nothing is
    # registered, and the arguments, among them the optimizer's code instance of the
    # finalizer (`Core.finalizer(f, o, inline, ci)`), are not values of the module
    fv === Core.finalizer && return ghost(Nothing, nothing)
    args = Any[any(g -> fv === g, GLOBAL_BUILTINS) ? builtin_operand(fc, a) : operand(fc, a) for a in ex.args[2:end]]
    if fv isa Core.IntrinsicFunction
        return emit_intrinsic!(fc, fv, args, typ)
    elseif fv isa Core.Builtin
        return emit_builtin!(fc, fv, args, typ)
    elseif typ === Union{}
        # an error path whose call was not resolved
        unreachable!(fc.b)
        return bottom()
    else
        unsupported("a dynamic call of ", fv, " with argument types (",
                    join([a isa CGVal ? diagnostic_string(a.typ) : "?" for a in args], ", "), ")")
    end
end

function emit_invoke!(fc::FnCtx, ex::Expr, @nospecialize(typ))
    target = ex.args[1]
    mi = target isa Core.CodeInstance ? CC.get_ci_mi(target) : target
    mi isa Core.MethodInstance || unsupported("an invoke of ", target)
    r = emit_intrinsic_call!(fc, mi, ex, typ)
    r === nothing || return r
    info = get_function!(fc.cgm, mi)
    args = CGVal[operand(fc, a) for a in ex.args[2:end]]
    return emit_call_info!(fc, info, args)
end

"""
    emit_call_info!(fc, info, args) -> CGVal

Call the function `info` with the values `args` (the function object first).
"""
function emit_call_info!(fc::FnCtx, info::FuncInfo, args::Vector{CGVal})
    m = info.mi.def
    if m isa Method && m.isva
        n = Int(m.nargs)
        rest = args[n:end]
        T = info.argtypes[end]
        args = CGVal[args[1:n-1]..., make_tuple(fc, T, rest)]
    end
    length(args) == length(info.argtypes) ||
        unsupported("a call of ", info.mi, " with ", length(args), " arguments")
    for (a, T) in zip(args, info.argtypes)
        v = convert_repr(fc, a, T)
        v.kind === Bottom && return v
        push_val!(fc, v)
    end
    call!(fc.b, info.func)
    if layout(fc, info.rettype).kind === Bottom
        unreachable!(fc.b)
        return bottom()
    end
    return pop_val!(fc, info.rettype)
end

## changes of representation

"""
    convert_repr(fc, v, T) -> CGVal

The value `v` in the representation of type `T` (`v` is of type `T`, or of a type whose
values may be of type `T`): boxing an inline value for an abstract type, unboxing a boxed
value for a concrete one.
"""
function convert_repr(fc::FnCtx, v, @nospecialize(T))
    v = v::CGVal
    v.typ === T && return v
    v.kind === Bottom && return v
    lt = layout(fc, T)
    lv = layout(fc, v.typ)
    if lt.kind === Bottom
        is_unreachable(fc.b) || unreachable!(fc.b)
        return bottom()
    elseif lt.kind === Ghost
        return ghost(T, something(ghost_value(T)))
    elseif lt.kind === Inline
        if lv.kind === Inline
            if !(length(lv.leaves) == length(lt.leaves) &&
                 all(i -> lv.leaves[i].type == lt.leaves[i].type, eachindex(lt.leaves)))
                # tuples of different representations of their elements (an element of a
                # union and one of its types): element by element
                return convert_tuple_elements(fc, v, T)
            end
            return CGVal(T, Inline, v.leaves, v.constant, v.origin)
        elseif lv.kind === Ghost
            # a tuple of singletons as a tuple with elements of unions of them
            return convert_tuple_elements(fc, v, T)
        elseif lv.kind === Boxed && lv.elements !== nothing
            # a tuple of unknown length (an array) as a tuple of known length: its elements
            leaves = LeafVal[]
            for i in 1:fieldcount(T)
                e = convert_repr(fc, tuple_array_get!(fc, v, const_value(fc, i)), fieldtype(T, i))
                append!(leaves, e.leaves)
            end
            return CGVal(T, Inline, leaves)
        elseif lv.kind === Boxed && is_union_tuple(T)
            return unbox_union_tuple!(fc, v, T)
        elseif lv.kind === Boxed
            return unbox!(fc, v, T)
        else
            return no_conversion!(fc, v.typ, T)
        end
    else # Boxed
        if lt.wtype == fc.cgm.types.jlvalue
            # an abstract type: any object (a tuple of unknown length: of its concrete type)
            if is_vararg_tuple(v.typ) && lv.elements !== nothing
                isconstant(v) && return box!(fc, v, T)
                push_val!(fc, v)
                call!(fc.b, tuple_canon_func!(fc.cgm, v.typ))
                return pop_val!(fc, T)
            elseif lv.kind === Boxed
                return CGVal(T, Boxed, v.leaves, v.constant)
            end
            return box!(fc, v, T)
        elseif lv.kind === Boxed && lv.wtype == lt.wtype
            if lt.elements !== nothing && isconcretetype(T) && !isconcretetype(v.typ)
                # a tuple of unknown length as the large tuple it is: its type's object
                return retag_tuple_array!(fc, v, T)
            end
            return CGVal(T, Boxed, v.leaves, v.constant)
        elseif lt.elements !== nothing && lv.kind in (Inline, Ghost) && v.typ <: Tuple
            # a tuple of known length as a tuple of unknown length (an array)
            return new_tuple_array!(fc, T, CGVal[get_field(fc, v, i) for i in 1:fieldcount(v.typ)])
        elseif lv.kind === Boxed && lv.wtype == fc.cgm.types.jlvalue
            if is_vararg_tuple(T) && lt.elements !== nothing
                # any tuple as one of unknown length: an array object
                push_val!(fc, v)
                call!(fc.b, tuple_from_func!(fc.cgm, T))
                return pop_val!(fc, T)
            end
            return unbox!(fc, v, T)
        elseif lt.elements !== nothing && lv.elements !== nothing
            # a tuple as an array object of another storage of its elements
            return convert_tuple_array!(fc, v, T)
        else
            return no_conversion!(fc, v.typ, T)
        end
    end
end

# the tuple `v` as a tuple of type `T`, of another representation of its elements: each element
# in the representation of `T`'s
function convert_tuple_elements(fc::FnCtx, v::CGVal, @nospecialize(T))
    (v.typ <: Tuple && T <: Tuple && !Base.isvatuple(v.typ) && !Base.isvatuple(T) &&
     fieldcount(v.typ) == fieldcount(T)) || return no_conversion!(fc, v.typ, T)
    leaves = LeafVal[]
    for i in 1:fieldcount(T)
        e = convert_repr(fc, get_field(fc, v, i), fieldtype(T, i))
        e.kind === Bottom && return e
        append!(leaves, e.leaves)
    end
    return CGVal(T, Inline, leaves)
end

# the tuple-array object `v` (of a tuple type of unknown length) as an object of the large
# tuple type `T` (of the same Wasm type), which it is: the same array, `T`'s type id
function retag_tuple_array!(fc::FnCtx, v::CGVal, @nospecialize(T))
    l = layout(fc, T)
    emit!(fc.b, :i32_const, typeid!(fc.cgm.types, T))
    emit!(fc.b, :i32_const, 0)
    push_val!(fc, v)
    emit!(fc.b, :struct_get, l.wtype, DATA_FIELD)
    emit!(fc.b, :struct_new, l.wtype)
    return pop_val!(fc, T)
end

# the tuple-array object `v` as one of the tuple type `T` whose elements are stored otherwise
# (a tuple of unknown length, a large tuple): a new array of its elements, each converted
function convert_tuple_array!(fc::FnCtx, v::CGVal, @nospecialize(T))
    lv, lt = layout(fc, v.typ), layout(fc, T)
    mv, mt = lv.elements::MemoryLayout, lt.elements::MemoryLayout
    E = mt.elem.T
    src, dst = new_local!(fc, RefType(mv.array, true)), new_local!(fc, RefType(mt.array, true))
    n, k = new_local!(fc, I32), new_local!(fc, I64)
    push_val!(fc, v)
    emit!(fc.b, :struct_get, lv.wtype, DATA_FIELD)
    emit!(fc.b, :local_tee, src)
    emit_memory_length!(fc, mv)
    emit!(fc.b, :local_tee, n)
    mt.stride != 1 && (emit!(fc.b, :i32_const, mt.stride); emit!(fc.b, :i32_mul))
    emit!(fc.b, :array_new_default, mt.array)
    emit!(fc.b, :local_set, dst)
    if mt.elem.kind !== Ghost
        # (the k-th element, from 1, while there is one)
        emit!(fc.b, :i64_const, 1); emit!(fc.b, :local_set, k)
        block!(fc.b); open_label!(fc)
        loop!(fc.b); open_label!(fc)
        emit!(fc.b, :local_get, k); emit!(fc.b, :local_get, n); emit!(fc.b, :i64_extend_i32_u)
        emit!(fc.b, :i64_gt_s)
        br_if!(fc.b, 1)
        K = CGVal(Int, Inline, LeafVal[k])
        e = mv.elem.kind === Ghost ? ghost(mv.elem.T, something(ghost_value(mv.elem.T))) :
            array_element_get!(fc, src, mv, K)
        e = convert_repr(fc, e, E)
        if e.kind !== Bottom
            leaves = mt.boxed ? box!(fc, e, Any).leaves : e.leaves
            for (j, leaf) in enumerate(leaves)
                emit!(fc.b, :local_get, dst)
                emit!(fc.b, :local_get, k); emit!(fc.b, :i32_wrap_i64); emit!(fc.b, :i32_const, 1); emit!(fc.b, :i32_sub)
                mt.stride != 1 && (emit!(fc.b, :i32_const, mt.stride); emit!(fc.b, :i32_mul))
                j > 1 && (emit!(fc.b, :i32_const, j - 1); emit!(fc.b, :i32_add))
                push_leaf!(fc, leaf)
                mt.boxed && !is_union_tuple(E) && emit!(fc.b, :ref_cast_null, box_type!(fc.cgm.types, E))
                mt.widened && widen_leaf!(fc, mt.elem.leaves[j].type)
                emit!(fc.b, :array_set, mt.array)
            end
        end
        emit!(fc.b, :local_get, k); emit!(fc.b, :i64_const, 1); emit!(fc.b, :i64_add); emit!(fc.b, :local_set, k)
        br!(fc.b, 0)
        end!(fc.b); close_label!(fc)
        end!(fc.b); close_label!(fc)
    end
    emit!(fc.b, :i32_const, typeid!(fc.cgm.types, T))
    emit!(fc.b, :i32_const, 0)
    emit!(fc.b, :local_get, dst)
    emit!(fc.b, :struct_new, lt.wtype)
    return pop_val!(fc, T)
end

"""
    box!(fc, v, T) -> CGVal

The value `v` as an object (a `\$JlValue`), of the abstract type `T`.
"""
function box!(fc::FnCtx, v::CGVal, @nospecialize(T))
    ts = fc.cgm.types
    S = v.typ
    lv = layout(fc, S)
    if isconstant(v)
        g = boxed_object_global!(fc.cgm.image, constant_value(v))
        return CGVal(T, Boxed, LeafVal[Inst(:global_get, g)], v.constant)
    end
    lv.kind === Ghost && unsupported("boxing the ghost ", S, " without its value")
    is_union_tuple(S) && return CGVal(T, Boxed, box_union_tuple!(fc, v).leaves)
    # by a helper per type (outline.jl)
    r = call_outlined!(fc, (:box, S), () -> "box_" * typename_str(S), CGVal[v], Any, box_inline!)
    return CGVal(T, Boxed, r.leaves)
end

function box_inline!(fc::FnCtx, args::Vector{CGVal})
    ts = fc.cgm.types
    v = only(args)
    S = v.typ
    box = box_type!(ts, S)
    emit!(fc.b, :i32_const, typeid!(ts, S))
    emit!(fc.b, :i32_const, 0)
    push_val!(fc, v)
    emit!(fc.b, :struct_new, box)
    return pop_val!(fc, Any)
end

"""
    unbox!(fc, v, T) -> CGVal

The object `v` (a `\$JlValue`) as a value of the concrete type `T` (which it is).
"""
function unbox!(fc::FnCtx, v::CGVal, @nospecialize(T))
    is_union_tuple(T) && return unbox_union_tuple!(fc, v, T)
    lt = layout(fc, T)
    if lt.kind === Boxed
        push_val!(fc, v)
        emit!(fc.b, :ref_cast_null, lt.wtype)
        return pop_val!(fc, T)
    end
    # an inline value, a Memory or a String: in a box, unpacked by a helper per type
    return call_outlined!(fc, (:unbox, T), () -> "unbox_" * typename_str(T),
                          CGVal[CGVal(Any, Boxed, v.leaves)], T, (h, a) -> unbox_inline!(h, a[1], T))
end

function unbox_inline!(fc::FnCtx, v::CGVal, @nospecialize(T))
    ts = fc.cgm.types
    box = box_type!(ts, T)
    push_val!(fc, v)
    emit!(fc.b, :ref_cast_null, box)
    tmp = new_local!(fc, RefType(box, true))
    emit!(fc.b, :local_set, tmp)
    fields = (typedef(ts.mod, box).comp::StructType).fields
    for i in HEADER_FIELDS+1:length(fields)
        emit!(fc.b, :local_get, tmp)
        st = fields[i].storage
        emit!(fc.b, st isa PackedType ? :struct_get_u : :struct_get, box, i - 1)
    end
    return pop_val!(fc, T)
end

## tuples with union elements

# whether the union tuple `v` is of the concrete tuple type `C` (its union elements)
function union_tuple_isa!(fc::FnCtx, v::CGVal, @nospecialize(C))
    res = const_value(fc, true)
    for i in 1:fieldcount(C)
        P = fieldtype(v.typ, i)
        isconcretetype(P) && continue
        e = get_field(fc, v, i)
        t = P isa Union ? emit_isa!(fc, e, fieldtype(C, i)) : union_tuple_isa!(fc, e, fieldtype(C, i))
        isconstant(res) ? (res = t) : (push_val!(fc, res); push_val!(fc, t); emit!(fc.b, :i32_and); res = pop_val!(fc, Bool))
    end
    return res
end

"The union tuple `v` boxed: as the concrete tuple type its elements make it."
function box_union_tuple!(fc::FnCtx, v::CGVal)
    res = new_val!(fc, Any)
    combos = tuple_combinations(v.typ)
    for (k, C) in enumerate(combos)
        if k < length(combos)
            push_val!(fc, union_tuple_isa!(fc, v, C))
            if!(fc.b)
        end
        assign!(fc, res, box!(fc, convert_repr(fc, v, C), Any))
        k < length(combos) && else!(fc.b)
    end
    for _ in 1:length(combos)-1
        end!(fc.b)
    end
    return res
end

"The boxed value `v` as the union tuple type `T`: of whichever of its concrete types it is."
function unbox_union_tuple!(fc::FnCtx, v::CGVal, @nospecialize(T))
    res = new_val!(fc, T)
    combos = tuple_combinations(T)
    x = convert_repr(fc, v, Any)
    for (k, C) in enumerate(combos)
        push_val!(fc, emit_isa!(fc, x, C))
        if!(fc.b)
        assign!(fc, res, convert_repr(fc, convert_repr(fc, x, C), T))
        else!(fc.b)
    end
    unreachable!(fc.b)
    for _ in 1:length(combos)
        end!(fc.b)
    end
    return res
end

# a value of type `S` where one of type `T` is expected, of another representation: where
# the types have no value in common, code that does not run (inference put it there,
# after a test that cannot pass), a trap; else unsupported
function no_conversion!(fc::FnCtx, @nospecialize(S), @nospecialize(T))
    typeintersect(S, T) === Union{} || unsupported("a conversion from ", S, " to ", T)
    is_unreachable(fc.b) || unreachable!(fc.b)
    return bottom()
end
