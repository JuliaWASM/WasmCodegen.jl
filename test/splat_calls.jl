# Splatting a tuple of known length into a call (`f(t...)`, `Core._apply_iterate`): inference
# resolves it to a call of `f` with the tuple's elements, also for a tuple longer than Julia's
# default `max_tuple_splat` (32). SymbolicUtils' `array_literal` builds an array of more than 31
# elements as `reshape(Base.vect(args...), sz)` (MTK's generated functions of models with many
# array parameters).

module SplatCallTests

using Test
using ..Main: @wtest

# 40 elements of two types whose promotion is `Any` (a `Vector{Any}`, as MTK's mix of `SVector`s and numbers)
sp_args(x::Float64) = ntuple(i -> isodd(i) ? x * i : (x + i,), Val(40))
function sp_total(v)
    s = 0.0
    for e in v
        s += e isa Tuple{Float64} ? e[1] : e::Float64
    end
    return s
end
sp_vect40(x::Float64) = (v = Base.vect(sp_args(x)...); (length(v), eltype(v) === Any, sp_total(v)))
sp_reshaped(x::Float64) = (a = reshape(Base.vect(sp_args(x)...), (5, 8)); (size(a), sp_total(a), (a[2, 3]::Tuple{Float64})[1]))
# of one type: a Vector{Float64}
sp_vectf(x::Float64) = (v = Base.vect(ntuple(i -> x * i, Val(36))...); (eltype(v) === Float64, sum(v)))
# into a function of a fixed number of arguments, and into a Vararg one of a package's own
sp_fixed(a, b, c, d, e, f, g, h, i, j, k, l, m, n, o, p, q, r, s, t, u, v, w, x, y, z, aa, bb, cc, dd, ee, ff, gg, hh) =
    a + 2b + 3c + hh
sp_call_fixed(x::Float64) = sp_fixed(ntuple(i -> x + i, Val(34))...)
@noinline sp_va(xs...) = (length(xs), xs[end], xs[39])
sp_call_va(x::Float64) = sp_va(sp_args(x)..., x)
# more Wasm parameters than a function may have: unsupported, not a module that does not validate
@eval @noinline sp_wide($([Symbol(:x, i) for i in 1:1001]...)) = x1 + x1001
sp_call_wide(x::Int) = sp_wide(ntuple(_ -> x, Val(1001))...)

@testset "splatting a tuple of known length into a call" begin
    @test sp_vect40(1.5)[1:2] == (40, true)
    @wtest sp_vect40(1.5)
    @wtest sp_reshaped(0.25)
    @wtest sp_vectf(2.0)
    @wtest sp_call_fixed(1.0)
    @wtest sp_call_va(3.0)
    @test sp_call_wide(7) == 14
    @test try
        Main.WasmCodegen.compile(sp_call_wide, (Int,); config=Main.test_config()); false
    catch e
        e isa Main.WasmCodegen.UnsupportedConstructs && occursin("a function of 1001 Wasm parameters (at most 1000)", sprint(showerror, e))
    end
end

end
