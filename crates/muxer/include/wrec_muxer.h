#ifndef WREC_MUXER_H
#define WREC_MUXER_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct WrecMuxer WrecMuxer;

typedef enum WrecVideoCodec {
    WREC_VIDEO_CODEC_HEVC = 0,
    WREC_VIDEO_CODEC_H264 = 1,
} WrecVideoCodec;

typedef struct WrecMuxerConfig {
    uint32_t width;
    uint32_t height;
    uint32_t video_timescale;      /* e.g. 90000 */
    WrecVideoCodec video_codec;
    int16_t rotation_degrees;      /* 0, 90, 180, 270 -> tkhd matrix */
    bool has_audio;                /* track 2: system / app audio */
    uint32_t audio_sample_rate;    /* e.g. 48000 */
    uint16_t audio_channels;       /* e.g. 2 */
    bool has_mic;                  /* track 3: optional separate microphone track */
    uint32_t mic_sample_rate;      /* e.g. 48000 */
    uint16_t mic_channels;         /* e.g. 1 */
    uint32_t fragment_duration_ms; /* e.g. 2000 */
} WrecMuxerConfig;

typedef struct WrecMuxerStats {
    uint64_t bytes_written;
    uint64_t video_frames;
    uint64_t audio_packets;
    uint64_t mic_packets;
    uint64_t fragments_flushed;
    uint64_t arena_capacity_bytes;
} WrecMuxerStats;

WrecMuxer *wrec_muxer_create(const char *path, const WrecMuxerConfig *config);
int32_t wrec_muxer_set_video_config(WrecMuxer *muxer, const uint8_t *data, size_t len);
int32_t wrec_muxer_set_audio_config(WrecMuxer *muxer, const uint8_t *data, size_t len);
int32_t wrec_muxer_set_mic_config(WrecMuxer *muxer, const uint8_t *data, size_t len);

int32_t wrec_muxer_write_video(
    WrecMuxer *muxer,
    const uint8_t *data,
    size_t len,
    int64_t pts,
    int64_t dts,
    uint32_t duration,
    bool is_keyframe
);

int32_t wrec_muxer_write_audio(
    WrecMuxer *muxer,
    const uint8_t *data,
    size_t len,
    int64_t pts,
    uint32_t duration
);

int32_t wrec_muxer_write_mic(
    WrecMuxer *muxer,
    const uint8_t *data,
    size_t len,
    int64_t pts,
    uint32_t duration
);

int32_t wrec_muxer_flush(WrecMuxer *muxer);
void wrec_muxer_stats(const WrecMuxer *muxer, WrecMuxerStats *out);
int32_t wrec_muxer_finish(WrecMuxer *muxer);

#ifdef __cplusplus
}
#endif

#endif /* WREC_MUXER_H */
