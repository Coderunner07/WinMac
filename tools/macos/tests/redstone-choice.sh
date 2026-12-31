#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Who makes the pictures in between where AMD Redstone was chosen (tools/metal/bridge/redstone-choice.h). No GPU.
set -eu
REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/winmac-redstone-choice.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/test.c" <<'C'
#include "redstone-choice.h"
#include <assert.h>
static char line[400];
static const struct rs_size hd = { 80, 1920, 1080, 1280, 720 }, odd = { 80, 1900, 1000, 1200, 700 };
#define NEXT(now, size, ready) rs_next(&c, now, size, ready, "no steps for it", line, sizeof line)
#define WENT(now, how) rs_went(&c, now, how, line, sizeof line)
int main(void)
{
    struct rs_choice c = RS_CHOICE_INIT;
    // Not chosen: MetalFX, and not a word.
    assert(NEXT(1, hd, 1) == RS_METALFX && !line[0] && !rs_makes(&c));
    rs_choose(&c, 1);
    assert(rs_stands(&c) == RS_IS_PREPARED);        // before the first picture as well
    // MetalFX until it is ready, said once.
    assert(NEXT(2, hd, 0) == RS_METALFX && strstr(line, "until AMD Redstone is ready"));
    assert(NEXT(3, hd, 0) == RS_METALFX && !line[0]);
    assert(NEXT(4, hd, 1) == RS_REDSTONE && strstr(line, "AMD Redstone makes") && !strstr(line, "again") && rs_makes(&c) && rs_stands(&c) == RS_IS_AT_IT);
    assert(NEXT(5, hd, 1) == RS_REDSTONE && !line[0]);
    // Another size it has no steps for: MetalFX at once, said once a size; and it gets the pictures back.
    assert(NEXT(6, odd, -1) == RS_METALFX && strstr(line, "no steps for it") && rs_stands(&c) == RS_IS_REFUSED);
    assert(NEXT(7, odd, -1) == RS_METALFX && !line[0]);
    assert(NEXT(8, hd, 1) == RS_REDSTONE && strstr(line, "again"));
    // To and fro: MetalFX keeps them in the end.
    int got = 0;
    for (int i = 0; i < 30; i++) { NEXT(10 + i, odd, -1); got += NEXT(10.5 + i, hd, 1) == RS_REDSTONE; }
    assert(got == RS_BACK - 1 && !rs_makes(&c) && rs_stands(&c) == RS_IS_GIVEN_UP);
    // Made anew again and again, as with films without HDR between: that never costs it the pictures.
    rs_choose(&c, 0); rs_choose(&c, 1);
    for (int i = 0; i < 40; i++) { assert(NEXT(60 + i, hd, 0) == RS_METALFX); assert(NEXT(60.5 + i, hd, 1) == RS_REDSTONE); }
    // Chosen anew, late ones: single ones do nothing, five in a row give it a rest, twice as long when it comes again soon.
    rs_choose(&c, 0); rs_choose(&c, 1);
    assert(NEXT(100, hd, 1) == RS_REDSTONE);
    for (int i = 0; i < 200; i++) { WENT(100 + i * 0.03, i % 10 ? RS_WELL : RS_TOO_LATE); assert(!line[0]); }
    for (int i = 0; i < 4; i++) { WENT(107, RS_TOO_LATE); assert(!line[0]); }
    WENT(107, RS_TOO_LATE);
    assert(strstr(line, "for 5 s") && !rs_makes(&c) && rs_stands(&c) == RS_IS_RESTING && NEXT(111, hd, 1) == RS_METALFX && !line[0]);
    assert(NEXT(112.1, hd, 1) == RS_REDSTONE && strstr(line, "again"));
    for (int i = 0; i < 5; i++) WENT(113, RS_TOO_LATE);
    assert(strstr(line, "for 10 s") && NEXT(122, hd, 1) == RS_METALFX && NEXT(123.1, hd, 1) == RS_REDSTONE);
    // Well for long enough: the next break is a short one again.
    for (int i = 0; i < 5; i++) WENT(300, RS_TOO_LATE);
    assert(strstr(line, "for 5 s"));
    // A third of them late, never five in a row.
    assert(NEXT(400, hd, 1) == RS_REDSTONE);
    int rests = 0;
    for (int i = 0; i < 90 && !rests; i++) { WENT(401, i % 2 ? RS_WELL : RS_TOO_LATE); rests = line[0] != 0; }
    assert(rests);
    // Lost orders: the third ends it for this run, until it is chosen anew.
    rs_choose(&c, 0); rs_choose(&c, 1);
    assert(NEXT(500, hd, 1) == RS_REDSTONE);
    WENT(501, RS_WAS_LOST); WENT(502, RS_WAS_LOST);
    assert(!line[0] && rs_makes(&c));
    WENT(503, RS_WAS_LOST);
    assert(strstr(line, "from here on") && !rs_makes(&c) && rs_stands(&c) == RS_IS_GIVEN_UP && NEXT(900, hd, 1) == RS_METALFX);
    rs_choose(&c, 1);                   // the same choice once more changes nothing
    assert(NEXT(901, hd, 1) == RS_METALFX);
    puts("redstone-choice: PASS");
    return 0;
}
C
/usr/bin/clang -O1 -Wall -Wno-unused-function -Werror -I"$REPO/tools/metal/bridge" "$TMP/test.c" -o "$TMP/test"
"$TMP/test"
