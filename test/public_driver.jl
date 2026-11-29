using Test, WasmCodegen

public_increment(x::Int) = x + 1
public_import(x::Int) = ccall((:increment, "public_driver"), Int, (Int,), x)

global public_counter::Int = 1
public_read() = public_counter
public_write(x::Int) = (global public_counter = x)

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
