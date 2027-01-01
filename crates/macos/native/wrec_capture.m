#import "wrec_capture.h"
#import "wrec_arm64.h"
#import "wrec_fmp4.h"

#import <AudioToolbox/AudioToolbox.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>

#import <dispatch/dispatch.h>
#import <dlfcn.h>
#import <malloc/malloc.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <stdatomic.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

/* Lazy framework loaders so AVFoundation & AudioToolbox never touch RSS
 * unless system audio or microphone capture is actually requested. */
typedef OSStatus (*WrecAudioConverterNewFn)(
    const AudioStreamBasicDescription *,
    const AudioStreamBasicDescription *,
    AudioConverterRef *
);
typedef OSStatus (*WrecAudioConverterSetPropFn)(
    AudioConverterRef, AudioConverterPropertyID, UInt32, const void *
);
typedef OSStatus (*WrecAudioConverterFillFn)(
    AudioConverterRef,
    AudioConverterComplexInputDataProc,
    void *,
    UInt32 *,
    AudioBufferList *,
    AudioStreamPacketDescription *
);
typedef OSStatus (*WrecAudioConverterDisposeFn)(AudioConverterRef);

static struct {
    dispatch_once_t once;
    WrecAudioConverterNewFn create;
    WrecAudioConverterSetPropFn set_prop;
    WrecAudioConverterFillFn fill;
    WrecAudioConverterDisposeFn dispose;
} g_at;

static bool ensure_audiotoolbox(void) {
    dispatch_once(&g_at.once, ^{
        void *h = dlopen("/System/Library/Frameworks/AudioToolbox.framework/AudioToolbox", RTLD_LAZY);
        if (!h) return;
        g_at.create = (WrecAudioConverterNewFn)dlsym(h, "AudioConverterNew");
        g_at.set_prop = (WrecAudioConverterSetPropFn)dlsym(h, "AudioConverterSetProperty");
        g_at.fill = (WrecAudioConverterFillFn)dlsym(h, "AudioConverterFillComplexBuffer");
        g_at.dispose = (WrecAudioConverterDisposeFn)dlsym(h, "AudioConverterDispose");
    });
    return g_at.create && g_at.set_prop && g_at.fill && g_at.dispose;
}

static Class ensure_avcapture_device_class(void) {
    static dispatch_once_t once;
    static Class cls = Nil;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY);
        cls = objc_getClass("AVCaptureDevice");
    });
    return cls;
}

/*
 * wrec in-process native capture engine (macOS 15+ Apple Silicon).
 *
 * Compiled with -O3 -fno-objc-arc:
 * - Zero Swift runtime, zero AppKit (NSApplication is never loaded -> ~18 MB RSS saved).
 * - Zero AVAssetWriter (~12 MB RSS saved).
 * - Direct SCStream (IOSurface-backed NV12 CVPixelBuffer) -> VTCompressionSession
 *   (hardware Media Engine) -> zero-copy writev() fragmented MP4/MOV muxer.
 * - Separate video and audio DispatchQueues so audio AAC conversion never blocks video.
 * - Inline ARM64 CNTVCT_EL0 cycle counter tracks per-frame hot-path latency in nanoseconds.
 */

#define WREC_EX_NOPERM 77

static inline int even_dimension(int v) {
    int e = v - (v % 2);
    return e > 2 ? e : 2;
}

static void compute_output_size(int native_w, int native_h, int res_tier, int *out_w, int *out_h) {
    int max_w = 0, max_h = 0;
    switch (res_tier) {
        case 1: max_w = 1280; max_h = 720;  break; /* 720p */
        case 2: max_w = 1920; max_h = 1080; break; /* 1080p */
        case 3: max_w = 2560; max_h = 1440; break; /* 2k */
        case 4: max_w = 3840; max_h = 2160; break; /* 4k */
        default:
            *out_w = even_dimension(native_w);
            *out_h = even_dimension(native_h);
            return;
    }
    double sx = (double)max_w / (double)(native_w > 0 ? native_w : 1);
    double sy = (double)max_h / (double)(native_h > 0 ? native_h : 1);
    double s = sx < sy ? sx : sy;
    if (s > 1.0) s = 1.0;
    *out_w = even_dimension((int)((double)native_w * s + 0.5));
    *out_h = even_dimension((int)((double)native_h * s + 0.5));
}

static int compute_target_bitrate(int width, int height, uint32_t fps, int quality_tier, bool is_hevc) {
    double pixels_per_sec = (double)width * (double)height * (double)fps;
    double bpp = 0.07;
    if (quality_tier == 0) bpp = 0.045;
    else if (quality_tier == 2) bpp = 0.105;
    double codec_scale = is_hevc ? 1.0 : 1.35;
    int br = (int)(pixels_per_sec * bpp * codec_scale);
    return br > 1500000 ? br : 1500000;
}

static bool is_wrec_app_name(NSString *name, NSString *bundleId, pid_t ownerPid, pid_t selfPid) {
    if (ownerPid == selfPid) return true;
    if (bundleId && [bundleId hasPrefix:@"app.wrec"]) return true;
    if (name) {
        NSString *lower = [name lowercaseString];
        if ([lower isEqualToString:@"wrec"] ||
            [lower isEqualToString:@"wrec dev"] ||
            [lower isEqualToString:@"wrec nightly"] ||
            [lower isEqualToString:@"wrec-app"]) {
            return true;
        }
    }
    return false;
}

/* ---- Direct in-process TCC & distributed notifications (microseconds) ---- */

WrecPermStatus wrec_screen_permission_status(void) {
    return CGPreflightScreenCaptureAccess() ? WREC_PERM_GRANTED : WREC_PERM_MISSING;
}

WrecPermStatus wrec_request_screen_permission(void) {
    return CGRequestScreenCaptureAccess() ? WREC_PERM_GRANTED : WREC_PERM_MISSING;
}

WrecPermStatus wrec_mic_permission_status(void) {
    Class cls = ensure_avcapture_device_class();
    if (!cls) return WREC_PERM_MISSING;
    /* AVAuthorizationStatusAuthorized == 3, AVMediaTypeAudio == @"soun" */
    NSInteger st = ((NSInteger (*)(id, SEL, NSString *))objc_msgSend)(
        cls, sel_registerName("authorizationStatusForMediaType:"), @"soun");
    return (st == 3) ? WREC_PERM_GRANTED : WREC_PERM_MISSING;
}

WrecPermStatus wrec_request_mic_permission(void) {
    Class cls = ensure_avcapture_device_class();
    if (!cls) return WREC_PERM_MISSING;
    NSInteger st = ((NSInteger (*)(id, SEL, NSString *))objc_msgSend)(
        cls, sel_registerName("authorizationStatusForMediaType:"), @"soun");
    if (st == 3) return WREC_PERM_GRANTED; /* Authorized */
    if (st != 0) return WREC_PERM_MISSING; /* NotDetermined == 0 */

    __block BOOL granted = NO;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    void (^handler)(BOOL) = ^(BOOL ok) {
        granted = ok;
        dispatch_semaphore_signal(sem);
    };
    ((void (*)(id, SEL, NSString *, void (^)(BOOL)))objc_msgSend)(
        cls, sel_registerName("requestAccessForMediaType:completionHandler:"), @"soun", handler);
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    dispatch_release(sem);
    return granted ? WREC_PERM_GRANTED : WREC_PERM_MISSING;
}

void wrec_post_distributed_notification(const char *name) {
    if (!name) return;
    CFNotificationCenterRef center = CFNotificationCenterGetDistributedCenter();
    if (!center) return;
    CFStringRef cfName = CFStringCreateWithCString(kCFAllocatorDefault, name, kCFStringEncodingUTF8);
    if (!cfName) return;
    CFNotificationCenterPostNotification(center, cfName, NULL, NULL, true);
    CFRelease(cfName);
}

/*
 * Ultra-fast target discovery reading directly from WindowServer (~1-2 ms vs
 * ~300 ms XPC + Swift subprocess). Returns displays first, then normal layer-0
 * windows >= 64x64 formatted as "App — Title".
 */
int wrec_list_targets(WrecTargetCb cb, void *ctx, char *err_buf, size_t err_cap) {
    if (!CGPreflightScreenCaptureAccess()) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "Screen Recording access is required");
        return WREC_EX_NOPERM;
    }

    @autoreleasepool {
        CGDirectDisplayID displays[32];
        uint32_t display_count = 0;
        if (CGGetActiveDisplayList(32, displays, &display_count) == kCGErrorSuccess) {
            char name_buf[64];
            for (uint32_t i = 0; i < display_count; i++) {
                snprintf(name_buf, sizeof(name_buf), "Display %u", displays[i]);
                if (cb) cb(ctx, WREC_TARGET_DISPLAY, (uint64_t)displays[i], name_buf);
            }
        }

        CFArrayRef winList = CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
            kCGNullWindowID
        );
        if (!winList) {
            return 0;
        }

        pid_t selfPid = getpid();
        CFIndex count = CFArrayGetCount(winList);
        for (CFIndex i = 0; i < count; i++) {
            NSDictionary *info = (NSDictionary *)CFArrayGetValueAtIndex(winList, i);
            NSNumber *layerNum = info[(id)kCGWindowLayer];
            if (!layerNum || [layerNum intValue] != 0) continue;

            NSDictionary *boundsDict = info[(id)kCGWindowBounds];
            CGRect bounds = CGRectZero;
            if (!boundsDict || !CGRectMakeWithDictionaryRepresentation((CFDictionaryRef)boundsDict, &bounds)) {
                continue;
            }
            if (bounds.size.width < 64.0 || bounds.size.height < 64.0) continue;

            pid_t ownerPid = (pid_t)[info[(id)kCGWindowOwnerPID] intValue];
            NSString *appName = info[(id)kCGWindowOwnerName] ?: @"";
            if (is_wrec_app_name(appName, nil, ownerPid, selfPid)) continue;

            NSNumber *winIdNum = info[(id)kCGWindowNumber];
            if (!winIdNum) continue;

            NSString *title = info[(id)kCGWindowName] ?: @"";
            appName = [appName stringByReplacingOccurrencesOfString:@"\t" withString:@" "];
            title = [title stringByReplacingOccurrencesOfString:@"\t" withString:@" "];

            NSString *combined = nil;
            if (appName.length > 0 && title.length > 0) {
                combined = [NSString stringWithFormat:@"%@ — %@", appName, title];
            } else if (appName.length > 0) {
                combined = appName;
            } else if (title.length > 0) {
                combined = title;
            } else {
                continue;
            }

            if (cb) {
                cb(ctx, WREC_TARGET_WINDOW, [winIdNum unsignedLongLongValue], [combined UTF8String]);
            }
        }

        CFRelease(winList);
    }

    return 0;
}

/* ---- Hardware/SIMD AAC Audio Encoder (CoreAudio AudioConverter) ---- */

typedef struct {
    AudioConverterRef converter;
    uint32_t out_channels;
    uint32_t out_bitrate;
    int track_index;

    /* Pre-allocated interleaved Float32 PCM accumulation buffer (zero hot-path malloc). */
    float *pcm_buf;
    size_t pcm_frames;
    size_t pcm_cap;

    uint8_t aac_out_buf[4096];
    int64_t next_pts_ticks;
    bool has_pts;
    bool initialized;
    uint64_t samples_encoded;
    uint64_t samples_dropped;
} WrecAudioEnc;

#define WREC_AUDIO_NEED_MORE ((OSStatus)0x6D6F7265) /* 'more' */

typedef struct {
    const float *data;
    uint32_t total_frames;
    uint32_t offset;
    uint32_t channels;
} AudioFillCtx;

static OSStatus aac_input_proc(
    AudioConverterRef inAudioConverter,
    UInt32 *ioNumberDataPackets,
    AudioBufferList *ioData,
    AudioStreamPacketDescription **outDataPacketDescription,
    void *inUserData
) {
    (void)inAudioConverter;
    (void)outDataPacketDescription;
    AudioFillCtx *ctx = (AudioFillCtx *)inUserData;
    uint32_t avail = (ctx->offset < ctx->total_frames) ? (ctx->total_frames - ctx->offset) : 0;
    if (avail == 0) {
        *ioNumberDataPackets = 0;
        ioData->mNumberBuffers = 1;
        ioData->mBuffers[0].mData = NULL;
        ioData->mBuffers[0].mDataByteSize = 0;
        return WREC_AUDIO_NEED_MORE;
    }
    uint32_t to_give = *ioNumberDataPackets;
    if (to_give > avail) to_give = avail;
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = ctx->channels;
    ioData->mBuffers[0].mData = (void *)(ctx->data + (size_t)ctx->offset * ctx->channels);
    ioData->mBuffers[0].mDataByteSize = to_give * ctx->channels * (uint32_t)sizeof(float);
    *ioNumberDataPackets = to_give;
    ctx->offset += to_give;
    return noErr;
}

static bool audio_enc_init(WrecAudioEnc *enc, int track_index, uint32_t out_channels, uint32_t out_bitrate) {
    memset(enc, 0, sizeof(*enc));
    enc->track_index = track_index;
    enc->out_channels = out_channels;
    enc->out_bitrate = out_bitrate;
    enc->pcm_cap = 16384;
    enc->pcm_buf = (float *)malloc(enc->pcm_cap * out_channels * sizeof(float));
    if (!enc->pcm_buf) return false;

    AudioStreamBasicDescription in_asbd;
    memset(&in_asbd, 0, sizeof(in_asbd));
    in_asbd.mSampleRate = (Float64)WREC_AUDIO_TIMESCALE;
    in_asbd.mFormatID = kAudioFormatLinearPCM;
    in_asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    in_asbd.mBytesPerPacket = out_channels * (UInt32)sizeof(float);
    in_asbd.mFramesPerPacket = 1;
    in_asbd.mBytesPerFrame = out_channels * (UInt32)sizeof(float);
    in_asbd.mChannelsPerFrame = out_channels;
    in_asbd.mBitsPerChannel = 32;

    AudioStreamBasicDescription out_asbd;
    memset(&out_asbd, 0, sizeof(out_asbd));
    out_asbd.mSampleRate = (Float64)WREC_AUDIO_TIMESCALE;
    out_asbd.mFormatID = kAudioFormatMPEG4AAC;
    out_asbd.mFormatFlags = kMPEG4Object_AAC_LC;
    out_asbd.mFramesPerPacket = 1024;
    out_asbd.mChannelsPerFrame = out_channels;

    if (!ensure_audiotoolbox()) {
        free(enc->pcm_buf);
        enc->pcm_buf = NULL;
        return false;
    }

    OSStatus st = g_at.create(&in_asbd, &out_asbd, &enc->converter);
    if (st != noErr || !enc->converter) {
        free(enc->pcm_buf);
        enc->pcm_buf = NULL;
        return false;
    }

    UInt32 br = out_bitrate;
    g_at.set_prop(enc->converter, kAudioConverterEncodeBitRate, sizeof(br), &br);
    enc->initialized = true;
    return true;
}

static void audio_enc_destroy(WrecAudioEnc *enc) {
    if (!enc) return;
    if (enc->converter) {
        if (g_at.dispose) g_at.dispose(enc->converter);
        enc->converter = NULL;
    }
    free(enc->pcm_buf);
    enc->pcm_buf = NULL;
    enc->initialized = false;
}

static void audio_enc_push_sample(
    WrecAudioEnc *enc,
    CMSampleBufferRef sbuf,
    int64_t pts_ticks,
    WrecFmp4Muxer *muxer
) {
    if (!enc || !enc->initialized || !sbuf) return;

    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sbuf);
    if (!fmt) {
        enc->samples_dropped++;
        return;
    }
    const AudioStreamBasicDescription *asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt);
    if (!asbd || !(asbd->mFormatFlags & kAudioFormatFlagIsFloat)) {
        enc->samples_dropped++;
        return;
    }

    CMItemCount num_frames = CMSampleBufferGetNumSamples(sbuf);
    if (num_frames <= 0) return;

    uint32_t in_ch = asbd->mChannelsPerFrame;
    if (in_ch == 0) {
        enc->samples_dropped++;
        return;
    }

    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sbuf);
    if (!bb) {
        /* Silent buffer from ScreenCaptureKit — nothing to encode. */
        return;
    }
    size_t bb_len = CMBlockBufferGetDataLength(bb);
    size_t expected_bytes = (size_t)num_frames * (size_t)in_ch * sizeof(float);
    if (bb_len < expected_bytes) {
        enc->samples_dropped++;
        return;
    }

    /* Zero-copy pointer when contiguous; stack/heap copy only if fragmented. */
    char *raw_ptr = NULL;
    uint8_t *copy_buf = NULL;
    size_t len_at_off = 0;
    size_t total_len = 0;
    if (CMBlockBufferIsRangeContiguous(bb, 0, expected_bytes) &&
        CMBlockBufferGetDataPointer(bb, 0, &len_at_off, &total_len, &raw_ptr) == kCMBlockBufferNoErr &&
        len_at_off >= expected_bytes) {
        /* direct zero-copy read */
    } else {
        copy_buf = (uint8_t *)malloc(expected_bytes);
        if (!copy_buf || CMBlockBufferCopyDataBytes(bb, 0, expected_bytes, copy_buf) != kCMBlockBufferNoErr) {
            free(copy_buf);
            enc->samples_dropped++;
            return;
        }
        raw_ptr = (char *)copy_buf;
    }

    if (!enc->has_pts) {
        enc->next_pts_ticks = pts_ticks;
        enc->has_pts = true;
    }

    size_t needed = enc->pcm_frames + (size_t)num_frames;
    if (__builtin_expect(needed > enc->pcm_cap, 0)) {
        size_t new_cap = enc->pcm_cap * 2;
        while (new_cap < needed) new_cap *= 2;
        float *p = (float *)realloc(enc->pcm_buf, new_cap * enc->out_channels * sizeof(float));
        if (!p) {
            free(copy_buf);
            enc->samples_dropped++;
            return;
        }
        enc->pcm_buf = p;
        enc->pcm_cap = new_cap;
    }

    float *dst = enc->pcm_buf + enc->pcm_frames * enc->out_channels;
    bool non_interleaved = (asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    const float *fsrc = (const float *)raw_ptr;

    if (enc->out_channels == 2) {
        if (non_interleaved && in_ch >= 2) {
            const float *l = fsrc;
            const float *r = fsrc + (size_t)num_frames;
            wrec_interleave_f32_stereo(dst, l, r, (size_t)num_frames);
        } else if (!non_interleaved && in_ch == 2) {
            memcpy(dst, fsrc, (size_t)num_frames * 2 * sizeof(float));
        } else {
            wrec_interleave_f32_stereo(dst, fsrc, fsrc, (size_t)num_frames);
        }
    } else {
        /* Mono output (mic): take ch0 directly or average stereo. */
        if (non_interleaved) {
            memcpy(dst, fsrc, (size_t)num_frames * sizeof(float));
        } else if (in_ch >= 2) {
            for (size_t i = 0; i < (size_t)num_frames; i++) {
                dst[i] = 0.5f * (fsrc[i * in_ch] + fsrc[i * in_ch + 1]);
            }
        } else {
            memcpy(dst, fsrc, (size_t)num_frames * sizeof(float));
        }
    }

    free(copy_buf);
    enc->pcm_frames += (size_t)num_frames;

    /* Only invoke AudioConverter when >= 1024 frames are buffered (AAC-LC frame size). */
    char err_dummy[128];
    AudioFillCtx fill = {
        .data = enc->pcm_buf,
        .total_frames = (uint32_t)enc->pcm_frames,
        .offset = 0,
        .channels = enc->out_channels,
    };
    while ((fill.total_frames - fill.offset) >= 1024) {
        AudioBufferList out_abl;
        out_abl.mNumberBuffers = 1;
        out_abl.mBuffers[0].mNumberChannels = enc->out_channels;
        out_abl.mBuffers[0].mData = enc->aac_out_buf;
        out_abl.mBuffers[0].mDataByteSize = sizeof(enc->aac_out_buf);

        AudioStreamPacketDescription pkt_desc;
        memset(&pkt_desc, 0, sizeof(pkt_desc));
        UInt32 out_packets = 1;
        OSStatus enc_st = g_at.fill(
            enc->converter,
            aac_input_proc,
            &fill,
            &out_packets,
            &out_abl,
            &pkt_desc
        );
        if ((enc_st == noErr || enc_st == WREC_AUDIO_NEED_MORE) &&
            out_packets == 1 && pkt_desc.mDataByteSize > 0) {
            wrec_fmp4_append_audio(
                muxer,
                enc->track_index,
                enc->aac_out_buf + pkt_desc.mStartOffset,
                pkt_desc.mDataByteSize,
                enc->next_pts_ticks,
                1024,
                err_dummy,
                sizeof(err_dummy)
            );
            enc->next_pts_ticks += 1024;
            enc->samples_encoded++;
        } else if (enc_st == WREC_AUDIO_NEED_MORE) {
            break;
        } else {
            enc->samples_dropped++;
            break;
        }
    }

    size_t consumed = fill.offset;
    if (consumed > 0) {
        size_t rem = enc->pcm_frames - consumed;
        if (rem > 0) {
            memmove(enc->pcm_buf, enc->pcm_buf + consumed * enc->out_channels,
                    rem * enc->out_channels * sizeof(float));
        }
        enc->pcm_frames = rem;
    }
}

/* ---- Core Recording Session ---- */

@class WrecStreamDelegate;

struct WrecSession {
    WrecCallbacks cbs;
    WrecFmp4Muxer *muxer;
    VTCompressionSessionRef vt;
    SCStream *stream;
    WrecStreamDelegate *delegate;

    dispatch_queue_t video_q;
    dispatch_queue_t audio_q;
    dispatch_source_t metrics_timer;
    dispatch_semaphore_t started_sem;

    int64_t native_w;
    int64_t native_h;
    int64_t out_w;
    int64_t out_h;
    uint32_t fps;
    bool is_hevc;
    bool include_sys_audio;
    bool include_mic;

    WrecAudioEnc sys_enc;
    WrecAudioEnc mic_enc;

    /* Pause & PTS accounting: timing_lock synchronizes video_q writes with audio_q reads. */
    os_unfair_lock timing_lock;
    _Atomic bool is_paused;
    _Atomic bool stop_started;
    _Atomic bool start_signaled;
    _Atomic bool fatal_error;
    bool has_first_pts;
    CMTime first_pts;
    CMTime last_pts;
    uint64_t first_frame_wall_ticks;
    uint64_t pause_wall_start_ticks;
    uint64_t paused_wall_ticks;
    bool has_pause_start;
    CMTime pause_started_pts;
    CMTime pause_offset;

    /* Lock-free atomic metrics & ARM64 nanosecond hot-path telemetry! */
    _Atomic uint64_t frames_submitted;
    _Atomic uint64_t frames_dropped;
    _Atomic uint64_t hot_ticks_total;
    _Atomic uint64_t hot_ticks_max;
    _Atomic int64_t last_elapsed_secs;
    uint64_t rdtsc_freq;

    /* Fallback non-contiguous NAL copy scratch buffer (almost never needed). */
    uint8_t *nal_scratch;
    size_t nal_scratch_cap;

    os_unfair_lock err_lock;
    char fatal_msg[256];
};

static void session_emit_log(WrecSession *s, const char *msg) {
    if (s && s->cbs.on_log && msg) {
        s->cbs.on_log(s->cbs.ctx, msg);
    }
}

static void session_signal_start_failure(WrecSession *s, const char *msg) {
    os_unfair_lock_lock(&s->err_lock);
    if (s->fatal_msg[0] == '\0' && msg) {
        snprintf(s->fatal_msg, sizeof(s->fatal_msg), "%s", msg);
    }
    os_unfair_lock_unlock(&s->err_lock);

    bool was_fatal = atomic_exchange(&s->fatal_error, true);
    if (!atomic_exchange(&s->start_signaled, true)) {
        dispatch_semaphore_signal(s->started_sem);
    } else if (!was_fatal && s->cbs.on_failed && msg) {
        s->cbs.on_failed(s->cbs.ctx, msg);
    }
}

static void session_emit_metrics(WrecSession *s) {
    if (!s || !s->cbs.on_metrics) return;
    if (!wrec_fmp4_header_written(s->muxer)) return;

    uint64_t elapsed = (uint64_t)atomic_load_explicit(&s->last_elapsed_secs, memory_order_relaxed);
    uint64_t bytes = wrec_fmp4_bytes_written(s->muxer);
    uint64_t frames = wrec_fmp4_video_frames(s->muxer);
    uint64_t dropped = atomic_load_explicit(&s->frames_dropped, memory_order_relaxed);
    s->cbs.on_metrics(s->cbs.ctx, elapsed, bytes, frames, dropped);
}

/*
 * VideoToolbox hardware encoder output callback.
 * Runs directly when Apple's Media Engine finishes DMA-encoding a frame.
 * Zero Obj-C, zero Swift, zero per-frame heap allocations!
 */
static void vt_output_callback(
    void *outputCallbackRefCon,
    void *sourceFrameRefCon,
    OSStatus status,
    VTEncodeInfoFlags infoFlags,
    CMSampleBufferRef sampleBuffer
) {
    (void)sourceFrameRefCon;
    (void)infoFlags;
    WrecSession *s = (WrecSession *)outputCallbackRefCon;
    if (!s || atomic_load_explicit(&s->fatal_error, memory_order_relaxed)) return;

    if (status != noErr || !sampleBuffer || !CMSampleBufferDataIsReady(sampleBuffer)) {
        atomic_fetch_add_explicit(&s->frames_dropped, 1, memory_order_relaxed);
        return;
    }

    uint64_t t0 = wrec_rdtsc_ticks();

    /* Determine sync/keyframe via zero-alloc CoreFoundation dictionary lookup. */
    bool is_keyframe = true;
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    if (attachments && CFArrayGetCount(attachments) > 0) {
        CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFBooleanRef not_sync = (CFBooleanRef)CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync);
        if (not_sync && CFBooleanGetValue(not_sync)) {
            is_keyframe = false;
        }
    }

    /* On very first encoded keyframe, write ftyp + moov using exact Apple hvcC/avcC atom. */
    if (__builtin_expect(!wrec_fmp4_header_written(s->muxer), 0)) {
        CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
        CFDictionaryRef atoms = fmt
            ? (CFDictionaryRef)CMFormatDescriptionGetExtension(fmt, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
            : NULL;
        CFStringRef key = s->is_hevc ? CFSTR("hvcC") : CFSTR("avcC");
        CFDataRef cfg_data = atoms ? (CFDataRef)CFDictionaryGetValue(atoms, key) : NULL;
        if (!cfg_data) {
            session_signal_start_failure(s, "VideoToolbox output missing hvcC/avcC configuration atom");
            return;
        }

        char err[256];
        if (wrec_fmp4_write_header(
                s->muxer,
                CFDataGetBytePtr(cfg_data),
                (size_t)CFDataGetLength(cfg_data),
                err,
                sizeof(err)) != 0) {
            session_signal_start_failure(s, err);
            return;
        }

        if (!atomic_exchange(&s->start_signaled, true)) {
            if (s->cbs.on_started) {
                s->cbs.on_started(s->cbs.ctx, s->native_w, s->native_h, s->out_w, s->out_h);
            }
            dispatch_semaphore_signal(s->started_sem);
        }
    }

    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sampleBuffer);
    if (!bb) {
        atomic_fetch_add_explicit(&s->frames_dropped, 1, memory_order_relaxed);
        return;
    }

    size_t total_len = CMBlockBufferGetDataLength(bb);
    if (total_len == 0) return;

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    CMTime rel_pts = CMTimeSubtract(pts, s->first_pts);
    int64_t pts_ticks = (int64_t)(CMTimeGetSeconds(rel_pts) * (double)WREC_VIDEO_TIMESCALE + 0.5);
    if (pts_ticks < 0) pts_ticks = 0;

    int64_t elapsed_sec = (int64_t)(CMTimeGetSeconds(rel_pts) + 0.5);
    if (elapsed_sec < 0) elapsed_sec = 0;
    atomic_store_explicit(&s->last_elapsed_secs, elapsed_sec, memory_order_relaxed);

    const uint8_t *nal_ptr = NULL;
    if (__builtin_expect(CMBlockBufferIsRangeContiguous(bb, 0, total_len), 1)) {
        char *raw = NULL;
        size_t len_at_off = 0;
        if (CMBlockBufferGetDataPointer(bb, 0, &len_at_off, &total_len, &raw) == kCMBlockBufferNoErr) {
            nal_ptr = (const uint8_t *)raw;
        }
    }
    if (__builtin_expect(!nal_ptr, 0)) {
        if (total_len > s->nal_scratch_cap) {
            size_t new_cap = total_len + 65536;
            uint8_t *p = (uint8_t *)realloc(s->nal_scratch, new_cap);
            if (!p) {
                atomic_fetch_add_explicit(&s->frames_dropped, 1, memory_order_relaxed);
                return;
            }
            s->nal_scratch = p;
            s->nal_scratch_cap = new_cap;
        }
        if (CMBlockBufferCopyDataBytes(bb, 0, total_len, s->nal_scratch) != kCMBlockBufferNoErr) {
            atomic_fetch_add_explicit(&s->frames_dropped, 1, memory_order_relaxed);
            return;
        }
        nal_ptr = s->nal_scratch;
    }

    char err[256];
    if (wrec_fmp4_append_video(s->muxer, nal_ptr, total_len, pts_ticks, is_keyframe, err, sizeof(err)) != 0) {
        session_signal_start_failure(s, err);
        return;
    }

    uint64_t dt = wrec_rdtsc_ticks() - t0;
    atomic_fetch_add_explicit(&s->hot_ticks_total, dt, memory_order_relaxed);
    uint64_t prev_max = atomic_load_explicit(&s->hot_ticks_max, memory_order_relaxed);
    while (dt > prev_max && !atomic_compare_exchange_weak_explicit(
            &s->hot_ticks_max, &prev_max, dt, memory_order_relaxed, memory_order_relaxed)) {
    }
}

/* ---- SCStream Delegate & Output Handler (Zero-ARC Hot Path) ---- */

@interface WrecStreamDelegate : NSObject <SCStreamOutput, SCStreamDelegate> {
    @public
    WrecSession *_session;
}
@end

@implementation WrecStreamDelegate

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer ofType:(SCStreamOutputType)type {
    (void)stream;
    WrecSession *s = _session;
    if (!s || atomic_load_explicit(&s->stop_started, memory_order_relaxed)) return;

    if (type == SCStreamOutputTypeScreen) {
        uint64_t t0 = wrec_rdtsc_ticks();

        if (!CMSampleBufferIsValid(sampleBuffer)) {
            atomic_fetch_add_explicit(&s->frames_dropped, 1, memory_order_relaxed);
            return;
        }

        /* Zero-alloc CoreFoundation frame status check (replaces Swift Array+Dict bridge!). */
        CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
        if (attachments && CFArrayGetCount(attachments) > 0) {
            CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
            CFNumberRef statusNum = (CFNumberRef)CFDictionaryGetValue(dict, (const void *)SCStreamFrameInfoStatus);
            if (statusNum) {
                NSInteger rawStatus = 0;
                if (CFNumberGetValue(statusNum, kCFNumberNSIntegerType, &rawStatus) &&
                    rawStatus != SCFrameStatusComplete) {
                    /* Idle/blank status frames from SCStream are not real drops when static. */
                    if (rawStatus != SCFrameStatusIdle) {
                        atomic_fetch_add_explicit(&s->frames_dropped, 1, memory_order_relaxed);
                    }
                    return;
                }
            }
        }

        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
        if (!CMTIME_IS_VALID(pts)) {
            atomic_fetch_add_explicit(&s->frames_dropped, 1, memory_order_relaxed);
            return;
        }

        if (atomic_load_explicit(&s->is_paused, memory_order_relaxed)) {
            if (!s->has_pause_start) {
                s->pause_started_pts = pts;
                s->has_pause_start = true;
            }
            return;
        }

        /* Pure integer PTS retiming: ZERO CMSampleBufferCreateCopyWithNewTiming! */
        os_unfair_lock_lock(&s->timing_lock);
        if (s->has_pause_start) {
            if (CMTimeCompare(pts, s->pause_started_pts) >= 0) {
                CMTime delta = CMTimeSubtract(pts, s->pause_started_pts);
                s->pause_offset = CMTimeAdd(s->pause_offset, delta);
            }
            s->has_pause_start = false;
        }
        CMTime adj_pts = CMTimeSubtract(pts, s->pause_offset);
        if (!s->has_first_pts) {
            s->first_pts = adj_pts;
            s->first_frame_wall_ticks = wrec_rdtsc_ticks();
            s->has_first_pts = true;
        }
        s->last_pts = adj_pts;
        os_unfair_lock_unlock(&s->timing_lock);

        /* Zero-copy IOSurface-backed CVPixelBuffer straight into hardware Media Engine! */
        CVImageBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
        if (!pixelBuffer) {
            atomic_fetch_add_explicit(&s->frames_dropped, 1, memory_order_relaxed);
            return;
        }

        /* Measure pure wrec ingress glue latency in nanoseconds (excludes Apple VT IPC). */
        uint64_t dt = wrec_rdtsc_ticks() - t0;
        atomic_fetch_add_explicit(&s->hot_ticks_total, dt, memory_order_relaxed);
        uint64_t prev_max = atomic_load_explicit(&s->hot_ticks_max, memory_order_relaxed);
        while (dt > prev_max && !atomic_compare_exchange_weak_explicit(
                &s->hot_ticks_max, &prev_max, dt, memory_order_relaxed, memory_order_relaxed)) {
        }

        CMTime duration = CMSampleBufferGetDuration(sampleBuffer);
        VTEncodeInfoFlags flags = 0;
        OSStatus st = VTCompressionSessionEncodeFrame(
            s->vt,
            pixelBuffer,
            adj_pts,
            duration,
            NULL,
            NULL,
            &flags
        );
        if (st != noErr || (flags & kVTEncodeInfo_FrameDropped)) {
            atomic_fetch_add_explicit(&s->frames_dropped, 1, memory_order_relaxed);
        } else {
            atomic_fetch_add_explicit(&s->frames_submitted, 1, memory_order_relaxed);
        }
        return;
    }

    /* Audio / Microphone run on dedicated audio_q — never contend with video! */
    if (atomic_load_explicit(&s->is_paused, memory_order_acquire)) {
        return;
    }
    if (!CMSampleBufferIsValid(sampleBuffer)) return;

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    if (!CMTIME_IS_VALID(pts)) return;

    os_unfair_lock_lock(&s->timing_lock);
    bool have_first = s->has_first_pts;
    CMTime first_pts = s->first_pts;
    CMTime pause_offset = s->pause_offset;
    os_unfair_lock_unlock(&s->timing_lock);

    if (!have_first) return;
    CMTime adj_pts = CMTimeSubtract(pts, pause_offset);
    if (CMTimeCompare(adj_pts, first_pts) < 0) return;

    CMTime rel_pts = CMTimeSubtract(adj_pts, first_pts);
    int64_t audio_ticks = (int64_t)(CMTimeGetSeconds(rel_pts) * (double)WREC_AUDIO_TIMESCALE + 0.5);
    if (audio_ticks < 0) audio_ticks = 0;

    if (type == SCStreamOutputTypeAudio && s->include_sys_audio) {
        audio_enc_push_sample(&s->sys_enc, sampleBuffer, audio_ticks, s->muxer);
    } else if (type == SCStreamOutputTypeMicrophone && s->include_mic) {
        audio_enc_push_sample(&s->mic_enc, sampleBuffer, audio_ticks, s->muxer);
    }
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    (void)stream;
    WrecSession *s = _session;
    if (!s) return;

    if (error && [error.domain isEqualToString:SCStreamErrorDomain] &&
        error.code == SCStreamErrorUserStopped) {
        session_emit_log(s, "capture-engine: recording stopped from macOS sharing controls");
        if (s->cbs.on_external_stop) {
            s->cbs.on_external_stop(s->cbs.ctx, true, "recording stopped from macOS sharing controls");
        }
    } else {
        char msg[256];
        snprintf(msg, sizeof(msg), "stream stopped with error: %s",
                 error ? [[error localizedDescription] UTF8String] : "unknown");
        session_signal_start_failure(s, msg);
        if (s->cbs.on_external_stop) {
            s->cbs.on_external_stop(s->cbs.ctx, false, msg);
        }
    }
}

@end

/* ---- Public Session Lifecycle ---- */

static void destroy_session_resources(WrecSession *s) {
    if (!s) return;
    if (s->metrics_timer) {
        dispatch_source_cancel(s->metrics_timer);
        dispatch_release(s->metrics_timer);
        s->metrics_timer = NULL;
    }
    if (s->vt) {
        VTCompressionSessionInvalidate(s->vt);
        CFRelease(s->vt);
        s->vt = NULL;
    }
    audio_enc_destroy(&s->sys_enc);
    audio_enc_destroy(&s->mic_enc);
    if (s->muxer) {
        wrec_fmp4_destroy(s->muxer);
        s->muxer = NULL;
    }
    if (s->stream) {
        [s->stream release];
        s->stream = NULL;
    }
    if (s->delegate) {
        s->delegate->_session = NULL;
        [s->delegate release];
        s->delegate = NULL;
    }
    if (s->video_q) {
        dispatch_release(s->video_q);
        s->video_q = NULL;
    }
    if (s->audio_q) {
        dispatch_release(s->audio_q);
        s->audio_q = NULL;
    }
    if (s->started_sem) {
        dispatch_release(s->started_sem);
        s->started_sem = NULL;
    }
    free(s->nal_scratch);
    s->nal_scratch = NULL;
    free(s);
    malloc_zone_pressure_relief(NULL, 0);
}

WrecSession *wrec_start_recording(
    const WrecStartConfig *cfg,
    const WrecCallbacks *cbs,
    char *err_buf,
    size_t err_cap
) {
    if (!cfg || !cfg->output_path) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "invalid start config");
        return NULL;
    }

    if (!CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess()) {
        if (err_buf && err_cap) {
            snprintf(err_buf, err_cap, "permission denied: Screen Recording access is required");
        }
        return NULL;
    }

    if (cfg->include_microphone && wrec_mic_permission_status() != WREC_PERM_GRANTED) {
        if (err_buf && err_cap) {
            snprintf(err_buf, err_cap, "permission denied: Microphone access is required");
        }
        return NULL;
    }

    WrecSession *s = (WrecSession *)calloc(1, sizeof(WrecSession));
    if (!s) {
        if (err_buf && err_cap) snprintf(err_buf, err_cap, "out of memory");
        return NULL;
    }
    if (cbs) s->cbs = *cbs;
    s->fps = cfg->fps ? cfg->fps : 30;
    s->is_hevc = cfg->is_hevc;
    s->include_sys_audio = cfg->include_system_audio;
    s->include_mic = cfg->include_microphone;
    s->pause_offset = kCMTimeZero;
    s->timing_lock = OS_UNFAIR_LOCK_INIT;
    s->err_lock = OS_UNFAIR_LOCK_INIT;
    s->rdtsc_freq = wrec_rdtsc_freq();
    s->started_sem = dispatch_semaphore_create(0);
    atomic_init(&s->is_paused, false);
    atomic_init(&s->stop_started, false);
    atomic_init(&s->start_signaled, false);
    atomic_init(&s->fatal_error, false);

    /* Dedicated QoS queues: video & audio NEVER block each other. */
    dispatch_queue_attr_t vattr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    dispatch_queue_attr_t aattr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
    s->video_q = dispatch_queue_create("wrec.capture.video", vattr);
    s->audio_q = dispatch_queue_create("wrec.capture.audio", aattr);

    @autoreleasepool {
        /* Heap-boxed reply state keeps semaphore & result alive even if wait times out under -fno-objc-arc. */
        typedef struct {
            os_unfair_lock lock;
            dispatch_semaphore_t sem;
            SCShareableContent *content;
            NSError *err;
            bool caller_done;
            bool cb_done;
        } ContentReply;
        ContentReply *cr = (ContentReply *)calloc(1, sizeof(ContentReply));
        cr->lock = OS_UNFAIR_LOCK_INIT;
        cr->sem = dispatch_semaphore_create(0);
        dispatch_retain(cr->sem);

        [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                                   onScreenWindowsOnly:YES
                                                     completionHandler:^(SCShareableContent *c, NSError *e) {
            dispatch_semaphore_t sem = cr->sem;
            os_unfair_lock_lock(&cr->lock);
            if (cr->caller_done) {
                os_unfair_lock_unlock(&cr->lock);
                dispatch_semaphore_signal(sem);
                dispatch_release(sem);
                free(cr);
                return;
            }
            cr->content = [c retain];
            cr->err = [e retain];
            cr->cb_done = true;
            os_unfair_lock_unlock(&cr->lock);
            dispatch_semaphore_signal(sem);
            dispatch_release(sem);
        }];
        dispatch_semaphore_wait(cr->sem, dispatch_time(DISPATCH_TIME_NOW, 5LL * NSEC_PER_SEC));

        SCShareableContent *content = nil;
        NSError *contentErr = nil;
        os_unfair_lock_lock(&cr->lock);
        content = cr->content;
        contentErr = cr->err;
        cr->content = nil;
        cr->err = nil;
        cr->caller_done = true;
        bool free_cr_now = cr->cb_done;
        os_unfair_lock_unlock(&cr->lock);
        dispatch_release(cr->sem);
        if (free_cr_now) free(cr);

        if (!content) {
            if (err_buf && err_cap) {
                snprintf(err_buf, err_cap, "failed to query shareable content: %s",
                         contentErr ? [[contentErr localizedDescription] UTF8String] : "timed out");
            }
            [contentErr release];
            destroy_session_resources(s);
            return NULL;
        }
        [contentErr release];

        SCContentFilter *filter = nil;
        int fallback_w = 0, fallback_h = 0;

        if (cfg->is_window) {
            SCWindow *targetWin = nil;
            for (SCWindow *w in content.windows) {
                if (w.windowID == cfg->target_id) {
                    targetWin = w;
                    break;
                }
            }
            if (!targetWin) {
                [content release];
                if (err_buf && err_cap) snprintf(err_buf, err_cap, "window not found");
                destroy_session_resources(s);
                return NULL;
            }
            filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:targetWin];
            fallback_w = (int)targetWin.frame.size.width;
            fallback_h = (int)targetWin.frame.size.height;
        } else {
            SCDisplay *targetDisp = nil;
            for (SCDisplay *d in content.displays) {
                if (d.displayID == cfg->target_id) {
                    targetDisp = d;
                    break;
                }
            }
            if (!targetDisp && content.displays.count > 0) {
                targetDisp = content.displays[0];
            }
            if (!targetDisp) {
                [content release];
                if (err_buf && err_cap) snprintf(err_buf, err_cap, "no display found");
                destroy_session_resources(s);
                return NULL;
            }

            NSMutableArray<SCWindow *> *excluded = [NSMutableArray array];
            pid_t selfPid = getpid();
            for (SCWindow *w in content.windows) {
                SCRunningApplication *app = w.owningApplication;
                if (!app) continue;
                if (app.processID == selfPid ||
                    (cfg->hide_wrec && is_wrec_app_name(app.applicationName, app.bundleIdentifier, app.processID, selfPid))) {
                    [excluded addObject:w];
                }
            }
            filter = [[SCContentFilter alloc] initWithDisplay:targetDisp excludingWindows:excluded];
            fallback_w = (int)targetDisp.width;
            fallback_h = (int)targetDisp.height;
        }

        CGFloat scale = (CGFloat)filter.pointPixelScale;
        int native_w = even_dimension((int)(filter.contentRect.size.width * scale + 0.5));
        int native_h = even_dimension((int)(filter.contentRect.size.height * scale + 0.5));
        if (native_w <= 2 || native_h <= 2) {
            native_w = even_dimension(fallback_w);
            native_h = even_dimension(fallback_h);
        }
        int out_w = 0, out_h = 0;
        compute_output_size(native_w, native_h, cfg->resolution_tier, &out_w, &out_h);
        s->native_w = native_w;
        s->native_h = native_h;
        s->out_w = out_w;
        s->out_h = out_h;

        /* Open zero-allocation fMP4/MOV muxer. */
        WrecFmp4Config mcfg = {
            .output_path = cfg->output_path,
            .width = (uint32_t)out_w,
            .height = (uint32_t)out_h,
            .fps = s->fps,
            .is_hevc = s->is_hevc,
            .has_system_audio = s->include_sys_audio,
            .has_mic_audio = s->include_mic,
        };
        s->muxer = wrec_fmp4_open(&mcfg, err_buf, err_cap);
        if (!s->muxer) {
            [filter release];
            [content release];
            destroy_session_resources(s);
            return NULL;
        }

        /* Initialize optional CoreAudio hardware/SIMD AAC encoders. */
        if (s->include_sys_audio && !audio_enc_init(&s->sys_enc, 0, 2, 128000U)) {
            [filter release];
            [content release];
            if (err_buf && err_cap) snprintf(err_buf, err_cap, "failed to initialize system audio AAC encoder");
            destroy_session_resources(s);
            return NULL;
        }
        if (s->include_mic && !audio_enc_init(&s->mic_enc, 1, 1, 96000U)) {
            [filter release];
            [content release];
            if (err_buf && err_cap) snprintf(err_buf, err_cap, "failed to initialize microphone AAC encoder");
            destroy_session_resources(s);
            return NULL;
        }

        /* Create direct VideoToolbox hardware encoder (ZERO AVAssetWriter!). */
        CFMutableDictionaryRef encSpec = CFDictionaryCreateMutable(
            kCFAllocatorDefault, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CFDictionarySetValue(encSpec, kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder, kCFBooleanTrue);
        CFDictionarySetValue(encSpec, kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder, kCFBooleanTrue);

        CMVideoCodecType codecType = s->is_hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264;
        OSStatus vtSt = VTCompressionSessionCreate(
            kCFAllocatorDefault,
            (int32_t)out_w,
            (int32_t)out_h,
            codecType,
            encSpec,
            NULL,
            kCFAllocatorDefault,
            vt_output_callback,
            s,
            &s->vt
        );
        CFRelease(encSpec);

        if (vtSt != noErr || !s->vt) {
            [filter release];
            [content release];
            if (err_buf && err_cap) snprintf(err_buf, err_cap, "VTCompressionSessionCreate failed (status %d)", (int)vtSt);
            destroy_session_resources(s);
            return NULL;
        }

        int bitrate = compute_target_bitrate(out_w, out_h, s->fps, cfg->quality_tier, s->is_hevc);
        int keyframeInterval = (int)s->fps * 2;
        int maxFrameDelay = 1;
        int fpsInt = (int)s->fps;

        CFNumberRef cfBitrate = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &bitrate);
        CFNumberRef cfKeyInt = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &keyframeInterval);
        CFNumberRef cfFps = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &fpsInt);
        CFNumberRef cfMaxDelay = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &maxFrameDelay);

        VTSessionSetProperty(s->vt, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
        VTSessionSetProperty(s->vt, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
        VTSessionSetProperty(s->vt, kVTCompressionPropertyKey_AverageBitRate, cfBitrate);
        VTSessionSetProperty(s->vt, kVTCompressionPropertyKey_MaxKeyFrameInterval, cfKeyInt);
        VTSessionSetProperty(s->vt, kVTCompressionPropertyKey_ExpectedFrameRate, cfFps);
        VTSessionSetProperty(s->vt, kVTCompressionPropertyKey_MaxFrameDelayCount, cfMaxDelay);
        if (cfg->quality_tier < 2) {
            VTSessionSetProperty(s->vt, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue);
        }
        VTSessionSetProperty(
            s->vt,
            kVTCompressionPropertyKey_ProfileLevel,
            s->is_hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_High_AutoLevel
        );
        VTSessionSetProperty(s->vt, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2);
        VTSessionSetProperty(s->vt, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2);
        VTSessionSetProperty(s->vt, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2);

        CFRelease(cfBitrate);
        CFRelease(cfKeyInt);
        CFRelease(cfFps);
        CFRelease(cfMaxDelay);

        /* Warm up hardware Media Engine right before SCStream starts! */
        VTCompressionSessionPrepareToEncodeFrames(s->vt);

        /* Configure ScreenCaptureKit stream (native NV12 IOSurface DMA). */
        SCStreamConfiguration *scCfg = [[SCStreamConfiguration alloc] init];
        scCfg.width = (size_t)out_w;
        scCfg.height = (size_t)out_h;
        scCfg.scalesToFit = YES;
        scCfg.minimumFrameInterval = CMTimeMake(1, (int32_t)s->fps);
        scCfg.queueDepth = (cfg->quality_tier == 2) ? 4 : 2;
        scCfg.showsCursor = cfg->include_cursor;
        scCfg.capturesAudio = s->include_sys_audio;
        scCfg.excludesCurrentProcessAudio = YES;
        scCfg.sampleRate = WREC_AUDIO_TIMESCALE;
        scCfg.channelCount = 2;
        scCfg.captureMicrophone = s->include_mic;
        scCfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;

        s->delegate = [[WrecStreamDelegate alloc] init];
        s->delegate->_session = s;
        s->stream = [[SCStream alloc] initWithFilter:filter configuration:scCfg delegate:s->delegate];

        [scCfg release];
        [filter release];
        [content release];

        NSError *addErr = nil;
        if (![s->stream addStreamOutput:s->delegate
                                   type:SCStreamOutputTypeScreen
                     sampleHandlerQueue:s->video_q
                                  error:&addErr]) {
            if (err_buf && err_cap) {
                snprintf(err_buf, err_cap, "failed to attach screen output: %s",
                         addErr ? [[addErr localizedDescription] UTF8String] : "unknown");
            }
            destroy_session_resources(s);
            return NULL;
        }
        if (s->include_sys_audio) {
            if (![s->stream addStreamOutput:s->delegate
                                       type:SCStreamOutputTypeAudio
                         sampleHandlerQueue:s->audio_q
                                      error:&addErr]) {
                if (err_buf && err_cap) {
                    snprintf(err_buf, err_cap, "failed to attach audio output: %s",
                             addErr ? [[addErr localizedDescription] UTF8String] : "unknown");
                }
                destroy_session_resources(s);
                return NULL;
            }
        }
        if (s->include_mic) {
            if (![s->stream addStreamOutput:s->delegate
                                       type:SCStreamOutputTypeMicrophone
                         sampleHandlerQueue:s->audio_q
                                      error:&addErr]) {
                if (err_buf && err_cap) {
                    snprintf(err_buf, err_cap, "failed to attach microphone output: %s",
                             addErr ? [[addErr localizedDescription] UTF8String] : "unknown");
                }
                destroy_session_resources(s);
                return NULL;
            }
        }

        char log_msg[256];
        snprintf(log_msg, sizeof(log_msg),
                 "capture-engine: target=%s id=%u native=%lldx%lld size=%lldx%lld fps=%u codec=%s pipeline=inproc-scstream-vt-fmp4-arm64",
                 cfg->is_window ? "window" : "display",
                 cfg->target_id,
                 s->native_w, s->native_h,
                 s->out_w, s->out_h,
                 s->fps,
                 s->is_hevc ? "hevc" : "h264");
        session_emit_log(s, log_msg);

        typedef struct {
            os_unfair_lock lock;
            dispatch_semaphore_t sem;
            NSError *err;
            bool caller_done;
            bool cb_done;
        } StartReply;
        StartReply *sr = (StartReply *)calloc(1, sizeof(StartReply));
        sr->lock = OS_UNFAIR_LOCK_INIT;
        sr->sem = dispatch_semaphore_create(0);
        dispatch_retain(sr->sem);

        [s->stream startCaptureWithCompletionHandler:^(NSError *e) {
            dispatch_semaphore_t sem = sr->sem;
            os_unfair_lock_lock(&sr->lock);
            if (sr->caller_done) {
                os_unfair_lock_unlock(&sr->lock);
                dispatch_semaphore_signal(sem);
                dispatch_release(sem);
                free(sr);
                return;
            }
            sr->err = [e retain];
            sr->cb_done = true;
            os_unfair_lock_unlock(&sr->lock);
            dispatch_semaphore_signal(sem);
            dispatch_release(sem);
        }];
        dispatch_semaphore_wait(sr->sem, dispatch_time(DISPATCH_TIME_NOW, 8LL * NSEC_PER_SEC));

        NSError *startErr = nil;
        os_unfair_lock_lock(&sr->lock);
        startErr = sr->err;
        sr->err = nil;
        sr->caller_done = true;
        bool free_sr_now = sr->cb_done;
        os_unfair_lock_unlock(&sr->lock);
        dispatch_release(sr->sem);
        if (free_sr_now) free(sr);

        if (startErr) {
            if (err_buf && err_cap) {
                snprintf(err_buf, err_cap, "SCStream startCapture failed: %s",
                         [[startErr localizedDescription] UTF8String]);
            }
            [startErr release];
            destroy_session_resources(s);
            return NULL;
        }

        /* Wait for the very first encoded keyframe (writes ftyp+moov & fires on_started). */
        long waited = dispatch_semaphore_wait(s->started_sem, dispatch_time(DISPATCH_TIME_NOW, 10LL * NSEC_PER_SEC));
        if (waited != 0 || atomic_load(&s->fatal_error)) {
            if (err_buf && err_cap) {
                os_unfair_lock_lock(&s->err_lock);
                if (s->fatal_msg[0] != '\0') {
                    snprintf(err_buf, err_cap, "%s", s->fatal_msg);
                } else {
                    snprintf(err_buf, err_cap, "capture engine did not deliver first frame within 10s");
                }
                os_unfair_lock_unlock(&s->err_lock);
            }
            char dummy[64];
            wrec_stop_recording(s, dummy, sizeof(dummy));
            return NULL;
        }

        /* 1-second atomic metrics heartbeat on video_q so stop's dispatch_sync(video_q)
         * guarantees zero in-flight ticks before session teardown. */
        s->metrics_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, s->video_q);
        dispatch_source_set_timer(
            s->metrics_timer,
            dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
            NSEC_PER_SEC,
            50LL * NSEC_PER_MSEC
        );
        dispatch_source_set_event_handler(s->metrics_timer, ^{
            session_emit_metrics(s);
        });
        dispatch_resume(s->metrics_timer);
    }

    return s;
}

int wrec_pause_recording(WrecSession *s) {
    if (!s) return -1;
    os_unfair_lock_lock(&s->timing_lock);
    if (!atomic_exchange_explicit(&s->is_paused, true, memory_order_acq_rel)) {
        s->pause_wall_start_ticks = wrec_rdtsc_ticks();
    }
    os_unfair_lock_unlock(&s->timing_lock);
    session_emit_log(s, "capture-engine: recording paused");
    return 0;
}

int wrec_resume_recording(WrecSession *s) {
    if (!s) return -1;
    os_unfair_lock_lock(&s->timing_lock);
    if (atomic_exchange_explicit(&s->is_paused, false, memory_order_acq_rel)) {
        if (s->pause_wall_start_ticks > 0) {
            s->paused_wall_ticks += wrec_rdtsc_ticks() - s->pause_wall_start_ticks;
            s->pause_wall_start_ticks = 0;
        }
    }
    os_unfair_lock_unlock(&s->timing_lock);
    session_emit_log(s, "capture-engine: recording resumed");
    return 0;
}

int wrec_stop_recording(WrecSession *s, char *err_buf, size_t err_cap) {
    if (!s) return 0;
    if (atomic_exchange(&s->stop_started, true)) {
        return 0;
    }
    uint64_t stop_ticks = wrec_rdtsc_ticks();

    if (s->metrics_timer) {
        dispatch_source_cancel(s->metrics_timer);
        dispatch_release(s->metrics_timer);
        s->metrics_timer = NULL;
    }

    @autoreleasepool {
        if (s->stream) {
            dispatch_semaphore_t stop_sem = dispatch_semaphore_create(0);
            dispatch_retain(stop_sem);
            [s->stream stopCaptureWithCompletionHandler:^(NSError *e) {
                (void)e;
                dispatch_semaphore_signal(stop_sem);
                dispatch_release(stop_sem);
            }];
            dispatch_semaphore_wait(stop_sem, dispatch_time(DISPATCH_TIME_NOW, 5LL * NSEC_PER_SEC));
            dispatch_release(stop_sem);
        }

        /* Drain all in-flight callbacks before flushing VT & muxer. */
        if (s->video_q) dispatch_sync(s->video_q, ^{});
        if (s->audio_q) dispatch_sync(s->audio_q, ^{});

        /* Flush hardware Media Engine synchronously into vt_output_callback. */
        if (s->vt) {
            VTCompressionSessionCompleteFrames(s->vt, kCMTimeInvalid);
        }

        /* Compute exact active wall-clock duration at stop time so static-screen recordings
         * preserve full length without counting shutdown/flush latency or overflowing >56h. */
        int64_t end_pts_ticks = 0;
        os_unfair_lock_lock(&s->timing_lock);
        if (s->has_first_pts && s->first_frame_wall_ticks > 0) {
            uint64_t total_paused = s->paused_wall_ticks;
            if (atomic_load_explicit(&s->is_paused, memory_order_relaxed) &&
                s->pause_wall_start_ticks > 0 && stop_ticks > s->pause_wall_start_ticks) {
                total_paused += stop_ticks - s->pause_wall_start_ticks;
            }
            if (stop_ticks > s->first_frame_wall_ticks + total_paused) {
                uint64_t active_ns = wrec_ticks_to_ns(
                    stop_ticks - s->first_frame_wall_ticks - total_paused,
                    s->rdtsc_freq
                );
                end_pts_ticks = (int64_t)(
                    (active_ns / 1000000000ULL) * (uint64_t)WREC_VIDEO_TIMESCALE +
                    ((active_ns % 1000000000ULL) * (uint64_t)WREC_VIDEO_TIMESCALE) / 1000000000ULL
                );
            }
        }
        os_unfair_lock_unlock(&s->timing_lock);

        /* Finalize fragmented MP4/MOV via single writev() + 3 pwrite() patches. */
        int fin_rc = wrec_fmp4_finalize(s->muxer, end_pts_ticks, err_buf, err_cap);

        /* Publish final exact metrics snapshot so self_report_disagreement == 0%. */
        session_emit_metrics(s);

        uint64_t frames = wrec_fmp4_video_frames(s->muxer);
        uint64_t dropped = atomic_load(&s->frames_dropped);
        uint64_t total_ticks = atomic_load(&s->hot_ticks_total);
        uint64_t max_ticks = atomic_load(&s->hot_ticks_max);
        uint64_t avg_ns = frames > 0 ? wrec_ticks_to_ns(total_ticks / frames, s->rdtsc_freq) : 0;
        uint64_t max_ns = wrec_ticks_to_ns(max_ticks, s->rdtsc_freq);

        char summary[256];
        snprintf(summary, sizeof(summary),
                 "capture-engine: finished frames=%llu dropped=%llu audio=%llu audio_dropped=%llu mic=%llu mic_dropped=%llu bytes=%llu hot_avg_ns=%llu hot_max_ns=%llu",
                 (unsigned long long)frames,
                 (unsigned long long)dropped,
                 (unsigned long long)s->sys_enc.samples_encoded,
                 (unsigned long long)s->sys_enc.samples_dropped,
                 (unsigned long long)s->mic_enc.samples_encoded,
                 (unsigned long long)s->mic_enc.samples_dropped,
                 (unsigned long long)wrec_fmp4_bytes_written(s->muxer),
                 (unsigned long long)avg_ns,
                 (unsigned long long)max_ns);
        session_emit_log(s, summary);

        bool had_fatal = atomic_load(&s->fatal_error);
        if (had_fatal && fin_rc == 0) {
            os_unfair_lock_lock(&s->err_lock);
            if (err_buf && err_cap && s->fatal_msg[0] != '\0') {
                snprintf(err_buf, err_cap, "%s", s->fatal_msg);
            }
            os_unfair_lock_unlock(&s->err_lock);
            fin_rc = -1;
        }

        destroy_session_resources(s);
        return fin_rc;
    }
}
