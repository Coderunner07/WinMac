#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# tools/metal/bridge/title-pictures.h by numbers: a title that draws to one, two or three textures in turn, and a window that reads them late. What counts as drawn over, and which present the title has to wait for so that
# nothing is, and no more than that. No GPU.
set -eu
REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/winmac-title-pictures.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/test.c" <<'C'
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef unsigned long long u64;
#include "title-pictures.h"
#define IS(x, ...) do { if (!(x)) { printf("title-pictures: not so (line %d, %s) ", __LINE__, #x); printf("" __VA_ARGS__); printf("\n"); return 1; } } while (0)
struct run { int n, over; double most, rate; };
// Two hundred pictures of a title that takes `takes` for each and draws to `turns` textures in turn; the window is through with one `late` behind its present. guard: its queue waits as it is told.
static struct run plays(int turns, double takes, double late, int guard)
{
    memset(tp_ring, 0, sizeof tp_ring); memset(&tp_all, 0, sizeof tp_all); tp_nr = 0; tp_presented = 0;
    static double through[400];                     // by value
    double chip = 1, from = 0;
    for (int k = 1; k <= 200; k++) {
        const double began = chip;
        if (k == 20) from = began;                  // it is known by then how many textures there are
        tp_works((u64)k - 1, began);
        tp_works((u64)k - 1, began + takes / 2);
        chip = began + takes;
        u64 nr;
        const u64 needs = tp_presents(100 + (u64)(k % turns), (u64)k, 1, &nr);
        through[k] = chip + late;
        if (guard && needs) chip = fmax(chip, through[needs]);
        tp_reads(nr, through[k]);
    }
    return (struct run){ tp_all.n, tp_all.over, tp_all.most, 181 / (chip - from) };
}
int main(void)
{
    // At 120 a second and 10 ms late the title is at the next picture of two already, at 30 it is not, and with three textures only where the window is later still.
    struct run a = plays(2, 1 / 120., .010, 0), b = plays(2, 1 / 30., .010, 0), c = plays(3, 1 / 120., .010, 0), d = plays(3, 1 / 120., .020, 0), e = plays(1, 1 / 30., .002, 0);
    IS(a.n > 190 && a.over == a.n && fabs(a.most - (.010 - 1 / 120.)) < 1e-9, "%d of %d, %.4f", a.over, a.n, a.most);
    IS(b.n > 190 && !b.over && !c.over && d.over == d.n && e.over == e.n);
    for (int turns = 1; turns <= 4; turns++) for (int fast = 0; fast < 2; fast++) for (int late = 0; late < 40; late += 3) {
        const double takes = fast ? 1 / 120. : 1 / 30., by = late * 1e-3;
        const struct run g = plays(turns, takes, by, 1), n = plays(turns, takes, by, 0);
        IS(g.n > 190 && g.over <= 3, "%d textures, %d ms late: %d of %d drawn over all the same", turns, late, g.over, g.n);       // the first few: how many there are is not known yet
        // It waits for no more than it has to: as long as the window is in time for the next one the title is as fast as without.
        if (by < takes * (turns - 1)) IS(g.rate > n.rate * .98, "%d textures, %d ms late: %.1f a second and not %.1f", turns, late, g.rate, n.rate);
    }
    // One that was shown from a copy, or whose order failed, is nothing to wait for
    memset(tp_ring, 0, sizeof tp_ring); tp_nr = 0;
    u64 nr;
    for (int k = 1; k <= 6; k++) IS(!tp_presents(100 + (u64)(k & 1), (u64)k, 0, &nr));
    char line[400];
    plays(2, 1 / 120., .010, 0);
    IS(tp_line(line, sizeof line) > 190 && strstr(line, "from the title's own texture") && !tp_line(line, sizeof line));
    puts("title-pictures: PASS");
    return 0;
}
C
/usr/bin/clang -O1 -Wall -Wno-unused-function -Werror -I"$REPO/tools/metal/bridge" "$TMP/test.c" -o "$TMP/test"
"$TMP/test"
