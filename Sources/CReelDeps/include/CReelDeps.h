#ifndef CREELDEPS_H
#define CREELDEPS_H
#include "PsychoFrameConfig.h"
#if PSYCHOFRAME_DEPS_IS_GPL
#include "dvdread/dvd_reader.h"
#include "dvdnav/dvdnav.h"
#endif
#include <libavfilter/avfilter.h>
#include <libavfilter/buffersink.h>
#include <libavfilter/buffersrc.h>
#include <libavformat/avformat.h>
#include <libavformat/avio.h>
#include <libavcodec/avcodec.h>
#include <libavutil/avutil.h>
#include <libavutil/error.h>
#include <libavutil/opt.h>
#include <libavutil/pixdesc.h>
#include <libavutil/mastering_display_metadata.h>
#include <libavutil/display.h>
#include <libavutil/dovi_meta.h>
#include <libavutil/hdr_dynamic_metadata.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
#include <ass/ass.h>
#include <stddef.h>
#include <stdint.h>

// Reports the linked archive's license flavor (1 for GPL, 0 for LGPL).
int psychoframe_deps_is_gpl(void);

// Swift cannot import function-like macros such as AVERROR(e) or av_err2str(),
// nor the FFERRTAG-based constants. Expose them as functions here.
static inline int reel_averror(int posix_errno) { return AVERROR(posix_errno); }
static inline int reel_averror_eof(void) { return AVERROR_EOF; }
static inline int reel_averror_eagain(void) { return AVERROR(EAGAIN); }
static inline int reel_averror_invaliddata(void) { return AVERROR_INVALIDDATA; }
static inline int64_t reel_av_nopts(void) { return AV_NOPTS_VALUE; }
static inline int reel_av_time_base(void) { return AV_TIME_BASE; }

// Thread-safe replacement for av_err2str(); copies the message into buf and returns buf.
const char *reel_err_string(int errnum, char *buf, size_t buflen);

// CRC-32 (IEEE, reflected, as EBML and zlib use it) of `length` bytes, through zlib's crc32.
uint32_t reel_crc32(const uint8_t *data, size_t length);

// MARK: libass messages

// Receives each libass message, already formatted, with the sink the calling thread set through
// reel_ass_set_thread_sink (NULL when none). libass calls back on the thread that called it.
typedef void (*reel_ass_message_handler)(int level, const char *message, void *sink);

// Installs the formatting callback on `library`; `handler` gets every message.
void reel_ass_install_message_handler(ASS_Library *library, reel_ass_message_handler handler);

// Sets the sink passed to the handler for messages raised on the calling thread.
void reel_ass_set_thread_sink(void *sink);

// The process-wide ASS_Library (one per app, design section 8.1), created on first use with
// `handler` installed. NULL if libass failed to initialise.
ASS_Library *reel_ass_shared_library(reel_ass_message_handler handler);

// Serialises calls that touch the shared library (track and renderer creation, headers).
void reel_ass_library_lock(void);
void reel_ass_library_unlock(void);

// MARK: Subtitle pixels

// Blends one ASS_Image (an alpha mask in one RGBA colour, A = transparency) source-over onto
// premultiplied BGRA. `dst` is the pixel at (origin_x, origin_y) of the frame.
void reel_blend_ass_image(const ASS_Image *image, uint8_t *dst, ptrdiff_t dst_stride,
                          int origin_x, int origin_y);

// Expands a PAL8 bitmap with a palette of 32-bit ARGB entries (FFmpeg's AVSubtitleRect layout)
// to premultiplied BGRA. Indices at or past `colors` become transparent.
void reel_expand_pal8(const uint8_t *indices, int index_stride, const uint32_t *palette, int colors,
                      int width, int height, uint8_t *dst, ptrdiff_t dst_stride);

// MARK: In-memory input

// An AVIOContext reading a private copy of `size` bytes. Free with reel_avio_close_memory.
AVIOContext *reel_avio_open_memory(const uint8_t *data, size_t size);
void reel_avio_close_memory(AVIOContext **context);
// MARK: TrueType outlines

// One font's glyphs as TrueType `glyf` data (design 8.4: PingFang rebuilt for FreeType). Every
// array is malloc'd; free the result with reel_glyf_free.
typedef struct {
    uint8_t *glyf;        // glyph records, each padded to 4 bytes
    size_t glyf_size;
    uint32_t *offsets;    // count + 1 offsets into glyf (the loca table, host order)
    int16_t *bounds;      // 4 per glyph: xMin, yMin, xMax, yMax (zeros for an empty glyph)
    uint16_t max_points;
    uint16_t max_contours;
} reel_glyf_result;

// Converts glyphs 0 to count - 1 of `font` (a CTFontRef sized at its units per em) with
// CTFontCreatePathForGlyph: quadratic and line segments map one to one, cubics are split into
// two quadratics, coordinates are rounded. Returns 0, or -1 when memory runs out.
int reel_build_glyf(const void *font, uint32_t count, reel_glyf_result *result);
void reel_glyf_free(reel_glyf_result *result);

// Every Unicode scalar `font` (a CTFontRef) maps to a glyph, in code point order. Fills malloc'd
// arrays the caller frees with free(); returns the count, or -1 when memory runs out.
long reel_font_character_map(const void *font, uint32_t **codes, uint16_t **glyphs);

// The OpenType table checksum: the big-endian 32-bit words of `bytes`, zero padded, summed.
uint32_t reel_table_checksum(const uint8_t *bytes, size_t size);

// MARK: DVD-Video (VIDEO_TS) libdvdread catalog & optional CSS probe

typedef struct {
    int32_t chapter_index;       // 1-based PTT index
    int64_t start_ticks_90k;     // 90 kHz ticks from title start
    int64_t duration_ticks_90k;  // 90 kHz ticks
} psychoframe_dvd_chapter_t;

typedef struct {
    int32_t track_index;         // 0-based active track index
    int32_t stream_id;           // MPEG-PS startcode (0x80+pos, 0xA0+pos, 0x1C0+pos, 0x88+pos)
    int32_t audio_format;        // 0=ac3, 2=mp1, 3=mp2, 4=lpcm, 6=dts, -1=unknown
    int32_t channels;            // 1..8
    int32_t sample_rate;         // 48000 or 96000
    int32_t quantization;        // 16, 20, 24, or 0
    int32_t code_extension;      // dvd_audio_code_ext_t
    char lang_code[4];           // 2-char lowercase ISO 639-1 or empty string
} psychoframe_dvd_audio_track_t;

typedef struct {
    int32_t track_index;         // 0-based active subpicture index
    int32_t stream_id;           // MPEG-PS subpicture ID (0x20 + offset)
    int32_t code_extension;      // dvd_subp_code_ext_t
    uint8_t is_forced;
    char lang_code[4];           // 2-char lowercase ISO 639-1 or empty string
} psychoframe_dvd_subp_track_t;

typedef struct {
    int32_t title_index;         // 1-based global title index
    int32_t title_set_nr;        // 1-based VTS number (VTS_XX_0.IFO)
    int32_t vts_ttn;             // 1-based title number inside VTS
    int32_t pgcn;                // 1-based primary PGC number
    int64_t duration_ticks_90k;  // total playback duration in 90 kHz ticks
    int32_t fps_num;             // 30000 (NTSC) or 25 (PAL)
    int32_t fps_den;             // 1001 (NTSC) or 1 (PAL)
    int32_t video_standard;      // 0 = NTSC, 1 = PAL
    int32_t coded_width;         // 720, 704, or 352
    int32_t coded_height;        // 480, 576, 240, or 288
    int32_t aspect_num;          // 4 or 16
    int32_t aspect_den;          // 3 or 9
    int32_t mpeg_version;        // 1 (MPEG-1) or 2 (MPEG-2)
    int32_t angle_count;         // >= 1
    int32_t cell_count;
    int32_t program_count;
    uint8_t is_stub;             // 1 if zero/sub-second/unplayable stub title
    uint8_t is_css_encrypted;    // 1 if title VOB payload sectors have PES scrambling set
    uint32_t palette[16];        // raw PGC YUV CLUT palette (0x00YYCrCb)
    psychoframe_dvd_chapter_t *chapters;
    int32_t chapter_count;
    psychoframe_dvd_audio_track_t *audio_tracks;
    int32_t audio_track_count;
    psychoframe_dvd_subp_track_t *subtitle_tracks;
    int32_t subtitle_track_count;
} psychoframe_dvd_title_t;

typedef struct {
    char volume_id[64];
    char disc_id[33];            // 32-char lowercase hex MD5 from DVDDiscID or empty string
    psychoframe_dvd_title_t *titles;
    int32_t title_count;
} psychoframe_dvd_catalog_t;

// Parses VIDEO_TS.IFO and unique VTS_XX_0.IFO files via libdvdread (GPL flavor).
// Returns 0 on success, -ENOTSUP on LGPL flavor, or a negative errno on read/parse failure.
// Caller must free successful output with psychoframe_dvd_catalog_free.
int psychoframe_dvd_catalog_read(const char *path, psychoframe_dvd_catalog_t *out_catalog);

// Deterministically frees every heap allocation owned by `catalog`.
void psychoframe_dvd_catalog_free(psychoframe_dvd_catalog_t *catalog);

// Checks whether a user-installed libdvdcss dylib is dynamically loadable (never bundled).
// If `explicit_path` is non-NULL and non-empty, tests that path; otherwise checks standard
// macOS search paths (dyld default, /opt/homebrew/lib, /usr/local/lib).
// Returns 1 when available (copying the resolved path into `resolved_path` if provided), else 0.
int psychoframe_dvd_probe_css_library(const char *explicit_path, char *resolved_path, size_t resolved_size);

// Inspects the first title VOB sectors of `title_set_nr` for un-decrypted PES scrambling bits.
// Returns 1 if CSS scrambling is detected, 0 if clear/unreadable, or -ENOTSUP on LGPL flavor.
int psychoframe_dvd_check_title_css_encrypted(const char *path, int32_t title_set_nr);

#endif
