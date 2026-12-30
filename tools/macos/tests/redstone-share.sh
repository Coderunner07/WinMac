#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Two of the models of AMD Redstone in one memory (rsneural::Networks::open, share): the numbers have to be the same to the bit as with a memory for each.
#   redstone-share.sh [--engine] [SIZE...]
# On the processor, or with --engine on the Neural Engine. The converted files are those WINMAC_REDSTONE_ROOT names (tools/macos/redstone/install.sh makes them), and stay as they are:
# the models are made beside a copy. Without them it is skipped. No GPU.
set -eu
[ "$(uname -m)" = arm64 ] || { echo "redstone-share: skipped, needs an Apple chip"; exit 0; }
root="${WINMAC_REDSTONE_ROOT:-}"
[ -n "$root" ] && [ -f "$root/redstone.json" ] || { echo "redstone-share: skipped, WINMAC_REDSTONE_ROOT names no folder with AMD Redstone's converted files"; exit 0; }
on=processor
if [ "${1:-}" = --engine ]; then on=engine; shift; fi
[ $# -gt 0 ] || set -- 1920x1080
tools="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/winmac-redstone-share.XXXXXX")"
trap 'rm -r "$work"' EXIT
cp -Rc "$root" "$work/files" 2>/dev/null || cp -R "$root" "$work/files"
cat > "$work/test.mm" <<'MM'
#include "redstone-neural.h"
#include <mach/mach.h>
#include <random>
using namespace rsneural;
static double held() { task_vm_info_data_t t; mach_msg_type_number_t n = TASK_VM_INFO_COUNT; return task_info(mach_task_self(), TASK_VM_INFO, task_info_t(&t), &n) ? 0 : double(t.phys_footprint) / 1e6; }
static void fill(Field &f, unsigned seed)
{
    std::mt19937 r(seed);
    Held h(f, true);
    for (unsigned c = 0; c < f.shape.channels; c++) for (unsigned y = 0; y < f.shape.height; y++) for (unsigned x = 0; x < f.shape.width; x++)
        h.rows.line(c, y)[x] = __fp16(0.5f + 0.4f * sinf(float(x) * 0.05f + float(c + seed)) * cosf(float(y) * 0.04f - float(c)) + float(r() % 1000) / 8000);
}
static std::vector<__fp16> all(Field &f)
{
    std::vector<__fp16> v;
    Held h(f, false);
    for (unsigned c = 0; c < f.shape.channels; c++) for (unsigned y = 0; y < f.shape.height; y++) v.insert(v.end(), h.rows.line(c, y), h.rows.line(c, y) + f.shape.width);
    return v;
}
int main(int argc, char **argv)
{
    @autoreleasepool {
        unsigned w = 0, h = 0;
        if (argc != 4 || sscanf(argv[2], "%ux%u", &w, &h) != 2) return 2;
        const bool processor = !strcmp(argv[3], "processor");
        NSString *folder = @((std::string(argv[1]) + "/neural/" + argv[2]).c_str());
        std::string why;
        Networks two, one;
        const double before = held();
        if (!two.open(folder, w, h, why, processor, false)) { printf("redstone-share: %s\n", why.c_str()); return 1; }
        const double between = held();
        if (!one.open(folder, w, h, why, processor, true)) { printf("redstone-share: %s\n", why.c_str()); return 1; }
        const double after = held();
        int bad = 0;
        if (two.in(Flow3).surface() == two.in(Flow4).surface() || one.in(Flow3).surface() != one.in(Flow4).surface() || one.out(Flow3).surface() != one.out(Flow4).surface()) { bad++; puts("the memory is not shared as said"); }
        for (unsigned i = 0; i < 6; i++) {
            std::vector<__fp16> got[2][2];
            for (int k = 0; k < 2; k++) {
                Networks &n = k ? one : two;
                fill(n.in(Look), i); fill(n.in(Blend), i + 100);
                if (!n.first(why) || !n.second(why)) { printf("redstone-share: %s\n", why.c_str()); return 1; }
                got[k][0] = all(n.way()); got[k][1] = all(n.out(Blend));
            }
            double most = 0;
            for (__fp16 x : got[0][0]) most = std::max(most, std::fabs(double(x)));
            for (int k = 0; k < 2; k++) if (got[0][k].empty() || memcmp(got[0][k].data(), got[1][k].data(), got[0][k].size() * 2)) { bad++; printf("picture %u: %s differs\n", i, k ? "the shares" : "the way"); }
            if (!(most > 0)) { bad++; puts("a way of nothing says nothing"); }
        }
        const Shape in = shape(Flow4, 0, w, h), out = shape(Flow4, 1, w, h);
        printf("redstone-share: %s on the %s, 6 pictures, %d wrong; %.1f MB of fields less (the program grew by %.0f MB with two memories, then by %.0f with one)\n", argv[2], argv[3], bad,
               double(in.channels * in.height * in.width + out.channels * out.height * out.width) * 2 / 1e6, between - before, after - between);
        return bad != 0;
    }
}
MM
/usr/bin/clang++ -arch arm64 -std=c++20 -mmacosx-version-min=15.0 -O2 -fobjc-arc -Wall -Wextra -Werror -I"$tools/metal/bridge" "$work/test.mm" -framework CoreML -framework CoreVideo -framework IOSurface -framework Foundation -o "$work/test"
for size in "$@"; do
    /usr/bin/python3 -E -s -B "$tools/macos/redstone/neural.py" --make "$work/files" "$size" > "$work/said" || { cat "$work/said"; exit 1; }
    "$work/test" "$work/files" "$size" "$on"
done
