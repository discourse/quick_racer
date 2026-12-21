# Working on QuickRacer

README.md is for users of the gem. This file is for people and coding agents who change it.

## Commands

Run Ruby in Docker:

```sh
docker run --rm --cpus=3 -v "$PWD:/app" -w /app ruby:3.4 bash -c "bundle install && bundle exec rake test"
```

- Run the suite on `ruby:3.3` too before a release, because the gemspec allows Ruby 3.3.
- `bundle exec rake lint` runs Syntax Tree and RuboCop.
- `bundle exec rake docs` writes API.md from the YARD comments in `lib/`, and `rake docs:check` fails in CI when API.md is out of date. Edit the comments, never API.md.
- Mark internals that must stay public in Ruby with `@api private`, and `bin/api-docs` leaves them out.
- `QUICK_RACER_TEST_WASM=/path/to/guest.wasm` runs the suite against another guest with the same interface.
- `QUICK_RACER_TEST_DEFER_ENGINE=1` runs the suite with the macOS setup path (`defer_engine?`) on any platform.

## Build the guest

```sh
rake guest                              # builds when guest/ changed
CPUS=3 bin/build-guest                  # always builds; PLATFORM=linux/arm64 picks another platform
```

- The build runs in Docker and writes `lib/quick_racer/guest.wasm`, which git ignores and the gem ships.
- Every input is pinned, so a linux/arm64 rebuild of the same source gives the same bytes. A linux/amd64 build differs slightly, and CI builds on ARM64.
- When you bump rquickjs, change `guest/Cargo.toml` and `RQUICKJS_VERSION` in `lib/quick_racer/version.rb` together.
- The guest imports only `discourse:quick-racer/host`. `guest/src/wasi_stubs.rs` keeps WASI calls out of the imports, and the host links nothing else.
- When `guest/wit/guest.wit` changes, bump its package version and `HOST_INTERFACE` and `API_INTERFACE` in `context.rb` together.

## Guest-host interface

- Both sides number the host errors of each run from 1 and keep the last 16. A `runtime` failure carries the number of the kept `Error` that the script threw, and the host re-raises that Ruby exception. Matching is by object identity, so a script can't forge it.
- A Ruby exception that escapes a host function traps the guest, so `host_call` returns every expected error as a `host-failure`.
- `MODULES` is a `BTreeMap` because a `HashMap`'s `RandomState` makes the guest import WASI's `random_get`.
- Modules compile on first import, not in `add-module`, so the order of `add_module` calls doesn't matter. Module sources count against `max_memory`.

## Memory

`max_memory` is the store's `memory_size` limit, and nothing else limits memory. Every failed allocation traps:

- `Heap` (QuickJS) and `RustHeap` (Rust, including `cabi_realloc`) in `guest/src/heap.rs` trap instead of returning NULL, so a script never sees a catchable out-of-memory error.
- Before they trap, they call the host's `out-of-memory` import. malloc refuses some huge requests without growing memory, so the import is the only sign of those.
- A `cabi_realloc` that fails while the host copies a string in traps before the import runs, so the host also checks `Store#linear_memory_limit_hit?`.

A fresh context takes about 1.3 MiB, including the 1 MiB shadow stack set in `guest/.cargo/config.toml`.
The shadow stack is in linear memory with no guard page. `STACK_SIZE` makes deep recursion a catchable `RangeError` before it overwrites data, and `max_wasm_stack` bounds the native stack.

## Fuel and threads

- Fuel is the only execution limit. Running out traps at an arbitrary instruction, so the host disposes the context.
- `SETUP_FUEL` covers instantiation, `init`, `attach` and `heap-stats`. `eval`, `call` and `add-module` get the context's budget.
- An attached function that raises `ScriptTerminatedError` stops the script with an uncatchable error, and the interrupt handler keeps firing until the guest discards the queued jobs. The context stays usable.
- Component functions in wasmtime-rb hold the GVL, so guest code blocks other Ruby threads.

## Compiled-guest cache

- No path compiles in the app process. A forked child compiles and ends with `exit!` so the app's `at_exit` hooks don't run. Without a cache directory, the child sends the compiled bytes back through a pipe and nothing touches the disk.
- The app engine uses `parallel_compilation: false` and the child uses `true`; both give the same compatibility key. Forking after a parallel compile can deadlock the children ([wasmtime-rb#174](https://github.com/bytecodealliance/wasmtime-rb/issues/174)).
- Bump `Cache::FORMAT` when the file layout changes.
- Trust model: the directory must be owned by the effective uid and not group or world writable, so the files in it get no checks of their own. Its parent must belong to the app user too, because whoever can write the parent can swap the directory after the check.
- The child compiles under an exclusive `flock` on the directory, writes to a temporary file, renames it into place, and deletes every other `.cwasm` and `.tmp` file.
- Load with `File.binread` and `Component.deserialize`. Never use `deserialize_file`: it maps the file, so any later write to that file crashes every process that loaded it with `SIGBUS`.
- On macOS (`defer_engine?`), Wasmtime refuses to run in a child forked from a process that created an Engine. So each process forks its compiler child (`fork_first`) before it creates its own Engine, and `ensure_precompiled!` there only fills the directory, or does nothing without one.

## Guest output is hostile

The guest runs untrusted JavaScript, so the host treats every byte it sends as an attack:

- A result or argument list can take about 50 times its JSON size in Ruby memory, from `[{},{},...]`, and the JSON can be as large as `max_memory`.
- `parse_json` rejects `\u` escapes of lone surrogates, so every decoded String is valid UTF-8. The guest replaces them with `�`, so it never sends one.
- `JSON.parse` runs with its defaults, including `max_nesting: 100`, so it never creates Symbols or other objects.
- Deeper nesting is something a script can do, so the context stays usable: a result raises `RuntimeError`, and host-call arguments throw an error in the script.
- Any other malformed data disposes the context: `InternalError` for a result, `ScriptTerminatedError` for host-call arguments.

## Conventions

- Default to no comments. Add one short line only when the code can't show a constraint the next editor could trip on.
- Commit messages: a short plain-prose paragraph of what and why, then bullets in normal sentences. Put identifiers in backticks. Don't hard-wrap lines. Don't add AI attribution trailers.
- Keep README.md about usage. Put implementation detail here.
