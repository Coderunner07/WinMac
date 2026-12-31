// SPDX-License-Identifier: GPL-3.0-or-later
// Who makes the next picture in between where AMD Redstone was chosen: Redstone, or MetalFX in its place. Plain C, so that
// tools/macos/tests/redstone-choice.sh can try it without a game.
//
// Redstone makes none while it is still being made for a size, and none of a size its files do not have; and on a slower chip its pictures
// may come too late again and again. MetalFX makes them then, so frame generation goes on whatever happens. Another size is asked for anew,
// for the title's picture can change while it runs. Every change costs a history: a title that goes to and fro between two sizes keeps
// MetalFX in the end, and a break behind late pictures is twice as long each time it comes again soon.
#pragma once
#include <os/lock.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

struct rs_size { uint64_t format, w, h, in_w, in_h; };      // a picture: what it is kept in, shown and rendered at
enum { RS_METALFX = 1, RS_REDSTONE = 2 };
enum { RS_WELL, RS_TOO_LATE, RS_WAS_LOST };                 // how a picture went
enum { RS_IS_PREPARED, RS_IS_AT_IT, RS_IS_REFUSED, RS_IS_RESTING, RS_IS_GIVEN_UP };      // how things stand with Redstone, for the menu (fg-maker.h)
enum { RS_BACK = 8, RS_ROW = 5, RS_LOOKS = 60, RS_MANY = 20, RS_LOSSES = 3 };
#define RS_REST 5.0
#define RS_LONGEST 300.0
struct rs_choice {
    os_unfair_lock lock;
    int wanted;                         // the player chose it
    int makes;                          // who makes the next one
    int stands;                         // and why
    int waits, refused, back, made;     // it is being made; it refused `no_of`; how often it got the pictures back behind that; it had them already
    struct rs_size no_of;
    uint64_t looks; int row, losses;    // which of the last ones were late, how many in a row; how many were refused, or lost by the GPU
    double again, rests, since;         // when to try once more (0: it is not resting), how long that break was, since when it goes
};
#define RS_CHOICE_INIT { .lock = OS_UNFAIR_LOCK_INIT, .makes = RS_METALFX }

static void rs_choose(struct rs_choice *c, int wanted)
{
    os_unfair_lock_lock(&c->lock);
    if (c->wanted != wanted) {
        const os_unfair_lock held = c->lock;
        *c = (struct rs_choice){ .lock = held, .wanted = wanted, .makes = RS_METALFX };
    }
    os_unfair_lock_unlock(&c->lock);
}
// With every picture. `ready`: what redstone_ready says of this size, `why` what it says to a no. `line`: what the log is to be told, or "".
static int rs_next(struct rs_choice *c, double now, struct rs_size of, int ready, const char *why, char *line, size_t room)
{
    line[0] = 0;
    os_unfair_lock_lock(&c->lock);
    const int before = c->makes;
    int makes = RS_METALFX;
    if (!c->wanted) { }
    else if (c->losses >= RS_LOSSES) c->stands = RS_IS_GIVEN_UP;
    else if (now < c->again) c->stands = RS_IS_RESTING;
    else if (ready < 0) {
        if (!c->refused || memcmp(&c->no_of, &of, sizeof of))
            snprintf(line, room, "MetalFX makes the pictures in between in place of AMD Redstone: %s", why);
        c->refused = 1;
        c->no_of = of;
        c->stands = RS_IS_REFUSED;
    } else if (!ready) {
        c->stands = RS_IS_PREPARED;
        if (!c->waits++) snprintf(line, room, "MetalFX makes the pictures in between until AMD Redstone is ready");
    } else if (before == RS_REDSTONE) makes = RS_REDSTONE;
    else if (c->back < RS_BACK) {
        makes = RS_REDSTONE;
        snprintf(line, room, "AMD Redstone makes the pictures in between%s", c->made || c->again > 0 ? " again" : "");
        c->made = 1;
        c->back += c->refused;                      // being made anew, as behind a film without HDR, is no reason to leave it be
        c->refused = 0;
        c->again = 0;
        c->since = now;
        c->looks = 0;
        c->row = 0;
    } else c->stands = RS_IS_GIVEN_UP;
    if (makes == RS_REDSTONE) c->stands = RS_IS_AT_IT;
    c->makes = makes;
    os_unfair_lock_unlock(&c->lock);
    return makes;
}
// How one of Redstone's went.
static void rs_went(struct rs_choice *c, double now, int how, char *line, size_t room)
{
    line[0] = 0;
    os_unfair_lock_lock(&c->lock);
    if (how == RS_WAS_LOST && ++c->losses >= RS_LOSSES) {
        c->makes = RS_METALFX;
        c->stands = RS_IS_GIVEN_UP;
        snprintf(line, room, "MetalFX makes the pictures in between from here on: %d of AMD Redstone were refused or lost", c->losses);
    } else if (how != RS_WAS_LOST && c->makes == RS_REDSTONE) {
        c->looks = (c->looks << 1 | (how == RS_TOO_LATE)) & ((1ull << RS_LOOKS) - 1);
        c->row = how == RS_TOO_LATE ? c->row + 1 : 0;
        const int many = __builtin_popcountll(c->looks);
        if (c->row >= RS_ROW || many > RS_MANY) {
            if (now - c->since > 10 * c->rests) c->rests = 0;
            c->rests = c->rests > 0 ? (2 * c->rests < RS_LONGEST ? 2 * c->rests : RS_LONGEST) : RS_REST;
            c->again = now + c->rests;
            c->makes = RS_METALFX;
            c->stands = RS_IS_RESTING;
            snprintf(line, room, "MetalFX makes the pictures in between for %.0f s: %d of the last %d of AMD Redstone came too late", c->rests, many, RS_LOOKS);
        }
    }
    os_unfair_lock_unlock(&c->lock);
}
static int rs_makes(struct rs_choice *c)
{
    os_unfair_lock_lock(&c->lock);
    const int makes = c->wanted && c->makes == RS_REDSTONE;
    os_unfair_lock_unlock(&c->lock);
    return makes;
}
static int rs_stands(struct rs_choice *c)
{
    os_unfair_lock_lock(&c->lock);
    const int stands = c->stands;
    os_unfair_lock_unlock(&c->lock);
    return stands;
}
