// SPDX-License-Identifier: GPL-3.0-or-later
// WINMAC_GPU_GAPS=1 (off unless set, for whoever looks for lost time): where the GPU has nothing to do. Every order the bridge gives to any of its queues is noted with the time it was handed over and the
// GPU's own times for it. Every five seconds the log says how long the GPU was at work for each picture of the title's (what runs side by side counts once), how long it stood, and ahead of which orders: how much of
// that they had not been handed over yet, which is the processor's doing, and how much they lay there and waited, for another queue or for macOS. And how long before the GPU is through with a picture the title is
// back from its present: that is the time it has to bring the next one's work. Plain C, one lock, nothing else while it is off.
// Two more lines tell what the title's threads stood at or did meanwhile (gg_ends) and how much of that was while the GPU stood, how late a sleeping thread was woken up, and the processor's time of every thread.
#pragma once
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <libproc.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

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
// What the title's threads stood at or were kept busy with, from when to when. Two of them may lie in one another: the order written lies in the present's lock.
enum { GG_SPANS = 16384, GG_NAMES = 16, GG_HOLES = 4096 };
struct gg_span { double from, to; const char *what; };
static struct gg_span gg_spans[GG_SPANS];
static struct gg_hole { double from, to; } gg_holes[GG_HOLES];       // when the GPU stood, of the last gg_look
static int gg_spans_n, gg_holes_n;
static double gg_late_all, gg_late_most;            // s a thread woke up later than it had asked for
static int gg_late_n;
static double gg_now(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) * 1e-9; }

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
    gg_holes_n = 0;
    const char *before = "";
    int back = 0;
    for (int i = 0; i < n; i++) {
        s->all += o[i].to - o[i].from;
        if (end > 0 && o[i].from > end + GG_LEAST) {
            const double stood = o[i].from - end, late = fmin(stood, fmax(0, o[i].sent - end));
            s->stood += stood;
            if (gg_holes_n < GG_HOLES) gg_holes[gg_holes_n++] = (struct gg_hole){ end, o[i].from };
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
// What the title did, and how much of it was while the GPU stood. `x`: in any order.
struct gg_name { const char *what; int n; double all, most, stood; };
static int gg_did(const struct gg_span *x, int n, struct gg_name *to)
{
    int names = 0;
    for (int i = 0; i < n; i++) {
        int k = 0;
        while (k < names && strcmp(to[k].what, x[i].what)) k++;
        if (k == GG_NAMES) continue;
        if (k == names) to[names++] = (struct gg_name){ .what = x[i].what };
        const double took = x[i].to - x[i].from;
        to[k].n++;
        to[k].all += took;
        to[k].most = fmax(to[k].most, took);
        int low = 0, high = gg_holes_n;             // the first one that ends behind its beginning
        while (low < high) { const int m = (low + high) / 2; if (gg_holes[m].to <= x[i].from) low = m + 1; else high = m; }
        for (; low < gg_holes_n && gg_holes[low].from < x[i].to; low++) to[k].stood += fmin(x[i].to, gg_holes[low].to) - fmax(x[i].from, gg_holes[low].from);
    }
    return names;
}
static void gg_say_did(int until_n, int pictures)
{
    struct gg_name name[GG_NAMES];
    const int names = gg_did(gg_spans, until_n, name);
    const double c = pictures ? 1e3 / pictures : 0;
    char line[1800];
    int at = snprintf(line, sizeof line, "winmac_metal: GPU gaps, the title, ms a picture:");
    for (int i = 0; i < names && at < (int)sizeof line - 200; i++)
        at += snprintf(line + at, sizeof line - (size_t)at, "%s %s %.2f (%.1f times, %.1f at most; %.2f while the GPU stood)", i ? ";" : "", name[i].what, name[i].all * c, (double)name[i].n / (pictures ?: 1), name[i].most * 1e3, name[i].stood * c);
    if (gg_late_n) snprintf(line + at, sizeof line - (size_t)at, "%s woken up late by %.2f ms, %.2f at most (%d times)", names ? ";" : "", gg_late_all * 1e3 / gg_late_n, gg_late_most * 1e3, gg_late_n);
    gg_late_all = gg_late_most = 0;
    gg_late_n = 0;
    fprintf(stderr, "%s\n", line);
}
// The processor's time of each thread of this process since the last report, those of one name together, and how long all of them were ready to run and had to wait for a core.
struct gg_thread { uint64_t id; double used; };
static void gg_say_threads(double seconds, int pictures)
{
    enum { MOST = 1024, KINDS = 128 };
    static struct gg_thread before[MOST], now[MOST];    // one report at a time (gg_telling)
    static struct { char name[MAXTHREADNAMESIZE]; double used; int n; } kind[KINDS];
    static int before_n;
    static double cpu_before, ready_before;
    thread_act_array_t all = NULL;
    mach_msg_type_number_t n = 0;
    if (task_threads(mach_task_self(), &all, &n) != KERN_SUCCESS) return;
    int kinds = 0, now_n = 0;
    double sum = 0;
    for (mach_msg_type_number_t i = 0; i < n; i++) {
        thread_identifier_info_data_t id;
        thread_extended_info_data_t is;
        mach_msg_type_number_t a = THREAD_IDENTIFIER_INFO_COUNT, b = THREAD_EXTENDED_INFO_COUNT;
        const int good = thread_info(all[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&id, &a) == KERN_SUCCESS && thread_info(all[i], THREAD_EXTENDED_INFO, (thread_info_t)&is, &b) == KERN_SUCCESS;
        mach_port_deallocate(mach_task_self(), all[i]);
        if (!good || now_n == MOST) continue;
        const double used = (double)(is.pth_user_time + is.pth_system_time) * 1e-9;
        double since = used;
        for (int j = 0; j < before_n; j++) if (before[j].id == id.thread_id) { since = used - before[j].used; break; }
        now[now_n++] = (struct gg_thread){ id.thread_id, used };
        const char *name = is.pth_name[0] ? is.pth_name : "(no name)";
        int k = 0;
        while (k < kinds && strcmp(kind[k].name, name)) k++;
        if (k == KINDS) continue;
        if (k == kinds) { snprintf(kind[k].name, sizeof kind[k].name, "%s", name); kind[k].used = 0; kind[k].n = 0; kinds++; }
        kind[k].used += since;
        kind[k].n++;
        sum += since;
    }
    vm_deallocate(mach_task_self(), (vm_address_t)all, n * sizeof *all);
    memcpy(before, now, (size_t)now_n * sizeof *now);
    const int first = !before_n;
    before_n = now_n;
    struct rusage_info_v4 r;
    double waited = -1;
    if (!proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&r)) {
        mach_timebase_info_data_t base;
        mach_timebase_info(&base);
        const double tick = 1e-9 * base.numer / base.denom, cpu = (double)(r.ri_user_time + r.ri_system_time) * tick, ready = (double)r.ri_runnable_time * tick;
        waited = ready - ready_before - (cpu - cpu_before);
        cpu_before = cpu;
        ready_before = ready;
    }
    if (first) return;                              // all since the start is of no use
    const double c = pictures ? 1e3 / pictures : 0;
    char line[1800];
    int at = snprintf(line, sizeof line, "winmac_metal: GPU gaps, the processor (%.0f s), ms a picture: %.1f in all, %.1f ready and waiting for a core;", seconds, sum * c, waited * c);
    for (int i = 0; i < 22 && at < (int)sizeof line - 110; i++) {
        int most = -1;
        for (int k = 0; k < kinds; k++) if (kind[k].used > 0 && (most < 0 || kind[k].used > kind[most].used)) most = k;
        if (most < 0) break;
        at += snprintf(line + at, sizeof line - (size_t)at, "%s %.60s %.2f", i ? "," : "", kind[most].name, kind[most].used * c);
        if (kind[most].n > 1) at += snprintf(line + at, sizeof line - (size_t)at, " (%d)", kind[most].n);
        kind[most].used = 0;
    }
    fprintf(stderr, "%s\n", line);
}
// A thread of the title's stood at something, or worked at it, until now. The beginning is gg_begins'.
static double gg_begins(void) { return gg_on() ? gg_now() : 0; }
static void gg_ends(const char *what, double from)
{
    if (!gg_on() || !(from > 0)) return;
    const double now = gg_now();
    os_unfair_lock_lock(&gg_lock);
    if (gg_spans_n < GG_SPANS) gg_spans[gg_spans_n++] = (struct gg_span){ from, now, what };
    os_unfair_lock_unlock(&gg_lock);
}
// A thread asked to be woken up at `at`, and is awake now.
static void gg_woken(double at)
{
    if (!gg_on()) return;
    const double late = gg_now() - at;
    os_unfair_lock_lock(&gg_lock);
    gg_late_n++;
    gg_late_all += fmax(0, late);
    gg_late_most = fmax(gg_late_most, late);
    os_unfair_lock_unlock(&gg_lock);
}
// An order is over. `sent`: when it was handed over, `from`, `to`: the GPU's times (s). On any thread.
static void gg_note(const char *what, double sent, double from, double to)
{
    if (!gg_on() || !(from > 0) || !(to >= from)) return;
    static struct gg_order ready[GG_ORDERS];        // under the lock, too large for a stack
    static _Atomic int gg_telling;
    int pictures = -1;
    double seconds = 0;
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
        // The spans up to there; the few that are not over yet come with the next report.
        static struct gg_span kept[GG_SPANS];
        int of = 0, later = 0;
        for (int i = 0; i < gg_spans_n; i++) if (gg_spans[i].from < until) gg_spans[of++] = gg_spans[i]; else kept[later++] = gg_spans[i];
        gg_say_did(of, s.pictures);
        memcpy(gg_spans, kept, (size_t)later * sizeof *kept);
        gg_spans_n = later;
        pictures = s.pictures;
        static double at;
        const double now = gg_now();
        seconds = at > 0 ? now - at : GG_EVERY;
        at = now;
    }
    os_unfair_lock_unlock(&gg_lock);
    // Not under the lock: it asks macOS about every thread.
    if (pictures >= 0 && !atomic_exchange(&gg_telling, 1)) {
        gg_say_threads(seconds, (int)(pictures * seconds / GG_EVERY + 0.5));
        atomic_store(&gg_telling, 0);
    }
}
// The title has something to draw to, or nothing, and goes on.
static void gg_back(double now)
{
    if (!gg_on()) return;
    os_unfair_lock_lock(&gg_lock);
    if (gg_backs_n < GG_BACKS) gg_backs[gg_backs_n++] = now;
    os_unfair_lock_unlock(&gg_lock);
}
