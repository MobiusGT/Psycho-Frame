#include "CPsychoFramePlacebo.h"
#include <PsychoFramePlaceboDeps/libplacebo/vulkan.h>
#include <PsychoFramePlaceboDeps/libplacebo/renderer.h>
#include <PsychoFramePlaceboDeps/libplacebo/shaders/custom.h>
#include <PsychoFramePlaceboDeps/libplacebo/shaders/sampling.h>
#include <PsychoFramePlaceboDeps/libplacebo/dispatch.h>
#include <dlfcn.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#if !PL_HAVE_DOVI || PL_API_VER != 387
#error Expected the Dolby Vision enabled 387 API
#endif

struct PFSpike {
    void *loader, *icd;
    VkInstance instance;
    PFN_vkDestroyInstance destroy;
    pl_log log;
    pl_vulkan vk;
    pl_gpu gpu;
    pl_cache cache;
    pl_dispatch dispatch;
    pl_renderer renderer;
    pl_shader_obj map;
    pl_tex source, middle, target, el;
    pl_buf upload, download;
    char info[1024];
    double compile;
};

static double now(void) {
    return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) * 1e-6;
}

// Anchor driver discovery to the loaded framework, even inside xctest. Direct loading
// is instance-local and never mutates a host application's Vulkan search paths.
static void *runtime(const char *name) {
    Dl_info origin;
    char path[PATH_MAX];
    if (!dladdr((void *)pl_version, &origin) ||
        strlcpy(path, origin.dli_fname, sizeof(path)) >= sizeof(path)) return NULL;
    char *base = strrchr(path, '/');
    if (!base) return NULL;
    base[1] = 0;
    if (strlcat(path, "Frameworks/", sizeof(path)) >= sizeof(path) ||
        strlcat(path, name, sizeof(path)) >= sizeof(path)) return NULL;
    return dlopen(path, RTLD_NOW | RTLD_LOCAL);
}

static bool start(PFSpike *s) {
    s->loader = runtime("libvulkan.1.dylib");
    s->icd = runtime("libvulkan_kosmickrisp.dylib");
    if (!s->loader || !s->icd) return false;
    PFN_vkGetInstanceProcAddr get = (PFN_vkGetInstanceProcAddr)dlsym(s->loader, "vkGetInstanceProcAddr");
    VkDirectDriverLoadingInfoLUNARG driver = {
        .sType = VK_STRUCTURE_TYPE_DIRECT_DRIVER_LOADING_INFO_LUNARG,
        .pfnGetInstanceProcAddr = (PFN_vkGetInstanceProcAddrLUNARG)dlsym(s->icd, "vk_icdGetInstanceProcAddr")
    };
    if (!get || !driver.pfnGetInstanceProcAddr) return false;
    VkDirectDriverLoadingListLUNARG list = {
        .sType = VK_STRUCTURE_TYPE_DIRECT_DRIVER_LOADING_LIST_LUNARG,
        .mode = VK_DIRECT_DRIVER_LOADING_MODE_EXCLUSIVE_LUNARG,
        .driverCount = 1, .pDrivers = &driver
    };
    const char *extension = VK_LUNARG_DIRECT_DRIVER_LOADING_EXTENSION_NAME;
    VkInstanceCreateInfo info = {
        .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pNext = &list,
        .pApplicationInfo = &(VkApplicationInfo) {
            .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_4
        },
        .enabledExtensionCount = 1, .ppEnabledExtensionNames = &extension
    };
    PFN_vkCreateInstance create = (PFN_vkCreateInstance)get(NULL, "vkCreateInstance");
    if (!create || create(&info, NULL, &s->instance) != VK_SUCCESS) return false;
    s->destroy = (PFN_vkDestroyInstance)get(s->instance, "vkDestroyInstance");
    s->vk = pl_vulkan_create(s->log, pl_vulkan_params(.instance = s->instance, .get_proc_addr = get));
    if (!s->vk) return false;
    s->gpu = s->vk->gpu;
    s->cache = pl_cache_create(pl_cache_params(.max_total_size = 16 * 1024 * 1024));
    pl_gpu_set_cache(s->gpu, s->cache);
    VkPhysicalDeviceDriverProperties drv = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES};
    VkPhysicalDeviceProperties2 props = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &drv};
    PFN_vkGetPhysicalDeviceProperties2 query =
        (PFN_vkGetPhysicalDeviceProperties2)get(s->instance, "vkGetPhysicalDeviceProperties2");
    query(s->vk->phys_device, &props);
    VkPhysicalDeviceProperties p = props.properties;
    snprintf(s->info, sizeof(s->info), "%s | %s %s (driverVersion %u) | Vulkan %u.%u.%u | %s PL_HAVE_DOVI=1",
             p.deviceName, drv.driverName, drv.driverInfo, p.driverVersion, VK_API_VERSION_MAJOR(p.apiVersion),
             VK_API_VERSION_MINOR(p.apiVersion), VK_API_VERSION_PATCH(p.apiVersion), pl_version());
    return drv.driverID == VK_DRIVER_ID_MESA_KOSMICKRISP && p.apiVersion >= VK_API_VERSION_1_4 &&
           pf_evict(s);
}

// API 387 emits a separate CPU duration for shader translation and pipeline creation.
static void timing(void *priv, enum pl_log_level level, const char *message) {
    PFSpike *s = priv;
    double ms;
    if (level <= PL_LOG_ERR) pl_log_simple(stderr, level, message);
    if ((strstr(message, " ms translating SPIR-V") || strstr(message, " ms compiling shader") ||
         strstr(message, " ms creating pipeline")) && sscanf(message, "Spent %lf", &ms) == 1)
        s->compile += ms;
}

PFSpike *pf_create(void) {
    PFSpike *s = calloc(1, sizeof(*s));
    if (!s) return NULL;
    s->log = pl_log_create(PL_API_VER, pl_log_params(.log_cb = timing, .log_priv = s,
                                                     .log_level = PL_LOG_DEBUG));
    if (!start(s)) {
        fprintf(stderr, "KosmicKrisp initialization failed: %s\n", s->info);
        pf_destroy(s);
        return NULL;
    }
    return s;
}

const char *pf_device(PFSpike *s) { return s->info; }

bool pf_evict(PFSpike *s) {
    pl_gpu_finish(s->gpu);
    pl_shader_obj_destroy(&s->map);
    pl_dispatch_destroy(&s->dispatch);
    if (s->renderer) {
        pl_renderer_reset(s->renderer);
        if (!pl_cache_objects(s->cache)) return false;
        pl_cache_reset(s->cache);
        if (pl_cache_objects(s->cache) != 0) return false;
    } else {
        s->renderer = pl_renderer_create(s->log, s->gpu);
    }
    s->dispatch = pl_dispatch_create(s->log, s->gpu);
    return s->renderer && s->dispatch;
}

void pf_destroy(PFSpike *s) {
    if (!s) return;
    if (s->gpu) {
        pl_gpu_finish(s->gpu);
        pl_renderer_destroy(&s->renderer);
        pl_dispatch_destroy(&s->dispatch);
        pl_shader_obj_destroy(&s->map);
        pl_tex_destroy(s->gpu, &s->source);
        pl_tex_destroy(s->gpu, &s->middle);
        pl_tex_destroy(s->gpu, &s->target);
        pl_tex_destroy(s->gpu, &s->el);
        pl_buf_destroy(s->gpu, &s->upload);
        pl_buf_destroy(s->gpu, &s->download);
    }
    pl_vulkan_destroy(&s->vk);
    pl_cache_destroy(&s->cache);
    if (s->destroy) s->destroy(s->instance, NULL);
    pl_log_destroy(&s->log);
    if (s->icd) dlclose(s->icd);
    if (s->loader) dlclose(s->loader);
    free(s);
}

static void pattern(void *data, PFWorkload kind, int w, int h, int variant, bool enhancement) {
    for (int i = 0; i < w * h; i++) {
        int x = i % w;
        if (kind == PFPrecision) {
            float *p = (float *)data + 4*i;
            p[0] = p[1] = p[2] = (x % 8) / 16384.0f;
            p[3] = 1;
            continue;
        }
        int code = x * 1023 / (w - 1);
        if (kind == PFIdentity && variant && i == 511) code++;
        if (kind == PFDolby) code = enhancement ? 544 : 384;
        if (kind == PFDeband) code = 32 + x / 4;
        uint16_t *p = (uint16_t *)data + 4*i;
        p[0] = p[1] = p[2] = code;
        p[3] = UINT16_MAX;
    }
}

static bool dolby(PFSpike *s, int variant, PFMeasurement *m) {
    struct pl_dovi_metadata rpu = {
        .nlq_active = true, .nonlinear = pl_matrix3x3_identity, .linear = pl_matrix3x3_identity
    };
    for (int i = 0; i < 3; i++) {
        rpu.comp[i].num_pivots = 2;
        rpu.comp[i].pivots[1] = 1;
        rpu.comp[i].poly_coeffs[0][1] = variant == 0 ? 1 : 0.875f;
        rpu.nlq[i] = (struct pl_dovi_nlq_data){
            .offset = 512, .deadzone_slope = 1.0f/1024, .hdr_in_max = 0.25f
        };
    }
    struct pl_frame base = {
        .num_planes = 1,
        .planes = {{.texture = s->source, .components = 3, .component_mapping = {0,1,2}}},
        .repr = {.sys = PL_COLOR_SYSTEM_DOLBYVISION, .levels = PL_COLOR_LEVELS_FULL,
                 .bits = {.sample_depth = 16, .color_depth = 10}, .dovi = &rpu},
        .color = pl_color_space_hdr10
    };
    struct pl_frame el = base, dst = base;
    el.planes[0].texture = s->el;
    el.repr.dovi = NULL;
    el.repr.sys = PL_COLOR_SYSTEM_BT_2020_NC;
    if (variant == 2) base.enhancement_layer = &el;
    dst.planes[0].texture = s->target;
    dst.repr = pl_color_repr_rgb;
    m->metadata = base.repr.dovi && base.repr.dovi->nlq_active;
    m->enhancement = base.enhancement_layer && base.enhancement_layer->planes[0].texture;
    struct pl_render_params params = pl_render_fast_params;
    params.disable_fbos = true;
    return pl_render_image(s->renderer, &base, &dst, &params);
}

static bool pass(PFSpike *s, PFWorkload kind, int variant, bool second, pl_tex dst) {
    pl_shader sh = pl_dispatch_begin(s->dispatch);
    struct pl_sample_src src = {.tex = second ? s->middle : s->source, .components = 3};
    const char *body = NULL;
    if (kind == PFDeband) {
        // Seed by content position, independent of dispatch history or renderer lifetime.
        pl_shader_reset(sh, pl_shader_params(.gpu = s->gpu, .index = (uint8_t)variant));
        struct pl_deband_params params = pl_deband_default_params;
        params.threshold = 48.0f / 16.384f;
        params.grain = 32.0f / 8.192f;
        src.scale = 65535.0f / 1023;
        pl_shader_deband(sh, &src, &params);
        body = "color.rgb = round(clamp(color.rgb, 0.0, 1.0) * 1023.0) / 65535.0;";
    } else {
        if (kind == PFRamp && !second) src.scale = 65535.0f / 1023;
        if (!pl_shader_sample_nearest(sh, &src)) goto fail;
        if (kind == PFPrecision) {
            body = second ? "color.rgb = (color.rgb - 1.0) * 16384.0;" : "color.rgb += 1.0;";
        } else if (kind == PFRamp) {
            struct pl_color_space pq = pl_color_space_hdr10, sdr = pl_color_space_srgb;
            pq.hdr.max_luma = 10000;
            pq.hdr.min_luma = 0;
            sdr.hdr.max_luma = 100;
            sdr.hdr.min_luma = 0;
            if (!second) pl_shader_linearize(sh, &pq);
            else {
                struct pl_color_map_params map = pl_color_map_default_params;
                map.tone_mapping_function = &pl_tone_map_spline;
                pl_shader_color_map(sh, &map, pq, sdr, &s->map, true);
            }
        }
    }
    if (body && !pl_shader_custom(sh, &(struct pl_custom_shader){
        .input = PL_SHADER_SIG_COLOR, .output = PL_SHADER_SIG_COLOR, .body = body
    })) goto fail;
    return pl_dispatch_finish(s->dispatch, pl_dispatch_params(.shader = &sh, .target = dst));
fail:
    pl_dispatch_abort(s->dispatch, &sh);
    return false;
}

static bool texture(PFSpike *s, pl_tex *tex, int w, int h, pl_fmt fmt, bool input, bool output) {
    return fmt && pl_tex_recreate(s->gpu, tex, pl_tex_params(
        .w = w, .h = h, .format = fmt, .sampleable = !output, .renderable = !input,
        .host_writable = input, .host_readable = output));
}

bool pf_render(PFSpike *s, PFWorkload kind, int w, int h, int variant, bool strict,
               void *output, size_t capacity, PFMeasurement *m) {
    if (!s || !m || !output || w < 2 || h < 1 || w > 3840 || h > 2160) return false;
    *m = (PFMeasurement){.intermediate = "none"};
    pl_gpu gpu = s->gpu;
    const bool fp = kind == PFPrecision;
    const bool chain = fp || kind == PFRamp;
    const bool fel = kind == PFDolby && variant == 2;
    pl_fmt in = pl_find_fmt(gpu, fp ? PL_FMT_FLOAT : PL_FMT_UNORM, 4, fp ? 32 : 16,
                            fp ? 32 : 16, PL_FMT_CAP_SAMPLEABLE);
    int bits = kind == PFRamp ? 8 : (fp || kind == PFDolby ? 32 : 16);
    pl_fmt out = pl_find_fmt(gpu, bits == 32 ? PL_FMT_FLOAT : PL_FMT_UNORM, 4, bits, bits,
                             PL_FMT_CAP_RENDERABLE | PL_FMT_CAP_HOST_READABLE);
    if (!texture(s, &s->source, w, h, in, true, false) ||
        !texture(s, &s->target, w, h, out, false, true) ||
        (fel && !texture(s, &s->el, w, h, in, true, false))) return false;
    m->input = s->source->params.format->name;
    m->output = s->target->params.format->name;
    if (chain) {
        int depth = fp && variant ? 16 : 32;
        pl_fmt fmt = pl_find_fmt(gpu, PL_FMT_FLOAT, 4, depth, depth,
                                 PL_FMT_CAP_RENDERABLE | PL_FMT_CAP_SAMPLEABLE);
        if (!texture(s, &s->middle, w, h, fmt, false, false)) return false;
        pl_fmt actual = s->middle->params.format;
        m->intermediate = actual->name;
        m->fallback = actual->type != PL_FMT_FLOAT || actual->num_components != 4;
        for (int c = 0; c < 4; c++) m->fallback |= actual->component_depth[c] != 32;
        if (strict && m->fallback) return false;
    }
    size_t bytes = (size_t)w*h*in->texel_size, result = (size_t)w*h*out->texel_size;
    if (capacity != result ||
        !pl_buf_recreate(gpu, &s->upload, pl_buf_params(.size = bytes, .host_mapped = true, .host_writable = true)) ||
        !pl_buf_recreate(gpu, &s->download, pl_buf_params(.size = result, .host_readable = true))) return false;
    pattern(s->upload->data, kind, w, h, variant, false);
    double begin = now();
    if (!pl_tex_upload(gpu, pl_tex_transfer_params(.tex = s->source, .buf = s->upload))) return false;
    pl_gpu_finish(gpu);
    m->base = true;
    if (fel) {
        pattern(s->upload->data, kind, w, h, variant, true);
        if (!pl_tex_upload(gpu, pl_tex_transfer_params(.tex = s->el, .buf = s->upload))) return false;
        pl_gpu_finish(gpu);
    }
    s->compile = 0;
    double uploaded = now();
    if (kind == PFDolby) {
        if (!dolby(s, variant, m)) return false;
    } else {
        if (chain && !pass(s, kind, variant, false, s->middle)) return false;
        if (!pass(s, kind, variant, chain, s->target)) return false;
    }
    pl_gpu_finish(gpu);
    double rendered = now();
    if (!pl_tex_download(gpu, pl_tex_transfer_params(.tex = s->target, .buf = s->download))) return false;
    m->downloads++;
    pl_gpu_finish(gpu);
    if (!pl_buf_read(gpu, s->download, 0, output, result)) return false;
    m->upload_ms = uploaded - begin;
    m->compile_ms = s->compile;
    m->render_ms = rendered - uploaded;
    m->download_ms = now() - rendered;
    return !pl_gpu_is_failed(gpu);
}
