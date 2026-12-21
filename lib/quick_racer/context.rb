# frozen_string_literal: true

require "json"
require "wasmtime"
require_relative "cache"

module QuickRacer
  # A JavaScript runtime with its own globals, memory and limits.
  class Context
    # The guest component.
    # @api private
    WASM_PATH = File.expand_path("guest.wasm", __dir__)
    # The default `max_memory`, 16 MiB.
    DEFAULT_MEMORY_BYTES = 16 * 1024 * 1024
    # The default `fuel`, 1 billion.
    DEFAULT_FUEL = 1_000_000_000
    # The default `max_calls` of {#attach}.
    DEFAULT_MAX_CALLS = 50
    # The largest `max_memory`, 4 GiB.
    MAX_MEMORY_BYTES = 4 * 1024 * 1024 * 1024
    # How many Ruby exceptions from attached functions a run keeps.
    # @api private
    MAX_HOST_ERRORS = 16
    # The fuel of a run without a `fuel` limit.
    # @api private
    UNLIMITED_FUEL = (1 << 63) - 1
    # The fuel of each host setup call.
    # @api private
    SETUP_FUEL = 1_000_000_000
    # The package version in guest/wit/guest.wit.
    # @api private
    HOST_INTERFACE = "discourse:quick-racer/host@3.0.0"
    # The package version in guest/wit/guest.wit.
    # @api private
    API_INTERFACE = "discourse:quick-racer/api@3.0.0"
    LONE_SURROGATE = /(?<!\\)(?:\\\\)*\\u[dD][89a-fA-F]/
    private_constant :LONE_SURROGATE
    JS_PREFIX = "[QuickRacer] JS Error: "
    MAX_JS_FRAMES = 50
    MAX_JS_FRAME_LENGTH = 200
    MAX_JS_MESSAGE_BYTES = 4096
    private_constant :JS_PREFIX, :MAX_JS_FRAMES, :MAX_JS_FRAME_LENGTH, :MAX_JS_MESSAGE_BYTES

    class MalformedError < StandardError
    end
    private_constant :MalformedError

    @state_mutex = Mutex.new

    class << self
      # The process's Wasmtime engine.
      # @api private
      def engine
        runtime[:engine]
      end

      # The process's compiled guest.
      # @api private
      def component
        runtime[:component]
      end

      # Where the process's compiled guest came from, loading it first if needed.
      #
      # @return [Symbol] `:loaded` from the cache directory, or `:compiled`
      def module_source
        runtime[:source]
      end

      # @api private
      # @see QuickRacer.ensure_precompiled!
      def ensure_precompiled!(dir = nil)
        @state_mutex.synchronize do
          next if defer_engine? && !dir
          if @state
            if dir && File.expand_path(dir) != @state[:dir]
              raise QuickRacer::Error,
                    "QuickRacer is already set up in this process; call ensure_precompiled! before creating the first context"
            end
            next :in_memory
          end
          next load_state(dir)[:source] unless defer_engine?
          @cache_dir = dir
          Cache.precompile(WASM_PATH, dir)
        end
      end

      private

      # On macOS, a child forked from a process that ever created an Engine can't run Wasm.
      def defer_engine?
        RUBY_PLATFORM.include?("darwin")
      end

      def runtime
        @state || @state_mutex.synchronize { load_state(@cache_dir) }
      end

      def load_state(dir)
        @state ||=
          begin
            unless File.file?(WASM_PATH)
              raise QuickRacer::Error, "sandboxed runtime unavailable: missing #{WASM_PATH}"
            end
            engine, component, source =
              (
                if dir
                  Cache.fetch(WASM_PATH, dir, fork_first: defer_engine?)
                else
                  Cache.compile_in_memory(WASM_PATH)
                end
              )
            {
              engine: engine,
              component: component,
              source: source,
              dir: dir && File.expand_path(dir),
            }
          end
      end
    end

    # @return [Integer] the memory limit in bytes
    attr_reader :max_memory

    # @return [Integer, nil] the fuel budget of each `eval` and `call`, or `nil` for no limit
    attr_reader :fuel

    # The fuel that the last `eval` or `call` to reach the script used, or the whole budget when it ran out.
    #
    # @return [Integer, nil] the fuel, or `nil` before the first `eval` or `call`
    attr_reader :fuel_consumed

    # Creates a context.
    #
    # @param max_memory [Integer] memory cap in bytes, from 1 to 4 GiB; default 16 MiB
    # @param fuel [Integer, nil] work budget of each `eval` and `call`, or `nil` for no limit; default 1 billion
    # @return [Context]
    # @raise [TypeError] when an option isn't an Integer
    # @raise [ArgumentError] when `max_memory` is `nil`, or an option is 0, negative or too large
    # @raise [OutOfMemoryError] when `max_memory` is too small for a fresh context
    # @raise [Error] when the guest can't be compiled or loaded
    def initialize(max_memory: DEFAULT_MEMORY_BYTES, fuel: DEFAULT_FUEL)
      @pid = Process.pid
      @max_memory = validate_memory(max_memory)
      @fuel = validate_fuel(fuel)
      @fuel_consumed = nil
      @mutex = Mutex.new
      @disposed = false
      @callbacks = []
      @callback_ids = {}
      @host_errors = {}
      @host_error_count = 0
      @module_names = Set.new
      @out_of_memory = false
      setup_instance
    end

    # Runs a script and returns its completion value.
    #
    # @param code [String] the JavaScript source
    # @param filename [String, nil] name for stack traces and relative imports; default `<eval>`
    # @return [Object] the value, converted through JSON
    # @raise [ArgumentError] when the code or filename isn't valid UTF-8, or the filename has a NUL byte
    # @raise [ParseError] when the script has a syntax error
    # @raise [RuntimeError] when the script throws, or its Promise rejects or never settles
    # @raise [StandardError] the uncaught exception of an attached function
    # @raise [ScriptTerminatedError] when the script runs out of fuel or is stopped
    # @raise [OutOfMemoryError] when the context needs more than `max_memory`
    # @raise [ContextDisposedError] when the context is disposed
    def eval(code, filename: nil)
      source = utf8_string(code, "source", allow_nul: true)
      file = utf8_string(filename || "<eval>", "filename", allow_nul: false)
      synchronize_usable { finish(run_guest(@eval, source, file, measure: true)) }
    end

    # Adds an ES module that scripts can `import()` by name.
    #
    # @param name [String] the module name; not empty, and not starting with `./` or `../`
    # @param source [String] the module's JavaScript source
    # @return [nil]
    # @raise [ArgumentError] when the name is already added, empty, or relative
    # @raise [ContextDisposedError] when the context is disposed
    def add_module(name, source)
      path = utf8_string(name, "module name", allow_nul: false)
      raise ArgumentError, "module name is empty" if path.empty?
      if path.start_with?("./", "../")
        raise ArgumentError, "module name #{path.inspect} starts with ./ or ../"
      end
      code = utf8_string(source, "source", allow_nul: true)
      synchronize_usable do
        raise ArgumentError, "module #{path.inspect} already added" if @module_names.include?(path)
        finish(run_guest(@add_module, path, code))
        @module_names << path
        nil
      end
    end

    # Calls a JavaScript function by dotted path and returns its result.
    #
    # @param name [String] the dotted path, such as `"tools.run"`
    # @param args [Array<Object>] the arguments; keyword arguments become one trailing Hash
    # @return [Object] the result, converted through JSON
    # @raise [JSON::GeneratorError, JSON::NestingError] when an argument can't cross
    # @raise [RuntimeError] when the function throws, or its Promise rejects or never settles
    # @raise [StandardError] the uncaught exception of an attached function
    # @raise [ScriptTerminatedError] when the function runs out of fuel or is stopped
    # @raise [OutOfMemoryError] when the context needs more than `max_memory`
    # @raise [ContextDisposedError] when the context is disposed
    def call(name, *args)
      path = utf8_string(name, "function name", allow_nul: false)
      message = JSON.generate(args, strict: true)
      synchronize_usable { finish(run_guest(@call, path, message, measure: true)) }
    end

    # Makes a Ruby callable available to JavaScript at a dotted path.
    # The script sees the message of a {ScriptError} it raises, and "host function failed" for any other `StandardError`.
    #
    # @param name [String] the dotted path, such as `"app.search"`
    # @param callable [#call, nil] the function; `nil` uses the block
    # @param max_calls [Integer, nil] calls allowed in each `eval` and `call`, or `nil` for no limit; one more throws an error in the script and the next terminates it; default 50
    # @yield the arguments from JavaScript, when no callable is given
    # @return [nil]
    # @raise [TypeError] when `max_calls` isn't an Integer
    # @raise [ArgumentError] when neither a callable nor a block is given, or `max_calls` is 0 or negative
    # @raise [ContextDisposedError] when the context is disposed
    def attach(name, callable = nil, max_calls: DEFAULT_MAX_CALLS, &block)
      callable ||= block
      raise ArgumentError, "attach needs a callable" unless callable.respond_to?(:call)
      path = utf8_string(name, "name", allow_nul: false)
      unless max_calls.nil?
        raise TypeError, "max_calls must be an Integer" unless Integer === max_calls
        raise ArgumentError, "invalid max_calls" unless max_calls.positive?
      end
      synchronize_usable do
        id = @callback_ids.fetch(path, @callbacks.size)
        finish(setup_invoke(@attach, path, id))
        @callback_ids[path] = id
        @callbacks[id] = [callable, path, max_calls]
        nil
      end
    end

    # Returns the context's memory usage.
    #
    # @return [Hash{Symbol => Hash{Symbol => Integer}}] `wasm` has the whole WebAssembly memory (`size`) and `max_memory` (`limit`); `quickjs` has the engine's counters: `allocated` bytes, `allocations`, `objects`, `strings`, `string_bytes` and `atoms`
    # @raise [ContextDisposedError] when the context is disposed
    def heap_stats
      synchronize_usable do
        raw = setup_invoke(@heap_stats)
        {
          wasm: {
            size: raw.fetch("total"),
            limit: @max_memory,
          },
          quickjs: {
            allocated: raw.fetch("malloc-size"),
            allocations: raw.fetch("malloc-count"),
            objects: raw.fetch("obj-count"),
            strings: raw.fetch("str-count"),
            string_bytes: raw.fetch("str-size"),
            atoms: raw.fetch("atom-count"),
          },
        }
      end
    end

    # Whether the context is disposed or belongs to another process.
    #
    # @return [Boolean]
    def disposed?
      @disposed || Process.pid != @pid
    end

    # Frees the context's memory now.
    #
    # @return [nil]
    def dispose
      return nil unless Process.pid == @pid
      if @mutex.owned?
        @disposed = true
        return nil
      end
      @mutex.synchronize { discard }
      nil
    end

    # @api private
    def initialize_copy(_other)
      raise TypeError, "cannot copy a context"
    end

    private

    def validate_memory(value)
      raise ArgumentError, "max_memory must be set" if value.nil?
      raise TypeError, "max_memory must be an Integer" unless Integer === value
      raise ArgumentError, "invalid max_memory" unless (1..MAX_MEMORY_BYTES).cover?(value)
      value
    end

    def validate_fuel(value)
      return nil if value.nil?
      raise TypeError, "fuel must be an Integer" unless Integer === value
      raise ArgumentError, "invalid fuel" unless (1..UNLIMITED_FUEL).cover?(value)
      value
    end

    def utf8_string(value, name, allow_nul:)
      value = value.to_s if Symbol === value
      raise TypeError, "#{name} must be a String" unless String === value
      text = utf8(value, name)
      raise ArgumentError, "#{name} contains a NUL byte" if !allow_nul && text.include?("\0")
      text
    end

    def setup_instance
      klass = self.class
      @store = Wasmtime::Store.new(klass.engine, limits: { memory_size: @max_memory })
      @store.set_fuel(SETUP_FUEL)
      instance = instantiate(klass.engine, klass.component)
      @eval, @call, @attach, @add_module, @heap_stats, init =
        %w[eval call attach add-module heap-stats init].map do |name|
          instance.get_func([API_INTERFACE, name]) || raise_interface_error
        end
      setup_invoke(init)
    rescue Exception
      discard
      raise
    end

    # A component host function gets no caller, so each context links its own.
    def instantiate(engine, component)
      linker = Wasmtime::Component::Linker.new(engine)
      linker.instance(HOST_INTERFACE) do |host|
        host.func_new("host-call") { |id, json| host_call(id, json) }
        host.func_new("clock-now") do |realtime|
          clock = realtime ? Process::CLOCK_REALTIME : Process::CLOCK_MONOTONIC
          Process.clock_gettime(clock, :nanosecond)
        end
        host.func_new("random-u64") { Random.bytes(8).unpack1("Q<") }
        host.func_new("out-of-memory") do
          @out_of_memory = true
          nil
        end
      end
      linker.instantiate(@store, component)
    rescue Wasmtime::Error => error
      raise_out_of_memory if out_of_memory?
      raise_interface_error(error.message)
    end

    # A failed `cabi_realloc` while the host copies a string in traps before the guest can report it.
    def out_of_memory?
      @out_of_memory || @store.linear_memory_limit_hit?
    end

    def raise_out_of_memory
      raise QuickRacer::OutOfMemoryError, "out of memory (max_memory #{@max_memory} bytes)"
    end

    def raise_interface_error(detail = "it does not export #{API_INTERFACE}")
      raise QuickRacer::InternalError,
            "#{self.class::WASM_PATH} speaks another guest interface (#{detail}); rebuild it with bin/build-guest"
    end

    def synchronize_usable
      unless Process.pid == @pid
        raise QuickRacer::ContextDisposedError, "create a new context after fork"
      end
      raise QuickRacer::Error, "re-entrant context call from an attached function" if @mutex.owned?
      @mutex.synchronize do
        if @disposed || @store.nil?
          raise QuickRacer::ContextDisposedError, "context has been disposed"
        end
        begin
          yield
        ensure
          discard if @disposed
        end
      end
    end

    def setup_invoke(func, *args)
      @store.set_fuel(SETUP_FUEL)
      invoke(func, *args)
    end

    def run_guest(func, *args, measure: false)
      @host_termination = nil
      @call_counts = Hash.new(0)
      budget = @fuel || UNLIMITED_FUEL
      @store.set_fuel(budget)
      invoke(func, *args, budget: measure ? budget : nil)
    end

    def invoke(func, *args, budget: nil)
      begin
        func.call(*args)
      ensure
        @fuel_consumed = budget - @store.get_fuel if budget
      end
    rescue Wasmtime::Error => error
      out_of_memory = out_of_memory?
      discard
      raise_out_of_memory if out_of_memory
      unless Wasmtime::Trap === error
        raise QuickRacer::InternalError, "sandbox error: #{error.message}"
      end
      case error.code
      when :out_of_fuel
        raise QuickRacer::ScriptTerminatedError, "all fuel consumed by JavaScript"
      when :stack_overflow
        raise QuickRacer::RuntimeError.new(
                "RangeError: Maximum call stack size exceeded; the context was disposed",
              )
      else
        raise QuickRacer::InternalError, "sandbox trap: #{error.message}"
      end
    rescue Exception
      discard
      raise
    end

    def finish(result)
      host_errors = @host_errors.dup
      @host_errors.clear
      @host_error_count = 0
      return decode(result.ok) if result.ok?
      failure = result.error
      case failure.name
      when "runtime"
        host_error = host_errors[failure.value["host-error"]]
        raise host_error if host_error
        raise_js_error(failure.value, parse: false)
      when "parse"
        raise_js_error(failure.value, parse: true)
      when "terminated"
        raise @host_termination ||
                QuickRacer::ScriptTerminatedError.new("JavaScript execution terminated")
      end
    end

    def raise_js_error(record, parse:)
      message = String.new(record["message"].to_s, encoding: Encoding::UTF_8)
      stack = String.new(record["stack"].to_s, encoding: Encoding::UTF_8)
      details = { unsafe_js_message: message, unsafe_js_stack: stack }
      frames = []
      if parse
        location = stack[/\bat (\S+:\d+(?::\d+)?)/, 1]
        message = "#{message} (#{location})" if location
      else
        frames =
          stack.split(/\n(?=\s*at )/).map { |frame| guest_text(frame).strip }.reject(&:empty?)
      end
      error = cap_bytes(guest_text(message), MAX_JS_MESSAGE_BYTES - JS_PREFIX.bytesize)
      js_stack = frames.first(MAX_JS_FRAMES).map { |frame| truncate(frame, MAX_JS_FRAME_LENGTH) }
      klass = parse ? QuickRacer::ParseError : QuickRacer::RuntimeError
      raise klass.new(
              js_message(error, js_stack, frames.size),
              js_message: error,
              js_stack:,
              **details,
            )
    end

    def js_message(error, frames, frame_count)
      lines = [JS_PREFIX + error, *frames.map { |frame| "    #{frame}" }]
      lines << "    … #{frame_count - frames.size} more frames" if frame_count > frames.size
      cap_bytes(lines.join("\n"), MAX_JS_MESSAGE_BYTES)
    end

    def cap_bytes(text, bytes)
      return text if text.bytesize <= bytes
      "#{text.byteslice(0, bytes - "…".bytesize).scrub("")}…"
    end

    # Keeps one line of letters, marks, numbers, punctuation, symbols and spaces, for logs.
    def guest_text(text)
      String
        .new(text, encoding: Encoding::UTF_8)
        .scrub
        .tr("\n", " ")
        .gsub(/[^\p{L}\p{M}\p{N}\p{P}\p{S}\p{Zs}]/, "\uFFFD")
    end

    def truncate(text, length)
      text.length > length ? "#{text[0, length - 1]}…" : text
    end

    def decode(text)
      return nil if text.nil? || text.empty?
      parse_json(text)
    rescue JSON::NestingError => error
      raise QuickRacer::RuntimeError, "RangeError: result #{error.message}"
    rescue MalformedError, JSON::ParserError => error
      raise_malformed(error.message)
    end

    # Wasmtime checks that guest strings are UTF-8; their JSON escapes must decode to UTF-8 too.
    def parse_json(text)
      raise MalformedError, "lone surrogate escape" if text.match?(LONE_SURROGATE)
      JSON.parse(text)
    end

    # Returns +string+ as UTF-8, reading binary and US-ASCII strings as UTF-8 bytes.
    def utf8(string, what)
      encoding = string.encoding
      text =
        if encoding == Encoding::UTF_8
          string
        elsif encoding == Encoding::BINARY || encoding == Encoding::US_ASCII
          string.dup.force_encoding(Encoding::UTF_8)
        else
          string.encode(Encoding::UTF_8)
        end
      return text if text.valid_encoding?
      raise ArgumentError, "invalid UTF-8 in #{what}"
    rescue EncodingError => error
      raise ArgumentError, "cannot convert #{what} to UTF-8: #{error.message}"
    end

    def raise_malformed(what)
      discard
      raise QuickRacer::InternalError,
            "sandbox sent malformed data (#{guest_text(what)}); the context was disposed"
    end

    def host_call(id, json)
      callable, name, max_calls =
        @callbacks.fetch(id) { raise ArgumentError, "unknown host function #{id}" }
      calls = @call_counts[id] += 1
      if max_calls && calls > max_calls
        message = "#{name} was called more than #{max_calls} times"
        raise QuickRacer::ScriptTerminatedError, message if calls > max_calls + 1
        raise QuickRacer::ScriptError, message
      end
      result = callable.call(*host_args(json))
      raise QuickRacer::ScriptTerminatedError, "context disposed during a host call" if @disposed
      Wasmtime::Component::Result.ok(JSON.generate(result, strict: true))
    rescue QuickRacer::ScriptTerminatedError => error
      @host_termination = error
      Wasmtime::Component::Result.error(Wasmtime::Component::Variant.new("terminate"))
    rescue StandardError => error
      remember_host_error(error)
      message = QuickRacer::ScriptError === error ? error.message.to_s : "host function failed"
      message = message.encode(Encoding::UTF_8, invalid: :replace, undef: :replace).scrub
      Wasmtime::Component::Result.error(Wasmtime::Component::Variant.new("error", message))
    end

    # The guest numbers its host errors per run the same way, and reports the uncaught one's number.
    def remember_host_error(error)
      @host_error_count += 1
      @host_errors[@host_error_count] = error
      @host_errors.shift if @host_errors.size > MAX_HOST_ERRORS
    end

    def host_args(json)
      args = parse_json(json)
      raise ArgumentError, "arguments must be an Array, got #{args.class}" unless Array === args
      args
    rescue JSON::NestingError => error
      raise QuickRacer::ScriptError, "arguments #{error.message}"
    rescue MalformedError, JSON::ParserError => error
      @disposed = true
      raise QuickRacer::ScriptTerminatedError,
            "sandbox sent malformed arguments (#{guest_text(error.message)}); the context was disposed"
    end

    def discard
      @disposed = true
      store = @store
      @store = @eval = @call = @attach = @add_module = @heap_stats = nil
      store&.close unless store&.closed?
    rescue StandardError
      nil
    end
  end
end
