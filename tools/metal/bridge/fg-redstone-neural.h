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
    dispatch_semaphore_t front;         // the first act is over, or never will be: for a made picture that is done with it already
    rp_end ends;                        // tells the plan (fg-redstone-plan.h). nil: there is none
    dispatch_source_t clock;
    double made_at[PLAN_ROOM], real_at; // when they are to show; 0: at once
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
static double rn_front;                     // what the first act takes of late with a picture behind it that waits for no network (s). Under rp_lock
static BOOL rs_late;                        // this picture is drawn to textures of our own, and the window is asked when it is (fg-late.h). The presenting thread's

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
        rs_spent(done, act == 1 ? "Redstone, act 2" : "Redstone, act 3");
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
    if (act[0] > 0 && act[0] < 0.05) {
        os_unfair_lock_lock(&rp_lock);
        rn_front += rn_front > 0 ? 0.1 * (act[0] - rn_front) : act[0] + 0.001;      // the first time that was without a picture behind it
        os_unfair_lock_unlock(&rp_lock);
    }
    // Only one that was shown tells the plan when it was done: it takes that for the GPU's own timetable.
    if (a->ends) a->ends(a->from[0], atomic_load(&a->job.is) == RT_SHOWN ? a->job.at : 0);
    a->ends = nil;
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
            if (never) dispatch_semaphore_signal(a->front);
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
    rn_turn.late = rs_late;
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
// One of the title's without a made one ahead of it, as when the Neural Engine is still at the one before. Where the window holds nobody up those around it wait for theirs: at once it would show long before its time, and
// the next one long after it. So it goes a little sooner than a picture of the title's behind the one before, and nobody waits who has nothing ahead of him.
static double rn_alone(double gap)
{
    if (!rs_late || !rn_ever || rn_shows < rl_now()) return rn_after(0, gap);
    return rn_shows += 0.85 * rn_pace;
}
// The plan of a pair that goes this way. What it knows is until when a picture is done; and one that is later than that is still in time until the title's own is due.
// WINMAC_FG_EARLY=1: the first of several made pictures may be shown before the networks have worked on it, by the title's own motion alone. It shows sooner then. Off: where the camera turns by a car, that motion lies
// about what is on the road, and marks on it show twice and torn (seen in the game).
static int rn_early(void)
{
    static int on = -1;
    if (on < 0) { const char *e = getenv("WINMAC_FG_EARLY"); on = e && strcmp(e, "1") == 0; }
    return on;
}
static double rn_added;                         // what it added to when it expects the picture to be done (rt_adds). The presenting thread's
static int rn_plan(FGPair *pair, u64 frame, u64 called, u64 held, int fresh)
{
    os_unfair_lock_lock(&rp_lock);
    const int row = pair->many > 1;
    const double half = rn_pace / (row ? pair->many + 1 : 2), room = fmax(0, half - rp_plan.least) + (row ? 0.5 * PLAN_OWN : 0), first = row && rn_early() ? rn_front : 0;
    os_unfair_lock_unlock(&rp_lock);
    const double most = 0.9 * rn_pace;              // of the time behind the first act. The window holds nobody up, so it is only to be over before the next one
    rn_added = rt_adds(&rn_turn);
    const struct rp_elsewhere by = { rt_behind(&rn_turn, room, most) + rn_added, rt_done(&rn_turn, called * 1e-9, rl_now(), room, most) + rn_added, rt_front(&rn_turn), rn_pace, first };
    return rp_pair(pair, frame, called, held, 0, fresh, &by);
}
// From here on the pictures come to the window in another way: what is known of the times, and of late ones, is that of the one before.
static void rn_anew(void)
{
    os_unfair_lock_lock(&rn_turn.lock);
    rn_turn.fronts = rn_turn.behinds = rn_turn.seen = 0;
    rn_turn.looks = 0;
    rn_turn.row = 0;
    rn_turn.rests = rn_turn.again = 0;
    rn_turn.tight = 0;
    rn_turn.stay = rn_turn.stays = rn_turn.back = 0;
    os_unfair_lock_unlock(&rn_turn.lock);
}
// The GPU makes this one: what the plan knows of its pace is that of pictures it did not make.
static int rn_went;
static void rn_left(void)
{
    if (!rn_went) return;
    rn_went = 0;
    os_unfair_lock_lock(&rp_lock);
    rp_plan.chip = rp_plan.need = 0;
    rp_plan.chip_n = 0;
    os_unfair_lock_unlock(&rp_lock);
}
// When the window is asked to show those of a row (`made_at`) and the real one behind them, none ahead of the one before it; and until when each made one has to be there (`last`). Returns until when all of it is.
static double rn_row(const FGPair *pair, double *made_at, double *last, double *real_at)
{
    os_unfair_lock_lock(&rp_lock);
    const double least = rp_plan.least;
    for (int i = 0; i < pair->n; i++) last[i] = plan_last(&rp_plan, i + 1 < pair->n ? pair->at[i + 1] : pair->real);
    double all = plan_last(&rp_plan, pair->real) + (pair->n ? 0 : least);              // with none of them to show the real one has the screen for itself
    if (pair->steady) {
        for (int i = 0; i < pair->n; i++) last[i] = steady_last(pair, i, rp_steady.plan.step);
        if (pair->n) all = last[pair->n - 1];
    }
    os_unfair_lock_unlock(&rp_lock);
    double at = 0;
    for (int i = 0; i < pair->n; i++) {
        const double ask = plan_ask(pair, pair->at[i]);
        made_at[i] = at = i ? fmax(ask, at + 0.7 * least) : rn_after(ask, 0.7 * least);
    }
    *real_at = pair->n ? fmax(plan_ask(pair, pair->real), at + 0.7 * least) : rn_after(plan_ask(pair, pair->real), 0.7 * least);
    return all;
}
// When all of it is to show. `last`: as for rn_row. `gap`: the least between them where there is no plan.
static void rn_times(WinMacRedAhead *a, u64 called, const FGPair *pair, double *last, double gap)
{
    const double now = rl_now();
    a->job.asked = called * 1e-9;
    a->job.given = now;
    a->job.added = rn_added;
    a->job.planned = pair->planned;
    const double before = rn_ever && rn_shows > now - 0.1 ? rn_shows : 0;
    rn_ever = rn_went = 1;
    if (pair->planned && pair->row) {
        // The picture is worth while for as long as the last of its made ones is.
        const double all = rn_row(pair, a->made_at, last, &a->real_at);
        a->job.last = fmin(all, a->real_at - 0.001);
        a->job.unseen = !pair->n;
    } else if (pair->planned) {
        os_unfair_lock_lock(&rp_lock);
        const double least = rp_plan.least, way = rp_plan.way;
        os_unfair_lock_unlock(&rp_lock);
        a->made_at[0] = rn_after(plan_ask(pair, pair->made), 0.7 * least);
        a->real_at = fmax(plan_ask(pair, pair->real), a->made_at[0] + 0.7 * least);
        a->job.last = fmin(pair->real - pair->shift - least - way, a->real_at - 0.001);         // from done to the screen, and a picture of the screen's for itself
    } else if (rs_late) {
        // Nobody knows the screen, or there is nothing to choose: half a picture between them. And nothing brings them back to their time by itself, so behind a long one they follow each other a little faster than the
        // title makes them.
        gap = fmax(gap, 0.5 * rn_pace);
        const double done = pair->guess_chip > 0 ? pair->guess_chip : rt_done(&rn_turn, a->job.asked, now, 0, 0.9 * rn_pace);
        a->real_at = fmax(done + gap, before > 0 ? before + 1.7 * gap : 0);
        const double middle = before > 0 ? 0.5 * (before + a->real_at) : 0;
        a->made_at[0] = done < middle ? middle : 0;
        a->job.last = a->real_at - 0.5 * gap;
    } else {
        // The made one at once, the title's own when it is surely there and a little later.
        a->made_at[0] = rn_after(0, gap);
        a->real_at = fmax(rt_done(&rn_turn, a->job.asked, now, 0, fmax(0.004, rn_pace - 2 * gap)), a->made_at[0]) + gap;
        a->job.last = a->real_at - 0.5 * gap;
    }
    rn_shows = a->real_at;
}
// From here on it goes by itself. `made`, `left`, `real`: as those of a WinMacRedJob. `soon`, may be nil: what is to be done with a picture that the first act made, once that is over.
static void rn_send(dispatch_queue_t line, WinMacRedAhead *a, void (^soon)(BOOL well),
                    void (^made)(void), void (^left)(void), void (^real)(BOOL behind))
{
    WinMacRedJob *const first = a->first;
    id<MTLSharedEvent> const after = first->after;
    const uint64_t value = first->value;
    const double limit = first->limit;
    a->came = dispatch_semaphore_create(0);     // (`front` is there since the first act was written down)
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
            if (soon) {
                const double wait = a->job.last - rl_now();
                const BOOL over = !dispatch_semaphore_wait(a->front, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(fmax(0, wait) * 1e9)));
                soon(over && atomic_load(&a->back[0]) > 0);
            }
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
