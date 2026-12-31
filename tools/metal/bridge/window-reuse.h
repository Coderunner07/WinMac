// SPDX-License-Identifier: GPL-3.0-or-later
// The window has three pictures to draw to, and they go round. One may only be drawn to again when the screen is done with what is in it, that is, when the one that came behind it shows. In full screen the picture goes
// straight to the screen, and its memory is compressed: drawn to too soon, rows of it could be read as tiles whose description does not fit any more (a player filmed bars of solid magenta).
//
// Here every picture is noted that goes to the window: which piece of memory it is in, when the GPU began to draw it, and when macOS says that it showed. So for each piece that comes back it is known whether the GPU
// began while the screen still had the last one. A picture reaches the screen in two ways, through the desktop or straight; only the straight one takes half steps of 4.17 ms on a screen of 120 Hz. So where
// half steps begin the picture goes straight. Where they end it need not go through the desktop again: a plan may ask for whole ones alone (plan_coarse in redstone-pacing.h). The log tells how many of those drawn to too
// soon were beside such a change of steps. The log says so (wr_line), and WINMAC_WINDOW_HOLD (wr_waits) has whoever draws wait for the screen. On any thread.
#pragma once
#include <dlfcn.h>
#include <IOSurface/IOSurfaceRef.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <unistd.h>

enum { WR_RING = 64 };
#define WR_SCAN (1 / 120.0)                         // s the screen takes to go over a picture: so long behind the change it may still be at the last one, if macOS tells of the change when it begins
#define WR_LOST 0.030                               // s that wr_waits waits at the most
struct wr_put { u64 nr; uint32_t piece; int told, judged; double shown, from; };       // told: macOS has said whether it showed; shown: when, 0: it did not
static struct wr_put wr_ring[WR_RING];              // these under wr_lock
static u64 wr_nr;
enum { WR_CHANGES = 128, WR_EARLY = 256, WR_WHOLE = 12 };
#define WR_BESIDE 0.25                              // s from a change to what is told as beside it
static struct wr_sum { int n, stood, scan, held, others, changes, early; double most, most_scan, least, waited, longest, change[WR_CHANGES], at[WR_EARLY]; } wr_all;
static double wr_seen, wr_odd;                      // when the last picture showed, and the last one that came by a half step
static int wr_deaf;                                 // so many waits in a row that ended because macOS told nothing
static int wr_straight, wr_wholes;                  // the way it takes now, and so many whole steps in a row
static pthread_mutex_t wr_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t wr_news = PTHREAD_COND_INITIALIZER;

static double wr_now(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9; }
static struct wr_put *wr_at(u64 nr) { struct wr_put *const p = &wr_ring[nr % WR_RING]; return nr && p->nr == nr ? p : NULL; }
// The last one before `nr` in the same piece
static struct wr_put *wr_last_in(uint32_t piece, u64 nr)
{
    for (u64 k = nr - 1; k && nr - k < WR_RING; k--) { struct wr_put *const p = wr_at(k); if (!p) return NULL; if (p->piece == piece) return p; }
    return NULL;
}
// When the screen let go of `p`: when the first one behind it showed. 0: it never had it. WR_UNTOLD: nobody knows yet. WR_STANDS: it has it still, for all that came behind were dropped, or none did. That happens as the
// picture changes its way to the screen: macOS drops some, the title stops for a moment, and what was seen last stands for half a second (seen in a log).
#define WR_UNTOLD -1.0
#define WR_STANDS -2.0
static double wr_left(const struct wr_put *p)
{
    if (!p->told) return WR_UNTOLD;
    if (!(p->shown > 0)) return 0;
    for (u64 k = p->nr + 1; k <= wr_nr; k++) {
        const struct wr_put *const q = wr_at(k);
        if (!q || !q->told) return WR_UNTOLD;
        if (q->shown > p->shown) return q->shown;
    }
    return WR_STANDS;
}
// The times on the screen, one after the other: which way it goes. wr_lock held
static void wr_steps(double time)
{
    const double from = wr_seen, half = WR_SCAN / 2, steps = (time - from) / half, whole = round(steps);
    if (time <= from) return;
    wr_seen = time;
    if (!(from > 0) || whole < 1 || whole > 24 || fabs(steps - whole) > 0.15) return;       // a stop, or a screen of another kind
    if ((int)whole & 1) {
        wr_wholes = 0;
        wr_odd = time;
        if (!wr_straight) { wr_straight = 1; if (wr_all.changes < WR_CHANGES) wr_all.change[wr_all.changes] = from; wr_all.changes++; }
    } else if (wr_straight && ++wr_wholes >= WR_WHOLE) { wr_straight = 0; if (wr_all.changes < WR_CHANGES) wr_all.change[wr_all.changes] = wr_odd; wr_all.changes++; }
}
static void wr_judges(void)                         // all that has become known. wr_lock held
{
    for (u64 k = wr_nr >= WR_RING ? wr_nr - WR_RING + 1 : 1; k <= wr_nr; k++) {
        struct wr_put *const m = wr_at(k);
        if (!m || m->judged || !(m->from > 0)) continue;
        const struct wr_put *const p = wr_last_in(m->piece, k);
        if (!p) { m->judged = 1; continue; }
        const double left = wr_left(p);
        if (left < 0) continue;
        m->judged = 1;
        if (!(left > 0)) continue;                  // the screen never had it: nothing to spoil
        const double room = m->from - left;
        if (room < WR_SCAN) { if (wr_all.early < WR_EARLY) wr_all.at[wr_all.early] = left; wr_all.early++; }
        wr_all.least = wr_all.n++ ? fmin(wr_all.least, room) : room;
        if (room < 0) { wr_all.stood++; wr_all.most = fmax(wr_all.most, -room); }
        else if (room < WR_SCAN) { wr_all.scan++; wr_all.most_scan = fmax(wr_all.most_scan, WR_SCAN - room); }
    }
}
static int wr_line(char *to, size_t room);
static void wr_says(void);
static void wr_shown(u64 nr, double time)
{
    pthread_mutex_lock(&wr_lock);
    struct wr_put *const p = wr_at(nr);
    if (p) { p->told = 1; p->shown = time > 0 ? time : 0; }
    wr_deaf = 0;
    if (time > 0) wr_steps(time);
    wr_judges();
    pthread_cond_broadcast(&wr_news);
    pthread_mutex_unlock(&wr_lock);
    wr_says();
}
// The number of the memory a picture of the window is in. Metal has that library with it, the bridge is not linked to it.
static uint32_t wr_piece(id<CAMetalDrawable> d)
{
    static uint32_t (*number)(IOSurfaceRef);
    static dispatch_once_t once;
    dispatch_once(&once, ^{ number = (uint32_t (*)(IOSurfaceRef))dlsym(RTLD_DEFAULT, "IOSurfaceGetID"); });
    const IOSurfaceRef s = d.texture.iosurface;
    return s && number ? number(s) : (uint32_t)((uintptr_t)(__bridge void *)d.texture >> 4);
}
// It is about to be drawn to and named to the screen, in the order of these calls. Returns its number for wr_begins.
static u64 wr_goes(id<CAMetalDrawable> d)
{
    if (!d) return 0;
    const uint32_t piece = wr_piece(d);
    pthread_mutex_lock(&wr_lock);
    const u64 nr = ++wr_nr;
    wr_ring[nr % WR_RING] = (struct wr_put){ .nr = nr, .piece = piece };
    pthread_mutex_unlock(&wr_lock);
    [d addPresentedHandler:^(id<MTLDrawable> x) { wr_shown(nr, x.presentedTime); }];
    return nr;
}
// The GPU began to draw it then, 0: it never did.
static void wr_begins(u64 nr, double from)
{
    if (!nr) return;
    pthread_mutex_lock(&wr_lock);
    struct wr_put *const p = wr_at(nr);
    if (p) { p->from = from; p->judged = !(from > 0); }
    wr_judges();
    pthread_mutex_unlock(&wr_lock);
}
static double wr_hold(void);
// In place of -[CAMetalLayer nextDrawable]. If the window gives the one the screen still has, with nothing on its way that would take its place there, no waiting helps: another one is asked for, and that one goes back. There is
// another, for those behind it were dropped.
static id<CAMetalDrawable> wr_next(CAMetalLayer *of)
{
    id<CAMetalDrawable> d = [of nextDrawable];
    if (!d || wr_hold() < 0) return d;
    const uint32_t piece = wr_piece(d);
    pthread_mutex_lock(&wr_lock);
    const struct wr_put *const p = wr_last_in(piece, wr_nr + 1);
    const int stands = p && p->nr < wr_nr && wr_left(p) == WR_STANDS;
    wr_all.others += stands;
    pthread_mutex_unlock(&wr_lock);
    if (!stands) return d;
    id<CAMetalDrawable> const other = [of nextDrawable];
    return other ?: d;
}
// Ahead of the order that draws it, on a thread that may wait: until the screen has let go of what was in it, and `behind` s more. Costs nothing where that is so already, and never more than WR_LOST: a window that is
// covered may tell nothing, and after three such waits nobody waits until it does. Returns the s it took.
static double wr_waits(id<CAMetalDrawable> d, double behind)
{
    const uint32_t piece = wr_piece(d);
    const double began = wr_now(), until = began + WR_LOST;
    double now = began;
    pthread_mutex_lock(&wr_lock);
    const struct wr_put *const last = wr_last_in(piece, wr_nr + 1);
    const u64 nr = last ? last->nr : 0;
    int waits = 0, untold = 0;
    for (const struct wr_put *p; wr_deaf < 3 && now < until && (p = wr_at(nr)); now = wr_now()) {
        const double left = wr_left(p), to = left > 0 ? left + behind : left < 0 ? until : 0;
        untold = left == WR_UNTOLD;
        if (to <= now) break;
        waits = 1;
        const double s = fmin(to, until) - now;
        // In parts: macOS ends one long wait late (fg-late.h).
        pthread_cond_timedwait_relative_np(&wr_news, &wr_lock, &(struct timespec){ 0, (long)(fmax(0.00005, 0.6 * s) * 1e9) });
    }
    if (waits && untold && now >= until) wr_deaf++;
    if (waits) { wr_all.held++; wr_all.waited += now - began; wr_all.longest = fmax(wr_all.longest, now - began); }
    pthread_mutex_unlock(&wr_lock);
    return waits ? now - began : 0;
}
// WINMAC_WINDOW_HOLD: 0 or not set: nobody waits. 1: until the screen lets go of it. Another number: so many ms longer.
static double wr_hold(void)                         // s, less than 0: off
{
    static double hold = -2;
    if (hold == -2) { const char *e = getenv("WINMAC_WINDOW_HOLD"); const double x = e ? strtod(e, NULL) : 0; hold = !(x > 0) ? -1 : x == 1 ? 0 : fmin(x, 20) * 1e-3; }
    return hold;
}
// What was found since the last call, for the log. Returns 0 if there is nothing.
static int wr_line(char *to, size_t room)
{
    pthread_mutex_lock(&wr_lock);
    static struct wr_sum s;                         // large, and this comes from one thread at a time
    s = wr_all;
    memset(&wr_all, 0, sizeof wr_all);
    pthread_mutex_unlock(&wr_lock);
    to[0] = 0;
    if (!s.n) return 0;
    int beside = 0;
    for (int i = 0; i < s.early && i < WR_EARLY; i++) for (int k = 0; k < s.changes && k < WR_CHANGES; k++) if (fabs(s.at[i] - s.change[k]) < WR_BESIDE) { beside++; break; }
    int at = snprintf(to, room, "%d pictures of the window were drawn to again: %d while the screen still had them, by %.2f ms at most, %d within %.1f ms behind that; %.2f ms behind at the least",
                      s.n, s.stood, s.most * 1e3, s.scan, WR_SCAN * 1e3, s.least * 1e3);
    if (at > 0 && (size_t)at < room) at += snprintf(to + at, room - (size_t)at, "; the screen went from whole steps to half ones or back %d times, %d of the %d were beside that", s.changes, beside, s.early);
    if (s.held && at > 0 && (size_t)at < room) snprintf(to + at, room - (size_t)at, "; %d waited for the screen, %.2f ms on average, %.2f at most, and %d times another one was asked for (WINMAC_WINDOW_HOLD)", s.held, s.waited * 1e3 / s.held, s.longest * 1e3, s.others);
    return s.n;
}
static int (*wr_more)(char *to, size_t room);       // another line for the same moment (title-pictures.h)
// Every 30 s, whoever brings the pictures to the window
static void wr_says(void)
{
    static _Atomic u64 at;
    static _Atomic int one;
    const u64 now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW), was = atomic_load(&at);
    if (!was) { atomic_store(&at, now); return; }
    if (now - was < 30000000000ull || atomic_exchange(&one, 1)) return;
    atomic_store(&at, now);
    char line[700];
    if (wr_line(line, sizeof line)) fprintf(stderr, "winmac_metal: %s\n", line);
    if (wr_more && wr_more(line, sizeof line)) fprintf(stderr, "winmac_metal: %s\n", line);
    atomic_store(&one, 0);
}
// The direct ways to the window with WINMAC_WINDOW_HOLD: the title goes on, and this line waits for its picture, then for the screen, once for each of the two, and hands each over. `made`: nil if there is none.
static _Atomic int wr_line_has;
static void wr_in_turn(id<MTLSharedEvent> ready, u64 value, int limit_s, id<CAMetalDrawable> made, void (^shows_made)(void), id<CAMetalDrawable> real, void (^shows_real)(void)) API_AVAILABLE(macos(12.0))
{
    static dispatch_queue_t line;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ line = dispatch_queue_create("winmac.held", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0)); });
    atomic_fetch_add(&wr_line_has, 1);
    dispatch_async(line, ^{
        @autoreleasepool {
            [ready waitUntilSignaledValue:value timeoutMS:(uint64_t)limit_s * 1000];
            if (shows_made) { if (made) wr_waits(made, wr_hold()); shows_made(); }
            if (real) wr_waits(real, wr_hold());
            shows_real();
            atomic_fetch_sub(&wr_line_has, 1);
        }
    });
}
// Another way to the window begins: what is in that line goes first.
static void wr_drains(void)
{
    const double until = wr_now() + 0.1;
    while (atomic_load(&wr_line_has) && wr_now() < until) usleep(200);
}
