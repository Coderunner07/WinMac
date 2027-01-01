#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Every function of tools/metal/bridge/redstone.h as the bridge calls them, on this Mac's graphics chip with the converted files: depth and motion taken over, pictures by the graphics chip,
# pictures at another time than the middle, HDR10 in 10 bits against 16, and, where Setup made and tested the networks for this size (install.sh --neural SIZE), the same pictures over the Neural Engine and the way back.
#   redstone-glue-gpu.sh [SHOWN RENDERED]        2304x1440 1536x960 unless told otherwise
# WINMAC_REDSTONE_ROOT names the converted files (tools/macos/redstone/install.sh makes them). Without them it is skipped.
set -eu
root="${WINMAC_REDSTONE_ROOT:-}"
[ -n "$root" ] && [ -f "$root/redstone.json" ] || { echo "redstone-glue-gpu: skipped, WINMAC_REDSTONE_ROOT names no folder with AMD Redstone's converted files"; exit 0; }
tools="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/winmac-redstone-glue.XXXXXX")"
trap 'rm -r "$work"' EXIT
cat > "$work/test.mm" <<'MM'
#include "redstone-glue.h"
static unsigned W = 2304, H = 1440, RW = 1536, RH = 960;
enum { PICTURES = 6 };
static int bad = 0;
static void is(bool good, const std::string &what) { if (!good) { bad++; printf("not so: %s\n", what.c_str()); } }
[[noreturn]] static void no(const std::string &what) { printf("redstone-glue-gpu: %s\n", what.c_str()); exit(1); }
static id<MTLTexture> texture(id<MTLDevice> d, MTLPixelFormat f, NSUInteger w, NSUInteger h)
{
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    t.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    t.storageMode = MTLStorageModeShared;
    return [d newTextureWithDescriptor:t];
}
using Bytes = std::vector<uint32_t>;
static Bytes bytes(id<MTLTexture> t) { Bytes p(size_t(W) * H); [t getBytes:p.data() bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0]; return p; }
// A wall whose pattern goes by 12 pixels a picture. Its motion is told, so every made picture is known: the wall 6 pixels further.
static uint32_t wall(int u, int y)
{
    const auto dot = [](int a, int b) { uint32_t h = uint32_t(a) * 73856093u ^ uint32_t(b) * 19349663u; h ^= h >> 13; h *= 0x5bd1e995u; return int((h ^ (h >> 15)) & 127); };
    const int a = u >> 5, b = y >> 5, x = u & 31, v = y & 31;
    const int c = (dot(a, b) * (32 - x) * (32 - v) + dot(a + 1, b) * x * (32 - v) + dot(a, b + 1) * (32 - x) * v + dot(a + 1, b + 1) * x * v) >> 10;
    return 0xff000000u | uint32_t(c + 40) << 16 | uint32_t(c + 60) << 8 | uint32_t(200 - c);
}
static Bytes painted(int gone) { Bytes c(size_t(W) * H); for (unsigned y = 0; y < H; y++) for (unsigned x = 0; x < W; x++) c[size_t(y) * W + x] = wall(int(x) + gone, int(y)); return c; }
// Mean distance of two pictures, 0 to 255, without the border, where something came in
static double apart(const Bytes &a, const Bytes &b)
{
    double sum = 0, n = 0;
    for (unsigned y = 32; y < H - 32; y++) for (unsigned x = 32; x < W - 32; x++) for (int s = 0; s < 24; s += 8) { sum += std::abs(int(a[size_t(y) * W + x] >> s & 255) - int(b[size_t(y) * W + x] >> s & 255)); n++; }
    return sum / n;
}
int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc > 2 && (sscanf(argv[1], "%ux%u", &W, &H) != 2 || sscanf(argv[2], "%ux%u", &RW, &RH) != 2)) no("what sizes are those?");
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [device newCommandQueue], other = [device newCommandQueue];
        id<MTLFence> fence = [device newFence];
        static char why[400] = "";
        is(redstone_asked(), "the switch asks for it");
        if (!redstone_there(device, why, sizeof why)) no(why);
        const auto until = [](int (^there_yet)(void), double seconds) { int got = 0; const auto t = CFAbsoluteTimeGetCurrent(); while (!(got = there_yet()) && CFAbsoluteTimeGetCurrent() - t < seconds) usleep(2000); return got; };
        id<MTLComputePipelineState> take = nil;
        for (int i = 0; i < 5000 && !(take = redstone_take_program(1)); i++) usleep(2000);
        if (!take) no("no program for depth and motion");
        if (until(^{ return redstone_ready(MTLPixelFormatBGRA8Unorm, W, H, RW, RH, why, sizeof why); }, 90) != 1) no(why);
        is(redstone_ready(MTLPixelFormatBGRA8Unorm, 1000, 700, 1000, 700, why, sizeof why) == -1 && why[0], "a size nobody converted is refused, with a reason");

        id<MTLTexture> color[2] = { texture(device, MTLPixelFormatBGRA8Unorm, W, H), texture(device, MTLPixelFormatBGRA8Unorm, W, H) }, out = texture(device, MTLPixelFormatBGRA8Unorm, W, H), early = texture(device, MTLPixelFormatBGRA8Unorm, W, H);
        id<MTLTexture> raw_depth = texture(device, MTLPixelFormatR32Float, RW, RH), raw_motion = texture(device, MTLPixelFormatRG16Float, RW, RH), depth = texture(device, MTLPixelFormatR32Float, RW, RH), motion = texture(device, MTLPixelFormatRG16Float, RW, RH);
        std::vector<float> z(size_t(RW) * RH, 0.02f);
        std::vector<__fp16> m(size_t(RW) * RH * 2);
        for (size_t i = 0; i < m.size(); i += 2) m[i] = __fp16(12.0 * RW / W / RW);     // the title's own unit here: a part of the picture's width
        m[size_t(RW) * 100 + 200] = __fp16(NAN);                                        // one it left out
        [raw_depth replaceRegion:MTLRegionMake2D(0, 0, RW, RH) mipmapLevel:0 withBytes:z.data() bytesPerRow:RW * 4];
        [raw_motion replaceRegion:MTLRegionMake2D(0, 0, RW, RH) mipmapLevel:0 withBytes:m.data() bytesPerRow:RW * 4];
        const auto done = [&](id<MTLCommandBuffer> cb) { [cb commit]; [cb waitUntilCompleted]; if (cb.status != MTLCommandBufferStatusCompleted) no(std::string("the graphics chip gave up: ") + (cb.error.localizedDescription.UTF8String ?: "?")); };
        const auto picture = [&](int n) {
            const Bytes c = painted(12 * n);
            [color[n % 2] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:c.data() bytesPerRow:W * 4];
            struct redstone_picture p = {};
            p.now = color[n % 2]; p.before = n ? color[(n + 1) % 2] : nil; p.depth = depth; p.motion = motion; p.out = out; p.fence = fence; p.fov = 50; p.reset = !n;
            p.take = redstone_take_args(RW, RH, float(RW), float(RH), 0.1f, 1000, 1);
            return p;
        };
        const auto taken = [&](id<MTLCommandBuffer> cb, const struct redstone_picture &p) {
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            [e setComputePipelineState:take];
            id<MTLTexture> const all[4] = { raw_depth, raw_motion, depth, motion };
            for (NSUInteger i = 0; i < 4; i++) [e setTexture:all[i] atIndex:i];
            [e setBytes:&p.take length:sizeof p.take atIndex:0];
            [e dispatchThreadgroups:MTLSizeMake((RW + 7) / 8, (RH + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [e updateFence:fence];
            [e endEncoding];
        };
        // `over`: the picture goes over the Neural Engine
        const auto make = [&](int n, bool over) {
            const struct redstone_picture p = picture(n);
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            taken(cb, p);
            if (!over) { const int got = redstone_make(cb, &p, why, sizeof why); if (got != (n ? 1 : 0)) no(why); done(cb); return n ? bytes(out) : Bytes(); }
            struct redstone_ahead *way = nullptr;
            const int got = redstone_ahead(cb, &p, &way, why, sizeof why);
            if (got != (n ? 1 : 0)) no(why);
            is(!way == !n, "what the rest goes by is there from the second picture on");
            done(cb);
            if (!n) return Bytes();
            for (int act = 1; act < 3; act++) {
                if (!redstone_network(way, act - 1, why, sizeof why)) no(why);
                id<MTLCommandBuffer> next = [other commandBuffer];
                if (!redstone_act(way, act, next, nil, why, sizeof why)) no(why);
                done(next);
            }
            redstone_let_go(way);
            return bytes(out);
        };
        std::vector<Bytes> chip;
        double worst = 0;
        for (int n = 0; n < PICTURES; n++) { chip.push_back(make(n, false)); if (n) worst = std::max(worst, apart(chip.back(), painted(12 * n - 6))); }
        is(worst < 3, "a made picture lies between the two real ones: " + std::to_string(worst) + " of 255 off");
        is(redstone_camera_share() > 0.9f, "the camera is found: " + std::to_string(redstone_camera_share()));
        printf("  by the graphics chip (%s): %.2f of 255 off\n", redstone_way(), worst);

        if (until(^{ return redstone_times_ready(MTLPixelFormatBGRA8Unorm, W, H); }, 60) != 1) no("no pictures at other times");
        for (int with = 0; with < 2; with++) {
            const int n = PICTURES - 1;
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            if (!redstone_times(cb, nullptr, 0.25f, color[(n + 1) % 2], color[n % 2], with ? out : nil, early, nil, why, sizeof why)) no(why);
            done(cb);
            const double off = apart(bytes(early), painted(12 * n - 9));
            is(off < 3, "the picture at a quarter: " + std::to_string(off) + " of 255 off");
            printf("  at a quarter of the time%s: %.2f of 255 off\n", with ? "" : ", without the networks", off);
        }

        if (!redstone_neural()) printf("  the Neural Engine: not tested here, see the line above\n");
        else {
            double off = 0, from = 0;
            for (int n = 0; n < PICTURES; n++) {
                const bool over = n != 3;                       // the graphics chip steps in for one, on the same history
                const Bytes got = make(n, over);
                if (!n) continue;
                if (!over) is(got == chip[size_t(n)], "the graphics chip steps in and makes the very picture it made before");
                else { off = std::max(off, apart(got, painted(12 * n - 6))); from = std::max(from, apart(got, chip[size_t(n)])); }
            }
            is(off < 3 && from < 3, "over the Neural Engine: " + std::to_string(off) + " and " + std::to_string(from) + " of 255 off");
            printf("  over the Neural Engine: %.2f of 255 off, %.2f from the graphics chip's; both networks took %.2f ms in Setup's test\n", off, from, redstone_neural_takes() * 1e3);
        }
        // HDR10: the title's own pictures of 10 bits, in both orders of their colours, give the made one that the same codes give in 16 bits, and it is written in 10 as well. By the graphics chip, and over the Neural Engine where that is there.
        // And likewise with the codes of sRGB, which a title has in 10 bits once it went from HDR to SDR while it runs: those give what they give in 8, but for the step of 8 bits.
        for (int plain = 0; plain < 2; plain++) {
        const MTLPixelFormat base = plain ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatRGBA16Float;
        if (until(^{ return redstone_ready(base, W, H, RW, RH, why, sizeof why); }, 90) != 1) no(why);
        const bool engine = until(^{ return redstone_neural(); }, 20);
        const MTLPixelFormat kinds[3] = { base, MTLPixelFormatRGB10A2Unorm, MTLPixelFormatBGR10A2Unorm };
        for (int over = 0; over < (engine ? 2 : 1); over++) {
            std::vector<__fp16> first;
            for (int kind = 0; kind < 3; kind++) {
                id<MTLTexture> hdr = texture(device, kinds[kind], W, H), in[2] = { texture(device, kinds[kind], W, H), texture(device, kinds[kind], W, H) };
                for (int n = 0; n < 4; n++) {
                    const Bytes c = painted(12 * n);
                    std::vector<__fp16> wide(kind ? 0 : size_t(W) * H * 4);
                    Bytes ten(kind || plain ? size_t(W) * H : 0);
                    for (size_t i = 0; i < c.size(); i++) {
                        const uint32_t eight[3] = { c[i] >> 16 & 255, c[i] >> 8 & 255, c[i] & 255 };
                        uint32_t code[3] = { eight[0] * 4 + uint32_t(i % 3), eight[1] * 4 + uint32_t(i % 4), eight[2] * 4 };
                        if (plain) for (int k = 0; k < 3; k++) code[k] = (eight[k] * 1023 + 127) / 255;
                        if (plain && !kind) ten[i] = eight[0] | eight[1] << 8 | eight[2] << 16 | 255u << 24;
                        else if (kind) ten[i] = code[kind == 1 ? 0 : 2] | code[1] << 10 | code[kind == 1 ? 2 : 0] << 20 | 3u << 30;
                        else for (int k = 0; k < 4; k++) wide[i * 4 + size_t(k)] = k < 3 ? __fp16(float(code[k]) / 1023) : __fp16(1);
                    }
                    [in[n % 2] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:kind || plain ? (const void *)ten.data() : wide.data() bytesPerRow:W * (kind || plain ? 4 : 8)];
                    struct redstone_picture p = picture(n);
                    p.now = in[n % 2]; p.before = in[(n + 1) % 2]; p.out = hdr;
                    id<MTLCommandBuffer> cb = [queue commandBuffer];
                    taken(cb, p);
                    struct redstone_ahead *way = nullptr;
                    const int got = over ? redstone_ahead(cb, &p, &way, why, sizeof why) : redstone_make(cb, &p, why, sizeof why);
                    if (got != (n ? 1 : 0)) no(why);
                    done(cb);
                    for (int act = 1; way && act < 3; act++) {
                        if (!redstone_network(way, act - 1, why, sizeof why)) no(why);
                        id<MTLCommandBuffer> next = [other commandBuffer];
                        if (!redstone_act(way, act, next, nil, why, sizeof why)) no(why);
                        done(next);
                    }
                    if (way) redstone_let_go(way);
                }
                std::vector<__fp16> got(size_t(W) * H * 4);
                if (!kind && !plain) [hdr getBytes:got.data() bytesPerRow:W * 8 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
                else {
                    const Bytes b = bytes(hdr);
                    for (size_t i = 0; i < b.size(); i++) for (int k = 0; k < 3; k++) got[i * 4 + size_t(k)] = kind ? __fp16(float(b[i] >> 10 * (kind == 1 ? k : 2 - k) & 1023) / 1023) : __fp16(float(b[i] >> 8 * k & 255) / 255);
                }
                if (!kind) { first = got; continue; }
                double most = 0, all = 0, light = 0;
                size_t beyond = 0;
                for (size_t i = 0; i < got.size(); i++) if (i % 4 < 3) { const double x = std::abs(double(got[i]) - double(first[i])) * 1023; most = std::max(most, x); all += x; beyond += x > (plain ? 6 : 1); light = std::max(light, double(got[i])); }
                printf("  %s, %s, 10 bits %s: %.4f codes from the picture made of %d bits, %.2f at most, %zu of %zu beyond %d\n", plain ? "sRGB" : "HDR10", over ? "over the Neural Engine" : "by the graphics chip", kind == 1 ? "RGB" : "BGR", all / (double(W) * H * 3), plain ? 8 : 16, most, beyond, size_t(W) * H * 3, plain ? 6 : 1);
                is(light > 0.2 && all / (double(W) * H * 3) < (plain ? 1.6 : 0.35) && beyond < size_t(W) * H / 1000, "a picture of 10 bits gives what its codes give in " + std::string(plain ? "8" : "16") + ", but for the step");
            }
        }
        }
        printf("redstone-glue-gpu: %ux%u out of %ux%u, %d wrong\n", W, H, RW, RH, bad);
        fflush(stdout);
        _exit(bad != 0);
    }
}
MM
/usr/bin/clang++ -arch "$(uname -m)" -std=c++20 -mmacosx-version-min=15.0 -O1 -fobjc-arc -Wall -Wextra -Werror -I"$tools/metal/bridge" "$work/test.mm" -framework Metal -framework Foundation -framework CoreGraphics -framework IOSurface -o "$work/test"
[ "$(uname -m)" != arm64 ] || sh "$tools/macos/redstone/engine.sh" "$work/redstone-engine.dylib"
[ "${REDSTONE_BUILD_ONLY:-0}" = 0 ] || { echo "redstone-glue-gpu: built"; exit 0; }
# Once as it is, and once with the look at both real pictures behind the networks (redstone-agree.h). That one is made in the background while the first pictures go on without it.
bad=0
for agree in 0 1; do WINMAC_REDSTONE_AGREE=$agree WINMAC_REDSTONE_FG=1 WINMAC_REDSTONE_NEURAL="${WINMAC_REDSTONE_NEURAL:-1}" "$work/test" "$@" || bad=1; done
exit $bad
