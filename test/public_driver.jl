using Test, WasmCodegen
isdefined(@__MODULE__, :wasm_run) || include("harness.jl")

public_increment(x::Int) = x + 1
public_import(x::Int) = ccall((:increment, "public_driver"), Int, (Int,), x)

global public_counter::Int = 1
public_read() = public_counter
public_write(x::Int) = (global public_counter = x)

@noinline dynamic_isa(values::Vector{Any}) = isa(values[1], values[2])
const ISA_VALUES = Any[1, "s", [1], [1.0], (1, "s"), (1, 2), Int, Float64, Vector,
                       Union{Int,Nothing}, nothing, missing, (Int,)]
const ISA_TYPES = Any[Int, String, Number, AbstractString, Union{String,Nothing}, Union{}, Any,
                      Vector{Int}, Vector, AbstractVector{<:Integer}, Tuple{Int,String},
                      Tuple{Vararg{Real}}, Tuple{T,T} where T, Type{Int}, Type{<:Integer},
                      Union{Type{Int},String}, DataType, UnionAll, Type, Tuple{Type{Int}},
                      Union{Nothing,NTuple{7,Int}}]

function dynamic_isa_row(i::Int)
    bits = UInt64(0)
    values = Vector{Any}(undef, 2)
    values[1] = ISA_VALUES[i]
    for j in eachindex(ISA_TYPES)
        values[2] = ISA_TYPES[j]
        bits = (bits << 1) | UInt64(dynamic_isa(values))
    end
    return bits
end

const ISA_INVALID_TYPES = Any[Int, 1, Vararg{Int}]

function dynamic_isa_type_error(i::Int)
    values = Vector{Any}(undef, 2)
    values[1] = ISA_VALUES[1]
    values[2] = ISA_INVALID_TYPES[i]
    try
        return dynamic_isa(values)
    catch e
        return e isa TypeError
    end
end

function dynamic_tuple_isa(n::Int, i::Int)
    values = Vector{Any}(undef, 2)
    values[1] = tuple(collect(1:n)...)
    values[2] = ISA_TYPES[i]
    return dynamic_isa(values)
end

const ISA_TUPLE_CONSTRAINTS = Any[Any, Tuple{Vararg{Vector{T}}} where T]

function dynamic_tuple_constraint(n::Int, i::Int)
    values = Vector{Any}(undef, 2)
    values[1] = tuple(fill([n], n)...)
    values[2] = ISA_TUPLE_CONSTRAINTS[i]
    return dynamic_isa(values)
end

@testset "runtime isa" begin
    for i in eachindex(ISA_VALUES)
        @wtest dynamic_isa_row(i)
    end
    for i in eachindex(ISA_INVALID_TYPES)
        @wtest dynamic_isa_type_error(i)
    end
    for i in eachindex(ISA_TYPES)
        @wtest dynamic_tuple_isa(7, i)
    end
    @test dynamic_tuple_constraint(7, 2)
    @test_throws WasmCodegen.UnsupportedConstructs wcompile(dynamic_tuple_constraint, (Int, Int))
    c = @test_logs (:warn, r"(?s)runtime isa.*public_driver.jl") WasmCodegen.compile(
        dynamic_tuple_constraint, (Int, Int); config=test_config(on_unsupported=:trap))
    @test wasm_run(c, "dynamic_tuple_constraint", 7, 1; rettype=Bool) === true
    got = wasm_run(c, "dynamic_tuple_constraint", 7, 2; rettype=Bool)
    @test got isa Tuple && got[1] === :trap && occursin("runtime isa", LAST_OUTPUT[])
end

@testset "public compile" begin
    entries = [(public_increment, (Int,)), (public_import, (Int,)),
               (public_read, ()), (public_write, (Int,))]
    config = WasmCodegen.Config(import_libraries = ["public_driver"])
    c = WasmCodegen.compile(entries; config)
    node = isdefined(@__MODULE__, :node_cmd) ? node_cmd() : `node`
    mktempdir() do dir
        wasm = joinpath(dir, "public_driver.wasm")
        write(wasm, c.bytes)
        js = """
        import assert from 'node:assert/strict';
        import fs from 'node:fs';
        import { pathToFileURL } from 'node:url';
        const { instantiate } = await import(pathToFileURL(process.argv[1]));
        const imports = { public_driver: { increment: x => x + 2n } };
        const { instance } = await instantiate(fs.readFileSync(process.argv[2]), { imports });
        const f = instance.exports;
        assert.equal(f.public_increment(41n), 42n);
        assert.equal(f.public_import(40n), 42n);
        assert.equal(f.public_read(), 1n);
        f.public_write(42n);
        assert.equal(f.public_read(), 42n);
        """
        @test success(`$node --input-type=module -e $js $(WasmCodegen.JS_HOST) $wasm`)
    end
end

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
