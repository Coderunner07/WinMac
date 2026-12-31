#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# tools/metal/bridge/window-reuse.h. First with drawables of the test's own, by numbers: what counts as drawn to too soon, what does not, and how long whoever draws waits. No GPU, no window.
#   window-reuse.sh --screen [SECONDS]
# then takes the whole screen for some twenty seconds and shows one dim grey there that changes slowly, in the ways the bridge gives pictures to the window, with the hold and without, and says for each how often a picture was
# drawn to while the screen still had it, and how long the title's thread stood for it. Nothing in it may flash.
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
// Nothing here may flash: the whole screen is one dim grey that takes eight seconds to get a little lighter and back, and what comes and goes on top has the same grey. The window's memory is plain unless TEST_COMPRESSED
// is set, for compressed a picture that is drawn to too soon may be seen as magenta. The numbers are the same.
enum { LATE, LATE_HELD, DIRECT, DIRECT_HELD, WAYS };
static const char *const names[WAYS] = { "Metal 3, as fg-late.h", "Metal 3, held", "Metal 4, straight from the title's thread", "Metal 4, held on a line of its own" };
@interface Window : NSWindow @end
@implementation Window - (BOOL)canBecomeKeyWindow { return YES; } @end
static id<MTLDevice> gpu;
static CAMetalLayer *layer;
static double grey(void) { return 0.16 + 0.03 * sin(2 * M_PI * wr_now() / 8); }
static void way(int which, double rate, double seconds)
{
    id<MTLCommandQueue> queue = [gpu newCommandQueue];
    id<MTL4CommandQueue> queue4 = [gpu newMTL4CommandQueue];
    [queue4 addResidencySet:layer.residencySet];
    id<MTL4CommandAllocator> alloc[8]; for (int i = 0; i < 8; i++) alloc[i] = [gpu newCommandAllocator];
    dispatch_semaphore_t slots = dispatch_semaphore_create(8);
    id<MTLSharedEvent> ready = [gpu newSharedEvent];
    char line[700];
    wr_line(line, sizeof line);
    const int held = which == LATE_HELD || which == DIRECT_HELD;
    const double end = wr_now() + seconds;
    double at = wr_now() + .05, stood = 0, longest = 0;
    int n = 0;
    for (; wr_now() < end; n++) @autoreleasepool {
        const double c = grey(), asked = wr_now();
        id<CAMetalDrawable> d = held ? wr_next(layer) : [layer nextDrawable];
        if (!d) continue;
        if (which == LATE_HELD) wr_waits(d, 0);
        const double took = wr_now() - asked;
        stood += took; longest = fmax(longest, took);
        at = rate > 0 ? fmax(at + 1 / rate, wr_now() + .004) : 0;
        const double when = at;
        const MTLClearColor colour = MTLClearColorMake(c, c, c, 1);
        if (which >= DIRECT) {
            dispatch_semaphore_wait(slots, DISPATCH_TIME_FOREVER);
            id<MTL4CommandBuffer> cb = [gpu newCommandBuffer];
            [alloc[n & 7] reset];
            [cb beginCommandBufferWithAllocator:alloc[n & 7]];
            MTL4RenderPassDescriptor *pass = [MTL4RenderPassDescriptor new];
            pass.colorAttachments[0].texture = d.texture; pass.colorAttachments[0].loadAction = MTLLoadActionClear; pass.colorAttachments[0].clearColor = colour; pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            [[cb renderCommandEncoderWithDescriptor:pass] endEncoding];
            [cb endCommandBuffer];
            void (^shows)(void) = ^{
                __block id<MTL4CommandBuffer> one = cb;
                const u64 nr = wr_goes(d);
                MTL4CommitOptions *o = [MTL4CommitOptions new];
                [o addFeedbackHandler:^(id<MTL4CommitFeedback> f) { (void)cb; wr_begins(nr, f.error ? 0 : f.GPUStartTime); dispatch_semaphore_signal(slots); }];
                [queue4 waitForDrawable:d];
                [queue4 commit:&one count:1 options:o];
                [queue4 signalDrawable:d];
                if (when > 0) [d presentAtTime:when]; else [d present];
            };
            if (which == DIRECT) shows();
            else { ready.signaledValue = (u64)n + 1; wr_in_turn(ready, (u64)n + 1, 1, nil, nil, d, shows); }
            continue;
        }
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
        pass.colorAttachments[0].texture = d.texture; pass.colorAttachments[0].loadAction = MTLLoadActionClear; pass.colorAttachments[0].clearColor = colour; pass.colorAttachments[0].storeAction = MTLStoreActionStore;
        [[cb renderCommandEncoderWithDescriptor:pass] endEncoding];
        const u64 nr = wr_goes(d);
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { wr_begins(nr, done.error ? 0 : done.GPUStartTime); }];
        [cb commit]; [cb waitUntilScheduled];
        if (when > 0) [d presentAtTime:when]; else [d present];
    }
    wr_drains();
    usleep(150000);
    wr_line(line, sizeof line);
    printf("  %-42s %3.0f a second; the title's thread stood %.1f ms a picture, %.1f at most; %s\n", names[which], n / seconds, stood * 1e3 / n, longest * 1e3, line[0] ? line : "nothing was told");
    fflush(stdout);
}
static void screen(double seconds)
{
    gpu = MTLCreateSystemDefaultDevice();
    NSApplication *app = NSApplication.sharedApplication;
    app.activationPolicy = NSApplicationActivationPolicyRegular;
    NSScreen *s = NSScreen.mainScreen;
    Window *w = [[Window alloc] initWithContentRect:s.frame styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    NSColor *const dim = [NSColor colorWithWhite:.16 alpha:1];
    w.level = NSScreenSaverWindowLevel; w.opaque = YES; w.backgroundColor = dim;
    NSView *v = [[NSView alloc] initWithFrame:s.frame];
    layer = [CAMetalLayer new];
    layer.device = gpu; layer.pixelFormat = MTLPixelFormatBGRA8Unorm; layer.framebufferOnly = getenv("TEST_COMPRESSED") != NULL; layer.maximumDrawableCount = 3; layer.opaque = YES;
    CGColorSpaceRef srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); layer.colorspace = srgb;
    const NSUInteger W = (NSUInteger)(s.frame.size.width * s.backingScaleFactor), H = (NSUInteger)(s.frame.size.height * s.backingScaleFactor);
    layer.drawableSize = CGSizeMake(W, H); layer.contentsScale = s.backingScaleFactor;
    layer.frame = v.bounds;
    v.layer = layer; v.wantsLayer = YES; w.contentView = v;
    w.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary;
    [app finishLaunching]; [w makeKeyAndOrderFront:nil]; [w orderFrontRegardless]; [app activateIgnoringOtherApps:YES]; [NSCursor hide];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        usleep(1200000);                            // until macOS gives the screen to it alone
        // Does anybody see it at all? Else every number behind this says nothing.
        __block _Atomic int seen = 0;
        id<MTLCommandQueue> first = [gpu newCommandQueue];
        for (int i = 0; i < 30; i++) @autoreleasepool {
            id<CAMetalDrawable> x = [layer nextDrawable];
            if (!x) continue;
            id<MTLCommandBuffer> c = [first commandBuffer];
            MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
            const double g = grey();
            pass.colorAttachments[0].texture = x.texture; pass.colorAttachments[0].loadAction = MTLLoadActionClear; pass.colorAttachments[0].clearColor = MTLClearColorMake(g, g, g, 1); pass.colorAttachments[0].storeAction = MTLStoreActionStore;
            [[c renderCommandEncoderWithDescriptor:pass] endEncoding];
            [x addPresentedHandler:^(id<MTLDrawable> y) { if (y.presentedTime > 0) atomic_fetch_add(&seen, 1); }];
            [c presentDrawable:x]; [c commit];
        }
        usleep(100000);
        if (atomic_load(&seen) < 10) { printf("window-reuse: macOS shows none of it (%d of 30): nothing is measured\n", atomic_load(&seen)); fflush(stdout); _exit(3); }
        printf("window-reuse: %lux%lu, dim grey, the window's memory %s\n -- alone on the screen, as fast as it goes (a title's video without a limit):\n", (unsigned long)W, (unsigned long)H, layer.framebufferOnly ? "compressed" : "plain");
        for (int k = DIRECT; k <= DIRECT_HELD; k++) way(k, 0, seconds);
        puts(" -- alone, 80 a second at times of their own:");
        for (int k = LATE_HELD; k <= DIRECT_HELD; k++) way(k, 80, seconds);
        // Changes of the way: a small window of the same grey that comes and goes on top makes macOS put the picture together with it, and then not.
        dispatch_sync(dispatch_get_main_queue(), ^{
            NSWindow *top = [[NSWindow alloc] initWithContentRect:NSMakeRect(40, 40, 24, 24) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
            top.level = NSScreenSaverWindowLevel + 1; top.backgroundColor = dim; top.releasedWhenClosed = NO; top.hasShadow = NO;
            __block int up = 0;
            [NSTimer scheduledTimerWithTimeInterval:.4 repeats:YES block:^(NSTimer *x) { (void)x; if (up ^= 1) [top orderFrontRegardless]; else [top orderOut:nil]; }];
        });
        puts(" -- something comes and goes on top, as fast as it goes:");
        for (int k = DIRECT; k <= DIRECT_HELD; k++) way(k, 0, seconds);
        puts(" -- the same, 80 a second at times of their own:");
        for (int k = LATE; k < WAYS; k++) way(k, 80, seconds);
        _exit(0);
    });
    [app run];
}
int main(int argc, char **argv)
{
    @autoreleasepool {
        setenv("WINMAC_WINDOW_HOLD", "1", 1);
        numbers();
        if (argc > 1) screen(argc > 2 ? atof(argv[2]) : 2);
        return 0;
    }
}
OBJC
/usr/bin/clang -O1 -fobjc-arc -Wall -Wno-unused-function -Wno-unguarded-availability-new -Wno-deprecated-declarations -Werror -I"$REPO/tools/metal/bridge" "$TMP/test.m" -framework AppKit -framework Metal -framework QuartzCore -framework Foundation -framework CoreGraphics -o "$TMP/test"
[ -z "${KEEP_PROGRAM:-}" ] || cp "$TMP/test" "$KEEP_PROGRAM"
"$TMP/test" "$@"
