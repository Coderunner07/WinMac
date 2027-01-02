// SPDX-License-Identifier: GPL-3.0-or-later
// How a picture made by AMD Redstone gets from the title's queue to the window, without a queue of the GPU ever standing in a wait.
//
// Three queues have to do with it: the title's (Metal 4), one of Metal 3 for the network (redstone.h encodes into nothing else), and the
// one the window's pictures are drawn on (Metal 4). A queue that stands on the GPU in an open wait for another one can hold up the report
// of its last command buffer, and with it the other queue, for seconds (queue-gate.h). So nothing is handed over here before what it waits
// for has happened. One line on the processor looks after that, a picture at a time:
//
//   the title's picture is done -> the network's order goes to its queue -> it is done -> the made picture goes to the window, then the title's
//
// The waits for the shared events are encoded all the same, for what they make visible; they are over by then.
//
// The title's own picture never waits for longer than `most` behind its own work. A made one that is not there by then is left out, and so
// is one whose order was lost or never handed over. The network goes on from the picture before, so when an order never ran, those encoded
// behind it up to the next fresh start (`chain`) are not handed over either.
//
// What the network reads and writes is in places of our own (rl_place, rl_out). Whoever has an order or a picture under way that needs one
// keeps a WinMacRedHold; with the last of them the place is free again. So the title's queue never has to wait before it writes to one.
//
// tools/macos/tests/redstone-handover.sh runs all this with a network of its own.
#pragma once
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>

#ifndef RL_WELL                     // the test plays orders that are lost
#define RL_WELL(done) ((done).status == MTLCommandBufferStatusCompleted)
#endif

enum { RL_PLACES = 8, RL_OUTS = 3 };        // a place is only made when it is needed: usually three or four. The rest is for orders that take far too long
static _Atomic int rl_place_holds[RL_PLACES], rl_out_holds[RL_OUTS];

@interface WinMacRedHold : NSObject { @public int place[2], out; }
+ (instancetype)now:(int)now before:(int)before out:(int)out;
@end
@implementation WinMacRedHold
+ (instancetype)now:(int)now before:(int)before out:(int)out
{
    WinMacRedHold *h = [self new];
    h->place[0] = now;
    h->place[1] = before;
    h->out = out;
    if (now >= 0) atomic_fetch_add(&rl_place_holds[now], 1);
    if (before >= 0) atomic_fetch_add(&rl_place_holds[before], 1);
    if (out >= 0) atomic_fetch_add(&rl_out_holds[out], 1);
    return h;
}
- (void)dealloc
{
    for (int i = 0; i < 2; i++) if (place[i] >= 0) atomic_fetch_sub(&rl_place_holds[place[i]], 1);
    if (out >= 0) atomic_fetch_sub(&rl_out_holds[out], 1);
}
@end

// A place nobody has, and neither of these two; -1: all are taken. The lowest first, so the others are only made when they are needed.
static int rl_place_free(int but, int nor)
{
    for (int i = 0; i < RL_PLACES; i++) if (i != but && i != nor && !atomic_load(&rl_place_holds[i])) return i;
    return -1;
}
static int rl_out_free(void)
{
    for (int i = 0; i < RL_OUTS; i++) if (!atomic_load(&rl_out_holds[i])) return i;
    return -1;
}

static double rl_now(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9; }

enum { RL_SHOWN, RL_BEGINS, RL_LATE, RL_LOST, RL_NEVER };   // what became of a picture's order: shown, begins a history, too late, lost by the GPU, never handed over
@interface WinMacRedJob : NSObject { @public
    id<MTLSharedEvent> after;       // the title's picture is done when this
    uint64_t value;                 // has reached that
    double limit;                   // s it is waited for at the most; behind that the title's own is shown all the same
    double most;                    // s the title's own waits for the made one behind its own work, at the most
    double due;                     // but until then in any case: it is not to show sooner anyway. 0: nobody planned that
    id<MTLCommandBuffer> act;       // the network's order, committed here; nil: there is none
    BOOL makes;                     // it makes a picture. Else it begins a history, and nobody waits for it
    unsigned chain;                 // goes up with every fresh start of the network's history
    BOOL (^good)(void);             // asked right before the order is handed over: whether the title's picture was really drawn
    void (^sends)(void);            // told right before the hand-over, may be nil
    void (^made)(void);             // the made picture to the window
    void (^left)(void);             // or it is left out: what it holds is let go of
    void (^real)(BOOL behind);      // the title's own to the window; behind: a made one went ahead of it
    void (^told)(int how, double took);  // once, when all of that is over. took: s from the hand-over of the order to its end, 0: not known
    _Atomic int over;               // the order: 1 done, -1 lost
    dispatch_semaphore_t came;
}
@end
@implementation WinMacRedJob
@end

static __strong WinMacRedJob *rl_last;      // the last one whose order was handed over. The line's, like the next one, and that of fg-redstone-neural.h while that has the turn
static _Atomic unsigned rl_broken;          // pictures of this chain and those before it go on from an order that never ran: the network has to start afresh
static _Atomic int rl_under_way;            // pictures in the line

static int rl_wait(WinMacRedJob *a, double until)
{
    int over;
    while (!(over = atomic_load(&a->over))) {
        const double left = until - rl_now();
        if (left <= 0) return 0;
        dispatch_semaphore_wait(a->came, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(left * 1e9)));
    }
    return over;
}
static void rl_breaks(unsigned chain)
{
    if (chain > atomic_load(&rl_broken)) atomic_store(&rl_broken, chain);     // whoever has the turn alone
}
static void rl_goes(WinMacRedJob *a, id<MTLCommandBuffer> act)
{
    a->came = dispatch_semaphore_create(0);
    [act addCompletedHandler:^(id<MTLCommandBuffer> done) {
        atomic_store(&a->over, RL_WELL(done) ? 1 : -1);
        dispatch_semaphore_signal(a->came);
    }];
    [act commit];
}
// One picture, from beginning to end. The line's thread alone.
static void rl_run(WinMacRedJob *a)
{
    const BOOL there = [a->after waitUntilSignaledValue:a->value timeoutMS:(uint64_t)(a->limit * 1e3)];
    const double begun = rl_now(), until = fmax(begun + a->most, fmin(a->due, begun + 0.1));
    int how = RL_NEVER;
    double took = 0;
    // The network works in one set of buffers: the order before has to be over. It is, unless that one was late.
    if (a->act && there && a->good()) {
        const int before = rl_last ? rl_wait(rl_last, until) : 1;
        if (before < 0) rl_breaks(rl_last->chain);
        if (before && a->chain > atomic_load(&rl_broken)) {
            rl_last = a;
            const double from = rl_now();
            if (a->sends) a->sends();
            rl_goes(a, a->act);
            how = RL_BEGINS;
            if (a->makes) {
                const int over = rl_wait(a, until);
                how = over > 0 ? RL_SHOWN : over < 0 ? RL_LOST : RL_LATE;
                if (over) took = rl_now() - from;
            }
        }
    }
    // One that is late runs on, and the history with it. One that was lost, or never went, breaks it.
    if (a->act && (how == RL_NEVER || how == RL_LOST)) rl_breaks(a->chain);
    a->act = nil;
    if (how == RL_SHOWN) a->made(); else if (a->left) a->left();
    a->real(how == RL_SHOWN);
    if (a->told) a->told(how, took);
    a->after = nil; a->good = nil; a->sends = nil; a->made = a->left = nil; a->real = nil; a->told = nil;      // what they hold goes now, not with rl_last
}
// `line`: serial, and all that goes to the window's queue meanwhile goes through it as well.
static void rl_send(dispatch_queue_t line, WinMacRedJob *a)
{
    atomic_fetch_add(&rl_under_way, 1);
    dispatch_async(line, ^{
        @autoreleasepool { rl_run(a); }
        atomic_fetch_sub(&rl_under_way, 1);
    });
}
// Waits until the line has nothing of ours any more. 0: it has after `limit` seconds.
static int rl_drain(double limit)
{
    const double until = rl_now() + limit;
    while (atomic_load(&rl_under_way)) {
        if (rl_now() > until) return 0;
        usleep(200);
    }
    return 1;
}
