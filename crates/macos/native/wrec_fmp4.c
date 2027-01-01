#include "wrec_fmp4.h"
#include "wrec_arm64.h"

#include <errno.h>
#include <fcntl.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/uio.h>
#include <unistd.h>

/*
 * Zero-allocation-on-hot-path ISO-BMFF fragmented MP4/MOV muxer.
 *
 * Design highlights:
 * - Pre-allocates flat payload arenas + sample metadata tables once at open.
 * - Uses ARM64 `rev` / NEON `rev32.16b` to serialize `trun` sample tables.
 * - Flushes each fragment (`moof` + `mdat`) in ONE `writev()` syscall with
 *   zero copying of encoded NAL/AAC payloads into staging buffers.
 * - Preserves exact variable-frame-rate PTS (90 kHz timescale) by flushing
 *   the outgoing fragment on the incoming keyframe so the final sample gets
 *   exact `next_kf_pts - prev_pts` duration.
 */

#define SAMPLE_FLAG_SYNC     0x02000000U
#define SAMPLE_FLAG_NON_SYNC 0x01010000U

/* Flat 3-word trun entry: [duration, size, flags] — directly NEON bswap-able! */
typedef struct {
    uint32_t duration;
    uint32_t size;
    uint32_t flags;
} TrunEntry3;

typedef struct {
    uint8_t *payload;
    size_t payload_len;
    size_t payload_cap;

    TrunEntry3 *entries;
    size_t count;
    size_t cap;

    bool has_base_pts;
    int64_t base_pts;
    int64_t last_pts;
    int64_t total_duration;
    uint32_t default_duration;
    uint32_t track_id;
} TrackBuf;

struct WrecFmp4Muxer {
    os_unfair_lock lock;
    int fd;

    uint32_t width;
    uint32_t height;
    uint32_t fps;
    bool is_hevc;
    bool has_sys_audio;
    bool has_mic_audio;

    _Atomic bool header_written;
    _Atomic uint64_t bytes_written;
    _Atomic uint64_t buffered_bytes;
    _Atomic uint64_t video_frames;

    uint32_t seq_num;
    uint64_t file_offset;

    /* File offsets inside `moov` patched on finalize via pwrite(). */
    off_t mvhd_duration_off;
    off_t video_tkhd_duration_off;
    off_t mehd_duration_off;
    off_t sys_tkhd_duration_off;
    off_t mic_tkhd_duration_off;

    TrackBuf video;
    TrackBuf sys_audio;
    TrackBuf mic_audio;

    /* Pre-allocated scratch buffer for `moof` header serialization. */
    uint8_t *moof_buf;
    size_t moof_cap;
};

/* ---- Byte-buffer writer helpers (inline ARM64 big-endian stores) ---- */

typedef struct {
    uint8_t *buf;
    size_t len;
    size_t cap;
} Buf;

static inline bool buf_ensure(Buf *b, size_t extra) {
    if (__builtin_expect(b->len + extra <= b->cap, 1)) {
        return true;
    }
    size_t new_cap = b->cap ? b->cap * 2 : 4096;
    while (new_cap < b->len + extra) {
        new_cap *= 2;
    }
    uint8_t *p = (uint8_t *)realloc(b->buf, new_cap);
    if (!p) return false;
    b->buf = p;
    b->cap = new_cap;
    return true;
}

static inline void buf_u8(Buf *b, uint8_t v) {
    if (buf_ensure(b, 1)) b->buf[b->len++] = v;
}

static inline void buf_u16(Buf *b, uint16_t v) {
    if (buf_ensure(b, 2)) {
        wrec_be16_store(b->buf + b->len, v);
        b->len += 2;
    }
}

static inline void buf_u32(Buf *b, uint32_t v) {
    if (buf_ensure(b, 4)) {
        wrec_be32_store(b->buf + b->len, v);
        b->len += 4;
    }
}

static inline void buf_u64(Buf *b, uint64_t v) {
    if (buf_ensure(b, 8)) {
        wrec_be64_store(b->buf + b->len, v);
        b->len += 8;
    }
}

static inline void buf_bytes(Buf *b, const void *src, size_t n) {
    if (n == 0) return;
    if (buf_ensure(b, n)) {
        memcpy(b->buf + b->len, src, n);
        b->len += n;
    }
}

static inline void buf_zeros(Buf *b, size_t n) {
    if (n == 0) return;
    if (buf_ensure(b, n)) {
        memset(b->buf + b->len, 0, n);
        b->len += n;
    }
}

static inline void buf_fourcc(Buf *b, const char cc[4]) {
    buf_bytes(b, cc, 4);
}

static inline size_t box_begin(Buf *b, const char cc[4]) {
    size_t start = b->len;
    buf_u32(b, 0);
    buf_fourcc(b, cc);
    return start;
}

static inline size_t fullbox_begin(Buf *b, const char cc[4], uint8_t version, uint32_t flags) {
    size_t start = box_begin(b, cc);
    buf_u32(b, ((uint32_t)version << 24) | (flags & 0x00FFFFFFU));
    return start;
}

static inline void box_end(Buf *b, size_t start) {
    uint32_t size = (uint32_t)(b->len - start);
    wrec_be32_store(b->buf + start, size);
}

static void set_err(char *err_buf, size_t err_cap, const char *msg) {
    if (err_buf && err_cap > 0) {
        snprintf(err_buf, err_cap, "%s", msg);
    }
}

static void set_errno_err(char *err_buf, size_t err_cap, const char *prefix) {
    if (err_buf && err_cap > 0) {
        snprintf(err_buf, err_cap, "%s: %s", prefix, strerror(errno));
    }
}

static int write_all_iov(int fd, struct iovec *iov, int iovcnt, uint64_t *written_out) {
    uint64_t total = 0;
    int idx = 0;
    while (idx < iovcnt) {
        ssize_t n = writev(fd, iov + idx, iovcnt - idx);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        total += (uint64_t)n;
        size_t rem = (size_t)n;
        while (idx < iovcnt && rem >= iov[idx].iov_len) {
            rem -= iov[idx].iov_len;
            idx++;
        }
        if (idx < iovcnt && rem > 0) {
            iov[idx].iov_base = (uint8_t *)iov[idx].iov_base + rem;
            iov[idx].iov_len -= rem;
        }
    }
    if (written_out) *written_out = total;
    return 0;
}

static bool track_init(TrackBuf *t, uint32_t track_id, size_t payload_cap, size_t entry_cap, uint32_t default_dur) {
    memset(t, 0, sizeof(*t));
    t->track_id = track_id;
    t->default_duration = default_dur;
    t->payload = (uint8_t *)malloc(payload_cap);
    t->entries = (TrunEntry3 *)malloc(entry_cap * sizeof(TrunEntry3));
    if (!t->payload || !t->entries) {
        free(t->payload);
        free(t->entries);
        t->payload = NULL;
        t->entries = NULL;
        return false;
    }
    t->payload_cap = payload_cap;
    t->cap = entry_cap;
    return true;
}

static void track_free(TrackBuf *t) {
    free(t->payload);
    free(t->entries);
    memset(t, 0, sizeof(*t));
}

static bool track_append_bytes(TrackBuf *t, const uint8_t *data, size_t len) {
    if (__builtin_expect(t->payload_len + len > t->payload_cap, 0)) {
        size_t new_cap = t->payload_cap ? t->payload_cap * 2 : (1024 * 1024);
        while (new_cap < t->payload_len + len) new_cap *= 2;
        uint8_t *p = (uint8_t *)realloc(t->payload, new_cap);
        if (!p) return false;
        t->payload = p;
        t->payload_cap = new_cap;
    }
    memcpy(t->payload + t->payload_len, data, len);
    t->payload_len += len;
    return true;
}

static bool track_append_entry(TrackBuf *t, uint32_t dur, uint32_t size, uint32_t flags) {
    if (__builtin_expect(t->count >= t->cap, 0)) {
        size_t new_cap = t->cap ? t->cap * 2 : 512;
        TrunEntry3 *p = (TrunEntry3 *)realloc(t->entries, new_cap * sizeof(TrunEntry3));
        if (!p) return false;
        t->entries = p;
        t->cap = new_cap;
    }
    t->entries[t->count].duration = dur;
    t->entries[t->count].size = size;
    t->entries[t->count].flags = flags;
    t->count++;
    return true;
}

static void write_unity_matrix(Buf *b) {
    buf_u32(b, 0x00010000U); buf_u32(b, 0); buf_u32(b, 0);
    buf_u32(b, 0); buf_u32(b, 0x00010000U); buf_u32(b, 0);
    buf_u32(b, 0); buf_u32(b, 0); buf_u32(b, 0x40000000U);
}

static void write_empty_stbl_tables(Buf *b) {
    size_t stts = fullbox_begin(b, "stts", 0, 0);
    buf_u32(b, 0);
    box_end(b, stts);

    size_t stsc = fullbox_begin(b, "stsc", 0, 0);
    buf_u32(b, 0);
    box_end(b, stsc);

    size_t stsz = fullbox_begin(b, "stsz", 0, 0);
    buf_u32(b, 0);
    buf_u32(b, 0);
    box_end(b, stsz);

    size_t stco = fullbox_begin(b, "stco", 0, 0);
    buf_u32(b, 0);
    box_end(b, stco);
}

static void write_dinf(Buf *b) {
    size_t dinf = box_begin(b, "dinf");
    size_t dref = fullbox_begin(b, "dref", 0, 0);
    buf_u32(b, 1);
    size_t url = fullbox_begin(b, "url ", 0, 1); /* self-contained */
    box_end(b, url);
    box_end(b, dref);
    box_end(b, dinf);
}

static void write_audio_trak(
    Buf *b,
    uint32_t track_id,
    uint16_t channels,
    uint32_t bitrate,
    off_t *tkhd_dur_off_out
) {
    size_t trak = box_begin(b, "trak");

    /* tkhd v1 */
    size_t tkhd = fullbox_begin(b, "tkhd", 1, 0x000003U);
    buf_u64(b, 0); /* creation_time */
    buf_u64(b, 0); /* modification_time */
    buf_u32(b, track_id);
    buf_u32(b, 0);
    *tkhd_dur_off_out = (off_t)b->len;
    buf_u64(b, 0); /* duration (patched on finalize) */
    buf_u32(b, 0); buf_u32(b, 0);
    buf_u16(b, 0); /* layer */
    buf_u16(b, 0); /* alternate_group: 0 so system audio & mic play together */
    buf_u16(b, 0x0100U); /* volume 1.0 */
    buf_u16(b, 0);
    write_unity_matrix(b);
    buf_u32(b, 0); buf_u32(b, 0);
    box_end(b, tkhd);

    size_t mdia = box_begin(b, "mdia");
    size_t mdhd = fullbox_begin(b, "mdhd", 1, 0);
    buf_u64(b, 0);
    buf_u64(b, 0);
    buf_u32(b, WREC_AUDIO_TIMESCALE);
    buf_u64(b, 0);
    buf_u16(b, 0x55C4U); /* und */
    buf_u16(b, 0);
    box_end(b, mdhd);

    size_t hdlr = fullbox_begin(b, "hdlr", 0, 0);
    buf_u32(b, 0);
    buf_fourcc(b, "soun");
    buf_zeros(b, 12);
    buf_bytes(b, "SoundHandler\0", 13);
    box_end(b, hdlr);

    size_t minf = box_begin(b, "minf");
    size_t smhd = fullbox_begin(b, "smhd", 0, 0);
    buf_u16(b, 0);
    buf_u16(b, 0);
    box_end(b, smhd);

    write_dinf(b);

    size_t stbl = box_begin(b, "stbl");
    size_t stsd = fullbox_begin(b, "stsd", 0, 0);
    buf_u32(b, 1);
    size_t mp4a = box_begin(b, "mp4a");
    buf_zeros(b, 6);
    buf_u16(b, 1); /* data_reference_index */
    buf_zeros(b, 8);
    buf_u16(b, channels);
    buf_u16(b, 16); /* sample_size */
    buf_u16(b, 0);
    buf_u16(b, 0);
    buf_u32(b, WREC_AUDIO_TIMESCALE << 16);

    /* esds: AAC-LC 48kHz (idx=3 -> 0011), channels (1 or 2) */
    uint8_t asc0 = 0x11; /* objectType=2 (AAC-LC) + freqIdx high 3 bits (001) */
    uint8_t asc1 = (uint8_t)(0x80u | ((channels & 0x0Fu) << 3)); /* freqIdx low 1 bit (1) + ch */
    size_t esds = fullbox_begin(b, "esds", 0, 0);
    buf_u8(b, 0x03); buf_u8(b, 25); /* ES_DescrTag, len 25 */
    buf_u16(b, (uint16_t)track_id);
    buf_u8(b, 0x00);
    buf_u8(b, 0x04); buf_u8(b, 17); /* DecoderConfigDescrTag, len 17 */
    buf_u8(b, 0x40); /* MPEG-4 Audio */
    buf_u8(b, 0x15); /* AudioStream */
    buf_u8(b, 0x00); buf_u8(b, 0x18); buf_u8(b, 0x00); /* bufferSizeDB */
    buf_u32(b, bitrate);
    buf_u32(b, bitrate);
    buf_u8(b, 0x05); buf_u8(b, 2); /* DecSpecificInfoTag, len 2 */
    buf_u8(b, asc0);
    buf_u8(b, asc1);
    buf_u8(b, 0x06); buf_u8(b, 1); buf_u8(b, 0x02); /* SLConfigDescrTag */
    box_end(b, esds);

    box_end(b, mp4a);
    box_end(b, stsd);
    write_empty_stbl_tables(b);
    box_end(b, stbl);
    box_end(b, minf);
    box_end(b, mdia);
    box_end(b, trak);
}

static void write_trex(Buf *b, uint32_t track_id, uint32_t default_dur, uint32_t default_flags) {
    size_t trex = fullbox_begin(b, "trex", 0, 0);
    buf_u32(b, track_id);
    buf_u32(b, 1); /* default_sample_description_index */
    buf_u32(b, default_dur);
    buf_u32(b, 0);
    buf_u32(b, default_flags);
    box_end(b, trex);
}

WrecFmp4Muxer *wrec_fmp4_open(const WrecFmp4Config *cfg, char *err_buf, size_t err_cap) {
    if (!cfg || !cfg->output_path) {
        set_err(err_buf, err_cap, "invalid muxer config");
        return NULL;
    }

    int fd = open(cfg->output_path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0644);
    if (fd < 0) {
        set_errno_err(err_buf, err_cap, "failed to create output file");
        return NULL;
    }

    WrecFmp4Muxer *m = (WrecFmp4Muxer *)calloc(1, sizeof(WrecFmp4Muxer));
    if (!m) {
        close(fd);
        set_err(err_buf, err_cap, "out of memory allocating muxer");
        return NULL;
    }

    m->lock = OS_UNFAIR_LOCK_INIT;
    m->fd = fd;
    m->width = cfg->width;
    m->height = cfg->height;
    m->fps = cfg->fps ? cfg->fps : 30;
    m->is_hevc = cfg->is_hevc;
    m->has_sys_audio = cfg->has_system_audio;
    m->has_mic_audio = cfg->has_mic_audio;
    m->seq_num = 1;
    atomic_init(&m->header_written, false);
    atomic_init(&m->bytes_written, 0);
    atomic_init(&m->buffered_bytes, 0);
    atomic_init(&m->video_frames, 0);

    uint32_t video_def_dur = WREC_VIDEO_TIMESCALE / m->fps;
    /* Lean pre-allocated arenas: grows only on huge GOPs, keeps RSS minimal. */
    bool ok = track_init(&m->video, 1, 512 * 1024, 512, video_def_dur);
    if (ok && m->has_sys_audio) {
        ok = track_init(&m->sys_audio, 2, 64 * 1024, 512, 1024);
    }
    if (ok && m->has_mic_audio) {
        ok = track_init(&m->mic_audio, 3, 64 * 1024, 512, 1024);
    }
    m->moof_cap = 16 * 1024;
    m->moof_buf = (uint8_t *)malloc(m->moof_cap);
    if (!ok || !m->moof_buf) {
        wrec_fmp4_destroy(m);
        set_err(err_buf, err_cap, "out of memory allocating muxer arenas");
        return NULL;
    }
    return m;
}

int wrec_fmp4_write_header(
    WrecFmp4Muxer *m,
    const uint8_t *codec_config,
    size_t codec_config_len,
    char *err_buf,
    size_t err_cap
) {
    if (!m || !codec_config || codec_config_len == 0) {
        set_err(err_buf, err_cap, "missing codec configuration atom");
        return -1;
    }

    os_unfair_lock_lock(&m->lock);
    if (atomic_load_explicit(&m->header_written, memory_order_relaxed)) {
        os_unfair_lock_unlock(&m->lock);
        return 0;
    }

    Buf b = { .buf = (uint8_t *)malloc(4096), .len = 0, .cap = 4096 };
    if (!b.buf) {
        os_unfair_lock_unlock(&m->lock);
        set_err(err_buf, err_cap, "out of memory building header");
        return -1;
    }

    /* ftyp */
    size_t ftyp = box_begin(&b, "ftyp");
    buf_fourcc(&b, "isom");
    buf_u32(&b, 0x00000200U);
    buf_fourcc(&b, "isom");
    buf_fourcc(&b, "iso6");
    buf_fourcc(&b, "mp41");
    buf_fourcc(&b, m->is_hevc ? "hvc1" : "avc1");
    box_end(&b, ftyp);

    /* moov */
    size_t moov = box_begin(&b, "moov");

    /* mvhd v1 */
    size_t mvhd = fullbox_begin(&b, "mvhd", 1, 0);
    buf_u64(&b, 0);
    buf_u64(&b, 0);
    buf_u32(&b, WREC_VIDEO_TIMESCALE);
    m->mvhd_duration_off = (off_t)b.len;
    buf_u64(&b, 0); /* patched on finalize */
    buf_u32(&b, 0x00010000U); /* rate 1.0 */
    buf_u16(&b, 0x0100U); /* volume 1.0 */
    buf_zeros(&b, 10);
    write_unity_matrix(&b);
    buf_zeros(&b, 24);
    uint32_t next_track_id = 2 + (m->has_sys_audio ? 1U : 0U) + (m->has_mic_audio ? 1U : 0U);
    buf_u32(&b, next_track_id);
    box_end(&b, mvhd);

    /* Video trak (track_id = 1) */
    size_t trak = box_begin(&b, "trak");
    size_t tkhd = fullbox_begin(&b, "tkhd", 1, 0x000003U);
    buf_u64(&b, 0);
    buf_u64(&b, 0);
    buf_u32(&b, 1);
    buf_u32(&b, 0);
    m->video_tkhd_duration_off = (off_t)b.len;
    buf_u64(&b, 0); /* patched on finalize */
    buf_u32(&b, 0); buf_u32(&b, 0);
    buf_u16(&b, 0);
    buf_u16(&b, 0);
    buf_u16(&b, 0);
    buf_u16(&b, 0);
    write_unity_matrix(&b);
    buf_u32(&b, m->width << 16);
    buf_u32(&b, m->height << 16);
    box_end(&b, tkhd);

    size_t mdia = box_begin(&b, "mdia");
    size_t mdhd = fullbox_begin(&b, "mdhd", 1, 0);
    buf_u64(&b, 0);
    buf_u64(&b, 0);
    buf_u32(&b, WREC_VIDEO_TIMESCALE);
    buf_u64(&b, 0);
    buf_u16(&b, 0x55C4U); /* und */
    buf_u16(&b, 0);
    box_end(&b, mdhd);

    size_t hdlr = fullbox_begin(&b, "hdlr", 0, 0);
    buf_u32(&b, 0);
    buf_fourcc(&b, "vide");
    buf_zeros(&b, 12);
    buf_bytes(&b, "VideoHandler\0", 13);
    box_end(&b, hdlr);

    size_t minf = box_begin(&b, "minf");
    size_t vmhd = fullbox_begin(&b, "vmhd", 0, 1);
    buf_u16(&b, 0);
    buf_zeros(&b, 6);
    box_end(&b, vmhd);

    write_dinf(&b);

    size_t stbl = box_begin(&b, "stbl");
    size_t stsd = fullbox_begin(&b, "stsd", 0, 0);
    buf_u32(&b, 1);

    size_t sample_entry = box_begin(&b, m->is_hevc ? "hvc1" : "avc1");
    buf_zeros(&b, 6);
    buf_u16(&b, 1); /* data_reference_index */
    buf_zeros(&b, 16);
    buf_u16(&b, (uint16_t)m->width);
    buf_u16(&b, (uint16_t)m->height);
    buf_u32(&b, 0x00480000U); /* 72 dpi */
    buf_u32(&b, 0x00480000U);
    buf_u32(&b, 0);
    buf_u16(&b, 1); /* frame_count */
    buf_zeros(&b, 32); /* compressorname */
    buf_u16(&b, 0x0018U); /* depth 24 */
    buf_u16(&b, 0xFFFFU); /* pre_defined -1 */

    /* Exact hvcC / avcC payload from VideoToolbox CMFormatDescription. */
    size_t cfg_box = box_begin(&b, m->is_hevc ? "hvcC" : "avcC");
    buf_bytes(&b, codec_config, codec_config_len);
    box_end(&b, cfg_box);

    /* Explicit BT.709 color tags (matches ScreenCaptureKit + VT settings). */
    size_t colr = box_begin(&b, "colr");
    buf_fourcc(&b, "nclx");
    buf_u16(&b, 1); /* BT.709 primaries */
    buf_u16(&b, 1); /* BT.709 transfer */
    buf_u16(&b, 1); /* BT.709 matrix */
    buf_u8(&b, 0);  /* video range */
    box_end(&b, colr);

    box_end(&b, sample_entry);
    box_end(&b, stsd);
    write_empty_stbl_tables(&b);
    box_end(&b, stbl);
    box_end(&b, minf);
    box_end(&b, mdia);
    box_end(&b, trak);

    /* Optional audio tracks */
    uint32_t next_id = 2;
    if (m->has_sys_audio) {
        m->sys_audio.track_id = next_id++;
        write_audio_trak(&b, m->sys_audio.track_id, 2, 128000U, &m->sys_tkhd_duration_off);
    }
    if (m->has_mic_audio) {
        m->mic_audio.track_id = next_id++;
        write_audio_trak(&b, m->mic_audio.track_id, 1, 96000U, &m->mic_tkhd_duration_off);
    }

    /* mvex */
    size_t mvex = box_begin(&b, "mvex");
    size_t mehd = fullbox_begin(&b, "mehd", 1, 0);
    m->mehd_duration_off = (off_t)b.len;
    buf_u64(&b, 0); /* patched on finalize */
    box_end(&b, mehd);

    write_trex(&b, 1, m->video.default_duration, SAMPLE_FLAG_NON_SYNC);
    if (m->has_sys_audio) {
        write_trex(&b, m->sys_audio.track_id, 1024, SAMPLE_FLAG_SYNC);
    }
    if (m->has_mic_audio) {
        write_trex(&b, m->mic_audio.track_id, 1024, SAMPLE_FLAG_SYNC);
    }
    box_end(&b, mvex);

    box_end(&b, moov);

    struct iovec iov = { .iov_base = b.buf, .iov_len = b.len };
    uint64_t written = 0;
    int rc = write_all_iov(m->fd, &iov, 1, &written);
    free(b.buf);

    if (rc != 0) {
        set_errno_err(err_buf, err_cap, "failed to write fMP4 header");
        os_unfair_lock_unlock(&m->lock);
        return -1;
    }

    m->file_offset += written;
    atomic_fetch_add_explicit(&m->bytes_written, written, memory_order_relaxed);
    atomic_store_explicit(&m->header_written, true, memory_order_release);
    os_unfair_lock_unlock(&m->lock);
    return 0;
}

/*
 * Serializes `moof` for all non-empty tracks using ARM64 NEON vectorized
 * byte-swapping on the `trun` arrays, then flushes `moof` + `mdat` header +
 * all track payload arenas in a SINGLE `writev()` syscall.
 */
static int flush_fragment_locked(WrecFmp4Muxer *m, char *err_buf, size_t err_cap) {
    TrackBuf *tracks[3];
    int ntracks = 0;
    if (m->video.count > 0) tracks[ntracks++] = &m->video;
    if (m->has_sys_audio && m->sys_audio.count > 0) tracks[ntracks++] = &m->sys_audio;
    if (m->has_mic_audio && m->mic_audio.count > 0) tracks[ntracks++] = &m->mic_audio;

    if (ntracks == 0) return 0;

    /* Compute required moof buffer size up front so zero reallocs happen. */
    size_t needed = 256;
    for (int i = 0; i < ntracks; i++) {
        needed += 128 + tracks[i]->count * sizeof(TrunEntry3);
    }
    if (__builtin_expect(needed > m->moof_cap, 0)) {
        size_t new_cap = m->moof_cap * 2;
        while (new_cap < needed) new_cap *= 2;
        uint8_t *p = (uint8_t *)realloc(m->moof_buf, new_cap);
        if (!p) {
            set_err(err_buf, err_cap, "out of memory resizing moof scratch");
            return -1;
        }
        m->moof_buf = p;
        m->moof_cap = new_cap;
    }

    Buf b = { .buf = m->moof_buf, .len = 0, .cap = m->moof_cap };
    size_t data_offset_pos[3];

    size_t moof = box_begin(&b, "moof");
    size_t mfhd = fullbox_begin(&b, "mfhd", 0, 0);
    buf_u32(&b, m->seq_num++);
    box_end(&b, mfhd);

    for (int i = 0; i < ntracks; i++) {
        TrackBuf *t = tracks[i];
        size_t traf = box_begin(&b, "traf");

        /* tfhd: flags = 0x020000 (default-base-is-moof) */
        size_t tfhd = fullbox_begin(&b, "tfhd", 0, 0x020000U);
        buf_u32(&b, t->track_id);
        box_end(&b, tfhd);

        /* tfdt v1: 64-bit baseMediaDecodeTime */
        size_t tfdt = fullbox_begin(&b, "tfdt", 1, 0);
        buf_u64(&b, (uint64_t)(t->base_pts > 0 ? t->base_pts : 0));
        box_end(&b, tfdt);

        /* trun: flags = data_offset (0x01) | duration (0x100) | size (0x200) | flags (0x400) */
        size_t trun = fullbox_begin(&b, "trun", 0, 0x000701U);
        buf_u32(&b, (uint32_t)t->count);
        data_offset_pos[i] = b.len;
        buf_u32(&b, 0); /* patched below once moof_size is known */

        /* ARM64 NEON vectorized big-endian copy of [duration, size, flags] * count! */
        size_t trun_bytes = t->count * sizeof(TrunEntry3);
        wrec_bswap32_vec(b.buf + b.len, (const uint32_t *)t->entries, t->count * 3);
        b.len += trun_bytes;

        box_end(&b, trun);
        box_end(&b, traf);
    }

    box_end(&b, moof);
    size_t moof_size = b.len;

    /* Patch exact trun.data_offset values relative to start of `moof`. */
    uint32_t cur_offset = (uint32_t)moof_size + 8U;
    size_t total_payload = 0;
    for (int i = 0; i < ntracks; i++) {
        wrec_be32_store(b.buf + data_offset_pos[i], cur_offset);
        cur_offset += (uint32_t)tracks[i]->payload_len;
        total_payload += tracks[i]->payload_len;
    }

    /* 8-byte mdat header (or 16-byte largesize if >4GB, never hit per-fragment). */
    uint8_t mdat_hdr[8];
    wrec_be32_store(mdat_hdr, (uint32_t)(8 + total_payload));
    memcpy(mdat_hdr + 4, "mdat", 4);

    struct iovec iov[5];
    int iovcnt = 0;
    iov[iovcnt++] = (struct iovec){ .iov_base = m->moof_buf, .iov_len = moof_size };
    iov[iovcnt++] = (struct iovec){ .iov_base = mdat_hdr, .iov_len = 8 };
    for (int i = 0; i < ntracks; i++) {
        if (tracks[i]->payload_len > 0) {
            iov[iovcnt++] = (struct iovec){
                .iov_base = tracks[i]->payload,
                .iov_len = tracks[i]->payload_len,
            };
        }
    }

    uint64_t written = 0;
    if (write_all_iov(m->fd, iov, iovcnt, &written) != 0) {
        set_errno_err(err_buf, err_cap, "failed to write media fragment");
        return -1;
    }

    m->file_offset += written;
    atomic_fetch_add_explicit(&m->bytes_written, written, memory_order_relaxed);
    atomic_store_explicit(&m->buffered_bytes, 0, memory_order_relaxed);

    /* Reset track arenas (zero free/malloc — memory stays warm in L2/L3!). */
    for (int i = 0; i < ntracks; i++) {
        TrackBuf *t = tracks[i];
        int64_t frag_dur = 0;
        for (size_t k = 0; k < t->count; k++) {
            frag_dur += t->entries[k].duration;
        }
        t->total_duration += frag_dur;
        t->payload_len = 0;
        t->count = 0;
        t->has_base_pts = false;
    }

    return 0;
}

int wrec_fmp4_append_video(
    WrecFmp4Muxer *m,
    const uint8_t *data,
    size_t len,
    int64_t pts_ticks,
    bool is_keyframe,
    char *err_buf,
    size_t err_cap
) {
    if (!m || !data || len == 0) return 0;

    os_unfair_lock_lock(&m->lock);

    if (!atomic_load_explicit(&m->header_written, memory_order_relaxed)) {
        os_unfair_lock_unlock(&m->lock);
        set_err(err_buf, err_cap, "attempted to append video before header");
        return -1;
    }

    TrackBuf *v = &m->video;

    /* Set exact duration of the previous sample using incoming PTS delta. */
    if (v->count > 0) {
        int64_t delta = pts_ticks - v->last_pts;
        if (delta <= 0) delta = 1;
        if (delta > (int64_t)UINT32_MAX) delta = (int64_t)UINT32_MAX;
        v->entries[v->count - 1].duration = (uint32_t)delta;
    }

    /*
     * Flush outgoing fragment on every new keyframe (GOP boundary ~2s), so:
     * 1. The outgoing fragment's final sample has exact PTS-derived duration.
     * 2. Every fragment starts with an IDR keyframe for instant seeking & crash recovery.
     */
    if (is_keyframe && v->count > 0) {
        if (flush_fragment_locked(m, err_buf, err_cap) != 0) {
            os_unfair_lock_unlock(&m->lock);
            return -1;
        }
    }

    if (!v->has_base_pts) {
        v->base_pts = pts_ticks;
        v->has_base_pts = true;
    }
    v->last_pts = pts_ticks;

    if (!track_append_bytes(v, data, len) ||
        !track_append_entry(v, v->default_duration, (uint32_t)len,
                            is_keyframe ? SAMPLE_FLAG_SYNC : SAMPLE_FLAG_NON_SYNC)) {
        os_unfair_lock_unlock(&m->lock);
        set_err(err_buf, err_cap, "out of memory appending video sample");
        return -1;
    }

    atomic_fetch_add_explicit(&m->buffered_bytes, len, memory_order_relaxed);
    atomic_fetch_add_explicit(&m->video_frames, 1, memory_order_relaxed);
    os_unfair_lock_unlock(&m->lock);
    return 0;
}

int wrec_fmp4_append_audio(
    WrecFmp4Muxer *m,
    int track_index,
    const uint8_t *data,
    size_t len,
    int64_t pts_ticks,
    uint32_t duration_ticks,
    char *err_buf,
    size_t err_cap
) {
    if (!m || !data || len == 0) return 0;

    os_unfair_lock_lock(&m->lock);
    if (!atomic_load_explicit(&m->header_written, memory_order_relaxed)) {
        os_unfair_lock_unlock(&m->lock);
        return 0;
    }

    TrackBuf *t = (track_index == 0) ? &m->sys_audio : &m->mic_audio;
    if ((track_index == 0 && !m->has_sys_audio) || (track_index != 0 && !m->has_mic_audio)) {
        os_unfair_lock_unlock(&m->lock);
        return 0;
    }

    if (!t->has_base_pts) {
        t->base_pts = pts_ticks;
        t->has_base_pts = true;
    }
    t->last_pts = pts_ticks;

    if (!track_append_bytes(t, data, len) ||
        !track_append_entry(t, duration_ticks ? duration_ticks : 1024U, (uint32_t)len, SAMPLE_FLAG_SYNC)) {
        os_unfair_lock_unlock(&m->lock);
        set_err(err_buf, err_cap, "out of memory appending audio sample");
        return -1;
    }

    atomic_fetch_add_explicit(&m->buffered_bytes, len, memory_order_relaxed);
    os_unfair_lock_unlock(&m->lock);
    return 0;
}

static void patch_be64(int fd, off_t offset, uint64_t value) {
    if (offset <= 0) return;
    uint8_t buf[8];
    wrec_be64_store(buf, value);
    (void)pwrite(fd, buf, 8, offset);
}

int wrec_fmp4_finalize(WrecFmp4Muxer *m, int64_t end_video_pts_ticks, char *err_buf, size_t err_cap) {
    if (!m) return 0;

    os_unfair_lock_lock(&m->lock);
    int rc = 0;
    if (atomic_load_explicit(&m->header_written, memory_order_relaxed)) {
        if (m->video.count > 0 && end_video_pts_ticks > m->video.last_pts) {
            int64_t tail = end_video_pts_ticks - m->video.last_pts;
            if (tail > (int64_t)m->video.default_duration) {
                if (tail > (int64_t)UINT32_MAX) tail = (int64_t)UINT32_MAX;
                m->video.entries[m->video.count - 1].duration = (uint32_t)tail;
            }
        }
        rc = flush_fragment_locked(m, err_buf, err_cap);
        if (rc == 0) {
            uint64_t vid_dur = (uint64_t)(m->video.total_duration > 0 ? m->video.total_duration : 0);
            uint64_t movie_dur = vid_dur;
            if (m->has_sys_audio && m->sys_audio.total_duration > 0) {
                uint64_t sys_in_movie = ((uint64_t)m->sys_audio.total_duration * WREC_VIDEO_TIMESCALE) / WREC_AUDIO_TIMESCALE;
                patch_be64(m->fd, m->sys_tkhd_duration_off, sys_in_movie);
                if (sys_in_movie > movie_dur) movie_dur = sys_in_movie;
            }
            if (m->has_mic_audio && m->mic_audio.total_duration > 0) {
                uint64_t mic_in_movie = ((uint64_t)m->mic_audio.total_duration * WREC_VIDEO_TIMESCALE) / WREC_AUDIO_TIMESCALE;
                patch_be64(m->fd, m->mic_tkhd_duration_off, mic_in_movie);
                if (mic_in_movie > movie_dur) movie_dur = mic_in_movie;
            }
            patch_be64(m->fd, m->mvhd_duration_off, movie_dur);
            patch_be64(m->fd, m->video_tkhd_duration_off, vid_dur);
            patch_be64(m->fd, m->mehd_duration_off, movie_dur);
        }
    }
    if (m->fd >= 0) {
        if (close(m->fd) != 0 && rc == 0) {
            set_errno_err(err_buf, err_cap, "failed to close output file");
            rc = -1;
        }
        m->fd = -1;
    }
    os_unfair_lock_unlock(&m->lock);
    return rc;
}

void wrec_fmp4_destroy(WrecFmp4Muxer *m) {
    if (!m) return;
    if (m->fd >= 0) {
        close(m->fd);
        m->fd = -1;
    }
    track_free(&m->video);
    track_free(&m->sys_audio);
    track_free(&m->mic_audio);
    free(m->moof_buf);
    free(m);
}

uint64_t wrec_fmp4_bytes_written(const WrecFmp4Muxer *m) {
    if (!m) return 0;
    return atomic_load_explicit(&m->bytes_written, memory_order_relaxed) +
           atomic_load_explicit(&m->buffered_bytes, memory_order_relaxed);
}

uint64_t wrec_fmp4_video_frames(const WrecFmp4Muxer *m) {
    return m ? atomic_load_explicit(&m->video_frames, memory_order_relaxed) : 0;
}

bool wrec_fmp4_header_written(const WrecFmp4Muxer *m) {
    return m ? atomic_load_explicit(&m->header_written, memory_order_acquire) : false;
}
