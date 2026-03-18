module TestModules

import Test
using Random

# Re-export everything from Test except @testset (which we replace)
for name in names(Test)
    name === :Test && continue
    name === Symbol("@testset") && continue
    @eval using Test: $name
    @eval export $name
end

export @testset, runtests!, defer!, undefer!, is_deferred
export test_names, run_test!, run_all!, run_tests!, cached, clear_cache!, cache

# --- Deferred mode ---

_deferred = Ref(false)
defer!() = (_deferred[] = true)
undefer!() = (_deferred[] = false)
is_deferred() = _deferred[]

# --- Per-module test registry ---

_registries = Dict{Module, Dict{Symbol, Tuple{Float64, Any}}}()

function _ensure_registry(mod::Module)
    get!(() -> Dict{Symbol, Tuple{Float64, Any}}(), _registries, mod)
end

function test_names(mod::Module)
    fns = Symbol[]
    for n in sort!(collect(names(mod; all=true)))
        startswith(string(n), "test_") || continue
        n === :test_names && continue
        f = getfield(mod, n)
        isa(f, Function) || continue
        isempty(methods(f)) && continue
        push!(fns, n)
    end
    fns
end

function run_test!(mod::Module, name::Symbol; seed=42)
    fn = getfield(mod, name)
    Random.seed!(seed)
    cache = _ensure_registry(mod)
    result = fn()
    cache[name] = (time(), result)
    result
end

function run_tests!(mod::Module, test_names; seed=42)
    results = Dict{Symbol, Any}()
    for n in test_names
        results[n] = run_test!(mod, n; seed)
    end
    results
end

function run_all!(mod::Module; seed=42)
    run_tests!(mod, test_names(mod); seed)
end

cached(mod::Module, name::Symbol) = get(_ensure_registry(mod), name, nothing)
cache(mod::Module) = _ensure_registry(mod)

function clear_cache!(mod::Module)
    empty!(_ensure_registry(mod))
end

"""
    runtests!(mod; seed=42)

Run all tests in a module, wrapped in a top-level `@testset`.
Intended for CI (`runtests.jl`).
"""
function runtests!(mod::Module; seed=42)
    name = string(nameof(mod))
    Test.@testset "$name" begin
        run_all!(mod; seed)
    end
end

# --- @testset macro (shadows Test.@testset) ---

function _sanitize_name(name::String)
    s = replace(lowercase(name), r"[^a-z0-9]+" => "_")
    s = strip(s, '_')
    Symbol("test_" * s)
end

"""
    @testset "name" begin ... end

Drop-in replacement for `Test.@testset`. Top-level testsets with string literal
names are additionally wrapped as individually re-runnable functions (`test_name()`).

- **Normal mode**: registers + runs immediately (identical to `Test.@testset`)
- **After `defer!()`**: registers only (for web apps that include test files)

Nested testsets, `@testset for`, and testsets with interpolated names are
passed through to `Test.@testset` unchanged.
"""
macro testset(args...)
    # Only wrap top-level testsets with literal string names
    # @testset "name" begin ... end  →  args = ("name", :(begin...end))
    # @testset "name" key=val begin ... end  →  also handled
    if length(args) >= 2 && args[1] isa String && Meta.isexpr(args[end], :block)
        name_str = args[1]
        func_name = _sanitize_name(name_str)
        # Build the Test.@testset call
        testset_call = Expr(:macrocall, GlobalRef(Test, Symbol("@testset")), __source__, args...)
        return esc(quote
            # Always emit infrastructure on first @testset
            if !@isdefined(_testmodules_initialized)
                _testmodules_initialized = true
                test_names() = $TestModules.test_names(@__MODULE__)
                run_test!(name::Symbol; seed=42) = $TestModules.run_test!(@__MODULE__, name; seed)
                run_tests!(names; seed=42) = $TestModules.run_tests!(@__MODULE__, names; seed)
                run_all!(; seed=42) = $TestModules.run_all!(@__MODULE__; seed)
                cached(name::Symbol) = $TestModules.cached(@__MODULE__, name)
                clear_cache!() = $TestModules.clear_cache!(@__MODULE__)
                cache() = $TestModules._ensure_registry(@__MODULE__)
            end
            # Always define the function (so Revise can update it)
            function $func_name()
                $testset_call
            end
            # Only run immediately if not deferred
            if !$TestModules.is_deferred()
                $func_name()
            end
        end)
    else
        # Delegate to Test.@testset for everything else (@testset for, interpolated names, etc.)
        return esc(Expr(:macrocall, GlobalRef(Test, Symbol("@testset")), __source__, args...))
    end
end

end # module TestModules
