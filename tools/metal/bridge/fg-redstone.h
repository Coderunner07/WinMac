// SPDX-License-Identifier: GPL-3.0-or-later
// WINMAC_REDSTONE_FG=1 (off unless set; needs WINMAC_REDSTONE_ROOT and the Metal 4 presenter): the picture in between comes from AMD
// Redstone (redstone.h) and not from MetalFX. Included by mtl4-fx.h ahead of present_mtl4_body_impl.
//
// Two halves. K_TEMPORAL_UPSCALE takes the title's depth and motion into a place of ours (rs_take_place, mtl4-cmd-submit.h). The present
// keeps the title's picture beside them (rs_keep), encodes the network's order (rs_order) and gives it to the line of redstone-line.h,
// which hands everything over in its turn. Whatever is missing or goes wrong, the title's own picture is shown, and MetalFX makes the
// pictures in between from the next one on (redstone-choice.h).
//
// What becomes of the other parts of frame generation while Redstone makes a picture:
//   projection, the settle step, repair of edges and the colour guard   off: they are ways to make a picture, or mend what MetalFX makes
//                                              of moving edges. The network does both itself, from the same depth and motion
//   the HUD in the title's picture (fg-ui-split.h, fg-scene.h)          the network only sees the scene. rs_lay puts the HUD on top of the
//                                              made picture as it is, so that it is neither smeared nor moved; in HDR10 by the HUD's own cover
//   HDR10                                      the network takes no pictures of 10 bits. Such a one is kept in 16 (rs_kept), its PQ codes as
//                                              they are: steps of PQ are as even to the eye as those of sRGB, which light is not. The made one
//                                              is in codes as well, the title's own is shown from its copy, and both go to the window by the
//                                              same programs: a difference in brightness would flicker with every picture
//   the HUD in a plane of its own (a->overlay)                          never in what the network sees, and drawn over both pictures
//   the HUD's own motion (fg-overlay.h)                                 off: it lives in the settle step's order. Both pictures show the same HUD
//   spacing, on-step                           only with WINMAC_FG_LATE=0 and on the GPU's own way. Else every picture has times of its own
//                                              (fg-redstone-plan.h, fg-redstone-neural.h)
//   three pictures for one (fg-triple.h)       off: two at a third and two thirds come out of the settle step alone. Redstone has WINMAC_FG_PICTURES
//   WINMAC_METALFX_FG_HITCH_SKIP               off: behind a long gap the network begins a new history by itself
#pragma once
#include "redstone-line.h"
#include "fg-redstone-plan.h"

struct rs_texture { __strong id<MTLTexture> t; u64 is[4]; };
struct rs_place {
    struct rs_texture depth, motion;        // in the network's own units, written with the title's upscale
    struct rs_texture color;                // what the network goes by: the title's picture, without its HUD where that is told apart
    struct rs_texture whole;                // then the title's picture with it
    struct rs_texture cover;                // and in HDR10 how much of a pixel the HUD covers (fg-scene.h)
    struct rs_texture overlay;              // the title's HUD where that has a plane of its own. It draws the next one there while this one may still wait for its turn
};
// All under submit_lock.
enum { RS_IN_LINE = 3 };
static struct rs_place rs_places[RL_PLACES];
static struct rs_texture rs_out[RL_OUTS], rs_row[RL_OUTS][2];     // the one in the middle; and those beside it, with more than one made picture ahead of a real one
static struct rs_texture rs_laid[RL_OUTS][PLAN_MOST];              // each of them with the HUD on top
static NSArray *rs_onto;                    // something to draw to for each made picture this one may have ahead of it: the window's, or WinMacLate
static int rs_two = -1;                     // so many the plan wants (rp_two)
static u64 rs_held;                         // how long the title waited for all that, ns
static int rs_taken = -1;                   // the place with this picture's depth and motion, from the upscale to the present
static int rs_before = -1;                  // the place of the picture before
static BOOL rs_before_apart, rs_before_pq;  // that one has no HUD; and holds the PQ codes of HDR10
static int rs_anew = 1;                     // the network's history starts afresh
static unsigned rs_chain;                   // counts those starts (redstone-line.h)
static id<MTLCommandQueue> rs_queue;
static id<MTLSharedEvent> rs_event;         // reaches a made picture's number when that is done
static u64 rs_number;
static _Atomic int rs_queue_lost;           // the GPU lost an order of it: macOS may run nothing more of that queue
static BOOL rs_lined;                         // a picture went through the line since it was last found empty. The presenting thread's, like the next one
static unsigned rs_leaving;                 // so many pictures in a row were shown in the line's turn though Redstone makes them no more
static _Atomic int rs_seen;                 // made pictures that went to the window since the last present, for the counter

@class WinMacRedAhead;
struct rs_turn {
    BOOL ours;                              // this picture is kept in a place of ours, and shown from there in its turn
    BOOL asks;                              // and the network is asked for one ahead of it: Redstone's depth and motion are there
    int place, out;
    int n;                                  // so many made pictures are to be shown ahead of the title's own
    struct { __unsafe_unretained id<MTLTexture> t; __unsafe_unretained id<CAMetalDrawable> to; u64 number; double at; } made[PLAN_MOST];    // `number`: rs_event has it when that one is done; `at`: when it is to show, 0: at once
    BOOL quick;                             // the first of them is done with the network's first act
    double real_at, gap;                    // when the title's own is to show; 0: `gap` behind the made one, or at once without one
    BOOL pq;                                // PQ codes and not those of sRGB
    BOOL apart, covered;                    // the network sees no HUD; and its cover is known
    WinMacRedHold *hold;                    // whoever draws from these textures keeps it
    WinMacRedJob *job;                      // nil: no order goes to the network, and the title's own is shown alone
    WinMacRedAhead *ahead;                  // or the picture goes over the Neural Engine, with `job` as its first act
    id<MTLTexture> real, overlay;           // the title's own picture, and its HUD
};

static id<MTLTexture> rs_ensure(struct rs_texture *x, NSUInteger w, NSUInteger h, MTLPixelFormat format, MTLTextureUsage usage, NSMutableArray *keep)
{
    return mfx_ensure_private_tex(&x->t, &x->is[0], &x->is[1], &x->is[2], &x->is[3], w, h, format, usage, keep);
}
static void rs_say(const char *line) { if (line[0]) fprintf(stderr, "winmac_metal: %s\n", line); }

// An order of the network's is over: what it cost, or what is told of an error. On a thread of Metal's.
static void rs_spent(id<MTLCommandBuffer> done, const char *what)
{
    const BOOL well = done.status == MTLCommandBufferStatusCompleted;
    const double from = done.GPUStartTime, to = done.GPUEndTime;
    gg_note(what, done.kernelStartTime, from, to);      // when macOS took it up, which is right behind the hand-over
    if (well) { if (gpu_word && to > from && to - from < 60) atomic_fetch_add(gpu_word, (u64)((to - from) * 1e9)); return; }
    if (error_word) atomic_fetch_add(error_word, 1);
    note_present_error(done.error);
    atomic_store(&rs_queue_lost, 1);
    static _Atomic int said;
    if (atomic_fetch_add(&said, 1) < 4)
        fprintf(stderr, "winmac_metal: an order of AMD Redstone failed (code %ld): %s\n", (long)done.error.code, done.error.localizedDescription.UTF8String ?: "?");
}

#include "fg-redstone-neural.h"

// The title's HUD on top of the made picture, for one whose network only saw the scene. All of the HUD is the one of the title's next picture,
// and so is what is seen through it: a panel that lets the scene through also blurs it, and a piece of the made scene, sharp and at another
// place, stands out there. So a pixel at which the title's picture differs from its scene at all is the title's own, as in the settle step
// (fg-settle-source.h). How much it differs says nothing: a light panel over a white line is almost the line.
//
// Where a panel happens to have just the colour of the scene behind it, for a few pixels, those around it tell: the most of them are the HUD's.
// With the HUD's cover (HDR10, fg-scene.h) nothing has to be guessed. Only its faint ends, a shadow under a letter, go with the made scene.
// Its program is made in the background when it is first asked for. nil: not yet.
static id<MTLComputePipelineState> rs_lay_program(void)
{
    static id<MTLComputePipelineState> pso;
    static _Atomic int there;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *e = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:
            @"#include <metal_stdlib>\nusing namespace metal;\n"
            @"static bool hud(texture2d<float, access::read> scene, texture2d<float, access::read> whole, int2 p, float least) {\n"
            @"    uint2 q = uint2(clamp(p, int2(0), int2(scene.get_width(), scene.get_height()) - 1));\n"
            @"    return any(abs(whole.read(q).rgb - scene.read(q).rgb) > least);\n"
            @"}\n"
            @"constant int2 around[8] = { int2(4, 0), int2(-4, 0), int2(0, 4), int2(0, -4), int2(3, 3), int2(-3, 3), int2(3, -3), int2(-3, -3) };\n"
            @"kernel void rs_lay(texture2d<float, access::read> made [[texture(0)]], texture2d<float, access::read> scene [[texture(1)]],\n"
            @"    texture2d<float, access::read> whole [[texture(2)]], texture2d<float, access::read> cover [[texture(3)]],\n"
            @"    texture2d<float, access::write> to [[texture(4)]], constant uint &covered [[buffer(0)]], constant float &least [[buffer(1)]],\n"
            @"    uint2 p [[thread_position_in_grid]], uint2 group [[threadgroup_position_in_grid]], uint i [[thread_index_in_threadgroup]],\n"
            @"    threadgroup atomic_uint &some [[threadgroup(0)]]) {\n"
            @"    float3 m = made.read(p).rgb, b = scene.read(p).rgb, w = whole.read(p).rgb;\n"
            @"    if (covered) {\n"
            @"        float c = cover.read(p).r;\n"
            @"        to.write(float4(mix(saturate(w + (m - b) * (1.0f - c)), w, smoothstep(0.02f, 0.10f, c)), 1), p);\n"
            @"        return;\n"
            @"    }\n"
            // Most of a picture is far from any HUD: that is told once for each 8 x 8 pixels.
            @"    if (i == 0) atomic_store_explicit(&some, 0u, memory_order_relaxed);\n"
            @"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
            @"    bool own = any(abs(w - b) > least);\n"
            @"    if (own) atomic_store_explicit(&some, 1u, memory_order_relaxed);\n"
            @"    if (i < 8) { if (hud(scene, whole, int2(group * 8 + 4) + around[i] * 3, least)) atomic_store_explicit(&some, 1u, memory_order_relaxed); }\n"
            @"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
            @"    if (!own && atomic_load_explicit(&some, memory_order_relaxed)) {\n"
            @"        uint near = 0, far = 0;\n"
            @"        for (uint k = 0; k < 8; k++) { near += hud(scene, whole, int2(p) + around[k], least); far += hud(scene, whole, int2(p) + around[k] * 3, least); }\n"
            @"        own = near > 5 || far > 5;\n"
            @"    }\n"
            @"    to.write(float4(own ? w : m, 1), p);\n"
            @"}\n" options:nil error:&e];
        id<MTLFunction> f = [lib newFunctionWithName:@"rs_lay"];
        pso = f ? [device newComputePipelineStateWithFunction:f error:&e] : nil;
        if (pso) atomic_store(&there, 1);
        else {
            fprintf(stderr, "winmac_metal: MetalFX makes the pictures in between: AMD Redstone's program for the HUD was not made: %s\n", e.localizedDescription.UTF8String ?: "?");
            rs_choose(&rs_choice, 0);
        }
    }); });
    return atomic_load(&there) ? pso : nil;
}

// At the upscale: where this picture's depth and motion go. NO: MetalFX's turn, or there is no place. Then this picture has none made ahead of it.
static BOOL rs_take_place(NSUInteger w, NSUInteger h, NSMutableArray *keep, id<MTLTexture> __strong *depth, id<MTLTexture> __strong *motion)
{
    if (fg_ui_split_enabled) rs_lay_program();
    // With so many in the line the network is behind: one more would only wait there, and keep two places meanwhile.
    if (atomic_load(&rl_under_way) >= RS_IN_LINE) return NO;
    if (rs_taken < 0) rs_taken = rl_place_free(rs_before, -1);
    if (rs_taken < 0) return NO;
    struct rs_place *p = &rs_places[rs_taken];
    const MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    *depth = rs_ensure(&p->depth, w, h, MTLPixelFormatR32Float, usage, keep);
    *motion = rs_ensure(&p->motion, w, h, MTLPixelFormatRG16Float, usage, keep);
    return *depth && *motion;
}

// A picture without Redstone: the next one of it goes on from nothing.
static void rs_forget(void)
{
    rs_taken = rs_before = -1;
    rs_anew = 1;
}

static BOOL rs_ten(MTLPixelFormat format) { return format == MTLPixelFormatRGB10A2Unorm || format == MTLPixelFormatBGR10A2Unorm; }
// What a picture is kept in and made in: its own format, 16 bits for one of 10. A code of 10 bits comes back from there as it was.
static MTLPixelFormat rs_kept(MTLPixelFormat format) { return rs_ten(format) ? MTLPixelFormatRGBA16Float : format; }
// The program for that copy, made in the background when the first such picture comes. nil: not yet, or it cannot be made (then `*never`).
static id<MTLComputePipelineState> rs_codes_program(BOOL *never)
{
    static id<MTLComputePipelineState> pso;
    static _Atomic int there;                       // 1 it is, -1 it never will be
    static dispatch_once_t once;
    dispatch_once(&once, ^{ dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *e = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:
            @"#include <metal_stdlib>\nusing namespace metal;\n"
            @"kernel void rs_codes(texture2d<float, access::read> from [[texture(0)]], texture2d<float, access::write> to [[texture(1)]],\n"
            @"    uint2 p [[thread_position_in_grid]]) { to.write(float4(from.read(p).rgb, 1), p); }\n" options:nil error:&e];
        id<MTLFunction> f = [lib newFunctionWithName:@"rs_codes"];
        pso = f ? [device newComputePipelineStateWithFunction:f error:&e] : nil;
        if (!pso) fprintf(stderr, "winmac_metal: AMD Redstone: the program that keeps HDR10 pictures was not made: %s\n", e.localizedDescription.UTF8String ?: "?");
        atomic_store(&there, pso ? 1 : -1);
    }); });
    const int is = atomic_load(&there);
    if (never) *never = is < 0;
    return is > 0 ? pso : nil;
}

// With every picture that has depth and motion, whoever's: who makes the next one. 1: Redstone is ready for this size.
static int rs_decide(id<MTLTexture> src, NSUInteger in_w, NSUInteger in_h, BOOL pq)
{
    char why[400] = "", line[600];
    if (!src || !in_w || !in_h) return 0;
    const struct rs_size of = { rs_kept(src.pixelFormat), src.width, src.height, in_w, in_h };
    int ready = redstone_ready((MTLPixelFormat)of.format, of.w, of.h, in_w, in_h, why, sizeof why);
    if (rs_ten(src.pixelFormat)) {
        BOOL never = NO;
        if (!pq) { ready = -1; snprintf(why, sizeof why, "a picture of 10 bits that is not HDR10"); }      // the network takes 16 bits for PQ codes
        else if (!rs_codes_program(&never) && ready >= 0) {
            ready = never ? -1 : 0;
            if (never) snprintf(why, sizeof why, "HDR10 pictures cannot be kept (see the line before)");
        }
    }
    if (ready < 0) atomic_store(&rs_lacks_size, !redstone_has_size(of.w, of.h, in_w, in_h));
    rs_next(&rs_choice, rl_now(), of, ready, why, line, sizeof line);
    rs_say(line);
    return ready > 0;
}

static void rs_swap(struct rs_texture *x, id<MTLTexture> __strong *t, u64 *w, u64 *h, u64 *format, u64 *usage)
{
    u64 *const is[4] = { w, h, format, usage };
    id<MTLTexture> const mine = x->t;
    x->t = *t;
    *t = mine;
    for (int i = 0; i < 4; i++) { const u64 n = x->is[i]; x->is[i] = *is[i]; *is[i] = n; }
}

// The title's picture (and its HUD) goes into the place, on the title's queue. All that is shown of it comes from there: the title may
// have to wait for nobody. `split`: fg_curr_color has the scene without the HUD, `layered`: and fg_scene_cover the HUD's cover.
static BOOL rs_keep(struct rs_turn *t, id<MTLTexture> src, id<MTLTexture> overlay, BOOL split, BOOL layered, BOOL pq, u64 frame_id,
                    id<MTL4CommandQueue> q4) API_AVAILABLE(macos(26.0))
{
    const int at = rs_taken;
    rs_taken = -1;
    if (at < 0) return NO;
    struct rs_place *p = &rs_places[at];
    NSMutableArray *keep = [NSMutableArray new];
    const NSUInteger w = src.width, h = src.height;
    if (split && (fg_curr_color.width != w || fg_curr_color.height != h || fg_curr_color.pixelFormat != src.pixelFormat)) split = NO;
    // Ten bits into sixteen: that is drawn and not copied, the scene without its HUD as well.
    const MTLPixelFormat format = rs_kept(src.pixelFormat);
    id<MTLComputePipelineState> const codes = format != src.pixelFormat ? rs_codes_program(NULL) : nil;
    if (format != src.pixelFormat && (!codes || !(src.usage & MTLTextureUsageShaderRead))) return NO;
    if (split) {
        // Written ahead of the HUD on the title's queue. The place gets it, and the next one goes where the last user of this place is through.
        if (!codes) rs_swap(&p->color, &fg_curr_color, &fg_curr_w, &fg_curr_h, &fg_curr_fmt, &fg_curr_usage);
        t->covered = layered && fg_scene_cover.width == w && fg_scene_cover.height == h;
        if (t->covered) rs_swap(&p->cover, &fg_scene_cover, &fg_scene_cw, &fg_scene_ch, &fg_scene_cfmt, &fg_scene_cusage);
    }
    const MTLTextureUsage usage = MTLTextureUsageShaderRead | (codes ? MTLTextureUsageShaderWrite : 0);
    id<MTLTexture> to = rs_ensure(split ? &p->whole : &p->color, w, h, format, usage, keep);
    id<MTLTexture> scene = codes && split ? rs_ensure(&p->color, w, h, format, usage, keep) : nil;
    if (codes && split && !scene) return NO;
    id<MTLTexture> over = overlay ? rs_ensure(&p->overlay, overlay.width, overlay.height, overlay.pixelFormat, MTLTextureUsageShaderRead, keep) : nil;
    if (!to || (overlay && !over)) return NO;
    const int slot = (int)(mtl4_pres_idx++ & (MTL4_PRES_RING - 1));
    if (!mtl4_wait_sem(mtl4_pres_sem[slot], "present_redstone")) return NO;
    os_unfair_lock_lock(&residency_lock);
    drain_pending_residency();
    if (residency_dirty) { pace_residency(residency); if (keep_ms() || detach_on()) keep_resident(); residency_dirty = 0; }
    os_unfair_lock_unlock(&residency_lock);

    id<MTL4CommandAllocator> alloc = (id<MTL4CommandAllocator>)mtl4_pres_alloc[slot];
    id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)mtl4_pres_cb[slot];
    [alloc reset];
    [cb beginCommandBufferWithAllocator:alloc];
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    const MTLStages stages = MTLStageBlit | (codes ? MTLStageDispatch : 0);
    [ce waitForFence:mtl4_fence beforeEncoderStages:stages];
    if (mtl4_rfence_armed) [ce waitForFence:mtl4_rfence beforeEncoderStages:stages];
    if (mtl4_need_queue_bar || atomic_exchange(&mtl4_post_fault_bar, 0)) {
        [ce barrierAfterQueueStages:MTLStageAll beforeStages:stages visibilityOptions:MTL4VisibilityOptionDevice | MTL4VisibilityOptionResourceAlias];
        mtl4_need_queue_bar = 0;
    }
    if (codes) {
        id<MTL4ArgumentTable> const at_c = (id<MTL4ArgumentTable>)mtl4_at_pres_c;
        [ce setComputePipelineState:codes];
        [ce setArgumentTable:at_c];
        for (int i = 0; i < (scene ? 2 : 1); i++) {
            [at_c setTexture:(i ? fg_curr_color : src).gpuResourceID atIndex:0];
            [at_c setTexture:(i ? scene : to).gpuResourceID atIndex:1];
            [ce dispatchThreads:MTLSizeMake(w, h, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        }
        if (scene) [keep addObject:fg_curr_color];
    } else [ce copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
              toTexture:to destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    if (over) [ce copyFromTexture:overlay sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(over.width, over.height, 1)
                        toTexture:over destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [ce updateFence:mtl4_fence afterEncoderStages:stages];
    [ce endEncoding];
    mtl4_rfence_armed = 0;
    mtl4_last_was_render = 0;
    [cb endCommandBuffer];

    // It writes to the place, so it has it as well.
    WinMacRedHold *writes = [WinMacRedHold now:at before:-1 out:-1];
    [keep addObject:src];
    if (overlay) [keep addObject:overlay];
    dispatch_semaphore_t sem = mtl4_pres_sem[slot];
    const uint32_t gen = m4q_epoch(M4Q_MAIN);
    const u64 sent = now_ns();
    MTL4CommitOptions *options = [MTL4CommitOptions new];
    al_sends(frame_id, 0);
    const int first = fl_first();
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
        (void)keep; (void)writes;
        if (first) fl_begun(fb.GPUStartTime);
        al_row_over(frame_id, fb.GPUStartTime, fb.GPUEndTime, !fb.error);
        mtl4_slow_note("frame generation (the picture kept)", sent, 0, 0, fb.GPUStartTime, fb.GPUEndTime);
        if (fb.error) {
            if (error_word) atomic_fetch_add(error_word, 1);
            mtl4_note_fault_gen("present_redstone", frame_id, gen, fb.error);
        }
        dispatch_semaphore_signal(sem);
    }];
    qg_hand_main(q4, cb, options);
    mtl4_last_on_m3 = 0;
    t->ours = YES;
    t->place = at;
    t->hold = [WinMacRedHold now:at before:-1 out:-1];
    t->apart = split;
    t->pq = pq;
    t->real = to;
    t->overlay = over;
    return YES;
}

static void rs_lay(id<MTLCommandBuffer> cb, id<MTLFence> fence_, const struct rs_place *p, id<MTLTexture> made, id<MTLTexture> to, BOOL covered)
{
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e waitForFence:fence_];
    [e setComputePipelineState:rs_lay_program()];
    [e setTexture:made atIndex:0];
    [e setTexture:p->color.t atIndex:1];
    [e setTexture:p->whole.t atIndex:2];
    [e setTexture:covered ? p->cover.t : p->color.t atIndex:3];
    [e setTexture:to atIndex:4];
    const uint32_t c = covered;
    // Half a step of the title's own format: 8 bits, or the 10 of HDR10 kept in 16.
    const float least = to.pixelFormat == MTLPixelFormatRGBA16Float ? 0.5f / 1023 : 0.5f / 255;
    [e setBytes:&c length:sizeof c atIndex:0];
    [e setBytes:&least length:sizeof least atIndex:1];
    [e setThreadgroupMemoryLength:16 atIndex:0];
    [e dispatchThreads:MTLSizeMake(to.width, to.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [e updateFence:fence_];
    [e endEncoding];
}

// What the log is told: the first picture, then every 600 of them how they went. From the line, one at a time.
static void rs_tell(int neural, int how, double took, NSUInteger w, NSUInteger h, unsigned long format, NSUInteger in_w, NSUInteger in_h, float near_plane, float far_plane, float fov)
{
    static struct { int n[RL_NEVER + 1], all; double took, most; } sum;
    static BOOL first;
    char line[400];
    // One that was late over the Neural Engine goes to the GPU the next time, not to MetalFX (redstone-turn.h).
    if (how != RL_BEGINS && how != RL_NEVER && !(neural && how == RL_LATE)) {
        rs_went(&rs_choice, rl_now(), how == RL_SHOWN ? RS_WELL : how == RL_LATE ? RS_TOO_LATE : RS_WAS_LOST, line, sizeof line);
        rs_say(line);
    }
    if (how == RL_SHOWN && !first) {
        first = YES;
        fprintf(stderr, "winmac_metal: first Redstone picture made: %lux%lu format %lu from %lux%lu, near=%.3f far=%.1f fov=%.1f (%s%s), the camera fits %.0f %%\n",
                (unsigned long)w, (unsigned long)h, format, (unsigned long)in_w, (unsigned long)in_h, near_plane, far_plane, fov,
                redstone_way(), neural ? ", both networks on the Neural Engine" : "", redstone_camera_share() * 100);
    }
    sum.n[how]++;
    if (how == RL_SHOWN) { sum.took += took; sum.most = fmax(sum.most, took); }
    if (++sum.all < 600) return;
    fprintf(stderr, "winmac_metal: AMD Redstone, last %d pictures: %d made and shown, %d too late, %d lost, %d not begun, %d began a history; "
            "from its turn to done %.2f ms, %.2f at most\n", sum.all, sum.n[RL_SHOWN], sum.n[RL_LATE], sum.n[RL_LOST], sum.n[RL_NEVER], sum.n[RL_BEGINS],
            sum.n[RL_SHOWN] ? sum.took * 1e3 / sum.n[RL_SHOWN] : 0.0, sum.most * 1e3);
    memset(&sum, 0, sizeof sum);
}

// The picture between this one and the one before, as the network is asked for it.
static struct redstone_picture rs_picture(const struct rs_turn *t, int before, int fresh, id<MTLFence> own)
{
    const struct rs_place *p = &rs_places[t->place], *b = &rs_places[before];
    id<MTLTexture> depth = p->depth.t;
    // Every place keeps its depth until nobody reads it, so the one of the picture before is always there.
    struct redstone_picture r = { .now = p->color.t, .before = b->color.t, .depth = depth, .motion = p->motion.t, .out = rs_out[t->out].t,
                                  .depth_before = fresh ? nil : b->depth.t, .fence = own, .fov = fg_snap_fov, .reset = fresh };
    r.take = redstone_take_args((uint32_t)depth.width, (uint32_t)depth.height, 1, 1, fg_snap_near, fg_snap_far, fg_snap_depth_rev);
    return r;
}
static BOOL rs_alike(const struct rs_place *p, const struct rs_place *b)
{
    return p->color.t.width == b->color.t.width && p->color.t.height == b->color.t.height && p->color.t.pixelFormat == b->color.t.pixelFormat
        && p->depth.t.width == b->depth.t.width && p->depth.t.height == b->depth.t.height;
}
// Encodes the network's order for this picture. `drawn`: mtl4_xev has that when the picture is kept; it was given to the title's queue
// already. rs_onto says for how many made ones there is something to draw to, and `real` is that of the title's own. Afterwards t->job is what
// goes into the line, nil: nothing does; and t->made what is to be shown ahead of the title's own.
static void rs_order(struct rs_turn *t, u64 drawn, id<CAMetalDrawable> real, u64 frame_id, u64 called)
{
    const struct rs_place *p = &rs_places[t->place];
    const int before = rs_before;
    const BOOL was_apart = rs_before_apart, was_pq = rs_before_pq;
    NSArray *const onto = rs_onto;
    rs_before = t->place;
    rs_before_apart = t->apart;
    rs_before_pq = t->pq;
    if (!atomic_exchange(&fg_prev_ready, 1) || atomic_exchange(&rs_gap, 0)) rs_anew = 1;
    const u64 now = now_ns();
    const double since = fg_prev_time_ns && now > fg_prev_time_ns ? (double)(now - fg_prev_time_ns) * 1e-9 : 1.0;
    fg_prev_time_ns = now;
    if (since > 0.25) { rs_anew = 1; fg_ema_dt = 1.0 / 30.0; }
    else fg_ema_dt = 0.85 * fg_ema_dt + 0.15 * fmin(fmax(since, 0.008), 0.125);
    if (fg_snap_reset || atomic_load(&rl_broken) >= rs_chain) rs_anew = 1;
    if (atomic_exchange(&rs_queue_lost, 0)) rs_queue = nil;
    if (!rs_queue) { rs_queue = [device newCommandQueueWithMaxCommandBufferCount:16]; rs_queue.label = @"winmac.redstone"; }
    if (!rs_event) rs_event = [device newSharedEvent];
    t->hold = [WinMacRedHold now:t->place before:-1 out:-1];
    t->out = rl_out_free();
    // One with its HUD and one without are no pair, and neither are two of different sizes, or one in codes of PQ and one in those of sRGB.
    if (before < 0 || !onto.count || was_apart != t->apart || was_pq != t->pq || !rs_alike(p, &rs_places[before]) || t->out < 0 || !rs_queue || !rs_event) { rs_anew = 1; return; }
    const NSUInteger w = p->color.t.width, h = p->color.t.height;
    const MTLPixelFormat format = p->color.t.pixelFormat;
    NSMutableArray *keep = [NSMutableArray new];
    const MTLTextureUsage usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    // More than one ahead of it, or one at another time than the middle, only where such pictures can be made (redstone_times_ready).
    if (rs_late && fg_pictures() > 2 && rp_between >= 0) rp_between = redstone_times_ready(format, w, h);
    const int most = !rs_late || rs_two < 1 ? 0 : (int)onto.count < 2 ? 1 : rp_between > 0 ? (int)onto.count : 0;
    id<MTLTexture> out = rs_ensure(&rs_out[t->out], w, h, format, usage, keep), beside[2] = { nil, nil };
    BOOL there = out != nil && (!t->apart || rs_lay_program());
    if (most > 1) for (int i = 0; i < 2; i++) there &= (beside[i] = rs_ensure(&rs_row[t->out][i], w, h, format, usage, keep)) != nil;
    if (t->apart) for (int i = 0; i < (most > 1 ? most : 1); i++) there &= rs_ensure(&rs_laid[t->out][i], w, h, format, usage, keep) != nil;
    if (!there) { rs_anew = 1; return; }

    id<MTLCommandBuffer> cb = [rs_queue commandBuffer];
    cb.label = @"AMD Redstone";
    [cb encodeWaitForEvent:mtl4_xev value:drawn];       // over when this goes to its queue (redstone-line.h)
    id<MTLFence> own = [device newFence];               // of its own: an order that never goes would never tell a shared one
    const int fresh = rs_anew;
    const struct redstone_picture r = rs_picture(t, before, fresh, own);
    char why[300] = "", line[400];
    WinMacRedAhead *a = rn_takes() ? [WinMacRedAhead new] : nil;
    int made = a ? redstone_ahead(cb, &r, &a->way, why, sizeof why) : redstone_make(cb, &r, why, sizeof why);
    if (made < 1) a = nil;
    if (made > 0) atomic_store(&rs_by_neural, a != nil);
    id<MTLFence> last = own;                            // behind the network's last step
    if (a) {
        for (int i = 0; i < 2; i++) a->acts[i] = [rs_queue commandBuffer];
        a->front = dispatch_semaphore_create(0);
        last = [device newFence];
        if (!redstone_act(a->way, 1, a->acts[0], nil, why, sizeof why) || !redstone_act(a->way, 2, a->acts[1], last, why, sizeof why)) {
            redstone_let_go(a->way);
            a = nil;
            made = -1;
        }
    }
    if (made < 0) {
        fg_idle(13, why);
        rs_went(&rs_choice, rl_now(), RS_WAS_LOST, line, sizeof line);
        rs_say(line);
        rs_anew = 1;
        return;
    }
    if (fresh) { const unsigned broken = atomic_load(&rl_broken); rs_chain = (rs_chain > broken ? rs_chain : broken) + 1; }
    rs_anew = 0;

    // The plan comes first: how far each made picture is between the two real ones is up to when it shows, and whether anybody would see it at all.
    FGPair pair = { .many = made > 0 ? most : 0 };
    if (made > 0 && rs_late && rs_two > 0) {
        if (a) rn_plan(&pair, frame_id, called, rs_held, fresh);
        else { rn_left(); rp_pair(&pair, frame_id, called, rs_held, 0, fresh, NULL); }
    }
    const int several = pair.planned && pair.row;       // else it is the one in the middle after all
    id<MTLCommandBuffer> const end = a ? a->acts[1] : cb;
    id<MTLSharedEvent> const event = rs_event;
    int n = 0, used = 0;
    static int failed;                                  // so many times in a row a picture beside the middle could not be made
    // Adds the picture at `at` between the two, from `from`, done with `in` behind `fence_`; its HUD goes on top there as well.
    void (^adds)(struct rs_turn *, int, id<MTLTexture>, id<MTLCommandBuffer>, id<MTLFence>) = ^(struct rs_turn *to, int as, id<MTLTexture> from, id<MTLCommandBuffer> in, id<MTLFence> fence_) {
        id<MTLTexture> const laid = to->apart ? rs_laid[to->out][as].t : nil;
        if (laid) rs_lay(in, fence_, p, from, laid, to->covered);
        to->made[as].t = laid ?: from;
        to->made[as].to = onto[(NSUInteger)as];
    };
    if (several && pair.quick) {
        // The first of a row does without the networks: it is on the screen while they are at work.
        if (redstone_times(cb, a->way, (float)pair.part[0], rs_places[before].color.t, p->color.t, nil, beside[0], own, why, sizeof why)) { adds(t, n++, beside[used++], cb, own); failed = 0; }
        else {
            failed++;
            pair.quick = 0;
            pair.n--;
            for (int i = 0; i < pair.n; i++) { pair.at[i] = pair.at[i + 1]; pair.part[i] = pair.part[i + 1]; }
        }
    }
    if (n) { t->quick = YES; t->made[0].number = ++rs_number; [cb encodeSignalEvent:event value:t->made[0].number]; }
    if (several) {
        for (int i = n; i < pair.n; i++) {
            double part = pair.part[i];
            id<MTLTexture> from = out;
            const BOOL middle = fabs(part - 0.5) < 1e-6;
            if (pair.many < 2 || (!middle && used > 1 && fabs(part - 0.5) < 0.2)) part = 0.5;       // both places are taken: then the one in the middle, a little beside its time
            else if (!middle) {
                from = used < 2 ? beside[used++] : nil;
                const int good = from && redstone_times(end, a ? a->way : NULL, (float)part, rs_places[before].color.t, p->color.t, out, from, last, why, sizeof why);
                failed = good ? 0 : failed + 1;
                if (!good) continue;                    // nobody sees that one, and all else goes on
            }
            adds(t, n, from, end, last);
            pair.at[n] = pair.at[i];
            pair.part[n++] = part;
        }
        pair.n = n;
        pair.made = n ? pair.at[0] : pair.real;
        if (failed >= 6) { rp_between = -1; fprintf(stderr, "winmac_metal: AMD Redstone makes no more pictures at other times than the middle: %s\n", why); }
    } else if (made > 0) { adds(t, 0, out, end, last); n = 1; }
    t->n = n;
    const u64 number = ++rs_number;
    [end encodeSignalEvent:event value:number];
    for (int i = t->quick; i < n; i++) t->made[i].number = number;

    WinMacRedHold *hold = t->hold = [WinMacRedHold now:t->place before:before out:t->out];
    if (a) for (int i = 0; i < 2; i++) [a->acts[i] addCompletedHandler:^(id<MTLCommandBuffer> done) { (void)done; (void)hold; (void)keep; (void)last; }];

    // When all of it is to show.
    t->gap = rs_late && rs_two > 0 ? 0.7e-9 * atomic_load(&rp_least_ns) : fmin(fmax(fg_ema_dt * 0.35, 0.004), 0.014);
    double until[PLAN_MOST] = { 0 };
    pair.given = rl_now();
    rp_end ends = nil;
    void (^soon)(double) = nil;
    if (made > 0 && rs_late && rs_two > 0) ends = rp_follow([onto subarrayWithRange:NSMakeRange(0, (NSUInteger)n)], real, &pair, &soon);
    if (a) {
        rn_times(a, called, &pair, until, t->gap);
        for (int i = 0; i < n; i++) t->made[i].at = a->made_at[i];
        t->real_at = a->real_at;
    } else if (several) {
        double at[PLAN_MOST];
        rn_row(&pair, at, until, &t->real_at);
        for (int i = 0; i < n; i++) t->made[i].at = at[i];
    } else if (made > 0) {
        t->made[0].at = rn_after(pair.planned ? plan_ask(&pair, pair.made) : 0, t->gap);
        t->real_at = pair.planned ? rn_after(plan_ask(&pair, pair.real), t->gap) : 0;
    }
    for (int i = 0; several && i < n; i++) if (fl_is(t->made[i].to)) ((WinMacLate *)(id)t->made[i].to)->last = until[i];

    const double asked = called * 1e-9, given = rl_now();
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        (void)hold; (void)keep; (void)own;
        // Metal calls this too for an order that is thrown away without having been handed over.
        if (done.status < MTLCommandBufferStatusCommitted) return;
        const BOOL well = done.status == MTLCommandBufferStatusCompleted;
        const double from = done.GPUStartTime, to = done.GPUEndTime;
        if (a) al_act_over(frame_id, from, to, well);
        else al_pair_over(1, frame_id, from, to, well);
        rs_spent(done, a ? "Redstone, act 1" : "Redstone");
        if (soon) soon(well ? to : 0);
        if (a) {
            a->from[0] = from;
            a->to[0] = to;
            atomic_store(&a->back[0], well ? 1 : -1);
            dispatch_semaphore_signal(a->front);
            rn_part(a);
            return;
        }
        if (ends) ends(from, well ? to : 0);
        if (well && rn_on() && from > 0) rt_chip(&rn_turn, asked, given, from);     // what is known of the title's own work has to be of now
    }];

    WinMacRedJob *j = t->job = [WinMacRedJob new];
    j->after = mtl4_xev;
    j->value = drawn;
    j->limit = mtl4_wait_secs();
    // So long the title's own is held up at the most: one picture of the title's. An order that takes longer than that never keeps up anyway.
    j->most = fmin(fmax(fg_ema_dt, 1 / 60.0), 0.05);
    j->due = rs_late && t->real_at > 0 ? t->real_at - 0.002 : 0;
    j->act = cb;
    j->makes = n > 0;
    j->chain = rs_chain;
    const uint32_t epoch = m4q_epoch(M4Q_MAIN);         // a queue given up raises its numbers too, for pictures that were never drawn
    j->good = ^BOOL { return m4q_epoch(M4Q_MAIN) == epoch && !atomic_load(&mtl4_gpu_halted) && !atomic_load(&mtl4_residency_released); };
    if (a) al_apart(frame_id);
    j->sends = a ? ^{ al_act(frame_id); } : ^{ al_sends(frame_id, 0); };
    const NSUInteger in_w = r.depth.width, in_h = r.depth.height;
    const float near_plane = fg_snap_near, far_plane = fg_snap_far, fov = fg_snap_fov;
    const BOOL neural = a != nil;
    void (^told)(int, double) = ^(int how, double took) {
        if (!neural && how == RL_NEVER) { if (soon) soon(0); if (ends) ends(0, 0); }
        rs_tell(neural, how, took, w, h, (unsigned long)format, in_w, in_h, near_plane, far_plane, fov);
    };
    if (!a) { j->told = told; return; }
    a->first = j;
    a->hold = hold;
    a->told = told;
    a->ends = ends;
    t->ahead = a;
}
// The plan learns from a picture without a made one ahead of it, too: what the window does now says when to go on with them. Ahead of its commit; what comes back is to be called when its order is over.
static rp_end rs_bare(id<CAMetalDrawable> real, u64 frame_id, u64 called)
{
    if (!rs_late || rs_two) return nil;
    FGPair pair = { .planned = 0 };
    rp_pair(&pair, frame_id, called, rs_held, 1, 0, NULL);
    pair.given = rl_now();
    return rp_follow(@[], real, &pair, NULL);
}

// Whether something of ours is still on its way, so that nothing may go to the window past it.
static BOOL rs_busy(void) { return atomic_load(&rl_under_way) || (!present_when_done() && atomic_load(&present_line_has)); }
// And whether all of it is with the window: at once, or after `seconds` at the most.
static BOOL rs_settled(double seconds)
{
    const double until = rl_now() + seconds;
    for (;; al_sleep(0.0002)) {
        if (!rs_busy() && fl_over()) return YES;
        if (rl_now() >= until) return NO;
    }
}
// A place for a picture that has to wait in the line. It must not wait in the title's own texture: the title draws there again, and then a later
// picture shows too early. So with all of them taken the title waits for one, for one picture of its own at the most. -1: there is none.
static int rs_place_soon(void)
{
    const double until = rl_now() + fmin(fg_ema_dt, 1 / 30.0);
    for (;; al_sleep(0.0002)) {
        const int at = rl_place_free(-1, -1);
        if (at >= 0 || rl_now() >= until) return at;
    }
}
// With every present, ahead of asking for something to draw to: the made ones that were shown since the last, for the counter of this
// thread; and how this one goes to the window. Returns whether a made picture can come ahead of it at all: not while the last one is still on
// its way over the Neural Engine. `mine`: the Metal 4 presenter shows it.
//
// When Redstone makes them no more (MetalFX's turn, F10, a break) its last pictures are still on their way, and what comes behind them must not
// overtake. The title is not held up for that: the next ones go the same way as before, without a made one ahead of them, until all of it is with
// the window. A title that keeps the GPU busy always has one on its way when it presents; so every eighth waits for that, for one picture of the
// title's at the most.
static u64 rs_called;                       // when the title called the present at work
static int rs_presenting(int mine, int want)
{
    for (int n = atomic_exchange(&rs_seen, 0) + atomic_exchange(&fl_more, 0); n > 0; n--) fg_note_shown();
    rs_onto = nil;                          // what the last one did not need is nobody's any more
    rs_two = -1;
    const BOOL makes = rs_makes(&rs_choice), late = mine && makes && fl_asked() && fl_ready();
    if (late && !rs_late) { rs_late = YES; rn_anew(); }
    if (!mine && rs_late) { fl_drain(); rs_late = NO; rn_anew(); }      // a picture that is recorded: Metal 3 draws it, and only to the window's own
    if (rs_lined || rs_late) {
        if (makes && late == rs_late) rs_leaving = 0;
        else if (rs_settled(++rs_leaving % 8 ? 0 : fmin(fg_ema_dt, 1 / 30.0))) {
            if (rs_late) { fl_drain(); rs_late = NO; rn_anew(); }
            rs_lined = NO;
            rs_leaving = 0;
        } else want = 0;
    }
    return want && (!rs_choice.wanted || rn_free());
}
// Something to draw to for a picture and all that may be made ahead of it, where the window is asked late; else NO, and the window is asked now. `real` stays nil if there is nothing.
static BOOL rs_late_drawables(u64 asked, int want, id<CAMetalDrawable> __strong *real)
{
    rs_called = asked;
    if (!rs_late) return NO;
    int bare = 0;
    if (want) rs_two = rp_two(asked, &bare);
    const double until = fl_until(asked * 1e-9);
    const u64 lets = fl_lets(bare, until);
    const int made = !want || !rs_two ? 0 : rs_two > 1 ? rs_two : 1, all = made > 1 ? made + 1 : 2;
    NSMutableArray *const onto = [NSMutableArray new];
    // A made one is worth no waiting beyond that, and gives back what it has: the title's own needs it.
    for (int i = 0; i < made; i++) { id<CAMetalDrawable> const d = fl_next(all, until, 0); if (d) [onto addObject:d]; else { [onto removeAllObjects]; break; } }
    *real = fl_next(all, until, 1);
    rs_onto = onto;
    rs_held = now_ns() - asked;
    if (rs_choice.wanted) rn_paced(asked, rs_held - lets);
    return YES;
}
// The usual way: the window has given its own.
static void rs_got_drawables(id<CAMetalDrawable> made, u64 held)
{
    if (rs_late) return;
    rs_onto = made ? @[ made ] : nil;
    rs_held = held;
    if (rs_choice.wanted) rn_paced(rs_called, held);
}
