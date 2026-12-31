// SPDX-License-Identifier: GPL-3.0-or-later
// WINMAC_GPU_GAPS=1 (off unless set, for whoever looks for lost time): where the GPU has nothing to do. Every order the bridge gives to any of its queues is noted with the time it was handed over and the
// GPU's own times for it. Every five seconds the log says how long the GPU was at work for each picture of the title's (what runs side by side counts once), how long it stood, and ahead of which orders: how much of
// that they had not been handed over yet, which is the processor's doing, and how much they lay there and waited, for another queue or for macOS. And how long before the GPU is through with a picture the title is
// back from its present: that is the time it has to bring the next one's work. Plain C, one lock, nothing else while it is off.
#pragma once
#include <math.h>
#include <os/lock.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { GG_ORDERS = 8192, GG_KINDS = 24, GG_BACKS = 512 };
#define GG_EVERY 5.0                                // s between two reports
#define GG_REST 0.4                                 // s until an order's report is surely in
#define GG_LEAST 0.00002                            // s: less than that is no gap
struct gg_order { double from, to, sent; const char *what; };
static struct gg_order gg_orders[GG_ORDERS];
static double gg_backs[GG_BACKS];                   // when the title was back from its presents
static int gg_n, gg_backs_n;
static double gg_told;
static os_unfair_lock gg_lock = OS_UNFAIR_LOCK_INIT;

static int gg_on(void)
{
    static int on = -1;
    if (on < 0) { const char *e = getenv("WINMAC_GPU_GAPS"); on = e && !strcmp(e, "1"); }
    return on;
}
static int gg_sooner(const void *a, const void *b) { const double x = ((const struct gg_order *)a)->from, y = ((const struct gg_order *)b)->from; return x < y ? -1 : x > y; }

struct gg_kind { const char *before, *what; int n; double late, waits; };
struct gg_sum { double busy, all, stood, lead; int pictures, leads, kinds; struct gg_kind kind[GG_KINDS]; };
// `o`: sorted by when the GPU began. `picture`: whether an order is the first behind the title's own work of a picture. Without a lock, and no clock: the test has its own numbers.
static void gg_look(const struct gg_order *o, int n, const double *backs, int backs_n, struct gg_sum *s)
{
    memset(s, 0, sizeof *s);
    double end = 0, last_picture = 0, generated = 0;
    const char *before = "";
    int back = 0;
    for (int i = 0; i < n; i++) {
        s->all += o[i].to - o[i].from;
        if (end > 0 && o[i].from > end + GG_LEAST) {
            const double stood = o[i].from - end, late = fmin(stood, fmax(0, o[i].sent - end));
            s->stood += stood;
            int k = 0;
            while (k < s->kinds && (strcmp(s->kind[k].before, before) || strcmp(s->kind[k].what, o[i].what))) k++;
            if (k == s->kinds && k < GG_KINDS) s->kind[s->kinds++] = (struct gg_kind){ .before = before, .what = o[i].what };
            if (k < GG_KINDS) { s->kind[k].n++; s->kind[k].late += late; s->kind[k].waits += stood - late; }
        }
        s->busy += fmax(0, o[i].to - fmax(end, o[i].from));
        if (o[i].to > end) { end = o[i].to; before = o[i].what; }
        // With frame generation that is its order, and the present itself may be much later.
        const int generates = !strncmp(o[i].what, "frame generation", 16);
        if (generates) generated = o[i].from;
        if (generates || (!strcmp(o[i].what, "present") && !(generated > 0 && o[i].from - generated < 0.3))) {
            // The first of several of one picture: the others follow at once, a picture takes longer than that.
            if (last_picture > 0 && o[i].from - last_picture < 0.012) continue;
            last_picture = o[i].from;
            s->pictures++;
            double r = 0;
            while (back < backs_n && backs[back] < o[i].from) r = backs[back++];
            if (r > 0 && o[i].from - r < 0.2) { s->lead += o[i].from - r; s->leads++; }
        }
    }
}
static void gg_say(const struct gg_sum *s, double seconds)
{
    const double c = s->pictures ? 1e3 / s->pictures : 0;
    char line[1600];
    int at = snprintf(line, sizeof line, "winmac_metal: GPU gaps (%.0f s, %d pictures): a picture has %.2f ms, the GPU works for %.2f (%.2f with what runs side by side) and stands for %.2f; the title is back %.1f ms before it is through with a picture",
                      seconds, s->pictures, seconds * c, s->busy * c, s->all * c, s->stood * c, s->leads ? s->lead * 1e3 / s->leads : 0.0);
    char used[GG_KINDS] = { 0 };
    for (int i = 0; i < 10; i++) {
        int most = -1;
        for (int k = 0; k < s->kinds; k++) if (!used[k] && (most < 0 || s->kind[k].late + s->kind[k].waits > s->kind[most].late + s->kind[most].waits)) most = k;
        if (most < 0) break;
        used[most] = 1;
        const struct gg_kind *k = &s->kind[most];
        if ((k->late + k->waits) * c < 0.02 || at > (int)sizeof line - 160) break;
        at += snprintf(line + at, sizeof line - (size_t)at, "%s %s -> %s %.2f ms (%.2f not handed over yet, %.2f it lay there; %.1f times)", i ? ";" : ". Ahead of:", k->before, k->what, (k->late + k->waits) * c, k->late * c, k->waits * c,
                       (double)k->n / (s->pictures ?: 1));
    }
    fprintf(stderr, "%s\n", line);
}
// An order is over. `sent`: when it was handed over, `from`, `to`: the GPU's times (s). On any thread.
static void gg_note(const char *what, double sent, double from, double to)
{
    if (!gg_on() || !(from > 0) || !(to >= from)) return;
    static struct gg_order ready[GG_ORDERS];        // under the lock, too large for a stack
    os_unfair_lock_lock(&gg_lock);
    if (gg_n < GG_ORDERS) gg_orders[gg_n++] = (struct gg_order){ from, to, sent, what };
    if (!gg_told) gg_told = to;
    if (to - gg_told >= GG_EVERY + GG_REST) {
        const double until = gg_told + GG_EVERY;
        int n = 0, rest = 0, backs = 0;
        for (int i = 0; i < gg_n; i++) if (gg_orders[i].from < until) ready[n++] = gg_orders[i]; else gg_orders[rest++] = gg_orders[i];
        gg_n = rest;
        qsort(ready, (size_t)n, sizeof *ready, gg_sooner);
        while (backs < gg_backs_n && gg_backs[backs] < until) backs++;
        static struct gg_sum s;
        gg_look(ready, n, gg_backs, backs, &s);
        memmove(gg_backs, gg_backs + backs, (size_t)(gg_backs_n - backs) * sizeof *gg_backs);
        gg_backs_n -= backs;
        gg_told = until;
        gg_say(&s, GG_EVERY);
    }
    os_unfair_lock_unlock(&gg_lock);
}
// The title has something to draw to, or nothing, and goes on.
static void gg_back(double now)
{
    if (!gg_on()) return;
    os_unfair_lock_lock(&gg_lock);
    if (gg_backs_n < GG_BACKS) gg_backs[gg_backs_n++] = now;
    os_unfair_lock_unlock(&gg_lock);
}
