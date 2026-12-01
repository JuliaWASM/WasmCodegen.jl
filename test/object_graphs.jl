# Object graphs in the image: runtime objects held but not read, and cycles through closures and
# immutable objects (`Config(shell_first_mutables = true)`). Each module is compiled before any native
# call mutates it, so a serialized copy instead of an alias returns the old value.

# a CodeInstance kept next to compiled code in a mutable build record, never read; and its
# MethodInstance and Method, held the same way
module HoldsCodeInstance
    g(x) = x + 1
    g(1)
    const MI = first(Base.method_instances(g, Tuple{Int}, Base.get_world_counter()))
    const CI0 = MI.cache
    mutable struct Record
        ci::Any
        k::Float64
    end
    const REC = Record(CI0, 2.0)
    run(x::Float64) = x * REC.k
    same(x::Float64) = REC.ci === CI0 ? x : -x
    probe(x::Float64) = isdefined(REC.ci::Core.CodeInstance, :inferred) ? x : -x
    const M = MI.def
    mutable struct Defs
        mi::Any
        m::Any
    end
    const DEFS = Defs(MI, M)
    defs(x::Float64) = DEFS.mi === MI && DEFS.m === M ? x : -x
    kinds(x::Float64) = typeof(DEFS.mi) === Core.MethodInstance && typeof(DEFS.m) === Method &&
                        typeof(REC.ci) === Core.CodeInstance ? x : -x
    probe_mi(x::Float64) = isdefined(DEFS.mi::Core.MethodInstance, :cache) ? x : -x
    # a GlobalRef, whose binding refers back to it (`globalref`): the binding with its header only
    const GR = Ref(GlobalRef(Base, :sin))
    const GR2 = GlobalRef(Base, :sin)
    globalref(x::Float64) = (g = GR[]; g.mod === Base && g.name === :sin && isdefined(g, :binding) &&
                             g.binding === GR2.binding && typeof(g.binding) === Core.Binding ? x : -x)
    back(x::Float64) = GR[].binding.globalref === GR[] ? x : -x
end

@testset "runtime objects held by the image" begin
    @wtest HoldsCodeInstance.run(1.5)
    @wtest HoldsCodeInstance.same(2.0)
    @wtest HoldsCodeInstance.defs(3.0)
    @wtest HoldsCodeInstance.kinds(4.0)
    @wtest HoldsCodeInstance.globalref(5.0)
    # no fields are serialized, so their definedness is not known
    @test_throws WasmCodegen.UnsupportedConstructs WasmCodegen.compile(HoldsCodeInstance.probe, (Float64,); config = WasmCodegen.Config(verify = :off))
    @test_throws WasmCodegen.UnsupportedConstructs WasmCodegen.compile(HoldsCodeInstance.probe_mi, (Float64,); config = WasmCodegen.Config(verify = :off))
    @test_throws WasmCodegen.UnsupportedConstructs WasmCodegen.compile(HoldsCodeInstance.back, (Float64,); config = WasmCodegen.Config(verify = :off))
end

# a mutable object reached again through a closure it holds (an integrator holding a callback whose
# closure captures the integrator)
module ClosureCycle
    mutable struct Integ
        t::Float64
        cb::Any
    end
    const I = let i = Integ(0.0, nothing)
        i.cb = () -> i.t + 1.0
        i
    end
    const CB = typeof(I.cb)
    run(x::Float64) = (I.t = x; (I.cb::CB)())
end

# the same cycle through an immutable callable struct
module StructCycle
    mutable struct Integ{F}
        t::Float64
        f::F
    end
    struct Step{T}
        i::T
    end
    (s::Step)() = s.i.t + 1.0
    const I = let i = Integ{Any}(0.0, nothing)
        i.f = Step(i)
        i
    end
    run(x::Float64) = (I.t = x; (I.f::Step{Integ{Any}})())
end

# a mutable object reached again through an inline value of several leaves held in one of its fields
# (the field is set leaf by leaf by the start function)
module InlineCycle
    mutable struct Ring
        w::Tuple{Ring, Float64}
        v::Float64
        Ring(v::Float64) = (r = new(); r.v = v; r)
    end
    const R = let r = Ring(2.5); r.w = (r, 4.0); r end
    read(x::Float64) = R.w[1].v + R.w[2] * x
    write(x::Float64) = (R.v = x; R.w[1].v)
end

# an immutable value reached only through deferred fields of a mutable object, hashed through the
# run-time `objectid` dispatch: its type is first seen while the deferred values are prepared, and
# still needs its objectid case
module DeferredHash
    struct Key
        a::Int
        b::Float64
    end
    mutable struct Box
        k1::Any
        k2::Any
        self::Any
    end
    const B = let b = Box(Key(3, 1.5), Key(3, 1.5), nothing); b.self = b; b end
    same(x::Float64) = objectid((B.self::Box).k1) === objectid(B.k2) ? x : -x
end

# a deferred field value that cannot be serialized (an immutable object holding a pointer of the
# build process, which a native image keeps as it is), directly and in a nested object reached
# through a deferred field, from a constant and from a global variable
module DeferredFailure
    struct PtrBox
        p::Ptr{Cvoid}
    end
    mutable struct Rec
        p::Any
        k::Float64
        self::Any
    end
    const REC = let r = Rec(PtrBox(Ptr{Cvoid}(1)), 2.0, nothing); r.self = r; r end
    read(x::Float64) = x * (REC.self::Rec).k
    read2(x::Float64) = x + (REC.self::Rec).k
    plain1(x::Float64) = x + 1.0
    plain2(x::Float64) = x - 1.0
    const OUTER = let r = Rec(nothing, 3.0, nothing); r.self = Rec(PtrBox(Ptr{Cvoid}(2)), 0.5, r); r end
    nested(x::Float64) = x * OUTER.k
    VAR::Rec = Rec(PtrBox(Ptr{Cvoid}(3)), 4.0, nothing)
    fromvar(x::Float64) = x * VAR.k
    # such an object reached through the box of a tuple held in an `Any` field, through a tuple stored
    # as an array (a field of a tuple type of unknown length), and through a global variable, from two
    # functions each: the second reaches only the cached box, array or variable
    struct Holder
        v::Any
        id::Int
    end
    const TUP = (Rec(PtrBox(Ptr{Cvoid}(4)), 5.0, nothing), 1.0)
    const SINK3 = Any[nothing]
    const SINK4 = Any[nothing]
    const HOLD3 = Holder(TUP, 3)
    const HOLD4 = Holder(TUP, 4)
    boxed3(x::Float64) = (SINK3[1] = HOLD3; x)
    boxed4(x::Float64) = (SINK4[1] = HOLD4; x)
    struct VHold
        t::Tuple{Vararg{Rec}}
        id::Int
    end
    const VTUP = (Rec(PtrBox(Ptr{Cvoid}(5)), 7.0, nothing),)
    const SINK5 = Any[nothing]
    const SINK6 = Any[nothing]
    const VH5 = VHold(VTUP, 5)
    const VH6 = VHold(VTUP, 6)
    varr5(x::Float64) = (SINK5[1] = VH5; x)
    varr6(x::Float64) = (SINK6[1] = VH6; x)
    VAR2::Rec = Rec(PtrBox(Ptr{Cvoid}(6)), 6.0, nothing)
    var3(x::Float64) = x * VAR2.k
    var4(x::Float64) = x + VAR2.k
end

# the cycle back to a mutable object through an immutable one that is an object of its own (here
# a Base.ImmutableDict), reached from the mutable object
module ImmutableCycle
    mutable struct Holder
        dict::Any
    end
    const H = let h = Holder(nothing)
        h.dict = Base.ImmutableDict{Symbol,Any}(:self, h)
        h
    end
    read(x::Float64) = x + ((H.dict::Base.ImmutableDict{Symbol,Any}).value === H ? 1.0 : 2.0)
end

const SHELL_FIRST = WasmCodegen.Config(shell_first_mutables = true)

@testset "cycles through closures and immutable objects" begin
    @test_throws WasmCodegen.UnsupportedConstructs WasmCodegen.compile(ClosureCycle.run, (Float64,); config = WasmCodegen.Config(verify = :off))
    @test_throws WasmCodegen.UnsupportedConstructs WasmCodegen.compile(InlineCycle.read, (Float64,); config = WasmCodegen.Config(verify = :off))
    # (the cycle through the immutable `Step` too)
    @test_throws WasmCodegen.UnsupportedConstructs WasmCodegen.compile(StructCycle.run, (Float64,); config = WasmCodegen.Config(verify = :off))
    # the error names the option that serializes them
    err = try WasmCodegen.compile(ClosureCycle.run, (Float64,); config = WasmCodegen.Config(verify = :off)); nothing catch e; e end
    @test err isa WasmCodegen.UnsupportedConstructs
    @test occursin("serializing a cycle of objects through", sprint(showerror, err))
    @test occursin("Config(shell_first_mutables = true) serializes cycles through mutable objects", sprint(showerror, err))
    # the cycle through an immutable object: its error names the option too, and the option works
    err = try WasmCodegen.compile(ImmutableCycle.read, (Float64,); config = WasmCodegen.Config(verify = :off)); nothing catch e; e end
    @test err isa WasmCodegen.UnsupportedConstructs
    msg = sprint(showerror, err)
    @test occursin("a cycle of objects through the immutable", msg)
    @test occursin("shell_first_mutables", msg)
    c = WasmCodegen.compile(ImmutableCycle.read, (Float64,); config = SHELL_FIRST)
    @test wasm_run(c, "read", 1.5; rettype = Float64) === Base.invokelatest(ImmutableCycle.read, 1.5) === 2.5
    # compiled first: the serialized state is the initial one, so an alias is needed to see the new value
    cases = [(ClosureCycle.run, 1.5), (StructCycle.run, 2.5), (InlineCycle.read, 1.5), (InlineCycle.write, 7.0),
             (DeferredHash.same, 2.0)]
    compiled = [WasmCodegen.compile(f, (Float64,); config = SHELL_FIRST) for (f, _) in cases]
    for ((f, x), c) in zip(cases, compiled)
        got = wasm_run(c, string(nameof(f)), x; rettype = Float64)
        expected = Base.invokelatest(f, x)
        @test got === expected
    end
end

@testset "a deferred value that cannot be serialized" begin
    for f in (DeferredFailure.read, DeferredFailure.nested, DeferredFailure.fromvar)
        # an error of the function that reached the object
        @test_throws WasmCodegen.UnsupportedConstructs WasmCodegen.compile(f, (Float64,);
            config = WasmCodegen.Config(shell_first_mutables = true, verify = :off))
        # with trim = :unsafe: that function's diagnostic, and the start function traps
        c = WasmCodegen.compile(f, (Float64,);
            config = WasmCodegen.Config(shell_first_mutables = true, trim = :unsafe, verify = :off))
        @test any(d -> d.first.def.name === nameof(f), c.cgm.diagnostics)
        err = try wasm_run(c, string(nameof(f)), 1.5; rettype = Float64); nothing catch e; e end
        @test err isa ErrorException && occursin("unreachable", err.msg)
    end
end

# a function emitted as an optional one (as the objectid cases are) that reaches the object first:
# only it traps, unless a program function reached the object too
@testset "a deferred value that an optional function reached" begin
    W = WasmCodegen
    config = W.Config(shell_first_mutables = true, trim = :unsafe, verify = :off)
    world = Base.get_world_counter()
    D = DeferredFailure
    # the second function reaches the object directly, through the cached box, or through the global variable
    for (fopt, fprog) in ((D.read, D.read2), (D.boxed3, D.boxed4), (D.varr5, D.varr6), (D.var3, D.var4)),
            program_too in (false, true)
        mis = [W.entry_instance(f, (Float64,); world) for f in (fopt, fprog)]
        cgm = W.CGModule(W.collect_world(mis; world, verify = :off), config)
        cgm.image.optional_mode = true
        opt = W.get_function!(cgm, mis[1])
        W.process_worklist!(cgm)
        cgm.image.optional_mode = false
        program_too && W.get_function!(cgm, mis[2])
        W.process_worklist!(cgm)
        while W.prepare_image_patches!(cgm) || !isempty(cgm.worklist)
            W.process_worklist!(cgm)
        end
        @test opt in cgm.image.failed_owners
        @test cgm.image.failed == program_too
        @test any(d -> d.first === mis[2], cgm.diagnostics) == program_too
        @test !any(d -> d.first === mis[1], cgm.diagnostics)
    end
    # a function first needed while an optional function's values are serialized is optional too
    mis = [W.entry_instance(f, (Float64,); world) for f in (D.read, D.fromvar)]
    cgm = W.CGModule(W.collect_world(mis; world, verify = :off), config)
    cgm.image.optional_mode = true
    opt = W.get_function!(cgm, mis[1])
    W.process_worklist!(cgm)
    cgm.image.optional_mode = false
    queued = W.with_image_owner(() -> W.get_function!(cgm, mis[2]), cgm.image, opt)
    W.process_worklist!(cgm)
    while W.prepare_image_patches!(cgm) || !isempty(cgm.worklist)
        W.process_worklist!(cgm)
    end
    @test queued in cgm.image.optional
    @test queued in cgm.image.failed_owners
    @test !cgm.image.failed
    @test isempty(cgm.diagnostics)
    # one that two optional functions need, the second after it is emitted: a program function
    # that needs the second needs it too
    mis = [W.entry_instance(f, (Float64,); world) for f in (D.plain1, D.plain2, D.read)]
    cgm = W.CGModule(W.collect_world(mis; world, verify = :off), config)
    cgm.image.optional_mode = true
    a, b = W.get_function!(cgm, mis[1]), W.get_function!(cgm, mis[2])
    W.process_worklist!(cgm)
    cgm.image.optional_mode = false
    h = W.with_image_owner(() -> W.get_function!(cgm, mis[3]), cgm.image, a)
    W.process_worklist!(cgm)
    while W.prepare_image_patches!(cgm) || !isempty(cgm.worklist)
        W.process_worklist!(cgm)
    end
    @test W.with_image_owner(() -> W.get_function!(cgm, mis[3]), cgm.image, b) === h
    @test h in cgm.image.optional && !cgm.image.failed
    W.get_function!(cgm, mis[2])
    @test !(h in cgm.image.optional)
    @test cgm.image.failed
end

@testset "optional functions and the program's settings" begin
    W = WasmCodegen
    world = Base.get_world_counter()
    # the caller's settings: an unsupported construct is an error of the program
    config = W.Config(verify = :off)
    cyc = W.entry_instance(ClosureCycle.run, (Float64,); world)
    held = W.entry_instance(HoldsCodeInstance.run, (Float64,); world)
    # a function queued while an optional function's values are serialized is emitted as optional:
    # its unsupported construct (a cycle, without shell-first serialization) is not the program's
    cgm = W.CGModule(W.collect_world([held, cyc]; world, verify = :off), config)
    opt = W.with_optional_config(cgm) do
        info = W.get_function!(cgm, held)
        W.process_worklist!(cgm)
        info
    end
    queued = W.with_image_owner(() -> W.get_function!(cgm, cyc), cgm.image, opt)
    W.process_worklist!(cgm)
    @test queued in cgm.image.optional
    @test isempty(cgm.diagnostics)
    # an optional function that a program function needs later: its error becomes the program's
    cgm = W.CGModule(W.collect_world([cyc]; world, verify = :off), config)
    first = W.with_optional_config(cgm) do
        info = W.get_function!(cgm, cyc)
        W.process_worklist!(cgm)
        info
    end
    @test isempty(cgm.diagnostics)
    @test W.get_function!(cgm, cyc) === first
    @test !(first in cgm.image.optional)
    @test any(d -> d.first === cyc, cgm.diagnostics)
end

# the runtime's generators, seeded from the host's entropy at the start, after the shells' fields
# are set (as `rt_rand_seeded` of runtime.jl)
shell_rand_seeded(x::Float64) = Libc.rand() != UInt32(362437) && Base.Partr.get_ptls_rng() != 0 ? x : -x

@testset "the host's seeds with shell-first serialization" begin
    c = WasmCodegen.compile(shell_rand_seeded, (Float64,); config = SHELL_FIRST)
    @test wasm_run(c, "shell_rand_seeded", 1.5; rettype = Float64) === shell_rand_seeded(1.5) === 1.5
end

# a pointer field allowlisted in `Config(image_pointer_fields)` keeps its address with shell-first
# serialization too, also in an object reached again through a closure it holds
module ShellFirstPointers
    mutable struct PtrHolder
        p::Ptr{UInt8}
    end
    const P = PtrHolder(Ptr{UInt8}(UInt(0x2000)))
    read_ptr() = UInt(P.p)
    mutable struct Holder
        p::Ptr{UInt8}
        back::Any
    end
    const H = let h = Holder(Ptr{UInt8}(UInt(0x3000)), nothing)
        h.back = () -> h.p
        h
    end
    read_holder() = UInt(H.p)
end

@testset "shell-first serialization and Config(image_pointer_fields)" begin
    S = ShellFirstPointers
    for shell in (false, true)
        cfg = WasmCodegen.Config(shell_first_mutables = shell, image_pointer_fields = [(S.PtrHolder, :p)])
        @test wasm_run(WasmCodegen.compile(S.read_ptr, (); config = cfg), "read_ptr"; rettype = UInt) == UInt(0x2000)
        # not allowlisted: null, as native images hold a mutable object's pointers
        @test wasm_run(WasmCodegen.compile(S.read_ptr, (); config = WasmCodegen.Config(shell_first_mutables = shell)),
                       "read_ptr"; rettype = UInt) == 0
    end
    cfg = WasmCodegen.Config(shell_first_mutables = true, image_pointer_fields = [(S.Holder, :p)])
    @test wasm_run(WasmCodegen.compile(S.read_holder, (); config = cfg), "read_holder"; rettype = UInt) == UInt(0x3000)
    @test wasm_run(WasmCodegen.compile(S.read_holder, (); config = WasmCodegen.Config(shell_first_mutables = true)),
                   "read_holder"; rettype = UInt) == 0
end

# the fields a program reads of the Methods and MethodInstances the image holds (name, module,
# file, line, sig, nargs, isva; def, specTypes), as of the build
module HoldsMethods
    f(x::Int) = x + 1
    f(x::Float64, y::Float64; scale=2) = x * y * scale
    g(@nospecialize(x), ys...) = 1
    f(0)
    const M = Ref{Method}(which(f, (Int,)))
    # (the last is the body of `f`'s method with a keyword argument: the one with `nkw` of 1)
    const MS = Method[which(f, (Int,)), which(f, (Float64, Float64)), which(g, (Int, Int)),
                      only(methods(Base.bodyfunction(which(f, (Float64, Float64)))))]
    const MI = first(Base.method_instances(f, Tuple{Int}, Base.get_world_counter()))
    # (a MethodInstance whose `specTypes` is not set, and one of a `specTypes` that is not a type)
    const UNSET = (mi = ccall(:jl_new_method_instance_uninit, Ref{Core.MethodInstance}, ()); mi.def = HoldsMethods; Ref{Any}(mi))
    const ODD = (mi = ccall(:jl_new_method_instance_uninit, Ref{Core.MethodInstance}, ()); mi.def = HoldsMethods; mi.specTypes = 17; mi)
    method_fields(x::Float64) = (m = M[]; (hash(String(m.name)), m.module === HoldsMethods, hash(String(m.file)),
                                           Int(m.line), Int(m.nargs), m.isva, m.sig === Tuple{typeof(f),Int}))
    numbers(i::Int) = (m = MS[i]; (Int(m.nargs), Int(m.nkw), m.isva, Int(m.nospecialize), Int(m.line)))
    mi_fields(x::Float64) = (MI.specTypes === Tuple{typeof(f),Int}, MI.def === M[])
    # (read as a field of any object: natively code that knows the object's type takes the field for set)
    unset(i::Int) = (mi = UNSET[]; (getfield(mi, :def) === HoldsMethods, try getfield(mi, :specTypes) === nothing ? 1 : 0 catch e; e isa UndefRefError ? 2 : 3 end))
    # (a Method whose `name` is not set, and a MethodInstance whose `specTypes` refers back to it)
    const UNNAMED = Ref{Any}(ccall(:jl_new_method_uninit, Ref{Method}, (Any,), HoldsMethods))
    unnamed(i::Int) = try getfield(UNNAMED[], :name) === :f ? 1 : 0 catch e; e isa UndefRefError ? 2 : 3 end
    const CYCLE = (mi = ccall(:jl_new_method_instance_uninit, Ref{Core.MethodInstance}, ()); mi.def = HoldsMethods; mi.specTypes = (mi,); mi)
    cycle(i::Int) = (CYCLE.specTypes::Tuple{Core.MethodInstance})[1] === CYCLE
    odd(i::Int) = ODD.specTypes === 17
end

@testset "fields of Methods and MethodInstances held by the image" begin
    @wtest HoldsMethods.method_fields(1.0)
    @test length(unique(HoldsMethods.numbers.(1:4))) == 4 && HoldsMethods.numbers(4)[2] == 1
    for i in 1:4
        @wtest HoldsMethods.numbers(i)
    end
    @wtest HoldsMethods.mi_fields(1.0)
    @test HoldsMethods.unset(1) == (true, 2)
    @wtest HoldsMethods.unset(1)
    @test HoldsMethods.unnamed(1) == 2
    @wtest HoldsMethods.unnamed(1)
    @test_throws WasmCodegen.UnsupportedConstructs WasmCodegen.compile(HoldsMethods.cycle, (Int,))
    @wtest HoldsMethods.odd(1)
end
