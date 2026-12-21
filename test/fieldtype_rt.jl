# `fieldtype(T, f)` of a type known only at run time: from a table of the builtin's results for
# the module's types (`Runtime.field_types`), with its errors, by name and by index.

module FieldtypeRTTests

using Test
using ..Main: @wtest, WasmCodegen, wcompile

struct P{T}; x::T; y::Vector{T}; end
struct Q; y::String; z::Union{Nothing,Int}; end
abstract type Abs end

# (natively each result is a type or a TypeVar: by what it is of the types named here)
which(@nospecialize(r)) =
    r === Int ? 1 : r === String ? 2 : r === Float64 ? 3 : r === Vector{Int} ? 4 : r === Union{Nothing,Int} ? 5 :
    r === Any ? 6 : r === Union{} ? 7 : r === Union{Vector{Int},String} ? 8 : r === Vector ? 9 :
    r === Union{Int,Float64} ? 10 : r === Nothing ? 11 : r isa TypeVar ? 12 : r === Integer ? 13 : r === Symbol ? 14 : 0
# (of an error, its kind and what it holds;
# `T` and `f` as inference knows them at each call: a macro)
macro outcome(T, f, ex=:(fieldtype($T, $f)))
    T, f, ex = esc(T), esc(f), esc(ex)
    return :(try
        which($ex)
    catch e
        error_outcome(e, $T, $f)
    end)
end
function error_outcome(@nospecialize(e), @nospecialize(T), @nospecialize(f))
    e isa FieldError && return e.field === f ? (e.type === T ? -1 : -2) : -3
    e isa BoundsError && return e.i === f ? (e.a === T ? -4 : -5) : -6
    e isa TypeError && return e.func === :fieldtype ? (e.got === T ? -7 : e.got === f ? (e.expected === Symbol ? -8 : -9) : -10) : -11
    return -12
end

const NAMES = [:a, :b, :x, :y, :z, :nofield]
const TYPES = Any[@NamedTuple{a::Int,b::String}, @NamedTuple{}, P{Int}, P, Q, Union{P{Int},Q}, Union{Q,Abs}, Abs, Integer,
                  Tuple{Int,Vararg{Float64}}, Tuple{}, Tuple, NTuple{2,Any}, Tuple{T,T} where T<:Integer, NamedTuple,
                  NamedTuple{(:a, :b)}, NamedTuple{names,Tuple{Int,Float64}} where names, Union{Tuple{Int},Tuple{Float64,String}},
                  Union{}, Expr, 3, Vararg{Int}, TypeVar(:T), Vector]
const INDICES = Any[1, :a, 0x01, "a", nothing]

of_name(i::Int, j::Int) = (T = TYPES[i]; f = NAMES[j]; @outcome(T, f))
of_index(i::Int, k::Int) = (T = TYPES[i]; @outcome(T, k))
of_any(i::Int, j::Int) = (T = TYPES[i]; f = INDICES[j]; @outcome(T, f))
# with its `boundscheck` argument
of_checked(i::Int, j::Int) = (T = TYPES[i]; f = NAMES[j]; @outcome(T, f, fieldtype(T, f, false)))

# of one of two types (as `Base.merge_types` asks it): only their field types are the module's
const NT1 = @NamedTuple{a::Int,b::String}
const NT2 = @NamedTuple{b::Float64,z::Union{Nothing,Int}}
@noinline one_of(i::Int) = i == 1 ? NT1 : NT2
of_two(i::Int, j::Int) = (T = one_of(i); f = NAMES[j]; @outcome(T, f))
# a type constant, not concrete, of a field known only at run time
of_const(j::Int) = (f = NAMES[j]; @outcome(P, f))
of_const_index(k::Int) = @outcome(Tuple{Int,Vararg{Float64}}, k)
# a type of a value, a constant field
of_value(i::Int) = (T = typeof(VALUES[i]); @outcome(T, :y))
const VALUES = Any[P(1, [1]), Q("a", 1), 3]

# (the types of the module are not asked, but those the sites may ask of)
struct Hidden; x::Int; end
struct Holder; hidden::Hidden; end
of_two_only(i::Int, k::Int) = (HOLD[1] = Holder(Hidden(i)); fieldtype(one_of(i), k) === Int)
const HOLD = Any[nothing]

@testset "fieldtype of a type known only at run time" begin
    @testset "$(TYPES[i])" for i in eachindex(TYPES)
        for j in eachindex(NAMES)
            @wtest of_name(i, j)
        end
        for k in -1:4
            @wtest of_index(i, k)
        end
        for j in eachindex(INDICES)
            @wtest of_any(i, j)
        end
        @wtest of_checked(i, 1)
    end
    for i in 1:2, j in eachindex(NAMES)
        @wtest of_two(i, j)
    end
    for j in eachindex(NAMES)
        @wtest of_const(j)
    end
    for k in 0:3
        @wtest of_const_index(k)
        @wtest of_value(max(k, 1))
    end
    @wtest of_two_only(1, 1)
    let img = wcompile(of_two_only, (Int, Int)).cgm.image
        @test haskey(img.globals, Union{Nothing,Int}) && !haskey(img.globals, Hidden)
    end
end

end
