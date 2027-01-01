#ifndef WREC_CAPTURE_H
#define WREC_CAPTURE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct WrecSession WrecSession;

typedef enum {
    WREC_PERM_MISSING = 0,
    WREC_PERM_GRANTED = 1,
    WREC_PERM_UNKNOWN = 2,
} WrecPermStatus;

typedef enum {
    WREC_TARGET_DISPLAY = 0,
    WREC_TARGET_WINDOW = 1,
} WrecTargetKind;

typedef void (*WrecTargetCb)(void *ctx, WrecTargetKind kind, uint64_t id, const char *name);

typedef struct {
    const char *output_path;
    uint32_t fps;
    bool include_cursor;
    bool is_window;
    uint32_t target_id;
    bool is_hevc;          /* true = hevc, false = h264 */
    int quality_tier;      /* 0 = efficient, 1 = balanced, 2 = high */
    int resolution_tier;   /* 0 = native, 1 = 720p, 2 = 1080p, 3 = 2k, 4 = 4k */
    bool include_system_audio;
    bool hide_wrec;
    bool include_microphone;
} WrecStartConfig;

typedef struct {
    void *ctx;
    void (*on_started)(void *ctx, int64_t native_w, int64_t native_h, int64_t out_w, int64_t out_h);
    void (*on_metrics)(void *ctx, uint64_t elapsed_secs, uint64_t output_bytes, uint64_t frames, uint64_t dropped);
    void (*on_log)(void *ctx, const char *message);
    void (*on_failed)(void *ctx, const char *message);
    void (*on_external_stop)(void *ctx, bool user_stopped, const char *message);
} WrecCallbacks;

WrecPermStatus wrec_screen_permission_status(void);
WrecPermStatus wrec_request_screen_permission(void);
WrecPermStatus wrec_mic_permission_status(void);
WrecPermStatus wrec_request_mic_permission(void);
void wrec_post_distributed_notification(const char *name);

/*
 * Lists displays and on-screen layer-0 windows directly from WindowServer
 * shared memory (CGGetActiveDisplayList + CGWindowListCopyWindowInfo) in
 * ~1.5 ms with zero subprocess spawns.
 * Returns 0 on success, 77 (EX_NOPERM) if screen recording permission is
 * missing, or -1 on error.
 */
int wrec_list_targets(WrecTargetCb cb, void *ctx, char *err_buf, size_t err_cap);

/*
 * Starts an in-process hardware-accelerated capture session:
 * SCStream (zero-copy IOSurface NV12) -> VTCompressionSession -> fMP4/MOV.
 * Zero AppKit, zero Swift runtime, zero AVAssetWriter, zero subprocesses.
 */
WrecSession *wrec_start_recording(
    const WrecStartConfig *cfg,
    const WrecCallbacks *cbs,
    char *err_buf,
    size_t err_cap
);

int wrec_pause_recording(WrecSession *session);
int wrec_resume_recording(WrecSession *session);
int wrec_stop_recording(WrecSession *session, char *err_buf, size_t err_cap);

#ifdef __cplusplus
}
#endif

#endif /* WREC_CAPTURE_H */
