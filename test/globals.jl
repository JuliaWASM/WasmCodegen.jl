# Global variables of every kind of declared type: read, assigned in Wasm, and compared with
# native Julia from the same state (the module starts from their values when it is compiled,
# so each program is compiled before it runs natively).

struct GPoint; x::Float64; y::Float64; end
global g_int::Int = 1
global g_float::Float64 = 0.5
global g_point::GPoint = GPoint(1.0, 2.0)
global g_vec::Vector{Int} = [1, 2, 3]
global g_str::String = "hello"
global g_real::Real = 3                # an abstract declared type: boxed
global g_union::Union{Nothing,Int} = nothing
global g_tuple::Tuple{Int,Float64} = (1, 2.0)
global g_untyped = 42                  # binding type Any

bump_int(n::Int) = (global g_int += n; g_int)
bump_float(x::Float64) = (global g_float *= x; g_float)
move_point(dx::Float64) = (global g_point = GPoint(g_point.x + dx, g_point.y); g_point.x + g_point.y)
push_vec(n::Int) = (push!(g_vec, n); global g_vec = vcat(g_vec, [n]); sum(g_vec))
grow_str(n::Int) = (global g_str = g_str * string(n); ncodeunits(g_str))
real_global(x::Float64) = (global g_real = x; g_real isa Float64 ? 1 : 0)
union_global(n::Int) = (u = g_union; global g_union = n; u === nothing ? -1 : u)
tuple_global(n::Int) = (global g_tuple = (g_tuple[1] + n, g_tuple[2] * 2); g_tuple[1] + g_tuple[2])
untyped_global(n::Int) = (global g_untyped = n + (g_untyped::Int); g_untyped::Int)

@testset "typed globals" begin
    for (f, args) in ((bump_int, (5,)), (bump_float, (3.0,)), (move_point, (0.5,)), (push_vec, (4,)),
                      (grow_str, (12,)), (real_global, (2.5,)), (union_global, (7,)),
                      (tuple_global, (3,)), (untyped_global, (1,)))
        c = WasmCodegen.compile(f, map(Core.Typeof, args))
        expected = Base.invokelatest(f, args...)
        got = wasm_run(c, string(nameof(f)), args...; rettype=typeof(expected))
        @test isequal(got, expected)
    end
end

# a global that is never assigned, or does not exist: natively an UndefVarError of the name
# and module it is read from
module GUndef
global declared::Int
end
read_missing_global() = GUndef.missing_name
read_declared_global() = GUndef.declared
# (1: an UndefVarError of the name `var` in the module `mod`)
function catch_undef(f, var::Symbol, mod::Module)
    try
        f()
        return 0
    catch e
        e isa UndefVarError || return 2
        return e.var === var && e.scope === mod ? 1 : 3
    end
end
catch_missing_global() = catch_undef(read_missing_global, :missing_name, GUndef)
catch_declared_global() = catch_undef(read_declared_global, :declared, GUndef)
# imported under another name: the error names the import (`alias` of GUndefUser)
module GUndefUser
using ..GUndef: declared as alias
read_alias() = alias
end
catch_imported_global() = catch_undef(GUndefUser.read_alias, :alias, GUndefUser)

# a global imported under another name is the original: one variable
module GAliasSource
global counter::Int = 7
end
module GAliasDest
using ..GAliasSource: counter as renamed
read_alias() = renamed
end
read_alias() = GAliasDest.read_alias()
# a write through the original, read through the renamed import
function write_read_alias(n::Int)
    GAliasSource.counter = n
    return GAliasDest.read_alias()
end
# a long chain of imports: one variable
module GAliasChain
module Hop0
global counter::Int = 7
end
for k in 1:70
    Core.eval(GAliasChain, :(module $(Symbol(:Hop, k)); using ..$(Symbol(:Hop, k - 1)): counter; end))
end
end
function read_chain()
    GAliasChain.Hop0.counter = 17
    return GAliasChain.Hop70.counter
end
# a constant whose value is a binding is not an import
const G_BINDING_CONST = convert(Core.Binding, GlobalRef(Base, :stdout))
binding_const() = G_BINDING_CONST isa Core.Binding

@testset "undefined globals: the error's module" begin
    @test catch_missing_global() == 1
    @test catch_declared_global() == 1
    @wtest catch_missing_global()
    @wtest catch_declared_global()
    @test catch_imported_global() == 1
    @wtest catch_imported_global()
end

@testset "imported globals" begin
    @wtest read_alias()
    # (compiled while GAliasSource.counter is 7)
    @test wasm_run(WasmCodegen.compile(write_read_alias, (Int,)), "write_read_alias", 23; rettype=Int) == 23
    # (compiled while Hop0.counter is 7: the write is seen through the chain, natively 17)
    @test wasm_run(WasmCodegen.compile(read_chain, ()), "read_chain"; rettype=Int) == 17
    @test read_chain() == 17
    @wtest binding_const()
end

# queries of a binding known at compile time (isconst, ispublic, isexported): facts of the module's
# one world, answered when it is compiled
const GQ_CONST = 5
global GQ_NONCONST::Int = 1
gq_isconst() = (isconst(@__MODULE__, :GQ_CONST), isconst(@__MODULE__, :GQ_NONCONST), isconst(Base, :sin))
Base.@deprecate_binding GQ_OLD GQ_CONST
gq_public() = (Base.isdeprecated(@__MODULE__, :GQ_OLD), Base.isdeprecated(@__MODULE__, :GQ_CONST),
               Base.ispublic(Base, :sin), Base.ispublic(Base, :ispublic), Base.ispublic(Base, :_xyz),
               Base.isexported(Base, :sin), Base.isexported(Base, :ispublic),
               Base.isdeprecated(Base, :sin), Base.isdeprecated(Base, :Nothing))
@testset "binding queries known at compile time" begin
    @wtest gq_isconst()
    @wtest gq_public()
end

@static if VERSION >= v"1.14-"
    global ordered_slot::Int = 7
    function ordered_access(i::Int)
        global ordered_slot = 7
        order = i == 1 ? :monotonic : i == 2 ? :not_atomic : i == 3 ? :acquire : :release
        read = try
            getglobal(@__MODULE__, :ordered_slot, order)
        catch e
            e isa ConcurrencyViolationError ? -1 : -2
        end
        defined = try
            Int(Core.isdefinedglobal(@__MODULE__, :ordered_slot, true, order))
        catch e
            e isa ConcurrencyViolationError ? -1 : -2
        end
        write = try
            Core.setglobal!(@__MODULE__, :ordered_slot, 8, order)
        catch e
            e isa ConcurrencyViolationError ? -1 : -2
        end
        return read, defined, write, ordered_slot
    end

    function ordered_modify(valid::Bool)
        global ordered_slot = 7
        try
            Core.modifyglobal!(@__MODULE__, :ordered_slot, +, 1, valid ? :acquire_release : :unordered)
        catch e
            e isa ConcurrencyViolationError || return -1
        end
        return ordered_slot
    end

    function ordered_replace(valid::Bool)
        global ordered_slot = 7
        try
            Core.replaceglobal!(@__MODULE__, :ordered_slot, 7, 8, :monotonic,
                                valid ? :monotonic : :acquire)
        catch e
            e isa ConcurrencyViolationError || return -1
        end
        return ordered_slot
    end

    function order_type(valid::Bool)
        global ordered_slot = 7
        try
            Core.setglobal!(@__MODULE__, :ordered_slot, 8, valid ? :release : 1)
        catch e
            e isa TypeError || return -1
        end
        return ordered_slot
    end

    @testset "global access orderings" begin
        @test ordered_access(2) == (-1, -1, -1, 7)
        @wtest ordered_access(1)
        @wtest ordered_access(2)
        @wtest ordered_access(3)
        @wtest ordered_access(4)
        src = only(code_typed(ordered_modify, (Bool,))).first
        @test any(s -> Meta.isexpr(s, :invoke_modify) &&
                       s.args[2] == GlobalRef(Core, :modifyglobal_partition), src.code)
        @wtest ordered_modify(true)
        @wtest ordered_modify(false)
        @wtest ordered_replace(true)
        @wtest ordered_replace(false)
        @wtest order_type(true)
        @wtest order_type(false)
    end
end
