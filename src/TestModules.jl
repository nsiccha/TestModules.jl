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

# --- Deferred mode ---

_deferred = Ref(false)

"""Enable deferred mode: top-level `@testset` blocks register functions but don't run."""
defer!() = (_deferred[] = true)

"""Disable deferred mode: subsequent `@testset` blocks run immediately on definition."""
undefer!() = (_deferred[] = false)

"""Return `true` if deferred mode is active."""
is_deferred() = _deferred[]

# --- Per-module test registry ---

_registries = Dict{Module, Dict{Symbol, Tuple{Float64, Any}}}()

function _ensure_registry(mod::Module)
    get!(() -> Dict{Symbol, Tuple{Float64, Any}}(), _registries, mod)
end

"""Return a sorted list of `test_*` function names defined in `mod`."""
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

"""Run a single `test_*` function by name, seed the RNG, and cache the result. Returns the test result."""
function run_test!(mod::Module, name::Symbol; seed=42)
    fn = getfield(mod, name)
    Random.seed!(seed)
    cache = _ensure_registry(mod)
    result = fn()
    cache[name] = (time(), result)
    result
end

"""Run multiple test functions by name, returning a `Dict{Symbol, Any}` of results."""
function run_tests!(mod::Module, test_names; seed=42)
    results = Dict{Symbol, Any}()
    for n in test_names
        results[n] = run_test!(mod, n; seed)
    end
    results
end

"""Run all `test_*` functions in `mod`, returning a `Dict{Symbol, Any}` of results."""
function run_all!(mod::Module; seed=42)
    run_tests!(mod, test_names(mod); seed)
end

"""Get the cached `(timestamp, result)` tuple for a test, or `nothing` if not cached."""
cached(mod::Module, name::Symbol) = get(_ensure_registry(mod), name, nothing)

"""Get the full test result cache dict for `mod`."""
cache(mod::Module) = _ensure_registry(mod)

"""Clear all cached test results for `mod`."""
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
_is_testset_ref(x) = x === Symbol("@testset") || x === GlobalRef(@__MODULE__, Symbol("@testset"))

# Rewrite nested @testset calls to Test.@testset in the body AST
_demote_nested_testsets(x) = x
function _demote_nested_testsets(ex::Expr)
    if Meta.isexpr(ex, :macrocall) && _is_testset_ref(ex.args[1])
        return Expr(:macrocall, GlobalRef(Test, Symbol("@testset")), ex.args[2:end]...)
    end
    Expr(ex.head, map(_demote_nested_testsets, ex.args)...)
end

macro testset(args...)
    # Only wrap top-level testsets with literal string names
    # @testset "name" begin ... end  →  args = ("name", :(begin...end))
    # @testset "name" key=val begin ... end  →  also handled
    if length(args) >= 2 && args[1] isa String && Meta.isexpr(args[end], :block)
        name_str = args[1]
        func_name = _sanitize_name(name_str)
        # Rewrite nested @testset → Test.@testset so they don't get function-wrapped
        rewritten_args = map(_demote_nested_testsets, args)
        # Build the Test.@testset call
        testset_call = Expr(:macrocall, GlobalRef(Test, Symbol("@testset")), __source__, rewritten_args...)
        return esc(quote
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
