#!/bin/sh
# Which passes get layers for their drawings and which pipelines may be sent to them (WINMAC_GRID_CORNER_LAYERS,
# tools/metal/bridge/grid-corners.h), and that the program file and the bridge mean the same bit with GRID_APART. Needs no GPU;
# grid-corners-gpu.sh asks one.
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/winmac-grid-corners.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
cat > "$tmp/check.c" <<'TEST'
#include <stdio.h>
#include <stdlib.h>
#include "tools/metal/bridge/grid-corners.h"
static unsigned long long o[52];
static int layers(int w, int h, int samples, int own, int at)
{
    for (int i = 0; i < 52; i++) o[i] = 0;
    o[48] = w; o[49] = h; o[50] = samples; o[51] = own;
    if (at >= 0) o[at] = 1;
    return gc_layers(o);
}
int main(int argc, char **argv)
{
    const int want = atoi(argv[1]);
    int bad = argc != 2;
#define IS(what, n) do { const int got = (what); if (got != (n)) { printf("%s is %d, not %d\n", #what, got, (n)); bad = 1; } } while (0)
    IS(layers(40, 23, 1, 1, -1), want);
    IS(layers(40, 23, 0, 0, -1), want);
    IS(layers(128, 256, 1, 1, -1), want);
    for (int i = 0; i < 8; i++) IS(layers(40, 23, 1, 1, 5 * i), 0);     // a colour target
    IS(layers(40, 23, 1, 1, 40), 0);                                    // depth, stencil
    IS(layers(40, 23, 1, 1, 44), 0);
    IS(layers(40, 23, 4, 1, -1), 0);
    IS(layers(40, 23, 1, 8, -1), 0);                                    // it has layers of its own (WINMAC_CONSERVATIVE_GRID)
    IS(layers(0, 23, 1, 1, -1), 0);
    IS(layers(160, 256, 1, 1, -1), 0);                                  // 40 tiles
    IS(layers(1280, 720, 1, 1, -1), 0);
    IS(gc_may(1, 1), want != 0);
    IS(gc_may(0, 1), 0);
    IS(gc_may(1, 2), 0);
    IS(gc_may(1, 3), 0);
    return bad;
}
TEST
/usr/bin/clang -Wall -Wextra -Werror -I"$root" "$tmp/check.c" -o "$tmp/check"
look() { what="$1"; shift; env -u WINMAC_GRID_CORNER_LAYERS "$@" || { echo "FAILED: $what"; exit 1; }; }
look 'not set' "$tmp/check" 0
for n in 0 1 -3 x ''; do look "'$n'" "WINMAC_GRID_CORNER_LAYERS=$n" "$tmp/check" 0; done
look '16' WINMAC_GRID_CORNER_LAYERS=16 "$tmp/check" 16
look '2' WINMAC_GRID_CORNER_LAYERS=2 "$tmp/check" 2
look '900' WINMAC_GRID_CORNER_LAYERS=900 "$tmp/check" 64
here=$(sed -n 's/^#define GRID_APART (1ull << \([0-9]*\)).*/\1/p' "$root/tools/metal/bridge/grid-corners.h")
[ -n "$here" ] && [ "$here" = "$(sed -n 's/^pub(crate) const GRID_APART: u64 = 1 << \([0-9]*\);/\1/p' "$root/crates/winmac-gpu/src/metal/bridge.rs")" ] ||
    { echo "FAILED: GRID_APART is another bit in bridge.rs"; exit 1; }
echo 'Grid corner checks passed'
