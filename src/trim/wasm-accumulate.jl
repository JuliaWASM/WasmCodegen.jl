# Accumulating along a dimension (`cumsum`, `cumprod` and `accumulate` with `dims`, and their
# `!` forms): Base's `_accumulate!(op, B, A, dims::Integer, init)` splits the axes at `dims`,
# `CartesianIndices(axes(A)[1:dims-1])` and `CartesianIndices(axes(A)[dims+1:end])`, tuples
# whose lengths are the value of `dims` ("not type-stable", its source says), and passes them
# to `_accumulaten!`: a dynamic call, which juliac's verifier rejects. That is so for any
# `dims`, also a literal 1, whose branch has no such call: the value of a keyword argument is
# not a constant where the method is inferred. Here the method again, with the same indices
# in the same order as `CartesianIndices` of all the dimensions, that of `dims` restricted to
# its first index and then to the rest, so the calls of `op` and the stores are Base's, in
# their order. The rest of the body is Base's. Applied with juliac's trim patches (see
# `patches.jl`).

@eval Base function _accumulate!(op, B, A, dims::Integer, init::Union{Nothing, Some})
    dims > 0 || throw(ArgumentError("dims must be a positive integer"))
    inds_t = axes(A)
    axes(B) == inds_t || throw(DimensionMismatch("shape of B must match A"))
    @static if VERSION >= v"1.14.0-"
        # (from Julia 1.14, `op` and `init` apply to each element; before, a copy)
        dims > ndims(A) && return _accumulaten!(op, B, A, CartesianIndices(inds_t), OneTo(1), CartesianIndices(()), init)
    else
        dims > ndims(A) && return copyto!(B, A)
    end
    isempty(inds_t[dims]) && return B
    if dims == 1
        # We can accumulate to a temporary variable, which allows
        # register usage and will be slightly faster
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
        # Base: `for J in R2, I in R1` of the indices before and after `dims`, at its first
        # index, then `for J in R2, i in first(ind)+1:last(ind), I in R1`
        ind = inds_t[dims]
        ii = first(ind)
        N = Val(ndims(A))
        along(r) = CartesianIndices(ntuple(d -> d == dims ? r : first(inds_t[d]):last(inds_t[d]), N))
        previous = CartesianIndex(ntuple(d -> d == dims ? 1 : 0, N))
        # Copy the initial element in each 1d vector along dimension `dim`
        for I in along(ii:ii)
            if init === nothing
                tmp = reduce_first(op, @inbounds(A[I]))
            else
                tmp = op(something(init), @inbounds(A[I]))
            end
            @inbounds B[I] = tmp
        end
        # Accumulate
        for I in along(ii+1:last(ind))
            @inbounds Bv, Av = B[I - previous], A[I]
            tmp = op(Bv, Av)
            @inbounds B[I] = tmp
        end
    end
    return B
end
