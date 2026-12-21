# frozen_string_literal: true

require "test_helper"

class ModuleTest < Minitest::Test
  def setup
    @contexts = []
  end

  def teardown
    @contexts.each(&:dispose)
  end

  def context(**options)
    QuickRacer::Context.new(**options).tap { |c| @contexts << c }
  end

  def import(c, name, expression = "m.default")
    c.eval("import(#{name.to_json}).then((m) => #{expression})")
  end

  def test_dynamic_import_from_eval_and_call
    c = context
    assert_nil c.add_module("answer.js", "export default 42; export const half = 21;")
    assert_equal 42, import(c, "answer.js")
    c.eval("async function half() { return (await import('answer.js')).half }")
    assert_equal 21, c.call("half")
  end

  def test_relative_and_exact_specifiers
    c = context
    c.add_module(
      "lib/a/b.js",
      "export { x } from './c.js'; export { y } from '../d.js'; export { z } from 'z.js'",
    )
    c.add_module("lib/a/c.js", "export const x = 'c'")
    c.add_module("lib/d.js", "export const y = 'd'")
    c.add_module("z.js", "export const z = 'z'")
    assert_equal %w[c d z], import(c, "lib/a/b.js", "[m.x, m.y, m.z]")
  end

  def test_dot_segments_are_normalized
    c = context
    c.add_module("lib/a/b.js", "export { y } from './../x/./../d.js'")
    c.add_module("lib/d.js", "export const y = 'd'")
    assert_equal "d", import(c, "lib/a/b.js", "m.y")
  end

  def test_specifiers_are_not_guessed
    c = context
    c.add_module("lib/index.js", "export default 1")
    c.add_module("lib/a.js", "export default 2")
    %w[lib lib/a /lib/a.js lib/a.js?x].each do |name|
      error = assert_raises(QuickRacer::RuntimeError) { import(c, name) }
      assert_match(/cannot find module/, error.message)
    end
  end

  def test_relative_specifier_in_eval_resolves_against_its_filename
    c = context
    c.add_module("lib/a.js", "export default 'a'")
    c.add_module("a.js", "export default 'root'")
    assert_equal "a", c.eval("import('./a.js').then((m) => m.default)", filename: "lib/main.js")
    assert_equal "root", c.eval("import('./a.js').then((m) => m.default)")
  end

  def test_climbing_above_the_root_is_an_error
    c = context
    c.add_module("lib/a/b.js", "import '../../../x.js'")
    c.add_module("x.js", "export default 1")
    error = assert_raises(QuickRacer::RuntimeError) { import(c, "lib/a/b.js") }
    assert_js_error 'TypeError: cannot find module "../../../x.js" imported from "lib/a/b.js"',
                    error
    assert_raises(QuickRacer::RuntimeError) { c.eval("import('../x.js')") }
  end

  def test_unknown_module_names_the_importer
    c = context
    c.add_module("lib/a/b.js", "import './missing.js'")
    error = assert_raises(QuickRacer::RuntimeError) { import(c, "lib/a/b.js") }
    assert_js_error 'TypeError: cannot find module "lib/a/missing.js" imported from "lib/a/b.js"',
                    error
    error =
      assert_raises(QuickRacer::RuntimeError) { c.eval("import('nope.js')", filename: "main.js") }
    assert_js_error 'TypeError: cannot find module "nope.js" imported from "main.js"', error
  end

  def test_modules_reach_nothing_outside_the_map
    c = context
    %w[
      std
      os
      fs
      /etc/passwd
      file:///etc/passwd
      ../etc/passwd
      https://example.com/x.js
    ].each do |name|
      error = assert_raises(QuickRacer::RuntimeError) { c.eval("import(#{name.to_json})") }
      assert_match(/\A\[QuickRacer\] JS Error: TypeError: cannot find module/, error.message)
    end
    c.add_module("a.js", "export default 1")
    error =
      assert_raises(QuickRacer::RuntimeError) do
        c.eval("import('a.js', { with: { type: 'json' } })")
      end
    assert_js_error "TypeError: import attributes are not supported", error
  end

  def test_import_cycles
    c = context
    c.add_module(
      "a.js",
      "import { b } from './b.js'; export const a = 'a'; export const both = () => a + b",
    )
    c.add_module(
      "b.js",
      "import { a } from './a.js'; export const b = 'b'; export const seen = () => a",
    )
    assert_equal "ab", import(c, "a.js", "m.both()")
    assert_equal "a", import(c, "b.js", "m.seen()")
  end

  def test_top_level_await
    c = context
    c.add_module("slow.js", "export const value = await Promise.resolve(7)")
    c.add_module("uses.js", "import { value } from './slow.js'; export default value * 6")
    assert_equal 42, import(c, "uses.js")
  end

  def test_modules_evaluate_once_per_context
    c = context
    c.eval("var loads = 0")
    c.add_module("counted.js", "loads += 1; export default loads")
    assert_equal 1, import(c, "counted.js")
    assert_equal 1, import(c, "counted.js")
    assert_equal 1, c.eval("loads")
  end

  def test_module_that_throws_during_evaluation
    c = context
    c.add_module("bad.js", "throw new Error('boom')")
    2.times do
      error = assert_raises(QuickRacer::RuntimeError) { import(c, "bad.js") }
      assert_js_error "Error: boom", error
    end
    assert_equal 2, c.eval("1 + 1")
  end

  def test_syntax_error_in_a_module_raises_parse_error_on_import
    c = context
    c.add_module("lib/broken.js", "export default function () {\n")
    c.add_module("lib/entry.js", "import './broken.js'")
    %w[lib/broken.js lib/entry.js].each do |name|
      error = assert_raises(QuickRacer::ParseError) { import(c, name) }
      assert_match(
        %r{\A\[QuickRacer\] JS Error: SyntaxError: .+ \(lib/broken\.js:2:\d+\)\z},
        error.message,
      )
    end
    caught = c.eval("import('lib/broken.js').catch((e) => e.name)")
    assert_equal "SyntaxError", caught
    error = assert_raises(QuickRacer::RuntimeError) { c.eval("throw new SyntaxError('mine')") }
    refute_kind_of QuickRacer::ParseError, error
  end

  def test_duplicate_and_invalid_names
    c = context
    c.add_module("a.js", "export default 1")
    error = assert_raises(ArgumentError) { c.add_module("a.js", "export default 2") }
    assert_match(/already added/, error.message)
    assert_raises(ArgumentError) { c.add_module("", "") }
    assert_raises(ArgumentError) { c.add_module("./a.js", "") }
    assert_raises(ArgumentError) { c.add_module("../a.js", "") }
    assert_raises(ArgumentError) { c.add_module("a\0.js", "") }
    assert_raises(TypeError) { c.add_module("b.js", nil) }
    assert_equal 1, import(c, "a.js")
  end

  def test_import_that_runs_out_of_fuel_disposes_the_context
    c = context(fuel: 50_000_000)
    c.add_module("loop.js", "while (true) {}")
    c.add_module("entry.js", "import './loop.js'")
    assert_raises(QuickRacer::ScriptTerminatedError) { import(c, "entry.js") }
    assert_predicate c, :disposed?
    assert_raises(QuickRacer::ContextDisposedError) { c.add_module("x.js", "") }
  end

  def test_modules_share_globals_and_attached_functions
    c = context
    c.attach("host.double", ->(n) { n * 2 })
    c.add_module("a.js", "export default host.double(21)")
    assert_equal 42, import(c, "a.js")
  end
end
