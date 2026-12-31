// SPDX-License-Identifier: GPL-3.0-or-later
// WINMAC_HIDE_FAILED_PICTURES=1 (off unless set): a picture whose drawing the GPU gave up is not shown. A present that draws straight to one of the window's pictures names it to the screen right behind its order,
// before anybody can know what becomes of that. If the order fails, what is on the screen is what the window's picture happened to hold: parts of an old one, or lines in any colour.
//
// To know it costs waiting for the order to be over, and that is not paid for where nothing ever fails. So nothing is held until the first one has failed, and that one is shown: there is no way to have it back. Such
// faults do not come alone, though, and mostly not one right behind the other: the queue is replaced in between and draws well again for seconds. So from the first one on, and until FP_WATCHED seconds have gone by
// without another, each picture is named to the screen when its order is over, by a line of its own that keeps them in their order, and one that failed is let go. The one before stays on the screen for that long.
// (A present by way of textures of our own, fg-late.h and fg-triple.h, has known it all along.)
#pragma once
#include <dispatch/dispatch.h>
#include <stdatomic.h>

#ifndef FP_WATCHED
#define FP_WATCHED 120.0                            // s
#endif
#define FP_WAITS 1.0                                // s for an order at the most: a queue that was given up may tell nobody
#ifndef FP_ERROR
#define FP_ERROR(told) ((told).error)               // of an order that drew to the window. The test has some of its own
#endif

@interface WinMacDrawn : NSObject { @public dispatch_semaphore_t over; _Atomic int well; } @end
@implementation WinMacDrawn
- (instancetype)init { if ((self = [super init])) over = dispatch_semaphore_create(0); return self; }
@end
static _Atomic u64 fp_until;                        // ns: watched until then, 0: not at all
static _Atomic int fp_line_has;                     // so many wait for their orders, or for one ahead of them
static _Atomic int fp_let_go, fp_shown_bad;

static int fp_on(void)
{
    static int on = -1;
    if (on < 0) { const char *e = getenv("WINMAC_HIDE_FAILED_PICTURES"); on = e && !strcmp(e, "1"); }
    return on;
}
// Right ahead of the order's commit. nil: nobody watches, and this one goes as ever.
static WinMacDrawn *fp_watches(void)
{
    const u64 until = atomic_load_explicit(&fp_until, memory_order_relaxed);
    return until && now_ns() < until ? [WinMacDrawn new] : nil;
}
// The order is over, or lost. `d`: what fp_watches gave for it.
static void fp_drawn(WinMacDrawn *d, int well)
{
    if (!well && fp_on()) {
        const int first = !atomic_exchange(&fp_until, now_ns() + (u64)(FP_WATCHED * 1e9));
        if (!d) atomic_fetch_add(&fp_shown_bad, 1);
        if (first) fprintf(stderr, "winmac_metal: the drawing of a picture failed behind its present, so that one was shown as it was; for %.0f s behind each such failure the pictures wait until they are drawn (WINMAC_HIDE_FAILED_PICTURES)\n", FP_WATCHED);
    }
    if (!d) return;
    atomic_store(&d->well, well ? 1 : -1);
    dispatch_semaphore_signal(d->over);
}
// Right behind the commit: `shows` names the picture to the screen, now or when it is drawn. Or never, and then `drops` is called, if there is one, ahead of anything that comes behind it.
static void fp_shows(WinMacDrawn *d, void (^shows)(void), void (^drops)(void))
{
    // One that nobody watches waits for no order, but it may not overtake those that do.
    if (!d && !atomic_load(&fp_line_has)) { shows(); return; }
    static dispatch_queue_t line;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ line = dispatch_queue_create("winmac.drawn", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0)); });
    atomic_fetch_add(&fp_line_has, 1);
    dispatch_async(line, ^{
        @autoreleasepool {
            if (d) dispatch_semaphore_wait(d->over, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(FP_WAITS * 1e9)));
            if (!d || atomic_load(&d->well) > 0) shows();
            else {
                if (drops) drops();
                const int n = atomic_fetch_add(&fp_let_go, 1) + 1;
                if (n <= 16 || !(n & 63)) fprintf(stderr, "winmac_metal: a picture whose drawing failed is not shown (%d so far)\n", n);
            }
            atomic_fetch_sub(&fp_line_has, 1);
        }
    });
}
