use std::alloc::{GlobalAlloc, Layout, System};
use std::process::Command;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use wrec_muxer::{FragmentedMuxer, MuxerConfig, VideoCodec};

struct CountingAlloc;

static TRACKING: AtomicBool = AtomicBool::new(false);
static ALLOC_COUNT: AtomicUsize = AtomicUsize::new(0);

unsafe impl GlobalAlloc for CountingAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        if TRACKING.load(Ordering::Relaxed) {
            ALLOC_COUNT.fetch_add(1, Ordering::Relaxed);
        }
        System.alloc(layout)
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        System.dealloc(ptr, layout)
    }
}

#[global_allocator]
static GLOBAL: CountingAlloc = CountingAlloc;

/// Minimal valid avcC box payload (Baseline Profile 3.1, 640x480 SPS + PPS).
const SAMPLE_AVCC: &[u8] = &[
    0x01, 0x42, 0xC0, 0x1E, 0xFF, 0xE1, 0x00, 0x17, 0x67, 0x42, 0xC0, 0x1E, 0xD9, 0x00, 0xA0, 0x47,
    0xFE, 0xC8, 0x00, 0x00, 0x03, 0x00, 0x08, 0x00, 0x00, 0x03, 0x01, 0xE0, 0x78, 0xB1, 0x75, 0x01,
    0x00, 0x04, 0x68, 0xCE, 0x3C, 0x80,
];

fn make_avcc_nal(nal_header: u8, payload_len: usize) -> Vec<u8> {
    let mut out = Vec::with_capacity(4 + 1 + payload_len);
    let len = (1 + payload_len) as u32;
    out.extend_from_slice(&len.to_be_bytes());
    out.push(nal_header);
    out.resize(4 + 1 + payload_len, 0xAA);
    out
}

#[test]
fn hot_loop_performs_literally_zero_heap_allocations() {
    let path =
        std::env::temp_dir().join(format!("wrec-muxer-zero-alloc-{}.mov", std::process::id()));
    let mut muxer = FragmentedMuxer::create(
        &path,
        MuxerConfig {
            width: 1920,
            height: 1080,
            video_timescale: 90_000,
            video_codec: VideoCodec::H264,
            rotation_degrees: 90,
            has_audio: true,
            audio_sample_rate: 48_000,
            audio_channels: 2,
            has_mic: true,
            mic_sample_rate: 48_000,
            mic_channels: 1,
            fragment_duration_ms: 1_000,
        },
    )
    .expect("create muxer");

    muxer.set_video_config(SAMPLE_AVCC).expect("set avcC");

    // Pre-build sample slices outside the hot loop.
    let keyframe = make_avcc_nal(0x65, 2400);
    let pframe = make_avcc_nal(0x41, 600);
    let aac_frame = [0x21u8; 160];

    ALLOC_COUNT.store(0, Ordering::SeqCst);
    TRACKING.store(true, Ordering::SeqCst);

    for i in 0..180i64 {
        let is_key = i % 60 == 0;
        let payload = if is_key { &keyframe } else { &pframe };
        let pts = i * 1500; // 60 fps @ 90kHz
        muxer
            .write_video(payload, pts, pts, 1500, is_key)
            .expect("write_video");
        muxer
            .write_audio(&aac_frame, i * 1024, 1024)
            .expect("write_audio");
        muxer
            .write_mic(&aac_frame[..96], i * 1024, 1024)
            .expect("write_mic");
    }
    muxer.flush().expect("flush");

    TRACKING.store(false, Ordering::SeqCst);
    let allocs = ALLOC_COUNT.load(Ordering::SeqCst);
    muxer.finish().expect("finish");

    let stats = muxer.stats();
    assert_eq!(
        allocs, 0,
        "hot loop must perform 0 heap allocations, saw {allocs}"
    );
    assert_eq!(stats.video_frames, 180);
    assert_eq!(stats.audio_packets, 180);
    assert_eq!(stats.mic_packets, 180);
    assert!(
        stats.fragments_flushed >= 3,
        "expected >= 3 fragments, got {}",
        stats.fragments_flushed
    );
    assert!(
        stats.arena_capacity_bytes < 820_000,
        "arena must stay well under 1 MB, got {} bytes",
        stats.arena_capacity_bytes
    );

    // Verify ffprobe parses the fragmented MOV cleanly (if installed).
    if let Ok(output) = Command::new("ffprobe")
        .args([
            "-v",
            "error",
            "-show_entries",
            "stream=codec_type,codec_name,width,height",
            "-of",
            "default=noprint_wrappers=1",
        ])
        .arg(&path)
        .output()
    {
        let stdout = String::from_utf8_lossy(&output.stdout);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            output.status.success(),
            "ffprobe failed: stdout={stdout} stderr={stderr}"
        );
        assert!(stdout.contains("codec_type=video"), "stdout={stdout}");
        assert!(stdout.contains("codec_name=h264"), "stdout={stdout}");
        assert!(stdout.contains("codec_type=audio"), "stdout={stdout}");
        assert!(stdout.contains("codec_name=aac"), "stdout={stdout}");

        // Crash-recovery test: chop off last 500 bytes (simulating mid-write SIGKILL)
        // and verify ffprobe STILL reads prior committed fragments.
        let raw = std::fs::read(&path).expect("read mov");
        let truncated_path =
            std::env::temp_dir().join(format!("wrec-muxer-truncated-{}.mov", std::process::id()));
        std::fs::write(&truncated_path, &raw[..raw.len() - 500]).expect("write truncated");
        let trunc_out = Command::new("ffprobe")
            .args([
                "-v",
                "error",
                "-show_entries",
                "stream=codec_type,codec_name",
                "-of",
                "default=noprint_wrappers=1",
            ])
            .arg(&truncated_path)
            .output()
            .expect("ffprobe truncated");
        let t_stdout = String::from_utf8_lossy(&trunc_out.stdout);
        assert!(
            t_stdout.contains("codec_type=video") && t_stdout.contains("codec_type=audio"),
            "truncated fMP4 must stay readable: {t_stdout}"
        );
        let _ = std::fs::remove_file(&truncated_path);
    }

    let _ = std::fs::remove_file(&path);
}
