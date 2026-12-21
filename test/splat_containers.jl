# Splatting containers of unknown length into a tuple (`Core._apply_iterate(iterate, tuple, …)`):
# those whose elements the builtin reads itself (`SimpleVector`, `GenericMemory`, `Array`, `Tuple`,
# `NamedTuple`), also of a type known only at run time, and more than one.

module SplatContainerTests

using Test
using ..Main: @wtest, WasmCodegen, wcompile, test_config, wasm_run, LAST_OUTPUT

mutable struct Mut; x::Int; end
const MUT = Mut(9)

score(@nospecialize(v)) = v isa Int ? v : v isa String ? 100 * ncodeunits(v) : v isa Float64 ? round(Int, 10v) :
                          v isa Vector{Int} ? 1000 * sum(v) : v isa BitVector ? 7 * length(v) + count(v) :
                          v === MUT ? 5 : v === nothing ? 3 : v isa Vector{Float64} ? length(v) : v isa Int32 ? 11 : -1
function digest(t::Tuple)
    s = 0
    for i in 1:length(t)
        s = 31s + score(t[i])
    end
    return (length(t), s)
end
caught(f::F) where {F} = try digest(f()) catch e; e isa UndefRefError ? (-1, 0) : (-2, 0) end

# one Memory{Any} (as `Base.merge_fallback` builds the fields of its result), with an element
# never stored: an UndefRefError
function memory_any(n::Int, k::Int)
    m = Memory{Any}(undef, n)
    for i in 1:n
        i == k || (m[i] = isodd(i) ? i : i == 2 ? "ab" : MUT)
    end
    return caught(() -> (m...,))
end
# the tuple is not the memory: a later store does not change it
memory_copied(n::Int) = (m = Memory{Any}(undef, n); fill!(m, 1); t = (m...,); m[1] = "abc"; digest(t))
typed_memory(n::Int) = (m = Memory{Int32}(undef, n); fill!(m, Int32(4)); digest((m...,)))
@noinline matrix(A::Matrix{Float64}) = (A...,)
of_matrix(n::Int) = digest(matrix(fill(0.5, n, 2)))
@noinline of_svec(s::Core.SimpleVector) = digest((s...,))
const SVECS = [Core.svec(), Core.svec(1, "a", nothing)]
svec_at(i::Int) = of_svec(SVECS[i])

# of one of several types, known only at run time (as `copy(::MTKParameters)` splats a vector of
# vectors): a small union, an abstract one
const VECTORS = Union{Vector{AbstractVector},Vector{BitVector}}[AbstractVector[[1, 2], [2.5]], BitVector[[true, false]], AbstractVector[]]
union_at(i::Int) = digest((VECTORS[i]...,))
const ARRAYS = Array[[1, 2], ["a", "bc"], fill(1.5, 2, 2), Any[MUT, nothing, 1], Union{Int,Nothing}[1, nothing], Nothing[nothing, nothing]]
array_at(i::Int) = digest((ARRAYS[i]...,))
array_undef(i::Int) = (v = Vector{Any}(undef, 2); v[i] = 1; HOLD[1] = v; caught(() -> (HOLD[1]...,)))
const HOLD = Array[Int[]]
const FEW = Union{Vector{Int},Tuple{Int,String},@NamedTuple{a::String,b::Float64},Memory{Any},Core.SimpleVector}[
    [1, 2, 3], (4, "abc"), (a="x", b=2.5), (m = Memory{Any}(undef, 2); m[1] = 1; m[2] = MUT; m), Core.svec("ab", 2)]
few_at(i::Int) = digest((FEW[i]...,))
# a tuple whose type is not known, and one the module does not have the type of
const TUPLES = Tuple[(1, "a"), (), (2.5, nothing, 3)]
tuple_at(i::Int) = digest((0, TUPLES[i]...))

# several, with elements between them: in their order
several(i::Int, j::Int) = digest((7, VECTORS[i]..., "mid", ARRAYS[j]..., FEW[2]...))
@noinline two(a::Vector{Int}, b::Vector{Int}) = (a..., b...)
two_vectors(n::Int) = digest(two(collect(1:n), collect(1:2n)))
# (of the first undefined one, no element of a later one read)
two_undef(n::Int) = (a = Vector{Any}(undef, n); caught(() -> (1, a..., ARRAYS[1]...)))
# its type: the concrete one of the elements, as natively
type_of(i::Int) = (t = (FEW[i]...,); (typeof(t) === Tuple{Int,Int,Int}, typeof(t) === Tuple{Int,String},
                                      typeof(t) === Tuple{String,Float64}, t === (4, "abc")))

# unsupported: a container whose elements are `iterate`d, a call natively dispatched
const ITERS = Any[1:2, [1]]
iterated(i::Int) = length((ITERS[i]...,))

## into `Core.apply_type`: `Tuple{v...}`, of as many parameters as the containers have at run time

# (natively each result, by the types named here; the errors by kind and what they hold)
const PARAMS = Any[Int, String, Float64, "a", 3, Union{}, Vararg{Int}, Symbol]
params(a::Int, b::Int, n::Int) = (v = Any[]; for i in 1:n; push!(v, PARAMS[isodd(i) ? a : b]); end; v)
apply_error(@nospecialize(e)) =
    e isa TypeError ? (e.func === :Tuple ? -10 : e.func === :Type ? -20 : e.func === :Bounded ? -30 : -40) +
                      (e.got === String ? -1 : e.got === 3 ? -2 : e.got isa String ? -3 : e.got isa Core.TypeofVararg ? -4 : -5) :
    e isa UndefRefError ? -50 :
    e isa ErrorException ? (m = e.msg; m isa String ? (occursin("closed-world limit", m) ? -60 : occursin("not supported", m) ? -70 :
                            occursin("Tuple field type cannot be Union{}", m) ? -80 : occursin("too many parameters", m) ? -90 : -95) : -96) : -97
macro applied(ex)
    return :(try
        $(esc(ex))
    catch e
        apply_error(e)
    end)
end
function which_tuple(@nospecialize(T))
    return T === Tuple{} ? 1 : T === Tuple{Int} ? 2 : T === Tuple{Int,String} ? 3 : T === Tuple{Int,String,Int} ? 4 :
           T === Tuple{Float64,Float64,Float64,Float64} ? 5 : T === Tuple{3,Int} ? 6 :
           T === NTuple{20,Int} ? 7 : T === Tuple{Int,Int,Int} ? 8 : 0
end
tuple_of(a::Int, b::Int, n::Int) = @applied(which_tuple(Tuple{params(a, b, n)...}))
tuple_after(a::Int, b::Int, n::Int) = @applied(which_tuple(Tuple{Int,params(a, b, n)...}))
tuple_undef(n::Int) = @applied(which_tuple(Tuple{Vector{Any}(undef, n)...}))
# the type `Base.merge_types` makes, of a type each of its field's
field_tuple(i::Int) = (x = FEW[i]; which_tuple(Tuple{Any[typeof(e) for e in (x...,)]...}))
# of another type than `Tuple`
struct Bounded{T<:Integer,S,N} end
function bounded_of(a::Int, b::Int, n::Int)
    return @applied begin
        T = Bounded{params(a, b, n)...}
        T === Bounded{Int,String,Int} ? 1 : T === Bounded{Int,3,Int} ? 2 : 0
    end
end
dict_of(a::Int, b::Int, n::Int) =
    @applied((T = Dict{Int,params(a, b, n)...}; T === Dict{Int,String} ? 1 : T === Dict{Int,Int} ? 2 : 0))
# (of a tuple of known length: its elements)
known_of(a::Int, b::Int) = @applied((T = Dict{(PARAMS[a], PARAMS[b])...}; T === Dict{Int,String} ? 1 : 0))
# unsupported: a type applied that is not known at compile time
const WRAPPERS = Any[Vector, Set]
wrapper_of(i::Int, n::Int) = WRAPPERS[i]{params(1, 1, n)...} === Vector{Int}

@testset "splatting containers of unknown length into apply_type" begin
    for n in 0:3
        @wtest tuple_of(1, 2, n)
    end
    @wtest tuple_of(3, 3, 4)
    @wtest tuple_of(5, 1, 2)
    @wtest tuple_of(1, 1, 20)
    @wtest tuple_after(2, 1, 0)
    @wtest tuple_after(2, 1, 2)
    # the errors: a parameter that may not be one, a `Vararg` not last, a `Union{}` element
    for (a, b, n) in ((4, 1, 1), (1, 4, 2), (7, 1, 2), (6, 1, 1), (1, 6, 40), (4, 7, 3))
        @wtest tuple_of(a, b, n)
    end
    @wtest tuple_undef(0)
    @wtest tuple_undef(3)
    for i in (1, 2)
        @wtest field_tuple(i)
    end
    for (a, b, n) in ((1, 2, 3), (1, 5, 3), (2, 1, 3), (4, 1, 3), (1, 4, 3), (1, 2, 4), (2, 1, 4), (2, 1, 1), (4, 2, 1))
        @wtest bounded_of(a, b, n)
    end
    for (a, b, n) in ((2, 1, 1), (1, 1, 1), (4, 1, 1), (2, 1, 2))
        @wtest dict_of(a, b, n)
    end
    @wtest known_of(1, 2)
    @wtest known_of(4, 2)
    # what the module cannot do is an error that says so: a type its code does not name; a last
    # `Vararg`, which changes the number of parameters; fewer parameters than variables
    for (f, args, code) in ((tuple_of, (8, 8, 2), -60), (tuple_of, (8, 8, 41), -60), (tuple_of, (1, 7, 2), -70),
                            (bounded_of, (1, 2, 2), -70), (dict_of, (1, 1, 0), -70))
        r = wasm_run(wcompile(f, (Int, Int, Int)), string(nameof(f)), args...; rettype=Int)
        @test r == code || (r isa Tuple && r[1] === :trap)
        @test occursin(code == -60 ? "closed-world limit" : "not supported", LAST_OUTPUT[])
    end
    @test try
        WasmCodegen.compile(wrapper_of, (Int, Int); config=test_config()); false
    catch e
        e isa WasmCodegen.UnsupportedConstructs &&
            occursin("splatting into a call of apply_type, of a type not known at compile time", sprint(showerror, e))
    end
end

@testset "splatting containers of unknown length into a tuple" begin
    for (n, k) in ((0, 0), (1, 0), (5, 0), (5, 3), (3, 1))
        @wtest memory_any(n, k)
    end
    @wtest memory_copied(2)
    @wtest typed_memory(3)
    @wtest of_matrix(2)
    for i in 1:2
        @wtest svec_at(i)
        @wtest array_undef(i)
    end
    for i in eachindex(VECTORS)
        @wtest union_at(i)
        @wtest tuple_at(i)
        @wtest several(i, i + 1)
        @wtest two_vectors(i - 1)
        @wtest two_undef(i - 1)
        @wtest type_of(i)
    end
    # (of elements whose tuple type the module does not have, `typeof` is the closed world's error)
    let got = wasm_run(wcompile(type_of, (Int,)), "type_of", 4; rettype=NTuple{4,Bool})
        @test got isa Tuple && got[1] === :trap
        @test occursin("typeof of a tuple whose concrete type the module does not have", LAST_OUTPUT[])
    end
    for i in eachindex(ARRAYS)
        @wtest array_at(i)
    end
    for i in eachindex(FEW)
        @wtest few_at(i)
    end
    @test try
        WasmCodegen.compile(iterated, (Int,); config=test_config()); false
    catch e
        e isa WasmCodegen.UnsupportedConstructs && occursin("splatting a Any into a tuple", sprint(showerror, e))
    end
end

end
