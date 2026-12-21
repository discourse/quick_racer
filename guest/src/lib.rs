//! QuickJS-NG guest for wasmtime, exporting the `guest` world in `wit/guest.wit`.

mod heap;
mod wasi_stubs;

wit_bindgen::generate!({ world: "guest", path: "wit" });

use discourse::quick_racer::host::{HostFailure, clock_now, host_call, random_u64};
use exports::discourse::quick_racer::api::{Failure, Guest, JsError, MemoryStats};

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, VecDeque};

use rquickjs::function::{Rest, This};
use rquickjs::loader::{ImportAttributes, Loader, Resolver};
use rquickjs::module::Declared;
use rquickjs::object::Property;
use rquickjs::promise::PromiseState;
use rquickjs::{Array, Context, Ctx, Exception, Function, Module, Object, Persistent, Runtime, Value, qjs};

const MAX_HOST_ERRORS: usize = 16;
// Wasmtime's 256 KiB native stack holds about twice what QuickJS counts here.
const STACK_SIZE: usize = 64 * 1024;

struct Engine {
    ctx: Context,
    _rt: Runtime,
}

thread_local! {
    static ENGINE: RefCell<Option<Engine>> = const { RefCell::new(None) };
    static STOPPED: Cell<bool> = const { Cell::new(false) };
    static HOST_ERRORS: RefCell<VecDeque<(u32, Persistent<Value<'static>>)>> = const { RefCell::new(VecDeque::new()) };
    static HOST_ERROR_COUNT: Cell<u32> = const { Cell::new(0) };
    static MODULES: RefCell<BTreeMap<String, String>> = const { RefCell::new(BTreeMap::new()) };
    static MODULE_SYNTAX_ERROR: RefCell<Option<Persistent<Value<'static>>>> = const { RefCell::new(None) };
}

type JsResult<T> = rquickjs::Result<T>;

type Outcome<T> = Result<T, Failure>;

fn raw(ctx: &Ctx) -> *mut qjs::JSContext {
    ctx.as_raw().as_ptr()
}

fn wrap<'js>(ctx: &Ctx<'js>, value: qjs::JSValue) -> JsResult<Value<'js>> {
    if unsafe { qjs::JS_IsException(value) } {
        return Err(rquickjs::Error::Exception);
    }
    Ok(unsafe { Value::from_raw(ctx.clone(), value) })
}

/// Throws an error that skips catch and finally, and makes every later interrupt poll fire.
pub(crate) fn throw_stop(ctx: &Ctx) -> rquickjs::Error {
    STOPPED.set(true);
    let _ = Exception::throw_internal(ctx, "interrupted");
    let error = ctx.catch();
    unsafe { qjs::JS_SetUncatchableError(raw(ctx), error.as_raw()) };
    ctx.throw(error)
}

/// QuickJS escapes a lone surrogate as `\udXXX`, which decodes to invalid UTF-8, so it becomes `\ufffd`.
fn replace_lone_surrogates(json: &mut [u8]) {
    let mut index = 0;
    while index + 1 < json.len() {
        if json[index] != b'\\' {
            index += 1;
            continue;
        }
        if let Some(escape) = json.get_mut(index + 1..index + 6) {
            if escape[0] == b'u' && escape[1] == b'd' && matches!(escape[2], b'8'..=b'9' | b'a'..=b'f') {
                escape[1..].copy_from_slice(b"fffd");
            }
        }
        index += 2;
    }
}

/// Runs JSON.stringify on `value`; undefined, functions and symbols give no bytes.
fn to_json<'js>(ctx: &Ctx<'js>, value: Value<'js>) -> JsResult<String> {
    let Some(json) = ctx.json_stringify(value)? else {
        return Ok(String::new());
    };
    let mut len = 0;
    let ptr = unsafe { qjs::JS_ToCStringLen(raw(ctx), &mut len, json.as_raw()) };
    if ptr.is_null() {
        return Err(rquickjs::Error::Exception);
    }
    let mut bytes = unsafe { std::slice::from_raw_parts(ptr.cast::<u8>(), len) }.to_vec();
    unsafe { qjs::JS_FreeCString(raw(ctx), ptr) };
    replace_lone_surrogates(&mut bytes);
    Ok(String::from_utf8(bytes).unwrap_or_else(|error| String::from_utf8_lossy(error.as_bytes()).into_owned()))
}

/// Parses JSON from the host; QuickJS's parser needs a NUL after the text.
fn from_json<'js>(ctx: &Ctx<'js>, json: String) -> JsResult<Value<'js>> {
    if json.is_empty() {
        return Ok(Value::new_undefined(ctx.clone()));
    }
    let mut bytes = json.into_bytes();
    bytes.push(0);
    let len = bytes.len() - 1;
    wrap(ctx, unsafe { qjs::JS_ParseJSON(raw(ctx), bytes.as_ptr().cast(), len as _, c"<host>".as_ptr()) })
}

/// `value` with lone surrogates as U+FFFD.
fn lossy_string(ctx: &Ctx, value: &rquickjs::String) -> String {
    let mut len = 0;
    let ptr = unsafe { qjs::JS_ToCStringLen(raw(ctx), &mut len, value.as_raw()) };
    if ptr.is_null() {
        let _ = ctx.catch();
        return String::new();
    }
    let bytes = unsafe { std::slice::from_raw_parts(ptr.cast::<u8>(), len) };
    let text = bytes
        .utf8_chunks()
        .flat_map(|chunk| {
            let lead = chunk.invalid().first().is_some_and(|byte| byte & 0xC0 != 0x80);
            chunk.valid().chars().chain(lead.then_some('\u{FFFD}'))
        })
        .collect();
    unsafe { qjs::JS_FreeCString(raw(ctx), ptr) };
    text
}

fn js_error<'js>(ctx: &Ctx<'js>, exception: &Value<'js>, host_error: u32) -> JsError {
    let message = match exception.get::<rquickjs::convert::Coerced<rquickjs::String>>() {
        Ok(message) => lossy_string(ctx, &message.0),
        Err(_) => {
            let _ = ctx.catch();
            "JavaScript error".to_string()
        }
    };
    let mut stack = None;
    if let Some(error) = exception.as_exception() {
        match error.get::<_, Value>("stack") {
            Ok(value) => stack = value.into_string().map(|stack| lossy_string(ctx, &stack)),
            Err(_) => {
                let _ = ctx.catch();
            }
        }
    }
    JsError { message, stack, host_error }
}

fn caught(ctx: &Ctx, parse: bool) -> Failure {
    let exception = ctx.catch();
    if STOPPED.get() {
        return Failure::Terminated;
    }
    if parse || is_module_syntax_error(ctx, &exception) {
        Failure::Parse(js_error(ctx, &exception, 0))
    } else {
        Failure::Runtime(js_error(ctx, &exception, host_error_token(ctx, &exception)))
    }
}

fn fail(ctx: &Ctx, _thrown: rquickjs::Error) -> Failure {
    caught(ctx, false)
}

/// Runs queued jobs while every interrupt poll fires, which discards them.
fn purge_jobs(ctx: &Ctx) {
    let rt = unsafe { qjs::JS_GetRuntime(raw(ctx)) };
    while unsafe { qjs::JS_IsJobPending(rt) } {
        let mut job_ctx = std::ptr::null_mut();
        if unsafe { qjs::JS_ExecutePendingJob(rt, &mut job_ctx) } < 0 {
            let _ = ctx.catch();
        }
    }
}

fn drain_jobs(ctx: &Ctx) -> bool {
    let rt = unsafe { qjs::JS_GetRuntime(raw(ctx)) };
    while unsafe { qjs::JS_IsJobPending(rt) } {
        let mut job_ctx = std::ptr::null_mut();
        if unsafe { qjs::JS_ExecutePendingJob(rt, &mut job_ctx) } < 0 {
            return false;
        }
    }
    true
}

fn finish_value<'js>(ctx: &Ctx<'js>, value: Value<'js>) -> Outcome<String> {
    if !drain_jobs(ctx) {
        return Err(caught(ctx, false));
    }
    let mut value = value;
    if let Some(promise) = value.as_promise() {
        match promise.state() {
            PromiseState::Pending => return Err(fail(ctx, Exception::throw_type(ctx, "unresolved Promise"))),
            PromiseState::Resolved => match promise.result::<Value>() {
                Some(Ok(settled)) => value = settled,
                _ => return Err(caught(ctx, false)),
            },
            PromiseState::Rejected => {
                let _ = promise.result::<Value>();
                return Err(caught(ctx, false));
            }
        }
    }
    to_json(ctx, value).map_err(|_| caught(ctx, false))
}

fn is_plain_identifier(name: &str) -> bool {
    const RESERVED: &[&str] = &[
        "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete", "do",
        "else", "enum", "export", "extends", "false", "finally", "for", "function", "if", "implements", "import",
        "in", "instanceof", "interface", "let", "new", "null", "package", "private", "protected", "public",
        "return", "static", "super", "switch", "this", "throw", "true", "try", "typeof", "var", "void", "while",
        "with", "yield",
    ];
    let mut chars = name.chars();
    chars.next().is_some_and(|c| c.is_ascii_alphabetic() || c == '_' || c == '$')
        && chars.all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '$')
        && !RESERVED.contains(&name)
}

fn is_error_named(value: &Value, name: &str) -> bool {
    value.as_exception().is_some_and(|error| {
        error.get::<_, rquickjs::String>("name").and_then(|n| n.to_string()).is_ok_and(|n| n == name)
    })
}

/// Reads a global name the way a script would, so top-level const and let bindings resolve too.
fn global_get<'js>(ctx: &Ctx<'js>, name: &str, create: bool) -> JsResult<Value<'js>> {
    if !is_plain_identifier(name) {
        return ctx.globals().get(name);
    }
    let source = format!("{name}\0");
    let flags = qjs::JS_EVAL_TYPE_GLOBAL as i32;
    let value = unsafe { qjs::JS_Eval(raw(ctx), source.as_ptr().cast(), name.len() as _, c"<resolve>".as_ptr(), flags) };
    match wrap(ctx, value) {
        Err(rquickjs::Error::Exception) if create && !STOPPED.get() => {
            let exception = ctx.catch();
            if is_error_named(&exception, "ReferenceError") { Ok(Value::new_undefined(ctx.clone())) } else { Err(ctx.throw(exception)) }
        }
        other => other,
    }
}

/// Resolves every segment of a dotted path except the last one.
fn resolve<'js, 'p>(ctx: &Ctx<'js>, path: &'p str, create: bool) -> JsResult<(Object<'js>, &'p str)> {
    let invalid = || Exception::throw_syntax(ctx, &format!("invalid name: {path}"));
    let segments: Vec<&str> = path.split('.').collect();
    let (last, parents) = segments.split_last().expect("split yields one segment");
    let mut holder = ctx.globals();
    let mut prefix_len = 0;
    for (index, segment) in parents.iter().enumerate() {
        if segment.is_empty() {
            return Err(invalid());
        }
        prefix_len += segment.len() + usize::from(index > 0);
        let mut next: Value = if index == 0 { global_get(ctx, segment, create)? } else { holder.get(*segment)? };
        if create && (next.is_undefined() || next.is_null()) {
            let fresh = Object::new(ctx.clone())?;
            holder.set(*segment, fresh.clone())?;
            next = fresh.into_value();
        }
        holder = match next.into_object() {
            Some(object) => object,
            None => {
                return Err(Exception::throw_type(ctx, &format!("{} is not an object", &path[..prefix_len])));
            }
        };
    }
    if last.is_empty() {
        return Err(invalid());
    }
    Ok((holder, last))
}

/// Remembers the Error thrown for the n-th host error of this run; the host counts the same way.
fn remember_host_error<'js>(ctx: &Ctx<'js>, error: &Value<'js>) {
    let token = HOST_ERROR_COUNT.get() + 1;
    HOST_ERROR_COUNT.set(token);
    HOST_ERRORS.with_borrow_mut(|errors| {
        if errors.len() == MAX_HOST_ERRORS {
            errors.pop_front();
        }
        errors.push_back((token, Persistent::save(ctx, error.clone())));
    });
}

fn host_error_token<'js>(ctx: &Ctx<'js>, exception: &Value<'js>) -> u32 {
    HOST_ERRORS.with_borrow(|errors| {
        errors
            .iter()
            .find(|(_, error)| error.clone().restore(ctx).is_ok_and(|error| error == *exception))
            .map_or(0, |(token, _)| *token)
    })
}

fn host_function<'js>(ctx: Ctx<'js>, id: u32, args: Rest<Value<'js>>) -> JsResult<Value<'js>> {
    if STOPPED.get() {
        return Err(throw_stop(&ctx));
    }
    let array = Array::new(ctx.clone())?;
    for (index, arg) in args.0.into_iter().enumerate() {
        array.set(index, arg)?;
    }
    let message = to_json(&ctx, array.into_value())?;

    let reply = host_call(id, &message);
    drop(message);
    let text = match reply {
        Ok(reply) => return from_json(&ctx, reply),
        Err(HostFailure::Terminate) => return Err(throw_stop(&ctx)),
        Err(HostFailure::Error(text)) => text,
    };
    let _ = Exception::throw_message(&ctx, &text);
    let error = ctx.catch();
    remember_host_error(&ctx, &error);
    Err(ctx.throw(error))
}

fn checked_name<'a>(ctx: &Ctx, name: &'a str) -> Outcome<&'a str> {
    if name.is_empty() || name.contains('\0') {
        return Err(fail(ctx, Exception::throw_syntax(ctx, "invalid name")));
    }
    Ok(name)
}

fn attach_impl<'js>(ctx: &Ctx<'js>, name: &str, id: u32) -> Outcome<String> {
    let name = checked_name(ctx, name)?;
    let attached = (|| -> JsResult<()> {
        let (holder, last) = resolve(ctx, name, true)?;
        let function = Function::new(ctx.clone(), move |ctx: Ctx<'js>, args: Rest<Value<'js>>| host_function(ctx, id, args))?
            .with_name(last)?;
        holder.prop(last, Property::from(function).writable().configurable().enumerable())
    })();
    attached.map(|()| String::new()).map_err(|_| caught(ctx, false))
}

fn eval_impl(ctx: &Ctx, source: String, filename: &str) -> Outcome<String> {
    let filename = std::ffi::CString::new(if filename.is_empty() { "<eval>" } else { filename }).unwrap_or_default();
    let mut source = source.into_bytes();
    source.push(0);
    let flags = (qjs::JS_EVAL_TYPE_GLOBAL | qjs::JS_EVAL_FLAG_COMPILE_ONLY) as i32;
    let len = source.len() - 1;
    let code = unsafe { qjs::JS_Eval(raw(ctx), source.as_ptr().cast(), len as _, filename.as_ptr(), flags) };
    drop(source);
    if unsafe { qjs::JS_IsException(code) } {
        return Err(caught(ctx, true));
    }
    match wrap(ctx, unsafe { qjs::JS_EvalFunction(raw(ctx), code) }) {
        Ok(value) => finish_value(ctx, value),
        Err(_) => Err(caught(ctx, false)),
    }
}

fn add_module_impl(ctx: &Ctx, name: &str, source: String) -> Outcome<String> {
    let name = checked_name(ctx, name)?;
    if MODULES.with_borrow(|modules| modules.contains_key(name)) {
        return Err(fail(ctx, Exception::throw_type(ctx, &format!("module \"{name}\" already added"))));
    }
    MODULES.with_borrow_mut(|modules| modules.insert(name.to_owned(), source));
    Ok(String::new())
}

/// Joins a `./` or `../` specifier to the importer's directory; any other specifier is an exact name.
fn resolve_specifier(base: &str, specifier: &str) -> Option<String> {
    if !specifier.starts_with("./") && !specifier.starts_with("../") {
        return Some(specifier.to_owned());
    }
    let mut parts: Vec<&str> = base.rsplit_once('/').map_or_else(Vec::new, |(dir, _)| dir.split('/').collect());
    let root = usize::from(base.starts_with('/'));
    for part in specifier.split('/') {
        match part {
            "." => {}
            ".." if parts.len() > root => {
                parts.pop();
            }
            ".." => return None,
            _ => parts.push(part),
        }
    }
    Some(parts.join("/"))
}

/// Serves only the sources given to `add-module`; nothing else is reachable.
struct Modules;

impl Resolver for Modules {
    fn resolve<'js>(
        &mut self,
        ctx: &Ctx<'js>,
        base: &str,
        name: &str,
        attributes: Option<ImportAttributes<'js>>,
    ) -> JsResult<String> {
        if attributes.is_some() {
            return Err(Exception::throw_type(ctx, "import attributes are not supported"));
        }
        match resolve_specifier(base, name) {
            Some(path) if MODULES.with_borrow(|modules| modules.contains_key(&path)) => Ok(path),
            path => {
                let path = path.as_deref().unwrap_or(name);
                Err(Exception::throw_type(ctx, &format!("cannot find module \"{path}\" imported from \"{base}\"")))
            }
        }
    }
}

impl Loader for Modules {
    fn load<'js>(
        &mut self,
        ctx: &Ctx<'js>,
        name: &str,
        _attributes: Option<ImportAttributes<'js>>,
    ) -> JsResult<Module<'js, Declared>> {
        let Some(source) = MODULES.with_borrow(|modules| modules.get(name).cloned()) else {
            return Err(Exception::throw_type(ctx, &format!("cannot find module \"{name}\"")));
        };
        match Module::declare(ctx.clone(), name, source) {
            // Compiling runs no script code, so a SyntaxError here comes from the parser.
            Err(rquickjs::Error::Exception) => {
                let error = ctx.catch();
                if is_error_named(&error, "SyntaxError") {
                    MODULE_SYNTAX_ERROR.set(Some(Persistent::save(ctx, error.clone())));
                }
                Err(ctx.throw(error))
            }
            other => other,
        }
    }
}

/// Whether `exception` is the SyntaxError from compiling a module in this run.
fn is_module_syntax_error<'js>(ctx: &Ctx<'js>, exception: &Value<'js>) -> bool {
    MODULE_SYNTAX_ERROR.with_borrow(|error| {
        error.as_ref().is_some_and(|error| error.clone().restore(ctx).is_ok_and(|error| error == *exception))
    })
}

fn call_impl(ctx: &Ctx, name: &str, args: String) -> Outcome<String> {
    let name = checked_name(ctx, name)?;
    let called = (|| -> JsResult<Value> {
        let argv: Array = from_json(ctx, args)?.get()?;
        let argv = argv.iter().collect::<JsResult<Vec<Value>>>()?;
        let (holder, last) = resolve(ctx, name, false)?;
        let function: Value = if name.contains('.') { holder.get(last)? } else { global_get(ctx, last, false)? };
        let Some(function) = function.into_function() else {
            return Err(Exception::throw_type(ctx, &format!("{name} is not a function")));
        };
        function.call((This(holder), Rest(argv)))
    })();
    match called {
        Ok(value) => finish_value(ctx, value),
        Err(_) => Err(caught(ctx, false)),
    }
}

fn run(body: impl FnOnce(&Ctx) -> Outcome<String>) -> Outcome<String> {
    ENGINE.with_borrow(|engine| {
        let Some(engine) = engine else {
            return Err(Failure::Runtime(JsError { message: "context not initialized".into(), stack: None, host_error: 0 }));
        };
        STOPPED.set(false);
        HOST_ERROR_COUNT.set(0);
        engine.ctx.with(|ctx| {
            let outcome = body(&ctx);
            HOST_ERRORS.with_borrow_mut(VecDeque::clear);
            MODULE_SYNTAX_ERROR.set(None);
            if STOPPED.get() {
                let _ = ctx.catch();
                purge_jobs(&ctx);
                STOPPED.set(false);
                return Err(Failure::Terminated);
            }
            outcome
        })
    })
}

fn build_engine() -> JsResult<Engine> {
    let rt = Runtime::new_with_alloc(heap::Heap)?;
    rt.set_max_stack_size(STACK_SIZE);
    rt.set_interrupt_handler(Some(Box::new(|| STOPPED.get())));
    rt.set_loader(Modules, Modules);
    let ctx = Context::full(&rt)?;
    Ok(Engine { ctx, _rt: rt })
}

struct QuickRacer;

impl Guest for QuickRacer {
    fn init() {
        ENGINE.with_borrow_mut(|engine| *engine = None);
        MODULES.with_borrow_mut(BTreeMap::clear);
        let engine = build_engine().expect("QuickJS runtime");
        ENGINE.with_borrow_mut(|slot| *slot = Some(engine));
    }

    fn eval(source: String, filename: String) -> Outcome<String> {
        run(|ctx| eval_impl(ctx, source, &filename))
    }

    fn add_module(name: String, source: String) -> Outcome<()> {
        run(|ctx| add_module_impl(ctx, &name, source)).map(drop)
    }

    fn call(name: String, args: String) -> Outcome<String> {
        run(|ctx| call_impl(ctx, &name, args))
    }

    fn attach(name: String, id: u32) -> Outcome<()> {
        run(|ctx| attach_impl(ctx, &name, id)).map(drop)
    }

    fn heap_stats() -> MemoryStats {
        let mut usage: qjs::JSMemoryUsage = unsafe { std::mem::zeroed() };
        ENGINE.with_borrow(|engine| {
            if let Some(engine) = engine {
                engine.ctx.with(|ctx| unsafe { qjs::JS_ComputeMemoryUsage(qjs::JS_GetRuntime(raw(&ctx)), &mut usage) });
            }
        });
        MemoryStats {
            malloc_size: usage.malloc_size,
            memory_used_size: usage.memory_used_size,
            malloc_count: usage.malloc_count,
            memory_used_count: usage.memory_used_count,
            atom_count: usage.atom_count,
            str_count: usage.str_count,
            str_size: usage.str_size,
            obj_count: usage.obj_count,
            binary_object_count: usage.binary_object_count,
            binary_object_size: usage.binary_object_size,
            total: (core::arch::wasm32::memory_size(0) * 65536) as i64,
        }
    }
}

export!(QuickRacer);
