// SPDX-License-Identifier: GPL-3.0-or-later
// With no frame generation the window gets the title's picture straight from the texture the title drew it to, and that is one of two or three the title draws to in turn. The window's queue may be late with it: it
// waits until the screen gives a picture of the window back. If the title's queue is at that texture again by then, cleared or half drawn, that is what shows: at 30 pictures a second there is time enough, at 120
// there is not, and a video flashes. MetalFX has the title's queue wait for the present before (mtl4-fx.h), Redstone shows a copy of its own; without either nobody waited.
//
// Here it is counted, every 30 s in the log: how often the title's queue had begun with the next picture for a texture while the window still read the last one from it. That is the most it can have been: the title may
// draw to it only later in that picture. And WINMAC_PICTURE_GUARD=1 (off unless set) has the title's queue wait for that present, and for no other: the one that showed the texture which comes next, as the last ones
// tell. Where the window is in time that costs nothing.
#pragma once
#include <os/lock.h>
#include <stdatomic.h>

enum { TP_RING = 32, TP_TURNS = 4 };
struct tp_shown { u64 nr, texture, value; double read, began; int direct, judged; };   // value: what mtl4_disp_ev reaches when it was read; read: when the GPU was through with that; began: with the title's work for this picture
static struct tp_shown tp_ring[TP_RING];            // under tp_lock
static u64 tp_nr;
static _Atomic u64 tp_presented;                    // the title's work from here on is for the picture behind this one
static struct { int n, over; double most; } tp_all;
static os_unfair_lock tp_lock = OS_UNFAIR_LOCK_INIT;

static int tp_guards(void)
{
    static int on = -1;
    if (on < 0) { const char *e = getenv("WINMAC_PICTURE_GUARD"); on = e && !strcmp(e, "1"); }
    return on;
}
static struct tp_shown *tp_at(u64 nr) { struct tp_shown *const p = &tp_ring[nr % TP_RING]; return nr && p->nr == nr ? p : NULL; }
static void tp_judges(void)                         // tp_lock held
{
    for (u64 k = tp_nr > TP_RING - 6 ? tp_nr - (TP_RING - 6) : 1; k <= tp_nr; k++) {
        struct tp_shown *const p = tp_at(k), *was = NULL;
        if (!p || p->judged || !(p->began > 0)) continue;
        for (u64 b = k - 1; b && k - b <= TP_TURNS + 1 && !was; b--) { struct tp_shown *const q = tp_at(b); if (q && q->texture == p->texture) was = q; }
        if (!was || !was->direct) { p->judged = 1; continue; }
        if (!(was->read > 0)) continue;
        p->judged = 1;
        tp_all.n++;
        const double over = was->read - p->began;
        if (over > 0) { tp_all.over++; tp_all.most = fmax(tp_all.most, over); }
    }
}
// How many textures the title draws to in turn, by what it presented last. 0: that is not to be told yet.
static int tp_turns(void)
{
    for (int turns = 1; turns <= TP_TURNS; turns++) {
        int same = 1;
        for (int i = 0; i < turns && same; i++) {
            const struct tp_shown *const a = tp_at(tp_nr - (u64)i), *const b = tp_nr > (u64)(i + turns) ? tp_at(tp_nr - (u64)(i + turns)) : NULL;
            same = a && b && a->texture == b->texture;
        }
        if (same) return turns;
    }
    return 0;
}
// A picture of the title's is presented, on the presenting thread. `value`: see above. direct: the window reads the title's own texture. Returns the value that has to be reached before the title's queue may go on,
// 0: none.
static u64 tp_presents(u64 texture, u64 value, int direct, u64 *nr)
{
    u64 needs = 0;
    os_unfair_lock_lock(&tp_lock);
    struct tp_shown *const p = &tp_ring[++tp_nr % TP_RING];
    const double began = p->nr == tp_nr ? p->began : 0;             // its work may have told already (tp_works)
    *p = (struct tp_shown){ .nr = tp_nr, .texture = texture, .value = value, .direct = direct, .began = began };
    *nr = tp_nr;
    const int turns = tp_turns();
    // The next one is drawn to the texture that is `turns` presents behind it. Not known: then to any but the last, so all but the last have to be through.
    const u64 next = turns ? tp_nr + 1 - (u64)turns : tp_nr - 1;
    const struct tp_shown *const q = tp_at(next);
    if (q && q->direct) needs = q->value;
    tp_judges();
    os_unfair_lock_unlock(&tp_lock);
    atomic_store(&tp_presented, *nr);
    return needs;
}
// The window's order that read picture `nr` is over
static void tp_reads(u64 nr, double to)
{
    os_unfair_lock_lock(&tp_lock);
    struct tp_shown *const p = tp_at(nr);
    if (p) { if (to > 0) p->read = to; else p->direct = 0; }
    tp_judges();
    os_unfair_lock_unlock(&tp_lock);
}
// An order of the title's that was handed over behind present `behind` began then.
static void tp_works(u64 behind, double from)
{
    if (!(from > 0)) return;
    os_unfair_lock_lock(&tp_lock);
    struct tp_shown *const p = &tp_ring[(behind + 1) % TP_RING];
    if (p->nr < behind + 1) *p = (struct tp_shown){ .nr = behind + 1 };
    if (p->nr == behind + 1 && (!(p->began > 0) || from < p->began)) p->began = from;
    os_unfair_lock_unlock(&tp_lock);
}
// For the log. 0: there is nothing.
static int tp_line(char *to, size_t room)
{
    os_unfair_lock_lock(&tp_lock);
    const typeof(tp_all) s = tp_all;
    memset(&tp_all, 0, sizeof tp_all);
    os_unfair_lock_unlock(&tp_lock);
    to[0] = 0;
    if (s.n) snprintf(to, room, "%d pictures went to the window from the title's own texture: the title was at the next one for it already while %d of them were read, by %.2f ms at most%s", s.n, s.over, s.most * 1e3,
                      tp_guards() ? " (WINMAC_PICTURE_GUARD)" : "");
    return s.n;
}
