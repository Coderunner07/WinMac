// When each picture of an interval is due with WINMAC_METALFX_FG_FACTOR=3 or 4 (fg-triple.h). Plain C, so that
// tools/macos/tests/fg-triple.sh can try it without a display. All times are seconds on one clock.
#pragma once
#include <math.h>

typedef struct {
    double next; // when the next interval's first picture is due if it comes in time; 0: start afresh
    double step; // from the last picture of the interval before to `next`
} FG3Clock;

// From now to the first picture. Its copy waits on the GPU behind the title's next frame: with 2 ms one first picture in ten
// came a step of the display late (M5 Pro, 30 rendered frames a second at 22 ms of GPU each).
#define FG3_LEAD 0.006
#define FG3_SLACK 0.003 // what a picture may come early by and be left alone, against uneven frame times

// Fills due[0..count) for a picture whose `count` presents (made ones, then the real one) are ready at `ready`, spread
// evenly over `dt`. A late picture moves the clock back at once. One that comes early keeps the cadence, and the wait
// for it shrinks by a thirtieth each time. A longer wait, such as a hitch leaves behind, shrinks by a third of a step each
// time: gone within a second, and no picture is ever due before the one shown last (the display would drop one of the two).
static void fg3_plan(FG3Clock *c, double ready, double dt, int count, double *due)
{
    if (!(dt > 0.004)) dt = 0.004;
    if (dt > 0.125) dt = 0.125;
    if (count < 1) count = 1;
    double soonest = ready + FG3_LEAD, start = c->next, step = dt / count;
    if (!(start > soonest)) start = soonest;
    else if (start > soonest + 0.5) start = soonest; // no wait of ours: the clock itself jumped
    else if (start > soonest + FG3_SLACK) {
        double more = start - soonest - FG3_SLACK;
        // (of the shorter step: one picture after three would otherwise be due with the last of them)
        start -= more > step ? (c->step > 0 && c->step < step ? c->step : step) / 3 : more / 30;
    }
    for (int i = 0; i < count; i++) due[i] = start + i * step;
    c->next = start + count * step;
    c->step = step;
}

// A made picture whose time has gone by a whole step only delays those after it.
static int fg3_stale(double now, double due, double dt, int count) { return now > due + dt / count; }

// The display takes one picture a refresh. With 4 from 30 on a 120 Hz display none is left over, so pictures that once queued
// up there stay queued, and every later one is shown that much later. One made picture left out takes a refresh off it.
#define FG3_SCREEN 0.016 // from the time a picture is due to the screen with nothing queued (M5 Pro, built-in display)
#define FG3_QUEUED 0.010 // over that: more than a refresh of 120 Hz
enum { FG3_PATIENCE = 15, FG3_PATIENCE_MOST = 960, FG3_CALM = 300 }; // frames

typedef struct { int late, calm, patience; double sum, before; } FG3Behind; // before: the mean the last time one was left out

// `took`: from drawn to shown, of a frame's real picture. 1 when a made one is to be left out: that many frames in a row were
// late. Where it does not help (a slower display, a GPU that never keeps up) it is tried half as often each time.
static int fg3_behind_by(FG3Behind *b, double took, double fine)
{
    if (b->patience < FG3_PATIENCE) b->patience = FG3_PATIENCE;
    if (!(took > fine + FG3_LEAD + FG3_SCREEN + FG3_QUEUED)) { // fine: from the first picture of the frame to its last
        b->late = 0;
        b->sum = 0;
        if (++b->calm >= FG3_CALM) { b->calm = 0; b->patience = FG3_PATIENCE; b->before = 0; }
        return 0;
    }
    b->calm = 0;
    b->sum += took;
    if (++b->late < b->patience) return 0;
    const double mean = b->sum / b->late;
    if (b->before > 0 && mean > b->before - 0.004) b->patience = b->patience * 2 < FG3_PATIENCE_MOST ? b->patience * 2 : FG3_PATIENCE_MOST;
    else b->patience = FG3_PATIENCE;
    b->before = mean;
    b->late = 0;
    b->sum = 0;
    return 1;
}

static int fg3_behind(FG3Behind *b, double took, double dt, int count) { return fg3_behind_by(b, took, (count - 1) * dt / count); }

// Without the first of `count` pictures the others, and the next interval, are due a step sooner. The steps stay even.
static void fg3_sooner(FG3Clock *c, int count, double *due)
{
    for (int i = count - 1; i > 0; i--) due[i] = due[i - 1];
    c->next -= c->step;
}

// WINMAC_METALFX_FG_TARGET: a picture every `step`, whatever the title's own frames take. Each is made for its own time
// between the two rendered ones, so the motion is even at 80 from 27 as at 90 from 30. Two halves:
// the grid, on the presenting thread: which times fall into this frame. In the title's time, which its motion follows.
#define FGA_MOST 5 // pictures a frame. When more are due these are spread over it
#define FGA_NEAR 0.12 // of a step: that close to the rendered picture it is shown itself
typedef struct {
    int count;            // to show: 0 when the title is faster than the target
    int real;             // the last of them is the rendered picture
    double at[FGA_MOST];  // what each shows: 0 the picture before, 1 the rendered one
    double when[FGA_MOST]; // when each is due, seconds after the picture before
    double dt, step;      // how long the frame is shown, and the time between two
} FGAPlan;
typedef struct { double left, owed, mean, title; } FGAGrid; // mean, title: of the time between presents, and of what the title said; left: from the last rendered picture to the next one due; 0: afresh

// `title`: the frame's length as the title says (0: not known), `wall`: from the last present to this one.
static void fga_grid(FGAGrid *g, double title, double wall, double step, FGAPlan *p)
{
    if (!(wall > 0.004)) wall = 0.004;
    if (wall > 0.25) wall = 0.25;
    const double usual = g->mean;
    g->mean = g->mean > 0 ? 0.85 * g->mean + 0.15 * wall : wall;
    // The title's own length is what its motion covers. Taken where it can be one, as a share of its mean: a title that counts
    // less or more time than goes by is shown in real time. The two clocks are held together slowly.
    double dt = wall;
    if (title > 0.004 && title < 0.25 && title > 0.5 * g->mean && title < 2 * g->mean) {
        g->title = g->title > 0 ? 0.85 * g->title + 0.15 * title : title * g->mean / wall;
        dt = title * g->mean / g->title;
    } else if (usual > 0) g->title *= g->mean / usual; // (not a length: their ratio stays)
    double more = 0.05 * g->owed, most = 0.05 * dt;
    dt += more > most ? most : more < -most ? -most : more;
    g->owed += wall - dt;
    if (fabs(g->owed) > 0.1) g->owed = 0;
    double left = g->left > 0 && g->left < 2 * step ? g->left : step;
    int n = (int)floor((dt - left) / step + FGA_NEAR) + 1;
    if (n < 0) n = 0;
    p->dt = dt; p->step = step; p->real = 0;
    if (usual > 0 && dt > 2.2 * usual) {
        // A hitch has been seen already. Shown at its own length it would be waited for a second time, and every picture
        // after it would come that much later: it is gone through in the time of an ordinary frame.
        n = (int)lround(usual / step);
        n = n < 1 ? 1 : n > FGA_MOST ? FGA_MOST : n;
        p->count = n; p->real = 1; p->dt = n * step;
        for (int i = 0; i < n; i++) { p->at[i] = (i + 1.0) / n; p->when[i] = (i + 1) * step; }
        g->left = step;
        return;
    }
    if (n > FGA_MOST) {
        p->count = FGA_MOST; p->real = 1; p->step = dt / FGA_MOST;
        for (int i = 0; i < FGA_MOST; i++) { p->at[i] = (i + 1.0) / FGA_MOST; p->when[i] = p->at[i] * dt; }
        g->left = step;
        return;
    }
    p->count = n;
    for (int i = 0; i < n; i++) { p->when[i] = left + i * step; p->at[i] = p->when[i] / dt; }
    if (n && p->when[n - 1] > dt - FGA_NEAR * step) { p->at[n - 1] = 1; p->real = 1; }
    // Where a rate fits (60 from 30) the grid is drawn slowly onto the rendered pictures, so that they are shown themselves.
    double after = left + n * step - dt, before = after - step, off = fabs(before) < fabs(after) ? before : after;
    const double fits = g->mean / step; // (only at a steady rate: while it goes up and down this would make steps uneven for nothing)
    g->left = after - (fits > 0.9 && fabs(fits - round(fits)) < 0.05 && fabs(dt - g->mean) < 0.05 * g->mean ? 0.1 * off : 0);
}

// The clock, on the thread that shows them: `base` is when the picture before was due. A frame that comes late moves it back,
// and the wait that leaves is kept while frames of the last five seconds or so needed it: frame times that go up and down are
// then not seen. What none of them needed goes again, slowly. A hitch longer than FGA_HOLD is not waited for ever after.
#define FGA_CALM 0.004
#define FGA_HOLD 0.035
enum { FGA_SEEN = 150 };
typedef struct { double base, spare[FGA_SEEN]; int n; } FGAClock;

static void fga_due(FGAClock *c, double ready, const FGAPlan *p, double *due)
{
    if (!p->count) { if (c->base > 0) c->base += p->dt; return; }
    const double soonest = ready + FG3_LEAD - p->when[0];
    double spare = c->base - soonest;
    if (!(c->base > 0) || spare > 0.5 || spare < -0.5) { *c = (FGAClock){0}; c->base = soonest + FGA_CALM; spare = FGA_CALM; }
    const int held = c->n < FGA_SEEN ? c->n : FGA_SEEN;
    if (spare < 0) {
        for (int i = 0; i < held; i++) c->spare[i] -= spare;
        c->base = soonest;
        spare = 0;
    }
    c->spare[c->n++ % FGA_SEEN] = spare;
    if (c->n >= 1 << 20) c->n = FGA_SEEN + c->n % FGA_SEEN;
    double least = spare;
    for (int i = 0; i < held; i++) if (c->spare[i] < least) least = c->spare[i];
    double more = least - FGA_CALM;
    if (spare - FGA_HOLD > more) more = spare - FGA_HOLD;
    if (more > 0) {
        double go = more > 2 * p->step ? p->step / 3 : more > p->step ? p->step / 12 : more / 30;
        c->base -= go;
        for (int i = 0; i < FGA_SEEN; i++) c->spare[i] = c->spare[i] > go ? c->spare[i] - go : 0;
    }
    for (int i = 0; i < p->count; i++) due[i] = c->base + p->when[i];
    c->base += p->dt;
}

// The screen's own refreshes, from when pictures were seen on it. One that is asked for close to the edge between two goes to
// either, by chance: 25 ms and then 8, though they were asked for evenly. So each is asked for in the middle between two, and
// the clock above may move by a refresh before a step is another length. For targets the refresh rate is a multiple of,
// on a screen whose refreshes are regular. A window filling a screen of variable refresh is shown when it is asked for: there
// this would only move pictures. It is told by a picture off the refreshes seen until then, and then left alone, each time longer.
#define FGA_REGULAR 60
typedef struct { double at, refresh; int steady, off, again; } FGAScreen; // at: the last one seen
static void fga_screen_seen(FGAScreen *s, double shown, double refresh)
{
    if (!(shown > 0) || !(refresh > 0)) return;
    const double n = (shown - s->at) / refresh;
    if (s->refresh != refresh) *s = (FGAScreen){0};
    else if (fabs(n) > 1000) s->steady = 0;
    else if (fabs(n - round(n)) > 0.08) {
        if (s->steady >= FGA_REGULAR) s->off = s->again = !s->again ? 2000 : s->again < 100000 ? 2 * s->again : s->again;
        s->steady = 0;
    } else if (s->off > 0) s->off--;
    else if (s->steady < 1000) s->steady++;
    s->at = shown; s->refresh = refresh;
}
static double fga_snap(const FGAScreen *s, double *last, double step, double due)
{
    const double many = s->refresh > 0 ? step / s->refresh : 0;
    if (s->steady < FGA_REGULAR || many < 0.98 || fabs(many - round(many)) > 0.02) { *last = 0; return due; }
    const double pos = (due - s->at) / s->refresh - 0.5, before = round((*last - s->at) / s->refresh - 0.5);
    double slot = before + round(many);
    if (!(*last > 0) || slot < pos - 0.05 || slot > pos + 1.4) slot = ceil(pos - 0.05); // (sooner than due it would not be there in time)
    if (*last > 0 && slot <= before) slot = before + 1;
    return *last = s->at + (slot + 0.5) * s->refresh;
}
