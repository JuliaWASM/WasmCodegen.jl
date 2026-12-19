# Unsetting inline elements that hold references: Base's `_unsetindex!` (`deleteat!`,
# `resize!`, `empty!`, copying an undefined element over an assigned one) stores null
# pointers into them; the element becomes undefined, as natively (`isassigned` false). Two
# layouts: a box per element (SubString, Tuple{String,Int}) and a reference per leaf
# (Tuple{String,String}, UnionRefs). In Wasm the unset is `Runtime.unset_element!` (the
# patch `trim/wasm-memory.jl`); a lone null store into such an element stays unsupported.
function unset_probe(::Type{T}, mk) where {T}
    v = Vector{T}(undef, 3)
    v[1] = mk(1); v[2] = mk(2); v[3] = mk(3)
    deleteat!(v, [1])
    a = isassigned(v, 1) && isassigned(v, 2)
    resize!(v, 1); resize!(v, 3)
    b = (isassigned(v, 1), isassigned(v, 2), isassigned(v, 3))
    dst = Memory{T}(undef, 2)
    dst[1] = mk(4); dst[2] = mk(5)
    copyto!(dst, Memory{Union{Nothing,T}}(undef, 2))  # (a different element type: element by element)
    c = (isassigned(dst, 1), isassigned(dst, 2))
    w = [mk(k) for k in 1:5]
    popfirst!(w); pop!(w); deleteat!(w, 2)
    empty!(w); sizehint!(w, 4); resize!(w, 2)
    d = (isassigned(w, 1), isassigned(w, 2))
    return (a, b, c, d, length(w))
end
unset_substring(n::Int) = unset_probe(SubString{String}, k -> SubString(string("ab", k + n), 2))
unset_tuple_si(n::Int) = unset_probe(Tuple{String,Int}, k -> (string(k + n), k))
unset_tuple_ss(n::Int) = unset_probe(Tuple{String,String}, k -> (string(k + n), "x"))

struct UnsetUnionRefs
    x::Union{Nothing,Int32}
    y::Any
end
unset_unionrefs(n::Int) = unset_probe(UnsetUnionRefs, k -> UnsetUnionRefs(Int32(k + n), "alive"))

# elements boxed natively (one pointer each: tuples with union fields) that Wasm stores as a
# reference per leaf: the null pointer Base's `_unsetindex!` stores over the element (`pop!`,
# `resize!`, `deleteat!`, `filter`) nulls all of its leaves, not one leaf of another element
function unset_union_tuples(::Type{T}, mk, key) where {T}
    v = T[mk(k) for k in 1:7]
    pop!(v); resize!(v, 5); deleteat!(v, 2)
    w = Base.filter(x -> x !== v[3], v)
    d = 0
    for x in v, y in w   # (every leaf of every element read: a null one traps)
        d = 31 * d + key(x) - key(y)
    end
    return (length(v), length(w), d, isassigned(v.ref.mem, 6), isassigned(v.ref.mem, 7))
end
unset_union_tuple_is(n::Int) =
    unset_union_tuples(Tuple{Union{Nothing,Int},Union{Nothing,String}}, k -> (k + n, isodd(k) ? string(k) : nothing),
                       x -> something(x[1], 0) + sizeof(something(x[2], "--")))
unset_union_tuple_uss(n::Int) =
    unset_union_tuples(Tuple{Union{Nothing,Base.UUID},Union{Nothing,Vector{Int}},Union{Nothing,Vector{Int}}},
                       k -> (Base.UUID(UInt128(k + n)), nothing, [k]),
                       x -> Int(something(x[1]).value % 1000) + sum(something(x[3])) + (x[2] === nothing ? 0 : 7))

# single null stores into an inline element (not an unset): to be rejected, not miscompiled
function clear_pointer_field(n::Int)
    m = Memory{Tuple{Ptr{Cvoid},Int}}(undef, 1)
    m[1] = (Ptr{Cvoid}(UInt(n)), n)
    GC.@preserve m unsafe_store!(Ptr{Ptr{Cvoid}}(pointer(m)), C_NULL)
    return (m[1][1] == C_NULL, m[1][2])
end
function clear_numeric_word(n::Int)
    m = Memory{Tuple{String,Int}}(undef, 1)
    m[1] = ("alive", n)
    GC.@preserve m unsafe_store!(Ptr{Ptr{Cvoid}}(pointer(m) + 8), C_NULL)
    return isassigned(m, 1)
end
function clear_union_word(n::Int)
    m = Memory{UnsetUnionRefs}(undef, 1)
    m[1] = UnsetUnionRefs(Int32(n), "alive")
    GC.@preserve m unsafe_store!(Ptr{Ptr{Cvoid}}(pointer(m)), C_NULL)
    return isassigned(m, 1)
end

@testset "unsetting inline elements" begin
    # the oracle is Base's own `_unsetindex!`: in a fresh Julia 1.13.2 without the patches,
    # each probe returns this (checked when written; the probes run natively here with the
    # patch, whose native `unset_element!` does Base's stores)
    UNPATCHED = (true, (true, false, false), (false, false), (false, false), 2)
    for f in (unset_substring, unset_tuple_si, unset_tuple_ss, unset_unionrefs)
        @test f(1) == UNPATCHED
    end
    @wtest unset_substring(1)
    @wtest unset_tuple_si(1)
    @wtest unset_tuple_ss(1)
    @wtest unset_unionrefs(1)
    @test !Base.allocatedinline(Tuple{Union{Nothing,Int},Union{Nothing,String}})
    @wtest unset_union_tuple_is(1)
    @wtest unset_union_tuple_uss(1)
    for f in (clear_pointer_field, clear_numeric_word, clear_union_word)
        @test_throws WasmCodegen.UnsupportedConstructs WasmCodegen.compile(f, (Int,))
    end
end

@static if VERSION >= v"1.14-"
    function unset_memoryref(n::Int, atomic::Bool)
        r = Core.memoryrefnew(Memory{Int}(undef, n))
        Core.memoryrefunset!(r, atomic ? :monotonic : :not_atomic, false)
        return n
    end

    function unset_error(atomic::Bool)
        try
            unset_memoryref(0, atomic)
            return 0
        catch e
            return e isa BoundsError ? 1 : e isa ConcurrencyViolationError ? 2 : 3
        end
    end
    function unset_atomic_union(n::Int)
        m = AtomicMemory{Union{Nothing,Int}}(undef, n)
        Core.memoryrefunset!(Core.memoryrefnew(m), :release, true)
    end

    function unset_slot(x, i)
        m = Memory{typeof(x)}(undef, 3)
        fill!(m, x)
        r = Core.memoryrefnew(Core.memoryrefnew(m), i, true)
        Core.memoryrefunset!(r, :not_atomic, true)
        return isassigned(m, 1), isassigned(m, 2), isassigned(m, 3)
    end
    unset_slots(i::Int) = (unset_slot("s", i), unset_slot(("s", "t"), i), unset_slot(("s", i), i))
    function unset_bits(n::Int)
        m = Memory{Int}(undef, 1)
        m[1] = n
        Core.memoryrefunset!(Core.memoryrefnew(m), :not_atomic, false)
        return m[1]
    end
    function unset_atomic(n::Int)
        m = AtomicMemory{Any}(undef, 1)
        r = Core.memoryrefnew(m)
        Core.memoryrefset!(r, n, :monotonic, true)
        Core.memoryrefunset!(r, :release, true)
        return Core.memoryref_isassigned(r, :monotonic, true)
    end

    @testset "unsetting a memory reference" begin
        @test unset_slots(2) === ntuple(_ -> (true, false, true), 3)
        @test unset_bits(42) == 42
        @test !unset_atomic(1)
        @wtest unset_slots(2)
        @wtest unset_bits(42)
        @wtest unset_atomic(1)
        @test_throws BoundsError unset_memoryref(0, false)
        @test_throws ConcurrencyViolationError unset_memoryref(0, true)
        @wtest unset_error(false)
        @wtest unset_error(true)
        err = try
            WasmCodegen.compile(unset_atomic_union, (Int,))
            nothing
        catch e
            e
        end
        @test err isa WasmCodegen.UnsupportedConstructs &&
              occursin("unsetting an atomic union element", sprint(showerror, err))
        @wtest unset_memoryref(1, false)
        @wtest unset_memoryref(0, false)
        @wtest unset_memoryref(0, true)
    end
end
