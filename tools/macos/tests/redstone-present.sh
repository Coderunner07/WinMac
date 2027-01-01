#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# AMD Redstone in the Metal 4 presenter (tools/metal/bridge/fg-redstone.h, fg-late.h, mtl4-fx.h), with the whole bridge in one file, a network of the
# test's own that mixes two pictures half and half (redstone-stub.sh) and a layer without a window. The bridge gets what a title sends: an upscale
# with depth and motion, a picture of one colour, a HUD in a plane of its own, a present. What it gives to the window is read back. What has to hold: the
# title's own pictures all come, once and in their order; in HDR10 a made and a real one of the same light have the same codes; one ahead of them lies between its two; the HUD has its own colour in both; nothing
# is black and nothing stalls, whatever the network does; MetalFX makes the pictures where Redstone cannot, and F10 changes between them.
# macOS 26 on an Apple silicon Mac. Compiles the bridge once (about half a minute), then some two minutes of mostly light GPU work; its slow cases overload the GPU on purpose, so not beside a game that is timed.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/winmac-redstone-present.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
sh "$ROOT/tools/macos/tests/redstone-stub.sh" > "$TMP/redstone-stub.h"
sed -n '/^cat > "\$out\/winmac-family.h" <<.HEADER.$/,/^HEADER$/p' "$ROOT/tools/macos/metal-bridge.sh" | sed '1d;$d' > "$TMP/winmac-family.h"
{
    sed -n '/^#import <AppKit\/AppKit.h>/,/^OBJC$/p' "$ROOT/tools/macos/metal-bridge.sh" | sed '$d'
    cat <<'OBJC'
#include "redstone-stub.h"
#include <objc/runtime.h>
uint32_t wm_dualsense_call(void *args) { (void)args; return 0; }
#if !WINMAC_HAVE_MTL4FX
int main(void) { return 77; }
#else
#define CHECK(x, ...) do { if (!(x)) { printf("redstone-present: line %d, %s: ", __LINE__, #x); printf("" __VA_ARGS__); printf("\n"); fflush(NULL); _exit(1); } } while (0)
extern const void *__wine_unix_call_funcs[];
static void call(int n, void *a) { ((NTSTATUS (*)(void *))__wine_unix_call_funcs[n])(a); }
#ifndef TIMES
#define TIMES 1                 // 5: pictures of 1280x720, the least that MetalFX's own steps for more than one made picture take
#endif
enum { IW = 128 * TIMES, IH = 72 * TIMES, W = 256 * TIMES, H = 144 * TIMES, ROOM = 65536 * TIMES * TIMES, MOST = 8192, AT = 256 };

// What goes to the window: read instead of shown. `kind` 0 the drawable is presented at once, 1 at a time, 2 a while behind the one before.
static struct { double at, shows; } seen[MOST];
static _Atomic int seen_n, copied_n;
static id<MTLBuffer> pixels;
static id<MTLSharedEvent> ready;
static id<MTLCommandQueue> reads;
static os_unfair_lock seen_lock = OS_UNFAIR_LOCK_INIT;
static const char told_key, time_key;
// All of a picture and not two of its pixels, for the first few from `whole_from` on; -1: none.
enum { WHOLE = 64 };
static id<MTLBuffer> whole_pictures;
static _Atomic int whole_from = -1;
static void look(id<CAMetalDrawable> d, int kind, double when) API_AVAILABLE(macos(26.0))
{
    os_unfair_lock_lock(&seen_lock);
    const int n = atomic_fetch_add(&seen_n, 1);
    CHECK(n < MOST, "too many");
    // The screen: 120 steps a second, one picture each, 4 ms after the call at the soonest and not before its time.
    static double last_shown;
    const double now = seen[n].at = now_ns() * 1e-9, step = 1 / 120.0;
    double shows = fmax(now + 0.004, last_shown + (kind == 2 ? fmax(when, step) : step) - 1e-4);
    if (kind == 1) shows = fmax(shows, when);
    shows = last_shown = seen[n].shows = ceil(shows / step - 1e-6) * step;
    char thread[64] = "";
    pthread_getname_np(pthread_self(), thread, sizeof thread);
    const BOOL copied = !strcmp(thread, "winmac-window");      // by a queue of its own (fg-late.h): this comes behind it there
    if (!copied) [(id<MTL4CommandQueue>)mtl4_disp_queue signalEvent:ready value:(u64)n + 1];
    id<MTLCommandBuffer> cb = [copied ? fl_queue : reads commandBuffer];
    if (!copied) [cb encodeWaitForEvent:ready value:(u64)n + 1];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    id<MTLTexture> t = d.texture;
    // The middle, and the corner where the HUD is.
    [b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(W / 2, H / 2, 0) sourceSize:MTLSizeMake(1, 1, 1) toBuffer:pixels destinationOffset:(NSUInteger)n * 2 * AT destinationBytesPerRow:AT destinationBytesPerImage:AT];
    [b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(8, 8, 0) sourceSize:MTLSizeMake(1, 1, 1) toBuffer:pixels destinationOffset:((NSUInteger)n * 2 + 1) * AT destinationBytesPerRow:AT destinationBytesPerImage:AT];
    const int all_from = atomic_load(&whole_from);
    if (all_from >= 0 && n - all_from < WHOLE)
        [b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toBuffer:whole_pictures destinationOffset:(NSUInteger)(n - all_from) * W * 4 * H destinationBytesPerRow:W * 4 destinationBytesPerImage:W * 4 * H];
    [b endEncoding];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { CHECK(done.status == MTLCommandBufferStatusCompleted); atomic_fetch_add(&copied_n, 1); }];
    [cb commit];
    // The window has the picture until it shows, and then says so.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((shows - now) * 1e9)), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        NSArray *all = objc_getAssociatedObject(d, &told_key);
        objc_setAssociatedObject(d, &time_key, @(shows), OBJC_ASSOCIATION_RETAIN);
        for (void (^h)(id<MTLDrawable>) in all) h(d);
        objc_setAssociatedObject(d, &told_key, nil, OBJC_ASSOCIATION_RETAIN);
    });
    os_unfair_lock_unlock(&seen_lock);
}
static void now_(id d, SEL s) { (void)s; if (@available(macOS 26.0, *)) look(d, 0, 0); }
static void at_(id d, SEL s, CFTimeInterval t) { (void)s; if (@available(macOS 26.0, *)) look(d, 1, t); }
static void behind_(id d, SEL s, CFTimeInterval t) { (void)s; if (@available(macOS 26.0, *)) look(d, 2, t); }
static void hears_(id d, SEL s, id h)
{
    (void)s;
    os_unfair_lock_lock(&seen_lock);
    NSMutableArray *all = objc_getAssociatedObject(d, &told_key);
    if (!all) objc_setAssociatedObject(d, &told_key, all = [NSMutableArray new], OBJC_ASSOCIATION_RETAIN);
    [all addObject:[h copy]];
    os_unfair_lock_unlock(&seen_lock);
}
static double time_(id d, SEL s) { (void)s; return [objc_getAssociatedObject(d, &time_key) doubleValue]; }

static u64 words[4096], words_n;
#define PUT(kind, ...) do { const u64 o_[] = { __VA_ARGS__ }; words[words_n++] = (u64)(kind) | (u64)(sizeof o_ / 8 + 1) << 16; memcpy(words + words_n, o_, sizeof o_); words_n += sizeof o_ / 8; } while (0)
static u64 bits(float a, float b) { uint32_t x, y; memcpy(&x, &a, 4); memcpy(&y, &b, 4); return (u64)x | (u64)y << 32; }
static u64 texture_(MTLPixelFormat format, u64 w, u64 h)
{
    struct texture_args a = { .type = 2, .format = format, .width = w, .height = h, .depth = 1, .layers = 1, .levels = 1, .samples = 1, .usage = 7, .storage = 2 };
    call(9, &a);
    CHECK(a.ok);
    return a.handle;
}
static u64 color, depth_, motion, scaled, pictures[3], hud, last_serials[3];
static struct new_buffer_args up;
static int nr;                              // of the title's picture; its colour is level(nr)
static int level(int n) { return 40 + n * 20 % 160; }
static int first_of_run, seen_before, title_us = 6000;
// How long the title stood in each present() of this phase. Told apart when the GPU's own times are known: what a single order of the network kept it busy meanwhile, and the rest, which is waiting of ours or of the window.
static struct stand { int nr; double from, to, held; } stands[4096];      // held: on purpose, so that a title that keeps the GPU busy does not run ahead (fl_lets)
static int stands_n;
enum { NO_HUD, OWN_PLANE, IN_PICTURE };         // the HUD: none, in a plane of its own, or drawn into the picture behind a copy of the scene (fg-ui-split.h)
static void picture_(int with_hud)
{
    @autoreleasepool {
        const int n = ++nr;
        const u64 at = (u64)(n % 8) * ROOM * 4;
        uint32_t *c = (uint32_t *)((char *)(uintptr_t)up.cpu + at);
        const uint32_t v = (uint32_t)level(n);
        for (int i = 0; i < W * H; i++) c[i] = v | v << 8 | v << 16 | 0xff000000u;
        const u64 whole = at + ROOM * 4 * 8;
        uint32_t *l = (uint32_t *)((char *)(uintptr_t)up.cpu + whole);
        if (with_hud == IN_PICTURE) for (int i = 0; i < W * H; i++) l[i] = i % W < 32 && i / W < 32 ? 0xfffa140au : c[i];
        const u64 to = pictures[n % 3];
        // As a title does with its swap chain: it draws there again when the GPU is through with what it drew there last.
        struct wait_args before = { .serial = last_serials[n % 3], .timeout_ms = 2000 };
        call(8, &before);
        words_n = 0;
        PUT(K_TEMPORAL_UPSCALE, color, depth_, motion, 0, 0, scaled, (u64)IW | (u64)IH << 32, (u64)W | (u64)H << 32, (u64)IW | (u64)IH << 32, 0,
            bits(1, 1), bits(1, 0), 0x8ull, bits(0.1f, 1000), bits(60, 1.0f / 30));
        PUT(K_UPLOAD, up.handle, with_hud == IN_PICTURE ? whole : at, W * 4, W * 4 * H, to, 0, 0, 0, 0, 0, W, H, 1);
        if (with_hud == IN_PICTURE) {
            pthread_mutex_lock(&submit_lock);
            id<MTLTexture> scene = mfx_ensure_private_tex(&fg_curr_color, &fg_curr_w, &fg_curr_h, &fg_curr_fmt, &fg_curr_usage, W, H, MTLPixelFormatBGRA8Unorm,
                                                          MTLTextureUsageShaderRead | fg_ui_color_extra_usage, nil);
            pthread_mutex_unlock(&submit_lock);
            PUT(K_UPLOAD, up.handle, at, W * 4, W * 4 * H, (u64)(uintptr_t)(__bridge void *)scene, 0, 0, 0, 0, 0, W, H, 1);
        }
        struct submit_args s = { .stream = (u64)(uintptr_t)words, .words = words_n };
        call(7, &s);
        CHECK(s.ok, "stopped at word %llu", s.bad);
        last_serials[n % 3] = s.serial;
        if (with_hud == IN_PICTURE) fg_composite_target = OBJ(to);
        struct present_args p = { .frame = (u64)n, .texture = to, .overlay = with_hud == OWN_PLANE ? hud : 0 };
        const u64 from = now_ns();
        present(&p);
        CHECK(p.ok, "picture %d was not presented", n);
        const u64 to_ = now_ns();
        CHECK(stands_n < 4096);
        if (n >= 12) stands[stands_n++] = (struct stand){ n, from * 1e-9, to_ * 1e-9, rs_late ? fl_share_held : 0 };
        CHECK(n < 12 || now_ns() - from < 500000000ull, "the title stood for %.0f ms at picture %d", (now_ns() - from) * 1e-6, n);
        usleep((useconds_t)title_us);
    }
}
static void begins(void) { first_of_run = nr + 1; }
// All that was presented since then. Returns how many made ones there were; `mixed`: they are the network's, between the two.
static int near_(int a, int b) { return abs(a - b) <= 2; }     // the scaler may be off by one
static int looks(const char *name, int with_hud, int mixed)
{
    for (int i = 0; i < 2000 && (atomic_load(&rl_under_way) || atomic_load(&present_line_has) || fl_open); i++) usleep(1000);
    usleep(150000);
    for (int i = 0; i < 2000 && atomic_load(&copied_n) < atomic_load(&seen_n); i++) usleep(1000);
    const int all = atomic_load(&seen_n);
    CHECK(atomic_load(&copied_n) == all, "%s: a picture of the window was not read", name);
    int next = first_of_run, made = 0, metalfx = 0, own = 0;
    double gap = 0, uneven = 0;
        for (int i = seen_before; i < all; i++) {
        const uint8_t *p = (const uint8_t *)pixels.contents + (NSUInteger)i * 2 * AT, *h = p + AT;
        CHECK(p[0] && p[3] == 255, "%s: picture %d of the window is black", name, i);
        if (with_hud) CHECK(near_(h[0], 10) && near_(h[1], 20) && near_(h[2], 250), "%s: the HUD of picture %d is %d %d %d", name, i, h[0], h[1], h[2]);
        else CHECK(near_(h[0], p[0]), "%s: the corner of picture %d is %d and not %d", name, i, h[0], p[0]);
        if (i > seen_before) gap = fmax(gap, seen[i].at - seen[i - 1].at);
        const int sum = level(next) + level(next - 1);
        // A made one is the first of two for its number, and never the last of all.
        const int is_real = near_(p[0], level(next));
        if (is_real && (i + 1 == all || !near_(((const uint8_t *)pixels.contents)[(NSUInteger)(i + 1) * 2 * AT], level(next)))) {
            // How even the pictures from the last real one to this one were on the screen.
            const int k = i - own;
            for (int j = own + 1; own >= seen_before && k > 1 && j <= i; j++) uneven = fmax(uneven, fabs(seen[j].shows - seen[j - 1].shows - (seen[i].shows - seen[own].shows) / k));
            own = i;
            next++;
            continue;
        }
        const int low = level(next) < level(next - 1) ? level(next) : level(next - 1), high = level(next) + level(next - 1) - low;
        CHECK(i + 1 < all && p[0] >= low - 2 && p[0] <= high + 2, "%s: picture %d of the window has %d; number %d should come", name, i, p[0], next);
        made++;
        if (abs(2 * p[0] - sum) > 4 || is_real) metalfx++;

    }
    CHECK(next == nr + 1, "%s: the last one shown is %d of %d", name, next - 1, nr);
    double stood = 0, busy = 0, ours = 0, held = 0;
    int worst = 0;
    for (int i = 0; i < stands_n; i++) {
        const double all_ = stands[i].to - stands[i].from, waited = all_ - stands[i].held, chip = stub_busy(stands[i].from, stands[i].to - stands[i].held);
        if (all_ > stood) { stood = all_; busy = chip; }
        held = fmax(held, stands[i].held);
        if (waited - chip > ours) { ours = waited - chip; worst = stands[i].nr; }
    }
    stands_n = 0;
    printf("redstone-present: %-34s %3d pictures, %3d made ones (%d not half and half), longest gap %.0f ms, uneven by %.0f at most, the title stood %.1f ms at most (%.1f of it one order of the network); it waited %.1f beside such an order and was held %.1f on purpose\n", name, nr + 1 - first_of_run, made, metalfx, gap * 1e3, uneven * 1e3, stood * 1e3, busy * 1e3, ours * 1e3, held * 1e3);
    // How long the title stood depends on what else the Mac does, so that ends no phase: all of it goes into one table, which the script judges at the end. Not the title's own fault is
    // what it waited for beside a single order that the GPU was at, and what it was held for beyond the longest it may be.
    FILE *times = getenv("TEST_TIMES") ? fopen(getenv("TEST_TIMES"), "a") : NULL;
    if (times) {
        fprintf(times, "%.1f %.1f %.1f %d %s, %s\n", fmax(ours, held - FL_HOLD) * 1e3, held * 1e3, stood * 1e3, worst, getenv("TEST_RUN") ?: "", name);
        fclose(times);
    }
    CHECK(gap < 0.3 || first_of_run < 12, "%s: a stall", name);     // (MetalFX's own programs are made in the first few)
    if (mixed) CHECK(metalfx <= made / 20, "%s: %d of the network's pictures are not between their two", name, metalfx);
    CHECK(!atomic_load(&stub.wrong), "%s: the network's rules were broken", name);
    CHECK(!error_word || !atomic_load(error_word), "%s: %llu errors of the GPU", name, (unsigned long long)atomic_load(error_word));
    seen_before = all;
    return made;
}
// What the menu says of who makes the pictures (fg-maker.h).
static u64 maker(void) { struct panel_args a = { .op = 3 }; panel(&a); CHECK(a.ok); return a.value; }
static u64 f10(u64 value) { struct panel_args a = { .op = 2, .slot = 0, .value = value }; panel(&a); CHECK(a.ok); return a.value; }

// ---- A panel that lets the scene through and blurs it, as over a map or a message, while a road with white lines runs under it.
enum { LINE_ = 64, STEP_ = 10, SOFT = 40, PX0 = 120, PX1 = 240, PY0 = 40, PY1 = 120 };
static int road(int x, int n) { return (((x + n * STEP_) % (2 * LINE_)) + 2 * LINE_) % (2 * LINE_) < LINE_ ? 235 : 90; }
static int panel_(int x, int n)                     // almost the white line's own colour where it lies over one, and never quite
{
    int sum = 0;
    for (int k = -SOFT; k <= SOFT; k++) sum += road(x + k, n);
    return (int)lrint(0.45 * sum / (2 * SOFT + 1) + 0.55 * 222);
}
static BOOL in_panel(int x, int y) { return x >= PX0 && x < PX1 && y >= PY0 && y < PY1; }
static void panel_picture(void)
{
    @autoreleasepool {
        const int n = ++nr;
        const u64 at = (u64)(n % 8) * ROOM * 4, whole = at + ROOM * 4 * 8, to = pictures[n % 3];
        struct wait_args before = { .serial = last_serials[n % 3], .timeout_ms = 2000 };
        call(8, &before);
        uint32_t *c = (uint32_t *)((char *)(uintptr_t)up.cpu + at), *l = (uint32_t *)((char *)(uintptr_t)up.cpu + whole);
        for (int x = 0; x < W; x++) {
            const uint32_t r = (uint32_t)road(x, n), p = (uint32_t)panel_(x, n);
            for (int y = 0; y < H; y++) { c[y * W + x] = 0xff000000u | r * 0x10101u; l[y * W + x] = 0xff000000u | (in_panel(x, y) ? p : r) * 0x10101u; }
        }
        words_n = 0;
        PUT(K_TEMPORAL_UPSCALE, color, depth_, motion, 0, 0, scaled, (u64)IW | (u64)IH << 32, (u64)W | (u64)H << 32, (u64)IW | (u64)IH << 32, 0, bits(1, 1), bits(1, 0), 0x8ull, bits(0.1f, 1000), bits(60, 1.0f / 30));
        PUT(K_UPLOAD, up.handle, whole, W * 4, W * 4 * H, to, 0, 0, 0, 0, 0, W, H, 1);
        pthread_mutex_lock(&submit_lock);
        id<MTLTexture> scene = mfx_ensure_private_tex(&fg_curr_color, &fg_curr_w, &fg_curr_h, &fg_curr_fmt, &fg_curr_usage, W, H, MTLPixelFormatBGRA8Unorm, MTLTextureUsageShaderRead | fg_ui_color_extra_usage, nil);
        pthread_mutex_unlock(&submit_lock);
        PUT(K_UPLOAD, up.handle, at, W * 4, W * 4 * H, (u64)(uintptr_t)(__bridge void *)scene, 0, 0, 0, 0, 0, W, H, 1);
        struct submit_args s = { .stream = (u64)(uintptr_t)words, .words = words_n };
        call(7, &s);
        CHECK(s.ok, "stopped at word %llu", s.bad);
        last_serials[n % 3] = s.serial;
        fg_composite_target = OBJ(to);
        struct present_args p = { .frame = (u64)n, .texture = to };
        present(&p);
        CHECK(p.ok, "picture %d was not presented", n);
        usleep((useconds_t)title_us);
    }
}
// In every made picture the panel is, pixel for pixel, the one of the title's own picture behind it, and beside it is the network's.
static void panels_hold(void)
{
    for (int i = 0; i < 4; i++) panel_picture();
    usleep(300000);
    whole_pictures = whole_pictures ?: [device newBufferWithLength:WHOLE * W * 4 * H options:MTLResourceStorageModeShared];
    panel_picture();
    usleep(100000);
    const int from = atomic_load(&seen_n), first = nr + 1;
    atomic_store(&whole_from, from);
    for (int i = 0; i < 24; i++) panel_picture();
    for (int i = 0; i < 2000 && (atomic_load(&rl_under_way) || atomic_load(&present_line_has) || fl_open); i++) usleep(1000);
    usleep(150000);
    for (int i = 0; i < 2000 && atomic_load(&copied_n) < atomic_load(&seen_n); i++) usleep(1000);
    atomic_store(&whole_from, -1);
    const int all = atomic_load(&seen_n);
    int next = first, made = 0, worst = 0;
    for (int i = from; i < all; i++) {
        const uint8_t *p = (const uint8_t *)whole_pictures.contents + (NSUInteger)(i - from) * W * 4 * H;
        // The road beside the panel tells a real one from a made one.
        BOOL real_ = YES;
        for (int x = 0; x < W && real_; x++) real_ = abs(p[(H - 4) * W * 4 + x * 4] - road(x, next)) <= 2;
        int off = 0, beside = 0;
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            const int is = p[(y * W + x) * 4];
            if (in_panel(x, y)) off = MAX(off, abs(is - panel_(x, next)));
            else beside = MAX(beside, abs(2 * is - (real_ ? 2 * road(x, next) : road(x, next) + road(x, next - 1))));
        }
        worst = MAX(worst, off);
        CHECK(off <= 2, "the panel of picture %d (%s, number %d) is off by %d codes", i, real_ ? "the title's own" : "made", next, off);
        CHECK(beside <= 4, "beside the panel picture %d (%s, number %d) is off by %d half codes", i, real_ ? "the title's own" : "made", next, beside);
        if (real_) next++; else made++;
    }
    CHECK(next == nr + 1 && made >= 20, "%d made ones, the last real one is %d of %d", made, next - 1, nr);
    printf("redstone-present: a panel that blurs a fast road: 24 pictures, %d made ones, the panel off by %d codes at most\n", made, worst);
    seen_before = all;
    stands_n = 0;
}

// ---- HDR10: the title's picture has 10 bits a channel, PQ codes. A picture of the window is told by its red code of 10 bits.
static u64 ten[3], film[3];
enum { HOLDS_PQ, HOLDS_8, HOLDS_10 };                 // what the title's picture holds: PQ codes in 10 bits; those of sRGB in 8; and those in 10, as a title has them that goes from HDR to SDR while it runs
static int ten_format;
enum { LEVELS = 7 };
static const int codes_[LEVELS] = { 200, 460, 300, 620, 380, 700, 540 };       // PQ codes: from a nit to several hundred
static int ten_level(int n) { return codes_[n % LEVELS]; }
static uint32_t ten_bits(int r, int g, int b)
{
    const uint32_t low = (uint32_t)(ten_format == MTLPixelFormatRGB10A2Unorm ? r : b), high = (uint32_t)(ten_format == MTLPixelFormatRGB10A2Unorm ? b : r);
    return low | (uint32_t)g << 10 | high << 20 | 3u << 30;
}
// `code`: red, green is 40 more and blue 40 less, so that no channel takes another's place unseen.
static void picture10(int code, int with_hud, int holds)
{
    @autoreleasepool {
        const int n = ++nr;
        const u64 at = (u64)(n % 8) * ROOM * 4, whole = at + ROOM * 4 * 8, covers = (u64)ROOM * 4 * 16, to = (holds == HOLDS_8 ? film : ten)[n % 3];
        struct wait_args before = { .serial = last_serials[n % 3], .timeout_ms = 2000 };
        call(8, &before);
        uint32_t *c = (uint32_t *)((char *)(uintptr_t)up.cpu + at), *l = (uint32_t *)((char *)(uintptr_t)up.cpu + whole);
        const uint32_t v = holds == HOLDS_8 ? 0xff000000u | (uint32_t)(code >> 2) << 16 | (uint32_t)((code + 40) >> 2) << 8 | (uint32_t)((code - 40) >> 2) : ten_bits(code, code + 40, code - 40);
        for (int i = 0; i < W * H; i++) { c[i] = v; l[i] = i % W < 32 && i / W < 32 ? ten_bits(900, 500, 100) : v; }
        words_n = 0;
        PUT(K_TEMPORAL_UPSCALE, color, depth_, motion, 0, 0, scaled, (u64)IW | (u64)IH << 32, (u64)W | (u64)H << 32, (u64)IW | (u64)IH << 32, 0,
            bits(1, 1), bits(1, 0), 0x8ull, bits(0.1f, 1000), bits(60, 1.0f / 30));
        PUT(K_UPLOAD, up.handle, with_hud == IN_PICTURE ? whole : at, W * 4, W * 4 * H, to, 0, 0, 0, 0, 0, W, H, 1);
        if (with_hud == IN_PICTURE) {               // the scene ahead of its HUD, and the HUD's cover (fg-scene.h)
            pthread_mutex_lock(&submit_lock);
            id<MTLTexture> scene = mfx_ensure_private_tex(&fg_curr_color, &fg_curr_w, &fg_curr_h, &fg_curr_fmt, &fg_curr_usage, W, H, (MTLPixelFormat)ten_format,
                                                          MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | fg_ui_color_extra_usage, nil);
            id<MTLTexture> cover = mfx_ensure_private_tex(&fg_scene_cover, &fg_scene_cw, &fg_scene_ch, &fg_scene_cfmt, &fg_scene_cusage, W, H, MTLPixelFormatR8Unorm,
                                                          MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, nil);
            pthread_mutex_unlock(&submit_lock);
            uint8_t *k = (uint8_t *)(uintptr_t)up.cpu + covers;
            // It lets the scene through, but the HUD itself does not change with it: neither may what is seen of it in a made picture.
            for (int i = 0; i < W * H; i++) k[i] = i % W < 32 && i / W < 32 ? 150 : 0;
            PUT(K_UPLOAD, up.handle, at, W * 4, W * 4 * H, (u64)(uintptr_t)(__bridge void *)scene, 0, 0, 0, 0, 0, W, H, 1);
            PUT(K_UPLOAD, up.handle, covers, W, W * H, (u64)(uintptr_t)(__bridge void *)cover, 0, 0, 0, 0, 0, W, H, 1);
        }
        struct submit_args s = { .stream = (u64)(uintptr_t)words, .words = words_n };
        call(7, &s);
        CHECK(s.ok, "stopped at word %llu", s.bad);
        last_serials[n % 3] = s.serial;
        if (with_hud == IN_PICTURE) { fg_composite_target = OBJ(to); fg_scene_shown = YES; }
        struct present_args p = { .frame = (u64)n, .texture = to, .overlay = with_hud == OWN_PLANE ? hud : 0, .pq = holds == HOLDS_PQ };
        present(&p);
        CHECK(p.ok, "picture %d was not presented", n);
        usleep((useconds_t)title_us);
    }
}
// Of picture `i` of the window: in the middle or in the HUD's corner; channel 0 red.
static int window10(int i, int corner, int channel)
{
    uint32_t v;
    memcpy(&v, (const uint8_t *)pixels.contents + ((NSUInteger)i * 2 + (NSUInteger)corner) * AT, 4);
    return (int)(v >> (20 - 10 * channel) & 1023);
}
static int through(void)
{
    for (int i = 0; i < 2000 && (atomic_load(&rl_under_way) || atomic_load(&present_line_has) || fl_open); i++) usleep(1000);
    usleep(60000);
    for (int i = 0; i < 2000 && atomic_load(&copied_n) < atomic_load(&seen_n); i++) usleep(1000);
    stands_n = 0;
    return atomic_load(&seen_n);
}
// Pictures that stand still: every one of the window, made or the title's own, has to have the same codes to within one. Returns the red one.
static int still(int code, int with_hud, int holds, int *hud_code)
{
    for (int i = 0; i < 4; i++) picture10(code, with_hud, holds);
    const int from = through();
    for (int i = 0; i < 8; i++) picture10(code, with_hud, holds);
    const int all = through();
    CHECK(all - from >= 14, "%d pictures of the window for 8 of the title's: there are no made ones", all - from);
    int least[2] = { 0 };
    for (int k = 0; k < 2; k++) for (int c = 0; c < 3; c++) {
        int low = 1023, high = 0;
        for (int i = from; i < all; i++) { const int v = window10(i, k, c); low = MIN(low, v); high = MAX(high, v); }
        CHECK(high - low <= 1, "code %d, %s, channel %d: made and real ones go from %d to %d", code, k ? "the corner" : "the middle", c, low, high);
        if (!c) least[k] = low;
    }
    if (hud_code) *hud_code = least[1];
    return least[0];
}
static void hdr10(void)
{
    int all_made = 0;
    layer.pixelFormat = hdr_present_format();
    // A larger window, as a title mostly has: MetalFX scales the made picture and the real one, both with one scaler, or it would be made anew with every picture.
    const BOOL larger = getenv("TEST_LARGER") != NULL;
    if (larger) layer.drawableSize = CGSizeMake(2 * W, 2 * H);
    for (int i = 0; i < 3; i++) { ten[i] = texture_((MTLPixelFormat)ten_format, W, H); film[i] = texture_(MTLPixelFormatBGRA8Unorm, W, H); }
    title_us = fl_asked() ? 28000 : 9000;
    if (fl_asked()) { atomic_store(&rp_least_ns, 8333333); atomic_store(&rp_step_ns, 8333333); }
    for (int i = 0; i < 60; i++) picture10(ten_level(nr + 1), OWN_PLANE, HOLDS_PQ);
    through();
    CHECK(rs_makes(&rs_choice), "MetalFX has the pictures");
    // What the window makes of each level, and of the middle between each two that follow one another.
    int shown[LEVELS], middle[LEVELS], own_hud = 0, in_hud = 0;
    for (int k = 0; k < LEVELS; k++) {
        int corner;
        shown[k] = still(codes_[k], k & 1 ? OWN_PLANE : NO_HUD, HOLDS_PQ, &corner);
        if (k & 1) own_hud = corner;
        middle[k] = still((codes_[k] + codes_[(k + 1) % LEVELS]) / 2, NO_HUD, HOLDS_PQ, NULL);
    }
    still(codes_[0], IN_PICTURE, HOLDS_PQ, &in_hud);
    CHECK(own_hud && in_hud);
    printf("redstone-present: HDR10, format %d: made and real ones within one code on %d levels\n", ten_format, 2 * LEVELS + 1);
    id const scaler = fx4_scaler;
    CHECK(!larger || scaler, "nothing scales for the larger window");
    for (int with_hud = NO_HUD; with_hud <= IN_PICTURE; with_hud++) {
        picture10(ten_level(nr + 1), with_hud, HOLDS_PQ);
        const int from = through();
        int next = nr + 1, made = 0;
        for (int i = 0; i < 60; i++) picture10(ten_level(nr + 1), with_hud, HOLDS_PQ);
        const int all = through();
        for (int i = from; i < all; i++) {
            const int v = window10(i, 0, 0), h = window10(i, 1, 0), half = middle[(next - 1) % LEVELS];
            if (with_hud) CHECK(abs(h - (with_hud == OWN_PLANE ? own_hud : in_hud)) <= 1, "the HUD (%d) of picture %d has %d", with_hud, i, h);
            if (abs(v - shown[next % LEVELS]) <= 1) { next++; continue; }
            CHECK(abs(v - half) <= 1, "HUD %d: picture %d of the window has %d; half way from %d to %d is %d", with_hud, i, v, shown[(next - 1) % LEVELS], shown[next % LEVELS], half);
            made++;
        }
        CHECK(next == nr + 1 && made >= 54, "HUD %d: %d made ones, the last real one is %d of %d", with_hud, made, next - 1, nr);
        all_made += made;
        CHECK(fx4_scaler == scaler, "HUD %d: the scaler was made anew", with_hud);
        printf("redstone-present: HDR10, HUD %d: 60 pictures, %d made ones, each half way between its two in codes\n", with_hud, made);
    }
    // A film without HDR and back, without a pause: nothing is made of one of each.
    const int as_hdr = still(600, NO_HUD, HOLDS_PQ, NULL), as_film = still(300, NO_HUD, HOLDS_8, NULL);
    CHECK(abs(as_hdr - as_film) > 20);
    const int from = through();
    int films = 0, scenes = 0;
    for (int i = 0; i < 48; i++) { const BOOL is_film = i / 6 & 1; picture10(is_film ? 300 : 600, NO_HUD, is_film ? HOLDS_8 : HOLDS_PQ); }
    const int all = through();
    for (int i = from; i < all; i++) {
        const int v = window10(i, 0, 0);
        if (abs(v - as_film) <= 1) films++;
        else { CHECK(abs(v - as_hdr) <= 1, "picture %d of the window has %d: that is neither HDR's %d nor the film's %d", i, v, as_hdr, as_film); scenes++; }
    }
    CHECK(films >= 36 && scenes >= 36 && rs_makes(&rs_choice), "%d of films, %d of scenes", films, scenes);
    // A title that goes to SDR while it runs, as with HDR turned off in F10, and keeps its 10 bits: AMD Redstone goes on, by its programs for the codes of sRGB, and the made ones lie between
    // their two in those codes. Then back to HDR.
    int plain[LEVELS], between[LEVELS];
    for (int k = 0; k < LEVELS; k++) {
        plain[k] = still(codes_[k], NO_HUD, HOLDS_10, NULL);
        between[k] = still((codes_[k] + codes_[(k + 1) % LEVELS]) / 2, NO_HUD, HOLDS_10, NULL);
    }
    CHECK(rs_makes(&rs_choice) && stub.format == MTLPixelFormatRGBA8Unorm && abs(plain[5] - shown[5]) > 20, "format %lu, %d without HDR and %d with it", stub.format, plain[5], shown[5]);
    picture10(ten_level(nr + 1), NO_HUD, HOLDS_10);
    const int plain_from = through();
    int plain_next = nr + 1, plain_made = 0;
    for (int i = 0; i < 60; i++) picture10(ten_level(nr + 1), NO_HUD, HOLDS_10);
    const int plain_all = through();
    for (int i = plain_from; i < plain_all; i++) {
        const int v = window10(i, 0, 0), half = between[(plain_next - 1) % LEVELS];
        if (abs(v - plain[plain_next % LEVELS]) <= 1) { plain_next++; continue; }
        CHECK(abs(v - half) <= 1, "without HDR: picture %d of the window has %d, half way is %d", i, v, half);
        plain_made++;
    }
    CHECK(plain_next == nr + 1 && plain_made >= 54, "without HDR: %d made ones, the last real one is %d of %d", plain_made, plain_next - 1, nr);
    CHECK(abs(still(codes_[5], NO_HUD, HOLDS_PQ, NULL) - shown[5]) <= 1 && rs_makes(&rs_choice) && stub.format == MTLPixelFormatRGBA16Float);
    printf("redstone-present: 10 bits without HDR: 60 pictures, %d made ones by AMD Redstone\n", plain_made);
    // HDR turned off in F10 and on again (in thousandths and one more, hdr-options.h), where the title's codes stay what they are.
    for (int turn = 0; turn < 4; turn++) {
        atomic_store(&hdr_menu[HDR_OUTPUT], turn & 1 ? 1001 : 1);
        for (int i = 0; i < 3; i++) picture10(700, NO_HUD, HOLDS_PQ);
        const int v = still(700, NO_HUD, HOLDS_PQ, NULL);
        CHECK(turn & 1 ? abs(v - shown[5]) <= 1 : v < shown[5] - 20, "HDR %s in F10: %d, with HDR it was %d", turn & 1 ? "on" : "off", v, shown[5]);
    }
    CHECK(!atomic_load(&stub.wrong) && !atomic_load(error_word) && rs_makes(&rs_choice));
    printf("HDR10: ran, %d made pictures%s\n", all_made, larger ? ", in a larger window" : "");
    printf("redstone-present: PASS, HDR10 in format %d, films and F10 between%s\n", ten_format, fl_asked() ? ", the window asked late" : "");
    fflush(NULL);
    _exit(0);
}

// A steady rate (WINMAC_METALFX_FG_TARGET) goes on whoever makes the pictures: HDR turned off in F10, where the title's picture still has 10 bits, and on again, by AMD Redstone; and where that refuses them, by MetalFX
// in its place. The title makes 25 a second.
static double at_rate(const char *name, int holds)
{
    for (int i = 0; i < 25; i++) picture10(200, IN_PICTURE, holds);    // whoever makes them now takes over
    const int from = through();
    const double began = now_ns() * 1e-9;
    for (int i = 0; i < 75; i++) picture10(200 + 6 * i, IN_PICTURE, holds);   // MetalFX makes more than one only where it has the scene without its HUD
    const double took = now_ns() * 1e-9 - began;
    const int all = through();
    // It only gets lighter, so none may be darker than the one before it.
    for (int i = from + 1; i < all; i++) CHECK(window10(i, 0, 0) >= window10(i - 1, 0, 0) - 1, "%s: picture %d has %d behind %d", name, i, window10(i, 0, 0), window10(i - 1, 0, 0));
    printf("redstone-present: a steady rate, %s: %d pictures for 75 of the title's, %.1f a second\n", name, all - from, (all - from) / took);
    return (all - from) / took;
}
static void steady_rate(void)
{
    layer.pixelFormat = hdr_present_format();
    ten_format = MTLPixelFormatRGB10A2Unorm;
    for (int i = 0; i < 3; i++) ten[i] = texture_((MTLPixelFormat)ten_format, W, H);
    atomic_store(&rp_least_ns, 8333333);
    atomic_store(&rp_step_ns, 8333333);
    stub.ready = stub.times = 1;
    title_us = 38000;
    for (int turn = 0; turn < 2; turn++) {
        const double with = at_rate("HDR10, by AMD Redstone", HOLDS_PQ);
        CHECK(rs_makes(&rs_choice) && with > 54 && with < 66);
        const double without = at_rate("no HDR, by AMD Redstone", HOLDS_10);
        CHECK(rs_makes(&rs_choice) && without > 54 && without < 66);
        stub.ready = -1;
        const double instead = at_rate("no HDR, by MetalFX in its place", HOLDS_10);
        CHECK(!rs_makes(&rs_choice) && rs_choice.wanted && instead > 54 && instead < 66);
        stub.ready = 1;
    }
    const double again = at_rate("HDR10 again", HOLDS_PQ);
    CHECK(rs_makes(&rs_choice) && again > 54 && again < 66 && !atomic_load(&stub.wrong) && !atomic_load(error_word));
    puts("redstone-present: PASS, a steady rate with HDR off and on");
    fflush(NULL);
    _exit(0);
}

// Orders for the window that fail (failed-pictures.h): every `fails_each`th, 0: none. What the bridge is told of every one of them comes through here.
static _Atomic int fails_each, told_n, failed_n;
static NSError *test_error(id<MTL4CommitFeedback> told)
{
    const int n = atomic_fetch_add(&told_n, 1), each = atomic_load(&fails_each);
    if (told.error || !each || n % each) return told.error;
    atomic_fetch_add(&failed_n, 1);
    return [NSError errorWithDomain:MTL4CommandQueueErrorDomain code:MTL4CommandQueueErrorInternal userInfo:nil];
}
// MetalFX draws straight to the window's pictures, and a fifth of that fails. With WINMAC_HIDE_FAILED_PICTURES only what failed before anybody knew of a failure may show, without it all of them do.
static void failures(void)
{
    title_us = 9000;
    stub.ready = 1;
    f10(1);
    for (int i = 0; i < 60; i++) picture_(1);
    through();
    CHECK(!rs_makes(&rs_choice) && !atomic_load(&failed_n) && !atomic_load(&fp_line_has), "something is held though nothing failed");
    int from = through(), told = atomic_load(&told_n);
    for (int i = 0; i < 40; i++) picture_(1);
    int all = through();
    CHECK(all - from == atomic_load(&told_n) - told && all - from > 60, "%d shown of %d drawn", all - from, atomic_load(&told_n) - told);
    atomic_store(&told_n, 0);
    atomic_store(&fails_each, 5);
    for (int i = 0; i < 60; i++) picture_(1);
    from = all;
    all = through();
    const int drawn = atomic_load(&told_n), failed = atomic_load(&failed_n), bad = all - from - (drawn - failed);
    printf("redstone-present: %d pictures drawn straight to the window, %d of them failed, %d of those were shown (WINMAC_HIDE_FAILED_PICTURES %s)\n", drawn, failed, bad, fp_on() ? "on" : "off");
    CHECK(drawn > 90 && failed >= drawn / 5);
    if (fp_on()) CHECK(bad >= 1 && bad <= 2 && bad == atomic_load(&fp_shown_bad) && atomic_load(&fp_let_go) == failed - bad);
    else CHECK(bad == failed, "then the run with it says nothing");
    fflush(NULL);
    _exit(0);
}

int main(void)
{
    @autoreleasepool {
        if (@available(macOS 26.0, *)) { } else { puts("redstone-present: needs macOS 26; skipping"); return 0; }
        static _Atomic u64 done, errors, gpu;
        static struct init_args ia;
        ia.abi = ABI; ia.completion = (u64)(uintptr_t)&done; ia.errors = (u64)(uintptr_t)&errors; ia.gpu_ns = (u64)(uintptr_t)&gpu;
        call(0, &ia);
        CHECK(ia.ok, "%s", ia.err);
        if (!mtl4_cmd_active() || !mtl4_fx_enabled()) { puts("redstone-present: this Mac has no Metal 4 presenter; skipping"); return 0; }
        layer = [CAMetalLayer new];
        layer.device = device;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.framebufferOnly = NO;
        layer.drawableSize = CGSizeMake(W, H);
        ready = [device newSharedEvent];
        reads = [device newCommandQueue];
        pixels = [device newBufferWithLength:MOST * 2 * AT options:MTLResourceStorageModeShared];
        id<CAMetalDrawable> one = [layer nextDrawable];
        CHECK(one, "the layer gives no drawable");
        Class k = object_getClass(one);
        const struct { SEL s; IMP f; } with[5] = { { @selector(present), (IMP)now_ }, { @selector(presentAtTime:), (IMP)at_ }, { @selector(presentAfterMinimumDuration:), (IMP)behind_ },
            { @selector(addPresentedHandler:), (IMP)hears_ }, { @selector(presentedTime), (IMP)time_ } };
        for (int i = 0; i < 5; i++) class_replaceMethod(k, with[i].s, with[i].f, method_getTypeEncoding(class_getInstanceMethod(k, with[i].s)));
        one = nil;
        up.len = (u64)ROOM * 4 * 17;
        call(16, &up);
        CHECK(up.ok);
        color = texture_(MTLPixelFormatRGBA16Float, IW, IH);
        depth_ = texture_(MTLPixelFormatR32Float, IW, IH);
        motion = texture_(MTLPixelFormatRG16Float, IW, IH);
        scaled = texture_(MTLPixelFormatRGBA16Float, W, H);
        for (int i = 0; i < 3; i++) pictures[i] = texture_(MTLPixelFormatBGRA8Unorm, W, H);
        hud = texture_(MTLPixelFormatBGRA8Unorm, W, H);
        // The HUD: a square in the corner, and nothing else.
        uint32_t *c = (uint32_t *)(uintptr_t)up.cpu;
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) c[y * W + x] = x < 32 && y < 32 ? 0xfffa140au : 0;
        PUT(K_UPLOAD, up.handle, 0, W * 4, W * 4 * H, hud, 0, 0, 0, 0, 0, W, H, 1);
        struct submit_args s = { .stream = (u64)(uintptr_t)words, .words = words_n };
        call(7, &s);
        struct wait_args w = { .serial = s.serial, .timeout_ms = 5000 };
        call(8, &w);
        CHECK(w.done >= s.serial);
        stub.rounds = 50;
        id<MTLCommandBuffer> warm = [reads commandBuffer];                // the stand-in's program, which the first picture must not wait for
        stub_encode(warm, OBJ(pictures[0]), OBJ(pictures[1]), OBJ(hud), nil, nil);

        if (getenv("TEST_FAILS")) failures();
        ten_format = getenv("TEST_TEN") ? atoi(getenv("TEST_TEN")) : 0;
        if (ten_format) {
            if (!hdr_on()) { puts("redstone-present: SKIPPED, HDR10: no screen of this Mac shows HDR now"); fflush(NULL); _exit(0); }
            hdr10();
        }
        if (getenv("TEST_RATE")) {
            if (!hdr_on()) { puts("redstone-present: SKIPPED, a steady rate: no screen of this Mac shows HDR now"); fflush(NULL); _exit(0); }
            steady_rate();
        }

        // The GPU lost an order of the network's (fg-redstone.h, rs_spent), three times: each time another queue comes, a history begins there, and Redstone goes on.
        // (That the network itself takes another queue is for redstone-net.sh and redstone-several-gpu.sh to say: the stand-in here has that rule of its own.)
        if (getenv("TEST_LOST")) {
            stub.ready = 1;
            begins(); for (int i = 0; i < 100; i++) picture_(0);
            looks("AMD Redstone", 0, 0);
            CHECK(rs_makes(&rs_choice));
            for (int lost = 0; lost < 3; lost++) {
                atomic_store(&rs_queue_lost, 1);
                begins(); for (int i = 0; i < 40; i++) picture_(1);
                const int kept = looks("on another queue", 1, 1);
                CHECK(kept > 30 && rs_makes(&rs_choice), "%d made", kept);
            }
            puts("redstone-present: PASS, orders lost");
            fflush(NULL);
            _exit(0);
        }

        // Being made in the background: MetalFX has the pictures meanwhile, and gives them away.
        stub.ready = 0;
        begins(); for (int i = 0; i < 40; i++) picture_(0);
        looks("while it is being made", 0, 0);
        CHECK(maker() == FG_REDSTONE_PREPARES, "the menu says %llu", maker());
        stub.ready = 1;
        begins(); for (int i = 0; i < 150; i++) picture_(0);
        int made = looks("AMD Redstone", 0, 1);
        CHECK(maker() == FG_BY_REDSTONE, "the menu says %llu", maker());
        CHECK(made > 120, "%d made", made);
        if (fl_asked()) {
            // The window is asked late (fg-late.h), a title of 30 a second; the plan (redstone-pacing.h) learns the screen in the first of them.
            atomic_store(&rp_least_ns, 8333333);
            atomic_store(&rp_step_ns, 8333333);
            stub.times = 1;
            stub.neural = redstone_neural_asked();
            stub.network_us = 4000;
            title_us = 28000;
            begins(); for (int i = 0; i < 120; i++) picture_(1);
            looks("late: the plan learns", 1, 0);
            begins(); for (int i = 0; i < 150; i++) picture_(1);
            made = looks("late", 1, fg_pictures() < 3);
            CHECK(made > (fg_pictures() < 3 ? 130 : 250), "%d made", made);
            CHECK(fg_pictures() < 3 || stub.beside > 200, "%d beside the middle", stub.beside);
            begins(); for (int i = 0; i < 90; i++) picture_(IN_PICTURE);
            looks("late: a HUD in the picture", 1, 0);
            if (fg_pictures() < 3) panels_hold();
            // The pictures beside the middle cannot be made: the middle ones alone, or none, and all of the title's own.
            stub.rounds = 400000;
            begins(); for (int i = 0; i < 30; i++) picture_(1);
            looks("late: far too slow", 1, 0);
            stub.rounds = 50;
            usleep(200000);
            // MetalFX, off and back: what went late is on the screen before what comes behind it.
            f10(3); begins(); for (int i = 0; i < 40; i++) picture_(1); looks("late: chosen again", 1, 0);
            f10(1); begins(); for (int i = 0; i < 40; i++) picture_(1);
            const int made_by_metalfx = looks("late: F10: MetalFX", 1, 0) > 20;
            CHECK(!rs_late && !fl_open && made_by_metalfx, "it is still the line's turn");
            f10(3); begins(); for (int i = 0; i < 60; i++) picture_(1); CHECK(looks("late: F10: AMD Redstone", 1, 0) > 40);
            // The menu's multiplier is for AMD Redstone too, at once: 4x has more of them than 2x, and its default is the environment's again.
            const int first = fg_pictures();
            int rate[3] = { 0 };
            for (int k = 0; k < 3; k++) {
                struct panel_args times = { .op = 2, .slot = 5, .value = (u64[]){ 2, 4, 0 }[k] };
                panel(&times);
                CHECK(times.ok && times.value == (u64)(k < 2 ? 2 + 2 * k : first) && (int)times.value == fg_pictures(), "the menu is told %llu", times.value);
                begins(); for (int i = 0; i < 40; i++) picture_(1);
                looks("late: F10: another multiplier", 1, 0);
                begins(); for (int i = 0; i < 90; i++) picture_(1);
                rate[k] = looks((const char *[]){ "late: F10: 2x", "late: F10: 4x", "late: F10: as it was" }[k], 1, 0);
            }
            CHECK(rate[0] > 70 && rate[0] <= 91 && rate[1] > 150 && (first < 3 ? rate[2] <= 91 : rate[2] > 130), "%d, %d and %d made ones of 90", rate[0], rate[1], rate[2]);
            f10(0); begins(); for (int i = 0; i < 20; i++) picture_(1); CHECK(!looks("late: F10: off", 1, 0));
            printf("redstone-present: PASS, the window asked late, %d pictures, Neural Engine %d\n", fg_pictures(), redstone_neural_asked());
            fflush(NULL);
            _exit(0);
        }
        if (redstone_neural_asked()) {
            // Both networks on the Neural Engine, played by the stand-in's sleep.
            stub.neural = 1;
            stub.network_us = 1000;
            title_us = 25000;
            begins(); for (int i = 0; i < 100; i++) picture_(1);
            made = looks("over the Neural Engine", 1, 1);
            CHECK(maker() == FG_BY_REDSTONE_NEURAL, "the menu says %llu", maker());
            CHECK(made > 70 && rn_ever, "%d made", made);
            // Networks that take far longer than there is time for, without having said so: made ones are left out, the title's own never wait, and the
            // GPU has the next ones.
            stub.slow_us = 40000;
            begins(); for (int i = 0; i < 40; i++) picture_(1);
            looks("networks that take 80 ms", 1, 1);
            stub.slow_us = 0;
            begins(); for (int i = 0; i < 60; i++) picture_(1);
            made = looks("the GPU behind that", 1, 1);
            CHECK(made > 40, "%d made", made);
            usleep(5000000);
            begins(); for (int i = 0; i < 40; i++) picture_(1);
            looks("tried again behind a break", 1, 1);
            stub.breaks = 1;
            begins(); for (int i = 0; i < 40; i++) picture_(1);
            made = looks("the Neural Engine refuses", 1, 1);
            CHECK(made > 30 && rn_turn.never, "%d made", made);
            puts("redstone-present: PASS over the Neural Engine");
            fflush(NULL);
            _exit(0);
        }
        begins(); for (int i = 0; i < 100; i++) picture_(1);
        made = looks("with a HUD of its own", 1, 1);
        CHECK(made > 90, "%d made", made);
        begins(); for (int i = 0; i < 100; i++) picture_(IN_PICTURE);
        made = looks("with a HUD in the picture", 1, 1);
        CHECK(made > 90, "%d made", made);
        panels_hold();
        // A larger window, so that MetalFX scales both for it; and with that made ones that never go to the window.
        layer.drawableSize = CGSizeMake(2 * W, 2 * H);
        begins(); for (int i = 0; i < 60; i++) picture_(OWN_PLANE);
        made = looks("a larger window", 1, 1);
        CHECK(made > 50 && fx4_scaler, "%d made", made);
        stub.rounds = 400000;
        begins(); for (int i = 0; i < 4; i++) picture_(OWN_PLANE);
        looks("slow in a larger window", 1, 0);
        stub.rounds = 50;
        layer.drawableSize = CGSizeMake(W, H);
        f10(0); f10(3);
        // Refused pictures: those are missing, and after the third MetalFX has them for good.
        stub.refuses = 25;
        begins(); for (int i = 0; i < 120; i++) picture_(1);
        looks("it refuses some", 1, 0);
        CHECK(maker() == FG_REDSTONE_GIVEN_UP, "the menu says %llu", maker());
        CHECK(!rs_makes(&rs_choice));
        stub.refuses = 0;
        // F10: MetalFX, off, and Redstone again.
        CHECK(f10(1) == 1);
        begins(); for (int i = 0; i < 40; i++) picture_(1);
        looks("F10: MetalFX", 1, 0);
        CHECK(maker() == FG_BY_METALFX, "the menu says %llu", maker());
        CHECK(f10(0) == 0);
        begins(); for (int i = 0; i < 40; i++) picture_(1);
        CHECK(looks("F10: off", 1, 0) == 0 && maker() == FG_BY_NOBODY);
        CHECK(f10(3) == 3);
        begins(); for (int i = 0; i < 80; i++) picture_(1);
        CHECK(looks("F10: AMD Redstone", 1, 0) > 60);
        CHECK(f10(2) == 3);
        // It has no steps for this size any more: MetalFX at once.
        stub.ready = -1;
        stub_no_size = 1;
        begins(); for (int i = 0; i < 40; i++) picture_(1);
        looks("refuses the size", 1, 0);
        CHECK(maker() == FG_REDSTONE_LACKS_SIZE, "the menu says %llu", maker());
        CHECK(!rs_makes(&rs_choice));
        stub.ready = 1;
        // Far too slow for the title: pictures of its own are held up for a bounded time, then MetalFX has the made ones.
        stub.rounds = 400000;
        begins(); for (int i = 0; i < 60; i++) picture_(1);
        looks("far too slow", 1, 0);
        CHECK(maker() == FG_REDSTONE_RESTS, "the menu says %llu", maker());
        CHECK(!rs_makes(&rs_choice));
        // That change again and again: whether a place is free for a picture then is a matter of a few ms.
        for (int again = 0; again < 8; again++) {
            stub.rounds = 50;
            usleep(300000);
            f10(0); f10(3);
            begins(); for (int i = 0; i < 20; i++) picture_(1);
            looks("chosen again", 1, 0);
            stub.rounds = 400000;
            begins(); for (int i = 0; i < 50; i++) picture_(1);
            looks("far too slow, again", 1, 0);
        }
        puts("redstone-present: PASS");
        fflush(NULL);
        _exit(0);
    }
}
#endif
OBJC
} > "$TMP/test.m"
printf '#import <Metal/Metal.h>\nstatic NSError *test_error(id<MTL4CommitFeedback> told) API_AVAILABLE(macos(26.0));\n#define FP_ERROR(told) test_error(told)\n' > "$TMP/errors.h"
build() {       # TIMES, and what it is called
    /usr/bin/clang -include "$TMP/winmac-family.h" -include "$TMP/errors.h" -DTIMES="$1" -arch arm64 -mmacosx-version-min=15.0 -O1 -g -fobjc-arc -Wall -Wno-unused-function -Wno-unguarded-availability-new \
        -iquote "$ROOT/tools/metal/frame-replay" -iquote "$ROOT/tools/metal/bridge" -iquote "$TMP" -I"$ROOT" \
        -x objective-c "$TMP/test.m" -framework Metal -framework MetalFX -framework QuartzCore -framework Foundation -framework AppKit \
        -framework CoreAudio -framework GameController -framework CoreHaptics -framework IOKit -o "$TMP/$2"
}
build 5 large
run() {
    env TEST_TIMES="$TMP/times" TEST_RUN="$(echo "$*" | sed 's/WINMAC_//g')" WINMAC_METAL4_CMD=1 WINMAC_MTL4_FX=1 WINMAC_REDSTONE_FG=1 WINMAC_METAL_FPS_OVERLAY=0 WINMAC_METAL_PRESENT_FILTER=metalfx WINMAC_METALFX_FG_UI_SPLIT=1 WINMAC_METAL_NO_APP_NAP=0 "$@" "$TMP/${TEST:-test}" 2> "$TMP/log" || { tail -40 "$TMP/log"; exit 1; }
    [ -z "${SHOW_LOG:-}" ] || grep -E 'Redstone|MetalFX makes|Validation' "$TMP/log" || true
}
# `redstone-present.sh rate` runs the steady rate alone.
( TEST=large; run TEST_RATE=1 WINMAC_HDR=1 WINMAC_FG_LATE=1 WINMAC_METALFX_FG_TARGET=60 WINMAC_METALFX_FG_SETTLE=1 WINMAC_METALFX_FG_PROJECT=1 WINMAC_METALFX_FG_SCENE=1 )        # in a shell of its own: the runs behind it take the small one
[ "${1:-}" != rate ] || exit 0
build 1 test
# The title's HDR10 pictures first: RGB10A2 and BGR10A2. Where no screen shows HDR now the test says SKIPPED.
for ten in 90 94; do for late in 0 1; do run TEST_TEN=$ten WINMAC_HDR=1 WINMAC_FG_LATE=$late; run TEST_TEN=$ten TEST_LARGER=1 WINMAC_HDR=1 WINMAC_FG_LATE=$late; done; done
for hides in 0 1; do run TEST_FAILS=1 WINMAC_FG_LATE=0 WINMAC_HIDE_FAILED_PICTURES=$hides; done
for late in 0 1; do run TEST_LOST=1 WINMAC_FG_LATE=$late; done
run WINMAC_FG_LATE=0
for pictures in 2 3 4; do for neural in 0 1; do run WINMAC_FG_PICTURES=$pictures WINMAC_REDSTONE_NEURAL=$neural; done; done
run WINMAC_FG_AT_ONCE=0 WINMAC_REDSTONE_NEURAL=1
run WINMAC_FG_LATE=0 WINMAC_REDSTONE_NEURAL=1
grep -q 'computes on the graphics chip again, for 5 s' "$TMP/log" || { echo "late networks kept the pictures"; exit 1; }
grep -q 'for good: the Neural Engine says: the test wants it' "$TMP/log" || { echo "a network that failed kept the pictures"; exit 1; }
# How long the title stood through no fault of its own: about half a picture of a title at 23 a second is too long.
echo "redstone-present: ms the title waited beside an order of the network, was held on purpose, stood in all, at which picture; the longest first"
sort -rn "$TMP/times" | awk '{ printf "  %5.1f %5.1f %5.1f %5d ", $1, $2, $3, $4; $1 = $2 = $3 = $4 = ""; sub(/^ +/, ""); print }'
awk '$1 >= 25 { bad = 1 } END { exit bad }' "$TMP/times" || { echo "redstone-present: the title waited for 25 ms or more"; exit 1; }
