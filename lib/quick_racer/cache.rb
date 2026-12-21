# frozen_string_literal: true

require "digest"
require "fileutils"
require "securerandom"
require "wasmtime"
require_relative "version"

module QuickRacer
  # Compiles the guest in a forked child, and caches the result in one file per fingerprint.
  # @api private
  module Cache
    # The guest runs on the caller's native stack, which Wasmtime doesn't check, so keep its share small.
    ENGINE_CONFIG = { consume_fuel: true, max_wasm_stack: 256 * 1024 }.freeze
    # The cache file format. Bump it when the layout changes.
    FORMAT = 2

    class << self
      # Returns [engine, component, source], where source is :loaded or :compiled.
      # With fork_first, the child runs before this process creates its Engine.
      def fetch(wasm_path, dir, fork_first: false)
        dir = dir.to_s
        prepare(dir)
        source = precompile(wasm_path, dir) if fork_first
        engine = engine(parallel_compilation: false)
        path = path(engine, wasm_path, dir)
        if !source && (mod = load(engine, path))
          return engine, mod, :loaded
        end
        source ||= precompile(wasm_path, dir)
        [
          engine,
          load(engine, path) ||
            raise(QuickRacer::Error, "the guest compiler did not write #{path}"),
          source,
        ]
      end

      # Returns [engine, component, :compiled], with the bytes from a forked child.
      def compile_in_memory(wasm_path)
        bytes =
          in_child do
            Wasmtime::Component::Component.from_file(
              engine(parallel_compilation: true),
              wasm_path,
            ).serialize
          end
        engine = engine(parallel_compilation: false)
        [engine, Wasmtime::Component::Component.deserialize(engine, bytes), :compiled]
      rescue Wasmtime::Error => error
        raise QuickRacer::Error, "cannot load the compiled guest: #{error.message}"
      end

      # Fills +dir+ in a forked child. Returns :loaded or :compiled.
      def precompile(wasm_path, dir)
        in_child { compile(wasm_path, dir.to_s) }.to_sym
      end

      private

      # Compiles in a forked child, so this process never holds the compiler's memory or starts its threads.
      def in_child
        reader, writer = IO.pipe
        [reader, writer].each(&:binmode)
        pid =
          Process.fork do
            reader.close
            writer.write(yield)
            exit!(0)
          rescue Exception => error
            writer.write("#{error.class}: #{error.message}")
            exit!(1)
          end
        writer.close
        output = reader.read
        status = Process.wait2(pid)[1]
        return output if status.success?
        raise QuickRacer::Error,
              "the guest compiler failed (#{status}): #{output.force_encoding(Encoding::UTF_8).scrub}"
      rescue SystemCallError, IOError => error
        raise QuickRacer::Error, "cannot run the guest compiler: #{error.message}"
      ensure
        reader&.close
        writer&.close
      end

      def engine(parallel_compilation:)
        Wasmtime::Engine.new(**ENGINE_CONFIG, parallel_compilation: parallel_compilation)
      end

      def path(engine, wasm_path, dir)
        inputs = [
          "quick_racer-cache-#{FORMAT}",
          QuickRacer::VERSION,
          Wasmtime::VERSION,
          engine.precompile_compatibility_key,
          ENGINE_CONFIG.sort.inspect,
          RUBY_PLATFORM,
          Digest::SHA256.file(wasm_path).hexdigest,
        ]
        File.join(dir, "#{Digest::SHA256.hexdigest(inputs.join("\0"))}.cwasm")
      end

      # Runs in the child. Returns "loaded" or "compiled".
      def compile(wasm_path, dir)
        engine = engine(parallel_compilation: true)
        path = path(engine, wasm_path, dir)
        prepare(dir)
        File.open(dir) do |lock|
          lock.flock(File::LOCK_EX)
          next "loaded" if File.exist?(path)
          write(path, Wasmtime::Component::Component.from_file(engine, wasm_path).serialize)
          FileUtils.rm_f(
            (Dir.glob(%w[*.cwasm *.tmp], base: dir) - [File.basename(path)]).map do |name|
              File.join(dir, name)
            end,
          )
          "compiled"
        end
      rescue SystemCallError => error
        raise QuickRacer::Error, "cannot use the cache directory #{dir}: #{error.message}"
      end

      # Files inside are trusted once the directory is ours and closed to others.
      def prepare(dir)
        FileUtils.mkdir_p(dir, mode: 0o700)
        stat = File.stat(dir)
        unless stat.owned? && (stat.mode & 0o022).zero?
          raise QuickRacer::Error,
                "refusing #{dir} because it is not owned by uid #{Process.euid} or is group or world writable"
        end
      rescue SystemCallError => error
        raise QuickRacer::Error, "cannot use the cache directory #{dir}: #{error.message}"
      end

      def write(path, bytes)
        temp = "#{path}.#{SecureRandom.hex(8)}.tmp"
        File.open(temp, "wbx", 0o600) do |file|
          file.write(bytes)
          file.fsync
        end
        File.rename(temp, path)
      ensure
        FileUtils.rm_f(temp)
      end

      # Returns nil when the file is missing.
      def load(engine, path)
        Wasmtime::Component::Component.deserialize(engine, File.binread(path))
      rescue Errno::ENOENT
        nil
      rescue Wasmtime::Error => error
        raise QuickRacer::Error, "cannot load #{path}, delete it to compile again: #{error.message}"
      end
    end
  end
end
