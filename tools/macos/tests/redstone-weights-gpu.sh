#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# AMD Redstone's pictures by the graphics chip with its weights as the file itself (rs_weights_later) against those with a copy in memory: every byte has to be the same.
#   redstone-weights-gpu.sh [WAY]
# Needs an Apple graphics chip for about a second and the converted files, whose folder WINMAC_REDSTONE_ROOT names (tools/macos/redstone/install.sh makes it). Without them it is skipped.
set -eu
root="${WINMAC_REDSTONE_ROOT:-}"
[ -n "$root" ] && [ -f "$root/redstone.json" ] || { echo "redstone-weights-gpu: skipped, WINMAC_REDSTONE_ROOT names no folder with AMD Redstone's converted files"; exit 0; }
here="$(cd "$(dirname "$0")/../../metal/bridge" && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/winmac-redstone-weights.XXXXXX")"
trap 'rm -r "$work"' EXIT
cat > "$work/test.mm" <<'MM'
#include "redstone-net.h"
#include <mach/mach.h>
enum { W = 1920, H = 1080, RW = 1280, RH = 720, PICTURES = 5 };
static double held() { task_vm_info_data_t t; mach_msg_type_number_t n = TASK_VM_INFO_COUNT; return task_info(mach_task_self(), TASK_VM_INFO, task_info_t(&t), &n) ? 0 : double(t.phys_footprint) / 1e6; }
static id<MTLTexture> texture(id<MTLDevice> d, MTLPixelFormat f, NSUInteger w, NSUInteger h)
{
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    t.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    t.storageMode = MTLStorageModeShared;
    return [d newTextureWithDescriptor:t];
}
// A pattern that goes 12 pixels to the left with every picture, and a box before it that goes the other way without a motion vector
static void paint(id<MTLTexture> color, id<MTLTexture> depth, id<MTLTexture> motion, int n)
{
    std::vector<uint32_t> c(W * H);
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        const int u = x + 12 * n;
        const bool box = x > 600 + 9 * n && x < 900 + 9 * n && y > 300 && y < 700;
        const uint32_t h = (uint32_t(box ? x - 9 * n : u) / 6 * 73856093u ^ uint32_t(y / 6) * 19349663u) * 0x5bd1e995u;
        c[size_t(y) * W + size_t(x)] = 0xff000000u | (h >> 9 & 0x7f7f7f) + (box ? 0x500000u : 0x202020u);
    }
    [color replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:c.data() bytesPerRow:W * 4];
    std::vector<float> d(RW * RH, 0.02f);
    std::vector<__fp16> m(RW * RH * 2);
    for (size_t i = 0; i < m.size(); i += 2) m[i] = 8;
    [depth replaceRegion:MTLRegionMake2D(0, 0, RW, RH) mipmapLevel:0 withBytes:d.data() bytesPerRow:RW * 4];
    [motion replaceRegion:MTLRegionMake2D(0, 0, RW, RH) mipmapLevel:0 withBytes:m.data() bytesPerRow:RW * 4];
}
static void no(const char *what) { printf("redstone-weights-gpu: %s\n", what); exit(1); }
int main(int argc, char **argv)
{
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        NSString *folder = @(argv[1]);
        char why[400] = "";
        std::vector<std::vector<uint32_t>> got[2];
        double grew[2][2] = {};
        std::string way;
        for (int later = 0; later < 2; later++) {
            RSNet *net = rs_open(device, folder, MTLPixelFormatBGRA8Unorm, { W, H, RW, RH }, argc > 2 ? argv[2] : nullptr, why, sizeof why);
            if (!net) no(why);
            way = rs_way(net);
            const double before = held();
            if (later && !rs_weights_later(net, folder, why, sizeof why)) no(why);
            const double open = held();
            id<MTLCommandQueue> queue = [device newCommandQueue];
            id<MTLTexture> color[2] = { texture(device, MTLPixelFormatBGRA8Unorm, W, H), texture(device, MTLPixelFormatBGRA8Unorm, W, H) }, out = texture(device, MTLPixelFormatBGRA8Unorm, W, H);
            id<MTLTexture> depth = texture(device, MTLPixelFormatR32Float, RW, RH), motion = texture(device, MTLPixelFormatRG16Float, RW, RH);
            for (int n = 0; n < PICTURES; n++) {
                paint(color[n % 2], depth, motion, n);
                RSInput in = {};
                in.color = color[n % 2]; in.color_before = n ? color[(n + 1) % 2] : nil; in.depth = depth; in.motion = motion; in.output = out;
                RSFrame f = rs_frame();
                f.position[0] = float(n) * 0.1f;
                id<MTLCommandBuffer> commands = [queue commandBuffer];
                const int is = rs_encode(net, commands, &in, &f, why, sizeof why);
                if (is != (n ? 1 : 0)) no(why[0] ? why : "another answer than expected");
                [commands commit];
                [commands waitUntilCompleted];
                if (commands.status != MTLCommandBufferStatusCompleted) no("the graphics chip did not make the picture");
                if (!n) continue;
                std::vector<uint32_t> p(W * H);
                [out getBytes:p.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                got[later].push_back(p);
            }
            grew[later][0] = open - before;
            grew[later][1] = held() - before;
            rs_close(net);
        }
        int bad = 0;
        size_t lit = 0;
        for (size_t n = 0; n < got[0].size(); n++) {
            if (memcmp(got[0][n].data(), got[1][n].data(), got[0][n].size() * 4)) { bad++; printf("picture %zu is another one\n", n + 1); }
            for (uint32_t x : got[0][n]) lit += (x & 0xffffff) != 0;
        }
        if (lit < size_t(W) * H) { bad++; puts("black pictures say nothing"); }
        printf("redstone-weights-gpu: the way %s, %zu pictures, %d wrong; with the file the program changed by %.1f MB\n", way.c_str(), got[0].size(), bad, grew[1][0]);
        return bad != 0;
    }
}
MM
/usr/bin/clang++ -arch "$(uname -m)" -std=c++20 -mmacosx-version-min=15.0 -O1 -fobjc-arc -Wall -Wextra -Wno-parentheses -Werror -I"$here" "$work/test.mm" -framework Metal -framework Foundation -framework CoreGraphics -o "$work/test"
[ "${REDSTONE_BUILD_ONLY:-0}" = 0 ] || { echo "redstone-weights-gpu: built"; exit 0; }
"$work/test" "$root" "$@"
