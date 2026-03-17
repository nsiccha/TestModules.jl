module TestModules

using Test
using Random

export @testmodule, runtests!

"""
    @testmodule module Name ... end

Define a test module where top-level `@testset "name" begin ... end` blocks are
automatically wrapped into individually runnable functions.

Generates the standard test module interface:
- `test_names()` — ordered list of test function names (as Symbols)
- `run_test!(name; seed=42)` — run a single test, cache the result
- `run_all!(; seed=42)` — run all tests
- `cache()` — the result cache `Dict{Symbol, Tuple{Float64, Any}}`
- `cached(name)` — get cached result or `nothing`
- `clear_cache!()` — empty the cache

## Example

```julia
using TestModules

@testmodule module MyTests
using Test

@testset "arithmetic" begin
    @test 1 + 1 == 2
end

@testset "strings" begin
    @test uppercase("hi") == "HI"
end
end

# Run individually:
MyTests.run_test!(:test_arithmetic)

# Run all:
MyTests.run_all!()

# Or use runtests! for CI:
runtests!(MyTests)
```

Non-testset code (helper functions, imports, struct definitions) is preserved
at module level. Only top-level `@testset "literal name" begin ... end` blocks
are registered; nested testsets, testsets with interpolated names, and
`@testset for` loops are left as-is (put them inside a registered testset).
"""
macro testmodule(mod_expr)
    if Meta.isexpr(mod_expr, :module)
        return _testmodule_module(mod_expr)
    elseif Meta.isexpr(mod_expr, :block)
        return _testmodule_block(mod_expr)
    else
        error("@testmodule expects `module Name ... end` or `begin ... end`")
    end
end

# Legacy form: @testmodule module Name ... end
# Emits a module expression (NOT Revise-friendly for included files)
function _testmodule_module(mod_expr)
    mod_name = mod_expr.args[2]
    body_block = mod_expr.args[3]

    test_entries, other_exprs = _process_testmodule_body(body_block.args)
    test_names_vec = [p.first for p in test_entries]

    new_body = Expr(:block)

    for ex in other_exprs
        push!(new_body.args, ex)
    end

    for (func_name, testset_expr) in test_entries
        push!(new_body.args, :(
            function $(func_name)()
                $(testset_expr)
            end
        ))
    end

    names_expr = Expr(:vect, QuoteNode.(test_names_vec)...)
    push!(new_body.args, quote
        _cache = Dict{Symbol, Tuple{Float64, Any}}()
        cache() = _cache
        test_names() = $(names_expr)

        function run_test!(name::Symbol; seed=42)
            fn = getfield(@__MODULE__, name)
            Random.seed!(seed)
            result = fn()
            _cache[name] = (time(), result)
            result
        end

        function run_tests!(names; seed=42)
            results = Dict{Symbol, Any}()
            for n in names
                results[n] = run_test!(n; seed)
            end
            results
        end

        function run_all!(; seed=42)
            run_tests!(test_names(); seed)
        end

        cached(name::Symbol) = get(_cache, name, nothing)

        function clear_cache!()
            empty!(_cache)
        end
    end)

    new_mod = Expr(:module, mod_expr.args[1], mod_name, new_body)
    esc(new_mod)
end

# New form: @testmodule begin ... end (inside a plain module)
# Emits individual expressions — Revise-friendly
function _testmodule_block(body_block)
    test_entries, other_exprs = _process_testmodule_body(body_block.args)

    result = Expr(:block)

    # Emit non-test expressions (helpers, structs, imports)
    for ex in other_exprs
        push!(result.args, ex)
    end

    # Emit test functions as individual top-level definitions
    for (func_name, testset_expr) in test_entries
        push!(result.args, :(
            function $(func_name)()
                $(testset_expr)
            end
        ))
    end

    # Emit infrastructure with DYNAMIC test discovery
    push!(result.args, quote
        if !@isdefined(_cache)
            _cache = Dict{Symbol, Tuple{Float64, Any}}()
        end
        cache() = _cache

        function test_names()
            fns = Symbol[]
            for n in sort!(collect(names(@__MODULE__; all=true)))
                startswith(string(n), "test_") || continue
                n === :test_names && continue
                f = getfield(@__MODULE__, n)
                isa(f, Function) || continue
                isempty(methods(f)) && continue
                push!(fns, n)
            end
            fns
        end

        function run_test!(name::Symbol; seed=42)
            fn = getfield(@__MODULE__, name)
            Random.seed!(seed)
            result = fn()
            _cache[name] = (time(), result)
            result
        end

        function run_tests!(names; seed=42)
            results = Dict{Symbol, Any}()
            for n in names
                results[n] = run_test!(n; seed)
            end
            results
        end

        function run_all!(; seed=42)
            run_tests!(test_names(); seed)
        end

        cached(name::Symbol) = get(_cache, name, nothing)

        function clear_cache!()
            empty!(_cache)
        end
    end)

    esc(result)
end

"""
    runtests!(mod; seed=42)

Run all tests in a `@testmodule` module, wrapped in a top-level `@testset`.
Intended for CI (`runtests.jl`).
"""
function runtests!(mod; seed=42)
    name = string(nameof(mod))
    @testset "$name" begin
        mod.run_all!(; seed)
    end
end

# --- Internal helpers ---

function _sanitize_name(name::String)
    s = replace(lowercase(name), r"[^a-z0-9]+" => "_")
    s = strip(s, '_')
    Symbol("test_" * s)
end

function _is_toplevel_testset(ex)
    Meta.isexpr(ex, :macrocall) && length(ex.args) >= 4 &&
        ex.args[1] == Symbol("@testset") &&
        ex.args[3] isa String &&
        Meta.isexpr(ex.args[4], :block)
end

function _process_testmodule_body(body)
    test_entries = Pair{Symbol, Expr}[]
    other_exprs = Expr[]
    seen_names = Set{Symbol}()

    for ex in body
        ex isa LineNumberNode && continue
        if _is_toplevel_testset(ex)
            name_str = ex.args[3]
            func_name = _sanitize_name(name_str)
            if func_name in seen_names
                error("@testmodule: duplicate test name after sanitization: $func_name (from \"$name_str\")")
            end
            push!(seen_names, func_name)
            push!(test_entries, func_name => ex)
        else
            push!(other_exprs, ex)
        end
    end

    test_entries, other_exprs
end

end # module TestModules
