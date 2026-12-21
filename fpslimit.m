#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <pthread.h>
#import <objc/runtime.h>
#import <math.h>
#import <os/lock.h>
#import <stdlib.h>
#import <stdbool.h>
#import <stdio.h>
#import <string.h>

#if defined(__arm64__) || defined(__aarch64__)
  #define CPU_YIELD() __builtin_arm_yield()
#else
  #include <immintrin.h>
  #define CPU_YIELD() _mm_pause()
#endif

typedef struct {
    uint64_t last_frame_time;
    uint64_t interval_ticks;
    uint64_t tick_rem;
    uint64_t rem_accum;
    uint64_t fps;
    CFTimeInterval last_present_target;
    CFTimeInterval last_presented_time;
    uint32_t present_sample_counter;
    bool     phase_locked;
    uint64_t dbg_last_return_ticks;
    CFTimeInterval dbg_last_presented;
    double   dbg_last_lead_ms;
    uint64_t dbg_frame_num;
    os_unfair_lock lock;
    bool     initialized;
} layer_pace_state_t;

@interface NPLayerPaceWrapper : NSObject {
@public
    layer_pace_state_t state;
}
@end

@implementation NPLayerPaceWrapper
@end

static const char kPaceKey = 0;
static os_unfair_lock g_wrap_lock = OS_UNFAIR_LOCK_INIT;
static id<CAMetalDrawable> (*orig_nextDrawable)(id, SEL) = NULL;

static uint64_t g_fps = 0;
static uint64_t g_interval_ticks = 0;
static uint64_t g_tick_rem = 0;
static uint64_t g_spin_margin_ticks = 0;
static double g_ticks_per_sec = 0.0;
static CFTimeInterval g_frame_interval_sec = 0.0;
static bool g_disable_vsync = false;
static bool g_debug = false;
static mach_timebase_info_data_t g_timebase;

static os_unfair_lock g_present_fallback_lock = OS_UNFAIR_LOCK_INIT;
static CFTimeInterval g_present_fallback_target = 0.0;
static CFTimeInterval g_present_fallback_presented = 0.0;
static bool g_present_fallback_locked = false;
static os_unfair_lock g_dbg_gpu_lock = OS_UNFAIR_LOCK_INIT;
static double g_dbg_last_gpu_ms = 0.0;
static bool g_logged_cb_path = false;
static bool g_logged_drawable_path = false;

#define MAX_SWIZZLED_CLASSES 4

typedef struct {
    Class cls;
    void (*orig_present)(id, SEL);
} drawable_hook_t;

typedef struct {
    Class cls;
    void (*orig_present_drawable)(id, SEL, id<MTLDrawable>);
} cb_hook_t;

static os_unfair_lock g_swizzle_lock = OS_UNFAIR_LOCK_INIT;
static drawable_hook_t g_drawable_hooks[MAX_SWIZZLED_CLASSES];
static int g_drawable_hook_count = 0;
static cb_hook_t g_cb_hooks[MAX_SWIZZLED_CLASSES];
static int g_cb_hook_count = 0;
static bool g_cb_hooks_attempted = false;

static inline double ticks_to_ms(uint64_t ticks) {
    return ((double)ticks * (double)g_timebase.numer) / ((double)g_timebase.denom * 1000000.0);
}

static void (*find_orig_drawable_present(Class cls))(id, SEL) {
    os_unfair_lock_lock(&g_swizzle_lock);
    void (*fn)(id, SEL) = NULL;
    for (int i = 0; i < g_drawable_hook_count; i++) {
        if (g_drawable_hooks[i].cls == cls) {
            fn = g_drawable_hooks[i].orig_present;
            break;
        }
    }
    if (!fn && g_drawable_hook_count > 0) {
        fn = g_drawable_hooks[0].orig_present;
    }
    os_unfair_lock_unlock(&g_swizzle_lock);
    return fn;
}

static void (*find_orig_cb_present_drawable(Class cls))(id, SEL, id<MTLDrawable>) {
    os_unfair_lock_lock(&g_swizzle_lock);
    void (*fn)(id, SEL, id<MTLDrawable>) = NULL;
    for (int i = 0; i < g_cb_hook_count; i++) {
        if (g_cb_hooks[i].cls == cls) {
            fn = g_cb_hooks[i].orig_present_drawable;
            break;
        }
    }
    if (!fn && g_cb_hook_count > 0) {
        fn = g_cb_hooks[0].orig_present_drawable;
    }
    os_unfair_lock_unlock(&g_swizzle_lock);
    return fn;
}

static inline CFTimeInterval advance_present_target(CFTimeInterval *last_target,
                                                    CFTimeInterval *last_presented,
                                                    bool *phase_locked,
                                                    CFTimeInterval now,
                                                    CFTimeInterval interval) {
    CFTimeInterval phase_lead = interval * 0.25;
    if (phase_lead > 0.0025) {
        phase_lead = 0.0025;
    }

    bool has_vblank = (*last_presented > 0.0 && (now - *last_presented) < 2.0);
    CFTimeInterval min_lead = now + 1.0 * interval;
    CFTimeInterval target;

    if (*last_target <= 0.0 || *last_target + interval < min_lead) {
        // First frame or fell behind: start ~2 intervals ahead, snapped to hardware vblank if known.
        CFTimeInterval raw = now + 2.0 * interval;
        if (has_vblank) {
            CFTimeInterval anchor = *last_presented - phase_lead;
            double k = ceil((raw - anchor) / interval);
            if (k < 1.0) k = 1.0;
            target = anchor + k * interval;
            *phase_locked = true;
        } else {
            target = raw;
            *phase_locked = false;
        }
    } else {
        target = *last_target + interval;
        if (target > now + 4.5 * interval) {
            CFTimeInterval raw = now + 2.0 * interval;
            if (has_vblank) {
                CFTimeInterval anchor = *last_presented - phase_lead;
                double k = ceil((raw - anchor) / interval);
                if (k < 1.0) k = 1.0;
                target = anchor + k * interval;
                *phase_locked = true;
            } else {
                target = raw;
                *phase_locked = false;
            }
        } else if (has_vblank && !*phase_locked) {
            // One-shot snap once the first real hardware vblank timestamp arrives.
            CFTimeInterval anchor = *last_presented - phase_lead;
            double k = round((target - anchor) / interval);
            CFTimeInterval snapped = anchor + k * interval;
            if (snapped < min_lead) {
                snapped = anchor + ceil((min_lead - anchor) / interval) * interval;
            }
            target = snapped;
            *phase_locked = true;
            if (g_debug) {
                fprintf(stderr, "[notproton-fpslimit] Phase-locked to hardware vblank (lead=%.2fms)\n",
                        phase_lead * 1000.0);
                fflush(stderr);
            }
        } else if (has_vblank && *phase_locked) {
            // Track slow crystal/59.94Hz drift only; ignore >= 3ms vblank jumps to prevent oscillation.
            CFTimeInterval anchor = *last_presented - phase_lead;
            double diff = fmod(target - anchor, interval);
            if (diff < 0.0) diff += interval;
            if (diff > interval * 0.5) diff -= interval;
            if (fabs(diff) > 0.0005 && fabs(diff) < 0.0030) {
                double step = diff * 0.02;
                if (step > 0.00005) step = 0.00005;
                if (step < -0.00005) step = -0.00005;
                target -= step;
            }
        }
    }

    *last_target = target;
    return target;
}

static inline NPLayerPaceWrapper *get_or_create_wrap(id layer);

static CFTimeInterval next_present_time_for_drawable(id<MTLDrawable> drawable) {
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval interval = g_frame_interval_sec;
    CAMetalLayer *layer = nil;
    if ([drawable respondsToSelector:@selector(layer)]) {
        layer = [(id<CAMetalDrawable>)drawable layer];
    }

    if (layer) {
        NPLayerPaceWrapper *wrap = get_or_create_wrap(layer);
        layer_pace_state_t *st = &wrap->state;
        os_unfair_lock_lock(&st->lock);
        CFTimeInterval target = advance_present_target(&st->last_present_target,
                                                       &st->last_presented_time,
                                                       &st->phase_locked,
                                                       now, interval);
        if (g_debug) {
            st->dbg_last_lead_ms = (target - now) * 1000.0;
        }
        os_unfair_lock_unlock(&st->lock);
        return target;
    }

    os_unfair_lock_lock(&g_present_fallback_lock);
    CFTimeInterval target = advance_present_target(&g_present_fallback_target,
                                                   &g_present_fallback_presented,
                                                   &g_present_fallback_locked,
                                                   now, interval);
    os_unfair_lock_unlock(&g_present_fallback_lock);
    return target;
}

static void hook_drawable_present(id self, SEL _cmd) {
    static _Thread_local bool s_in_drawable_present = false;
    if (!s_in_drawable_present && g_frame_interval_sec > 0.0 && !g_disable_vsync) {
        if (g_debug && !g_logged_drawable_path) {
            g_logged_drawable_path = true;
            fprintf(stderr, "[notproton-fpslimit] Path: CAMetalDrawable present -> presentAtTime\n");
            fflush(stderr);
        }
        CFTimeInterval target = next_present_time_for_drawable((id<MTLDrawable>)self);
        s_in_drawable_present = true;
        [(id<CAMetalDrawable>)self presentAtTime:target];
        s_in_drawable_present = false;
        return;
    }

    void (*orig)(id, SEL) = find_orig_drawable_present(object_getClass(self));
    if (orig) {
        orig(self, _cmd);
    }
}

static void hook_cb_presentDrawable(id self, SEL _cmd, id<MTLDrawable> drawable) {
    static _Thread_local bool s_in_cb_present = false;
    if (!s_in_cb_present && drawable && g_frame_interval_sec > 0.0 && !g_disable_vsync) {
        if (g_debug) {
            if (!g_logged_cb_path) {
                g_logged_cb_path = true;
                fprintf(stderr, "[notproton-fpslimit] Path: MTLCommandBuffer presentDrawable: -> atTime\n");
                fflush(stderr);
            }
            [(id<MTLCommandBuffer>)self addCompletedHandler:^(id<MTLCommandBuffer> done) {
                double g = (done.GPUEndTime > done.GPUStartTime)
                    ? (done.GPUEndTime - done.GPUStartTime) * 1000.0
                    : 0.0;
                os_unfair_lock_lock(&g_dbg_gpu_lock);
                g_dbg_last_gpu_ms = g;
                os_unfair_lock_unlock(&g_dbg_gpu_lock);
            }];
        }
        CFTimeInterval target = next_present_time_for_drawable(drawable);
        s_in_cb_present = true;
        [(id<MTLCommandBuffer>)self presentDrawable:drawable atTime:target];
        s_in_cb_present = false;
        return;
    }

    void (*orig)(id, SEL, id<MTLDrawable>) = find_orig_cb_present_drawable(object_getClass(self));
    if (orig) {
        orig(self, _cmd, drawable);
    }
}

static void ensure_drawable_swizzled(Class d_cls) {
    if (!d_cls) return;

    os_unfair_lock_lock(&g_swizzle_lock);
    for (int i = 0; i < g_drawable_hook_count; i++) {
        if (g_drawable_hooks[i].cls == d_cls) {
            os_unfair_lock_unlock(&g_swizzle_lock);
            return;
        }
    }
    if (g_drawable_hook_count >= MAX_SWIZZLED_CLASSES) {
        os_unfair_lock_unlock(&g_swizzle_lock);
        return;
    }

    Method m = class_getInstanceMethod(d_cls, sel_registerName("present"));
    if (m) {
        IMP orig = method_getImplementation(m);
        if (orig != (IMP)hook_drawable_present) {
            Dl_info info;
            bool owned_by_overlay_shim = (dladdr((void *)orig, &info) != 0 &&
                                          info.dli_fname != NULL &&
                                          strstr(info.dli_fname, "overlay-shim") != NULL);
            g_drawable_hooks[g_drawable_hook_count].cls = d_cls;
            g_drawable_hooks[g_drawable_hook_count].orig_present = (void (*)(id, SEL))orig;
            g_drawable_hook_count++;
            if (owned_by_overlay_shim) {
                // overlay-shim bridges Metal 4 present through a Metal 3 command buffer, which our cb hook paces.
                if (g_debug) {
                    fprintf(stderr, "[notproton-fpslimit] Skipped [%s present] (owned by overlay-shim; bridged via command buffer)\n",
                            class_getName(d_cls));
                    fflush(stderr);
                }
            } else {
                method_setImplementation(m, (IMP)hook_drawable_present);
                if (g_debug) {
                    fprintf(stderr, "[notproton-fpslimit] Hooked [%s present] -> presentAtTime\n",
                            class_getName(d_cls));
                    fflush(stderr);
                }
            }
        }
    }
    os_unfair_lock_unlock(&g_swizzle_lock);
}

static void ensure_cb_swizzled_for_class_locked(Class cb_cls) {
    if (!cb_cls) return;

    for (int i = 0; i < g_cb_hook_count; i++) {
        if (g_cb_hooks[i].cls == cb_cls) {
            return;
        }
    }
    if (g_cb_hook_count >= MAX_SWIZZLED_CLASSES) {
        return;
    }

    Method m = class_getInstanceMethod(cb_cls, sel_registerName("presentDrawable:"));
    if (m) {
        IMP orig = method_getImplementation(m);
        if (orig != (IMP)hook_cb_presentDrawable) {
            g_cb_hooks[g_cb_hook_count].cls = cb_cls;
            g_cb_hooks[g_cb_hook_count].orig_present_drawable = (void (*)(id, SEL, id<MTLDrawable>))orig;
            g_cb_hook_count++;
            method_setImplementation(m, (IMP)hook_cb_presentDrawable);
            if (g_debug) {
                fprintf(stderr, "[notproton-fpslimit] Hooked [%s presentDrawable:] -> presentDrawable:atTime:\n",
                        class_getName(cb_cls));
                fflush(stderr);
            }
        }
    }
}

static void ensure_cb_hooks_for_device(id<MTLDevice> dev) {
    if (__atomic_load_n(&g_cb_hooks_attempted, __ATOMIC_ACQUIRE)) {
        return;
    }

    os_unfair_lock_lock(&g_swizzle_lock);
    if (g_cb_hooks_attempted) {
        os_unfair_lock_unlock(&g_swizzle_lock);
        return;
    }

    @autoreleasepool {
        bool created_dev = false;
        if (!dev) {
            dev = MTLCreateSystemDefaultDevice();
            created_dev = (dev != nil);
        }
        if (dev) {
            id<MTLCommandQueue> q = [dev newCommandQueue];
            if (q) {
                id<MTLCommandBuffer> cb1 = [q commandBuffer];
                if (cb1) {
                    ensure_cb_swizzled_for_class_locked(object_getClass(cb1));
                }
                id<MTLCommandBuffer> cb2 = [q commandBufferWithUnretainedReferences];
                if (cb2) {
                    ensure_cb_swizzled_for_class_locked(object_getClass(cb2));
                }
                [q release];
            }
            if (created_dev) {
                [dev release];
            }
        }
    }

    __atomic_store_n(&g_cb_hooks_attempted, true, __ATOMIC_RELEASE);
    os_unfair_lock_unlock(&g_swizzle_lock);
}

static inline NPLayerPaceWrapper *get_or_create_wrap(id layer) {
    NPLayerPaceWrapper *wrap = (NPLayerPaceWrapper *)objc_getAssociatedObject(layer, &kPaceKey);
    if (__builtin_expect(wrap != nil, 1)) {
        return wrap;
    }

    os_unfair_lock_lock(&g_wrap_lock);
    wrap = (NPLayerPaceWrapper *)objc_getAssociatedObject(layer, &kPaceKey);
    if (!wrap) {
        wrap = [[NPLayerPaceWrapper alloc] init];
        wrap->state.fps = g_fps;
        wrap->state.interval_ticks = g_interval_ticks;
        wrap->state.tick_rem = g_tick_rem;
        wrap->state.rem_accum = 0;
        wrap->state.last_present_target = 0.0;
        wrap->state.last_presented_time = 0.0;
        wrap->state.present_sample_counter = 0;
        wrap->state.phase_locked = false;
        wrap->state.dbg_last_return_ticks = 0;
        wrap->state.dbg_last_presented = 0.0;
        wrap->state.dbg_last_lead_ms = 0.0;
        wrap->state.dbg_frame_num = 0;
        wrap->state.lock = OS_UNFAIR_LOCK_INIT;
        wrap->state.initialized = false;
        objc_setAssociatedObject(layer, &kPaceKey, wrap, OBJC_ASSOCIATION_RETAIN);
        [wrap release];
    }
    os_unfair_lock_unlock(&g_wrap_lock);
    return wrap;
}

static inline void pace_frame(layer_pace_state_t *st, uint64_t *out_target, bool *out_slept) {
    if (out_target) *out_target = 0;
    if (out_slept) *out_slept = false;

    static _Thread_local bool s_qos_set = false;
    if (!s_qos_set) {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        s_qos_set = true;
    }

    os_unfair_lock_lock(&st->lock);

    uint64_t now = mach_absolute_time();
    if (!st->initialized) {
        st->last_frame_time = now;
        st->initialized = true;
        os_unfair_lock_unlock(&st->lock);
        return;
    }

    // Fractional Bresenham remainder carryover
    st->rem_accum += st->tick_rem;
    uint64_t extra = st->rem_accum / st->fps;
    st->rem_accum %= st->fps;

    uint64_t target = st->last_frame_time + st->interval_ticks + extra;

    // Work-Compensated Check:
    // If the GPU/driver already took longer than the frame interval (now >= target),
    // do not sleep and drop debt so the pipeline never cascades into hitches.
    if (now >= target) {
        st->last_frame_time = now;
        os_unfair_lock_unlock(&st->lock);
        return;
    }

    st->last_frame_time = target;
    os_unfair_lock_unlock(&st->lock);

    if (out_target) *out_target = target;
    if (out_slept) *out_slept = true;

    // Hybrid wait: kernel sleep until spin margin, then yield-spin for tight wake accuracy
    if (target > now + g_spin_margin_ticks) {
        mach_wait_until(target - g_spin_margin_ticks);
    }

    while (mach_absolute_time() < target) {
        CPU_YIELD();
    }
}

static inline void pace_before_acquire_for_present(layer_pace_state_t *st, uint64_t *out_target, bool *out_slept) {
    if (out_target) *out_target = 0;
    if (out_slept) *out_slept = false;

    os_unfair_lock_lock(&st->lock);
    CFTimeInterval last_target = st->last_present_target;
    bool locked = st->phase_locked;
    os_unfair_lock_unlock(&st->lock);

    if (!locked || last_target <= 0.0) {
        return;
    }

    // Keep swapchain ~1.75 frames ahead instead of letting all 3 drawables pile up (~50ms -> ~29ms at 60 FPS).
    CFTimeInterval wake_time = last_target - 0.75 * g_frame_interval_sec;
    CFTimeInterval wait_sec = wake_time - CACurrentMediaTime();
    if (wait_sec <= 0.0002 || wait_sec > 2.5 * g_frame_interval_sec) {
        return;
    }

    static _Thread_local bool s_qos_set = false;
    if (!s_qos_set) {
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        s_qos_set = true;
    }

    uint64_t now_ticks = mach_absolute_time();
    uint64_t wait_ticks = (uint64_t)(wait_sec * g_ticks_per_sec);
    uint64_t target_ticks = now_ticks + wait_ticks;
    if (out_target) *out_target = target_ticks;
    if (out_slept) *out_slept = true;

    if (target_ticks > now_ticks + g_spin_margin_ticks) {
        mach_wait_until(target_ticks - g_spin_margin_ticks);
    }
    while (mach_absolute_time() < target_ticks) {
        CPU_YIELD();
    }
}

static id<CAMetalDrawable> hook_nextDrawable(id self, SEL _cmd) {
    CAMetalLayer *layer = (CAMetalLayer *)self;
    if (g_disable_vsync && layer.displaySyncEnabled) {
        layer.displaySyncEnabled = NO;
    }

    bool use_cpu_pace = (g_fps > 0 && g_disable_vsync);
    bool use_present_pace = (g_fps > 0 && !g_disable_vsync);

    if (use_present_pace && !__atomic_load_n(&g_cb_hooks_attempted, __ATOMIC_ACQUIRE)) {
        ensure_cb_hooks_for_device(layer.device);
    }

    if (__builtin_expect(!g_debug, 1)) {
        if (use_cpu_pace) {
            // Pace before acquiring the drawable so swapchain drawables are never held during sleep.
            NPLayerPaceWrapper *wrap = get_or_create_wrap(self);
            pace_frame(&wrap->state, NULL, NULL);
        } else if (use_present_pace) {
            NPLayerPaceWrapper *wrap = get_or_create_wrap(self);
            pace_before_acquire_for_present(&wrap->state, NULL, NULL);
        }

        id<CAMetalDrawable> drawable = orig_nextDrawable(self, _cmd);
        if (drawable && use_present_pace) {
            ensure_drawable_swizzled(object_getClass(drawable));
            NPLayerPaceWrapper *wrap = get_or_create_wrap(self);
            os_unfair_lock_lock(&wrap->state.lock);
            bool need_sample = !wrap->state.phase_locked || ((++wrap->state.present_sample_counter % 30) == 0);
            os_unfair_lock_unlock(&wrap->state.lock);
            if (need_sample) {
                [drawable addPresentedHandler:^(id<MTLDrawable> d) {
                    CFTimeInterval pt = d.presentedTime;
                    if (pt > 0.0) {
                        os_unfair_lock_lock(&wrap->state.lock);
                        if (pt > wrap->state.last_presented_time) {
                            wrap->state.last_presented_time = pt;
                        }
                        os_unfair_lock_unlock(&wrap->state.lock);
                    }
                }];
            }
        }
        return drawable;
    }

    NPLayerPaceWrapper *wrap = get_or_create_wrap(self);
    uint64_t pace_target = 0;
    bool did_sleep = false;

    uint64_t t_enter = mach_absolute_time();
    if (use_cpu_pace) {
        pace_frame(&wrap->state, &pace_target, &did_sleep);
    } else if (use_present_pace) {
        pace_before_acquire_for_present(&wrap->state, &pace_target, &did_sleep);
    }
    uint64_t t_post_pace = mach_absolute_time();

    id<CAMetalDrawable> drawable = orig_nextDrawable(self, _cmd);
    uint64_t t_post_acquire = mach_absolute_time();
    if (!drawable) {
        return nil;
    }

    if (use_present_pace) {
        ensure_drawable_swizzled(object_getClass(drawable));
    }

    layer_pace_state_t *st = &wrap->state;
    os_unfair_lock_lock(&st->lock);
    uint64_t prev_ret = st->dbg_last_return_ticks;
    st->dbg_last_return_ticks = t_post_acquire;
    uint64_t frame_num = ++st->dbg_frame_num;
    os_unfair_lock_unlock(&st->lock);

    double work_ms = (prev_ret > 0 && t_enter >= prev_ret) ? ticks_to_ms(t_enter - prev_ret) : 0.0;
    double sleep_ms = (t_post_pace >= t_enter) ? ticks_to_ms(t_post_pace - t_enter) : 0.0;
    double over_ms = (did_sleep && t_post_pace > pace_target) ? ticks_to_ms(t_post_pace - pace_target) : 0.0;
    double acq_ms = (t_post_acquire >= t_post_pace) ? ticks_to_ms(t_post_acquire - t_post_pace) : 0.0;
    double tot_ms = (prev_ret > 0 && t_post_acquire >= prev_ret) ? ticks_to_ms(t_post_acquire - prev_ret) : 0.0;
    int sync_on = layer.displaySyncEnabled ? 1 : 0;
    unsigned long max_d = (unsigned long)layer.maximumDrawableCount;
    double target_ms = (g_fps > 0) ? (1000.0 / (double)g_fps) : 0.0;

    [drawable addPresentedHandler:^(id<MTLDrawable> d) {
        CFTimeInterval pt = d.presentedTime;
        os_unfair_lock_lock(&wrap->state.lock);
        double pres_ms = (pt > 0.0 && wrap->state.dbg_last_presented > 0.0)
            ? (pt - wrap->state.dbg_last_presented) * 1000.0
            : 0.0;
        if (pt > 0.0) {
            wrap->state.dbg_last_presented = pt;
            if (pt > wrap->state.last_presented_time) {
                wrap->state.last_presented_time = pt;
            }
        }
        double lead_ms = wrap->state.dbg_last_lead_ms;
        os_unfair_lock_unlock(&wrap->state.lock);

        os_unfair_lock_lock(&g_dbg_gpu_lock);
        double gpu_ms = g_dbg_last_gpu_ms;
        os_unfair_lock_unlock(&g_dbg_gpu_lock);

        bool log_it = (frame_num <= 5) || (frame_num % 60 == 0) || (acq_ms > 2.0) ||
            (target_ms > 0.0 && (tot_ms > target_ms * 1.08 || tot_ms < target_ms * 0.92 ||
                                 pres_ms > target_ms * 1.15 ||
                                 (pres_ms > 0.0 && pres_ms < target_ms * 0.85)));
        if (log_it) {
            fprintf(stderr,
                    "[notproton-fpslimit] f=%llu work=%.2f sleep=%.2f over=%.2f acq=%.2f tot=%.2f pres=%.2f sync=%d gpu=%.2f maxD=%lu lead=%.1f\n",
                    frame_num, work_ms, sleep_ms, over_ms, acq_ms, tot_ms, pres_ms, sync_on, gpu_ms, max_d, lead_ms);
            fflush(stderr);
        }
    }];

    return drawable;
}

static uint64_t parse_fps_env(const char *s) {
    if (!s || !*s) {
        return 0;
    }

    char *end = NULL;
    double val = strtod(s, &end);
    if (end == s || !isfinite(val) || val < 2.0) {
        return 0;
    }

    if (val > 1000.0) {
        val = 1000.0;
    }

    return (uint64_t)(val + 0.5);
}

__attribute__((constructor))
static void np_fpslimit_init(void) {
    g_fps = parse_fps_env(getenv("FPS_LIMIT"));
    if (g_fps == 0) {
        g_fps = parse_fps_env(getenv("NOTPROTON_ENV_FPS_LIMIT"));
    }
    if (g_fps == 0) {
        g_fps = parse_fps_env(getenv("NOTPROTON_FPS_LIMIT"));
    }

    const char *no_vsync_env = getenv("FPS_NO_VSYNC");
    if (!no_vsync_env) no_vsync_env = getenv("NOTPROTON_FPS_NO_VSYNC");
    if (!no_vsync_env) no_vsync_env = getenv("NOTPROTON_NO_VSYNC");
    if (!no_vsync_env) no_vsync_env = getenv("NOTPROTON_ENV_FPS_NO_VSYNC");
    if (no_vsync_env && (strcmp(no_vsync_env, "1") == 0 || strcmp(no_vsync_env, "true") == 0)) {
        g_disable_vsync = true;
    }
    const char *vsync_off = getenv("FPS_VSYNC");
    if (!vsync_off) vsync_off = getenv("NOTPROTON_FPS_VSYNC");
    if (vsync_off && strcmp(vsync_off, "0") == 0) {
        g_disable_vsync = true;
    }

    const char *debug_env = getenv("FPS_DEBUG");
    if (!debug_env) debug_env = getenv("NOTPROTON_ENV_FPS_DEBUG");
    if (!debug_env) debug_env = getenv("NOTPROTON_FPS_DEBUG");
    if (debug_env && (strcmp(debug_env, "1") == 0 || strcmp(debug_env, "true") == 0)) {
        g_debug = true;
    }

    if (g_fps == 0 && !g_disable_vsync && !g_debug) {
        return;
    }

    if (g_fps > 0 || g_debug) {
        mach_timebase_info(&g_timebase);
    }

    if (g_fps > 0) {
        g_frame_interval_sec = 1.0 / (double)g_fps;
        g_ticks_per_sec = (1000000000.0 * (double)g_timebase.denom) / (double)g_timebase.numer;

        uint64_t ticks_per_sec = (1000000000ULL * (uint64_t)g_timebase.denom) / (uint64_t)g_timebase.numer;
        g_interval_ticks = ticks_per_sec / g_fps;
        g_tick_rem = ticks_per_sec % g_fps;

        g_spin_margin_ticks = (1500000ULL * (uint64_t)g_timebase.denom) / (uint64_t)g_timebase.numer;
        if (g_spin_margin_ticks > g_interval_ticks / 4) {
            g_spin_margin_ticks = g_interval_ticks / 4;
        }
    }

    Class layer_cls = objc_getClass("CAMetalLayer");
    if (layer_cls) {
        Method m = class_getInstanceMethod(layer_cls, sel_registerName("nextDrawable"));
        if (m) {
            orig_nextDrawable = (id<CAMetalDrawable>(*)(id, SEL))method_getImplementation(m);
            method_setImplementation(m, (IMP)hook_nextDrawable);
        }
    }

    if (g_fps > 0 && !g_disable_vsync) {
        fprintf(stderr, "[notproton-fpslimit] Active: target %llu FPS (mode: presentAtTime %.4fs, vsync: app%s)\n",
                g_fps, g_frame_interval_sec, g_debug ? ", debug: on" : "");
    } else if (g_fps > 0) {
        fprintf(stderr, "[notproton-fpslimit] Active: target %llu FPS (mode: cpu-paced, vsync: disabled%s)\n",
                g_fps, g_debug ? ", debug: on" : "");
    } else if (g_disable_vsync) {
        fprintf(stderr, "[notproton-fpslimit] Active: uncapped (vsync: disabled%s)\n",
                g_debug ? ", debug: on" : "");
    } else {
        fprintf(stderr, "[notproton-fpslimit] Active: uncapped (vsync: enabled, debug: on)\n");
    }
}
