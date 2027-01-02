//! Zero-allocation fragmented MP4 / MOV writer (`ftyp` + `moov` + `moof`/`mdat`).
//!
//! Supports up to 3 tracks:
//! - Track 1: Video (HEVC `hvc1` or H.264 `avc1`, with `tkhd` rotation matrix)
//! - Track 2: System / App Audio (AAC-LC `mp4a`)
//! - Track 3: Separate Microphone Audio (AAC-LC `mp4a`)
//!
//! All scratch arenas are pre-allocated once in `FragmentedMuxer::create`. Per-frame
//! writes and fragment flushes perform 0 heap allocations and emit fragments in one
//! `writev(2)` syscall with `F_NOCACHE` enabled on Apple platforms.

use crate::neon::pack_be32_slice;
use crate::sys;
use core::ffi::{c_int, c_void};
use std::ffi::CString;
use std::io;
use std::path::Path;

const MAX_VIDEO_SAMPLES_PER_FRAG: usize = 512;
const MAX_AUDIO_SAMPLES_PER_FRAG: usize = 512;
const VIDEO_ARENA_BYTES: usize = 512 * 1024;
const AUDIO_ARENA_BYTES: usize = 64 * 1024;
const MIC_ARENA_BYTES: usize = 64 * 1024;
const MOOF_ARENA_BYTES: usize = 64 * 1024;
const MAX_CONFIG_BYTES: usize = 4096;
const MAX_AUDIO_CONFIG_BYTES: usize = 64;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VideoCodec {
    Hevc,
    H264,
}

#[derive(Debug, Clone, Copy)]
pub struct MuxerConfig {
    pub width: u32,
    pub height: u32,
    pub video_timescale: u32,
    pub video_codec: VideoCodec,
    pub rotation_degrees: i16,
    pub has_audio: bool,
    pub audio_sample_rate: u32,
    pub audio_channels: u16,
    pub has_mic: bool,
    pub mic_sample_rate: u32,
    pub mic_channels: u16,
    pub fragment_duration_ms: u32,
}

impl Default for MuxerConfig {
    fn default() -> Self {
        Self {
            width: 1920,
            height: 1080,
            video_timescale: 90_000,
            video_codec: VideoCodec::Hevc,
            rotation_degrees: 0,
            has_audio: true,
            audio_sample_rate: 48_000,
            audio_channels: 2,
            has_mic: false,
            mic_sample_rate: 48_000,
            mic_channels: 1,
            fragment_duration_ms: 2_000,
        }
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub struct MuxerStats {
    pub bytes_written: u64,
    pub video_frames: u64,
    pub audio_packets: u64,
    pub mic_packets: u64,
    pub fragments_flushed: u64,
    pub arena_capacity_bytes: u64,
}

#[derive(Clone, Copy, Default)]
struct VideoSampleMeta {
    dts: u64,
    duration: u32,
    size: u32,
    flags: u32,
    cts_offset: i32,
}

#[derive(Clone, Copy, Default)]
struct AudioSampleMeta {
    pts: u64,
    duration: u32,
    size: u32,
}

pub struct FragmentedMuxer {
    fd: c_int,
    config: MuxerConfig,
    header_written: bool,
    seq_number: u32,

    video_cfg: Box<[u8; MAX_CONFIG_BYTES]>,
    video_cfg_len: usize,
    audio_cfg: [u8; MAX_AUDIO_CONFIG_BYTES],
    audio_cfg_len: usize,
    mic_cfg: [u8; MAX_AUDIO_CONFIG_BYTES],
    mic_cfg_len: usize,

    moof_buf: Box<[u8; MOOF_ARENA_BYTES]>,
    trun_words: Box<[u32; MAX_VIDEO_SAMPLES_PER_FRAG * 4]>,
    video_arena: Box<[u8; VIDEO_ARENA_BYTES]>,
    video_arena_len: usize,
    audio_arena: Box<[u8; AUDIO_ARENA_BYTES]>,
    audio_arena_len: usize,
    mic_arena: Box<[u8; MIC_ARENA_BYTES]>,
    mic_arena_len: usize,

    video_samples: Box<[VideoSampleMeta; MAX_VIDEO_SAMPLES_PER_FRAG]>,
    video_sample_count: usize,
    audio_samples: Box<[AudioSampleMeta; MAX_AUDIO_SAMPLES_PER_FRAG]>,
    audio_sample_count: usize,
    mic_samples: Box<[AudioSampleMeta; MAX_AUDIO_SAMPLES_PER_FRAG]>,
    mic_sample_count: usize,

    video_base_dts: Option<i64>,
    audio_base_pts: Option<i64>,
    mic_base_pts: Option<i64>,
    frag_start_dts: Option<u64>,

    bytes_written: u64,
    video_frames: u64,
    audio_packets: u64,
    mic_packets: u64,
    fragments_flushed: u64,
    closed: bool,
}

impl FragmentedMuxer {
    pub fn create<P: AsRef<Path>>(path: P, config: MuxerConfig) -> io::Result<Self> {
        let path_bytes = path.as_ref().as_os_str().as_encoded_bytes();
        let c_path = CString::new(path_bytes)
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "path contains NUL byte"))?;

        let fd = unsafe { sys::open_output_file(c_path.as_ptr()) };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }

        #[cfg(target_vendor = "apple")]
        unsafe {
            let _ = sys::fcntl(fd, sys::F_NOCACHE, 1);
        }

        let mut audio_cfg = [0u8; MAX_AUDIO_CONFIG_BYTES];
        let audio_cfg_len = synthesize_aac_lc_asc(
            config.audio_sample_rate,
            config.audio_channels,
            &mut audio_cfg,
        );
        let mut mic_cfg = [0u8; MAX_AUDIO_CONFIG_BYTES];
        let mic_cfg_len =
            synthesize_aac_lc_asc(config.mic_sample_rate, config.mic_channels, &mut mic_cfg);

        Ok(Self {
            fd,
            config,
            header_written: false,
            seq_number: 1,
            video_cfg: Box::new([0u8; MAX_CONFIG_BYTES]),
            video_cfg_len: 0,
            audio_cfg,
            audio_cfg_len,
            mic_cfg,
            mic_cfg_len,
            moof_buf: Box::new([0u8; MOOF_ARENA_BYTES]),
            trun_words: Box::new([0u32; MAX_VIDEO_SAMPLES_PER_FRAG * 4]),
            video_arena: Box::new([0u8; VIDEO_ARENA_BYTES]),
            video_arena_len: 0,
            audio_arena: Box::new([0u8; AUDIO_ARENA_BYTES]),
            audio_arena_len: 0,
            mic_arena: Box::new([0u8; MIC_ARENA_BYTES]),
            mic_arena_len: 0,
            video_samples: Box::new([VideoSampleMeta::default(); MAX_VIDEO_SAMPLES_PER_FRAG]),
            video_sample_count: 0,
            audio_samples: Box::new([AudioSampleMeta::default(); MAX_AUDIO_SAMPLES_PER_FRAG]),
            audio_sample_count: 0,
            mic_samples: Box::new([AudioSampleMeta::default(); MAX_AUDIO_SAMPLES_PER_FRAG]),
            mic_sample_count: 0,
            video_base_dts: None,
            audio_base_pts: None,
            mic_base_pts: None,
            frag_start_dts: None,
            bytes_written: 0,
            video_frames: 0,
            audio_packets: 0,
            mic_packets: 0,
            fragments_flushed: 0,
            closed: false,
        })
    }

    pub fn set_video_config(&mut self, config_bytes: &[u8]) -> io::Result<()> {
        if config_bytes.is_empty() || config_bytes.len() > MAX_CONFIG_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid video config size",
            ));
        }
        self.video_cfg[..config_bytes.len()].copy_from_slice(config_bytes);
        self.video_cfg_len = config_bytes.len();
        Ok(())
    }

    pub fn set_audio_config(&mut self, asc: &[u8]) -> io::Result<()> {
        if asc.is_empty() || asc.len() > MAX_AUDIO_CONFIG_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid audio config size",
            ));
        }
        self.audio_cfg[..asc.len()].copy_from_slice(asc);
        self.audio_cfg_len = asc.len();
        Ok(())
    }

    pub fn set_mic_config(&mut self, asc: &[u8]) -> io::Result<()> {
        if asc.is_empty() || asc.len() > MAX_AUDIO_CONFIG_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "invalid mic config size",
            ));
        }
        self.mic_cfg[..asc.len()].copy_from_slice(asc);
        self.mic_cfg_len = asc.len();
        Ok(())
    }

    pub fn stats(&self) -> MuxerStats {
        MuxerStats {
            bytes_written: self.bytes_written,
            video_frames: self.video_frames,
            audio_packets: self.audio_packets,
            mic_packets: self.mic_packets,
            fragments_flushed: self.fragments_flushed,
            arena_capacity_bytes: (VIDEO_ARENA_BYTES
                + AUDIO_ARENA_BYTES
                + MIC_ARENA_BYTES
                + MOOF_ARENA_BYTES
                + core::mem::size_of::<[u32; MAX_VIDEO_SAMPLES_PER_FRAG * 4]>()
                + core::mem::size_of::<[VideoSampleMeta; MAX_VIDEO_SAMPLES_PER_FRAG]>()
                + core::mem::size_of::<[AudioSampleMeta; MAX_AUDIO_SAMPLES_PER_FRAG]>() * 2)
                as u64,
        }
    }

    pub fn write_video(
        &mut self,
        data: &[u8],
        pts: i64,
        dts: i64,
        duration: u32,
        is_keyframe: bool,
    ) -> io::Result<()> {
        if self.closed {
            return Err(io::Error::new(io::ErrorKind::BrokenPipe, "muxer closed"));
        }
        if data.is_empty() {
            return Ok(());
        }

        let base = *self.video_base_dts.get_or_insert(dts);
        let norm_dts = dts.saturating_sub(base).max(0) as u64;
        let cts_offset = pts
            .saturating_sub(dts)
            .clamp(i32::MIN as i64, i32::MAX as i64) as i32;

        if is_keyframe && self.video_sample_count > 0 {
            if let Some(frag_start) = self.frag_start_dts {
                let elapsed_ticks = norm_dts.saturating_sub(frag_start);
                let threshold_ticks = (u64::from(self.config.fragment_duration_ms)
                    * u64::from(self.config.video_timescale.max(1)))
                    / 1000;
                if elapsed_ticks >= threshold_ticks {
                    self.flush()?;
                }
            }
        }

        if (self.video_sample_count >= MAX_VIDEO_SAMPLES_PER_FRAG
            || self.video_arena_len + data.len() > VIDEO_ARENA_BYTES)
            && self.has_buffered_samples()
        {
            self.flush()?;
        }

        if data.len() > VIDEO_ARENA_BYTES {
            self.ensure_header_written()?;
            let meta = VideoSampleMeta {
                dts: norm_dts,
                duration: duration.max(1),
                size: data.len() as u32,
                flags: sample_flags(is_keyframe),
                cts_offset,
            };
            self.write_single_oversized_video(meta, data)?;
            self.video_frames += 1;
            return Ok(());
        }

        if self.frag_start_dts.is_none() {
            self.frag_start_dts = Some(norm_dts);
        }

        let start = self.video_arena_len;
        self.video_arena[start..start + data.len()].copy_from_slice(data);
        self.video_arena_len += data.len();

        self.video_samples[self.video_sample_count] = VideoSampleMeta {
            dts: norm_dts,
            duration: duration.max(1),
            size: data.len() as u32,
            flags: sample_flags(is_keyframe),
            cts_offset,
        };
        self.video_sample_count += 1;
        self.video_frames += 1;
        Ok(())
    }

    pub fn write_audio(&mut self, data: &[u8], pts: i64, duration: u32) -> io::Result<()> {
        if self.closed {
            return Err(io::Error::new(io::ErrorKind::BrokenPipe, "muxer closed"));
        }
        if !self.config.has_audio || data.is_empty() {
            return Ok(());
        }

        let base = *self.audio_base_pts.get_or_insert(pts);
        let norm_pts = pts.saturating_sub(base).max(0) as u64;

        if (self.audio_sample_count >= MAX_AUDIO_SAMPLES_PER_FRAG
            || self.audio_arena_len + data.len() > AUDIO_ARENA_BYTES)
            && self.has_buffered_samples()
        {
            self.flush()?;
        }

        if data.len() > AUDIO_ARENA_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "single audio frame exceeds 64 KB arena",
            ));
        }

        let start = self.audio_arena_len;
        self.audio_arena[start..start + data.len()].copy_from_slice(data);
        self.audio_arena_len += data.len();

        self.audio_samples[self.audio_sample_count] = AudioSampleMeta {
            pts: norm_pts,
            duration: duration.max(1),
            size: data.len() as u32,
        };
        self.audio_sample_count += 1;
        self.audio_packets += 1;
        Ok(())
    }

    pub fn write_mic(&mut self, data: &[u8], pts: i64, duration: u32) -> io::Result<()> {
        if self.closed {
            return Err(io::Error::new(io::ErrorKind::BrokenPipe, "muxer closed"));
        }
        if !self.config.has_mic || data.is_empty() {
            return Ok(());
        }

        let base = *self.mic_base_pts.get_or_insert(pts);
        let norm_pts = pts.saturating_sub(base).max(0) as u64;

        if (self.mic_sample_count >= MAX_AUDIO_SAMPLES_PER_FRAG
            || self.mic_arena_len + data.len() > MIC_ARENA_BYTES)
            && self.has_buffered_samples()
        {
            self.flush()?;
        }

        if data.len() > MIC_ARENA_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "single mic frame exceeds 64 KB arena",
            ));
        }

        let start = self.mic_arena_len;
        self.mic_arena[start..start + data.len()].copy_from_slice(data);
        self.mic_arena_len += data.len();

        self.mic_samples[self.mic_sample_count] = AudioSampleMeta {
            pts: norm_pts,
            duration: duration.max(1),
            size: data.len() as u32,
        };
        self.mic_sample_count += 1;
        self.mic_packets += 1;
        Ok(())
    }

    fn has_buffered_samples(&self) -> bool {
        self.video_sample_count > 0 || self.audio_sample_count > 0 || self.mic_sample_count > 0
    }

    pub fn flush(&mut self) -> io::Result<()> {
        if !self.has_buffered_samples() {
            return Ok(());
        }
        self.ensure_header_written()?;

        let video_count = self.video_sample_count;
        let audio_count = self.audio_sample_count;
        let mic_count = self.mic_sample_count;
        let video_bytes = self.video_arena_len;
        let audio_bytes = self.audio_arena_len;
        let mic_bytes = self.mic_arena_len;
        let seq = self.seq_number;
        self.seq_number = self.seq_number.wrapping_add(1);

        let moof_len = self.build_moof_in_place(
            seq,
            video_count,
            audio_count,
            mic_count,
            video_bytes,
            audio_bytes,
        )?;

        let total_payload = video_bytes + audio_bytes + mic_bytes;
        let mdat_total = 8u32
            .checked_add(total_payload as u32)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "mdat size overflow"))?;
        let mut mdat_hdr = [0u8; 8];
        mdat_hdr[0..4].copy_from_slice(&mdat_total.to_be_bytes());
        mdat_hdr[4..8].copy_from_slice(b"mdat");

        let slices: [&[u8]; 5] = [
            &self.moof_buf[..moof_len],
            &mdat_hdr,
            &self.video_arena[..video_bytes],
            &self.audio_arena[..audio_bytes],
            &self.mic_arena[..mic_bytes],
        ];
        writev_all(self.fd, &slices)?;

        self.bytes_written += (moof_len + 8 + total_payload) as u64;
        self.fragments_flushed += 1;
        self.video_sample_count = 0;
        self.audio_sample_count = 0;
        self.mic_sample_count = 0;
        self.video_arena_len = 0;
        self.audio_arena_len = 0;
        self.mic_arena_len = 0;
        self.frag_start_dts = None;
        Ok(())
    }

    pub fn finish(&mut self) -> io::Result<()> {
        if self.closed {
            return Ok(());
        }
        let flush_res = self.flush();
        self.closed = true;
        let rc = unsafe { sys::close(self.fd) };
        self.fd = -1;
        flush_res?;
        if rc < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    fn write_single_oversized_video(
        &mut self,
        meta: VideoSampleMeta,
        data: &[u8],
    ) -> io::Result<()> {
        self.video_samples[0] = meta;
        let seq = self.seq_number;
        self.seq_number = self.seq_number.wrapping_add(1);
        let moof_len = self.build_moof_in_place(seq, 1, 0, 0, data.len(), 0)?;

        let mdat_total = 8u32
            .checked_add(data.len() as u32)
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "mdat size overflow"))?;
        let mut mdat_hdr = [0u8; 8];
        mdat_hdr[0..4].copy_from_slice(&mdat_total.to_be_bytes());
        mdat_hdr[4..8].copy_from_slice(b"mdat");

        let slices: [&[u8]; 3] = [&self.moof_buf[..moof_len], &mdat_hdr, data];
        writev_all(self.fd, &slices)?;
        self.bytes_written += (moof_len + 8 + data.len()) as u64;
        self.fragments_flushed += 1;
        Ok(())
    }

    fn ensure_header_written(&mut self) -> io::Result<()> {
        if self.header_written {
            return Ok(());
        }
        if self.video_cfg_len == 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "video codec config (hvcC/avcC) must be set before flushing",
            ));
        }

        let mut w = SliceWriter::new(&mut self.moof_buf[..]);
        write_ftyp(&mut w, self.config.video_codec)?;
        write_moov(
            &mut w,
            &self.config,
            &self.video_cfg[..self.video_cfg_len],
            &self.audio_cfg[..self.audio_cfg_len],
            &self.mic_cfg[..self.mic_cfg_len],
        )?;
        let header_len = w.pos();
        writev_all(self.fd, &[&self.moof_buf[..header_len]])?;
        self.bytes_written += header_len as u64;
        self.header_written = true;
        Ok(())
    }

    fn build_moof_in_place(
        &mut self,
        seq: u32,
        video_count: usize,
        audio_count: usize,
        mic_count: usize,
        video_bytes: usize,
        audio_bytes: usize,
    ) -> io::Result<usize> {
        let mut w = SliceWriter::new(&mut self.moof_buf[..]);
        let moof_start = w.begin_box(*b"moof")?;

        let mfhd = w.begin_box(*b"mfhd")?;
        w.put_u32(0)?;
        w.put_u32(seq)?;
        w.end_box(mfhd);

        let mut video_data_offset_pos: Option<usize> = None;
        let mut audio_data_offset_pos: Option<usize> = None;
        let mut mic_data_offset_pos: Option<usize> = None;

        if video_count > 0 {
            let traf = w.begin_box(*b"traf")?;
            let tfhd = w.begin_box(*b"tfhd")?;
            w.put_u32(0x0002_0000)?;
            w.put_u32(1)?;
            w.end_box(tfhd);

            let tfdt = w.begin_box(*b"tfdt")?;
            w.put_u32(0x0100_0000)?;
            w.put_u64(self.video_samples[0].dts)?;
            w.end_box(tfdt);

            let has_cts = self.video_samples[..video_count]
                .iter()
                .any(|s| s.cts_offset != 0);
            let trun_flags: u32 = if has_cts { 0x0000_0F01 } else { 0x0000_0701 };
            let trun_ver: u32 = if has_cts { 0x0100_0000 } else { 0 };

            let trun = w.begin_box(*b"trun")?;
            w.put_u32(trun_ver | trun_flags)?;
            w.put_u32(video_count as u32)?;
            video_data_offset_pos = Some(w.pos());
            w.put_u32(0)?;

            let stride = if has_cts { 4 } else { 3 };
            let word_count = video_count * stride;
            for i in 0..video_count {
                let s = self.video_samples[i];
                let base = i * stride;
                self.trun_words[base] = s.duration;
                self.trun_words[base + 1] = s.size;
                self.trun_words[base + 2] = s.flags;
                if has_cts {
                    self.trun_words[base + 3] = s.cts_offset as u32;
                }
            }
            let dst = w.reserve_mut(word_count * 4)?;
            pack_be32_slice(&self.trun_words[..word_count], dst);
            w.end_box(trun);
            w.end_box(traf);
        }

        if audio_count > 0 {
            let traf = w.begin_box(*b"traf")?;
            let tfhd = w.begin_box(*b"tfhd")?;
            w.put_u32(0x0002_0000)?;
            w.put_u32(2)?;
            w.end_box(tfhd);

            let tfdt = w.begin_box(*b"tfdt")?;
            w.put_u32(0x0100_0000)?;
            w.put_u64(self.audio_samples[0].pts)?;
            w.end_box(tfdt);

            let trun = w.begin_box(*b"trun")?;
            w.put_u32(0x0000_0301)?;
            w.put_u32(audio_count as u32)?;
            audio_data_offset_pos = Some(w.pos());
            w.put_u32(0)?;

            let word_count = audio_count * 2;
            for i in 0..audio_count {
                let s = self.audio_samples[i];
                let base = i * 2;
                self.trun_words[base] = s.duration;
                self.trun_words[base + 1] = s.size;
            }
            let dst = w.reserve_mut(word_count * 4)?;
            pack_be32_slice(&self.trun_words[..word_count], dst);
            w.end_box(trun);
            w.end_box(traf);
        }

        if mic_count > 0 {
            let mic_track_id = if self.config.has_audio { 3 } else { 2 };
            let traf = w.begin_box(*b"traf")?;
            let tfhd = w.begin_box(*b"tfhd")?;
            w.put_u32(0x0002_0000)?;
            w.put_u32(mic_track_id)?;
            w.end_box(tfhd);

            let tfdt = w.begin_box(*b"tfdt")?;
            w.put_u32(0x0100_0000)?;
            w.put_u64(self.mic_samples[0].pts)?;
            w.end_box(tfdt);

            let trun = w.begin_box(*b"trun")?;
            w.put_u32(0x0000_0301)?;
            w.put_u32(mic_count as u32)?;
            mic_data_offset_pos = Some(w.pos());
            w.put_u32(0)?;

            let word_count = mic_count * 2;
            for i in 0..mic_count {
                let s = self.mic_samples[i];
                let base = i * 2;
                self.trun_words[base] = s.duration;
                self.trun_words[base + 1] = s.size;
            }
            let dst = w.reserve_mut(word_count * 4)?;
            pack_be32_slice(&self.trun_words[..word_count], dst);
            w.end_box(trun);
            w.end_box(traf);
        }

        w.end_box(moof_start);
        let moof_len = w.pos();

        if let Some(pos) = video_data_offset_pos {
            w.patch_u32(pos, (moof_len + 8) as u32);
        }
        if let Some(pos) = audio_data_offset_pos {
            w.patch_u32(pos, (moof_len + 8 + video_bytes) as u32);
        }
        if let Some(pos) = mic_data_offset_pos {
            w.patch_u32(pos, (moof_len + 8 + video_bytes + audio_bytes) as u32);
        }
        Ok(moof_len)
    }
}

impl Drop for FragmentedMuxer {
    fn drop(&mut self) {
        if !self.closed && self.fd >= 0 {
            let _ = self.finish();
        }
    }
}

#[inline]
fn sample_flags(is_keyframe: bool) -> u32 {
    if is_keyframe {
        0x0200_0000
    } else {
        0x0101_0000
    }
}

struct SliceWriter<'a> {
    buf: &'a mut [u8],
    pos: usize,
}

impl<'a> SliceWriter<'a> {
    fn new(buf: &'a mut [u8]) -> Self {
        Self { buf, pos: 0 }
    }
    fn pos(&self) -> usize {
        self.pos
    }
    fn reserve_mut(&mut self, len: usize) -> io::Result<&mut [u8]> {
        let end = self
            .pos
            .checked_add(len)
            .filter(|&e| e <= self.buf.len())
            .ok_or_else(|| io::Error::new(io::ErrorKind::WriteZero, "box arena overflow"))?;
        let start = self.pos;
        self.pos = end;
        Ok(&mut self.buf[start..end])
    }
    fn put_bytes(&mut self, src: &[u8]) -> io::Result<()> {
        self.reserve_mut(src.len())?.copy_from_slice(src);
        Ok(())
    }
    fn put_zeros(&mut self, len: usize) -> io::Result<()> {
        self.reserve_mut(len)?.fill(0);
        Ok(())
    }
    fn put_u8(&mut self, v: u8) -> io::Result<()> {
        self.put_bytes(&[v])
    }
    fn put_u16(&mut self, v: u16) -> io::Result<()> {
        self.put_bytes(&v.to_be_bytes())
    }
    fn put_u32(&mut self, v: u32) -> io::Result<()> {
        self.put_bytes(&v.to_be_bytes())
    }
    fn put_i32(&mut self, v: i32) -> io::Result<()> {
        self.put_bytes(&v.to_be_bytes())
    }
    fn put_u64(&mut self, v: u64) -> io::Result<()> {
        self.put_bytes(&v.to_be_bytes())
    }
    fn begin_box(&mut self, fourcc: [u8; 4]) -> io::Result<usize> {
        let start = self.pos;
        self.put_u32(0)?;
        self.put_bytes(&fourcc)?;
        Ok(start)
    }
    fn end_box(&mut self, start: usize) {
        let size = (self.pos - start) as u32;
        self.patch_u32(start, size);
    }
    fn patch_u32(&mut self, pos: usize, val: u32) {
        self.buf[pos..pos + 4].copy_from_slice(&val.to_be_bytes());
    }
}

fn write_ftyp(w: &mut SliceWriter<'_>, codec: VideoCodec) -> io::Result<()> {
    let b = w.begin_box(*b"ftyp")?;
    w.put_bytes(b"isom")?;
    w.put_u32(0x0000_0200)?;
    w.put_bytes(b"isom")?;
    w.put_bytes(b"iso5")?;
    w.put_bytes(b"iso6")?;
    w.put_bytes(b"mp41")?;
    w.put_bytes(b"qt  ")?;
    match codec {
        VideoCodec::Hevc => w.put_bytes(b"hvc1")?,
        VideoCodec::H264 => w.put_bytes(b"avc1")?,
    }
    w.end_box(b);
    Ok(())
}

fn write_moov(
    w: &mut SliceWriter<'_>,
    cfg: &MuxerConfig,
    video_cfg: &[u8],
    audio_cfg: &[u8],
    mic_cfg: &[u8],
) -> io::Result<()> {
    let moov = w.begin_box(*b"moov")?;

    let mut next_track_id: u32 = 2;
    let audio_track_id = if cfg.has_audio {
        let id = next_track_id;
        next_track_id += 1;
        Some(id)
    } else {
        None
    };
    let mic_track_id = if cfg.has_mic {
        let id = next_track_id;
        next_track_id += 1;
        Some(id)
    } else {
        None
    };

    let mvhd = w.begin_box(*b"mvhd")?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.put_u32(cfg.video_timescale.max(1))?;
    w.put_u32(0)?;
    w.put_u32(0x0001_0000)?;
    w.put_u16(0x0100)?;
    w.put_zeros(10)?;
    write_unity_matrix(w)?;
    w.put_zeros(24)?;
    w.put_u32(next_track_id)?;
    w.end_box(mvhd);

    write_video_trak(w, cfg, video_cfg)?;
    if let Some(id) = audio_track_id {
        write_audio_trak(
            w,
            id,
            cfg.audio_sample_rate,
            cfg.audio_channels,
            audio_cfg,
            b"wrec audio\0",
        )?;
    }
    if let Some(id) = mic_track_id {
        write_audio_trak(
            w,
            id,
            cfg.mic_sample_rate,
            cfg.mic_channels,
            mic_cfg,
            b"wrec mic\0",
        )?;
    }

    let mvex = w.begin_box(*b"mvex")?;
    write_trex(w, 1)?;
    if let Some(id) = audio_track_id {
        write_trex(w, id)?;
    }
    if let Some(id) = mic_track_id {
        write_trex(w, id)?;
    }
    w.end_box(mvex);

    w.end_box(moov);
    Ok(())
}

fn write_video_trak(
    w: &mut SliceWriter<'_>,
    cfg: &MuxerConfig,
    video_cfg: &[u8],
) -> io::Result<()> {
    let trak = w.begin_box(*b"trak")?;

    let tkhd = w.begin_box(*b"tkhd")?;
    w.put_u32(0x0000_0003)?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.put_u32(1)?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.put_zeros(8)?;
    w.put_u16(0)?;
    w.put_u16(0)?;
    w.put_u16(0)?;
    w.put_u16(0)?;
    write_rotation_matrix(w, cfg.rotation_degrees)?;
    w.put_u32(cfg.width << 16)?;
    w.put_u32(cfg.height << 16)?;
    w.end_box(tkhd);

    let mdia = w.begin_box(*b"mdia")?;

    let mdhd = w.begin_box(*b"mdhd")?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.put_u32(cfg.video_timescale.max(1))?;
    w.put_u32(0)?;
    w.put_u16(0x55C4)?;
    w.put_u16(0)?;
    w.end_box(mdhd);

    let hdlr = w.begin_box(*b"hdlr")?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.put_bytes(b"vide")?;
    w.put_zeros(12)?;
    w.put_bytes(b"wrec video\0")?;
    w.end_box(hdlr);

    let minf = w.begin_box(*b"minf")?;
    let vmhd = w.begin_box(*b"vmhd")?;
    w.put_u32(0x0000_0001)?;
    w.put_zeros(8)?;
    w.end_box(vmhd);

    write_dinf(w)?;

    let stbl = w.begin_box(*b"stbl")?;
    let stsd = w.begin_box(*b"stsd")?;
    w.put_u32(0)?;
    w.put_u32(1)?;
    let (sample_fourcc, cfg_fourcc) = match cfg.video_codec {
        VideoCodec::Hevc => (*b"hvc1", *b"hvcC"),
        VideoCodec::H264 => (*b"avc1", *b"avcC"),
    };
    let entry = w.begin_box(sample_fourcc)?;
    w.put_zeros(6)?;
    w.put_u16(1)?;
    w.put_zeros(16)?;
    w.put_u16(cfg.width as u16)?;
    w.put_u16(cfg.height as u16)?;
    w.put_u32(0x0048_0000)?;
    w.put_u32(0x0048_0000)?;
    w.put_u32(0)?;
    w.put_u16(1)?;
    w.put_zeros(32)?;
    w.put_u16(0x0018)?;
    w.put_u16(0xFFFF)?;
    let cbox = w.begin_box(cfg_fourcc)?;
    w.put_bytes(video_cfg)?;
    w.end_box(cbox);
    w.end_box(entry);
    w.end_box(stsd);

    write_empty_sample_tables(w)?;
    w.end_box(stbl);
    w.end_box(minf);
    w.end_box(mdia);
    w.end_box(trak);
    Ok(())
}

fn write_audio_trak(
    w: &mut SliceWriter<'_>,
    track_id: u32,
    sample_rate: u32,
    channels: u16,
    audio_cfg: &[u8],
    handler_name: &[u8],
) -> io::Result<()> {
    let trak = w.begin_box(*b"trak")?;

    let tkhd = w.begin_box(*b"tkhd")?;
    w.put_u32(0x0000_0003)?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.put_u32(track_id)?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.put_zeros(8)?;
    w.put_u16(0)?;
    w.put_u16(0)?;
    w.put_u16(0x0100)?;
    w.put_u16(0)?;
    write_unity_matrix(w)?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.end_box(tkhd);

    let mdia = w.begin_box(*b"mdia")?;

    let mdhd = w.begin_box(*b"mdhd")?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.put_u32(sample_rate.max(1))?;
    w.put_u32(0)?;
    w.put_u16(0x55C4)?;
    w.put_u16(0)?;
    w.end_box(mdhd);

    let hdlr = w.begin_box(*b"hdlr")?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.put_bytes(b"soun")?;
    w.put_zeros(12)?;
    w.put_bytes(handler_name)?;
    w.end_box(hdlr);

    let minf = w.begin_box(*b"minf")?;
    let smhd = w.begin_box(*b"smhd")?;
    w.put_u32(0)?;
    w.put_zeros(4)?;
    w.end_box(smhd);

    write_dinf(w)?;

    let stbl = w.begin_box(*b"stbl")?;
    let stsd = w.begin_box(*b"stsd")?;
    w.put_u32(0)?;
    w.put_u32(1)?;
    let mp4a = w.begin_box(*b"mp4a")?;
    w.put_zeros(6)?;
    w.put_u16(1)?;
    w.put_zeros(8)?;
    w.put_u16(channels.max(1))?;
    w.put_u16(16)?;
    w.put_zeros(4)?;
    w.put_u32((sample_rate & 0xFFFF) << 16)?;
    write_esds(w, track_id as u16, audio_cfg)?;
    w.end_box(mp4a);
    w.end_box(stsd);

    write_empty_sample_tables(w)?;
    w.end_box(stbl);
    w.end_box(minf);
    w.end_box(mdia);
    w.end_box(trak);
    Ok(())
}

fn write_esds(w: &mut SliceWriter<'_>, es_id: u16, asc: &[u8]) -> io::Result<()> {
    let esds = w.begin_box(*b"esds")?;
    w.put_u32(0)?;

    let dsi_len = asc.len() as u8;
    let dcd_payload = 13 + 2 + dsi_len;
    let es_payload = 3 + 2 + dcd_payload + 3;

    w.put_u8(0x03)?;
    w.put_u8(es_payload)?;
    w.put_u16(es_id)?;
    w.put_u8(0x00)?;

    w.put_u8(0x04)?;
    w.put_u8(dcd_payload)?;
    w.put_u8(0x40)?;
    w.put_u8(0x15)?;
    w.put_bytes(&[0x00, 0x18, 0x00])?;
    w.put_u32(128_000)?;
    w.put_u32(128_000)?;

    w.put_u8(0x05)?;
    w.put_u8(dsi_len)?;
    w.put_bytes(asc)?;

    w.put_u8(0x06)?;
    w.put_u8(0x01)?;
    w.put_u8(0x02)?;

    w.end_box(esds);
    Ok(())
}

fn write_dinf(w: &mut SliceWriter<'_>) -> io::Result<()> {
    let dinf = w.begin_box(*b"dinf")?;
    let dref = w.begin_box(*b"dref")?;
    w.put_u32(0)?;
    w.put_u32(1)?;
    let url = w.begin_box(*b"url ")?;
    w.put_u32(0x0000_0001)?;
    w.end_box(url);
    w.end_box(dref);
    w.end_box(dinf);
    Ok(())
}

fn write_empty_sample_tables(w: &mut SliceWriter<'_>) -> io::Result<()> {
    for fourcc in [*b"stts", *b"stsc", *b"stco"] {
        let b = w.begin_box(fourcc)?;
        w.put_u32(0)?;
        w.put_u32(0)?;
        w.end_box(b);
    }
    let stsz = w.begin_box(*b"stsz")?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.end_box(stsz);
    Ok(())
}

fn write_trex(w: &mut SliceWriter<'_>, track_id: u32) -> io::Result<()> {
    let trex = w.begin_box(*b"trex")?;
    w.put_u32(0)?;
    w.put_u32(track_id)?;
    w.put_u32(1)?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.put_u32(0)?;
    w.end_box(trex);
    Ok(())
}

fn write_unity_matrix(w: &mut SliceWriter<'_>) -> io::Result<()> {
    write_rotation_matrix(w, 0)
}

fn write_rotation_matrix(w: &mut SliceWriter<'_>, degrees: i16) -> io::Result<()> {
    const ONE: i32 = 0x0001_0000;
    const NEG: i32 = -0x0001_0000;
    let norm = degrees.rem_euclid(360);
    let (a, b, c, d) = match norm {
        90 => (0, ONE, NEG, 0),
        180 => (NEG, 0, 0, NEG),
        270 => (0, NEG, ONE, 0),
        _ => (ONE, 0, 0, ONE),
    };
    w.put_i32(a)?;
    w.put_i32(b)?;
    w.put_i32(0)?;
    w.put_i32(c)?;
    w.put_i32(d)?;
    w.put_i32(0)?;
    w.put_i32(0)?;
    w.put_i32(0)?;
    w.put_i32(0x4000_0000)?;
    Ok(())
}

fn synthesize_aac_lc_asc(sample_rate: u32, channels: u16, out: &mut [u8]) -> usize {
    let freq_idx: u8 = match sample_rate {
        96_000 => 0,
        88_200 => 1,
        64_000 => 2,
        48_000 => 3,
        44_100 => 4,
        32_000 => 5,
        24_000 => 6,
        22_050 => 7,
        16_000 => 8,
        12_000 => 9,
        11_025 => 10,
        8_000 => 11,
        _ => 3,
    };
    let ch = (channels.min(7) as u8) & 0x0F;
    out[0] = (2u8 << 3) | (freq_idx >> 1);
    out[1] = ((freq_idx & 0x01) << 7) | (ch << 3);
    2
}

fn writev_all(fd: c_int, slices: &[&[u8]]) -> io::Result<()> {
    let mut iovs: [sys::IoVec; 5] = [sys::IoVec {
        iov_base: core::ptr::null_mut(),
        iov_len: 0,
    }; 5];
    let mut count = 0usize;
    for s in slices {
        if !s.is_empty() {
            iovs[count] = sys::IoVec {
                iov_base: s.as_ptr() as *mut c_void,
                iov_len: s.len(),
            };
            count += 1;
        }
    }
    let mut idx = 0usize;
    while idx < count {
        let written = unsafe { sys::writev(fd, iovs.as_ptr().add(idx), (count - idx) as c_int) };
        if written < 0 {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(err);
        }
        if written == 0 {
            return Err(io::Error::new(
                io::ErrorKind::WriteZero,
                "writev returned 0",
            ));
        }
        let mut remaining = written as usize;
        while idx < count && remaining >= iovs[idx].iov_len {
            remaining -= iovs[idx].iov_len;
            idx += 1;
        }
        if idx < count && remaining > 0 {
            iovs[idx].iov_base =
                unsafe { (iovs[idx].iov_base as *mut u8).add(remaining) } as *mut c_void;
            iovs[idx].iov_len -= remaining;
        }
    }
    Ok(())
}
