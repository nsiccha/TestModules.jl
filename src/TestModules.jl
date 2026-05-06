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

export @testset, runtests!
export test_names, run_test!, run_all!, run_tests!, cached, clear_cache!, cache

# --- Per-module test registry ---

# Whether a binding picked out of `names(mod; all=true)` is a runnable test
# function. Dispatched on Function vs anything else so we don't accidentally
# call `methods` on non-callables.
_is_runnable_test(f::Function) = !isempty(methods(f))
_is_runnable_test(_) = false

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
        _is_runnable_test(getfield(mod, n)) || continue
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
names are wrapped as individually callable functions (`test_name()`), but never
auto-run. Use `run_test!`, `run_all!`, or `runtests!` to execute them.

This is Revise-friendly: when a test body changes, Revise redefines the function
without triggering execution.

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

# Pass-through to Test.@testset for everything we don't want to wrap as a
# named function (interpolated names, @testset for, …).
_testset_passthrough(args, __source__) =
    Expr(:macrocall, GlobalRef(Test, Symbol("@testset")), __source__, args...)

# Top-level testset rewrite — dispatched on the type of the first arg. Only
# literal-String-named testsets whose final argument is a `:block` get wrapped
# as a callable `function $func_name() ... end`; everything else passes through.
_testset_expand(name::String, args, __source__) =
    Meta.isexpr(args[end], :block) ? _testset_wrap(name, args, __source__) :
                                     _testset_passthrough(args, __source__)
_testset_expand(_, args, __source__) = _testset_passthrough(args, __source__)

_testset_wrap(name::String, args, __source__) = begin
    func_name = _sanitize_name(name)
    rewritten_args = map(_demote_nested_testsets, args)
    testset_call = Expr(:macrocall, GlobalRef(Test, Symbol("@testset")), __source__, rewritten_args...)
    quote
        function $func_name()
            $testset_call
        end
    end
end

macro testset(args...)
    # @testset "name" begin ... end  →  wraps as function test_name()
    # @testset "name" key=val begin ... end  →  also handled
    # everything else → passes through to Test.@testset
    isempty(args) && return esc(_testset_passthrough(args, __source__))
    esc(_testset_expand(args[1], args, __source__))
end

end # module TestModules
