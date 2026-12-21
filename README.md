# QuickRacer

Execute untrusted JavaScript code from Ruby applications. Runs [QuickJS](https://github.com/quickjs-ng/quickjs) inside [Wasmtime](https://wasmtime.dev) via [wasmtime-rb](https://github.com/bytecodealliance/wasmtime-rb).

You can limit how much work and memory a script uses. See [Resource limits](#resource-limits).

JavaScript functions can be called from Ruby, and Ruby functions can be made available to JavaScript. All communication is serialised through JSON and passed across the Wasm bridge. No memory is shared between Ruby and the Wasm environment.

## Install

```ruby
gem "quick_racer"
```

## Example

```ruby
require "quick_racer"

context = QuickRacer::Context.new(
  fuel: 25_000_000_000,         # 25B per eval/call
  max_memory: 16 * 1024 * 1024, # 16 MiB
)

context.eval <<~JS
  function fib(n) {
    return n < 2 ? n : fib(n - 1) + fib(n - 2);
  }
JS

context.call("fib", 20) # => 6765
context.call("fib", 30) # => 832040

context.call("fib", 35) # raises QuickRacer::ScriptTerminatedError (out of fuel)
context.call("fib", 20) # raises QuickRacer::ContextDisposedError (a context is disposed once it exceeds a limit)

context.dispose # free memory without waiting for Ruby GC
```

See [API.md](API.md) for every method, option and error.

## Security

Wasmtime is the isolation boundary of QuickRacer. See [Wasmtime's security policy](https://docs.wasmtime.dev/security.html). Nothing is shared between contexts, and the only connections to the outside world are functions which you attach. Treat all inputs and outputs as hostile.

We aim to keep the QuickJS guest up to date, but this is not considered a security boundary for QuickRacer. Breaking out of QuickJS and running arbitrary code in the Wasm sandbox is considered a bug, not a security issue.

To report vulnerabilities in QuickRacer, please follow [the Discourse security policy](https://github.com/discourse/discourse/blob/main/docs/SECURITY.md).

## JavaScript features

Scripts get [QuickJS-NG's standard JavaScript](https://quickjs-ng.github.io/quickjs/es_features). They do **not** get its [standard library](https://quickjs-ng.github.io/quickjs/stdlib) (`console`, timers, `std`, `os`), `Intl`, `WebAssembly`, or Node/browser APIs.

## Calling Ruby from JavaScript

`attach` makes a Ruby block or callable available on JavaScript's `globalThis`. Arguments and results are passed in/out as JSON.

```ruby
context = QuickRacer::Context.new

context.attach("math.add") { |a, b| a + b }
context.eval("math.add(1, 2)") # => 3
```

Any `StandardError` from Ruby is thrown in JavaScript as `new Error("host function failed")`. Custom error messages can be thrown in JavaScript by raising `QuickRacer::ScriptError` (or a subclass). Ensure these custom messages do not reveal any sensitive information to the guest.

If the `Error` is not handled by JavaScript, the original Ruby error object will be re-raised in the host application.

```ruby
context.attach("findUser") { |id| raise QuickRacer::ScriptError, "no user #{id}" }
context.attach("loadUser") { |id| raise KeyError, "no user #{id}" }

context.eval("try { findUser(7) } catch (e) { e.message }") # => "no user 7"
context.eval("try { loadUser(7) } catch (e) { e.message }") # => "host function failed"
context.eval("loadUser(7)") # raises KeyError
```

A script can call each attached function 50 times in each `eval` or `call`. The first call over the limit throws an `Error` that the script can catch. The next call terminates the script with `QuickRacer::ScriptTerminatedError`. Pass `max_calls:` to change the limit, or `max_calls: nil` to remove it.

Work done in Ruby does not count toward the fuel or memory limits, so attached functions should still guard against expensive work. A Ruby callback can raise `QuickRacer::ScriptTerminatedError` to terminate the script at once.

```ruby
context.attach("search", max_calls: 5) { |query| "results for #{query}" }

context.eval <<~JS
  while (true) {
    try { search("cats") } catch { /* runs once, on the sixth call */ }
  }
JS
# raises QuickRacer::ScriptTerminatedError
```

An attached function cannot use `.eval` or `.call` on the same QuickRacer context. That will raise `QuickRacer::Error`.

## Calling JavaScript from Ruby

`Context#eval` will run JavaScript and return its completion value. Top-level `var`, `let`, `const` and `function` declarations will persist in the context.

`Context#call` takes a dotted path, which can start at a top-level `const` or `let`. `this` is the object that holds the function. Keyword arguments become one trailing object.

```ruby
context = QuickRacer::Context.new

context.eval(<<~JS)
  const greeter = {
    greet(name, { punctuation = "." } = {}) {
      return `Hello, ${name}${punctuation}`;
    },
  };
  async function total(prices) {
    return prices.reduce((sum, price) => sum + price, 0);
  }
JS

context.call("greeter.greet", "Ada") # => "Hello, Ada."
context.call("greeter.greet", "Ada", punctuation: "!") # => "Hello, Ada!"
context.call("total", [1.5, 2.5]) # => 4
```

When `eval` or `call` returns a Promise, QuickRacer will resolve it. A fulfilled Promise returns its value, and a rejected one will raise `QuickRacer::RuntimeError`.

A Promise which is never resolved will raise `QuickRacer::RuntimeError` with `TypeError: unresolved Promise`.

```ruby
context.eval("Promise.reject(new Error('nope'))") # raises QuickRacer::RuntimeError
context.eval("new Promise(() => {})") # raises QuickRacer::RuntimeError
```

## Passing values between Ruby and JavaScript

Values cross as JSON in both directions. Ruby uses `JSON.generate(value, strict: true)` and `JSON.parse`, and the script uses `JSON.stringify` and `JSON.parse`.

```ruby
context = QuickRacer::Context.new
context.eval("const echo = (value) => value")

context.call("echo", { name: "cats", tags: [1, 2.5, nil] }) # => {"name" => "cats", "tags" => [1, 2.5, nil]}
context.eval("({ when: new Date(0), missing: undefined, nan: NaN })") # => {"when" => "1970-01-01T00:00:00.000Z", "nan" => nil}
context.call("echo", Time.now) # raises JSON::GeneratorError
```

For data which cannot be natively represented in JSON, implement your own encoding/decoding. For example, raw bytes could be encoded as a Base64 string.

## ES modules

`Context#add_module` defines an ES module which can be imported by other modules and scripts.

```ruby
context = QuickRacer::Context.new

context.add_module("lib/math.js", "export const double = (n) => n * 2")
context.add_module("main.js", "import { double } from './lib/math.js'; export default double(21)")

context.eval("import('main.js').then((m) => m.default)") # => 42
context.eval("import('lib/nope.js')") # raises QuickRacer::RuntimeError
```

Calling `add_module` will not execute the module code in itself. The module must be imported via a regular `eval()` or `call()`.

Modules may be imported using relative specifiers like `./` and `../`. There is no automatic handling of file extensions or index.js. The set of modules must be defined upfront. There is no callback-based dynamic registration.

## Resource limits

Resource limits are enforced using Wasmtime's ['fuel'](https://docs.wasmtime.dev/examples-interrupting-wasm.html#deterministic-fuel) and memory controls. Running out of fuel or memory disposes the context. So do an `InternalError`, a native stack overflow, and any exception from an attached function that is not a `StandardError`, such as one raised by `Timeout.timeout`. Future calls on the context will raise `QuickRacer::ContextDisposedError`.

The defaults are deliberately low, and will need to be raised for heavier workloads.

```ruby
context = QuickRacer::Context.new(fuel: 100_000_000)
context.eval("while (true) {}") # raises QuickRacer::ScriptTerminatedError
context.disposed? # => true

context = QuickRacer::Context.new(max_memory: 32 * 1024 * 1024, fuel: 10_000_000_000)
context.eval("const a = []; while (true) a.push('x'.repeat(1000))") # raises QuickRacer::OutOfMemoryError
context.disposed? # => true
```

### Fuel

Fuel is a measure of work done, not time. Wasmtime counts the WebAssembly instructions the script runs, including those inside builtins such as `JSON.parse` and `Array.prototype.sort`. A given script will always consume the same amount of fuel, regardless of the host's CPU performance or load.

Fuel limits are reset for each `.eval` or `.call`. The limit can be disabled by setting `fuel: nil` on the context.

As an approximation, we found that 1 second of work on a modern CPU corresponds to 20 billion fuel units. You can check how much fuel was consumed in the last `eval`/`call` by checking `Context#fuel_consumed`:

```ruby
context = QuickRacer::Context.new
context.eval("let s = 0; for (let i = 0; i < 1e6; i++) s += i")
context.fuel_consumed # => about 770 million
```

The default is 1 billion fuel units, roughly 50 ms of work. To adjust, measure your own workload with `fuel_consumed` and set `fuel:` with a little headroom.

### Memory

`max_memory` is a cap on the context's WebAssembly memory. The default is 16 MiB and the maximum is 4 GiB. Expect around 1.3 MiB to be consumed by QuickJS and the QuickRacer scaffolding.

When transferring data between Ruby and JavaScript, expect Wasm to consume around 3-7x of the JSON string's size while decoding it.

Contexts will never shrink their allocated memory, even if it's no longer in use by QuickJS. It is best to use QuickRacer for short-lived operations rather than keeping a context around for a long time.

`Context#heap_stats` can be used to check memory usage. `wasm` has the size of the context's whole WebAssembly memory and its limit. `quickjs` contains QuickJS's own metrics: bytes allocated, allocation count, and more.

```ruby
context = QuickRacer::Context.new
context.eval('globalThis.big = "x".repeat(4_000_000); null')
context.heap_stats
# => {
#   wasm: { size: 5373952, limit: 16777216 },
#   quickjs: {
#     allocated: 4071716,
#     allocations: 1083,
#     objects: 188,
#     strings: 1,
#     string_bytes: 4000017,
#     atoms: 591
#   }
# }
```

## Errors

When a script throws an error, QuickRacer raises `QuickRacer::RuntimeError` with the JavaScript error and stack as its message. The message and stack are filtered to a safe set of characters, and are prefixed with `[QuickRacer] JS Error:`.

```ruby
context = QuickRacer::Context.new

begin
  context.eval("null.name")
rescue QuickRacer::RuntimeError => e
  e.message # => "[QuickRacer] JS Error: TypeError: cannot read property 'name' of null\n    at <eval> (<eval>:1:1)"
  e.js_message # => "TypeError: cannot read property 'name' of null"
  e.js_stack # => ["at <eval> (<eval>:1:1)"]
end

context.eval("1 +") # raises QuickRacer::ParseError
context.eval("6 * 7") # => 42
```

The context stays usable.

`js_message` and `js_stack` provide the error message and stack separately, with the same character filtering as `message`.

`unsafe_js_message` and `unsafe_js_stack` provide the raw errors and stack from the script, which can contain any bytes and be any length. Handle with care.

Rescue `QuickRacer::Error` to catch every QuickRacer error:

```
QuickRacer::Error
├── ScriptError
├── ContextDisposedError
└── EvalError
    ├── ParseError
    ├── RuntimeError
    ├── ScriptTerminatedError
    ├── OutOfMemoryError
    └── InternalError
```

## Precompilation

Before the first context is run, Wasmtime needs to compile the guest Wasm. That takes around 300 ms and 60 MiB of memory, and can be triggered manually by calling `QuickRacer.ensure_precompiled!`. This will load the result into memory, ready for use when booting contexts.

To avoid the need for precompiling every time, a cache directory can be configured. Beware that compiled machine code will be loaded and run from this directory, so ensure its permissions are appropriate.

```ruby
QuickRacer.ensure_precompiled!(Rails.root.join("tmp/quick_racer"))
```

## Forking

QuickRacer works in forking web servers on Linux. Running `ensure_precompiled!` before forking will ensure the compiled Wasm is loaded into memory, so it's ready for use in the forks.

Contexts should be (re)created after forking. Trying to use a context which was created in a parent process will raise `QuickRacer::ContextDisposedError`  in the child.

macOS support for forking is pending upstream in [wasmtime-rb#700](https://github.com/bytecodealliance/wasmtime-rb/pull/700). In the meantime, `ensure_precompiled!` with a cache directory on macOS will compile to disk, and then each forked child will load the compiled code into memory when the first context is created.

## Threads and fibers

Contexts can only run a single operation at a time. QuickRacer enforces this with an internal mutex, so you don't need to manage locking in your own app.

Currently, calls to `call`/`eval` will hold Ruby's GVL while they run. We hope to remove this in the near future, so that Ruby can continue to execute while waiting on JavaScript, and multiple contexts can run JavaScript concurrently.

Scripts may use up to 256 KiB of native stack. To avoid a deeply-nested script crashing the process, you must only run QuickRacer where at least 256 KiB of stack is available. This is mostly a concern in Ruby `Fiber`s, which have a limit of 512 KiB total stack. It may make sense to call QuickRacer contexts in a dedicated Thread/Fiber.

QuickJS will stop JavaScript recursion at about 240 levels, with a `RangeError` which can be caught by the script itself. If the 256 KiB Wasmtime limit is hit, QuickRacer raises `QuickRacer::RuntimeError` and disposes the context.

## Development

You need Docker to build the guest.

```sh
bundle install
bundle exec rake test lint
bundle exec rake docs   # writes API.md from the YARD comments in lib/
```

`lib/quick_racer/guest.wasm` is built from `guest/` and is not in git. `rake test` builds it in Docker when it is missing or out of date. [AGENTS.md](AGENTS.md) explains how the gem and the guest work.

To release, bump `VERSION` in `lib/quick_racer/version.rb`, add the version to `CHANGELOG.md` as the top heading, and merge to `main`. When CI passes and the version has no `v` tag yet, CI builds the gem with a fresh guest, publishes it to RubyGems and tags it.
