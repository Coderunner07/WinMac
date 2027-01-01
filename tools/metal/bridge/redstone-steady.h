// SPDX-License-Identifier: GPL-3.0-or-later
// WINMAC_METALFX_FG_TARGET with AMD Redstone: so many pictures a second, evenly, whatever the title makes. Plain C, so that tools/macos/tests/redstone-steady.sh can try it without a screen.
//
// The usual plan (redstone-pacing.h) goes from one real picture to the next and puts the made ones between them. Here the times come first: one every `step`, and each picture is made for exactly its own time between the
// two real ones. A real one shows by itself only where its time is that of a step (FGA_NEAR); else the made one nearest to it stands for it, and it is used for making pictures and not shown. Which times fall into a pair, and
// when each is due, is worked out by the same clock as for MetalFX's pictures (fg-triple-clock.h). There a picture is drawn when it is planned; here the networks are still to come, so the clock is told when they
// are expected to be done, and that is later by what such a guess was lately wrong by.
#pragma once
#include "fg-triple-clock.h"
#include "redstone-pacing.h"

#define STEADY_FORGETS 0.985    // with each pair the clock forgets that much of the worst guess
#define STEADY_WRONG 0.012      // s: a guess that was wrong by more is not the rule
#define STEADY_LAST 0.004       // s: a made picture that the window does not have so long before the next one is due is left out

typedef struct {
    FGAGrid grid; FGAClock clock; FGAScreen screen; FGAPlan plan;
    double asked;               // fga_snap's: when the last one was asked for
    double before;              // when the title called the last present
    double wrong;               // so much later than expected the pairs were done of late
    double end;                 // when the last picture of the last pair is due
    int made;                   // so many pictures are made for this pair: one at the least, for the network has to see every picture of the title's
    // For the log
    struct { double since, last, step, uneven; int shown, made, real, unseen, late, pairs; } told;
} FGSteady;

static void steady_anew(FGSteady *s) { s->grid.left = s->grid.owed = 0; s->clock = (FGAClock){0}; s->asked = s->end = 0; }

// Ahead of asking for something to draw to. `title`: how long its picture lasts as the title says (0: not known). `whole`: there is one before it to make pictures with. Returns for how many made ones.
static int steady_next(FGSteady *s, double title, double now, int whole, int fps, double least)
{
    const double wall = now - s->before, step = fmax(1.0 / fps, least);
    s->before = now;
    if (!whole || wall > 0.25) steady_anew(s);
    fga_grid(&s->grid, title, wall, step, &s->plan);
    FGAPlan *const p = &s->plan;
    if (p->count - p->real > PLAN_ROOM) {           // more are due than there is room for: evenly over the pair then
        p->count = PLAN_ROOM + 1; p->real = 1; p->step = p->dt / p->count;
        for (int i = 0; i < p->count; i++) { p->at[i] = (i + 1.0) / p->count; p->when[i] = p->at[i] * p->dt; }
        s->grid.left = step;
    }
    return s->made = p->count > p->real ? p->count - p->real : 1;
}

// The plan of this pair. It is expected to be done at `ready`.
static void steady_pair(FGSteady *s, FGPair *p, double ready)
{
    const FGAPlan *const g = &s->plan;
    double due[FGA_MOST] = {0};
    const int n = g->count - g->real;
    p->guess = ready;
    fga_due(&s->clock, ready + s->wrong, g, due);
    for (int i = 0; i < g->count; i++) due[i] = fga_snap(&s->screen, &s->asked, g->step, due[i]);
    p->planned = p->row = 1;
    p->quick = 0;
    p->step = p->shift = 0;                         // asked for at that very time: the clock has its own way with the screen's steps
    p->many = n > 1 ? n : 2;
    p->n = n;
    p->unseen = !g->real;
    for (int i = 0; i < n; i++) {
        p->at[i] = due[i];
        p->part[i] = fabs(g->at[i] - 0.5) < 0.03 ? 0.5 : fmin(fmax(g->at[i], 0.08), 0.92);      // the one in the middle is there already
    }
    const double last = n ? due[n - 1] : s->end;
    // One that is not shown has a place in the line all the same, between the last one that is and the next.
    p->real = g->real ? due[n] : last > 0 ? last + 0.4 * g->step : ready;
    p->made = n ? due[0] : p->real;
    s->end = g->count ? due[g->count - 1] : last;
}
// Until when the window has to have made picture `i`.
static double steady_last(const FGPair *p, int i, double step) { return (i + 1 < p->n ? p->at[i + 1] : p->unseen ? p->at[i] + step : p->real) - STEADY_LAST; }

// The pair was done at `ready` (0: it was lost).
static void steady_done(FGSteady *s, const FGPair *p, double ready)
{
    s->wrong *= STEADY_FORGETS;
    if (ready > 0 && p->guess > 0) s->wrong = fmax(s->wrong, fmin(ready - p->guess, STEADY_WRONG));
}
// A picture was on the screen at `time` (0: it was left out). `real`: the title's own.
static void steady_shown(FGSteady *s, const FGPair *p, int real, double time, double least)
{
    if (!(time > 0)) { if (!real) s->told.late++; else if (p->unseen) s->told.unseen++; return; }
    fga_screen_seen(&s->screen, time, least);
    if (!s->told.since) s->told.since = time;
    const double step = time - s->told.last;
    if (s->told.last > 0 && step > 0 && step < 0.25) {
        s->told.shown++;
        if (s->told.step > 0) s->told.uneven += fabs(step - s->told.step);
        s->told.step = step;
    } else s->told.step = 0;
    s->told.last = time;
    if (real) s->told.real++; else s->told.made++;
}
// Every 30 s, for the log: 1, and `line` is written.
static int steady_tells(FGSteady *s, char *line, size_t room)
{
    const double over = s->told.last - s->told.since;
    if (!(over >= 30) || !s->told.shown) return 0;
    snprintf(line, room, "%.1f pictures a second on the screen (%.0f s), %.1f ms from one step to the next; %d made and %d of the title's own shown, %d of its own only used for making others, %d made ones left out; done up to %.1f ms later than expected",
             s->told.shown / over, over, s->told.uneven * 1e3 / s->told.shown, s->told.made, s->told.real, s->told.unseen, s->told.late, s->wrong * 1e3);
    const double last = s->told.last;
    memset(&s->told, 0, sizeof s->told);
    s->told.since = s->told.last = last;
    return 1;
}
