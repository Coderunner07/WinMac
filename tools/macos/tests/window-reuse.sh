#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# tools/metal/bridge/window-reuse.h. First with drawables of the test's own, by numbers: what counts as drawn to too soon, what does not, and how long whoever draws waits. No GPU, no window.
#   window-reuse.sh --screen [SECONDS]
# then takes the whole screen for some seconds each and shows noise there in HDR10, 80 pictures a second at times of their own, in every way the bridge could give them to the window, and says for each how often a
# picture was drawn to while the screen still had it. What that looks like nobody but a camera can tell.
set -eu
REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/winmac-window-reuse.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/test.m" <<'OBJC'
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>
typedef unsigned long long u64;
#include "window-reuse.h"
#define IS(x, ...) do { if (!(x)) { printf("window-reuse: not so (line %d, %s) ", __LINE__, #x); printf("" __VA_ARGS__); printf("\n"); fflush(stdout); _exit(1); } } while (0)
#define NEAR(a, b) (fabs((a) - (b)) < 1e-9)
// ---- By numbers ----
@interface Piece : NSObject @property IOSurfaceRef iosurface; @end
@implementation Piece @end
@interface Fake : NSObject { @public void (^told)(id); double at; } @property(strong) Piece *texture; @end
@implementation Fake
- (void)addPresentedHandler:(void (^)(id))h { told = [h copy]; }
- (double)presentedTime { return at; }
@end
@interface Row : NSObject { @public NSMutableArray *gives; } @end
@implementation Row
- (id)nextDrawable { id d = gives.firstObject; if (d) [gives removeObjectAtIndex:0]; return d; }
@end
static void shows(Fake *f, double at) { f->at = at; f->told(f); }
static Fake *fake(Piece *p) { Fake *f = [Fake new]; f.texture = p; return f; }
static void anew(void) { wr_deaf = 0; wr_seen = wr_odd = 0; wr_straight = wr_wholes = 0; memset(wr_ring, 0, sizeof wr_ring); wr_nr = 0; memset(&wr_all, 0, sizeof wr_all); }
static void numbers(void)
{
    Piece *p[3] = { [Piece new], [Piece new], [Piece new] };
    // Three go round, each shows 10 ms behind the last one. The fourth takes the first piece, which the screen lets go of when the second shows, at 1.010.
    static const struct { double from; int stood, scan; double most, least; const char *what; } of[] = {
        { 1.0099, 1, 0, .0001, -.0001, "a tenth of a ms too soon" }, { 1.0000, 1, 0, .010, -.010, "as it began to show" }, { 1.0101, 0, 1, 0, .0001, "right behind it" },
        { 1.0190, 0, 0, 0, .0090, "a scan later" } };
    for (size_t k = 0; k < sizeof of / sizeof *of; k++) for (int late = 0; late < 2; late++) {
        anew();
        Fake *f[4]; u64 nr[4];
        for (int i = 0; i < 4; i++) { f[i] = fake(p[i % 3]); nr[i] = wr_goes((id)f[i]); IS(nr[i] == (u64)i + 1); if (i < 3) wr_begins(nr[i], .9 + .001 * i); }
        shows(f[0], 1.000);
        if (late) wr_begins(nr[3], of[k].from);      // known ahead of when the one behind it showed, or after
        shows(f[1], 1.010);
        if (!late) wr_begins(nr[3], of[k].from);
        IS(wr_all.n == 1 && wr_all.stood == of[k].stood && wr_all.scan == of[k].scan && NEAR(wr_all.most, of[k].most) && NEAR(wr_all.least, of[k].least), "%s", of[k].what);
        char line[500];
        IS(wr_line(line, sizeof line) == 1 && strstr(line, "1 pictures of the window") && !wr_line(line, sizeof line));
    }
    // One that never showed spoils nothing and is no follower: the second is left out, so the first is let go of when the third shows. The second's own piece is free at once.
    anew();
    Fake *f[5]; u64 nr[5];
    for (int i = 0; i < 5; i++) { f[i] = fake(p[i % 3]); nr[i] = wr_goes((id)f[i]); }
    shows(f[0], 1.000); shows(f[1], 0); wr_begins(nr[3], 1.015); wr_begins(nr[4], 1.001);
    IS(!wr_all.n); shows(f[2], 1.020);
    IS(wr_all.n == 1 && wr_all.stood == 1 && NEAR(wr_all.most, .005));
    // macOS drops all behind the first, and the window gives the first one's piece: the screen has that still. Another one is asked for, and that is free.
    anew();
    for (int i = 0; i < 3; i++) { f[i] = fake(p[i]); wr_goes((id)f[i]); }
    shows(f[0], 1.0);
    Row *window = [Row new];
    window->gives = [@[ fake(p[0]), fake(p[1]) ] mutableCopy];
    IS([(id)wr_next((id)window) texture] == p[0], "those behind it may show yet");
    shows(f[1], 0); shows(f[2], 0);
    window->gives = [@[ fake(p[0]), fake(p[1]) ] mutableCopy];
    IS([(id)wr_next((id)window) texture] == p[1] && !window->gives.count && wr_all.others == 1);
    window->gives = [@[ fake(p[2]) ] mutableCopy];
    IS([(id)wr_next((id)window) texture] == p[2] && wr_all.others == 1);
    // The way: whole steps, then half ones, then whole ones for long enough. Two changes; the picture drawn to too soon beside the first of them is told as such, the one in the middle of the long whole ones is not.
    anew();
    double t = 5;
    char line[600];
    for (int i = 0; i < 90; i++) {
        t += i >= 20 && i < 30 ? 3 * WR_SCAN / 2 : 2 * WR_SCAN;
        Fake *g = fake(p[i % 3]);
        const u64 k = wr_goes((id)g);
        shows(g, t);
        if (i == 22 || i == 75) wr_begins(k, t - 5 * WR_SCAN);
    }
    IS(wr_line(line, sizeof line) == 2 && strstr(line, "or back 2 times, 1 of the 2 were beside that"), "%s", line);
    // Who draws waits until that time and `behind` it, no longer, and not at all where it is over; and for no more than WR_LOST where nobody tells.
    anew();
    for (int i = 0; i < 3; i++) { f[i] = fake(p[i]); wr_goes((id)f[i]); }
    const double now = wr_now();
    shows(f[0], now - .02); shows(f[1], now + .008);
    const double took = wr_waits((id)fake(p[0]), .003);
    IS(took > .0100 && took < .0135, "%.4f", took);
    IS(wr_waits((id)fake([Piece new]), .01) == 0 && wr_waits((id)fake(p[0]), 0) == 0 && wr_all.held == 1);
    const double lost = wr_waits((id)fake(p[1]), 0);
    IS(lost >= WR_LOST && lost < WR_LOST + .006, "%.4f", lost);
    // Three in a row where macOS tells nothing, as for a window that is covered: then nobody waits any more, until it does
    IS(wr_waits((id)fake(p[1]), 0) >= WR_LOST && wr_waits((id)fake(p[1]), 0) >= WR_LOST && wr_waits((id)fake(p[1]), 0) == 0);
    Fake *const any = fake([Piece new]);
    wr_goes((id)any); shows(any, 0);
    // Told in the middle of the wait
    Fake *const third = f[2];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5000000), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{ shows(third, wr_now()); });
    const double news = wr_waits((id)fake(p[1]), 0);
    IS(news > .004 && news < .015, "%.4f", news);
    anew();
    puts("window-reuse: PASS, by numbers");
}
// ---- On the screen ----
enum { AS_NOW, BY_ORDER, METAL4, HOLD, WAYS };
static const char *const names[WAYS] = { "Metal 3, named to the screen behind the order (as fg-late.h does)", "Metal 3, presentDrawable:atTime: in the order", "Metal 4, waitForDrawable and signalDrawable", "Metal 3, waits for the screen (WINMAC_WINDOW_HOLD)" };
@interface Window : NSWindow @end
@implementation Window - (BOOL)canBecomeKeyWindow { return YES; } @end
static id<MTLDevice> gpu;
static CAMetalLayer *layer;
static id<MTLTexture> noise[4];
static id<MTLRenderPipelineState> copies;
static void way(int which, double seconds)
{
    id<MTLCommandQueue> queue = [gpu newCommandQueue], load = [gpu newCommandQueue];
    id<MTL4CommandQueue> queue4 = [gpu newMTL4CommandQueue];
    id<MTLResidencySet> set = [gpu newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
    for (int i = 0; i < 4; i++) [set addAllocation:noise[i]];
    [set commit];
    [queue4 addResidencySet:set]; [queue4 addResidencySet:layer.residencySet];
    id<MTL4CommandAllocator> alloc[8]; for (int i = 0; i < 8; i++) alloc[i] = [gpu newCommandAllocator];
    MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new]; td.maxTextureBindCount = 1;
    id<MTL4ArgumentTable> table = [gpu newArgumentTableWithDescriptor:td error:nil];
    dispatch_semaphore_t slots = dispatch_semaphore_create(8), busy = dispatch_semaphore_create(2);
    char line[600];
    wr_line(line, sizeof line);
    const double step = 1 / 80.0, end = wr_now() + seconds;
    double at = wr_now() + .05;
    int n = 0, none = 0;
    for (; wr_now() < end; n++) @autoreleasepool {
        // The title keeps the GPU busy meanwhile
        if (!dispatch_semaphore_wait(busy, DISPATCH_TIME_NOW)) {
            id<MTLCommandBuffer> c = [load commandBuffer];
            id<MTLBlitCommandEncoder> b = [c blitCommandEncoder];
            for (int i = 0; i < 40; i++) [b copyFromTexture:noise[i & 1] toTexture:noise[2 + (i & 1)]];
            [b endEncoding];
            [c addCompletedHandler:^(id<MTLCommandBuffer> d) { (void)d; dispatch_semaphore_signal(busy); }];
            [c commit];
        }
        id<CAMetalDrawable> d = [layer nextDrawable];
        if (!d) { none++; continue; }
        if (which == HOLD) wr_waits(d, 0);
        const u64 nr = wr_goes(d);
        at = fmax(at + step, wr_now() + .004);
        if (which == METAL4) {
            dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
            id<MTL4CommandBuffer> cb = [gpu newCommandBuffer];
            [alloc[n & 7] reset];
            [cb beginCommandBufferWithAllocator:alloc[n & 7]];
            MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
            pass.colorAttachments[0].texture = d.texture; pass.colorAttachments[0].loadAction = MTLLoadActionDontCare; pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTL4RenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass];
            [e setRenderPipelineState:copies];
            [table setTexture:noise[n & 1].gpuResourceID atIndex:0];
            [e setArgumentTable:table atStages:MTLRenderStageFragment];
            [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [e endEncoding];
            [cb endCommandBuffer];
            MTL4CommitOptions *o = [MTL4CommitOptions new];
            [o addFeedbackHandler:^(id<MTL4CommitFeedback> f) { (void)cb; wr_begins(nr, f.error ? 0 : f.GPUStartTime); dispatch_semaphore_signal(slots); }];
            [queue4 waitForDrawable:d];
            [queue4 commit:&cb count:1 options:o];
            [queue4 signalDrawable:d];
            [d presentAtTime:at];
            continue;
        }
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = d.texture; pass.colorAttachments[0].loadAction = MTLLoadActionDontCare; pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTLRenderCommandEncoder> e = [cb renderCommandEncoderWithDescriptor:pass];
        [e setRenderPipelineState:copies];
        [e setFragmentTexture:noise[n & 1] atIndex:0];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [e endEncoding];
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { wr_begins(nr, done.error ? 0 : done.GPUStartTime); }];
        if (which == BY_ORDER) { [cb presentDrawable:d atTime:at]; [cb commit]; }
        else { [cb commit]; [cb waitUntilScheduled]; [d presentAtTime:at]; }
    }
    usleep(150000);
    int seen = 0, unseen = 0;
    pthread_mutex_lock(&wr_lock);
    for (int i = 0; i < WR_RING; i++) if (wr_ring[i].told) { if (wr_ring[i].shown > 0) seen++; else unseen++; }
    pthread_mutex_unlock(&wr_lock);
    wr_line(line, sizeof line);
    printf("  %s:\n    %.0f a second; %s (of the last %d %d were not shown%s)\n", names[which], n / seconds, line[0] ? line : "nothing was told", seen + unseen, unseen, none ? ", and the window gave none now and then" : "");
    fflush(stdout);
}
static void screen(double seconds, int only)
{
    gpu = MTLCreateSystemDefaultDevice();
    NSApplication *app = NSApplication.sharedApplication;
    app.activationPolicy = NSApplicationActivationPolicyRegular;
    NSScreen *s = NSScreen.mainScreen;
    Window *w = [[Window alloc] initWithContentRect:s.frame styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    w.level = NSScreenSaverWindowLevel; w.opaque = YES; w.backgroundColor = NSColor.blackColor;
    NSView *v = [[NSView alloc] initWithFrame:s.frame];
    layer = [CAMetalLayer new];
    layer.device = gpu; layer.pixelFormat = MTLPixelFormatBGR10A2Unorm; layer.framebufferOnly = !getenv("TEST_PLAIN"); layer.maximumDrawableCount = 3; layer.opaque = YES;
    CGColorSpaceRef pq = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ); layer.colorspace = pq; layer.wantsExtendedDynamicRangeContent = YES;
    const NSUInteger W = (NSUInteger)(s.frame.size.width * s.backingScaleFactor), H = (NSUInteger)(s.frame.size.height * s.backingScaleFactor);
    layer.drawableSize = CGSizeMake(W, H); layer.contentsScale = s.backingScaleFactor;
    layer.frame = v.bounds;
    v.layer = layer; v.wantsLayer = YES; w.contentView = v;
    w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary;
    [app finishLaunching]; [w makeKeyAndOrderFront:nil]; [w orderFrontRegardless]; [app activateIgnoringOtherApps:YES]; [NSCursor hide];
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGR10A2Unorm width:W height:H mipmapped:NO];
    t.usage = MTLTextureUsageShaderRead; t.storageMode = MTLStorageModeShared;
    uint32_t *c = malloc(W * H * 4);
    for (int i = 0; i < 4; i++) {
        uint32_t h = 1 + (uint32_t)i;
        for (NSUInteger k = 0; k < W * H; k++) { h = h * 1664525u + 1013904223u; const uint32_t g = 200 + (h >> 24); c[k] = 3u << 30 | (g / 2) << 20 | g << 10 | (g / 2); }   // green, and nothing to compress
        noise[i] = [gpu newTextureWithDescriptor:t];
        [noise[i] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:c bytesPerRow:W * 4];
    }
    free(c);
    id<MTLLibrary> l = [gpu newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\nvertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3.0f : -1.0f, i == 2 ? 3.0f : -1.0f, 0, 1); }\n"
        @"fragment float4 f(float4 at [[position]], texture2d<float, access::read> t [[texture(0)]]) { return t.read(uint2(at.xy)); }\n" options:nil error:nil];
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [l newFunctionWithName:@"v"]; d.fragmentFunction = [l newFunctionWithName:@"f"]; d.colorAttachments[0].pixelFormat = layer.pixelFormat;
    copies = [gpu newRenderPipelineStateWithDescriptor:d error:nil];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        usleep(1200000);                            // until macOS gives the screen to it alone
        // Does anybody see it at all? Else every number behind this says nothing.
        __block _Atomic int seen = 0;
        for (int i = 0; i < 30; i++) @autoreleasepool {
            id<CAMetalDrawable> x = [layer nextDrawable];
            id<MTLCommandBuffer> c = [[gpu newCommandQueue] commandBuffer];
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            pass.colorAttachments[0].texture = x.texture; pass.colorAttachments[0].loadAction = MTLLoadActionClear; pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            [[c renderCommandEncoderWithDescriptor:pass] endEncoding];
            [x addPresentedHandler:^(id<MTLDrawable> y) { if (y.presentedTime > 0) atomic_fetch_add(&seen, 1); }];
            [c presentDrawable:x]; [c commit];
        }
        usleep(100000);
        __block int visible = 0;
        dispatch_sync(dispatch_get_main_queue(), ^{ visible = (w.occlusionState & NSWindowOcclusionStateVisible) != 0; });
        if (atomic_load(&seen) < 10) { printf("window-reuse: macOS shows none of it (%d of 30, the window is %s): nothing is measured\n", atomic_load(&seen), visible ? "visible" : "covered"); fflush(stdout); _exit(3); }
        printf("window-reuse: %lux%lu, HDR10, the window's memory %s\n", (unsigned long)W, (unsigned long)H, layer.framebufferOnly ? "compressed" : "plain");
        for (int k = 0; k < WAYS; k++) if (only < 0 || only == k) way(k, seconds);
        // And with changes: a small window that comes and goes on top makes macOS put the picture together with it, and then not.
        __block NSWindow *top;
        dispatch_sync(dispatch_get_main_queue(), ^{
            top = [[NSWindow alloc] initWithContentRect:NSMakeRect(40, 40, 24, 24) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
            top.level = NSScreenSaverWindowLevel + 1; top.backgroundColor = NSColor.grayColor; top.releasedWhenClosed = NO;
            __block int up = 0;
            [NSTimer scheduledTimerWithTimeInterval:.4 repeats:YES block:^(NSTimer *x) { (void)x; if (up ^= 1) [top orderFrontRegardless]; else [top orderOut:nil]; }];
        });
        puts("  -- with a small window that comes and goes on top, every 0.4 s:");
        for (int k = 0; k < WAYS; k++) if (only < 0 || only == k) way(k, seconds);
        _exit(0);
    });
    [app run];
}
int main(int argc, char **argv)
{
    @autoreleasepool {
        setenv("WINMAC_WINDOW_HOLD", "1", 1);
        numbers();
        if (argc > 1) screen(argc > 2 ? atof(argv[2]) : 3, getenv("TEST_WAY") ? atoi(getenv("TEST_WAY")) : -1);
        return 0;
    }
}
OBJC
/usr/bin/clang -O1 -fobjc-arc -Wall -Wno-unused-function -Wno-unguarded-availability-new -Wno-deprecated-declarations -Werror -I"$REPO/tools/metal/bridge" "$TMP/test.m" -framework AppKit -framework Metal -framework QuartzCore -framework Foundation -framework CoreGraphics -o "$TMP/test"
[ -z "${KEEP_PROGRAM:-}" ] || cp "$TMP/test" "$KEEP_PROGRAM"
"$TMP/test" "$@"
