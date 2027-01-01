#ifndef WREC_FMP4_H
#define WREC_FMP4_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define WREC_VIDEO_TIMESCALE 90000U
#define WREC_AUDIO_TIMESCALE 48000U

typedef struct WrecFmp4Muxer WrecFmp4Muxer;

typedef struct {
    const char *output_path;
    uint32_t width;
    uint32_t height;
    uint32_t fps;
    bool is_hevc; /* true = hvc1, false = avc1 */
    bool has_system_audio;
    bool has_mic_audio;
} WrecFmp4Config;

WrecFmp4Muxer *wrec_fmp4_open(const WrecFmp4Config *cfg, char *err_buf, size_t err_cap);

/*
 * Must be called once when the first video keyframe arrives with the raw
 * `hvcC` or `avcC` atom payload (from CMVideoFormatDescription). Writes
 * `ftyp` + `moov` immediately.
 */
int wrec_fmp4_write_header(
    WrecFmp4Muxer *m,
    const uint8_t *codec_config,
    size_t codec_config_len,
    char *err_buf,
    size_t err_cap
);

/*
 * Appends one encoded video access unit (AVCC/HVCC length-prefixed NALs).
 * `pts_ticks` is in WREC_VIDEO_TIMESCALE (90000 Hz) relative to first frame = 0.
 * Flushes the previous fragment via a single `writev()` when a new keyframe
 * arrives (crash-safe every GOP ~2s with exact per-frame durations).
 */
int wrec_fmp4_append_video(
    WrecFmp4Muxer *m,
    const uint8_t *data,
    size_t len,
    int64_t pts_ticks,
    bool is_keyframe,
    char *err_buf,
    size_t err_cap
);

/*
 * Appends one raw AAC-LC access unit (1024 PCM frames at 48 kHz).
 * `track_index`: 0 = system audio (stereo), 1 = microphone (mono).
 */
int wrec_fmp4_append_audio(
    WrecFmp4Muxer *m,
    int track_index,
    const uint8_t *data,
    size_t len,
    int64_t pts_ticks,
    uint32_t duration_ticks,
    char *err_buf,
    size_t err_cap
);

/*
 * Flushes final fragment, extends trailing static-screen video duration to
 * `end_video_pts_ticks` (pass 0 to keep nominal last-frame duration), patches
 * exact durations via pwrite(), and closes fd.
 */
int wrec_fmp4_finalize(WrecFmp4Muxer *m, int64_t end_video_pts_ticks, char *err_buf, size_t err_cap);

void wrec_fmp4_destroy(WrecFmp4Muxer *m);

/* Lock-free atomic stats (zero syscalls). */
uint64_t wrec_fmp4_bytes_written(const WrecFmp4Muxer *m);
uint64_t wrec_fmp4_video_frames(const WrecFmp4Muxer *m);
bool wrec_fmp4_header_written(const WrecFmp4Muxer *m);

#ifdef __cplusplus
}
#endif

#endif /* WREC_FMP4_H */
