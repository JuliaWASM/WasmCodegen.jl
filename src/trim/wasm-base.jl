# The pseudo-runtime's patches of Base: code that natively reflects on types or memory at run
# time, made to do so at compile time. Applied with juliac's trim patches (see `patches.jl`).

let Runtime = WasmCodegen.Runtime
    @eval Base begin
        # reinterpreting isbits values: by their leaves (see `runtime/reinterpret.jl`)
        @inline function _reinterpret(::Type{Out}, x::In) where {Out, In}
            isbitstype(Out) || throw(ArgumentError("Target type for `reinterpret` must be isbits"))
            isbitstype(In) || throw(ArgumentError("Source type for `reinterpret` must be isbits"))
            inpackedsize = $(Runtime.packedsize)(In)
            outpackedsize = $(Runtime.packedsize)(Out)
            inpackedsize == outpackedsize ||
                throw(ArgumentError(LazyString("Packed sizes of types ", Out, " and ", In,
                    " do not match; got ", outpackedsize, " and ", inpackedsize, ", respectively.")))
            if $(Runtime.struct_subpadding)(Out, In)
                return $(Runtime.reinterpret_bits)(Out, x)
            else
                return _reinterpret_padding(Out, x)
            end
        end
        # a call in the latest world (to keep it unspecialized natively): a table of the
        # module's types (`typeinfo_implicit` reflects on the type, and packages add methods
        # to it, so its calls on the types of fields are dynamic)
        _typeinfo_implicit(@nospecialize(T)) =
            $(Runtime.map_type)($(Runtime.typeinfo_implicit), T) === $(Runtime.ImplicitTypeinfo)
        # printing a type: juliac's (which reflects on the type, see juliac-trim-base.jl),
        # computed at compile time: a constant for a type known then, else from a table of
        # the module's types (`Runtime.simple_type_name`, the same text as `_show_type`)
        Base.@assume_effects :foldable _type_name(@nospecialize(T::Type)) =
            $(Runtime.map_type_symbol)($(Runtime.simple_type_name), T)
        show(io::IO, T::Type) = print(io, _type_name(T))
        # the hash of a type (`hash(::Type)`, and so `hash` of the values that hash their type,
        # as `hash(::Base.SHA1)` does): the C runtime's `jl_type_hash`, from a table of the
        # module's types computed at compile time (`Runtime.type_hash`), so the hashes are the
        # native ones (also for the Dicts in the image)
        Base.@assume_effects :foldable _jl_type_hash(@nospecialize(T::Type)) =
            ($(Runtime.map_type_value)($(Runtime.type_hash), T)::$(Runtime.TypeHash)).h
        # showing a function or an enum: the bindings that name it, and their visibility from
        # `show`'s default module, at compile time (`Runtime.function_show`/`enum_show`);
        # another module in the `IOContext`'s `:module` is not in Wasm
        function show_function(io::IO, f::Function, compact::Bool, fallback::Function)
            s = $(Runtime.map_type_value)($(Runtime.function_show), typeof(f))::$(Runtime.FunctionShow)
            if s.fallback
                fallback(io, f)
            elseif compact
                print(io, s.name)
            elseif s.bound && s.value === f
                mod = get(io, :module, UsesBaseOnly)
                visible = mod === s.mod || (mod === UsesBaseOnly ? s.visible :
                    error("show of a function with an IOContext :module other than Base.UsesBaseOnly is not in Wasm"))
                visible || print(io, s.mod, ".")
                show_sym(io, s.name)
            else
                fallback(io, f)
            end
        end
        function show(io::IO, x::Enums.Enum)
            sym = Enums._symbol(x)
            if !(get(io, :compact, false)::Bool)
                from = get(io, :module, Main)
                s = $(Runtime.map_type_value)($(Runtime.enum_show), typeof(x))::$(Runtime.EnumShow)
                # (a value not of an instance, `<invalid #n>`, is no binding: never visible)
                visible = from === nothing ? false : from === s.def ? sym in s.names : from === Main ? sym in s.visible :
                    error("show of an enum with an IOContext :module other than Main is not in Wasm")
                if !visible
                    show(io, s.def)
                    print(io, ".")
                end
            end
            print(io, sym)
        end
        # converting a tuple to a tuple type of a fixed length (as from a tuple of a length not
        # known at compile time, `Tuple{Vararg{E}}`): Base's, with the length checked against
        # the type's and a static `Val` instead of `typeintersect` and `Val(N)`; another length
        # the same MethodError, by `Core.throw_methoderror` (`_tuple_error` makes the tuple
        # `(T, x)`, of an abstract type). Also for a UnionAll of a fixed length (`NTuple{3}`,
        # `Tuple{T,Int} where T`, `Tuple{Vararg{T,2}} where T`): its fields' types are `fieldtype`'s
        # of the UnionAll, as Base's.
        # (The length is `nfields`, where Base has its static parameter: no method of `length`.)
        # (`x::Tuple`, the same signature as Base's `x::NTuple{N,Any}`, which it replaces, without
        # its static parameter `N`: for a UnionAll `T` inference reaches the method by constant
        # propagation, whose result is not inlined with a static parameter unknown, and the
        # method then has no signature to compile for: a dynamic call)
        function convert(::Type{T}, x::Tuple) where {T<:Tuple}
            function cvt1(n)
                @inline
                Tn = fieldtype(T, n)
                xn = getfield(x, n, #=boundscheck=#false)
                xn isa Tn && return xn
                return convert(Tn, xn)
            end
            n = $(Runtime.tuple_fixed_length)(T)
            if n !== nothing
                Core.nfields(x) == n || Core.throw_methoderror(convert, T, x)
                return ntuple(cvt1, Val(n))
            end
            N = Core.nfields(x)
            if typeintersect(NTuple{N,Any}, T) === Union{}
                _tuple_error(T, x)
            end
            return ntuple(cvt1, Val(N))::NTuple{N,Any}
        end
        @static if VERSION >= v"1.14-"
            # Splat a single vector with a known storage type, even for mixed indices.
            @noinline function _selectdim(A, d, i, idxs)
                d >= 1 || throw(ArgumentError("dimension must be ≥ 1, got $d"))
                if d > ndims(A) && !(i == 1)
                    indices = fill!(Vector{Any}(undef, d), Colon())
                    indices[end] = i
                    throw(BoundsError(A, (indices...,)))
                end
                return view(A, idxs...)
            end
        end
        # (`typesplit` reflects on and makes types: a table of the module's types instead)
        nonnothing_nonmissing_typeinfo(io::IO) =
            $(Runtime.map_type)($(Runtime.nonnothing_nonmissing), get(io, :typeinfo, Any))
        function _show_type_param(io::IO, @nospecialize(p))
            if p isa Int
                show(io, p)
            elseif p isa Type
                _show_type(io, p)
            elseif p isa Symbol
                print(io, ":")
                print(io, p)
            elseif p isa TypeVar
                print(io, p.name)
            else
                print(io, "?")
            end
        end
        function _show_type(io::IO, @nospecialize(T::Type))
            if VERSION >= v"1.14-" && isType(T)
                print(io, isTypeEgal(T) ? "Core.TypeEgal{" : "Type{")
                _show_type_param(io, type_parameter(T))
                print(io, "}")
            elseif T isa DataType
                print(io, T.name.name)
                if T !== T.name.wrapper && length(T.parameters) > 0
                    print(io, "{")
                    first = true
                    for p in T.parameters
                        first || print(io, ", ")
                        first = false
                        _show_type_param(io, p)
                    end
                    print(io, "}")
                end
            elseif T isa Union
                print(io, "Union{")
                _show_type_param(io, T.a)
                print(io, ", ")
                _show_type_param(io, T.b)
                print(io, "}")
            elseif T isa UnionAll
                _show_type(io, T.body::Type)
                print(io, " where ")
                print(io, T.var.name)
            end
        end
    end
end
