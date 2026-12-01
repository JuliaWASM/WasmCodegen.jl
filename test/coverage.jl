# Base functionality found missing by sweeping WasmTarget.jl's catalogue of operations (and
# programs beyond it): results reduced to a checksum of their bytes

checksum(s::String) = foldl((h, b) -> h * 31 + b, codeunits(s); init=UInt64(length(s)))

const CASE_STRS = ("hello World", "αβγ ünïcödé", "ǅemal ß", "")
case_upper(i::Int) = checksum(uppercase(CASE_STRS[i]) * lowercase(CASE_STRS[i]) * titlecase(CASE_STRS[i]))
case_chars(i::Int) = (c = ('a', 'É', 'Σ', 'ǅ', '7')[i]; (isuppercase(c), islowercase(c), uppercase(c), lowercase(c)))
padded(i::Int) = checksum(lpad(CASE_STRS[i], 14, '*') * rpad(CASE_STRS[i], 13) * string(textwidth(CASE_STRS[i])))

const NUM_STRS = ("12.5", " -3e2 ", "1e500", "0x1p3", "x", "", "1 x")
parse_float(i::Int) = something(tryparse(Float64, NUM_STRS[i]), -0.5)
parse_float_sub(i::Int) = something(tryparse(Float64, SubString("[" * NUM_STRS[i] * "]", 2, ncodeunits(NUM_STRS[i]) + 1)), -0.5)
parse_float32(i::Int) = something(tryparse(Float32, NUM_STRS[i]), -0.5f0)

half_arith(a::Float64, b::Float64) = (x = Float16(a); y = Float16(b); (x + y, x * y, x / y, x < y, Float64(sqrt(abs(x))), Float32(x)))
half_string(a::Float64) = checksum(string(Float16(a)))

# (`string` of values of at most four types: Julia 1.12 loops over them, a union it splits)
symbol_string(i::Int) = checksum(string(Symbol("sym", i)) * string(:abc, i, 'c', 1.5) * string(nothing))
type_string(i::Int) = checksum(string(i > 0 ? Int64 : Float64) * string(typeof((i, 2.5))))
shown(i::Int) = checksum(sprint(show, [i, 2]) * repr((i, 1.5, "s")) * repr([1.5, 2.0 * i]) * repr(Float16[i]))

# tuples with union elements: inline, boxed as one of their concrete types
function union_tuples(i::Int)
    t = (i > 1, findfirst(==(i), [1, 3, 5]), i * 1.5)
    v = Any[t, 1]
    u = v[1]::Tuple{Bool,Union{Nothing,Int},Float64}
    w = Tuple{Bool,Union{Nothing,Int},Float64}[t, (true, nothing, 0.5)]
    (t[2] === nothing ? -1 : t[2]::Int, u === t, u[3], w[1][2] === t[2], t isa Tuple{Bool,Int,Float64},
     w[2][2] === nothing, any(>(i), 1:5), all(<(i), 1:5))
end

# an if yielding `nothing` itself on one side and a value of a union on the other
@noinline maybe_vec(i::Int) = i > 2 ? [1.0, 2.0 * i] : nothing
function nothing_merge(i::Int)
    x = i > 0 ? maybe_vec(i) : nothing
    y = i > 1 ? nothing : maybe_vec(i + 3)
    (x === nothing ? -1.0 : sum(x), y === nothing ? -2.0 : sum(y))
end

# LLVM intrinsics through `ccall(..., llvmcall, ...)` on vectors (tuples of VecElements), loaded
# and stored through pointers (LinearSolve's blocked LU kernel); exact products, so that fusing
# the multiply-add or not gives the same result
const V4 = NTuple{4,VecElement{Float64}}
vfma(a::V4, b::V4, c::V4) = ccall("llvm.fmuladd.v4f64", llvmcall, V4, (V4, V4, V4), a, b, c)
function vector_fma(n::Int)
    v = collect(1.0:8.0) .* n
    GC.@preserve v begin
        p = pointer(v)
        a = unsafe_load(Ptr{V4}(p))
        b = unsafe_load(Ptr{V4}(p + 32))
        unsafe_store!(Ptr{V4}(p + 32), vfma(a, b, ntuple(_ -> VecElement(0.5), 4)))
    end
    return ntuple(i -> v[i], Val(8))
end

# modules as values (SciMLLogging passes the logging module along)
@noinline pick_module(i::Int) = i > 0 ? Base : Core
modules(i::Int) = (checksum(string(nameof(pick_module(i)))), pick_module(i) === Base, pick_module(i) === pick_module(-i))

# paths: Base splits them with regular expressions, here by their bytes
const PATHS = ("/home/user/file.jl", "a/b/", "//x", "name.tar.gz", ".bashrc", "dir/..", "", "é/ü.txt")
paths(i::Int) = (p = PATHS[i]; checksum(join((basename(p), dirname(p), splitext(p)..., splitdir(p)...), "|")) + isdirpath(p))
clock(i::Int) = (t = time_ns(); s = sum(1:i); time_ns() >= t && s >= 0)

# objectid of an immutable with a field stored inline of a union (the member it holds)
struct WithUnion
    a::Int
    b::Union{Nothing,Bool}
end
union_field_ids(i::Int) = (objectid(WithUnion(i, nothing)), objectid(WithUnion(i, i > 0)),
                           objectid(Any[WithUnion(i, true)][1]))

# IdDict: identity hash tables (the C runtime's), built at run time and at compile time (laid
# out natively by the same hash)
const IDD = IdDict{Any,Int}(:a => 1, "s" => 2, 3 => 3, 2.5 => 4, (1, 2) => 5)
function iddicts(n::Int)
    d = IdDict{Any,Int}()
    ks = [Int[k] for k in 1:n]  # mutable keys: by identity
    for (k, v) in enumerate(ks)
        d[v] = k
    end
    d[:sym] = -1; d["str"] = -2; d[2.5] = -3; d[nothing] = -4
    s = sum(k -> d[k], ks; init=0)
    n > 0 && delete!(d, ks[1])
    delete!(d, nothing)
    return (length(d), s, get(d, [1], 0), n > 0 && haskey(d, ks[1]), d[:sym] + d["str"] + d[2.5],
            get(IDD, :a, 0) + get(IDD, "s", 0) + get(IDD, 3, 0) + get(IDD, 2.5, 0) + get(IDD, (1, 2), 0),
            sum(values(d)), haskey(d, nothing))
end

# deepcopy: of immutable structs (the generic method: their fields, through `jl_new_structv`),
# arrays and memory (through an IdDict)
struct Pair3
    a::Vector{Int}
    b::Tuple{Float64,String}
    c::Vector{Int}
end
function deepcopies(n::Int)
    v = collect(1:n)
    p = Pair3(v, (1.5, "x"), v)
    q = deepcopy(p)
    q.a[1] = -1
    return (p.a[1], q.c[1], q.a === q.c, q.a === p.a, q.b === p.b, sum(deepcopy([v, v])[2]))
end

# locks and atomic fields, in a program of one task (a lock is never contended)
const RLOCK = ReentrantLock()
const SLOCK = Threads.SpinLock()
mutable struct Atomics
    @atomic n::Int
    @atomic s::Union{Nothing,String}
end
function locks(i::Int)
    s = Ref(0)
    lock(RLOCK) do
        lock(() -> (s[] += i), RLOCK)  # (reentrant)
    end
    lock(SLOCK); s[] += 1; unlock(SLOCK)
    c = Atomics(i, nothing)
    old = @atomicswap c.n = 5
    r = @atomicreplace c.n 5 => 7
    r2 = @atomicreplace c.n 5 => 9
    m = @atomic c.n += 3
    once = @atomiconce c.s = "x"
    return (s[], old, r.success, r2.success, r2.old, c.n, m, islocked(RLOCK),
            trylock(RLOCK) && (unlock(RLOCK); true), once, c.s === "x")
end

# Threads.Atomic (Julia 1.12 writes its operations as LLVM IR)
function atomics(i::Int)
    a = Threads.Atomic{Int}(i)
    Threads.atomic_add!(a, 3); Threads.atomic_sub!(a, 1)
    x = Threads.atomic_cas!(a, i + 2, 10)
    y = Threads.atomic_xchg!(a, 4)
    Threads.atomic_max!(a, 7); Threads.atomic_min!(a, 5); Threads.atomic_or!(a, 8)
    f = Threads.Atomic{Float64}(1.5)
    Threads.atomic_add!(f, 2.0)
    z = Threads.atomic_cas!(f, 3.5, -1.0)
    return (a[], x, y, f[], z)
end

@testset "coverage" begin
    for i in 0:1
        @wtest union_field_ids(i)
    end
    for i in 0:2
        @wtest atomics(i)
    end
    for i in 0:2
        @wtest locks(i)
    end
    for n in 1:3
        @wtest deepcopies(n)
    end
    for n in (0, 1, 5, 40, 300)
        @wtest iddicts(n)
    end
    for n in 0:2
        @wtest vector_fma(n)
    end
    for i in -1:1
        @wtest modules(i)
    end
    for i in eachindex(PATHS)
        @wtest paths(i)
    end
    @wtest clock(3)
    for i in 0:4
        @wtest nothing_merge(i)
    end
    for i in 0:5
        @wtest union_tuples(i)
    end
    for i in 1:4
        @wtest case_upper(i)
        @wtest padded(i)
    end
    for i in 1:5
        @wtest case_chars(i)
    end
    for i in eachindex(NUM_STRS)
        @wtest parse_float(i)
        @wtest parse_float_sub(i)
        @wtest parse_float32(i)
    end
    for (a, b) in ((1.5, 2.25), (65504.0, 2.0), (1e-6, 3.0), (-0.0, NaN), (0.1, 0.2))
        @wtest half_arith(a, b)
        @wtest half_string(a)
    end
    for i in 0:2
        @wtest symbol_string(i)
        @wtest type_string(i)
        @wtest shown(i)
    end
end

# atomic operations on the elements of an AtomicMemory (`@atomic m[i] ...`: memoryrefmodify!,
# memoryrefswap!, memoryrefreplace!, memoryrefsetonce!) and on globals of a binding known at
# compile time (swapglobal!, modifyglobal!, replaceglobal!, setglobalonce!): with one thread, the
# reads and writes they are
function amem_ops(i::Int)
    m = AtomicMemory{Int}(undef, 2)
    @atomic m[1] = i
    @atomic m[2] = 0
    a = @atomic m[1] += 1
    b = (@atomic m[2] max i).second
    c = @atomicswap m[1] = 7
    r1 = @atomicreplace m[2] i => 9
    r2 = @atomicreplace m[2] i => 11
    return (a, b, c, r1.old, r1.success, r2.old, r2.success, @atomic(m[1]), @atomic(m[2]))
end
function amem_once(i::Int)
    m = AtomicMemory{Any}(undef, 1)
    x = @atomiconce m[1] = i
    y = @atomiconce m[1] = 0
    return (x, y, (@atomic m[1])::Int)
end
amem_bounds(i::Int) = (m = AtomicMemory{Int}(undef, 2); @atomic m[1] = 0; @atomic m[2] = 0; @atomic m[i] += 1)
global COV_G::Int = 0
global COV_G_ANY::Any = nothing
global COV_G_ONCE::Int
function glob_ops(i::Int)
    global COV_G = 3
    a = swapglobal!(@__MODULE__, :COV_G, i)
    b = modifyglobal!(@__MODULE__, :COV_G, +, 1)
    r1 = replaceglobal!(@__MODULE__, :COV_G, i + 1, 10)
    r2 = replaceglobal!(@__MODULE__, :COV_G, i + 1, 20)
    global COV_G_ANY = nothing
    c = swapglobal!(@__MODULE__, :COV_G_ANY, i)
    return (a, b.first, b.second, r1.old, r1.success, r2.old, r2.success, COV_G, c === nothing, COV_G_ANY::Int)
end
# (a modifier that throws: the location as it was)
cov_thrower(a::Int, b::Int) = throw(DivideError())
function amem_throws(i::Int)
    m = AtomicMemory{Int}(undef, 1)
    @atomic m[1] = i
    r = try (@atomic m[1] cov_thrower 1); 0 catch e; e isa DivideError ? 1 : 2 end
    return (r, @atomic m[1])
end
# (an element of a union of isbits types: unset in a new atomic memory natively, which the module cannot tell)
amem_once_union(i::Int) = (m = AtomicMemory{Union{Nothing,Int}}(undef, 1); @atomiconce m[1] = i)
# (in an ordinary memory it is set natively too)
mem_once_union(i::Int) = (m = Memory{Union{Nothing,Int}}(undef, 1); Core.memoryrefsetonce!(Core.memoryrefnew(m), i, :not_atomic, :not_atomic, true))
# (a type as the function of a modify)
struct CovCount; n::Int; end
CovCount(a::CovCount, i::Int) = CovCount(a.n + i)
amem_ctor(i::Int) = (m = AtomicMemory{CovCount}(undef, 1); @atomic m[1] = CovCount(i); (@atomic m[1] CovCount 3).second.n)
# (and a callable whose only field is a type: nothing stored)
struct CovAddAs{T}; typ::Type{T}; end
(a::CovAddAs)(x, y) = a.typ(x + y)
const COV_ADDAS = CovAddAs(Int)
amem_addas(i::Int) = (m = AtomicMemory{Int}(undef, 1); @atomic m[1] = i; (@atomic m[1] COV_ADDAS 3).second)
# (a parametric type, and a callable with a field that is stored)
struct CovAcc{T}; x::T; end
CovAcc(a::CovAcc, i::Int) = CovAcc(a.x + i)
amem_acc(i::Int) = (m = AtomicMemory{CovAcc{Int}}(undef, 1); @atomic m[1] = CovAcc(i); (@atomic m[1] CovAcc 3).second.x)
struct CovScale; k::Int; end
(s::CovScale)(x, y) = s.k * (x + y)
const COV_SCALE = CovScale(5)
amem_scale(i::Int) = (m = AtomicMemory{Int}(undef, 1); @atomic m[1] = i; (@atomic m[1] COV_SCALE 3).second)
glob_once(i::Int) = (a = setglobalonce!(@__MODULE__, :COV_G_ONCE, i); b = setglobalonce!(@__MODULE__, :COV_G_ONCE, 0); (a, b, COV_G_ONCE))

@testset "atomics on memory and globals" begin
    @wtest amem_ops(4)
    @wtest amem_once(4)
    @wtest amem_bounds(2)
    @wtest amem_bounds(3)   # (a BoundsError natively: a trap)
    @wtest glob_ops(4)
    @wtest amem_throws(4)
    @test amem_once_union(4)
    err = try; wcompile(amem_once_union, (Int,)); catch e; e; end
    @test err isa WasmCodegen.UnsupportedConstructs && occursin("memoryrefsetonce!", sprint(showerror, err)) &&
          occursin("Union{Nothing, Int64}", sprint(showerror, err))
    @wtest mem_once_union(4)
    @wtest amem_ctor(4)
    @wtest amem_addas(4)
    @wtest amem_acc(4)
    @wtest amem_scale(4)
    # (compiled before the native run defines the global: the module's image has it undefined)
    c = wcompile(glob_once, (Int,))
    @test wasm_run(c, "glob_once", 4; rettype=Tuple{Bool,Bool,Int}) == (true, false, 4)
end
