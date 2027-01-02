#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# The window is asked late (tools/metal/bridge/fg-late.h), without a GPU or a window: both are played. The window has three pictures, shows one
# at each step of a screen of 120 Hz and gives one back when the next is shown. What has to hold: pictures show in the order in which they were
# named, each once; a made one whose time is up is left out and holds up nobody; whoever wants to hear of a picture hears exactly once; an order
# that never comes back, and a window that gives nothing, hold up the title for a bounded time; every texture comes free again. Then the plan's
# bookkeeping (fg-redstone-plan.h) over two thousand pairs, with one and with up to three made pictures. Processor only, some 25 s.
set -eu
REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/winmac-redstone-late.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/test.m" <<'OBJC'
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <pthread.h>
#include <stdatomic.h>
#include <math.h>
#include <unistd.h>
typedef uint64_t u64;
#define CHECK(x, ...) do { if (!(x)) { printf("redstone-late: not so (line %d, %s) ", __LINE__, #x); printf("" __VA_ARGS__); printf("\n"); fflush(NULL); _exit(1); } } while (0)
static u64 now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static void al_sleep(double s) { usleep((useconds_t)(s * 1e6)); }
static _Atomic u64 *error_word, *gpu_word;
static void note_present_error(NSError *e) { (void)e; }
static _Atomic int resident;
static void make_resident(id t) { (void)t; atomic_fetch_add(&resident, 1); }
static void unresident(id t) { (void)t; atomic_fetch_sub(&resident, 1); }
// What anti-lag and the window's own thread have for the plan: nothing here.
static struct { void (*on_main_thread)(dispatch_block_t); } *macdrv;
static void *metal_view;

@interface Texture : NSObject @property NSUInteger width, height; @property MTLPixelFormat pixelFormat; @property int number; @end
@implementation Texture
- (IOSurfaceRef)iosurface { return NULL; }
@end
@interface Encoder : NSObject { @public Texture *from; } @end
@implementation Encoder
- (void)setRenderPipelineState:(id)p { (void)p; }
- (void)setFragmentTexture:(id)t atIndex:(NSUInteger)i { (void)i; from = t; }
- (void)drawPrimitives:(MTLPrimitiveType)t vertexStart:(NSUInteger)s vertexCount:(NSUInteger)c { (void)t; (void)s; (void)c; }
- (void)endEncoding { }
@end
@interface Order : NSObject { @public NSMutableArray *told; Encoder *e; Texture *to; } @end
@implementation Order
- (id)renderCommandEncoderWithDescriptor:(MTLRenderPassDescriptor *)d { to = (id)d.colorAttachments[0].texture; return e = [Encoder new]; }
- (void)addCompletedHandler:(id)h { if (!told) told = [NSMutableArray new]; [told addObject:[h copy]]; }
- (void)commit
{
    to.number = e->from.number;                 // the copy
    NSArray *all = told;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200000), dispatch_get_global_queue(0, 0), ^{ for (void (^h)(id) in all) h(self); });
}
- (void)waitUntilScheduled { }
- (MTLCommandBufferStatus)status { return MTLCommandBufferStatusCompleted; }
- (double)kernelStartTime { return 0; }
- (double)GPUStartTime { return 0; }
- (double)GPUEndTime { return 0; }
- (NSError *)error { return nil; }
@end
@interface Queue : NSObject @property NSString *label; @end
@implementation Queue - (id)commandBuffer { return [Order new]; } @end
@interface Library : NSObject @end
@implementation Library - (id)newFunctionWithName:(NSString *)n { (void)n; return nil; } @end
@interface Device : NSObject @end
@implementation Device
- (id)newCommandQueueWithMaxCommandBufferCount:(NSUInteger)n { (void)n; return [Queue new]; }
- (id)newLibraryWithSource:(NSString *)s options:(id)o error:(NSError **)e { (void)s; (void)o; (void)e; return [Library new]; }
- (id)newRenderPipelineStateWithDescriptor:(id)d error:(NSError **)e { (void)d; (void)e; return [NSObject new]; }
- (id)newTextureWithDescriptor:(MTLTextureDescriptor *)d { Texture *t = [Texture new]; t.width = d.width; t.height = d.height; t.pixelFormat = d.pixelFormat; return t; }
@end
// The window: a drawable is asked to show at a time; one shows at each step, in their order.
static NSMutableArray *line_;                   // presented and not shown yet
static int out_;                                // given and not back. Under wlock
static pthread_mutex_t wlock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t wnews = PTHREAD_COND_INITIALIZER;
static int shown_n, shown_[20000]; static double shown_at[20000];
static _Atomic int gives_nothing;
@interface Drawable : NSObject { @public Texture *t; NSMutableArray *told; double at, after, time; } @end
@implementation Drawable
- (id)texture { return t; }
- (void)addPresentedHandler:(id)h { if (!told) told = [NSMutableArray new]; [told addObject:[h copy]]; }
- (double)presentedTime { return time; }
- (void)goes { pthread_mutex_lock(&wlock); [line_ addObject:self]; pthread_mutex_unlock(&wlock); }
- (void)present { [self goes]; }
- (void)presentAtTime:(double)w { at = w; [self goes]; }
- (void)presentAfterMinimumDuration:(double)w { after = w; [self goes]; }
- (void)dealloc { pthread_mutex_lock(&wlock); out_--; pthread_cond_broadcast(&wnews); pthread_mutex_unlock(&wlock); }
@end
@interface Layer : NSObject @property CGSize drawableSize; @property MTLPixelFormat pixelFormat; @end
@implementation Layer
- (id)nextDrawable
{
    pthread_mutex_lock(&wlock);
    const double until = now_ns() * 1e-9 + 1;
    while ((out_ >= 3 || atomic_load(&gives_nothing)) && now_ns() * 1e-9 < until) pthread_cond_timedwait_relative_np(&wnews, &wlock, &(struct timespec){ .tv_nsec = 2000000 });
    const int none = out_ >= 3 || atomic_load(&gives_nothing);
    if (!none) out_++;
    pthread_mutex_unlock(&wlock);
    if (none) return nil;
    Drawable *d = [Drawable new];
    d->t = [Texture new];
    d->t.pixelFormat = self.pixelFormat;
    return d;
}
@end
static void *screen(void *none)
{
    (void)none;
    Drawable *on = nil;
    const double step = 1 / 120.0;
    for (double next = now_ns() * 1e-9 + step;; next += step) @autoreleasepool {
        const double now = now_ns() * 1e-9;
        if (next > now) usleep((useconds_t)((next - now) * 1e6)); else next = now;
        pthread_mutex_lock(&wlock);
        Drawable *d = line_.firstObject;
        if (d && (d->at > next || (on && next < on->time + d->after - 1e-4))) d = nil;
        if (d) { [line_ removeObjectAtIndex:0]; d->time = next; shown_at[shown_n] = next; shown_[shown_n++] = d->t.number; CHECK(shown_n < 20000); }
        pthread_mutex_unlock(&wlock);
        if (!d) continue;
        on = d;
        for (void (^h)(id) in d->told) h(d);
        d->told = nil;
    }
    return NULL;
}
static id device;
static Layer *layer;
#include "anti-lag.h"
#include "gpu-gaps.h"
enum { AL_RING = 8 };
static os_unfair_lock al_lock = OS_UNFAIR_LOCK_INIT;
static ALState al_state;
static struct al_picture { ALFrame f; } al_ring[AL_RING];
static double al_clock;
static int al_mode(void) { return 0; }
static int al_side(double now, int *s) { (void)now; *s = 1; return 0; }
static struct al_picture *al_of(unsigned nr) { return &al_ring[nr % AL_RING]; }
#include "fg-redstone-plan.h"

static _Atomic int heard;
static double until_ = 1e12; static int own_ = 1;
static id<CAMetalDrawable> takes(int number, int row)
{
    id<CAMetalDrawable> d = fl_next(row, until_, own_);
    if (d) { ((Texture *)(id)d.texture).number = number; [d addPresentedHandler:^(id<MTLDrawable> x) { (void)x; atomic_fetch_add(&heard, 1); }]; }
    return d;
}
// The GPU played here is on time: dispatch_after may come a tenth and more too late.
static void after(double s, dispatch_block_t what)
{
    dispatch_source_t const clock = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
    dispatch_source_set_timer(clock, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(s * 1e9)), DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(clock, ^{ what(); dispatch_source_cancel(clock); });
    dispatch_resume(clock);
}
static void drawn(id<CAMetalDrawable> d, double s) { after(s, ^{ fl_is_drawn(d, 1); }); }
static void settles(void) { for (int i = 0; i < 3000 && (fl_open || line_.count); i++) usleep(1000); usleep(30000); }

int main(void)
{
    @autoreleasepool {
        device = [Device new];
        layer = [Layer new];
        layer.drawableSize = CGSizeMake(64, 64);
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        line_ = [NSMutableArray new];
        pthread_t th;
        pthread_create(&th, NULL, screen, NULL);

        // Pairs of a title of 40 a second: the made one at once, the real one half a picture later. The real one is drawn first.
        const int pairs = 200;
        for (int i = 0; i < pairs; i++) @autoreleasepool {
            fl_lets(0, fl_until(fl_clock()));
            CHECK(fl_first() && !fl_first());
            id<CAMetalDrawable> a = takes(2 * i + 1, 2), b = takes(2 * i + 2, 2);
            CHECK(a && b, "pair %d", i);
            const double now = fl_clock();
            fl_begun(now);
            drawn(b, 0.002);
            drawn(a, 0.008);
            [a presentAtTime:now + 0.012];
            [b presentAtTime:now + 0.0245];
            usleep(20000);
        }
        settles();
        CHECK(shown_n == 2 * pairs && atomic_load(&heard) == 2 * pairs, "%d shown, %d heard", shown_n, heard);
        for (int i = 0; i < shown_n; i++) CHECK(shown_[i] == i + 1, "picture %d is number %d", i, shown_[i]);

        // Made ones that are not there by their time: left out, and the real ones show all the same.
        int from = shown_n;
        atomic_store(&heard, 0);
        for (int i = 0; i < 40; i++) @autoreleasepool {
            id<CAMetalDrawable> a = takes(1000 + i, 2), b = takes(2000 + i, 2);
            CHECK(a && b);
            const double now = fl_clock();
            ((WinMacLate *)(id)a)->last = now + 0.006;
            drawn(a, i % 2 ? 0.015 : 0.002);
            drawn(b, 0.002);
            [a presentAtTime:now + 0.006];
            [b presentAtTime:now + 0.018];
            usleep(30000);
        }
        settles();
        int made = 0, real = 0;
        for (int i = from; i < shown_n; i++) { if (shown_[i] >= 2000) { CHECK(shown_[i] == 2000 + real); real++; } else { CHECK(shown_[i] == 1000 + real && real % 2 == 0, "%d", shown_[i]); made++; } }
        CHECK(real == 40 && made >= 15 && made <= 20 && atomic_load(&heard) == 80, "%d real, %d made, %d heard", real, made, heard);

        // One that is never shown to the line, one whose order never comes back: the next ones come after a second, in their order.
        from = shown_n;
        atomic_store(&heard, 0);
        double began = fl_clock();
        @autoreleasepool {
            id<CAMetalDrawable> never = takes(1, 2), lost = takes(2, 2), after = takes(3, 2);
            CHECK(never && lost && after);
            fl_is_drawn(after, 1);
            [lost present];
            [after present];
            never = nil;
        }
        settles();
        CHECK(shown_n == from + 1 && shown_[from] == 3 && atomic_load(&heard) == 3 && shown_at[from] - began < 1.5, "%d shown, %d heard, after %.2f s", shown_n - from, heard, shown_at[from] - began);

        // The first order of a pair never comes back: the title goes on after about a picture, and is not held for it again.
        fl_lets(0, fl_until(fl_clock())); fl_first();
        began = fl_clock();
        fl_lets(0, fl_until(began));
        CHECK(fl_clock() - began > 0.008 && fl_clock() - began < 0.06, "%.3f", fl_clock() - began);
        fl_first(); fl_begun(fl_clock());
        began = fl_clock();
        fl_lets(0, fl_until(began));
        CHECK(fl_clock() - began < 0.06, "%.3f", fl_clock() - began);

        // A window that is covered gives nothing: the title gets no texture after a second at the most, and all comes back when it does.
        from = shown_n;
        atomic_store(&gives_nothing, 1);
        int none = 0;
        until_ = 0;                                 // nobody has time
        for (int i = 0; i < FL_MOST + 2; i++) @autoreleasepool {
            began = fl_clock();
            id<CAMetalDrawable> d = takes(i, 2);
            CHECK(fl_clock() - began < 1.5, "the title stood for %.2f s", fl_clock() - began);
            if (!d) { none++; continue; }
            fl_is_drawn(d, 1);
            [d present];
        }
        atomic_store(&gives_nothing, 0);
        settles();
        CHECK(fl_open == 0 && fl_taken == 0, "%d open, %d taken", fl_open, fl_taken);
        fl_drain();
        CHECK(atomic_load(&resident) == 0, "%d textures are still in the list of memory", resident);

        // The GPU draws nothing for 84 ms, then one after the other: a title of 30 a second goes on. No present holds it for longer than its limit, all its own pictures show, and made ones give way.
        // Then a title that keeps the GPU busy for 40 ms of each 43: it is held as by the window, and not one made picture is given up for that.
        for (int busy = 0; busy < 2; busy++) {
            from = shown_n;
            __block double chip = fl_clock() + (busy ? 0 : .084);
            double most = 0, next = 0;          // next: the longest but one. macOS may take the core away in the middle of one of them
            int gave_up = 0;
            const int all = busy ? 60 : 12;
            for (int i = 0; i < all; i++) @autoreleasepool {
                const double called = fl_clock(), until = fl_until(called);
                fl_lets(0, until);
                until_ = until; own_ = 0;
                id<CAMetalDrawable> a = takes(3000 + i, 2);
                own_ = 1;
                id<CAMetalDrawable> b = takes(4000 + i, 2);
                CHECK(b, "the title's own picture %d got nothing to draw to", i);
                const double stood = fl_clock() - called;
                if (stood > most) { next = most; most = stood; } else next = fmax(next, stood);
                gave_up += !a;
                const int first = fl_first();
                chip = fmax(chip, fl_clock()) + (busy ? .040 : .002);
                const double done = chip;
                after(done - fl_clock(), ^{ if (first) fl_begun(done); fl_is_drawn(b, 1); });
                if (a) { drawn(a, done + .008 - fl_clock()); [a present]; }
                [b presentAfterMinimumDuration:busy ? .018 : .012];
                usleep(busy ? 3000 : 30000);
            }
            until_ = 1e12;
            settles();
            int own = 0;
            for (int i = from; i < shown_n; i++) if (shown_[i] >= 4000) { CHECK(shown_[i] == 4000 + own, "%d", shown_[i]); own++; }
            printf("redstone-late: %s: the title stood %.0f ms at most, %d of %d made pictures given up\n", busy ? "the GPU busy for 40 ms a picture" : "the GPU draws nothing for 84 ms", most * 1e3, gave_up, all);
            CHECK(own == all && next < FL_HOLD + .006 && most < FL_HOLD + .020, "%d of %d, %.3f", own, all, most);
            if (busy) CHECK(!gave_up);
        }

        // WINMAC_FG_AT_ONCE: pairs of a title of 25 a second that are done up to 6 ms ahead of or behind what the plan was told. Shown as soon as they are done the real ones are on the screen sooner, and all show, each once
        // and in their order, with the made one between two real ones. One in 25 is not done for so long that the made one is left out.
        double waits[2] = { 0 }, uneven[2] = { 0 };
        for (int once = 0; once < 2 && fg_pictures() < 3; once++) {
            atomic_store(&rp_least_ns, 8333333); atomic_store(&rp_step_ns, 8333333);
            os_unfair_lock_lock(&rp_lock);
            rp_plan = (FGPlan){ .nr = 0 };
            rp_named = 0;
            os_unfair_lock_unlock(&rp_lock);
            settles();
            from = shown_n;
            atomic_store(&heard, 0);
            static double done_[200];
            const int all = 150;
            int gone = 0, bare = 0;
            for (int i = 0; i < all; i++) @autoreleasepool {
                const double called = fl_clock();
                CHECK(rp_two((u64)(called * 1e9), &bare) == 1);
                fl_lets(0, fl_until(called)); fl_first(); fl_begun(fl_clock());
                id<CAMetalDrawable> a = takes(5000 + i, 2), b = takes(7000 + i, 2);
                CHECK(a && b);
                const double tells = called + .024, off = (double[]){ 0, .003, -.004, .006, -.002, .001, -.006, .002 }[i * 5 % 8];
                const int late = i % 25 == 24;
                const struct rp_elsewhere by = { .010, tells + .003, .014, .040, 0 };
                FGPair pair = { .many = 1 };
                const int planned = rp_pair(&pair, (u64)i, (u64)(called * 1e9), 100000, 0, !i, &by);
                pair.given = fl_clock();
                rp_end ends = rp_follow(@[a], b, &pair, once, NULL);
                const double done = done_[i] = tells + off, last = pair.real - pair.shift - rp_plan.least - rp_plan.way;
                drawn(b, .012);
                after((late ? last : done) - fl_clock(), ^{
                    if (late) [(WinMacLate *)(id)a leftOut];
                    else { fl_is_drawn(a, 1); [a presentAtTime:planned ? plan_ask(&pair, pair.made) : 0]; }
                    [b presentAtTime:planned ? plan_ask(&pair, pair.real) : done + .018];
                    ends(done - .010, late ? 0 : done);
                });
                gone += late;
                usleep((useconds_t)(fmax(0, called + .040 - fl_clock()) * 1e6));
            }
            settles();
            CHECK(shown_n - from == 2 * all - gone && atomic_load(&heard) == 2 * all, "%d of %d shown, %d heard", shown_n - from, 2 * all - gone, heard);
            int nr = 0, n = 0;
            double before = 0, made_at = 0;
            for (int i = from; i < shown_n; i++) {
                if (shown_[i] < 7000) { CHECK(shown_[i] == 5000 + nr, "%d is ahead of %d", shown_[i], nr); made_at = shown_at[i]; continue; }
                CHECK(shown_[i] == 7000 + nr, "%d in place of %d", shown_[i], nr);
                if (nr > 40 && made_at > 0 && nr % 25 < 24 && nr % 25) { waits[once] += shown_at[i] - done_[nr]; uneven[once] += fabs(shown_at[i] - 2 * made_at + before); n++; }
                before = shown_at[i];
                made_at = 0;
                nr++;
            }
            waits[once] /= n; uneven[once] /= n;
        }
        if (fg_pictures() < 3) {
            printf("redstone-late: from done to the real one on the screen %.1f ms, with WINMAC_FG_AT_ONCE %.1f; the two gaps differ by %.1f and %.1f ms\n", waits[0] * 1e3, waits[1] * 1e3, uneven[0] * 1e3, uneven[1] * 1e3);
            CHECK(waits[1] < waits[0] - .002 && uneven[1] < uneven[0] + .002);
        }
        os_unfair_lock_lock(&rp_lock);
        rp_plan = (FGPlan){ .nr = 0 };
        os_unfair_lock_unlock(&rp_lock);

        // The plan's bookkeeping: rows of up to three, some left out. Each pair is told once, and the plan learns the screen.
        atomic_store(&rp_least_ns, 8333333); atomic_store(&rp_step_ns, 4166667);
        rp_between = 1;
        double chip = 1000, shows = 1000;
        int rows = 0, several = 0;
        for (int i = 0; i < 2000; i++) @autoreleasepool {
            const double called = 1000 + i / 30.0;
            int bare = 0;
            const int two = rp_two((u64)(called * 1e9), &bare);
            FGPair pair = { .many = two > 1 || (two == 1 && fg_pictures() > 2) ? two : 0 };
            const int planned = rp_pair(&pair, (u64)i, (u64)(called * 1e9), 500000, !two, !i, NULL), n = planned && pair.row ? pair.n : two > 0;
            rows += planned && pair.row; several += planned && pair.row && pair.n > 1;
            pair.given = called + .001;
            NSMutableArray *onto = [NSMutableArray new];
            for (int k = 0; k <= n; k++) { Drawable *d = [Drawable new]; pthread_mutex_lock(&wlock); out_++; pthread_mutex_unlock(&wlock); [onto addObject:d]; }
            Drawable *own = onto.lastObject;
            [onto removeLastObject];
            void (^soon)(double) = nil;
            rp_end ends = rp_follow(onto, own, &pair, 0, &soon);
            CHECK(!soon);
            const double done = fmax(chip, called + .010) + .004;
            chip = done;
            ends(done - .014, done);
            for (int k = 0; k <= n; k++) {
                Drawable *d = k < n ? onto[(NSUInteger)k] : own;
                const double ask = !planned ? 0 : plan_ask(&pair, k == n ? pair.real : pair.row ? pair.at[k] : pair.made);
                shows = d->time = ceil(fmax(fmax(done + .0038, ask), shows + .0083) * 240 - 1e-6) / 240;
                for (void (^h)(id) in d->told) h(d);
            }
        }
        CHECK(rp_plan.nr == 2000 && fabs(rp_plan.took - 1 / 30.0) < .001, "%u pairs, %.4f", rp_plan.nr, rp_plan.took);
        if (fg_pictures() > 2) CHECK(several > 1500, "%d rows, %d of several", rows, several);
        else CHECK(!several);
        printf("redstone-late: PASS (%d of 14 pictures got no texture while the window gave none; %d of 2000 pairs had several made ones)\n", none, several);
        fflush(NULL);
        _exit(0);
    }
}
OBJC
/usr/bin/clang -arch arm64 -mmacosx-version-min=15.0 -O1 -g -fobjc-arc -Wall -Wno-unused-function -Wno-objc-method-access -Wno-incompatible-pointer-types -iquote "$REPO/tools/metal/bridge" \
    -x objective-c "$TMP/test.m" -framework AppKit -framework Metal -framework QuartzCore -o "$TMP/test"
"$TMP/test" 2> "$TMP/log" || { cat "$TMP/log"; exit 1; }
WINMAC_FG_PICTURES=4 "$TMP/test" 2> "$TMP/log" || { cat "$TMP/log"; exit 1; }
