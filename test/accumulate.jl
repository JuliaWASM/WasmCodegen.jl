# `trim/wasm-accumulate.jl`: `cumsum`, `cumprod`, `accumulate` and `accumulate!` along a
# dimension, against Base's method as its sources define it (a copy here: under the patches
# the native results are the patched method's too), against native, and trim-safe (juliac's
# verifier).

module AccumulateTests

using Test, WasmCodegen
using ..Main: wcompile, wasm_run, @wtest
using Base: reduce_first, tail, OneTo

# Base's `_accumulate!` and `_accumulaten!` (accumulate.jl), as they are in Julia 1.12 to 1.14
function ref_accumulate!(op, B, A, dims::Integer, init::Union{Nothing, Some})
    dims > 0 || throw(ArgumentError("dims must be a positive integer"))
    inds_t = axes(A)
    axes(B) == inds_t || throw(DimensionMismatch("shape of B must match A"))
    if VERSION >= v"1.14.0-"
        dims > ndims(A) && return ref_accumulaten!(op, B, A, CartesianIndices(inds_t), OneTo(1), CartesianIndices(()), init)
    else
        dims > ndims(A) && return copyto!(B, A)
    end
    isempty(inds_t[dims]) && return B
    if dims == 1
        ind1 = inds_t[1]
        for I in CartesianIndices(tail(inds_t))
            if init === nothing
                tmp = reduce_first(op, @inbounds(A[first(ind1), I]))
            else
                tmp = op(something(init), @inbounds(A[first(ind1), I]))
            end
            @inbounds B[first(ind1), I] = tmp
            for i_1 = first(ind1)+1:last(ind1)
                tmp = op(tmp, @inbounds(A[i_1, I]))
                @inbounds B[i_1, I] = tmp
            end
        end
    else
        R1 = CartesianIndices(axes(A)[1:dims-1])
        R2 = CartesianIndices(axes(A)[dims+1:end])
        ref_accumulaten!(op, B, A, R1, inds_t[dims], R2, init)
    end
    return B
end
function ref_accumulaten!(op, B, A, R1, ind, R2, init)
    ii = first(ind)
    for J in R2, I in R1
        tmp = init === nothing ? reduce_first(op, @inbounds(A[I, ii, J])) : op(something(init), @inbounds(A[I, ii, J]))
        @inbounds B[I, ii, J] = tmp
    end
    for J in R2, i in first(ind)+1:last(ind), I in R1
        @inbounds Bv, Av = B[I, i-1, J], A[I, i, J]
        tmp = op(Bv, Av)
        @inbounds B[I, i, J] = tmp
    end
    B
end

# arrays whose sums and products of a few elements are exact, so an order of operations
# other than Base's would show
cube(n::Int) = Float64[((7i + 11j + 13k + n) % 17 - 8) / 8 for i in 1:4, j in 1:5, k in 1:3]
ints(n::Int) = Int8[(5i + 3j + n) % 11 - 5 for i in 1:6, j in 1:7]

# the elements as a number: their bits in their order
digest(R) = foldl((h, x) -> (h ⊻ reinterpret(UInt64, Float64(x))) * 0x100000001b3, R; init=0xcbf29ce484222325)

# the order `op` is called in, which a function with state shows
mutable struct Counting
    n::Int
end
(c::Counting)(x, y) = (c.n += 1; x + c.n * y)

# the cases, each with the method of the session (the patched one) and with the copy of Base's
case_sum(acc!::F, n::Int, dims::Int) where {F} = digest(acc!(+, zeros(4, 5, 3), cube(n), dims, nothing))
case_prod(acc!::F, n::Int, dims::Int) where {F} = digest(acc!(*, zeros(4, 5, 3), cube(n), dims, nothing))
case_max(acc!::F, n::Int, dims::Int) where {F} = digest(acc!(max, zeros(4, 5, 3), cube(n), dims, nothing))
case_init(acc!::F, n::Int, dims::Int) where {F} = digest(acc!(+, zeros(4, 5, 3), cube(n), dims, Some(100.0)))
# a `B` narrower than the results of `op`: along the first dimension Base accumulates in a
# temporary of `op`'s type, along the others in `B`'s elements
case_narrow(acc!::F, n::Int, dims::Int) where {F} = digest(acc!(+, zeros(Float32, 4, 5, 3), cube(n) ./ 3, dims, nothing))
case_ints(acc!::F, n::Int, dims::Int) where {F} = digest(acc!(Base.add_sum, zeros(Int, 6, 7), ints(n), dims, nothing))
case_order(acc!::F, n::Int, dims::Int) where {F} = digest(acc!(Counting(0), zeros(4, 5, 3), cube(n), dims, nothing))
const CASES = (case_sum, case_prod, case_max, case_init, case_narrow, case_ints, case_order)
for c in CASES
    @eval $(Symbol(:acc_, nameof(c)))(n::Int, dims::Int) = $c(Base._accumulate!, n, dims)
end
const ACC = map(c -> getfield(@__MODULE__, Symbol(:acc_, nameof(c))), CASES)

# the functions programs call, a `dims` that is a literal and one known only at run time
acc_cumsum1(n::Int) = digest(cumsum(cube(n); dims=1))
acc_cumsum2(n::Int) = digest(cumsum(cube(n); dims=2))
acc_cumsum(n::Int, dims::Int) = digest(cumsum(cube(n); dims))
acc_cumprod(n::Int, dims::Int) = digest(cumprod(cube(n); dims))
acc_accumulate(n::Int, dims::Int) = digest(accumulate(min, cube(n); dims, init=0.25))
acc_cumsum_ints(n::Int, dims::Int) = (R = cumsum(ints(n); dims); digest(R) + (eltype(R) === Int))
acc_cumsum!(n::Int, dims::Int) = (A = cube(n); digest(cumsum!(similar(A), A; dims)))
# arrays that are not `Array`s: a view with a step, a matrix of one of its dimensions, a
# `PermutedDimsArray`, and no elements along `dims` or along another dimension
acc_view(n::Int, dims::Int) = digest(cumsum(view(cube(n), 4:-1:2, :, 2:3); dims))
acc_slice(n::Int, dims::Int) = digest(cumsum(view(cube(n), :, 3, :); dims))
acc_permuted(n::Int, dims::Int) = digest(cumsum(PermutedDimsArray(cube(n), (3, 1, 2)); dims))
acc_empty(n::Int, dims::Int) = length(cumsum(zeros(3, n, 2); dims)) + 0
# errors: `dims` not positive, and a `B` of another shape
acc_bad_dims(n::Int) = digest(cumsum(cube(n); dims=n))
acc_bad_shape(n::Int) = digest(accumulate!(+, zeros(4, 5, n), cube(n); dims=2))

@testset "accumulate along a dimension" begin
    # the patched method is Base's: the same values, the same calls of `op` in the same order
    for c in CASES, dims in 1:4
        @test c(Base._accumulate!, 3, dims) === c(ref_accumulate!, 3, dims)
    end
    for f in ACC, dims in 1:4
        @wtest f(3, dims)
    end
    @wtest acc_cumsum1(1)
    @wtest acc_cumsum2(2)
    for dims in 1:4
        @wtest acc_cumsum(5, dims)
        @wtest acc_cumprod(6, dims)
        @wtest acc_accumulate(7, dims)
    end
    for dims in 1:3
        @wtest acc_cumsum_ints(8, dims)
        @wtest acc_cumsum!(9, dims)
        @wtest acc_view(10, dims)
        @wtest acc_slice(11, dims)
        @wtest acc_permuted(12, dims)
        @wtest acc_empty(0, dims)
        @wtest acc_empty(4, dims)
    end
    @wtest acc_bad_dims(0)
    @wtest acc_bad_dims(-1)
    @wtest acc_bad_shape(2)
    # trim-safe as juliac checks (these were juliac verifier errors)
    for (f, at) in ((acc_cumsum1, (Int,)), (acc_cumsum, (Int, Int)), (acc_cumprod, (Int, Int)),
                    (acc_accumulate, (Int, Int)), (acc_cumsum!, (Int, Int)), (acc_view, (Int, Int)),
                    (acc_permuted, (Int, Int)), (acc_case_order, (Int, Int)))
        @test (WasmCodegen.compile(f, at; config=WasmCodegen.Config(verify=:error)); true)
    end
end

end
