# frozen_string_literal: true

require_relative "quick_racer/version"

# Runs untrusted JavaScript from Ruby in QuickJS-NG, sandboxed by Wasmtime.
module QuickRacer
  # Base class of every QuickRacer error.
  class Error < StandardError
  end

  # Raise this from an attached function to show its message to the script.
  class ScriptError < Error
  end

  # Raised when you use a context that is disposed or belongs to another process.
  class ContextDisposedError < Error
  end

  # Base class of the errors from running a script.
  class EvalError < Error
  end

  # The script's error and stack, on {ParseError} and {RuntimeError}.
  module JSErrorDetails
    # The script's error line, filtered and capped like the message, without the prefix; a {ParseError} ends it with the file and line. The line is whatever the script's error converts to, so the script controls all of it, error name included.
    # @return [String, nil] nil when the error didn't come from a script
    attr_reader :js_message

    # The script's stack frames, filtered and capped like the message; a {ParseError} has none.
    # @return [Array<String>]
    attr_reader :js_stack

    # The error line exactly as the script sent it, which may hold invalid UTF-8, control characters and any length, so never log or show it without care.
    # @return [String, nil] nil when the error didn't come from a script
    attr_reader :unsafe_js_message

    # The stack exactly as the script sent it, in one String, which may hold invalid UTF-8, control characters and any length, so never log or show it without care.
    # @return [String, nil] nil when the error didn't come from a script
    attr_reader :unsafe_js_stack

    # @api private
    def initialize(
      message = nil,
      js_message: nil,
      js_stack: [],
      unsafe_js_message: nil,
      unsafe_js_stack: nil
    )
      super(message)
      @js_message = js_message
      @js_stack = js_stack
      @unsafe_js_message = unsafe_js_message
      @unsafe_js_stack = unsafe_js_stack
    end
  end

  # Raised when the script, or a module it imports, has a syntax error; the message is the script's text, filtered and prefixed with `[QuickRacer] JS Error:`, so it is safe to log.
  class ParseError < EvalError
    include JSErrorDetails
  end

  # Raised when the script runs out of fuel or an attached function stops it.
  class ScriptTerminatedError < EvalError
  end

  # Raised when the context needs more than `max_memory`.
  class OutOfMemoryError < EvalError
  end

  # Raised when the guest or Wasmtime fails in a way QuickRacer doesn't expect.
  class InternalError < EvalError
  end

  # Raised when the script throws; the message is the script's error and stack, filtered and prefixed with `[QuickRacer] JS Error:`, so it is safe to log.
  class RuntimeError < EvalError
    include JSErrorDetails
  end

  # Compiles the guest in a child process and loads it, so later contexts and forked children don't compile again. With a cache directory, it loads the guest from there, or compiles it there first.
  # On macOS, forked children can't use a guest loaded before the fork until wasmtime-rb PR #700 lands, so there it does nothing without a directory, and with one it only fills the directory for each process to load on first use.
  #
  # @param dir [String, Pathname, nil] the cache directory, or `nil` to keep the guest only in memory
  # @return [Symbol, nil] `:loaded`, `:compiled`, `:in_memory` when the guest is already loaded, or `nil` on macOS without a directory
  # @raise [Error] when the directory, the file or the compiler fails
  # @raise [Error] when the guest is already loaded from somewhere other than `dir`
  def self.ensure_precompiled!(dir = nil)
    Context.ensure_precompiled!(dir)
  end
end

require_relative "quick_racer/context"
