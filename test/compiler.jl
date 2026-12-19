Base.Experimental.@MethodTable(PublicDriverOverlay)
function public_ambiguous end
Base.Experimental.@overlay PublicDriverOverlay public_ambiguous(x::Int, y::Any) = x
Base.Experimental.@overlay PublicDriverOverlay public_ambiguous(x::Any, y::Int) = y

@testset "ambiguous overlay lookup" begin
    CC = Core.Compiler
    table = WasmCodegen.WasmMethodTable(Base.get_world_counter(), [PublicDriverOverlay])
    sig = Tuple{typeof(public_ambiguous), Int, Int}
    default = CC.findall(sig, table)
    reference = CC.findall(sig, CC.OverlayMethodTable(table.world, PublicDriverOverlay))
    @test default.ambig == reference.ambig
    @test isempty(default.matches)
    @static if VERSION >= v"1.14-"
        inclusive = CC.findall(sig, table; include_ambiguous=true)
        @test inclusive.ambig
        @test Set(m.method.sig for m in inclusive.matches) ==
              Set([Tuple{typeof(public_ambiguous), Int, Any},
                   Tuple{typeof(public_ambiguous), Any, Int}])
    end
end

@testset "interpreter-local inference cache" begin
    CC = WasmCodegen.CC
    cache = CC.get_inference_cache(WasmCodegen.WasmInterpreter())
    @test cache isa typeof(CC.get_inference_cache(CC.NativeInterpreter()))
    @test cache !== CC.get_inference_cache(WasmCodegen.WasmInterpreter())
end

const SCALE = Ref(2.0)
scaled(x::Float64) = getfield(SCALE, :x) * x
@testset "constant binding operands" begin
    @wtest scaled(21.0)
end

@testset "type objects as constants" begin
    W = WasmCodegen
    @test W.unique_type_parameter(Core.Typeof(Vector{Int})) === Some(Vector{Int})
    @test W.unique_type_parameter(Type{Union{}}) === Some(Union{})
    @static if VERSION >= v"1.14-"
        @test W.unique_type_parameter(Type{Vector{Int}}) === nothing
        @test W.unique_type_parameter(Core.TypeEgal{Vector}) === Some(Vector)
        @test W.va_tuple_type((Core.TypeEgal{Vector},)) === Tuple{UnionAll}
    end
end

@testset "static parameters of tuple helpers" begin
    W = WasmCodegen
    C = Tuple{Int,Int}
    mi = W.entry_instance(W.Runtime.tuple_as, (Tuple, W.exact_type(C)))
    @test only(mi.sparam_vals) === C
    @static if VERSION >= v"1.14-"
        @test W.CC.has_valid_abi_sparams(mi)
    end
    world = W.collect_world([mi]; world=Base.get_world_counter(), verify=:off)
    @test haskey(world.sources, mi)
end

@static if VERSION >= v"1.14-"
    const KIND_TYPES = Union{Type{Tuple{Int}},Core.TypeEgal{Float64}}[
        Tuple{S} where S<:Int, Tuple{Int}, Float64]
    kind_isa(i::Int) = (i,) isa KIND_TYPES[i]

    @testset "isa with equal but distinct type objects" begin
        @test KIND_TYPES[1] == KIND_TYPES[2] && KIND_TYPES[1] !== KIND_TYPES[2]
        @wtest kind_isa(1)
        @wtest kind_isa(2)
        @wtest kind_isa(3)
    end
end
