#include "CReelDeps.h"
#include <CoreText/CoreText.h>
#include <errno.h>
#include <math.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <zlib.h>
#if PSYCHOFRAME_DEPS_IS_GPL
#include "dvdread/ifo_read.h"
#include <dlfcn.h>
#endif

int psychoframe_deps_is_gpl(void) {
    return PSYCHOFRAME_DEPS_IS_GPL;
}

const char *reel_err_string(int errnum, char *buf, size_t buflen) {
    if (av_strerror(errnum, buf, buflen) < 0) { snprintf(buf, buflen, "error %d", errnum); }
    return buf;
}

uint32_t reel_crc32(const uint8_t *data, size_t length) {
    uLong crc = crc32(0L, Z_NULL, 0);
    // zlib takes a uInt length; feed large buffers in pieces.
    while (length > 0) {
        uInt piece = length > (1u << 30) ? (1u << 30) : (uInt)length;
        crc = crc32(crc, data, piece);
        data += piece;
        length -= piece;
    }
    return (uint32_t)crc;
}

// MARK: libass messages

static _Thread_local void *reel_ass_thread_sink = NULL;

static void reel_ass_message_callback(int level, const char *fmt, va_list args, void *data) {
    reel_ass_message_handler handler = (reel_ass_message_handler)data;
    if (!handler || !fmt) { return; }
    char buffer[1024];
    vsnprintf(buffer, sizeof buffer, fmt, args);
    handler(level, buffer, reel_ass_thread_sink);
}

void reel_ass_install_message_handler(ASS_Library *library, reel_ass_message_handler handler) {
    ass_set_message_cb(library, reel_ass_message_callback, (void *)handler);
}

void reel_ass_set_thread_sink(void *sink) { reel_ass_thread_sink = sink; }

static pthread_mutex_t reel_ass_library_mutex = PTHREAD_MUTEX_INITIALIZER;
static ASS_Library *reel_ass_library = NULL;
static int reel_ass_library_tried = 0;

ASS_Library *reel_ass_shared_library(reel_ass_message_handler handler) {
    pthread_mutex_lock(&reel_ass_library_mutex);
    if (!reel_ass_library_tried) {
        reel_ass_library_tried = 1;
        reel_ass_library = ass_library_init();
        if (reel_ass_library) {
            reel_ass_install_message_handler(reel_ass_library, handler);
            ass_set_extract_fonts(reel_ass_library, 1);
        }
    }
    ASS_Library *library = reel_ass_library;
    pthread_mutex_unlock(&reel_ass_library_mutex);
    return library;
}

void reel_ass_library_lock(void) { pthread_mutex_lock(&reel_ass_library_mutex); }
void reel_ass_library_unlock(void) { pthread_mutex_unlock(&reel_ass_library_mutex); }

// MARK: Subtitle pixels

void reel_blend_ass_image(const ASS_Image *image, uint8_t *dst, ptrdiff_t dst_stride,
                          int origin_x, int origin_y) {
    if (!image || image->w <= 0 || image->h <= 0) { return; }
    const uint32_t color = image->color;
    const unsigned red = (color >> 24) & 0xFF;
    const unsigned green = (color >> 16) & 0xFF;
    const unsigned blue = (color >> 8) & 0xFF;
    const unsigned opacity = 255 - (color & 0xFF);
    if (opacity == 0) { return; }
    for (int row = 0; row < image->h; row++) {
        const uint8_t *mask = image->bitmap + (ptrdiff_t)row * image->stride;
        uint8_t *out = dst + (ptrdiff_t)(image->dst_y - origin_y + row) * dst_stride
            + (ptrdiff_t)(image->dst_x - origin_x) * 4;
        for (int column = 0; column < image->w; column++, out += 4) {
            const unsigned coverage = mask[column];
            if (coverage == 0) { continue; }
            const unsigned alpha = (coverage * opacity + 127) / 255;
            const unsigned keep = 255 - alpha;
            out[0] = (uint8_t)((blue * alpha + out[0] * keep + 127) / 255);
            out[1] = (uint8_t)((green * alpha + out[1] * keep + 127) / 255);
            out[2] = (uint8_t)((red * alpha + out[2] * keep + 127) / 255);
            out[3] = (uint8_t)(alpha + (out[3] * keep + 127) / 255);
        }
    }
}

void reel_expand_pal8(const uint8_t *indices, int index_stride, const uint32_t *palette, int colors,
                      int width, int height, uint8_t *dst, ptrdiff_t dst_stride) {
    uint32_t premultiplied[256];
    for (int entry = 0; entry < 256; entry++) {
        if (!palette || entry >= colors) {
            premultiplied[entry] = 0;
            continue;
        }
        const uint32_t argb = palette[entry];
        const unsigned alpha = (argb >> 24) & 0xFF;
        const unsigned red = ((argb >> 16) & 0xFF) * alpha / 255;
        const unsigned green = ((argb >> 8) & 0xFF) * alpha / 255;
        const unsigned blue = (argb & 0xFF) * alpha / 255;
        // Little-endian BGRA bytes.
        premultiplied[entry] = blue | (green << 8) | (red << 16) | (alpha << 24);
    }
    for (int row = 0; row < height; row++) {
        const uint8_t *in = indices + (ptrdiff_t)row * index_stride;
        uint8_t *out = dst + (ptrdiff_t)row * dst_stride;
        for (int column = 0; column < width; column++) {
            const uint32_t pixel = premultiplied[in[column]];
            memcpy(out + (ptrdiff_t)column * 4, &pixel, 4);
        }
    }
}

// MARK: In-memory input

typedef struct {
    uint8_t *data;
    size_t size;
    size_t position;
} ReelMemoryInput;

static int reel_memory_read(void *opaque, uint8_t *buf, int buf_size) {
    ReelMemoryInput *input = opaque;
    if (input->position >= input->size) { return AVERROR_EOF; }
    size_t count = input->size - input->position;
    if (count > (size_t)buf_size) { count = (size_t)buf_size; }
    memcpy(buf, input->data + input->position, count);
    input->position += count;
    return (int)count;
}

static int64_t reel_memory_seek(void *opaque, int64_t offset, int whence) {
    ReelMemoryInput *input = opaque;
    int64_t base;
    switch (whence & ~AVSEEK_FORCE) {
    case AVSEEK_SIZE: return (int64_t)input->size;
    case SEEK_SET: base = 0; break;
    case SEEK_CUR: base = (int64_t)input->position; break;
    case SEEK_END: base = (int64_t)input->size; break;
    default: return AVERROR(EINVAL);
    }
    int64_t target = base + offset;
    if (target < 0 || target > (int64_t)input->size) { return AVERROR(EINVAL); }
    input->position = (size_t)target;
    return target;
}

AVIOContext *reel_avio_open_memory(const uint8_t *data, size_t size) {
    ReelMemoryInput *input = calloc(1, sizeof *input);
    if (!input) { return NULL; }
    input->data = malloc(size > 0 ? size : 1);
    if (!input->data) {
        free(input);
        return NULL;
    }
    if (size > 0) { memcpy(input->data, data, size); }
    input->size = size;
    const int buffer_size = 4096;
    uint8_t *buffer = av_malloc(buffer_size);
    if (!buffer) {
        free(input->data);
        free(input);
        return NULL;
    }
    AVIOContext *context = avio_alloc_context(buffer, buffer_size, 0, input, reel_memory_read, NULL, reel_memory_seek);
    if (!context) {
        av_free(buffer);
        free(input->data);
        free(input);
    }
    return context;
}

void reel_avio_close_memory(AVIOContext **context) {
    if (!context || !*context) { return; }
    ReelMemoryInput *input = (*context)->opaque;
    av_freep(&(*context)->buffer);
    avio_context_free(context);
    if (input) {
        free(input->data);
        free(input);
    }
}

// MARK: TrueType outlines

typedef struct {
    int32_t x, y;
    uint8_t on;
} reel_point;

typedef struct {
    reel_point *items;
    size_t count, capacity;
} reel_points;

typedef struct {
    uint8_t *bytes;
    size_t count, capacity;
} reel_bytes;

static int reel_reserve(void **items, size_t *capacity, size_t needed, size_t size) {
    if (needed <= *capacity) return 0;
    size_t next = *capacity ? *capacity * 2 : 256;
    while (next < needed) next *= 2;
    void *grown = realloc(*items, next * size);
    if (!grown) return -1;
    *items = grown;
    *capacity = next;
    return 0;
}

static int reel_points_add(reel_points *list, CGPoint point, int on) {
    if (reel_reserve((void **)&list->items, &list->capacity, list->count + 1, sizeof(reel_point))) return -1;
    list->items[list->count++] = (reel_point){(int32_t)lround(point.x), (int32_t)lround(point.y), (uint8_t)on};
    return 0;
}

static int reel_bytes_add(reel_bytes *buffer, const void *data, size_t size) {
    if (reel_reserve((void **)&buffer->bytes, &buffer->capacity, buffer->count + size, 1)) return -1;
    memcpy(buffer->bytes + buffer->count, data, size);
    buffer->count += size;
    return 0;
}

static int reel_bytes_be16(reel_bytes *buffer, uint16_t value) {
    uint8_t bytes[2] = {(uint8_t)(value >> 8), (uint8_t)value};
    return reel_bytes_add(buffer, bytes, 2);
}

// One glyph being collected: the open contour, then the finished points and contour ends.
typedef struct {
    reel_points current;
    reel_points points;
    uint16_t *ends;
    size_t end_count, end_capacity;
    CGPoint last, start;
    int failed;
} reel_glyph;

// Merges coincident points (a control point on its end point makes a straight segment), drops
// the closing duplicate and on-curve points TrueType implies between two control points, then
// keeps the contour when it still has area.
static void reel_finish_contour(reel_glyph *glyph) {
    reel_point *in = glyph->current.items;
    size_t n = 0;
    for (size_t i = 0; i < glyph->current.count; i++) {
        if (n > 0 && in[n - 1].x == in[i].x && in[n - 1].y == in[i].y) {
            in[n - 1].on = in[n - 1].on || in[i].on;
            continue;
        }
        in[n++] = in[i];
    }
    while (n > 1 && in[0].x == in[n - 1].x && in[0].y == in[n - 1].y) {
        in[0].on = in[0].on || in[n - 1].on;
        n--;
    }
    glyph->current.count = 0;
    if (n < 3) return;
    size_t kept = 0;
    for (size_t i = 0; i < n; i++) {
        reel_point point = in[i], before = in[(i + n - 1) % n], after = in[(i + 1) % n];
        if (point.on && !before.on && !after.on && 2 * point.x == before.x + after.x && 2 * point.y == before.y + after.y) continue;
        kept++;
    }
    int elide = kept >= 3;
    for (size_t i = 0; i < n; i++) {
        reel_point point = in[i], before = in[(i + n - 1) % n], after = in[(i + 1) % n];
        if (elide && point.on && !before.on && !after.on && 2 * point.x == before.x + after.x && 2 * point.y == before.y + after.y) continue;
        if (reel_reserve((void **)&glyph->points.items, &glyph->points.capacity, glyph->points.count + 1, sizeof(reel_point))) {
            glyph->failed = 1;
            return;
        }
        glyph->points.items[glyph->points.count++] = point;
    }
    if (reel_reserve((void **)&glyph->ends, &glyph->end_capacity, glyph->end_count + 1, sizeof(uint16_t))) {
        glyph->failed = 1;
        return;
    }
    glyph->ends[glyph->end_count++] = (uint16_t)(glyph->points.count - 1);
}

static CGPoint reel_mid(CGPoint a, CGPoint b) { return CGPointMake((a.x + b.x) / 2, (a.y + b.y) / 2); }

static void reel_path_element(void *info, const CGPathElement *element) {
    reel_glyph *glyph = info;
    const CGPoint *p = element->points;
    switch (element->type) {
    case kCGPathElementMoveToPoint:
        reel_finish_contour(glyph);
        glyph->start = glyph->last = p[0];
        if (reel_points_add(&glyph->current, p[0], 1)) glyph->failed = 1;
        break;
    case kCGPathElementAddLineToPoint:
        if (reel_points_add(&glyph->current, p[0], 1)) glyph->failed = 1;
        glyph->last = p[0];
        break;
    case kCGPathElementAddQuadCurveToPoint:
        if (reel_points_add(&glyph->current, p[0], 0) || reel_points_add(&glyph->current, p[1], 1)) glyph->failed = 1;
        glyph->last = p[1];
        break;
    case kCGPathElementAddCurveToPoint: {
        // Split at t = 0.5; each half becomes the quadratic through its tangent intersection.
        CGPoint p0 = glyph->last, ab = reel_mid(p0, p[0]), bc = reel_mid(p[0], p[1]), cd = reel_mid(p[1], p[2]);
        CGPoint abc = reel_mid(ab, bc), bcd = reel_mid(bc, cd), middle = reel_mid(abc, bcd);
        CGPoint halves[2][4] = {{p0, ab, abc, middle}, {middle, bcd, cd, p[2]}};
        for (int h = 0; h < 2; h++) {
            CGPoint control = CGPointMake((3 * (halves[h][1].x + halves[h][2].x) - halves[h][0].x - halves[h][3].x) / 4,
                                          (3 * (halves[h][1].y + halves[h][2].y) - halves[h][0].y - halves[h][3].y) / 4);
            if (reel_points_add(&glyph->current, control, 0) || reel_points_add(&glyph->current, halves[h][3], 1)) glyph->failed = 1;
        }
        glyph->last = p[2];
        break;
    }
    case kCGPathElementCloseSubpath:
        reel_finish_contour(glyph);
        glyph->last = glyph->start;
        break;
    }
}

static int reel_encode_glyph(const reel_glyph *glyph, reel_bytes *out, int16_t *bounds) {
    const reel_point *points = glyph->points.items;
    size_t count = glyph->points.count;
    int32_t xmin = points[0].x, xmax = points[0].x, ymin = points[0].y, ymax = points[0].y;
    for (size_t i = 1; i < count; i++) {
        if (points[i].x < xmin) xmin = points[i].x;
        if (points[i].x > xmax) xmax = points[i].x;
        if (points[i].y < ymin) ymin = points[i].y;
        if (points[i].y > ymax) ymax = points[i].y;
    }
    bounds[0] = (int16_t)xmin;
    bounds[1] = (int16_t)ymin;
    bounds[2] = (int16_t)xmax;
    bounds[3] = (int16_t)ymax;
    int failed = reel_bytes_be16(out, (uint16_t)glyph->end_count);
    for (int i = 0; i < 4; i++) failed |= reel_bytes_be16(out, (uint16_t)bounds[i]);
    for (size_t i = 0; i < glyph->end_count; i++) failed |= reel_bytes_be16(out, glyph->ends[i]);
    failed |= reel_bytes_be16(out, 0);
    uint8_t *flags = malloc(count), *xs = malloc(count * 2), *ys = malloc(count * 2);
    if (!flags || !xs || !ys) {
        free(flags);
        free(xs);
        free(ys);
        return -1;
    }
    size_t x_count = 0, y_count = 0;
    int32_t px = 0, py = 0;
    for (size_t i = 0; i < count; i++) {
        uint8_t flag = points[i].on ? 0x01 : 0;
        int32_t dx = points[i].x - px, dy = points[i].y - py;
        px = points[i].x;
        py = points[i].y;
        if (dx == 0) {
            flag |= 0x10;
        } else if (dx > -256 && dx < 256) {
            flag |= 0x02 | (dx > 0 ? 0x10 : 0);
            xs[x_count++] = (uint8_t)(dx > 0 ? dx : -dx);
        } else {
            uint16_t v = (uint16_t)(int16_t)dx;
            xs[x_count++] = (uint8_t)(v >> 8);
            xs[x_count++] = (uint8_t)v;
        }
        if (dy == 0) {
            flag |= 0x20;
        } else if (dy > -256 && dy < 256) {
            flag |= 0x04 | (dy > 0 ? 0x20 : 0);
            ys[y_count++] = (uint8_t)(dy > 0 ? dy : -dy);
        } else {
            uint16_t v = (uint16_t)(int16_t)dy;
            ys[y_count++] = (uint8_t)(v >> 8);
            ys[y_count++] = (uint8_t)v;
        }
        flags[i] = flag;
    }
    for (size_t i = 0; i < count;) {
        size_t repeats = 0;
        while (i + repeats + 1 < count && flags[i + repeats + 1] == flags[i] && repeats < 255) repeats++;
        if (repeats > 0) {
            uint8_t pair[2] = {(uint8_t)(flags[i] | 0x08), (uint8_t)repeats};
            failed |= reel_bytes_add(out, pair, 2);
        } else {
            failed |= reel_bytes_add(out, &flags[i], 1);
        }
        i += repeats + 1;
    }
    failed |= reel_bytes_add(out, xs, x_count);
    failed |= reel_bytes_add(out, ys, y_count);
    static const uint8_t zeros[4] = {0, 0, 0, 0};
    if (out->count % 4) failed |= reel_bytes_add(out, zeros, 4 - out->count % 4);
    free(flags);
    free(xs);
    free(ys);
    return failed ? -1 : 0;
}

int reel_build_glyf(const void *font, uint32_t count, reel_glyf_result *result) {
    memset(result, 0, sizeof(*result));
    result->offsets = calloc((size_t)count + 1, sizeof(uint32_t));
    result->bounds = calloc((size_t)count * 4 + 4, sizeof(int16_t));
    if (!result->offsets || !result->bounds) {
        reel_glyf_free(result);
        return -1;
    }
    reel_bytes out = {0};
    reel_glyph glyph = {0};
    int failed = 0;
    for (uint32_t g = 0; g < count && !failed; g++) {
        result->offsets[g] = (uint32_t)out.count;
        CGPathRef path = CTFontCreatePathForGlyph((CTFontRef)font, (CGGlyph)g, NULL);
        if (!path) continue;
        glyph.current.count = 0;
        glyph.points.count = 0;
        glyph.end_count = 0;
        glyph.failed = 0;
        CGPathApply(path, &glyph, reel_path_element);
        reel_finish_contour(&glyph);
        CGPathRelease(path);
        if (glyph.failed) {
            failed = 1;
            break;
        }
        if (glyph.end_count == 0) continue;
        if (glyph.points.count > result->max_points) result->max_points = (uint16_t)glyph.points.count;
        if (glyph.end_count > result->max_contours) result->max_contours = (uint16_t)glyph.end_count;
        if (reel_encode_glyph(&glyph, &out, result->bounds + (size_t)g * 4)) failed = 1;
    }
    result->offsets[count] = (uint32_t)out.count;
    free(glyph.current.items);
    free(glyph.points.items);
    free(glyph.ends);
    result->glyf = out.bytes;
    result->glyf_size = out.count;
    if (failed) {
        reel_glyf_free(result);
        return -1;
    }
    return 0;
}

void reel_glyf_free(reel_glyf_result *result) {
    free(result->glyf);
    free(result->offsets);
    free(result->bounds);
    memset(result, 0, sizeof(*result));
}

long reel_font_character_map(const void *font, uint32_t **codes, uint16_t **glyphs) {
    *codes = NULL;
    *glyphs = NULL;
    size_t capacity = 0, count = 0;
    enum { chunk = 4096 };
    UniChar units[chunk * 2];
    CGGlyph found[chunk * 2];
    uint32_t scalars[chunk];
    uint32_t code = 0;
    while (code <= 0x10FFFF) {
        size_t n = 0, unit_count = 0;
        for (; code <= 0x10FFFF && n < chunk; code++) {
            if (code >= 0xD800 && code <= 0xDFFF) continue;
            scalars[n++] = code;
            if (code > 0xFFFF) {
                uint32_t v = code - 0x10000;
                units[unit_count++] = (UniChar)(0xD800 + (v >> 10));
                units[unit_count++] = (UniChar)(0xDC00 + (v & 0x3FF));
            } else {
                units[unit_count++] = (UniChar)code;
            }
        }
        memset(found, 0, sizeof(found));
        // Missing characters return false but the others are still filled in.
        CTFontGetGlyphsForCharacters((CTFontRef)font, units, found, (CFIndex)unit_count);
        size_t unit = 0;
        for (size_t i = 0; i < n; i++) {
            CGGlyph glyph = found[unit];
            unit += scalars[i] > 0xFFFF ? 2 : 1;
            if (!glyph) continue;
            if (count == capacity) {
                size_t next = capacity ? capacity * 2 : 4096;
                uint32_t *grown_codes = realloc(*codes, next * sizeof(uint32_t));
                if (grown_codes) *codes = grown_codes;
                uint16_t *grown_glyphs = realloc(*glyphs, next * sizeof(uint16_t));
                if (grown_glyphs) *glyphs = grown_glyphs;
                if (!grown_codes || !grown_glyphs) {
                    free(*codes);
                    free(*glyphs);
                    *codes = NULL;
                    *glyphs = NULL;
                    return -1;
                }
                capacity = next;
            }
            (*codes)[count] = scalars[i];
            (*glyphs)[count] = glyph;
            count++;
        }
    }
    return (long)count;
}

uint32_t reel_table_checksum(const uint8_t *bytes, size_t size) {
    uint32_t sum = 0;
    size_t i = 0;
    for (; i + 4 <= size; i += 4) {
        sum += ((uint32_t)bytes[i] << 24) | ((uint32_t)bytes[i + 1] << 16) | ((uint32_t)bytes[i + 2] << 8) | bytes[i + 3];
    }
    if (i < size) {
        uint32_t word = 0;
        for (size_t k = 0; k < 4; k++) word = (word << 8) | (i + k < size ? bytes[i + k] : 0);
        sum += word;
    }
    return sum;
}

// MARK: DVD-Video (VIDEO_TS) libdvdread catalog & optional CSS probe

void psychoframe_dvd_catalog_free(psychoframe_dvd_catalog_t *catalog) {
    if (!catalog) return;
    if (catalog->titles) {
        for (int32_t i = 0; i < catalog->title_count; i++) {
            free(catalog->titles[i].chapters);
            free(catalog->titles[i].audio_tracks);
            free(catalog->titles[i].subtitle_tracks);
        }
        free(catalog->titles);
    }
    memset(catalog, 0, sizeof(*catalog));
}

#if PSYCHOFRAME_DEPS_IS_GPL

static void pf_dvd_silent_log(void *priv, dvd_logger_level_t level, const char *fmt, va_list list) {
    (void)priv;
    (void)level;
    (void)fmt;
    (void)list;
}

static int pf_bcd_byte(uint8_t value) {
    unsigned hi = (value >> 4) & 0x0F;
    unsigned lo = value & 0x0F;
    if (hi > 9 || lo > 9) return 0;
    return (int)(hi * 10 + lo);
}

static int64_t pf_dvd_time_to_90k(const dvd_time_t *t, int default_is_pal) {
    if (!t) return 0;
    int64_t hours = pf_bcd_byte(t->hour);
    int64_t mins = pf_bcd_byte(t->minute);
    int64_t secs = pf_bcd_byte(t->second);
    int64_t frames = pf_bcd_byte(t->frame_u & 0x3F);
    int rate_bits = (t->frame_u >> 6) & 0x03;
    int64_t frame_ticks;
    if (rate_bits == 3) {
        frame_ticks = 3003;
    } else if (rate_bits == 1) {
        frame_ticks = 3600;
    } else {
        frame_ticks = default_is_pal ? 3600 : 3003;
    }
    return ((hours * 3600 + mins * 60 + secs) * 90000LL) + (frames * frame_ticks);
}

static int pf_dvd_time_is_ge_1s(const dvd_time_t *t) {
    if (!t) return 0;
    return pf_bcd_byte(t->hour) > 0 || pf_bcd_byte(t->minute) > 0 || pf_bcd_byte(t->second) > 0;
}

static void pf_decode_lang_code(uint16_t code, char out[4]) {
    out[0] = '\0';
    out[1] = '\0';
    out[2] = '\0';
    out[3] = '\0';
    if (code == 0 || code == 0xFFFF) return;
    unsigned char c0 = (unsigned char)((code >> 8) & 0xFF);
    unsigned char c1 = (unsigned char)(code & 0xFF);
    if (c0 >= 'A' && c0 <= 'Z') c0 = (unsigned char)(c0 - 'A' + 'a');
    if (c1 >= 'A' && c1 <= 'Z') c1 = (unsigned char)(c1 - 'A' + 'a');
    if (c0 >= 'a' && c0 <= 'z' && c1 >= 'a' && c1 <= 'z') {
        out[0] = (char)c0;
        out[1] = (char)c1;
        out[2] = '\0';
    }
}

static void pf_trim_ascii(char *str) {
    size_t len = strlen(str);
    while (len > 0 && ((unsigned char)str[len - 1] <= ' ' || (unsigned char)str[len - 1] > 126)) {
        str[--len] = '\0';
    }
}

static int pf_block_has_pes_scrambling(const uint8_t *blk) {
    if (blk[0] != 0x00 || blk[1] != 0x00 || blk[2] != 0x01 || blk[3] != 0xBA) {
        return 0;
    }
    size_t stuffing = blk[13] & 0x07;
    size_t pes = 14 + stuffing;
    if (pes + 7 > DVD_VIDEO_LB_LEN) {
        return 0;
    }
    if (blk[pes] == 0x00 && blk[pes + 1] == 0x00 && blk[pes + 2] == 0x01 && blk[pes + 3] == 0xBB) {
        if (pes + 6 > DVD_VIDEO_LB_LEN) return 0;
        size_t sys_len = ((size_t)blk[pes + 4] << 8) | blk[pes + 5];
        pes += 6 + sys_len;
    }
    if (pes + 7 > DVD_VIDEO_LB_LEN) {
        return 0;
    }
    if (blk[pes] != 0x00 || blk[pes + 1] != 0x00 || blk[pes + 2] != 0x01) {
        return 0;
    }
    uint8_t stream_id = blk[pes + 3];
    if (stream_id == 0xBF || stream_id == 0xBE) {
        return 0;
    }
    uint8_t flags = blk[pes + 6];
    return ((flags & 0xC0) == 0x80) && ((flags & 0x30) != 0);
}

static int pf_check_vts_css_encrypted(dvd_reader_t *dvd, int32_t title_set_nr, int first_sector) {
    if (!dvd || title_set_nr < 1 || title_set_nr > 99) return 0;
    dvd_file_t *vob = DVDOpenFile(dvd, title_set_nr, DVD_READ_TITLE_VOBS);
    if (!vob) return 0;
    ssize_t total_blocks = DVDFileSize(vob);
    int encrypted = 0;
    if (total_blocks > 0) {
        int start = first_sector >= 0 && (ssize_t)first_sector < total_blocks ? first_sector : 0;
        int limit = 8;
        if ((ssize_t)(start + limit) > total_blocks) {
            limit = (int)(total_blocks - start);
        }
        uint8_t blk[DVD_VIDEO_LB_LEN];
        for (int offset = 0; offset < limit; offset++) {
            if (DVDReadBlocks(vob, start + offset, 1, blk) != 1) break;
            if (pf_block_has_pes_scrambling(blk)) {
                encrypted = 1;
                break;
            }
        }
    }
    DVDCloseFile(vob);
    return encrypted;
}

static pthread_mutex_t pf_dvdcss_mutex = PTHREAD_MUTEX_INITIALIZER;
static void *pf_dvdcss_loaded_handle = NULL;
static char pf_dvdcss_loaded_path[1024] = {0};

static int pf_try_dlopen_dvdcss(const char *candidate, char *resolved_path, size_t resolved_size) {
    if (!candidate || candidate[0] == '\0') return 0;
    void *handle = dlopen(candidate, RTLD_LAZY | RTLD_GLOBAL);
    if (!handle) return 0;
    if (!dlsym(handle, "dvdcss_open") ||
        !dlsym(handle, "dvdcss_close") ||
        !dlsym(handle, "dvdcss_seek") ||
        !dlsym(handle, "dvdcss_read")) {
        dlclose(handle);
        return 0;
    }
    if (!pf_dvdcss_loaded_handle) {
        pf_dvdcss_loaded_handle = handle;
        snprintf(pf_dvdcss_loaded_path, sizeof(pf_dvdcss_loaded_path), "%s", candidate);
    } else {
        dlclose(handle);
    }
    if (resolved_path && resolved_size > 0) {
        snprintf(resolved_path, resolved_size, "%s", candidate);
    }
    return 1;
}

int psychoframe_dvd_probe_css_library(const char *explicit_path, char *resolved_path, size_t resolved_size) {
    if (resolved_path && resolved_size > 0) {
        resolved_path[0] = '\0';
    }
    pthread_mutex_lock(&pf_dvdcss_mutex);
    int found = 0;
    if (explicit_path && explicit_path[0] != '\0') {
        found = pf_try_dlopen_dvdcss(explicit_path, resolved_path, resolved_size);
    } else {
        if (pf_dvdcss_loaded_handle && pf_dvdcss_loaded_path[0] != '\0') {
            if (resolved_path && resolved_size > 0) {
                snprintf(resolved_path, resolved_size, "%s", pf_dvdcss_loaded_path);
            }
            found = 1;
        } else {
            static const char *const candidates[] = {
                "libdvdcss.2.dylib",
                "/opt/homebrew/lib/libdvdcss.2.dylib",
                "/usr/local/lib/libdvdcss.2.dylib"
            };
            for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
                if (pf_try_dlopen_dvdcss(candidates[i], resolved_path, resolved_size)) {
                    found = 1;
                    break;
                }
            }
        }
    }
    pthread_mutex_unlock(&pf_dvdcss_mutex);
    return found;
}

int psychoframe_dvd_check_title_css_encrypted(const char *path, int32_t title_set_nr) {
    if (!path || path[0] == '\0' || title_set_nr < 1 || title_set_nr > 99) return -EINVAL;
    dvd_logger_cb log_cb = { .pf_log = pf_dvd_silent_log };
    dvd_reader_t *dvd = DVDOpen2(NULL, &log_cb, path);
    if (!dvd) return -EIO;
    int encrypted = pf_check_vts_css_encrypted(dvd, title_set_nr, 0);
    DVDClose(dvd);
    return encrypted;
}

int psychoframe_dvd_catalog_read(const char *path, psychoframe_dvd_catalog_t *out_catalog) {
    if (!path || path[0] == '\0' || !out_catalog) return -EINVAL;
    memset(out_catalog, 0, sizeof(*out_catalog));

    dvd_logger_cb log_cb = { .pf_log = pf_dvd_silent_log };
    dvd_reader_t *dvd = DVDOpen2(NULL, &log_cb, path);
    if (!dvd) return -EIO;

    ifo_handle_t *vmg = NULL;
    ifo_handle_t *vts_cache[100] = {0};
    int8_t vts_css_cache[100];
    memset(vts_css_cache, -1, sizeof(vts_css_cache));
    int status = 0;

    char volid[64] = {0};
    if (DVDUDFVolumeInfo(dvd, volid, sizeof(volid), NULL, 0) == 0 ||
        DVDISOVolumeInfo(dvd, volid, sizeof(volid), NULL, 0) == 0) {
        volid[sizeof(volid) - 1] = '\0';
        pf_trim_ascii(volid);
        snprintf(out_catalog->volume_id, sizeof(out_catalog->volume_id), "%s", volid);
    }

    unsigned char md5[16] = {0};
    if (DVDDiscID(dvd, md5) == 0) {
        static const char hex[] = "0123456789abcdef";
        for (int i = 0; i < 16; i++) {
            out_catalog->disc_id[i * 2] = hex[(md5[i] >> 4) & 0x0F];
            out_catalog->disc_id[i * 2 + 1] = hex[md5[i] & 0x0F];
        }
        out_catalog->disc_id[32] = '\0';
    }

    vmg = ifoOpen(dvd, 0);
    if (!vmg || !vmg->vmgi_mat || !vmg->tt_srpt || !vmg->tt_srpt->title) {
        status = -EINVAL;
        goto cleanup;
    }

    if (out_catalog->volume_id[0] == '\0' && vmg->txtdt_mgi) {
        char name[13] = {0};
        memcpy(name, vmg->txtdt_mgi->disc_name, 12);
        name[12] = '\0';
        pf_trim_ascii(name);
        if (name[0] != '\0') {
            snprintf(out_catalog->volume_id, sizeof(out_catalog->volume_id), "%s", name);
        }
    }

    int32_t title_count = (int32_t)vmg->tt_srpt->nr_of_srpts;
    if (title_count > 0) {
        out_catalog->titles = calloc((size_t)title_count, sizeof(psychoframe_dvd_title_t));
        if (!out_catalog->titles) {
            status = -ENOMEM;
            goto cleanup;
        }
        out_catalog->title_count = title_count;
    }

    for (int32_t t = 0; t < title_count; t++) {
        const title_info_t *ti = &vmg->tt_srpt->title[t];
        psychoframe_dvd_title_t *dst = &out_catalog->titles[t];
        dst->title_index = t + 1;
        dst->title_set_nr = (int32_t)ti->title_set_nr;
        dst->vts_ttn = (int32_t)ti->vts_ttn;
        dst->angle_count = ti->nr_of_angles > 0 ? (int32_t)ti->nr_of_angles : 1;
        dst->fps_num = 30000;
        dst->fps_den = 1001;
        dst->aspect_num = 4;
        dst->aspect_den = 3;
        dst->mpeg_version = 2;
        dst->is_stub = 1;

        if (ti->title_set_nr < 1 || ti->title_set_nr > 99) continue;

        ifo_handle_t *vts = vts_cache[ti->title_set_nr];
        if (!vts) {
            vts = ifoOpen(dvd, (int)ti->title_set_nr);
            vts_cache[ti->title_set_nr] = vts;
        }
        if (!vts || !vts->vtsi_mat || !vts->vts_pgcit || !vts->vts_pgcit->pgci_srp ||
            !vts->vts_ptt_srpt || !vts->vts_ptt_srpt->title) {
            continue;
        }

        const video_attr_t vattr = vts->vtsi_mat->vts_video_attr;
        int vts_is_pal = (vattr.video_format == 1);
        int width = 0;
        int height = vts_is_pal ? 576 : 480;
        switch (vattr.picture_size) {
        case 0: width = 720; break;
        case 1: width = 704; break;
        case 2: width = 352; break;
        case 3: width = 352; height /= 2; break;
        default: width = 720; break;
        }
        dst->coded_width = width;
        dst->coded_height = height;
        dst->aspect_num = vattr.display_aspect_ratio ? 16 : 4;
        dst->aspect_den = vattr.display_aspect_ratio ? 9 : 3;
        dst->mpeg_version = vattr.mpeg_version ? 2 : 1;
        dst->video_standard = vts_is_pal ? 1 : 0;
        dst->fps_num = vts_is_pal ? 25 : 30000;
        dst->fps_den = vts_is_pal ? 1 : 1001;

        if (ti->vts_ttn < 1 || ti->vts_ttn > vts->vts_ptt_srpt->nr_of_srpts) continue;
        const ttu_t *ttu = &vts->vts_ptt_srpt->title[ti->vts_ttn - 1];
        if (!ttu->ptt || ttu->nr_of_ptts == 0) continue;

        uint16_t primary_pgcn = ttu->ptt[0].pgcn;
        if (primary_pgcn < 1 || primary_pgcn > vts->vts_pgcit->nr_of_pgci_srp) continue;
        const pgc_t *primary_pgc = vts->vts_pgcit->pgci_srp[primary_pgcn - 1].pgc;
        if (!primary_pgc) continue;

        dst->pgcn = (int32_t)primary_pgcn;
        dst->cell_count = (int32_t)primary_pgc->nr_of_cells;
        dst->program_count = (int32_t)primary_pgc->nr_of_programs;
        memcpy(dst->palette, primary_pgc->palette, sizeof(dst->palette));

        int rate_bits = (primary_pgc->playback_time.frame_u >> 6) & 0x03;
        int title_is_pal = vts_is_pal;
        if (rate_bits == 3) {
            title_is_pal = 0;
        } else if (rate_bits == 1) {
            title_is_pal = 1;
        }
        dst->video_standard = title_is_pal ? 1 : 0;
        dst->fps_num = title_is_pal ? 25 : 30000;
        dst->fps_den = title_is_pal ? 1 : 1001;

        int first_sector = 0;
        if (primary_pgc->cell_playback && primary_pgc->nr_of_cells > 0) {
            first_sector = (int)primary_pgc->cell_playback[0].first_sector;
        }
        if (vts_css_cache[ti->title_set_nr] < 0) {
            vts_css_cache[ti->title_set_nr] = (int8_t)pf_check_vts_css_encrypted(dvd, (int32_t)ti->title_set_nr, first_sector);
        }
        dst->is_css_encrypted = vts_css_cache[ti->title_set_nr] > 0 ? 1 : 0;

        int32_t ptt_count = (int32_t)ttu->nr_of_ptts;
        dst->chapters = calloc((size_t)ptt_count, sizeof(psychoframe_dvd_chapter_t));
        if (!dst->chapters) {
            status = -ENOMEM;
            goto cleanup;
        }
        dst->chapter_count = ptt_count;

        int64_t running_ticks = 0;
        int has_promising_cell = 0;
        for (int32_t p = 0; p < ptt_count; p++) {
            uint16_t c_pgcn = ttu->ptt[p].pgcn;
            uint16_t c_pgn = ttu->ptt[p].pgn;
            int64_t chap_ticks = 0;

            if (c_pgcn >= 1 && c_pgcn <= vts->vts_pgcit->nr_of_pgci_srp) {
                const pgc_t *c_pgc = vts->vts_pgcit->pgci_srp[c_pgcn - 1].pgc;
                if (c_pgc && c_pgc->program_map && c_pgc->cell_playback &&
                    c_pgn >= 1 && c_pgn <= c_pgc->nr_of_programs) {
                    int start_cell = (int)c_pgc->program_map[c_pgn - 1];
                    int end_cell = (int)c_pgc->nr_of_cells;
                    if (p + 1 < ptt_count && ttu->ptt[p + 1].pgcn == c_pgcn) {
                        uint16_t next_pgn = ttu->ptt[p + 1].pgn;
                        if (next_pgn > c_pgn && next_pgn <= c_pgc->nr_of_programs) {
                            end_cell = (int)c_pgc->program_map[next_pgn - 1] - 1;
                        } else if (next_pgn == c_pgn) {
                            end_cell = start_cell - 1;
                        }
                    }
                    if (start_cell >= 1) {
                        if (end_cell > (int)c_pgc->nr_of_cells) end_cell = (int)c_pgc->nr_of_cells;
                        for (int cell = start_cell; cell <= end_cell; cell++) {
                            const cell_playback_t *cp = &c_pgc->cell_playback[cell - 1];
                            if (cp->block_type == BLOCK_TYPE_ANGLE_BLOCK &&
                                cp->block_mode != BLOCK_MODE_FIRST_CELL) {
                                continue;
                            }
                            if (pf_dvd_time_is_ge_1s(&cp->playback_time)) {
                                has_promising_cell = 1;
                            }
                            chap_ticks += pf_dvd_time_to_90k(&cp->playback_time, title_is_pal);
                        }
                    }
                }
            }

            dst->chapters[p].chapter_index = p + 1;
            dst->chapters[p].start_ticks_90k = running_ticks;
            dst->chapters[p].duration_ticks_90k = chap_ticks;
            running_ticks += chap_ticks;
        }

        int64_t pgc_ticks = pf_dvd_time_to_90k(&primary_pgc->playback_time, title_is_pal);
        dst->duration_ticks_90k = running_ticks > 0 ? running_ticks : pgc_ticks;
        if (dst->duration_ticks_90k > 0 && has_promising_cell && width > 0 && height > 0) {
            dst->is_stub = 0;
        }

        // Active audio tracks filtered by pgc->audio_control[i] & 0x8000
        int max_audio = (int)vts->vtsi_mat->nr_of_vts_audio_streams;
        if (max_audio > 8) max_audio = 8;
        if (max_audio > 0) {
            dst->audio_tracks = calloc((size_t)max_audio, sizeof(psychoframe_dvd_audio_track_t));
            if (!dst->audio_tracks) {
                status = -ENOMEM;
                goto cleanup;
            }
            int32_t out_audio = 0;
            for (int i = 0; i < max_audio; i++) {
                uint16_t ctrl = primary_pgc->audio_control[i];
                if ((ctrl & 0x8000U) == 0) continue;
                const audio_attr_t aattr = vts->vtsi_mat->vts_audio_attr[i];
                int pos = (int)((ctrl & 0x7F00U) >> 8);
                int stream_id = 0;
                int sample_rate = 48000;
                int quant = 0;
                switch (aattr.audio_format) {
                case 0:
                    stream_id = 0x80 + pos;
                    break;
                case 2:
                case 3:
                    stream_id = 0x1C0 + pos;
                    quant = aattr.quantization ? 20 : 16;
                    break;
                case 4:
                    stream_id = 0xA0 + pos;
                    sample_rate = aattr.sample_frequency ? 96000 : 48000;
                    quant = aattr.quantization == 2 ? 24 : (aattr.quantization ? 20 : 16);
                    break;
                case 6:
                    stream_id = 0x88 + pos;
                    quant = aattr.quantization == 2 ? 24 : (aattr.quantization ? 20 : 16);
                    break;
                default:
                    continue;
                }
                int duplicate = 0;
                for (int32_t j = 0; j < out_audio; j++) {
                    if (dst->audio_tracks[j].stream_id == stream_id) {
                        duplicate = 1;
                        break;
                    }
                }
                if (duplicate) continue;

                psychoframe_dvd_audio_track_t *at = &dst->audio_tracks[out_audio];
                at->track_index = out_audio;
                at->stream_id = stream_id;
                at->audio_format = (int32_t)aattr.audio_format;
                at->channels = (int32_t)aattr.channels + 1;
                at->sample_rate = sample_rate;
                at->quantization = quant;
                at->code_extension = (int32_t)aattr.code_extension;
                pf_decode_lang_code(aattr.lang_code, at->lang_code);
                out_audio++;
            }
            dst->audio_track_count = out_audio;
        }

        // Active subpicture tracks filtered by pgc->subp_control[i] & 0x80000000
        int max_subp = (int)vts->vtsi_mat->nr_of_vts_subp_streams;
        if (max_subp > 32) max_subp = 32;
        if (max_subp > 0) {
            dst->subtitle_tracks = calloc((size_t)max_subp, sizeof(psychoframe_dvd_subp_track_t));
            if (!dst->subtitle_tracks) {
                status = -ENOMEM;
                goto cleanup;
            }
            int32_t out_subp = 0;
            for (int i = 0; i < max_subp; i++) {
                uint32_t ctrl = primary_pgc->subp_control[i];
                if ((ctrl & 0x80000000U) == 0) continue;
                const subp_attr_t sattr = vts->vtsi_mat->vts_subp_attr[i];
                uint32_t shift = vattr.display_aspect_ratio ? 16U : 24U;
                int stream_id = 0x20 + (int)((ctrl >> shift) & 0x1FU);
                int duplicate = 0;
                for (int32_t j = 0; j < out_subp; j++) {
                    if (dst->subtitle_tracks[j].stream_id == stream_id) {
                        duplicate = 1;
                        break;
                    }
                }
                if (duplicate) continue;

                psychoframe_dvd_subp_track_t *st = &dst->subtitle_tracks[out_subp];
                st->track_index = out_subp;
                st->stream_id = stream_id;
                st->code_extension = (int32_t)sattr.code_extension;
                st->is_forced = (sattr.code_extension == 9 || sattr.lang_extension == 9) ? 1 : 0;
                pf_decode_lang_code(sattr.lang_code, st->lang_code);
                out_subp++;
            }
            dst->subtitle_track_count = out_subp;
        }
    }

cleanup:
    for (int i = 1; i < 100; i++) {
        if (vts_cache[i]) ifoClose(vts_cache[i]);
    }
    if (vmg) ifoClose(vmg);
    DVDClose(dvd);
    if (status != 0) {
        psychoframe_dvd_catalog_free(out_catalog);
    }
    return status;
}

#else

int psychoframe_dvd_catalog_read(const char *path, psychoframe_dvd_catalog_t *out_catalog) {
    (void)path;
    if (out_catalog) memset(out_catalog, 0, sizeof(*out_catalog));
    return -ENOTSUP;
}

int psychoframe_dvd_probe_css_library(const char *explicit_path, char *resolved_path, size_t resolved_size) {
    (void)explicit_path;
    if (resolved_path && resolved_size > 0) resolved_path[0] = '\0';
    return 0;
}

int psychoframe_dvd_check_title_css_encrypted(const char *path, int32_t title_set_nr) {
    (void)path;
    (void)title_set_nr;
    return -ENOTSUP;
}

#endif
