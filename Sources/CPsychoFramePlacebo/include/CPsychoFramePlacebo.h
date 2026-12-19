#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct PFSpike PFSpike;
typedef enum {
    PFIdentity, PFPrecision, PFRamp, PFDolby, PFDeband
} PFWorkload;

typedef struct {
    const char *input, *intermediate, *output;
    double compile_ms, upload_ms, render_ms, download_ms;
    bool fallback, metadata, base, enhancement;
    int downloads;
} PFMeasurement;

PFSpike *pf_create(void);
void pf_destroy(PFSpike *ctx);
const char *pf_device(PFSpike *ctx);
bool pf_evict(PFSpike *ctx);
bool pf_render(PFSpike *ctx, PFWorkload kind, int width, int height, int variant,
               bool strict, void *output, size_t capacity, PFMeasurement *measurement);
