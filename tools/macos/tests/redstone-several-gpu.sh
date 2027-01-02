#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Several made pictures between two real ones (WINMAC_FG_PICTURES=3 and 4, tools/metal/bridge/redstone-times.h) with the converted networks, as the bridge gives them to the graphics chip: the first one right behind
# act 0, the others behind act 2, all written to one of three sets of textures in turn, each with fences and events of its own. Another queue copies every picture as soon as it is told to be done, while the rest of the
# pair and the next one are at work, and once more when all of it is over: both copies have to be the same, or something was read too early or written too late. And every single pixel is looked at: a made picture is
# mixed out of its two real ones, so no colour may be brighter or darker than any there, and none may be pink where both are green all over. With HDR10 too, and over the Neural Engine where its networks are there.
# Then a drive round a car, where the road behind it goes by at every speed: how much of each picture is not what is there at that time. (It does not show how the early picture breaks in the game.)
# Every part begins on a queue of its own, as the bridge does behind a lost order.
# WINMAC_REDSTONE_ROOT names the converted files (tools/macos/redstone/install.sh makes them). Without them it is skipped. About half a minute, of which the graphics chip works some seconds.
set -eu
root="${WINMAC_REDSTONE_ROOT:-}"
[ -n "$root" ] && [ -f "$root/redstone.json" ] || { echo "redstone-several-gpu: skipped, WINMAC_REDSTONE_ROOT names no folder with AMD Redstone's converted files"; exit 0; }
tools="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/winmac-redstone-several.XXXXXX")"
trap 'rm -r "$work"' EXIT
cat > "$work/test.mm" <<'MM'
#include "redstone-glue.h"
constexpr unsigned W = 2304, H = 1440, RW = 1536, RH = 960;
enum { PAIRS = 6, SETS = 3, MOST = 3 };
static int bad = 0;
static void is(bool good, const std::string &what) { if (!good) { bad++; printf("not so: %s\n", what.c_str()); } }
[[noreturn]] static void no(const std::string &what) { printf("redstone-several-gpu: %s\n", what.c_str()); exit(1); }
static id<MTLDevice> chip;
static id<MTLTexture> texture(MTLPixelFormat f, NSUInteger w, NSUInteger h, bool shared)
{
    MTLTextureDescriptor *t = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    t.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    t.storageMode = shared ? MTLStorageModeShared : MTLStorageModePrivate;
    if (!shared) t.hazardTrackingMode = MTLHazardTrackingModeUntracked;          // as those of the bridge
    return [chip newTextureWithDescriptor:t];
}
// Green everywhere: the red and the blue of each pixel stay far under its green. A wall that goes by, and in front of it a post and a wire that go the other way and faster, so that places come out behind them and others go.
struct Colour { int r, g, b; };
static int noise(int a, int b) { uint32_t h = uint32_t(a) * 73856093u ^ uint32_t(b) * 19349663u; h ^= h >> 13; h *= 0x5bd1e995u; return int((h ^ (h >> 15)) & 63); }
static int post(int n) { return 1500 - 34 * n; }
static bool in_front(int x, int y, int n) { const int p = post(n); return (x >= p && x < p + 90 && y > 300) || (x >= p + 300 && x < p + 302); }
static Colour colour(int x, int y, int n)
{
    if (in_front(x, y, n)) { const int k = noise((x - post(n)) >> 3, y >> 3) >> 1; return { 20 + k, 210 + k / 2, 10 + k }; }
    const int u = x + 12 * n, k = (noise(u >> 4, y >> 4) * (16 - (u & 15)) + noise((u >> 4) + 1, y >> 4) * (u & 15)) >> 4;
    return { 30 + k, 130 + k, 50 + k / 2 };
}
// The other scene: the camera drives round a car that stays where it is on the picture. The ground goes by behind it, the faster the nearer it is, with bright marks on it. What is there at any time between two real pictures
// is known, so what is broken can be counted.
static double speed(int y) { return y < 420 ? 3 : 3 + (y - 420) * 0.055; }        // points of the picture for each real one: 59 at the bottom
static bool car(int x, int y) { return x >= 930 && x < 1370 && y >= 760 && y < 1240; }
static bool mark(double x, int y, double n) { const double u = x + speed(y) * n; return y >= 460 && std::fmod(u + 100000, 330) < 26 + (y - 460) * 0.04; }
static Colour round_it(double x, int y, double n)
{
    if (car(int(x), y)) { const int k = noise(int(x) >> 4, y >> 4) >> 1; return { 30 + k, 90 + k, 40 + k }; }
    if (mark(x, y, n)) return { 170, 235, 160 };
    const double u = x + speed(y) * n;
    const int cell = int(std::floor(u / 24)), k = noise(cell, y / 24);
    const double part = u / 24 - cell, other = noise(cell + 1, y / 24);
    const int v = int(k * (1 - part) + other * part) >> 1;
    return { 50 + v, 100 + v, 55 + v };
}
static uint32_t packed(Colour c, bool ten) { return ten ? uint32_t(c.r * 4) | uint32_t(c.g * 4) << 10 | uint32_t(c.b * 4) << 20 | 3u << 30 : 0xff000000u | uint32_t(c.r) << 16 | uint32_t(c.g) << 8 | uint32_t(c.b); }
static Colour taken(uint32_t v, bool ten) { return ten ? Colour{ int(v & 1023), int(v >> 10 & 1023), int(v >> 20 & 1023) } : Colour{ int(v >> 16 & 255), int(v >> 8 & 255), int(v & 255) }; }

// The darkest and the brightest of each colour in a pair's two real pictures
static std::pair<Colour, Colour> range(int n)
{
    static std::map<int, std::pair<Colour, Colour>> known;
    if (known.count(n)) return known[n];
    Colour low = { 9999, 9999, 9999 }, high = { -1, -1, -1 };
    for (int which = n - 1; which <= n; which++) for (unsigned y = 0; y < H; y++) for (unsigned x = 0; x < W; x++) {
        const Colour c = colour(int(x), int(y), which);
        low = { std::min(low.r, c.r), std::min(low.g, c.g), std::min(low.b, c.b) };
        high = { std::max(high.r, c.r), std::max(high.g, c.g), std::max(high.b, c.b) };
    }
    return known[n] = { low, high };
}

static void run(MTLPixelFormat format, bool over, const std::vector<float> &parts, bool quick, bool round = false)
{
    const bool ten = format != MTLPixelFormatBGRA8Unorm;
    static char why[400] = "";
    const std::string name = std::string(ten ? "HDR10" : "SDR") + (over ? ", over the Neural Engine, " : ", by the graphics chip, ") + std::to_string(parts.size()) + " made ones" + (quick ? ", the first one ahead of the networks" : "") + (round ? ", round a car" : "");
    id<MTLCommandQueue> queue = [chip newCommandQueue], copies = [chip newCommandQueue];
    id<MTLSharedEvent> event = [chip newSharedEvent];
    id<MTLComputePipelineState> take = redstone_take_program(1);
    id<MTLTexture> color[SETS + 1], out[SETS], beside[SETS][2], raw_depth[SETS + 1], raw_motion[SETS + 1], depth[SETS + 1], motion[SETS + 1];
    for (int i = 0; i <= SETS; i++) {
        color[i] = texture(format, W, H, true);
        raw_depth[i] = texture(MTLPixelFormatR32Float, RW, RH, true); raw_motion[i] = texture(MTLPixelFormatRG16Float, RW, RH, true);
        depth[i] = texture(MTLPixelFormatR32Float, RW, RH, false); motion[i] = texture(MTLPixelFormatRG16Float, RW, RH, false);
    }
    for (int i = 0; i < SETS; i++) { out[i] = texture(format, W, H, false); for (int k = 0; k < 2; k++) beside[i][k] = texture(format, W, H, false); }
    std::vector<id<MTLBuffer>> early, late;
    std::vector<int> pair_of; std::vector<float> part_of;
    std::vector<id<MTLCommandBuffer>> all;
    uint64_t number = 0;
    const auto copy = [&](id<MTLTexture> from, uint64_t after, std::vector<id<MTLBuffer>> &to) {
        id<MTLBuffer> b = [chip newBufferWithLength:W * H * 4 options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [copies commandBuffer];
        [cb encodeWaitForEvent:event value:after];
        id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
        [e copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:W * 4 destinationBytesPerImage:W * H * 4];
        [e endEncoding];
        [cb commit];
        all.push_back(cb);
        to.push_back(b);
        return cb;
    };
    std::vector<std::vector<id<MTLCommandBuffer>>> readers(SETS);
    std::vector<uint32_t> row(size_t(W) * H); std::vector<float> z(size_t(RW) * RH); std::vector<__fp16> m(size_t(RW) * RH * 2);
    for (int n = 0; n <= PAIRS; n++) {
        const int at = n % (SETS + 1), was = (n + SETS) % (SETS + 1), set = n % SETS;
        // What is written for this one nobody may still read: that is what the bridge's places are for.
        for (id<MTLCommandBuffer> r : readers[size_t(set)]) [r waitUntilCompleted];
        readers[size_t(set)].clear();
        for (unsigned y = 0; y < H; y++) for (unsigned x = 0; x < W; x++) row[size_t(y) * W + x] = packed(round ? round_it(x, int(y), n) : colour(int(x), int(y), n), ten);
        for (unsigned y = 0; y < RH; y++) for (unsigned x = 0; x < RW; x++) {
            const int fx = int((x + 0.5f) * W / RW), fy = int((y + 0.5f) * H / RH);
            const bool front = round ? car(fx, fy) : in_front(fx, fy, n);
            z[size_t(y) * RW + x] = front ? 0.10f : round ? 0.01f + 0.05f * float(std::max(0, fy - 420)) / 1020 : 0.02f;
            m[(size_t(y) * RW + x) * 2] = __fp16((round ? front ? 0.0 : speed(fy) : front ? 34.0 : 12.0) / W);     // a part of the picture's width, from now to before
            m[(size_t(y) * RW + x) * 2 + 1] = 0;
        }
        [color[at] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:row.data() bytesPerRow:W * 4];
        [raw_depth[at] replaceRegion:MTLRegionMake2D(0, 0, RW, RH) mipmapLevel:0 withBytes:z.data() bytesPerRow:RW * 4];
        [raw_motion[at] replaceRegion:MTLRegionMake2D(0, 0, RW, RH) mipmapLevel:0 withBytes:m.data() bytesPerRow:RW * 4];
        struct redstone_picture p = {};
        id<MTLFence> own = [chip newFence], last = own;
        p.now = color[at]; p.before = color[was]; p.depth = depth[at]; p.motion = motion[at]; p.out = out[set]; p.fence = own; p.fov = 50; p.reset = !n;
        p.take = redstone_take_args(RW, RH, float(RW), float(RH), 0.1f, 1000, 1);
        id<MTLCommandBuffer> cb = [queue commandBuffer], end = cb, acts[2] = { nil, nil };
        id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
        [e setComputePipelineState:take];
        id<MTLTexture> const four[4] = { raw_depth[at], raw_motion[at], depth[at], motion[at] };
        for (NSUInteger i = 0; i < 4; i++) [e setTexture:four[i] atIndex:i];
        [e setBytes:&p.take length:sizeof p.take atIndex:0];
        [e dispatchThreadgroups:MTLSizeMake((RW + 7) / 8, (RH + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [e updateFence:own];
        [e endEncoding];
        struct redstone_ahead *way = nullptr;
        const int got = over ? redstone_ahead(cb, &p, &way, why, sizeof why) : redstone_make(cb, &p, why, sizeof why);
        if (got != (n ? 1 : 0)) no(why);
        if (!n) { [cb commit]; all.push_back(cb); continue; }
        if (over) {
            for (id<MTLCommandBuffer> __strong &a : acts) a = [queue commandBuffer];
            last = [chip newFence];
            if (!redstone_act(way, 1, acts[0], nil, why, sizeof why) || !redstone_act(way, 2, acts[1], last, why, sizeof why)) no(why);
            end = acts[1];
        }
        size_t first = 0;
        int used = 0;
        uint64_t soon = 0;
        id<MTLTexture> made[MOST];
        if (quick) {
            made[0] = beside[set][used++];
            if (!redstone_times(cb, way, parts[0], p.before, p.now, nil, made[0], own, why, sizeof why)) no(why);
            [cb encodeSignalEvent:event value:soon = ++number];
            first = 1;
        }
        for (size_t i = first; i < parts.size(); i++) {
            made[i] = parts[i] == 0.5f ? out[set] : beside[set][used++];
            if (parts[i] != 0.5f && !redstone_times(end, way, parts[i], p.before, p.now, out[set], made[i], last, why, sizeof why)) no(why);
        }
        const uint64_t done = ++number;
        [end encodeSignalEvent:event value:done];
        for (size_t i = 0; i < parts.size(); i++) { readers[size_t(set)].push_back(copy(made[i], i < first ? soon : done, early)); pair_of.push_back(n); part_of.push_back(parts[i]); }
        [cb commit];
        all.push_back(cb);
        if (over) {
            [cb waitUntilCompleted];
            for (int act = 1; act < 3; act++) {
                if (!redstone_network(way, act - 1, why, sizeof why)) no(why);
                [acts[act - 1] commit];
                [acts[act - 1] waitUntilCompleted];
                all.push_back(acts[act - 1]);
            }
            redstone_let_go(way);
        }
        // And once more, when the next pair may be at work already
        for (size_t i = 0; i < parts.size(); i++) readers[size_t(set)].push_back(copy(made[i], done, late));
    }
    for (id<MTLCommandBuffer> cb : all) { [cb waitUntilCompleted]; if (cb.status != MTLCommandBufferStatusCompleted) no(name + ": the graphics chip gave up: " + (cb.error.localizedDescription.UTF8String ?: "?")); }

    const int one = ten ? 4 : 1;
    if (round) {
        // Broken: a place far from what is there at that time, though two points to either side of it would be right as well. A mark where none is: that is one seen twice.
        struct { double broken = 0, marks = 0; int n = 0; } of[3];           // the early one, those beside the middle, the middle
        for (size_t k = 0; k < early.size(); k++) {
            const uint32_t *a = static_cast<const uint32_t *>(early[k].contents);
            const double time = pair_of[k] - 1 + double(part_of[k]);
            size_t broken = 0, marks = 0;
            for (unsigned y = 4; y < H - 4; y++) for (unsigned x = 70; x < W - 70; x++) {
                const Colour c = taken(a[size_t(y) * W + x], ten);
                int off = 9999;
                bool near_mark = false;
                for (int d = -3; d <= 3; d++) {
                    const Colour s = round_it(double(x) + d, int(y), time);
                    off = std::min(off, std::max({ std::abs(c.r / one - s.r), std::abs(c.g / one - s.g), std::abs(c.b / one - s.b) }));
                    near_mark = near_mark || s.r > 150;
                }
                broken += off > 30;
                marks += c.r / one > 140 && !near_mark;
            }
            auto &to = of[quick && k % parts.size() == 0 ? 0 : part_of[k] == 0.5f ? 2 : 1];
            to.broken += 1e6 * double(broken) / (double(W - 140) * (H - 8)); to.marks += 1e6 * double(marks) / (double(W - 140) * (H - 8)); to.n++;
        }
        static const char *const which[3] = { "the early one", "those beside the middle", "the middle" };
        for (int i = 0; i < 3; i++) if (of[i].n) printf("  %s: %s, %d pictures: %.0f of a million places broken, %.0f show a mark where none is\n", name.c_str(), which[i], of[i].n, of[i].broken / of[i].n, of[i].marks / of[i].n);
        // Those beside the middle are made out of it, and may be little worse than it. The early one is only told: in the game it breaks on a road (WINMAC_FG_EARLY), but this drawn one has a motion that is right everywhere,
        // and does not show that.
        if (of[1].n && of[2].n) is(of[1].broken / of[1].n < 1.5 * of[2].broken / of[2].n + 2000 && of[1].marks / of[1].n < 1.5 * of[2].marks / of[2].n + 500, name + ": those beside the middle are broken where the middle is not");
        return;
    }
    size_t other = 0, beyond = 0, pink = 0;
    double most_off = 0;
    for (size_t k = 0; k < early.size(); k++) {
        const uint32_t *a = static_cast<const uint32_t *>(early[k].contents), *b = static_cast<const uint32_t *>(late[k].contents);
        const int n = pair_of[k];
        const Colour low = range(n).first, high = range(n).second;
        size_t here_pink = 0, here_beyond = 0;
        double off = 0;
        unsigned top = H, bottom = 0;
        for (unsigned y = 0; y < H; y++) for (unsigned x = 0; x < W; x++) {
            const size_t i = size_t(y) * W + x;
            other += a[i] != b[i];
            const Colour c = taken(a[i], ten);
            const auto out_of = [&](int v, int l, int h) { return v < (l - 6) * one || v > (h + 6) * one; };
            const bool wrong = out_of(c.r, low.r, high.r) || out_of(c.g, low.g, high.g) || out_of(c.b, low.b, high.b), is_pink = c.g < std::max(c.r, c.b) + 10 * one;
            here_beyond += wrong; here_pink += is_pink;
            if (wrong || is_pink) { top = std::min(top, y); bottom = std::max(bottom, y); }
            const Colour s = colour(int(x), int(y), n);
            off += std::abs(c.g / double(one) - s.g);
        }
        beyond += here_beyond; pink += here_pink;
        most_off = std::max(most_off, off / (double(W) * H));
        if (here_beyond || here_pink) printf("  %s: pair %d, at %.2f: %zu pixels beyond what is in the real ones, %zu pink, in rows %u to %u\n", name.c_str(), n, part_of[k], here_beyond, here_pink, top, bottom);
    }
    printf("  %s: %zu pictures, %zu pixels read too early, %zu beyond, %zu pink\n", name.c_str(), early.size(), other, beyond, pink);
    is(!other, name + ": a picture that was told to be done was written to later");
    is(!pink && !beyond, name + ": colours that are in neither of the real pictures");
    is(most_off < 40, name + ": nothing like the real pictures");
}

int main()
{
    @autoreleasepool {
        chip = MTLCreateSystemDefaultDevice();
        static char why[400] = "";
        if (!redstone_there(chip, why, sizeof why)) no(why);
        const auto until = [](int (^there_yet)(void), double seconds) { int got = 0; const auto t = CFAbsoluteTimeGetCurrent(); while (!(got = there_yet()) && CFAbsoluteTimeGetCurrent() - t < seconds) usleep(2000); return got; };
        for (int i = 0; i < 5000 && !redstone_take_program(1); i++) usleep(2000);
        if (!redstone_take_program(1)) no("no program for depth and motion");
        for (int hdr = 0; hdr < 2; hdr++) {
            const MTLPixelFormat asked = hdr ? MTLPixelFormatRGBA16Float : MTLPixelFormatBGRA8Unorm, format = hdr ? MTLPixelFormatRGB10A2Unorm : MTLPixelFormatBGRA8Unorm;
            if (until(^{ return redstone_ready(asked, W, H, RW, RH, why, sizeof why); }, 90) != 1) no(why);
            if (until(^{ return redstone_times_ready(asked, W, H); }, 60) != 1) no("no pictures at other times");
            const bool engine = until(^{ return redstone_neural(); }, 20);
            if (!engine) printf("  the Neural Engine: not tested here\n");
            for (int over = 0; over < (engine ? 2 : 1); over++) @autoreleasepool {
                for (int quick = 0; quick < 2; quick++) @autoreleasepool {      // with the early one, and with all of them behind the networks (WINMAC_FG_EARLY=0)
                    run(format, over, { 1 / 3.0f, 2 / 3.0f }, quick);
                    run(format, over, { 0.25f, 0.5f, 0.75f }, quick);
                    if (!hdr) run(format, over, { 0.25f, 0.5f, 0.75f }, quick, true);
                }
            }
        }
        printf("redstone-several-gpu: %d wrong\n", bad);
        fflush(stdout);
        _exit(bad != 0);
    }
}
MM
/usr/bin/clang++ -arch "$(uname -m)" -std=c++20 -mmacosx-version-min=15.0 -O2 -fobjc-arc -Wall -Wextra -Werror -I"$tools/metal/bridge" "$work/test.mm" -framework Metal -framework Foundation -framework CoreGraphics -framework IOSurface -o "$work/test"
[ "$(uname -m)" != arm64 ] || sh "$tools/macos/redstone/engine.sh" "$work/redstone-engine.dylib"
[ "${REDSTONE_BUILD_ONLY:-0}" = 0 ] || { echo "redstone-several-gpu: built"; exit 0; }
WINMAC_REDSTONE_FG=1 WINMAC_REDSTONE_NEURAL="${WINMAC_REDSTONE_NEURAL:-1}" "$work/test"
