# API

<!-- Generated from the YARD comments in lib/ by `rake docs`. Edit those, not this file. -->

## QuickRacer::Context

A JavaScript runtime with its own globals, memory and limits.

### Constants

- `DEFAULT_MEMORY_BYTES`: The default `max_memory`, 16 MiB.
- `DEFAULT_FUEL`: The default `fuel`, 1 billion.
- `DEFAULT_MAX_CALLS`: The default `max_calls` of `attach`.
- `MAX_MEMORY_BYTES`: The largest `max_memory`, 4 GiB.

### Context.new(max_memory: DEFAULT_MEMORY_BYTES, fuel: DEFAULT_FUEL)

Creates a context.

Parameters:

- `max_memory` `Integer`: memory cap in bytes, from 1 to 4 GiB; default 16 MiB
- `fuel` `Integer, nil`: work budget of each `eval` and `call`, or `nil` for no limit; default 1 billion

Returns `Context`

Raises:

- `TypeError`: when an option isn't an Integer
- `ArgumentError`: when `max_memory` is `nil`, or an option is 0, negative or too large
- `OutOfMemoryError`: when `max_memory` is too small for a fresh context
- `Error`: when the guest can't be compiled or loaded

### Context.module_source

Where the process's compiled guest came from, loading it first if needed.

Returns `Symbol`: `:loaded` from the cache directory, or `:compiled`

### Context#eval(code, filename: nil)

Runs a script and returns its completion value.

Parameters:

- `code` `String`: the JavaScript source
- `filename` `String, nil`: name for stack traces and relative imports; default `<eval>`

Returns `Object`: the value, converted through JSON

Raises:

- `ArgumentError`: when the code or filename isn't valid UTF-8, or the filename has a NUL byte
- `ParseError`: when the script has a syntax error
- `RuntimeError`: when the script throws, or its Promise rejects or never settles
- `StandardError`: the uncaught exception of an attached function
- `ScriptTerminatedError`: when the script runs out of fuel or is stopped
- `OutOfMemoryError`: when the context needs more than `max_memory`
- `ContextDisposedError`: when the context is disposed

### Context#add_module(name, source)

Adds an ES module that scripts can `import()` by name.

Parameters:

- `name` `String`: the module name; not empty, and not starting with `./` or `../`
- `source` `String`: the module's JavaScript source

Returns `nil`

Raises:

- `ArgumentError`: when the name is already added, empty, or relative
- `ContextDisposedError`: when the context is disposed

### Context#call(name, *args)

Calls a JavaScript function by dotted path and returns its result.

Parameters:

- `name` `String`: the dotted path, such as `"tools.run"`
- `args` `Array<Object>`: the arguments; keyword arguments become one trailing Hash

Returns `Object`: the result, converted through JSON

Raises:

- `JSON::GeneratorError, JSON::NestingError`: when an argument can't cross
- `RuntimeError`: when the function throws, or its Promise rejects or never settles
- `StandardError`: the uncaught exception of an attached function
- `ScriptTerminatedError`: when the function runs out of fuel or is stopped
- `OutOfMemoryError`: when the context needs more than `max_memory`
- `ContextDisposedError`: when the context is disposed

### Context#attach(name, callable = nil, max_calls: DEFAULT_MAX_CALLS, &block)

Makes a Ruby callable available to JavaScript at a dotted path.
The script sees the message of a `ScriptError` it raises, and "host function failed" for any other `StandardError`.

Parameters:

- `name` `String`: the dotted path, such as `"app.search"`
- `callable` `#call, nil`: the function; `nil` uses the block
- `max_calls` `Integer, nil`: calls allowed in each `eval` and `call`, or `nil` for no limit; one more throws an error in the script and the next terminates it; default 50

Yields: the arguments from JavaScript, when no callable is given

Returns `nil`

Raises:

- `TypeError`: when `max_calls` isn't an Integer
- `ArgumentError`: when neither a callable nor a block is given, or `max_calls` is 0 or negative
- `ContextDisposedError`: when the context is disposed

### Context#heap_stats

Returns the context's memory usage.

Returns `Hash{Symbol => Hash{Symbol => Integer}}`: `wasm` has the whole WebAssembly memory (`size`) and `max_memory` (`limit`); `quickjs` has the engine's counters: `allocated` bytes, `allocations`, `objects`, `strings`, `string_bytes` and `atoms`

Raises:

- `ContextDisposedError`: when the context is disposed

### Context#disposed?

Whether the context is disposed or belongs to another process.

Returns `Boolean`

### Context#dispose

Frees the context's memory now.

Returns `nil`

### Context#max_memory

Returns `Integer`: the memory limit in bytes

### Context#fuel

Returns `Integer, nil`: the fuel budget of each `eval` and `call`, or `nil` for no limit

### Context#fuel_consumed

The fuel that the last `eval` or `call` to reach the script used, or the whole budget when it ran out.

Returns `Integer, nil`: the fuel, or `nil` before the first `eval` or `call`

## QuickRacer

Runs untrusted JavaScript from Ruby in QuickJS-NG, sandboxed by Wasmtime.

### Constants

- `VERSION`: The gem's version.
- `RQUICKJS_VERSION`: The version of rquickjs that the guest is built with.

### QuickRacer.ensure_precompiled!(dir = nil)

Compiles the guest in a child process and loads it, so later contexts and forked children don't compile again. With a cache directory, it loads the guest from there, or compiles it there first.
On macOS, forked children can't use a guest loaded before the fork until wasmtime-rb PR #700 lands, so there it does nothing without a directory, and with one it only fills the directory for each process to load on first use.

Parameters:

- `dir` `String, Pathname, nil`: the cache directory, or `nil` to keep the guest only in memory

Returns `Symbol, nil`: `:loaded`, `:compiled`, `:in_memory` when the guest is already loaded, or `nil` on macOS without a directory

Raises:

- `Error`: when the directory, the file or the compiler fails
- `Error`: when the guest is already loaded from somewhere other than `dir`

## Errors

- `QuickRacer::Error`: Base class of every QuickRacer error.
  - `QuickRacer::ScriptError`: Raise this from an attached function to show its message to the script.
  - `QuickRacer::ContextDisposedError`: Raised when you use a context that is disposed or belongs to another process.
  - `QuickRacer::EvalError`: Base class of the errors from running a script.
    - `QuickRacer::ParseError`: Raised when the script, or a module it imports, has a syntax error; the message is the script's text, filtered and prefixed with `[QuickRacer] JS Error:`, so it is safe to log.
    - `QuickRacer::ScriptTerminatedError`: Raised when the script runs out of fuel or an attached function stops it.
    - `QuickRacer::OutOfMemoryError`: Raised when the context needs more than `max_memory`.
    - `QuickRacer::InternalError`: Raised when the guest or Wasmtime fails in a way QuickRacer doesn't expect.
    - `QuickRacer::RuntimeError`: Raised when the script throws; the message is the script's error and stack, filtered and prefixed with `[QuickRacer] JS Error:`, so it is safe to log.

### QuickRacer::ParseError

#### ParseError#js_message

The script's error line, filtered and capped like the message, without the prefix; a `ParseError` ends it with the file and line. The line is whatever the script's error converts to, so the script controls all of it, error name included.

Returns `String, nil`: nil when the error didn't come from a script

#### ParseError#js_stack

The script's stack frames, filtered and capped like the message; a `ParseError` has none.

Returns `Array<String>`

#### ParseError#unsafe_js_message

The error line exactly as the script sent it, which may hold invalid UTF-8, control characters and any length, so never log or show it without care.

Returns `String, nil`: nil when the error didn't come from a script

#### ParseError#unsafe_js_stack

The stack exactly as the script sent it, in one String, which may hold invalid UTF-8, control characters and any length, so never log or show it without care.

Returns `String, nil`: nil when the error didn't come from a script

### QuickRacer::RuntimeError

#### RuntimeError#js_message

The script's error line, filtered and capped like the message, without the prefix; a `ParseError` ends it with the file and line. The line is whatever the script's error converts to, so the script controls all of it, error name included.

Returns `String, nil`: nil when the error didn't come from a script

#### RuntimeError#js_stack

The script's stack frames, filtered and capped like the message; a `ParseError` has none.

Returns `Array<String>`

#### RuntimeError#unsafe_js_message

The error line exactly as the script sent it, which may hold invalid UTF-8, control characters and any length, so never log or show it without care.

Returns `String, nil`: nil when the error didn't come from a script

#### RuntimeError#unsafe_js_stack

The stack exactly as the script sent it, in one String, which may hold invalid UTF-8, control characters and any length, so never log or show it without care.

Returns `String, nil`: nil when the error didn't come from a script
