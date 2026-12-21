use std::alloc::{GlobalAlloc, Layout, System};
use std::ffi::c_void;

use core::arch::wasm32::unreachable;
use rquickjs::allocator::Allocator;

use crate::discourse::quick_racer::host::out_of_memory;

unsafe extern "C" {
    fn malloc(size: usize) -> *mut c_void;
    fn calloc(count: usize, size: usize) -> *mut c_void;
    fn realloc(ptr: *mut c_void, size: usize) -> *mut c_void;
    fn free(ptr: *mut c_void);
    fn malloc_usable_size(ptr: *const c_void) -> usize;
}

fn checked<T>(ptr: *mut T) -> *mut u8 {
    if ptr.is_null() {
        out_of_memory();
        unreachable()
    }
    ptr.cast()
}

/// QuickJS heap that traps when an allocation fails, so no script ever sees an out-of-memory error.
pub struct Heap;

unsafe impl Allocator for Heap {
    fn alloc(&mut self, size: usize) -> *mut u8 {
        checked(unsafe { malloc(size) })
    }

    fn calloc(&mut self, count: usize, size: usize) -> *mut u8 {
        checked(unsafe { calloc(count, size) })
    }

    unsafe fn dealloc(&mut self, ptr: *mut u8) {
        unsafe { free(ptr.cast()) }
    }

    unsafe fn realloc(&mut self, ptr: *mut u8, new_size: usize) -> *mut u8 {
        if new_size == 0 {
            unsafe { free(ptr.cast()) };
            return std::ptr::null_mut();
        }
        checked(unsafe { realloc(ptr.cast(), new_size) })
    }

    unsafe fn usable_size(ptr: *mut u8) -> usize {
        unsafe { malloc_usable_size(ptr.cast()) }
    }
}

/// Rust's allocator, including `cabi_realloc`, with the same trap.
struct RustHeap;

unsafe impl GlobalAlloc for RustHeap {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        checked(unsafe { System.alloc(layout) })
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        checked(unsafe { System.alloc_zeroed(layout) })
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        checked(unsafe { System.realloc(ptr, layout, new_size) })
    }
}

#[global_allocator]
static RUST_HEAP: RustHeap = RustHeap;
