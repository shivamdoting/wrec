//! Minimal POSIX syscall bindings so `crates/muxer` has zero external crate dependencies
//! and can be compiled standalone by `rustc` inside `crates/macos/build.rs` as well as Cargo.

use core::ffi::{c_char, c_int, c_uint, c_void};

#[repr(C)]
#[derive(Clone, Copy)]
pub struct IoVec {
    pub iov_base: *mut c_void,
    pub iov_len: usize,
}

pub const O_WRONLY: c_int = 0x0001;
#[cfg(target_vendor = "apple")]
pub const O_CREAT: c_int = 0x0200;
#[cfg(target_vendor = "apple")]
pub const O_TRUNC: c_int = 0x0400;
#[cfg(target_vendor = "apple")]
pub const O_CLOEXEC: c_int = 0x0100_0000;
#[cfg(target_vendor = "apple")]
pub const F_NOCACHE: c_int = 48;

#[cfg(not(target_vendor = "apple"))]
pub const O_CREAT: c_int = 0x0040;
#[cfg(not(target_vendor = "apple"))]
pub const O_TRUNC: c_int = 0x0200;
#[cfg(not(target_vendor = "apple"))]
pub const O_CLOEXEC: c_int = 0x0008_0000;

pub const EINVAL: c_int = 22;
pub const EIO: c_int = 5;

extern "C" {
    pub fn open(path: *const c_char, oflag: c_int, ...) -> c_int;
    pub fn close(fd: c_int) -> c_int;
    #[cfg(target_vendor = "apple")]
    pub fn fcntl(fd: c_int, cmd: c_int, ...) -> c_int;
    pub fn writev(fd: c_int, iov: *const IoVec, iovcnt: c_int) -> isize;
}

#[inline]
pub unsafe fn open_output_file(path: *const c_char) -> c_int {
    let mode: c_uint = 0o644;
    open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, mode)
}
