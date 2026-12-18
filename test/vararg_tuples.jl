# Tuples of unknown length as fields (`Tuple{Vararg{Union{UInt64,String}}}`, a VersionNumber's
# prerelease and build parts): `===` against `()`, comparison, isempty/length/iterate/getindex;
# also in a module that limits inference to one method per call (`@max_methods 1`, as Pkg's
# modules do). Tuples of unknown length of singletons (`Tuple{Vararg{Nothing}}`, the `ntuple` of
# `selectdim`'s indices), whose elements are not stored.

module VarargTupleTests

using Test
using ..Main: wcompile, wasm_run, @wtest, WasmCodegen

const VS = [v"1.2.3", v"1.2.3-alpha", v"1.2.3-alpha.1", v"1.2.3+build.7", v"1.2.3-rc.2+b5",
            v"0.0.0", v"1.13.2", v"1.13.2-DEV.1+abc.2", v"2.0.0-0.3.7", v"1.0.0-x.7.z.92"]
const N = length(VS)

vn_egal(i::Int, j::Int) = VS[i] === VS[j]
vn_cmp(i::Int, j::Int) = (VS[i] == VS[j], isequal(VS[i], VS[j]), VS[i] < VS[j], isless(VS[j], VS[i]))
vn_parts(i::Int) = (v = VS[i]; (isempty(v.prerelease), length(v.prerelease), isempty(v.build), length(v.build),
                                v.prerelease === (), v.build === (), () === v.build))
function vn_iter(i::Int)
    v = VS[i]
    s = 0
    for x in v.prerelease; s = 31s + (x isa String ? sizeof(x) : Int(x)); end
    for k in 1:length(v.build); x = v.build[k]; s = 37s + (x isa String ? sizeof(x) : Int(x)); end
    return s
end

# one method per call
module MaxMethods1
Base.Experimental.@max_methods 1
# (the parts, not a VersionNumber: its constructor checks them with a Regex before Julia 1.13)
firstpre(v::VersionNumber) = isempty(v.prerelease) ? () : (v.prerelease[1],)
same(a::VersionNumber, b::VersionNumber) = a === b
npre(v::VersionNumber) = (n = 0; for _ in v.prerelease; n += 1; end; n)
# a function's own limit still applies: with two candidates, a call of it stays dynamic
Base.Experimental.@max_methods 1 function kind end
kind(::Tuple{}) = 0
kind(t::Tuple) = length(t)
own_limit(v::VersionNumber) = kind(v.prerelease)
end
# a module's limit above the default still applies: four candidate methods, one call
module MaxMethods4
Base.Experimental.@max_methods 4
k(::Any) = 0; k(::Int) = 1; k(::Float64) = 2; k(::Bool) = 3
k_any(n::Int) = k(Base.inferencebarrier(isodd(n) ? n : n / 2))
end
function vn_maxmethods1(i::Int)
    v = VS[i]
    p = MaxMethods1.firstpre(v)
    return (MaxMethods1.same(v, VS[i]), p === (), length(p), v.build === (), MaxMethods1.npre(v))
end

# converting a tuple of unknown length to a tuple type of a fixed length (as ComputePipeline's
# flags of changes, of more than 10 fields): its length checked, without `typeintersect`; a
# length not the type's a MethodError, as natively
const BS = Bool[isodd(k) || k % 3 == 0 for k in 1:16]
const IS = [1, 2, 3, 4]
const V = Bool[true, false, true]
bits(t::Tuple) = (s = 0; for b in t; s = 2s + b; end; s)
cvt_mwe() = (t = convert(NTuple{3,Bool}, (V...,)); t[1] + 2 * t[2] + 4 * t[3])
cvt_bool3(n::Int) = try bits(convert(NTuple{3,Bool}, (BS[1:n]...,))) catch e; e isa MethodError ? -1 : -2 end
cvt_bool13(n::Int) = try bits(convert(NTuple{13,Bool}, (BS[1:n]...,))) catch e; e isa MethodError ? -1 : -2 end
# (the MethodError's function and arguments, as Base's `_tuple_error` makes them)
function cvt_error(n::Int)
    t = (BS[1:n]...,)
    try
        convert(NTuple{3,Bool}, t)
        return 0
    catch e
        return e isa MethodError && e.f === convert && (a = e.args; a isa Tuple{Any,Tuple} && a[1] === NTuple{3,Bool} && a[2] === t) ? 1 : 2
    end
end
cvt_float(n::Int) = try (t = convert(NTuple{3,Float64}, (IS[1:n]...,)); t[1] + t[2] / 4 + t[3] / 16)
                    catch e; e isa MethodError ? -1.0 : -2.0 end
cvt_mixed(n::Int) = try (t = convert(Tuple{Float64,Int,Float64}, (IS[1:n]...,)); t[1] + t[2] / 4 + t[3] / 16)
                    catch e; e isa MethodError ? -1.0 : -2.0 end
# (target types of a fixed length that are UnionAlls, `NTuple{3}`, `Tuple{T,Int} where T` and
# `NTuple{2,T} where T<:Integer`: a field of a type variable its bound, as `fieldtype` of the UnionAll
# gives, i.e. as natively; constants, as a `where` in a function's code makes the type at run time)
const FS = [1.5, 2.0, 3.0, 4.5]
const TINT = Tuple{T,Int} where T
const NTINT = NTuple{2,T} where T<:Integer
# (a `Vararg` of a known length that the UnionAll keeps)
const TVAR = Tuple{Float64,Vararg{T,2}} where T
cvt_tvar(n::Int) = try (t = convert(TVAR, (IS[1:n]...,)); t[1] + t[2]::Int / 4 + t[3]::Int / 16)
                   catch e; e isa MethodError ? -1.0 : -2.0 end
cvt_ntuple3(n::Int) = try bits(convert(NTuple{3}, (BS[1:n]...,))) catch e; e isa MethodError ? -1 : -2 end
cvt_tint(i::Int, n::Int) = try (t = convert(TINT, (FS[i:i+n-1]...,)); t[1] + 10 * t[2])
                           catch e; e isa MethodError ? -1.0 : e isa InexactError ? -3.0 : -2.0 end
cvt_ntint(i::Int, n::Int) = try (t = convert(NTINT, (FS[i:i+n-1]...,)); t[1] + 10 * t[2])
                            catch e; e isa MethodError ? -1 : e isa InexactError ? -3 : -2 end
# tuples of singletons of a run-time length (ntuple's ladder: up to 10 and beyond)
struct Unit end
ghost_len(n::Int) = length(ntuple(Returns(nothing), n))
ghost_empty(n::Int) = ntuple(Returns(nothing), n) === ()
ghost_elems(n::Int) = (t = ntuple(Returns(Unit()), n); c = 0; for x in t; c += x === Unit(); end; (c, t[end] === Unit()))
ghost_colons(n::Int) = (t = ntuple(Returns(:), n); (length(t), isempty(t) || t[1] === (:)))
# (selectdim's indices: `ntuple(Returns(:), d - 1)` for its BoundsError)
vec_selectdim(n::Int, d::Int) = (y = collect(1.0:n); selectdim(y, d, 1) .*= 2; sum(y))

function selectdim_error(d::Int)
    try
        selectdim([1], d, 2)
        return false
    catch e
        e isa BoundsError || return false
        indices = e.i::Tuple
        return length(indices) == d && indices[1] === Colon() && indices[end] === 2
    end
end

@testset "tuples of unknown length" begin
    @testset "of singletons" begin
        for n in (0, 1, 3, 10, 11)
            @wtest ghost_len(n)
            @wtest ghost_empty(n)
            @wtest ghost_colons(n)
        end
        for n in (1, 4, 12)
            @wtest ghost_elems(n)
        end
        @wtest vec_selectdim(5, 1)
        @static if VERSION >= v"1.14-"
            @test selectdim_error(13)
            @wtest selectdim_error(13)
        end
    end
    for f in (vn_parts, vn_iter, vn_maxmethods1)
        @testset "$(nameof(f))" begin
            for i in 1:N
                @wtest f(i)
            end
        end
    end
    @wtest MaxMethods4.k_any(3)
    @wtest MaxMethods4.k_any(4)
    # (natively the call is dynamic too, but works)
    @test MaxMethods1.own_limit(VS[3]) == 2
    @test_throws WasmCodegen.UnsupportedConstructs wcompile(MaxMethods1.own_limit, (VersionNumber,))
    @testset "convert to a tuple type of a fixed length" begin
        for (f, args) in ((cvt_mwe, ()), (cvt_bool3, (Int,)), (cvt_bool13, (Int,)), (cvt_float, (Int,)),
                          (cvt_mixed, (Int,)), (cvt_ntuple3, (Int,)), (cvt_tint, (Int, Int)),
                          (cvt_ntint, (Int, Int)), (cvt_tvar, (Int,)))
            @test (WasmCodegen.compile(f, args; config=WasmCodegen.Config(verify=:error)); true)
        end
        # (the results of Base's method, which the trim patches replace here too)
        @test cvt_mwe() == 5 && cvt_bool3(3) == 5 && cvt_bool3(2) == -1 && cvt_float(3) == 1.6875 &&
              cvt_tint(1, 2) === 21.5 && cvt_tint(3, 2) === -3.0 && cvt_ntint(2, 2) === 32 && cvt_error(3) == 0 &&
              cvt_error(2) == 1 && cvt_tvar(3) === 1.6875 && cvt_tvar(2) === -1.0
        for n in (0, 2, 3, 4)
            @wtest cvt_error(n)
        end
        @wtest cvt_mwe()
        for n in 2:4
            @wtest cvt_bool3(n)
            @wtest cvt_float(n)
            @wtest cvt_mixed(n)
        end
        for n in 12:14
            @wtest cvt_bool13(n)
        end
        for n in 2:4
            @wtest cvt_ntuple3(n)
            @wtest cvt_tvar(n)
        end
        for (i, n) in ((1, 1), (1, 2), (2, 2), (3, 2), (1, 3))
            @wtest cvt_tint(i, n)
            @wtest cvt_ntint(i, n)
        end
    end
    @testset "egal and comparison" begin
        for (i, j) in ((1, 1), (2, 3), (3, 3), (4, 1), (5, 5), (8, 7), (9, 10))
            @wtest vn_egal(i, j)
            @wtest vn_cmp(i, j)
        end
    end
end

end
