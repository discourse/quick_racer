# frozen_string_literal: true

require "test_helper"
require "rbconfig"
require "tmpdir"
require "fileutils"
require "minitest/mock"

class CacheTest < Minitest::Test
  include ScriptHelper

  def setup
    @dir = Dir.mktmpdir
    @cache = File.join(@dir, "cache")
  end

  def teardown
    FileUtils.chmod_R("u+rwx", @dir) if @dir
    FileUtils.rm_rf(@dir) if @dir
  end

  def fetch(wasm = QuickRacer::Context::WASM_PATH, dir = @cache)
    QuickRacer::Cache.fetch(wasm, dir)
  end

  def cache_files(pattern = "*")
    Dir
      .glob(pattern, File::FNM_DOTMATCH, base: @cache)
      .reject { |name| %w[. ..].include?(name) }
      .sort
  end

  def test_compiles_in_a_child_then_loads
    script = <<~'RUBY'
      require "quick_racer"
      before = QuickRacer::Context.instance_variable_get(:@state).inspect
      source = QuickRacer.ensure_precompiled!(ARGV.fetch(0))
      deferred = QuickRacer::Context.send(:defer_engine?)
      puts [deferred, before, source, QuickRacer::Context.module_source, QuickRacer::Context.new.eval("6 * 7")].join(" ")
    RUBY
    deferred, *out = run_script(script, @cache).split
    # A deferred engine loads the file that its compile child wrote.
    assert_equal ["nil", "compiled", deferred == "true" ? "loaded" : "compiled", "42"], out
    assert_equal "#{deferred} nil loaded loaded 42", run_script(script, @cache)

    compiled, = cache_files("*.cwasm")
    assert_equal [compiled], cache_files
    assert_match(/\A\h{64}\.cwasm\z/, compiled)
    assert_equal 0o600, File.stat(File.join(@cache, compiled)).mode & 0o7777
  end

  def test_contexts_without_a_cache_compile_in_a_child_once
    script = <<~'RUBY'
      require "quick_racer"
      compiles = 0
      QuickRacer::Cache.singleton_class.prepend(Module.new { define_method(:compile_in_memory) { |*args| compiles += 1; super(*args) } })
      threads = 4.times.map { Thread.new { QuickRacer::Context.new.eval("6 * 7") } }
      values = threads.map(&:value) << QuickRacer::Context.new.eval("1")
      puts [QuickRacer::Context.module_source, values.inspect, compiles].join(" ")
    RUBY
    assert_equal "compiled [42, 42, 42, 42, 1] 1", run_script(script)
  end

  def test_ensure_precompiled_without_a_directory_loads_into_memory
    script = <<~'RUBY'
      require "quick_racer"
      compiles = 0
      QuickRacer::Cache.singleton_class.prepend(Module.new { define_method(:compile_in_memory) { |*args| compiles += 1; super(*args) } })
      sources = [QuickRacer.ensure_precompiled!.inspect, QuickRacer.ensure_precompiled!.inspect]
      loaded = !QuickRacer::Context.instance_variable_get(:@state).nil?
      puts [*sources, loaded, QuickRacer::Context.new.eval("6 * 7"), QuickRacer::Context.module_source, compiles].join(" ")
    RUBY
    # A deferred engine loads nothing until the first context.
    expected = defer_engine? ? "nil nil false" : ":compiled :in_memory true"
    assert_equal "#{expected} 42 compiled 1", run_script(script)
  end

  def test_compiling_in_memory_writes_no_files
    tmp = File.join(@dir, "tmp")
    Dir.mkdir(tmp)
    script = <<~'RUBY'
      require "quick_racer"
      Dir.singleton_class.prepend(Module.new { def mktmpdir(*) = raise("mktmpdir") })
      puts [QuickRacer::Context.new.eval("6 * 7"), QuickRacer::Context.module_source].join(" ")
    RUBY
    out =
      IO.popen(
        { "TMPDIR" => tmp },
        [RbConfig.ruby, "-I", File.expand_path("../lib", __dir__), "-e", script],
        &:read
      )
    assert_equal "42 compiled", out.strip
    assert_empty Dir.children(tmp)
  end

  def test_compiling_in_memory_raises_the_childs_message
    bad = File.join(@dir, "bad.wasm")
    File.binwrite(bad, "\0asm\x01\0\0\0\x7f".b)
    error = assert_raises(QuickRacer::Error) { QuickRacer::Cache.compile_in_memory(bad) }
    assert_match(/the guest compiler failed \(pid \d+ exit 1\): .*Wasmtime::Error/m, error.message)
  end

  def test_a_deferred_engine_without_a_directory_does_nothing
    script = <<~'RUBY'
      require "quick_racer"
      QuickRacer::Context.singleton_class.send(:define_method, :defer_engine?) { true }
      QuickRacer::Cache.singleton_class.prepend(Module.new { define_method(:precompile) { |*| raise "compiled" } })
      puts QuickRacer.ensure_precompiled!.inspect, QuickRacer::Context.instance_variable_get(:@state).inspect
    RUBY
    assert_equal "nil\nnil", run_script(script)
  end

  def test_compiles_and_loads_with_a_default_internal_encoding
    script = <<~'RUBY'
      Encoding.default_internal = Encoding::UTF_8
      require "quick_racer"
      puts [QuickRacer.ensure_precompiled!(ARGV.fetch(0)), QuickRacer::Context.new.eval("6 * 7")].join(" ")
    RUBY
    assert_equal "compiled 42", run_script(script, @cache)
    assert_equal "loaded 42", run_script(script, @cache)
  end

  def test_ensure_precompiled_with_a_directory_after_first_use_raises
    script = <<~'RUBY'
      require "quick_racer"
      QuickRacer::Context.new
      begin
        QuickRacer.ensure_precompiled!(ARGV.fetch(0))
      rescue QuickRacer::Error => e
        puts [e.message, Dir.exist?(ARGV.fetch(0))].join(" | ")
      end
    RUBY
    assert_equal "QuickRacer is already set up in this process; call ensure_precompiled! before creating the first context | false",
                 run_script(script, @cache)
  end

  def test_ensure_precompiled_with_a_directory_after_a_call_without_one_raises
    script = <<~'RUBY'
      require "quick_racer"
      QuickRacer.ensure_precompiled!
      begin
        puts QuickRacer.ensure_precompiled!(ARGV.fetch(0))
      rescue QuickRacer::Error
        puts "raised"
      end
    RUBY
    # A deferred engine loads nothing without a directory, so the directory is the first setup.
    assert_equal defer_engine? ? "compiled" : "raised", run_script(script, @cache)
  end

  def test_ensure_precompiled_with_the_same_directory_twice_is_in_memory
    script = <<~'RUBY'
      require "quick_racer"
      dir = ARGV.fetch(0)
      QuickRacer.ensure_precompiled!(dir)
      QuickRacer::Context.new
      puts [QuickRacer.ensure_precompiled!(File.join(dir, "..", File.basename(dir))), QuickRacer.ensure_precompiled!.inspect].join(" ")
    RUBY
    # A deferred engine does nothing without a directory.
    assert_equal "in_memory #{defer_engine? ? "nil" : ":in_memory"}", run_script(script, @cache)
  end

  def test_ensure_precompiled_with_another_directory_raises
    script = <<~'RUBY'
      require "quick_racer"
      QuickRacer.ensure_precompiled!(ARGV.fetch(0))
      begin
        puts QuickRacer.ensure_precompiled!(ARGV.fetch(1))
      rescue QuickRacer::Error
        puts "raised"
      end
    RUBY
    out = run_script(script, @cache, File.join(@dir, "other"))
    # A deferred engine loads nothing yet, so the second directory replaces the first.
    assert_equal defer_engine? ? "compiled" : "raised", out
  end

  def test_a_deferred_engine_is_created_only_on_first_use
    script = <<~'RUBY'
      require "quick_racer"
      QuickRacer::Context.singleton_class.send(:define_method, :defer_engine?) { true }
      source = QuickRacer.ensure_precompiled!(ARGV.fetch(0))
      state = QuickRacer::Context.instance_variable_get(:@state).inspect
      puts [source, state, QuickRacer::Context.new.eval("6 * 7"), QuickRacer::Context.module_source].join(" ")
    RUBY
    assert_equal "compiled nil 42 loaded", run_script(script, @cache)
    assert_equal "loaded nil 42 loaded", run_script(script, @cache)
  end

  def test_a_deferred_engine_compiles_a_missing_file_before_it_exists
    script = <<~'RUBY'
      require "quick_racer"
      QuickRacer::Context.singleton_class.send(:define_method, :defer_engine?) { true }
      engines = 0
      Wasmtime::Engine.singleton_class.prepend(Module.new { define_method(:new) { |**kw| engines += 1; super(**kw) } })
      QuickRacer::Cache.singleton_class.prepend(Module.new { define_method(:precompile) { |*args| raise "forked after an Engine" if engines > 0; super(*args) } })
      dir = ARGV.fetch(0)
      QuickRacer.ensure_precompiled!(dir)
      Dir.glob("*.cwasm", base: dir) { |name| File.delete(File.join(dir, name)) }
      puts [QuickRacer::Context.new.eval("6 * 7"), QuickRacer::Context.module_source].join(" ")
    RUBY
    assert_equal "42 compiled", run_script(script, @cache)
  end

  def test_cold_processes_compile_once
    start = Process.clock_gettime(Process::CLOCK_REALTIME) + 1.5
    script = <<~'RUBY'
      require "quick_racer"
      sleep [Float(ARGV.fetch(0)) - Process.clock_gettime(Process::CLOCK_REALTIME), 0].max
      puts [QuickRacer.ensure_precompiled!(ARGV.fetch(1)), QuickRacer::Context.new.eval("6 * 7")].join(" ")
    RUBY
    outputs = 8.times.map { Thread.new { run_script(script, start.to_s, @cache) } }.map(&:value)
    assert_equal ["compiled 42"] + ["loaded 42"] * 7, outputs.sort
    assert_equal 1, cache_files("*.cwasm").size
    assert_empty cache_files("*.tmp")
  end

  def test_forked_children_use_the_parents_module
    script = <<~'RUBY'
      require "quick_racer"
      QuickRacer.ensure_precompiled!(ARGV.fetch(0))
      QuickRacer::Cache.singleton_class.prepend(Module.new { def precompile(*) = super.tap { |s| raise("compiled again") if s == :compiled } })
      pids = 3.times.map do |i|
        fork do
          s = QuickRacer::Context.new(fuel: 100_000_000)
          ok = s.eval("#{i} + 1") == i + 1
          begin
            s.eval("while (true) {}")
          rescue QuickRacer::ScriptTerminatedError
            exit!(ok ? 0 : 1)
          end
          exit!(1)
        end
      end
      puts pids.map { |pid| Process.wait2(pid)[1].success? }.inspect
    RUBY
    assert_equal "[true, true, true]", run_script(script, @cache)
  end

  # The child runs Wasm on a new thread and traps, the two cases Mach ports break.
  def test_a_child_forked_after_an_engine_exists_runs_wasm
    script = <<~'RUBY'
      require "quick_racer"
      QuickRacer::Context.new.eval("1")
      pid =
        fork do
          # The expected Wasmtime panic on macOS would only clutter the test output.
          $stderr.reopen(File::NULL) if RUBY_PLATFORM.include?("darwin")
          ok = Thread.new { QuickRacer::Context.new.eval("6 * 7") }.value == 42
          oom =
            begin
              QuickRacer::Context.new(max_memory: 16 * 1024 * 1024).eval("const a = []; for (;;) a.push('x'.repeat(1 << 16))")
            rescue QuickRacer::OutOfMemoryError
              true
            end
          exit!(ok && oom == true ? 0 : 1)
        end
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 20
      until (status = Process.wait2(pid, Process::WNOHANG)&.last)
        break Process.kill(:KILL, pid) if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.05
      end
      puts status&.success? ? "ok" : "failed"
    RUBY
    known_issue(
      "on macOS, a child forked after an Engine exists can't run Wasm",
      only_if: RUBY_PLATFORM.include?("darwin"),
    ) { assert_equal "ok", run_script(script) }
  end

  def test_the_fingerprint_names_the_file
    assert_equal :compiled, fetch.last
    first = cache_files("*.cwasm")
    other = File.join(@dir, "other.wasm")
    File.binwrite(other, File.binread(QuickRacer::Context::WASM_PATH) + "\x00\x04\x03abc".b)
    assert_equal :loaded, fetch.last
    assert_equal :compiled, fetch(other).last
    refute_equal first, cache_files("*.cwasm")
    assert_equal :loaded, fetch(other).last
  end

  def test_a_compile_removes_other_files
    FileUtils.mkdir_p(@cache)
    %w[a.cwasm b.cwasm c.cwasm.ff.tmp notes.txt].each do |name|
      File.write(File.join(@cache, name), "x")
    end
    assert_equal :compiled, fetch.last
    assert_equal 1, cache_files("*.cwasm").size
    assert_equal ["notes.txt", *cache_files("*.cwasm")].sort, cache_files
  end

  def test_a_new_directory_is_private
    fetch
    assert_equal 0o700, File.stat(@cache).mode & 0o7777
  end

  def test_writable_directories_are_refused
    FileUtils.mkdir_p(@cache)
    [0o770, 0o707].each do |mode|
      File.chmod(mode, @cache)
      assert_match(
        /refusing .* or is group or world writable/,
        assert_raises(QuickRacer::Error) { fetch }.message,
      )
    end
    assert_empty cache_files
    File.chmod(0o755, @cache)
    assert_equal :compiled, fetch.last
  end

  def test_broken_files_are_refused
    fetch
    path = File.join(@cache, cache_files("*.cwasm")[0])
    good = File.binread(path)
    # The loaded module maps this file, so truncating it in place would crash this process.
    File.unlink(path)
    [good[0, good.bytesize / 2], good[0, 100], "garbage", ""].each do |bytes|
      File.open(path, "wb", 0o600) { |file| file.write(bytes) }
      assert_match(
        /cannot load .*delete it to compile again/,
        assert_raises(QuickRacer::Error) { fetch }.message,
      )
      File.unlink(path)
    end
    assert_equal :compiled, fetch.last
  end

  def test_compiler_failures_raise
    Process.stub(:fork, ->(*) { raise Errno::EAGAIN }) do
      error = assert_raises(QuickRacer::Error) { fetch }
      assert_match(/cannot run the guest compiler: Resource temporarily unavailable/, error.message)
    end
  end

  def test_compile_errors_carry_the_childs_message
    bad = File.join(@dir, "bad.wasm")
    File.binwrite(bad, "\0asm\x01\0\0\0\x7f".b)
    error = assert_raises(QuickRacer::Error) { fetch(bad) }
    assert_match(/the guest compiler failed \(pid \d+ exit 1\): .*Wasmtime::Error/m, error.message)
    assert_empty cache_files("*.cwasm")
    assert_empty cache_files("*.tmp")
  end

  def test_waiters_load_what_the_lock_holder_wrote
    fetch
    path = File.join(@cache, cache_files("*.cwasm")[0])
    bytes = File.binread(path)
    File.unlink(path)
    script = <<~'RUBY'
      require "quick_racer"
      puts [QuickRacer.ensure_precompiled!(ARGV.fetch(0)), QuickRacer::Context.new.eval("6 * 7")].join(" ")
    RUBY
    File.open(@cache) do |lock|
      lock.flock(File::LOCK_EX)
      waiter = Thread.new { run_script(script, @cache) }
      sleep 1
      assert waiter.alive?
      File.open(path, "wb", 0o600) { |file| file.write(bytes) }
      lock.flock(File::LOCK_UN)
      assert_equal "loaded 42", waiter.value
    end
  end
end
