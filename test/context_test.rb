# frozen_string_literal: true

require "test_helper"
require "rbconfig"
require "tmpdir"

class ContextTest < Minitest::Test
  include ScriptHelper

  def setup
    @sandboxes = []
  end

  def teardown
    @sandboxes&.each(&:dispose)
  end

  def sandbox(**options)
    QuickRacer::Context.new(max_memory: 32 * 1024 * 1024, **options).tap { |s| @sandboxes << s }
  end

  def test_options_are_validated
    assert_raises(TypeError) { QuickRacer::Context.new(max_memory: "16") }
    assert_raises(ArgumentError) { QuickRacer::Context.new(max_memory: -1) }
    assert_raises(ArgumentError) { QuickRacer::Context.new(max_memory: nil) }
    assert_raises(ArgumentError) { QuickRacer::Context.new(max_memory: 0) }
    assert_raises(ArgumentError) { QuickRacer::Context.new(fuel: 0) }
    assert_raises(TypeError) { QuickRacer::Context.new(fuel: 1.5) }
    assert_raises(ArgumentError) { QuickRacer::Context.new(unknown: 1) }
    assert_raises(QuickRacer::OutOfMemoryError) { QuickRacer::Context.new(max_memory: 1024) }
  end

  def test_max_memory_above_192_mib
    s = sandbox(max_memory: 1 << 30)
    assert_equal 200 << 20, s.eval("globalThis.b = new ArrayBuffer(200 << 20); b.byteLength")
    assert_operator s.heap_stats[:wasm][:size], :>, 200 << 20
  end

  def test_max_memory_of_4_gib_is_accepted
    s = sandbox(max_memory: 4 << 30)
    assert_equal 2, s.eval("1 + 1")
  end

  def test_max_memory_above_4_gib_raises
    assert_raises(ArgumentError) { QuickRacer::Context.new(max_memory: (4 << 30) + 1) }
  end

  def test_errors_follow_mini_racer_names
    [
      QuickRacer::ScriptTerminatedError,
      QuickRacer::OutOfMemoryError,
      QuickRacer::ParseError,
      QuickRacer::RuntimeError,
      QuickRacer::ContextDisposedError,
    ].each { |klass| assert_operator klass, :<, QuickRacer::Error }
    assert_operator QuickRacer::Error, :<, StandardError
  end

  def test_values_cross_as_json
    s = sandbox
    assert_nil s.eval("null")
    assert_nil s.eval("undefined")
    assert_nil s.eval("(function () {})")
    assert_equal true, s.eval("true")
    assert_equal 42, s.eval("40 + 2")
    assert_equal 1.5, s.eval("3 / 2")
    assert_equal "héllo 東京 👩‍💻", s.eval("'héllo 東京 👩‍💻'")
    assert_equal "a\u0000b", s.eval("'a\\u0000b'")
    assert_equal [1, "two", nil, nil], s.eval("[1, 'two', undefined, function () {}]")
    assert_equal(
      { "a" => 1, "b" => { "c" => [true] } },
      s.eval("({ a: 1, b: { c: [true] }, f() {}, u: undefined })"),
    )
    assert_equal [nil, nil, nil, 0, 2**53, 1e300],
                 s.eval("[NaN, Infinity, -Infinity, -0, 2 ** 53, 1e300]")
    assert_equal "1970-01-01T00:00:00.500Z", s.eval("new Date(500)")
    assert_equal "\u{FFFD}x", s.eval("'\\ud800x'")
    assert_equal ["\u{FFFD}", "\\ud800"], s.eval("['\\udfff', '\\\\ud800']")
    assert_equal "\u{1F600}", s.eval("'\\ud83d\\ude00'")

    s.eval("function echo(value) { return value }")
    payload = {
      "text" => "café \"q\" \\ \n\t \u0000 nul",
      "list" => [1, 2.5, true, false, nil, { "k" => "v" }],
    }
    assert_equal payload, s.call("echo", payload)
    assert_equal({ "sym" => "value" }, s.call("echo", { sym: :value }))
    assert_equal 1, s.call("echo", 1.0)
    assert_equal "\u00e9", s.call("echo", "\xE9".dup.force_encoding("ISO-8859-1"))
    assert_equal({ "fuel" => 1 }, s.call("echo", fuel: 1))
    [
      Float::NAN,
      Float::INFINITY,
      Time.now,
      Object.new,
      { 1 => 2 },
      "\xFF".dup.force_encoding("UTF-8"),
    ].each { |value| assert_raises(JSON::GeneratorError, value.inspect) { s.call("echo", value) } }
  end

  def test_large_payloads_fit_in_max_memory
    s = sandbox(max_memory: 64 * 1024 * 1024, fuel: 10_000_000_000)
    size = 8 * 1024 * 1024
    assert_equal size, s.call("String", "x" * size).bytesize
    assert_equal size, s.eval("'y'.repeat(#{size})").bytesize
    assert_equal 1, s.eval("1;" + " " * size)
  end

  def test_globals_and_top_level_bindings_persist
    s = sandbox
    s.eval("var counter = 1; const fixed = 10; let mutable = 5", filename: "state.js")
    assert_equal 2, s.eval("counter += 1")
    assert_equal 16, s.eval("fixed + ++mutable")
    assert_equal 6, s.eval("mutable")
  end

  def test_call_resolves_dotted_paths_including_const_bindings
    s = sandbox
    s.eval(<<~JS)
      function add(a, b) { return a + b }
      const lib = { tag: "lib", f(x) { return this.tag + ":" + x }, nested: { g() { return this === lib.nested } } };
      let later = () => "arrow";
      var api = { async load(x) { await null; return x * 2 } };
    JS
    assert_equal 5, s.call("add", 2, 3)
    assert_equal "lib:1", s.call("lib.f", 1)
    assert_equal true, s.call("lib.nested.g")
    assert_equal "arrow", s.call("later")
    assert_equal 2, s.call("Math.max", 1, 2)
    assert_equal 42, s.call("api.load", 21)

    error = assert_raises(QuickRacer::RuntimeError) { s.call("missing.fn") }
    assert_js_error "ReferenceError: missing is not defined", error
    error = assert_raises(QuickRacer::RuntimeError) { s.call("lib.tag") }
    assert_js_error "TypeError: lib.tag is not a function", error
    assert_raises(QuickRacer::RuntimeError) { s.call("lib.absent.f") }
  end

  def test_attach_exposes_ruby_callables_at_dotted_paths
    s = sandbox
    s.attach(
      "discourse.search",
      ->(query, options) { { "query" => query, "limit" => options["limit"], "hits" => [1, 2] } },
    )
    s.attach("top", -> { "top" })
    assert_equal(
      { "query" => "cats", "limit" => 3, "hits" => [1, 2] },
      s.eval("discourse.search('cats', { limit: 3 })"),
    )
    assert_equal "top", s.eval("top()")
    assert_equal "search", s.eval("discourse.search.name")

    s.eval("const tools = { existing: 1 }")
    s.attach("tools.deep.echo", ->(*args) { args })
    assert_equal [1, "two", nil, { "x" => [] }],
                 s.eval("tools.deep.echo(1, 'two', undefined, { x: [] })")
    assert_equal 1, s.eval("tools.existing")

    s.attach("top", -> { "replaced" })
    assert_equal "replaced", s.eval("top()")

    s.attach("block.form") { |a, b| a * b }
    assert_equal 12, s.call("block.form", 3, 4)

    s.attach("nan", -> { Float::NAN })
    assert_equal "Error: host function failed", s.eval("try { nan() } catch (e) { String(e) }")
    assert_raises(JSON::GeneratorError) { s.eval("nan()") }

    s.attach("made.on.demand", -> { 1 })
    assert_equal "object", s.eval("typeof made.on")
    s.eval("var scalar = 5")
    error = assert_raises(QuickRacer::RuntimeError) { s.attach("scalar.fn", -> {}) }
    assert_match(/not an object/, error.message)
  end

  def test_a_failed_attach_keeps_the_existing_binding
    s = sandbox
    s.attach("lib.f", -> { "original" })
    s.eval("Object.freeze(lib)")
    assert_raises(QuickRacer::RuntimeError) { s.attach("lib.f", -> { "replacement" }) }
    assert_equal "original", s.eval("lib.f()")
  end

  def test_errors_from_callables_reach_javascript_without_their_message
    s = sandbox
    s.attach("fail", -> { raise KeyError, "no user secret@example.com" })
    caught = s.eval(<<~JS)
      try { fail() } catch (e) { [e instanceof Error, e.name, e.message, String(e), String(e.stack)] }
    JS
    assert_equal [true, "Error", "host function failed", "Error: host function failed"],
                 caught.first(4)
    refute_match(/secret|KeyError/, caught.join("\n"))
    error = assert_raises(KeyError) { s.eval("fail()") }
    assert_equal "no user secret@example.com", error.message

    s.attach("arity", ->(a) { a })
    assert_equal "host function failed", s.eval("try { arity(1, 2) } catch (e) { e.message }")
    assert_raises(ArgumentError) { s.eval("arity(1, 2)") }
    assert_equal 2, s.eval("1 + 1")
  end

  def test_script_errors_from_callables_show_their_message
    s = sandbox
    s.attach("fail", ->(message) { raise QuickRacer::ScriptError, message })
    caught =
      s.eval(
        "try { fail('nope') } catch (e) { [e instanceof Error, e.name, e.message, String(e)] }",
      )
    assert_equal [true, "Error", "nope", "Error: nope"], caught
    error = assert_raises(QuickRacer::ScriptError) { s.eval("fail('uncaught')") }
    assert_equal "uncaught", error.message
  end

  def test_uncaught_errors_from_callables_are_raised_as_they_were
    s = sandbox
    custom = Class.new(StandardError)
    raised = []
    s.attach(
      "fail",
      ->(message) do
        raised << custom.new(message)
        raise raised.last
      end,
    )
    s.eval("function outer() { fail('uncaught') }")
    error = assert_raises(custom) { s.call("outer") }
    assert_same raised.last, error
    error = assert_raises(custom) { s.eval("(async () => { await null; fail('async') })()") }
    assert_same raised.last, error

    assert_equal "caught", s.eval("try { fail('a') } catch (e) { 'caught' }")
    assert_js_error "Error: later",
                    assert_raises(QuickRacer::RuntimeError) {
                      s.eval("try { fail('a') } catch (e) {}; throw new Error('later')")
                    }
    error = assert_raises(custom) { s.eval("try { fail('again') } catch (e) { throw e }") }
    assert_same raised.last, error
    error =
      assert_raises(custom) do
        s.eval(
          "var kept; try { fail('kept') } catch (e) { kept = e }; try { fail('other') } catch {}; throw kept",
        )
      end
    assert_equal "kept", error.message
    assert_js_error "Error: host function failed",
                    assert_raises(QuickRacer::RuntimeError) { s.eval("throw kept") }
    assert_equal 2, s.eval("1 + 1")
  end

  def test_a_script_cannot_pass_off_another_error_as_a_callable_error
    s = sandbox
    s.attach("fail", -> { raise QuickRacer::ScriptError, "real" })
    forged = <<~JS
      let caught;
      try { fail() } catch (e) { caught = e }
      const fake = new Error(caught.message);
      for (const key of Reflect.ownKeys(caught)) Object.defineProperty(fake, key, Object.getOwnPropertyDescriptor(caught, key));
      Object.setPrototypeOf(fake, Object.getPrototypeOf(caught));
      throw fake
    JS
    assert_js_error "Error: real", assert_raises(QuickRacer::RuntimeError) { s.eval(forged) }
    assert_js_error "Error: real",
                    assert_raises(QuickRacer::RuntimeError) { s.eval("throw new Error('real')") }
  end

  def test_non_standard_errors_from_callables_propagate_and_dispose
    s = sandbox
    s.attach("explode", -> { raise NoMemoryError, "host is out of memory" })
    error = assert_raises(NoMemoryError) { s.eval("try { explode() } catch (e) { 'swallowed' }") }
    assert_equal "host is out of memory", error.message
    assert_raises(QuickRacer::ContextDisposedError) { s.eval("1") }
  end

  def test_host_requested_stop_cannot_be_caught
    s = sandbox
    stop = QuickRacer::ScriptTerminatedError.new("stopped by host")
    s.attach("stop", -> { raise stop })
    s.eval("var after = 0")
    error =
      assert_raises(QuickRacer::ScriptTerminatedError) do
        s.eval("try { stop() } catch (e) { after = 1 } finally { after = 2 }; after = 3")
      end
    assert_same stop, error
    assert_equal 0, s.eval("after")
    assert_raises(QuickRacer::ScriptTerminatedError) do
      s.eval("(async () => { try { await null; stop() } catch (e) {} ; after = 4 })()")
    end
    assert_equal 0, s.eval("after")
    assert_equal 2, s.eval("1 + 1")
  end

  def test_attached_functions_allow_50_calls_by_default
    s = sandbox
    calls = 0
    s.attach("search") { calls += 1 }
    assert_equal 50, s.eval("let n = 0; for (let i = 0; i < 50; i++) n = search(); n")
    message = s.eval(<<~JS)
      for (let i = 0; i < 50; i++) search();
      try { search(); 'not thrown' } catch (e) { [e instanceof Error, String(e)] }
    JS
    assert_equal [true, "Error: search was called more than 50 times"], message
    assert_equal 100, calls
  end

  def test_a_call_after_the_limit_error_terminates_the_script
    s = sandbox
    s.attach("search", -> { 1 }, max_calls: 2)
    s.eval("var after = 0")
    error =
      assert_raises(QuickRacer::ScriptTerminatedError) do
        s.eval("search(); search(); try { search() } catch {} try { search() } catch {} after = 1")
      end
    assert_equal "search was called more than 2 times", error.message
    assert_equal 0, s.eval("after")
    error =
      assert_raises(QuickRacer::ScriptTerminatedError) do
        s.eval("while (true) { try { search() } catch {} }")
      end
    assert_equal "search was called more than 2 times", error.message
    refute_predicate s, :disposed?
  end

  def test_an_uncaught_limit_error_reaches_ruby
    s = sandbox
    s.attach("search", -> { 1 }, max_calls: 2)
    error = assert_raises(QuickRacer::ScriptError) { s.eval("search(); search(); search()") }
    assert_equal "search was called more than 2 times", error.message
  end

  def test_call_counts_reset_for_each_eval_and_call
    s = sandbox
    s.attach("tools.search", -> { 1 }, max_calls: 3)
    s.eval("function three() { tools.search(); tools.search(); return tools.search() }")
    3.times do
      assert_equal 1, s.eval("three()")
      assert_equal 1, s.call("three")
    end
  end

  def test_max_calls_nil_removes_the_limit
    s = sandbox
    calls = 0
    s.attach("search", max_calls: nil) { calls += 1 }
    assert_equal 10_000, s.eval("let n = 0; for (let i = 0; i < 10000; i++) n = search(); n")
    assert_equal 10_000, calls
  end

  def test_max_calls_is_validated
    s = sandbox
    assert_raises(TypeError) { s.attach("f", -> {}, max_calls: 1.5) }
    assert_raises(TypeError) { s.attach("f", -> {}, max_calls: "5") }
    assert_raises(ArgumentError) { s.attach("f", -> {}, max_calls: 0) }
    assert_raises(ArgumentError) { s.attach("f", -> {}, max_calls: -1) }
    assert_equal "undefined", s.eval("typeof f")
  end

  def test_each_function_has_its_own_limit
    s = sandbox
    s.attach("a", -> { "a" }, max_calls: 1)
    s.attach("b", -> { "b" }, max_calls: 2)
    assert_equal %w[a b b], s.eval("[a(), b(), b()]")
    assert_equal "Error: b was called more than 2 times",
                 s.eval("a(); b(); b(); try { b() } catch (e) { String(e) }")
  end

  def test_reattaching_replaces_the_limit
    s = sandbox
    s.attach("f", -> { 1 }, max_calls: 1)
    s.attach("f", -> { 2 }, max_calls: 3)
    assert_equal [2, 2, 2], s.eval("[f(), f(), f()]")
    s.attach("f", -> { 3 })
    assert_equal "Error: f was called more than 50 times",
                 s.eval("for (let i = 0; i < 50; i++) f(); try { f() } catch (e) { String(e) }")
  end

  def test_limits_default_to_1_billion_fuel_and_16_mib
    s = QuickRacer::Context.new.tap { |c| @sandboxes << c }
    assert_equal [16 * 1024 * 1024, 1_000_000_000], [s.max_memory, s.fuel]
    s.eval("function work(n) { let s = 0; for (let i = 0; i < n; i++) s += i; return s }")
    assert_raises(QuickRacer::ScriptTerminatedError) { s.call("work", 2_000_000) }
    assert_predicate s, :disposed?
  end

  def test_nil_fuel_means_no_limit
    s = sandbox(fuel: nil)
    assert_nil s.fuel
    s.eval("function work(n) { let s = 0; for (let i = 0; i < n; i++) s += i; return s }")
    assert_equal 1_999_999_000_000, s.call("work", 2_000_000)
    assert_operator s.fuel_consumed, :>, 1_000_000_000
  end

  def test_fuel_exhaustion_terminates_and_disposes
    s = sandbox(fuel: 50_000_000)
    assert_equal 2, s.eval("1 + 1")
    error =
      assert_raises(QuickRacer::ScriptTerminatedError) do
        s.eval("try { while (true) {} } catch (e) { 'caught' } finally { 'ignored' }")
      end
    assert_match(/fuel/, error.message)
    assert_raises(QuickRacer::ContextDisposedError) { s.eval("1") }
  end

  def test_fuel_stops_runaway_builtins
    s = sandbox(fuel: 1_000_000_000)
    s.eval("const doc = JSON.stringify(Array.from({ length: 1e4 }, (_, i) => ({ i })))")
    assert_raises(QuickRacer::ScriptTerminatedError) { s.eval("while (true) JSON.parse(doc)") }

    s = sandbox(fuel: 1_000_000_000, max_memory: 128 * 1024 * 1024)
    assert_raises(QuickRacer::ScriptTerminatedError) do
      s.eval("let a = new Array(10000); while (true) { a = a.concat(new Array(10000)) }")
    end
    assert s.disposed?
  end

  def test_fuel_excludes_time_in_callables
    s = sandbox(fuel: 10_000_000)
    s.attach(
      "slow",
      ->(ms) do
        sleep(ms / 1000.0)
        ms
      end,
    )
    assert_equal 600, s.eval("slow(200) + slow(200) + slow(200)")
  end

  def test_fuel_is_a_budget_for_each_call
    s = sandbox(fuel: 100_000_000)
    s.eval("function work(n) { let s = 0; for (let i = 0; i < n; i++) s += i; return s }")
    3.times { s.call("work", 60_000) }
    s.eval("work(60_000)")
    assert_raises(QuickRacer::ScriptTerminatedError) { s.call("work", 180_000) }
  end

  def test_fuel_consumed_measures_the_last_eval_or_call
    s = sandbox
    assert_nil s.fuel_consumed
    s.eval("function fib(n) { return n < 2 ? n : fib(n - 1) + fib(n - 2) }")
    s.call("fib", 20)
    first = s.fuel_consumed
    assert_in_delta 23_000_000, first, 2_000_000
    s.call("fib", 20)
    assert_in_delta first, s.fuel_consumed, 1_000
  end

  def test_fuel_consumed_counts_imports_and_promises
    s = sandbox
    s.add_module("m.js", "export default 42")
    s.eval("import('m.js').then((m) => m.default)")
    import = s.fuel_consumed
    s.eval("0")
    assert_operator import, :>, s.fuel_consumed
    s.eval("(async () => { for (let i = 0; i < 1000; i++) await i })()")
    assert_operator s.fuel_consumed, :>, 1_000_000
  end

  def test_fuel_consumed_is_the_whole_budget_when_fuel_runs_out
    s = sandbox(fuel: 10_000_000)
    assert_raises(QuickRacer::ScriptTerminatedError) { s.eval("while (true) {}") }
    assert_equal 10_000_000, s.fuel_consumed
    assert_raises(QuickRacer::ContextDisposedError) { s.eval("1") }
    assert_equal 10_000_000, s.fuel_consumed
    s.dispose
    assert_equal 10_000_000, Thread.new { s.fuel_consumed }.value
  end

  def test_fuel_consumed_ignores_setup_and_calls_that_never_start
    s = sandbox(fuel: 100_000_000)
    s.eval("1 + 1")
    used = s.fuel_consumed
    s.attach("noop") { nil }
    s.add_module("m.js", "export default 1")
    assert_raises(JSON::GeneratorError) { s.call("String", Float::NAN) }
    assert_equal used, s.fuel_consumed
  end

  def test_out_of_memory_disposes_the_context
    s = sandbox(max_memory: 8 * 1024 * 1024)
    error =
      assert_raises(QuickRacer::OutOfMemoryError) do
        s.eval(
          "try { const a = []; while (true) a.push('x'.repeat(1000) + a.length) } catch (e) { 'caught' }",
        )
      end
    assert_equal "out of memory (max_memory #{8 * 1024 * 1024} bytes)", error.message
    assert_predicate s, :disposed?
    assert_raises(QuickRacer::ContextDisposedError) { s.eval("1") }
    assert_equal 2, sandbox(max_memory: 8 * 1024 * 1024).eval("1 + 1")
  end

  def test_every_way_to_run_out_of_memory_raises_out_of_memory
    big = "y" * (12 * 1024 * 1024)
    {
      "a growing array" => ->(s) { s.eval("const a = []; while (true) a.push('x'.repeat(1000))") },
      "a buffer" => ->(s) { s.eval("new ArrayBuffer(2 ** 31 - 1).byteLength") },
      "a string passed in" => ->(s) { s.call("String", big) },
      "a large source" => ->(s) { s.eval("1;" + big) },
      "a large result" => ->(s) { s.eval("'z'.repeat(5 * 1024 * 1024)") },
      "a large host reply" => ->(s) do
        s.attach("reply", -> { big })
        s.eval("reply().length")
      end,
    }.each do |what, run|
      s = sandbox(max_memory: 8 * 1024 * 1024)
      assert_raises(QuickRacer::OutOfMemoryError, what) { run.call(s) }
      assert_predicate s, :disposed?, what
      assert_equal 2, sandbox(max_memory: 8 * 1024 * 1024).eval("1 + 1"), what
    end
  end

  def test_fuel_and_memory_limits_are_independent
    s = sandbox(max_memory: 4 * 1024 * 1024, fuel: 50_000_000)
    assert_raises(QuickRacer::ScriptTerminatedError) { s.eval("while (true) {}") }
    s = sandbox(max_memory: 4 * 1024 * 1024, fuel: 50_000_000_000)
    assert_raises(QuickRacer::OutOfMemoryError) do
      s.eval("const a = []; while (true) a.push({ n: a.length })")
    end
  end

  def test_deep_recursion_is_catchable_and_leaves_state_intact
    s = sandbox
    s.eval("const kept = { list: Array.from({ length: 1000 }, (_, i) => i) }")
    s.eval("function down(n) { return down(n + 1) + 1 }")
    5.times { assert_equal "RangeError", s.eval("try { down(0) } catch (e) { e.name }") }
    assert_equal 499_500, s.eval("kept.list.reduce((a, b) => a + b)")
  end

  def test_parse_and_runtime_errors
    s = sandbox
    error = assert_raises(QuickRacer::ParseError) { s.eval("function {", filename: "broken.js") }
    assert_match(/\A\[QuickRacer\] JS Error: SyntaxError: .+broken\.js:1/, error.message)

    error = assert_raises(QuickRacer::RuntimeError) { s.eval("let x = 1; x()") }
    assert_js_error "TypeError: not a function", error
    error = assert_raises(QuickRacer::RuntimeError) { s.eval("undefinedFunction()") }
    assert_js_error "ReferenceError: undefinedFunction is not defined", error
    error =
      assert_raises(QuickRacer::RuntimeError) do
        s.eval(
          "class Custom extends Error { constructor(m) { super(m); this.name = 'Custom' } }; throw new Custom('bad')",
        )
      end
    assert_js_error "Custom: bad", error
    error = assert_raises(QuickRacer::RuntimeError) { s.eval("throw 'plain'") }
    assert_equal "[QuickRacer] JS Error: plain", error.message
    error =
      assert_raises(QuickRacer::RuntimeError) { s.eval("Promise.reject(new RangeError('later'))") }
    assert_js_error "RangeError: later", error
    error = assert_raises(QuickRacer::RuntimeError) { s.eval("new Promise(() => {})") }
    assert_match(/unresolved Promise/, error.message)

    error =
      assert_raises(QuickRacer::RuntimeError) do
        s.eval("function down(n) { return down(n + 1) + 1 }\ndown(0)")
      end
    assert_js_error "RangeError: Maximum call stack size exceeded", error
    assert_equal 2, s.eval("1 + 1")
  end

  def test_script_errors_put_the_filtered_stack_in_the_message
    s = sandbox
    s.eval(
      "function lookup(u) { return u.name }\nfunction run() { return lookup(null) }",
      filename: "tools.js",
    )
    error = assert_raises(QuickRacer::RuntimeError) { s.call("run") }
    assert_equal <<~TEXT.chomp, error.message.gsub(/:\d+\)/, ")")
      [QuickRacer] JS Error: TypeError: cannot read property 'name' of null
          at lookup (tools.js:1)
          at run (tools.js:2)
    TEXT
    refute(error.backtrace.any? { |line| line.include?("tools.js") || line.include?("JavaScript") })

    error = assert_raises(QuickRacer::ParseError) { s.eval("1 +", filename: "broken.js") }
    assert_match(/\A\[QuickRacer\] JS Error: SyntaxError: .+ \(broken\.js:1:\d+\)\z/, error.message)
    error =
      assert_raises(QuickRacer::RuntimeError) do
        s.eval("Promise.reject({ toString: () => 'odd' })")
      end
    assert_equal "[QuickRacer] JS Error: odd", error.message
  end

  def test_script_error_text_is_filtered
    s = sandbox
    error =
      assert_raises(QuickRacer::RuntimeError) do
        s.eval("throw new Error('a\\x1b[31mb\\u202ec\\u2028d\\re\\0f\\tg\\nh')")
      end
    assert_equal "[QuickRacer] JS Error: Error: a\uFFFD[31mb\uFFFDc\uFFFDd\uFFFDe\uFFFDf\uFFFDg h",
                 error.message.lines.first.chomp
    assert_js_error "Error: Grüße, 東京 👍🏽 — ok",
                    assert_raises(QuickRacer::RuntimeError) {
                      s.eval("throw new Error('Grüße, 東京 👍🏽 — ok')")
                    }
    assert_equal "a\uFFFDb", s.send(:guest_text, "a\xFFb".b)
  end

  def test_runtime_errors_expose_the_script_error_and_stack
    s = sandbox
    s.eval(
      "function lookup(u) { return u.name }\nfunction run() { return lookup(null) }",
      filename: "tools.js",
    )
    error = assert_raises(QuickRacer::RuntimeError) { s.call("run") }
    assert_equal "TypeError: cannot read property 'name' of null", error.js_message
    assert_equal ["at lookup (tools.js:1)", "at run (tools.js:2)"],
                 error.js_stack.map { |frame| frame.gsub(/:\d+\)/, ")") }
    assert_equal "TypeError: cannot read property 'name' of null", error.unsafe_js_message
    assert_match(/\A\s*at lookup \(tools\.js:1.*\n\s*at run \(tools\.js:2/m, error.unsafe_js_stack)
    assert_equal "[QuickRacer] JS Error: #{error.js_message}\n    #{error.js_stack.join("\n    ")}",
                 error.message
  end

  def test_parse_errors_expose_the_error_with_its_location
    s = sandbox
    error = assert_raises(QuickRacer::ParseError) { s.eval("1 +", filename: "broken.js") }
    assert_match(/\ASyntaxError: .+ \(broken\.js:1:\d+\)\z/, error.js_message)
    assert_equal [], error.js_stack
    assert_equal "[QuickRacer] JS Error: #{error.js_message}", error.message
    refute_includes error.unsafe_js_message, "broken.js"
    assert_includes error.unsafe_js_stack, "broken.js:1"
  end

  def test_rejected_non_errors_have_no_stack
    s = sandbox
    error = assert_raises(QuickRacer::RuntimeError) { s.eval("Promise.reject(42)") }
    assert_equal "42", error.js_message
    assert_equal [], error.js_stack
    assert_equal "42", error.unsafe_js_message
    assert_equal "", error.unsafe_js_stack
  end

  def test_unsafe_script_error_keeps_the_raw_text
    s = sandbox
    error =
      assert_raises(QuickRacer::RuntimeError) do
        s.eval("throw new Error('a\\x1b[31mb\\u202ec\\nd')")
      end
    assert_equal "Error: a\uFFFD[31mb\uFFFDc d", error.js_message
    assert_equal "Error: a\e[31mb\u202ec\nd", error.unsafe_js_message
    assert_equal Encoding::UTF_8, error.unsafe_js_message.encoding
  end

  def test_script_stacks_over_the_cap
    s = sandbox
    error = assert_raises(QuickRacer::RuntimeError) { s.eval(<<~JS) }
          const e = new Error("m");
          e.stack = Array.from({ length: 60 }, (_, i) => `    at f${i} (` + "x".repeat(i ? 1 : 300) + ")").join("\\n");
          throw e
        JS
    assert_equal 50, error.js_stack.size
    assert_equal "at f0 (#{"x" * 192}…", error.js_stack.first
    assert_equal "at f49 (x)", error.js_stack.last
    assert_equal 60, error.unsafe_js_stack.lines.size
    assert_includes error.unsafe_js_stack, "at f0 (#{"x" * 300})"

    error = assert_raises(QuickRacer::RuntimeError) { s.eval("throw new Error('é'.repeat(5000))") }
    assert_equal "[QuickRacer] JS Error: #{error.js_message}", error.message
    assert_equal "Error: #{"é" * 5000}", error.unsafe_js_message
  end

  def test_errors_built_without_a_script
    [
      QuickRacer::RuntimeError.new("x"),
      QuickRacer::ParseError.new,
      QuickRacer::RuntimeError.exception("y"),
    ].each do |error|
      assert_nil error.js_message
      assert_equal [], error.js_stack
      assert_nil error.unsafe_js_message
      assert_nil error.unsafe_js_stack
    end
    assert_equal "x", QuickRacer::RuntimeError.new("x").message
    assert_equal "QuickRacer::ParseError", QuickRacer::ParseError.new.message
  end

  def test_a_function_name_cannot_forge_lines
    s = sandbox
    s.eval(<<~JS)
      const f = function () { throw new Error("x") };
      Object.defineProperty(f, "name", { value: "f\\n/app/lib/app.rb:12:in 'run'\\r\\n\\u2028x" });
    JS
    error = assert_raises(QuickRacer::RuntimeError) { s.eval("f()") }
    lines = error.message.lines(chomp: true)
    assert_equal 3, lines.size
    assert(lines.drop(1).all? { |line| line.start_with?("    at ") })
    assert_match(%r{\A    at f /app/lib/app\.rb:12:in 'run'\uFFFD \uFFFDx \(<eval>:1}, lines[1])
  end

  def test_script_error_messages_are_capped
    s = sandbox
    error = assert_raises(QuickRacer::RuntimeError) { s.eval(<<~JS) }
          const e = new Error("m");
          e.stack = Array.from({ length: 60 }, (_, i) => `    at f${i} (` + "x".repeat(i ? 1 : 300) + ")").join("\\n");
          throw e
        JS
    lines = error.message.lines(chomp: true)
    assert_equal 52, lines.size
    assert_equal "    at f0 (#{"x" * 192}…", lines[1]
    assert_equal "    at f49 (x)", lines[50]
    assert_equal "    … 10 more frames", lines[51]

    error = assert_raises(QuickRacer::RuntimeError) { s.eval("throw new Error('é'.repeat(5000))") }
    assert_operator error.message.bytesize, :<=, 4096
    assert error.message.valid_encoding?
    assert error.message.end_with?("é…")
  end

  def test_quick_racer_messages_have_no_prefix
    s = sandbox(fuel: 1_000_000)
    error = assert_raises(QuickRacer::ScriptTerminatedError) { s.eval("while (true) {}") }
    assert_equal "all fuel consumed by JavaScript", error.message
    error = assert_raises(QuickRacer::ContextDisposedError) { s.eval("1") }
    assert_equal "context has been disposed", error.message
    s = sandbox
    s.attach("again", -> { s.eval("1") })
    error = assert_raises(QuickRacer::Error) { s.eval("again()") }
    assert_equal "re-entrant context call from an attached function", error.message
  end

  def test_deep_native_recursion_in_a_fiber_raises
    deep = "JSON.parse('['.repeat(200000) + ']'.repeat(200000))"
    error = Fiber.new { assert_raises(QuickRacer::RuntimeError) { sandbox.eval(deep) } }.resume
    assert_match(/Maximum call stack size exceeded/, error.message)
  end

  def test_dispose
    s = sandbox
    s.dispose
    s.dispose
    assert s.disposed?
    assert_raises(QuickRacer::ContextDisposedError) { s.eval("1") }
    assert_raises(QuickRacer::ContextDisposedError) { s.call("Math.max", 1) }
    assert_raises(QuickRacer::ContextDisposedError) { s.attach("f", -> {}) }

    inner = sandbox
    inner.attach(
      "quit",
      -> do
        inner.dispose
        1
      end,
    )
    assert_raises(QuickRacer::ScriptTerminatedError) { inner.eval("quit(); while (true) {}") }
    assert_raises(QuickRacer::ContextDisposedError) { inner.eval("1") }
  end

  def test_numbers_cross_as_json_numbers
    s = sandbox
    s.eval("function kind(x) { return typeof x }")
    assert_equal %w[number number number], [2**53 - 1, 2**64, 2**100].map { |n| s.call("kind", n) }
    s.eval("function same(x) { return x }")
    assert_equal [2**53, 18_446_744_073_709_552_000, 1.0e30],
                 [2**53, 2**64, 10**30].map { |n| s.call("same", n) }
    error = assert_raises(QuickRacer::RuntimeError) { s.eval("1n") }
    assert_match(/\A\[QuickRacer\] JS Error: TypeError: .*BigInt/, error.message)
    s.attach("take", ->(x) { x })
    assert_equal true,
                 s.eval(
                   "(() => { try { take(1n) } catch (e) { return e instanceof TypeError } })()",
                 )
  end

  def test_dates_cross_as_iso_strings
    s = sandbox
    s.eval("function iso(d) { return new Date(d).toISOString() }")
    assert_equal "2020-01-02T03:04:05.000Z", s.call("iso", "2020-01-02T03:04:05Z")
    assert_equal "1970-01-01T00:00:00.001Z", s.eval("new Date(1)")
    assert_nil s.eval("new Date(NaN)")
  end

  def test_reentrant_calls_from_callables_are_rejected
    s = sandbox
    s.attach("again", -> { s.eval("1") })
    assert_equal "host function failed", s.eval("try { again() } catch (e) { e.message }")
    error = assert_raises(QuickRacer::Error) { s.eval("again()") }
    assert_match(/re-entrant/, error.message)
  end

  def test_clock_and_random_come_from_wasi
    s = sandbox
    now = (Time.now.to_f * 1000).to_i
    assert_in_delta now, s.eval("Date.now()"), 5_000
    assert_equal Time.now.utc.year, s.eval("new Date().getFullYear()")
    assert_operator s.eval("performance.now()"), :>=, 0
    first = s.eval("[Math.random(), Math.random()]")
    assert_equal 2, first.uniq.size
    refute_equal first, sandbox.eval("[Math.random(), Math.random()]")
  end

  def test_no_host_access
    s = sandbox
    %w[
      console
      process
      require
      module
      exports
      Buffer
      Deno
      Bun
      std
      os
      WebAssembly
      fetch
      setTimeout
    ].each do |name|
      assert_equal "undefined", s.eval("typeof #{name}"), "#{name} should be unavailable"
    end
    s.attach("console.log", ->(*args) { args })
    assert_equal ["hi", 1], s.eval("console.log('hi', 1)")
  end

  def test_sandboxes_are_isolated
    first = sandbox
    second = sandbox
    first.eval("var shared = 1")
    assert_equal "undefined", second.eval("typeof shared")
    first.dispose
    assert_equal 2, second.eval("1 + 1")
  end

  def test_concurrent_sandboxes_in_threads
    threads =
      6.times.map do |index|
        Thread.new do
          s = QuickRacer::Context.new
          s.attach("host.twice", ->(x) { x * 2 }, max_calls: nil)
          s.eval(
            "function work(n) { let t = 0; for (let i = 0; i < n; i++) t += host.twice(i) % 7; return t }",
          )
          results = 20.times.map { |i| s.call("work", 50 + i + index) }
          s.dispose
          results
        end
      end
    expected = ->(index) { 20.times.map { |i| (0...(50 + i + index)).sum { |x| (x * 2) % 7 } } }
    threads.each_with_index { |thread, index| assert_equal expected.(index), thread.value }
  end

  def test_guest_code_runs_without_the_global_vm_lock
    known_issue("wasmtime-rb's component functions hold the GVL") do
      s = sandbox(fuel: nil)
      s.eval(
        "function busy(ms) { const end = Date.now() + ms; while (Date.now() < end) {} return ms }",
      )
      ticks = 0
      counter =
        Thread.new do
          loop do
            ticks += 1
            sleep 0.01
          end
        end
      begin
        assert_equal 300, s.call("busy", 300)
      ensure
        counter.kill
      end
      assert_operator ticks, :>, 10
    end
  end

  def test_objects_follow_json_stringify
    s = sandbox
    s.eval(
      "function kinds(...args) { return args.map((x) => x === null ? 'null' : Array.isArray(x) ? 'array' : typeof x) }",
    )
    assert_equal %w[null number number string string array object],
                 s.call("kinds", nil, 1, 1.5, "s", :sym, [], {})

    s.eval("class Point { constructor() { this.x = 1 } get y() { return 2 } }")
    assert_equal [{ "x" => 1 }, {}, {}, {}, { "0" => 1, "1" => 2 }, [1, nil, 3]],
                 s.eval(
                   "[new Point(), new Map([[1, 2]]), new Set([1]), { [Symbol('k')]: 1, s: Symbol('v') }, new Uint8Array([1, 2]), [1, , 3]]",
                 )
    assert_equal "custom", s.eval("({ toJSON() { return 'custom' } })")
    error = assert_raises(QuickRacer::RuntimeError) { s.eval("const o = {}; o.self = o; o") }
    assert_match(/\A\[QuickRacer\] JS Error: TypeError: circular/, error.message)
  end

  def test_nesting_follows_the_json_gem_default
    s = sandbox
    deep = "(() => { let v = 1; for (let i = 0; i < %d; i++) v = [v]; return v })()"
    assert_equal [1], s.eval(format(deep, 100)).flatten
    error = assert_raises(QuickRacer::RuntimeError) { s.eval(format(deep, 101)) }
    assert_match(/\ARangeError: result nesting of 101 is too deep/, error.message)
    s.attach("take", ->(v) { v })
    assert_match(/too deep/, s.eval("try { take(#{format(deep, 100)}) } catch (e) { e.message }"))
    assert_raises(QuickRacer::ScriptError) { s.eval("take(#{format(deep, 100)})") }
    assert_equal 2, s.eval("1 + 1")

    s.eval("function depth(v) { let d = 0; while (Array.isArray(v)) { v = v[0]; d++ } return d }")
    nested = 99.times.reduce(1) { |v, _| [v] }
    assert_equal 99, s.call("depth", nested)
    assert_raises(JSON::NestingError) { s.call("depth", [nested]) }
    cycle = []
    cycle << cycle
    assert_raises(JSON::NestingError) { s.call("depth", cycle) }
  end

  def test_object_keys_never_touch_prototypes
    s = sandbox
    s.attach("give", -> { { "__proto__" => { "polluted" => true } } })
    assert_equal [["__proto__"], nil, true],
                 s.eval(
                   "const r = give(); [Object.keys(r), ({}).polluted, Object.getPrototypeOf(r) === Object.prototype]",
                 )
  end

  def test_hostile_guest_output_disposes_the_context
    ["{", "[1] 2", "[NaN]", "\"\\ud800\"", "{\"a\\udc00\": 1}"].each do |bytes|
      s = sandbox
      assert_raises(QuickRacer::InternalError, bytes.inspect) { s.send(:decode, bytes) }
      assert_predicate s, :disposed?
    end
    s = sandbox
    assert_equal "\\ud800", s.send(:decode, "\"\\\\ud800\"")
    assert_raises(QuickRacer::RuntimeError) { s.send(:decode, "[" * 200 + "]" * 200) }
  end

  def test_large_strings_from_attached_functions
    s = sandbox
    size = 5 * 1024 * 1024
    s.attach("text", -> { "x" * size })
    assert_equal size, s.eval("text().length")
    s.eval("function len(text) { return text.length }")
    assert_equal size, s.call("len", "y" * size)
    assert_operator s.heap_stats[:wasm][:size], :<=, 32 * 1024 * 1024
  end

  def test_heap_stats
    s = sandbox(max_memory: 8 * 1024 * 1024)
    stats = s.heap_stats
    assert_equal %i[wasm quickjs], stats.keys
    assert_equal %i[size limit], stats[:wasm].keys
    assert_equal %i[allocated allocations objects strings string_bytes atoms], stats[:quickjs].keys
    stats.each_value { |group| group.each { |key, value| assert_kind_of Integer, value, key } }
    assert_equal 8 * 1024 * 1024, stats[:wasm][:limit]
    assert_operator stats[:wasm][:size], :>, stats[:quickjs][:allocated]

    s.eval("globalThis.big = 'x'.repeat(4 * 1024 * 1024); undefined")
    grown = s.heap_stats
    assert_operator grown[:quickjs][:allocated], :>, stats[:quickjs][:allocated] + 4 * 1024 * 1024
    assert_operator grown[:quickjs][:string_bytes], :>, 4 * 1024 * 1024
    assert_operator grown[:wasm][:size], :>, stats[:wasm][:size]

    s.eval("big = null")
    freed = s.heap_stats
    assert_operator freed[:quickjs][:allocated], :<, 1024 * 1024
    assert_equal grown[:wasm][:size], freed[:wasm][:size]
    assert_operator freed[:wasm][:size], :<=, 8 * 1024 * 1024
    s.dispose
    assert_raises(QuickRacer::ContextDisposedError) { s.heap_stats }
  end

  def test_a_guest_with_another_interface_is_refused
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "empty.wat"), "(component)")
      File.write(
        File.join(dir, "fs.wat"),
        '(component (import "wasi:filesystem/preopens@0.2.0" (instance (export "get-directories" (func)))))',
      )
      script = <<~'RUBY'
        require "quick_racer"
        QuickRacer::Context.send(:remove_const, :WASM_PATH)
        QuickRacer::Context.const_set(:WASM_PATH, ARGV.fetch(0))
        begin
          QuickRacer::Context.new
        rescue QuickRacer::InternalError => error
          puts error.message
        end
      RUBY
      assert_match(
        %r{speaks another guest interface \(it does not export discourse:quick-racer/api@3.0.0\)},
        run_script(script, File.join(dir, "empty.wat")),
      )
      assert_match(
        %r{speaks another guest interface \(.*wasi:filesystem/preopens@0.2.0}m,
        run_script(script, File.join(dir, "fs.wat")),
      )
    end
  end

  def test_contexts_from_the_parent_are_disposed_in_a_forked_child
    script = <<~'RUBY'
      require "quick_racer"
      c = QuickRacer::Context.new
      pid = fork do
        error = begin
          c.eval("1")
        rescue QuickRacer::ContextDisposedError
          :raised
        end
        c.dispose
        exit!(c.disposed? && error == :raised ? 0 : 1)
      end
      Process.wait(pid)
      puts [$?.success?, c.disposed?, c.eval("1")].join(" ")
    RUBY
    assert_equal "true false 1", run_script(script)
  end
end
