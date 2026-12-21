# frozen_string_literal: true

require "test_helper"

class GuestTest < Minitest::Test
  def setup
    @contexts = []
  end

  def teardown
    @contexts.each(&:dispose)
  end

  def context(**options)
    QuickRacer::Context.new(**options).tap { |c| @contexts << c }
  end

  def test_options_are_readable
    c = QuickRacer::Context.new(max_memory: 8 << 20, fuel: 10**9)
    assert_equal [8 << 20, 10**9], [c.max_memory, c.fuel]
    c.dispose
  end

  def test_call_prefers_lexical_bindings_and_reads_odd_global_names
    c = context
    c.eval(
      "var shadow = { f() { return 'global' } }; globalThis['odd-name'] = { f() { return this.tag }, tag: 'odd' }",
    )
    c.eval("const target = { f() { return 'lexical' } }")
    assert_equal "lexical", c.call("target.f")
    assert_equal "global", c.call("shadow.f")
    assert_equal "odd", c.call("odd-name.f")
    error = assert_raises(QuickRacer::RuntimeError) { c.call(".a") }
    assert_match(/SyntaxError: invalid name/, error.message)
    assert_raises(QuickRacer::RuntimeError) { c.call("this.f") }
  end

  def test_attach_under_a_const_binding
    c = context
    c.eval("const app = {}")
    c.attach("app.tools.add", ->(a, b) { a + b })
    assert_equal 5, c.eval("app.tools.add(2, 3)")
    assert_equal "function", c.eval("typeof app.tools.add")
  end

  def test_attached_functions_receive_json
    c = context
    received = nil
    c.attach(
      "record",
      ->(*args) do
        received = args
        nil
      end,
    )
    c.eval("record(undefined, 'x', new Date(0), new Uint8Array([0, 255]), () => 1)")
    assert_equal [nil, "x", "1970-01-01T00:00:00.000Z", { "0" => 0, "1" => 255 }, nil], received
    assert_nil c.eval("Symbol('s')")
    error =
      assert_raises(QuickRacer::RuntimeError) do
        c.eval("({ toJSON() { throw new Error('no json') } })")
      end
    assert_js_error "Error: no json", error
  end

  def test_getters_run_once_and_serialization_has_a_fuel_limit
    c = context(fuel: 100_000_000)
    assert_equal(
      { "a" => 1, "b" => 2 },
      c.eval("let n = 0; ({ get a() { return ++n }, get b() { return ++n } })"),
    )
    error =
      assert_raises(QuickRacer::RuntimeError) do
        c.eval("({ get a() { throw new RangeError('getter') } })")
      end
    assert_js_error "RangeError: getter", error
    assert_raises(QuickRacer::ScriptTerminatedError) { c.eval("({ get a() { while (true) {} } })") }
  end

  def test_error_messages_with_lone_surrogates
    c = context
    error =
      assert_raises(QuickRacer::RuntimeError) { c.eval("throw new Error('bad \\ud800 text')") }
    assert_js_error "Error: bad � text", error
  end

  def test_runaway_microtasks_run_out_of_fuel
    c = context(fuel: 100_000_000)
    error =
      assert_raises(QuickRacer::ScriptTerminatedError) do
        c.eval("(function loop() { Promise.resolve().then(loop) })()")
      end
    assert_match(/fuel/, error.message)
    assert c.disposed?
  end

  def test_host_requested_stop_discards_queued_jobs
    c = context
    c.attach("stop", -> { raise QuickRacer::ScriptTerminatedError })
    c.eval("var runs = 0")
    assert_raises(QuickRacer::ScriptTerminatedError) do
      c.eval("(function loop() { runs++; Promise.resolve().then(loop) })(); stop()")
    end
    runs = c.eval("runs")
    assert_equal runs, c.eval("Promise.resolve(); runs")
  end

  def test_buffer_larger_than_max_memory
    c = context(max_memory: 8 << 20)
    assert_raises(QuickRacer::OutOfMemoryError) do
      c.eval("new ArrayBuffer(64 * 1024 * 1024).byteLength")
    end
    assert_equal 1024, context(max_memory: 8 << 20).eval("new ArrayBuffer(1024).byteLength")
  end

  def test_default_max_memory_fits_a_12_mib_buffer
    assert_equal 12 << 20, context.eval("new ArrayBuffer(12 * 1024 * 1024).byteLength")
  end

  def test_heap_is_reclaimed_between_evals
    c = context
    20.times { assert_equal 4_000_000, c.eval("'x'.repeat(4000000).length") }
  end

  def test_many_contexts_in_sequence
    50.times do |i|
      c = QuickRacer::Context.new
      assert_equal i, c.eval("#{i}")
      c.dispose
    end
  end
end
