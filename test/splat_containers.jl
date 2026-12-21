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
