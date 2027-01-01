// SPDX-License-Identifier: GPL-3.0-or-later
// The plan of AMD Redstone's pictures (redstone-pacing.h) and the bridge: what the screen can do, what is known of a pair when it is planned, and what the window did with it. Included by fg-redstone.h. Only with
// WINMAC_FG_LATE. MetalFX's pictures never come here.
#pragma once
#include "fg-late.h"

static os_unfair_lock rp_lock = OS_UNFAIR_LOCK_INIT;
static FGPlan rp_plan;                              // under rp_lock
static FGSteady rp_steady;                          // likewise: a steady rate of pictures (WINMAC_METALFX_FG_TARGET, redstone-steady.h)
static _Atomic u64 rp_step_ns, rp_least_ns;         // in which steps the window's screen changes its picture, and how soon it can do it again (0 steps: an Adaptive-Sync screen, or not known yet)
static int rp_between;                              // whether pictures at other times than the middle can be made (redstone_times_ready, as of the last picture), -1: they cannot, for good. submit_lock

// On the main thread. Asks to hear when it is another screen, or shows more or fewer pictures a second.
static void rp_screen_main(void)
{
    static int listening;
    if (!listening) {
        listening = 1;
        for (NSNotificationName name in @[ NSApplicationDidChangeScreenParametersNotification, NSWindowDidChangeScreenNotification ])
            [[NSNotificationCenter defaultCenter] addObserverForName:name object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) { (void)n; rp_screen_main(); }];
    }
    NSView *view = (__bridge NSView *)metal_view;
    NSScreen *screen = ([view isKindOfClass:[NSView class]] ? view.window.screen : nil) ?: NSScreen.mainScreen;
    if (!screen) return;
    atomic_store(&rp_step_ns, (u64)llround(fmax(0, screen.displayUpdateGranularity) * 1e9));
    atomic_store(&rp_least_ns, (u64)llround(fmax(0, screen.minimumRefreshInterval) * 1e9));
}
// So many made ones ahead of a real one at the most, just now. Where it stays at one although more were asked for the log says why, once.
static int rp_most(void)
{
    static int said, asked;
    if (fg_pictures() < 3) return 1;
    if (atomic_load(&rp_least_ns) && rp_between > 0) return fg_pictures() - 1;
    if (!said && (rp_between < 0 || ++asked == 600)) {
        said = 1;
        fprintf(stderr, "winmac_metal: WINMAC_FG_PICTURES=%d: one made picture ahead of each real one all the same: %s\n", fg_pictures(),
                rp_between > 0 ? "nobody knows for how long this screen shows a picture" : "the ones at other times than the middle cannot be made here");
    }
    return 1;
}
// Ahead of asking for something to draw to: for how many made ones too. 0: for the real one alone. -1: nothing is planned. `bare`: the title fills the screen by itself (plan_bare).
static int rp_two(u64 now, int *bare)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{ if (macdrv) macdrv->on_main_thread(^{ rp_screen_main(); }); });
    const double least = atomic_load(&rp_least_ns) * 1e-9, fine = atomic_load(&rp_step_ns) * 1e-9;
    const int made = rp_most();
    if (!(least > 0.0005)) return -1;               // a screen nobody knows
    os_unfair_lock_lock(&rp_lock);
    const int new = rp_plan.least != least || rp_plan.fine != fine;
    // The title's own limit is not named: F10 changes it while the title runs, and the plan measures what the title takes anyway.
    if (new) rp_plan = (FGPlan){ .least = least, .fine = fine, .nr = rp_plan.nr };
    rp_plan.own = rp_plan.any = 1;
    // WINMAC_FG_SOONER=1: the way to the screen is found again soon when it gets shorter, as when a window fills the screen.
    static int sooner = -1;
    static CGSize was;                              // the presenting thread's, like whoever calls this
    if (sooner < 0) { const char *e = getenv("WINMAC_FG_SOONER"); sooner = e && strcmp(e, "1") == 0; }
    rp_plan.sooner = sooner;
    const CGSize size = layer.drawableSize;
    if (!CGSizeEqualToSize(size, was)) { was = size; plan_window(&rp_plan); }
    rp_plan.most = made;
    const int two = plan_many(&rp_plan, now * 1e-9);
    *bare = plan_bare(&rp_plan);
    os_unfair_lock_unlock(&rp_lock);
    if (new) fprintf(stderr, "winmac_metal: AMD Redstone: even gaps, planned for a screen that shows a picture for %.2f ms at least, in steps of %.2f ms\n", least * 1e3, fine * 1e3);
    return two;
}
// As rp_two, with a steady rate of `fps`: for how many made ones. `title`: how long the title's picture lasts as it says itself (s, 0: not known); `whole`: there is one before it. 0: not now, and rp_two is asked.
static int rp_rate(u64 now, double title, int whole, int fps)
{
    const double least = atomic_load(&rp_least_ns) * 1e-9;
    if (!(fps > 0) || rp_between < 1 || !(least > 0.0005)) return 0;
    os_unfair_lock_lock(&rp_lock);
    const int made = steady_next(&rp_steady, title, now * 1e-9, whole, fps, least);
    os_unfair_lock_unlock(&rp_lock);
    return made;
}
// What anti-lag knows of when the GPU will be done with the made picture of this pair, whose parts are all under way; and what it takes for a pair. 0: nothing.
static double rp_forecast(u64 frame, u64 now, double *took)
{
    double done = 0;
    int settled;
    if (!al_mode()) return 0;
    os_unfair_lock_lock(&al_lock);
    const struct al_picture *p = al_of((unsigned)frame);
    if (p && al_side(now * 1e-9, &settled) && (done = al_ready(&al_state, &p->f, now * 1e-9)) > 0) {
        done += al_sorted(al_state.made, AL_WORKS, AL_WORKS / 2);
        *took = al_own(&al_state, al_clock);
    }
    os_unfair_lock_unlock(&al_lock);
    return done;
}
// What is told of a made picture that is calculated on the Neural Engine (s): it is done so long after its first act (`behind`), or at `done` if nobody knows about that one. From the title's call until the GPU is
// through with the title's own takes `front`, and one picture of the title's `took`. `first`: a picture that waits for no network is done so long after the GPU began with the first act (0: there is none).
struct rp_elsewhere { double behind, done, front, took, first; };
static int rp_pair(FGPair *pair, u64 frame, u64 called, u64 held, int alone, int fresh, const struct rp_elsewhere *by)
{
    double took = 0, sure = alone ? 0 : rp_forecast(frame, called + held, &took);
    if (by && by->first > 0) pair->early = sure > 0 ? sure : called * 1e-9 + by->front + by->first;
    if (by && sure > 0) sure += by->behind;
    os_unfair_lock_lock(&rp_lock);
    if (by) {
        if (!(sure > 0)) sure = by->done;
        took = took > 0 ? fmin(took, by->took) : by->took;
        rp_plan.done = by->front;
    }
    rp_plan.sure = sure;
    rp_plan.sure_took = took;
    int planned = plan_pair(&rp_plan, pair, called * 1e-9, held * 1e-9, alone, fresh);
    if (pair->steady && !alone) { steady_pair(&rp_steady, pair, pair->guess); planned = 1; }
    os_unfair_lock_unlock(&rp_lock);
    return planned;
}

// A pair made on the Neural Engine gets its times once the made one is done, and not when the title hands its picture over (plan_at_once). WINMAC_FG_AT_ONCE=0: when it does.
static int rp_at_once(void)
{
    static int on = -1;
    if (on < 0) {
        const char *e = getenv("WINMAC_FG_AT_ONCE");
        on = !e || strcmp(e, "0") != 0;
        if (!on) fprintf(stderr, "winmac_metal: AMD Redstone's pictures keep the times they were planned for (WINMAC_FG_AT_ONCE=0)\n");
    }
    return on;
}
static double rp_named;                             // when the last real one of such a pair is to show. Under rp_lock

// What the window really showed, every 30 s: the only place where it can be seen whether made pictures are spread evenly. Under rp_lock.
static struct { double since, real, before, after, uneven, off, asks, goes, due, way; int desk, turns, side, made, drawn, lost, alone, planned, pairs, both, ways; } rp_told;
static void rp_tell(const FGPair *p, int made, int alone)
{
    const double now = fl_clock(), last = rp_told.real, real = p->shown_real;
    if (!rp_told.since) rp_told.since = now;
    rp_told.real = real;
    if (alone) rp_told.alone++;
    else {
        rp_told.pairs++;
        rp_told.drawn += made;
        rp_told.desk += rp_plan.desk;
        rp_told.turns += rp_plan.desk != rp_told.side;
        rp_told.side = rp_plan.desk;
        if (p->planned) { rp_told.planned++; rp_told.off += real > 0 ? fabs(real - p->real) : 0; }
        double times[PLAN_ROOM + 2] = { last };
        int n = 1;
        for (int i = 0; i < made; i++) { const double t = p->row ? p->was[i] : p->shown_made; if (t > 0) times[n++] = t; else rp_told.lost++; }
        rp_told.made += n - 1;
        times[n] = real;
        // Where the time goes between a made picture that is done and the screen: the window is asked, the way there, and what the plan had meant for both.
        const double first = p->row ? p->was[0] : p->shown_made;
        if (p->planned && made && !p->quick && first > 0 && p->ready > 0 && p->got[0] > 0) {
            rp_told.asks += p->got[0] - p->ready;
            rp_told.goes += first - p->got[0];
            rp_told.due += p->made - p->ready;
            rp_told.way += rp_plan.way;
            rp_told.ways++;
        }
        if (last > 0 && real > last && real - last < 0.25 && n > 1) {
            double off = 0;
            for (int i = 0; i < n; i++) off += fabs(times[i + 1] - times[i] - (real - last) / n);
            rp_told.uneven += off / n;
            rp_told.before += times[1] - last;
            rp_told.after += real - times[n - 1];
            rp_told.both++;
        }
    }
    if (now - rp_told.since < 30) return;
    const double c = rp_told.both ? 1e3 / rp_told.both : 0;
    const double w = rp_told.ways ? 1e3 / rp_told.ways : 0;
    char side[90] = "";
    if (rp_plan.sooner) snprintf(side, sizeof side, "; %d of %d by way of the desktop, changed %d times", rp_told.desk, rp_told.pairs, rp_told.turns);
    const char *const why = plan_why(&rp_plan, now);
    fprintf(stderr, "winmac_metal: AMD Redstone on the screen (%.0f s): %d made pictures ahead of %d real ones, %d not shown, %d real ones alone; %.1f ms after a real one and %.1f ms before the next, each gap off by %.1f ms; "
            "%d planned, off by %.1f ms; the title takes %.1f ms; a made one had %.1f ms from done to its time on the screen (%.1f for the way) and took %.1f to the window and %.1f from there%s%s%s%s\n", now - rp_told.since, rp_told.made, rp_told.pairs, rp_told.lost, rp_told.alone, rp_told.before * c, rp_told.after * c, rp_told.uneven * c,
            rp_told.planned, rp_told.planned ? rp_told.off * 1e3 / rp_told.planned : 0.0, rp_plan.took * 1e3, rp_told.due * w, rp_told.way * w, rp_told.asks * w, rp_told.goes * w, side, rp_plan.tight ? ", too fast for two" : "", why ? "; one made picture where more were asked for: " : "", why ?: "");
    memset(&rp_told, 0, sizeof rp_told);
    rp_told.since = now;
    rp_told.side = rp_plan.desk;
    rp_told.real = real;
}
// Follows a pair until all of it was on the screen, and then tells the plan. `made`: something to draw to for each made one, `real` for the title's own; none is kept. The block that comes back is to be called once when
// the network's order is over: when the GPU began with it (0: never), and when all of the pair was done (0: it was lost, or is too late to say anything about the GPU's pace). `soon`: likewise for the
// first one of a row that does without the networks; nil without one.
typedef void (^rp_end)(double begun, double ready);
// `at_once`: the two get their times from plan_at_once, when the window's thread asks for them.
static rp_end rp_follow(NSArray *made, id real, const FGPair *plan, int at_once, void (^__strong *soon)(double done))
{
    const int row = plan->planned && plan->row, count = (int)made.count, alone = !count && !row, quick = row && plan->quick;
    __block FGPair pair = *plan;
    __block int missing = 2 + count + quick, told = 0;
    enum { REAL = -1, CHIP = -2, SOON = -3 };           // else which of the made ones it is
    void (^here)(int, double, double) = ^(int which, double time, double got) {
        os_unfair_lock_lock(&rp_lock);
        if (which >= 0 && (told & 1 << which)) { os_unfair_lock_unlock(&rp_lock); return; }
        if (which >= 0) {
            told |= 1 << which;
            if (row) pair.was[which] = time; else pair.shown_made = time;
            pair.got[which] = got;
        } else if (which == REAL) { pair.shown_real = time; pair.got[PLAN_ROOM] = got; }
        else if (which == SOON) pair.soon = time;
        else if ((pair.ready = time) > 0) plan_done(&rp_plan, &pair);
        if (pair.steady) {
            if (which == CHIP) steady_done(&rp_steady, &pair, time);
            else if (which >= 0 || which == REAL) steady_shown(&rp_steady, &pair, which == REAL, time, atomic_load(&rp_least_ns) * 1e-9);
            char line[400];
            const int tells = --missing == 0 && steady_tells(&rp_steady, line, sizeof line);
            os_unfair_lock_unlock(&rp_lock);
            if (tells) fprintf(stderr, "winmac_metal: AMD Redstone at a steady rate: %s\n", line);
            return;
        }
        if (--missing == 0) {
            for (int i = pair.n - 1; row && i >= 0; i--) if (pair.was[i] > 0) { pair.shown_made = pair.was[i]; pair.made = pair.at[i]; }
            const double early = pair.shown_made, late = pair.shown_real;
            if (pair.ready > 0 && late > 0 && (alone || row || early > 0)) {
                pair.before = rp_plan.seen;
                plan_shown(&rp_plan, &pair);
            }
            rp_tell(&pair, count, alone);
        }
        os_unfair_lock_unlock(&rp_lock);
    };
    for (int i = 0; i < count; i++) [made[(NSUInteger)i] addPresentedHandler:^(id<MTLDrawable> d) { here(i, d.presentedTime, fl_got(d)); }];
    [real addPresentedHandler:^(id<MTLDrawable> d) { here(REAL, d.presentedTime, fl_got(d)); }];
    if (at_once && count == 1 && plan->planned && !row && fl_is(made[0]) && fl_is(real)) {
        // The thread asks for one after the other, so the real one's time is there when its turn comes. Where the made one was left out it is that of the plan.
        ((WinMacLate *)made[0])->when = ^(double got) {
            os_unfair_lock_lock(&rp_lock);
            plan_at_once(&rp_plan, &pair, got, rp_named);
            const double at = plan_ask(&pair, pair.made);
            os_unfair_lock_unlock(&rp_lock);
            return at;
        };
        ((WinMacLate *)real)->when = ^(double got) {
            (void)got;
            os_unfair_lock_lock(&rp_lock);
            const double at = plan_ask(&pair, rp_named = pair.real);
            os_unfair_lock_unlock(&rp_lock);
            return at;
        };
    }
    if (soon) *soon = quick ? ^(double done) { here(SOON, done, 0); } : nil;
    return ^(double begun, double ready) {
        os_unfair_lock_lock(&rp_lock);
        pair.begun = begun > 0 ? begun : pair.given;
        os_unfair_lock_unlock(&rp_lock);
        here(CHIP, ready, 0);
    };
}
