//! Local WASI stubs keep every WASI call out of the import list; clocks and random go to the `host` interface.

use core::arch::wasm32::unreachable;

#[unsafe(no_mangle)]
extern "C" fn __imported_wasi_snapshot_preview1_environ_get(_environ: i32, _buf: i32) -> i32 {
    0
}

#[unsafe(no_mangle)]
unsafe extern "C" fn __imported_wasi_snapshot_preview1_environ_sizes_get(count: *mut u32, size: *mut u32) -> i32 {
    unsafe {
        count.write(0);
        size.write(0);
    }
    0
}

#[unsafe(no_mangle)]
extern "C" fn __imported_wasi_snapshot_preview1_fd_close(_fd: i32) -> i32 {
    0
}

#[unsafe(no_mangle)]
unsafe extern "C" fn __imported_wasi_snapshot_preview1_fd_fdstat_get(_fd: i32, stat: *mut [u8; 24]) -> i32 {
    unsafe { stat.write([0; 24]) };
    0
}

#[unsafe(no_mangle)]
unsafe extern "C" fn __imported_wasi_snapshot_preview1_fd_seek(_fd: i32, _offset: i64, _whence: i32, new_offset: *mut u64) -> i32 {
    unsafe { new_offset.write(0) };
    0
}

#[unsafe(no_mangle)]
unsafe extern "C" fn __imported_wasi_snapshot_preview1_fd_write(_fd: i32, iovs: *const [u32; 2], iovs_len: i32, written: *mut u32) -> i32 {
    let total = (0..iovs_len as usize).map(|i| unsafe { iovs.add(i).read()[1] }).fold(0u32, u32::wrapping_add);
    unsafe { written.write(total) };
    0
}

#[unsafe(no_mangle)]
extern "C" fn __imported_wasi_snapshot_preview1_proc_exit(_code: i32) -> ! {
    unreachable()
}

#[unsafe(no_mangle)]
unsafe extern "C" fn __imported_wasi_snapshot_preview1_clock_time_get(id: i32, _precision: i64, time: *mut u64) -> i32 {
    unsafe { time.write(crate::clock_now(id == 0)) };
    0
}

#[unsafe(no_mangle)]
unsafe extern "C" fn __imported_wasi_snapshot_preview1_random_get(buf: *mut u8, len: usize) -> i32 {
    for offset in (0..len).step_by(8) {
        let bytes = crate::random_u64().to_le_bytes();
        let count = (len - offset).min(8);
        unsafe { std::ptr::copy_nonoverlapping(bytes.as_ptr(), buf.add(offset), count) };
    }
    0
}
