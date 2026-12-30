// SPDX-License-Identifier: GPL-3.0-or-later
// AMD Redstone's pictures in between with both networks on the Neural Engine (WINMAC_REDSTONE_NEURAL=1). Included by fg-redstone.h ahead
// of rs_order. What is decided when, and what becomes of a picture that is late, is in redstone-turn.h; here are its hands.
//
// A picture has three acts on the GPU with a network behind each of the first two. All three are written down at the present. A thread of
// its own hands each over when what comes before it is done, and calculates the networks in between; nothing on the GPU waits for any of it,
// and an act that is not wanted any more is thrown away.
//
// The title's own picture waits for none of it. It has its time from the start (rn_times) and is shown then, whether the made one is there
// or not: a clock that asks nobody sees to that. Both go to the window through the present line, which stands still for this picture until
// the time of the title's own has come, so that nothing overtakes.
//
// One that was late too often in a row, or takes longer than the title has for a picture, leaves the next ones to the GPU for a while.
#pragma once
#include "redstone-turn.h"
#include "redstone-deadline.h"

static int rn_on(void)
{
    static int on = -1;
    if (on < 0) on = redstone_neural_asked();
    return on;
}
@interface WinMacRedAhead : NSObject { @public
    struct rt_job job;
    struct redstone_ahead *way;
    WinMacRedJob *first;                // the first act, handed over like the network's order of the GPU's own way
    id<MTLCommandBuffer> acts[2];       // the second act; the third, with the HUD on top
    WinMacRedHold *hold;
    void (^told)(int how, double took);
    dispatch_semaphore_t came, named;   // an act is over; the title's own picture may go
    dispatch_source_t clock;
    double made_at, real_at;            // when they are to show; 0: at once
    double from[3], to[3];              // of the acts, on the GPU
    _Atomic int back[3], shows, parts;  // back: 1 an act is over, -1 it was lost. parts: who still has to do with it
}
@end
@implementation WinMacRedAhead
@end
static struct rt rn_turn = RT_INIT;
static os_unfair_lock rn_lock = OS_UNFAIR_LOCK_INIT;
static __strong WinMacRedAhead *rn_next;    // for the thread, rn_lock held
static dispatch_semaphore_t rn_comes;
static struct rt_work rn_work = { .lock = OS_UNFAIR_LOCK_INIT };
static double rn_pace = 1 / 30.0;           // what the title takes for a picture of its own (s). The presenting thread's, like these two
static double rn_shows;                     // when the last picture is to show that had a time of its own; 0: none
static int rn_ever;                         // a picture went this way

// Every order of the title's that the GPU is done with: from when to when it was at it.
static void rn_works(double from, double to) { if (rs_choice.wanted && rn_on()) rt_works(&rn_work, from, to); }

// ---- The hands ----
static int rn_reached(void *who, int act, double until)
{
    WinMacRedAhead *const a = (__bridge WinMacRedAhead *)who;
    if (!act) {
        // The first act goes when the title's picture is done and the order before is over, as on the GPU's own way (rl_run).
        WinMacRedJob *const j = a->first;
        const double left = until - rl_now();
        if (![j->after waitUntilSignaledValue:j->value timeoutMS:left > 0 ? (u64)(left * 1e3) : 0]) return 0;
        if (!j->good()) return -1;
        const int before = rl_last ? rl_wait(rl_last, until) : 1;
        if (!before) return 0;
        if (before < 0) rl_breaks(rl_last->chain);
        if (j->chain <= atomic_load(&rl_broken)) return -1;
        rl_last = j;
        if (j->sends) j->sends();
        rl_goes(j, j->act);
        j->act = nil;
        return rl_wait(j, until);
    }
    for (int is; ; dispatch_semaphore_wait(a->came, DISPATCH_TIME_FOREVER)) if ((is = atomic_load(&a->back[act]))) return is;     // (macOS ends an order that hangs)
}
static int rn_calculates(void *who, int network, char *why, size_t room) { return redstone_network(((__bridge WinMacRedAhead *)who)->way, network, why, room); }
static void rn_part(WinMacRedAhead *a);
static void rn_gives(void *who, int act)
{
    WinMacRedAhead *const a = (__bridge WinMacRedAhead *)who;
    id<MTLCommandBuffer> const cb = a->acts[act - 1];
    atomic_fetch_add(&a->parts, 1);
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        const BOOL well = done.status == MTLCommandBufferStatusCompleted;
        a->from[act] = done.GPUStartTime;
        a->to[act] = done.GPUEndTime;
        rs_spent(done);
        atomic_store(&a->back[act], well ? 1 : -1);
        dispatch_semaphore_signal(a->came);
        rn_part(a);
    }];
    [cb commit];
}
// Both only say so: the line shows them.
static void rn_made(void *who, int shows) { if (shows) atomic_store(&((__bridge WinMacRedAhead *)who)->shows, 1); }
static void rn_real(void *who) { dispatch_semaphore_signal(((__bridge WinMacRedAhead *)who)->named); }
static const struct rt_hands rn_hands = { rl_now, rn_reached, rn_calculates, rn_gives, rn_made, rn_real };

// One who had to do with it is through. The last one tells how it went.
static void rn_part(WinMacRedAhead *a)
{
    if (atomic_fetch_sub(&a->parts, 1) > 1) return;
    double act[3];
    for (int i = 0; i < 3; i++) act[i] = a->to[i] > a->from[i] ? a->to[i] - a->from[i] : 0;
    char line[900];
    rt_told(&rn_turn, &a->job, a->from[0], act, rl_now(), line, sizeof line);
    rs_say(line);
}
static void *rn_thread(void *none)
{
    (void)none;
    pthread_setname_np("winmac-neural");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    if (!rs_deadline(3, 10)) fprintf(stderr, "winmac_metal: WINMAC_REDSTONE_NEURAL: macOS gives its thread no deadline, so more of the made pictures may be late\n");
    for (;;) {
        dispatch_semaphore_wait(rn_comes, DISPATCH_TIME_FOREVER);
        @autoreleasepool {
            os_unfair_lock_lock(&rn_lock);
            WinMacRedAhead *const a = rn_next;
            rn_next = nil;
            os_unfair_lock_unlock(&rn_lock);
            if (!a) continue;
            char line[700];
            rt_run(&rn_turn, &a->job, &rn_hands, (__bridge void *)a, line, sizeof line);
            rs_say(line);
            // An act before this picture's never went, or was lost: the network has nothing to go on from.
            if (a->job.unbegun) rl_breaks(a->first->chain);
            dispatch_source_cancel(a->clock);
            a->clock = nil;
            a->acts[0] = a->acts[1] = nil;
            redstone_let_go(a->way);
            a->way = NULL;
            const int is = atomic_load(&a->job.is);
            a->told(a->job.failed ? RL_LOST : is == RT_SHOWN ? RL_SHOWN : RL_LATE, a->job.ready > 0 && a->to[0] > 0 ? a->job.ready - a->from[0] : 0);
            a->told = nil;
            a->hold = nil;
            a->first->after = nil; a->first->good = nil; a->first->sends = nil;
            const BOOL never = a->first->act != nil;    // then nobody reports the first act
            a->first->act = nil;
            if (never) rn_part(a);
            rn_part(a);
        }
    }
    return NULL;
}

// ---- What the present asks ----
// Whether a picture can be made ahead of this one, before the window is asked for drawables, without submit_lock. While the last one is on
// its way it waits for that, but never longer than that may take: the window has nothing to draw to for it before either.
static int rn_free(void)
{
    if (!rn_on()) return 1;
    for (double until; (until = rt_until(&rn_turn)) > 0;) {
        const double left = until - rl_now();
        if (left <= 0) break;
        al_sleep(fmin(left, 0.0002));
    }
    char line[300];
    const int is = rt_free(&rn_turn, rl_now(), line, sizeof line);
    rs_say(line);
    return is;
}
// With every present, whoever makes a picture ahead of it, once the window gave its drawables.
static void rn_paced(u64 called, u64 held)
{
    static struct rt_pace own = { .takes = 1 / 30.0 };
    if (rn_on()) rn_pace = rt_paced(&rn_turn, &own, called * 1e-9, held * 1e-9, rt_worked(&rn_work));
}
// Whether this picture goes over the Neural Engine: it is there for this size, there is time for it, and it was not late too often.
static int rn_takes(void)
{
    if (!rn_on()) return 0;
    char line[400];
    line[0] = 0;
    const int takes = redstone_neural() && rt_takes(&rn_turn, rl_now(), rn_on() == 2 ? 0 : redstone_neural_takes(), rn_pace, line, sizeof line);
    rs_say(line);
    if (!takes) return 0;
    static int thread;
    if (!thread) {
        pthread_t th;
        rn_comes = dispatch_semaphore_create(0);
        thread = rn_comes && !pthread_create(&th, NULL, rn_thread, NULL) ? 1 : -1;
        if (thread > 0) pthread_detach(th);
        else fprintf(stderr, "winmac_metal: WINMAC_REDSTONE_NEURAL: off, its thread cannot be made\n");
    }
    return thread > 0;
}
// So this is when a picture is to show that wants to be shown at `at` (0: at once): not ahead of the one before it, then `gap` behind that.
// Until a picture went this way it is what it wants: the switch alone changes nothing.
static double rn_after(double at, double gap)
{
    if (!rn_on()) return at;
    const double now = rl_now();
    if (rn_ever && at < rn_shows + (at > 0 ? 0.002 : 0) && now < rn_shows) at = rn_shows + gap;
    return rn_shows = at;
}
// When both are to show. `gap`: the least between them. The made one at once, the title's own when it is surely there and a little later.
static void rn_times(WinMacRedAhead *a, u64 called, double gap)
{
    const double now = rl_now();
    rn_ever = 1;
    a->job.asked = called * 1e-9;
    a->job.given = now;
    a->made_at = rn_after(0, gap);
    a->real_at = fmax(rt_done(&rn_turn, a->job.asked, now, 0, fmax(0.004, rn_pace - 2 * gap)), a->made_at) + gap;
    a->job.last = a->real_at - 0.5 * gap;
    rn_shows = a->real_at;
}
// From here on it goes by itself. `made`, `left`, `real`: as those of a WinMacRedJob.
static void rn_send(dispatch_queue_t line, WinMacRedAhead *a, void (^made)(void), void (^left)(void), void (^real)(BOOL behind))
{
    WinMacRedJob *const first = a->first;
    id<MTLSharedEvent> const after = first->after;
    const uint64_t value = first->value;
    const double limit = first->limit;
    a->came = dispatch_semaphore_create(0);
    a->named = dispatch_semaphore_create(0);
    atomic_store(&a->parts, 2);                 // the first act, and the thread
    rt_begins(&rn_turn, &a->job);
    os_unfair_lock_lock(&rn_lock);
    rn_next = a;
    os_unfair_lock_unlock(&rn_lock);
    // A clock that nothing of this can hold up.
    dispatch_source_t const clock = a->clock = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, DISPATCH_TIMER_STRICT, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));
    dispatch_source_set_event_handler(clock, ^{ rt_time_is_up(&a->job, &rn_hands, (__bridge void *)a); });
    dispatch_source_set_timer(clock, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(fmax(0, a->job.last - rl_now()) * 1e9)), DISPATCH_TIME_FOREVER, 0);
    dispatch_resume(clock);
    dispatch_semaphore_signal(rn_comes);
    atomic_fetch_add(&rl_under_way, 1);
    dispatch_async(line, ^{
        @autoreleasepool {
            // With too much to do for the processor the clock may be late itself: then the line does it.
            const double left_ = a->job.last + 0.002 - rl_now();
            if (dispatch_semaphore_wait(a->named, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(fmax(0, left_) * 1e9)))) {
                rt_time_is_up(&a->job, &rn_hands, (__bridge void *)a);
                dispatch_semaphore_wait(a->named, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
            }
            const BOOL shows = atomic_load(&a->shows);
            if (shows) made(); else left();
            // Whatever became of the made one: no present stands on the GPU in a wait for the title's picture.
            [after waitUntilSignaledValue:value timeoutMS:(u64)(limit * 1e3)];
            real(shows);
        }
        atomic_fetch_sub(&rl_under_way, 1);
    });
}
