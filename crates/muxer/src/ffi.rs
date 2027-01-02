//! Flat C ABI matching `crates/muxer/include/wrec_muxer.h` for Swift/ObjC/JNI callers.

use crate::fmp4::{FragmentedMuxer, MuxerConfig, VideoCodec};
use crate::sys;
use core::ffi::{c_char, CStr};
use std::path::Path;

#[repr(C)]
pub struct WrecMuxer {
    inner: FragmentedMuxer,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub enum WrecVideoCodec {
    Hevc = 0,
    H264 = 1,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct WrecMuxerConfig {
    pub width: u32,
    pub height: u32,
    pub video_timescale: u32,
    pub video_codec: WrecVideoCodec,
    pub rotation_degrees: i16,
    pub has_audio: bool,
    pub audio_sample_rate: u32,
    pub audio_channels: u16,
    pub has_mic: bool,
    pub mic_sample_rate: u32,
    pub mic_channels: u16,
    pub fragment_duration_ms: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct WrecMuxerStats {
    pub bytes_written: u64,
    pub video_frames: u64,
    pub audio_packets: u64,
    pub mic_packets: u64,
    pub fragments_flushed: u64,
    pub arena_capacity_bytes: u64,
}

/// Creates a new fragmented MP4/MOV muxer writing to `path`.
///
/// # Safety
/// `path` must be a valid NUL-terminated UTF-8 C string and `config` must point
/// to a valid `WrecMuxerConfig` for the duration of this call.
#[no_mangle]
pub unsafe extern "C" fn wrec_muxer_create(
    path: *const c_char,
    config: *const WrecMuxerConfig,
) -> *mut WrecMuxer {
    if path.is_null() || config.is_null() {
        return core::ptr::null_mut();
    }
    let Ok(path_str) = CStr::from_ptr(path).to_str() else {
        return core::ptr::null_mut();
    };
    let c = *config;
    let cfg = MuxerConfig {
        width: c.width,
        height: c.height,
        video_timescale: c.video_timescale.max(1),
        video_codec: match c.video_codec {
            WrecVideoCodec::Hevc => VideoCodec::Hevc,
            WrecVideoCodec::H264 => VideoCodec::H264,
        },
        rotation_degrees: c.rotation_degrees,
        has_audio: c.has_audio,
        audio_sample_rate: c.audio_sample_rate.max(8_000),
        audio_channels: c.audio_channels.max(1),
        has_mic: c.has_mic,
        mic_sample_rate: c.mic_sample_rate.max(8_000),
        mic_channels: c.mic_channels.max(1),
        fragment_duration_ms: c.fragment_duration_ms.max(250),
    };
    match FragmentedMuxer::create(Path::new(path_str), cfg) {
        Ok(inner) => Box::into_raw(Box::new(WrecMuxer { inner })),
        Err(_) => core::ptr::null_mut(),
    }
}

/// Sets the video decoder configuration record (`hvcC` or `avcC`).
///
/// # Safety
/// `muxer` must be a valid pointer returned by `wrec_muxer_create`, and `data`
/// must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn wrec_muxer_set_video_config(
    muxer: *mut WrecMuxer,
    data: *const u8,
    len: usize,
) -> i32 {
    if muxer.is_null() || data.is_null() || len == 0 {
        return -sys::EINVAL;
    }
    let slice = core::slice::from_raw_parts(data, len);
    match (*muxer).inner.set_video_config(slice) {
        Ok(()) => 0,
        Err(e) => -e.raw_os_error().unwrap_or(sys::EINVAL),
    }
}

/// Sets the primary audio `AudioSpecificConfig` bytes.
///
/// # Safety
/// `muxer` must be a valid pointer returned by `wrec_muxer_create`, and `data`
/// must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn wrec_muxer_set_audio_config(
    muxer: *mut WrecMuxer,
    data: *const u8,
    len: usize,
) -> i32 {
    if muxer.is_null() || data.is_null() || len == 0 {
        return -sys::EINVAL;
    }
    let slice = core::slice::from_raw_parts(data, len);
    match (*muxer).inner.set_audio_config(slice) {
        Ok(()) => 0,
        Err(e) => -e.raw_os_error().unwrap_or(sys::EINVAL),
    }
}

/// Sets the microphone track `AudioSpecificConfig` bytes.
///
/// # Safety
/// `muxer` must be a valid pointer returned by `wrec_muxer_create`, and `data`
/// must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn wrec_muxer_set_mic_config(
    muxer: *mut WrecMuxer,
    data: *const u8,
    len: usize,
) -> i32 {
    if muxer.is_null() || data.is_null() || len == 0 {
        return -sys::EINVAL;
    }
    let slice = core::slice::from_raw_parts(data, len);
    match (*muxer).inner.set_mic_config(slice) {
        Ok(()) => 0,
        Err(e) => -e.raw_os_error().unwrap_or(sys::EINVAL),
    }
}

/// Appends one encoded video access unit into the fixed fragment arena.
///
/// # Safety
/// `muxer` must be a valid pointer returned by `wrec_muxer_create`, and `data`
/// must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn wrec_muxer_write_video(
    muxer: *mut WrecMuxer,
    data: *const u8,
    len: usize,
    pts: i64,
    dts: i64,
    duration: u32,
    is_keyframe: bool,
) -> i32 {
    if muxer.is_null() || data.is_null() {
        return -sys::EINVAL;
    }
    let slice = core::slice::from_raw_parts(data, len);
    match (*muxer)
        .inner
        .write_video(slice, pts, dts, duration, is_keyframe)
    {
        Ok(()) => 0,
        Err(e) => -e.raw_os_error().unwrap_or(sys::EIO),
    }
}

/// Appends one encoded primary audio AAC packet into the fixed fragment arena.
///
/// # Safety
/// `muxer` must be a valid pointer returned by `wrec_muxer_create`, and `data`
/// must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn wrec_muxer_write_audio(
    muxer: *mut WrecMuxer,
    data: *const u8,
    len: usize,
    pts: i64,
    duration: u32,
) -> i32 {
    if muxer.is_null() || data.is_null() {
        return -sys::EINVAL;
    }
    let slice = core::slice::from_raw_parts(data, len);
    match (*muxer).inner.write_audio(slice, pts, duration) {
        Ok(()) => 0,
        Err(e) => -e.raw_os_error().unwrap_or(sys::EIO),
    }
}

/// Appends one encoded microphone AAC packet into the fixed fragment arena.
///
/// # Safety
/// `muxer` must be a valid pointer returned by `wrec_muxer_create`, and `data`
/// must point to `len` readable bytes.
#[no_mangle]
pub unsafe extern "C" fn wrec_muxer_write_mic(
    muxer: *mut WrecMuxer,
    data: *const u8,
    len: usize,
    pts: i64,
    duration: u32,
) -> i32 {
    if muxer.is_null() || data.is_null() {
        return -sys::EINVAL;
    }
    let slice = core::slice::from_raw_parts(data, len);
    match (*muxer).inner.write_mic(slice, pts, duration) {
        Ok(()) => 0,
        Err(e) => -e.raw_os_error().unwrap_or(sys::EIO),
    }
}

/// Flushes all buffered samples as a crash-safe `moof` + `mdat` fragment.
///
/// # Safety
/// `muxer` must be a valid pointer returned by `wrec_muxer_create`.
#[no_mangle]
pub unsafe extern "C" fn wrec_muxer_flush(muxer: *mut WrecMuxer) -> i32 {
    if muxer.is_null() {
        return -sys::EINVAL;
    }
    match (*muxer).inner.flush() {
        Ok(()) => 0,
        Err(e) => -e.raw_os_error().unwrap_or(sys::EIO),
    }
}

/// Copies current muxer statistics into `out`.
///
/// # Safety
/// `muxer` must be a valid pointer returned by `wrec_muxer_create` and `out`
/// must point to writable storage for `WrecMuxerStats`.
#[no_mangle]
pub unsafe extern "C" fn wrec_muxer_stats(muxer: *const WrecMuxer, out: *mut WrecMuxerStats) {
    if muxer.is_null() || out.is_null() {
        return;
    }
    let s = (*muxer).inner.stats();
    *out = WrecMuxerStats {
        bytes_written: s.bytes_written,
        video_frames: s.video_frames,
        audio_packets: s.audio_packets,
        mic_packets: s.mic_packets,
        fragments_flushed: s.fragments_flushed,
        arena_capacity_bytes: s.arena_capacity_bytes,
    };
}

/// Flushes remaining buffered samples, closes the file, and frees `muxer`.
///
/// # Safety
/// `muxer` must be null or a valid pointer returned by `wrec_muxer_create` and
/// must not be used again after this call.
#[no_mangle]
pub unsafe extern "C" fn wrec_muxer_finish(muxer: *mut WrecMuxer) -> i32 {
    if muxer.is_null() {
        return 0;
    }
    let mut boxed = Box::from_raw(muxer);
    match boxed.inner.finish() {
        Ok(()) => 0,
        Err(e) => -e.raw_os_error().unwrap_or(sys::EIO),
    }
}
