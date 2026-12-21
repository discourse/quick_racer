# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)
require "quick_racer"
require "minitest/autorun"

# Runs the suite against another guest that speaks the same interface.
if (wasm = ENV["QUICK_RACER_TEST_WASM"]) && !wasm.empty?
  QuickRacer::Context.send(:remove_const, :WASM_PATH)
  QuickRacer::Context.const_set(:WASM_PATH, File.expand_path(wasm))
end

module ScriptHelper
  # Takes the macOS paths on any platform, in this process and in every script.
  DEFER_ENGINE =
    (File.expand_path("defer_engine.rb", __dir__) if ENV["QUICK_RACER_TEST_DEFER_ENGINE"] == "1")
  require DEFER_ENGINE if DEFER_ENGINE

  private

  def run_script(script, *args)
    lib = File.expand_path("../lib", __dir__)
    hook = DEFER_ENGINE ? ["-r", DEFER_ENGINE] : []
    IO.popen([RbConfig.ruby, "-I", lib, *hook, "-e", script, *args], &:read).strip
  end

  def defer_engine? = QuickRacer::Context.send(:defer_engine?)
end

module KnownIssue
  private

  # Skips while the issue holds, and fails once the block passes so the marker gets removed.
  def known_issue(reason, only_if: true)
    return yield unless only_if
    begin
      yield
    rescue Minitest::Assertion, StandardError => e
      skip "known issue: #{reason} (#{e.class}: #{e.message.lines.first&.strip})"
    end
    flunk "known issue fixed: #{reason}. Remove its known_issue marker."
  end
end

Minitest::Test.include(KnownIssue)

module JsErrorAssertions
  private

  # Compares the first line of the message, after the prefix of script text.
  def assert_js_error(expected, error)
    assert_equal "[QuickRacer] JS Error: #{expected}", error.message.lines.first.chomp
  end
end

Minitest::Test.include(JsErrorAssertions)
