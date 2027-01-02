#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# WINMAC_GPU_GAPS (tools/metal/bridge/gpu-gaps.h) with numbers of its own: what stands, ahead of what, and whose doing it is. No GPU.
set -eu
REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/winmac-gpu-gaps.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/test.c" <<'C'
#include "gpu-gaps.h"
#include <assert.h>
#define NEAR(x, y) (fabs((x) - (y)) < 1e-9)
int main(void)
{
    // Twenty pictures of 40 ms: 30 of the title's, a ray block beside it, 2 of standing for an order that lay there, the picture kept, 1 of standing for one that was not handed over.
    static struct gg_order o[200];
    double backs[20];
    int n = 0;
    for (int i = 0; i < 20; i++) {
        const double t = 10 + i * .040;
        o[n++] = (struct gg_order){ t, t + .030, t - .010, "submit" };
        o[n++] = (struct gg_order){ t + .005, t + .012, t - .010, "rays" };
        o[n++] = (struct gg_order){ t + .032, t + .039, t + .020, "frame generation (the picture kept)" };
        o[n++] = (struct gg_order){ t + .0325, t + .034, t + .020, i & 1 ? "present" : "frame generation" };        // of the same picture
        backs[i] = t + .012;
    }
    for (int i = 4; i < n; i += 4) o[i].sent = o[i].from;                               // and the next picture's first order comes as late as it begins
    static struct gg_sum s;
    gg_look(o, n, backs, 20, &s);
    assert(s.pictures == 20 && s.leads == 20 && NEAR(s.lead / 20, .020));
    assert(NEAR(s.busy, 20 * .037) && NEAR(s.all, 20 * .0455) && NEAR(s.stood, 20 * .002 + 19 * .001) && s.kinds == 2);
    assert(!strcmp(s.kind[0].before, "submit") && s.kind[0].n == 20 && NEAR(s.kind[0].waits, .040) && NEAR(s.kind[0].late, 0));
    assert(!strcmp(s.kind[1].what, "submit") && s.kind[1].n == 19 && NEAR(s.kind[1].late, .019) && NEAR(s.kind[1].waits, 0));
    // The title stood at the lock for 4 ms of each picture, and the GPU stood for the first of the two gaps meanwhile; it slept through nothing.
    assert(gg_holes_n == 39);
    struct gg_span did[40];
    for (int i = 0; i < 20; i++) {
        did[2 * i] = (struct gg_span){ 10 + i * .040 + .029, 10 + i * .040 + .033, "lock" };
        did[2 * i + 1] = (struct gg_span){ 10 + i * .040 + .002, 10 + i * .040 + .003, "sleep" };
    }
    struct gg_name name[GG_NAMES];
    assert(gg_did(did, 40, name) == 2 && name[0].n == 20 && NEAR(name[0].all, .080) && NEAR(name[0].most, .004) && NEAR(name[0].stood, .040) && NEAR(name[1].stood, 0));
    gg_say(&s, .8);
    // Off: nothing is kept. On: a report every five seconds, out of orders that come back in any order.
    gg_note("x", 1, 1, 2);
    assert(getenv("WINMAC_GPU_GAPS") ? gg_n == 1 : !gg_n);
    if (gg_on()) {
        gg_n = 0; gg_told = 0;
        for (int i = 0; i < 1000; i++) { const double t = 100 + (i ^ 1) * .020; gg_back(t); gg_ends("x", gg_begins()); gg_woken(gg_now() - .001); gg_note("submit", t - .01, t, t + .019); }
        assert(gg_n < 600 && gg_told > 114);
    }
    puts("gpu-gaps: PASS");
    return 0;
}
C
/usr/bin/clang -O1 -Wall -Wno-unused-function -Werror -I"$REPO/tools/metal/bridge" "$TMP/test.c" -o "$TMP/test"
"$TMP/test" 2> /dev/null
WINMAC_GPU_GAPS=1 "$TMP/test" 2> "$TMP/log"
for line in 'GPU gaps (' 'GPU gaps, the title' 'GPU gaps, the processor'; do
    [ "$(grep -c "$line" "$TMP/log")" -ge 2 ] || { cat "$TMP/log"; exit 1; }
done
