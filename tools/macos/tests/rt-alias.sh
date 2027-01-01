#!/bin/sh
# Intra-encoder ResourceAlias barrier before RT decode, positions copy, and BLAS build when
# WINMAC_MTL4_ALIAS_VISIBILITY=0 (tools/metal/bridge/alias-before.h, mtl4-cmd-submit.h). Needs no Mac.
set -eu
root=$(cd "$(dirname "$0")/../../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/check.c" <<'C'
#include <stdio.h>
#include "alias-before.h"

static int failed;
static void want(int ok, const char *what) { if (!ok && !failed) printf("FAILED: %s\n", what); if (!ok) failed = 1; }

int main(void)
{
    (void)alias_name;
    want(rt_alias_barrier_needed(0, 1, 1) == 1, "fires when alias_mode=0, rt_alias=1, due=1");
    want(rt_alias_barrier_needed(0, 1, 0) == 0, "does not fire when no compute dispatch ran in encoder");
    want(rt_alias_barrier_needed(0, 0, 1) == 0, "does not fire when WINMAC_MTL4_RT_ALIAS=0");
    want(rt_alias_barrier_needed(1, 1, 1) == 0, "does not fire when WINMAC_MTL4_ALIAS_VISIBILITY=1");
    want(rt_alias_barrier_needed(2, 1, 1) == 0, "does not fire when WINMAC_MTL4_ALIAS_VISIBILITY=encoder");

    // Randomized encoder streams: every RT decode/positions/BLAS build after a title compute dispatch
    // in the same encoder sees fresh aliased writes, with at most one alias barrier per RT batch.
    unsigned seed = 1337;
    for (int run = 0; run < 50000; run++) {
        int due = 0, stale = 0, batch_barriers = 0;
        for (int step = 0; step < 32; step++) {
            seed = seed * 1664525u + 1013904223u;
            const unsigned op = seed >> 29;
            if (op == 0) {
                // Encoder ends / reopens.
                due = 0; stale = 0; batch_barriers = 0;
            } else if (op <= 3) {
                // Title compute dispatch writes aliased memory.
                due = 1; stale = 1; batch_barriers = 0;
            } else {
                // RT decode / positions / BLAS build reads title memory through its wrap buffer.
                if (rt_alias_barrier_needed(0, 1, due)) {
                    due = 0;
                    stale = 0;
                    batch_barriers++;
                }
                want(!stale, "RT input read never sees stale aliased writes");
                want(batch_barriers <= 1, "at most one ResourceAlias barrier per RT batch");
            }
        }
    }
    return failed;
}
C
${CC:-cc} -std=gnu11 -O1 -Wall -Wextra -Werror -I"$root/tools/metal/bridge" "$tmp/check.c" -o "$tmp/check"
"$tmp/check"

bridge="$root/tools/metal/bridge"
submit="$bridge/mtl4-cmd-submit.h"
fail() { echo "FAILED: $1"; exit 1; }

[ "$(grep -c 'M4_RT_ALIAS_BEFORE(' "$submit")" = 4 ] || fail "expected macro definition + 3 RT call sites in mtl4-cmd-submit.h"
[ "$(grep -c '^ *M4_RT_ALIAS_BEFORE();' "$submit")" = 3 ] || fail "K_BUILD_BOTTOM, K_RT_DECODE and K_RT_POSITIONS each need M4_RT_ALIAS_BEFORE"
# One barrier for both stages: a build that sent it for itself only would leave the decode after it with old data.
grep -A4 '#define M4_RT_ALIAS_BEFORE()' "$submit" | grep -q 'beforeEncoderStages:MTLStageDispatch | MTLStageAccelerationStructure' || fail "M4_RT_ALIAS_BEFORE must wait for both stages"
[ "$(grep -c 'ce4_rt_alias_due = 1;' "$submit")" = 2 ] || fail "expected ce4_rt_alias_due = 1 on both K_DISPATCH and compute K_INDIRECT"
[ "$(grep -c 'ce4_rt_alias_due = 0;' "$submit")" = 4 ] || fail "expected ce4_rt_alias_due init + reset in M4_END_CE4, M4_OPEN_CE4, and M4_RT_ALIAS_BEFORE"
grep -q '#undef M4_RT_ALIAS_BEFORE' "$submit" || fail "missing #undef M4_RT_ALIAS_BEFORE"
echo "rt-alias: passed"
