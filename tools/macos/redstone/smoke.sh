#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# A short test of AMD Redstone's folder on this Mac's graphics chip, without a window and without a title:
#   tools/macos/redstone/smoke.sh FOLDER [--json] [--way NAME] [--size 2560x1440] [--render 1472x828] [--neural]
# Six made-up pictures go through the same steps as in a title (tools/metal/bridge/redstone-net.h). Where the picture between two of them has to be is
# known, so every made one is held against it: a wrong number anywhere in the network shows. Takes a few seconds, and the graphics chip works for a small part
# of them. Shown are 1920x1080 and rendered 1280x720 unless told otherwise. 0: the folder works here. 1: it does not, and the line says why.
# --neural: every picture is made a second time, with both networks on the Neural Engine (redstone-neural.h), and held against the first one and against the real one. The graphics
# chip gets that picture in three orders of its own. Said is what each of them took, what the two calls of the Neural Engine took, and after how long the picture was there.
set -e
folder="$1"
[ -n "$folder" ] || { echo "usage: $0 FOLDER [--json] [--way NAME] [--size 2560x1440] [--render 1472x828] [--neural]" >&2; exit 2; }
shift
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -r "$work"' EXIT
no() { if [ "$json" = 1 ]; then printf '{"ok":false,"way":"","ms":0,"build_s":0,"why":"%s"}\n' "$1"; else echo "AMD Redstone does not work here: $1"; fi; exit 1; }
json=0; case " $* " in *" --json "*) json=1 ;; esac
case " $* " in *" --neural "*)
    size=1920x1080; before=
    for a in "$@"; do [ "$before" != --size ] || size="$a"; before="$a"; done
    /usr/bin/python3 -E -s -B "$here/neural.py" --check "$folder" "$size" > /dev/null || /usr/bin/python3 -E -s -B "$here/neural.py" --make "$folder" "$size" > "$work/said" ||
        { cat "$work/said" >&2; no "the models for the Neural Engine were not made"; }
    "$here/engine.sh" "$work/engine.dylib" 2> "$work/said" || { head -20 "$work/said" >&2; no "the library for the Neural Engine was not built"; }
    export REDSTONE_ENGINE="$work/engine.dylib" ;;
esac
cat > "$work/smoke.mm" <<'MM'
#include "redstone-engine.h"
#include "redstone-net.h"
#include <ctime>
enum { PICTURES = 6 };
static int W = 1920, H = 1080, SW = 1280, SH = 720;    // shown and rendered
static const double LONGEST = 100;               // of one command buffer, in ms: a chip that needs longer is not asked again
static double now() { return double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1e9; }
static std::string way_name;
static double open_s = 0;
static bool as_json = false;
static std::string neural_said;                  // what --neural adds to the last line
[[noreturn]] static void end(bool ok, double ms, double ours, double net, bool same, const std::string &why)
{
    std::string clean;
    for (char c : why) clean += c == '"' || c == '\\' || (unsigned char)c < 32 ? ' ' : c;
    if (as_json) printf("{\"ok\":%s,\"way\":\"%s\",\"ms\":%.2f,\"build_s\":%.2f,\"off\":%.3f,\"off_net\":%.3f,\"exact\":%s%s,\"why\":\"%s\"}\n", ok ? "true" : "false", way_name.c_str(), ms, open_s, ours, net, same ? "true" : "false", neural_said.c_str(), clean.c_str());
    else if (ok) printf("AMD Redstone works here: the way %s, %.2f ms for a picture, made ready in %.1f s, %.2f and %.2f of 255 off%s%s\n", way_name.c_str(), ms, open_s, ours, net, same ? ", every byte as expected" : "", neural_said.c_str());
    else printf("AMD Redstone does not work here: %s\n", clean.c_str());
    fflush(stdout);
    _exit(ok ? 0 : 1);
}
// A wall with a pattern goes by, a box before it goes its own way, and in a window something moves that no motion vector tells of, like a mirror: there
// only the network can find the way. t: in half pictures. Whole numbers only: the same picture on every Mac. Both are at the same place of a picture of any size, and
// everything moves by as many pixels shown.
static int part(int n) { return n * H / 1080; }
// Below 1664x936 two thirds of it: so many pixels are a longer way there, too long for the box and the window.
static int goes(int pixels) { return W * H < 1664 * 936 ? pixels * 2 / 3 : pixels; }
static bool in_box(int x, int y, int t) { return x >= part(1400) - goes(12) * t && x < part(1730) - goes(12) * t && y >= part(420) + goes(6) * t && y < part(680) + goes(6) * t; }
static bool in_window(int x, int y) { return x >= part(240) && x < part(880) && y >= part(560) && y < part(960); }
static uint32_t dot(int x, int y) { uint32_t h = uint32_t(x) * 73856093u ^ uint32_t(y) * 19349663u; h ^= h >> 13; h *= 0x5bd1e995u; return (h ^ (h >> 15)) & 63; }
static int soft(int x, int y, int cell)
{
    const int a = x / cell, b = y / cell, fx = x % cell, fy = y % cell;
    return int((dot(a, b) * uint32_t((cell - fx) * (cell - fy)) + dot(a + 1, b) * uint32_t(fx * (cell - fy)) + dot(a, b + 1) * uint32_t((cell - fx) * fy) + dot(a + 1, b + 1) * uint32_t(fx * fy)) / uint32_t(cell * cell));
}
static std::vector<uint8_t> color(int t)
{
    std::vector<uint8_t> p(size_t(W * H * 4));
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        const bool box = in_box(x, y, t);
        const bool window = !box && in_window(x, y);
        const int u = box ? x + goes(12) * t : window ? x - goes(3) * t + 640 : x + goes(6) * t + 64, v = box ? y - goes(6) * t : window ? y + goes(2) * t : y;
        const int n = soft(u, v, 7), m = soft(u, v, 40);
        uint8_t *c = &p[size_t(y * W + x) * 4];
        c[0] = uint8_t(box ? 20 + n : window ? 110 + 2 * m : 60 + n + m);
        c[1] = uint8_t(box ? 40 + 80 * ((u / 18 + v / 18) & 1) + n : 40 + n + 2 * m);
        c[2] = uint8_t(box ? 170 + n : 60 + 70 * ((u / 24 + v / 24) & 1) + n);
        c[3] = 255;
    }
    return p;
}
// How far off a picture is on average, of 255, without its edge: what comes in there nobody can know.
static double off(const std::vector<uint8_t> &a, const std::vector<uint8_t> &b)
{
    uint64_t sum = 0, n = 0;
    for (int y = 48; y < H - 48; y++) for (int x = 48; x < W - 48; x++) for (int i = 0; i < 3; i++) { const size_t at = size_t(y * W + x) * 4 + size_t(i); sum += uint64_t(abs(a[at] - b[at])); n++; }
    return double(sum) / double(n);
}
static double middle(std::vector<double> v) { std::sort(v.begin(), v.end()); return v.empty() ? 0 : v[v.size() / 2]; }
// The second way of the same pictures: three orders for the graphics chip, and between them the two calls of the Neural Engine. Each order is given away when the one before it is done
// and its numbers are there, so nothing waits on the graphics chip.
struct Neural {
    rsengine::Engine engine;
    RSNet *net = nullptr;                        // closed first: it looks at the engine's memory
    __strong id<MTLCommandQueue> before = nil, behind = nil;
    __strong id<MTLTexture> out = nil;
    std::vector<double> acts[rsnet::ACTS], calls[2], ready;
    double ours = 0, plain = 0, mean = 0, over = 0;
    int most = 0;
    ~Neural() { rs_close(net); }
    double run(id<MTLCommandBuffer> commands)
    {
        [commands commit];
        [commands waitUntilCompleted];
        if (commands.status != MTLCommandBufferStatusCompleted) end(false, 0, 0, 0, false, "the graphics chip gave up beside the Neural Engine: " + rsnet::string_of(commands.error));
        const double ms = (commands.GPUEndTime - commands.GPUStartTime) * 1e3;
        if (ms > LONGEST) end(false, ms, 0, 0, false, rsnet::text("an order beside the Neural Engine took %.0f ms", ms));
        return ms;
    }
    void picture(RSInput in, const RSFrame &frame, bool first)
    {
        char why[400] = "";
        std::string wrong;
        rsnet::Turn turn;
        in.output = out;
        const double began = now();
        id<MTLCommandBuffer> commands = [before commandBuffer];
        const int got = rs_act(net, 0, commands, &in, &frame, turn, why, sizeof why);
        if (got != !first) end(false, 0, 0, 0, false, got < 0 ? why : "the history of the second way does not begin with the second picture");
        double ms[rsnet::ACTS] = { run(commands), 0, 0 }, call[2] = { 0, 0 };
        for (int act = 1; got && act < rsnet::ACTS; act++) {
            const double asked = now();
            if (!(act == 1 ? engine.first(wrong) : engine.second(wrong))) end(false, 0, 0, 0, false, "the Neural Engine gave up: " + wrong);
            call[act - 1] = (now() - asked) * 1e3;
            commands = [behind commandBuffer];
            if (rs_act(net, act, commands, nullptr, nullptr, turn, why, sizeof why) != 1) end(false, 0, 0, 0, false, why);
            ms[act] = run(commands);
        }
        if (!got) return;
        for (int i = 0; i < rsnet::ACTS; i++) acts[i].push_back(ms[i]);
        for (int i = 0; i < 2; i++) calls[i].push_back(call[i]);
        ready.push_back((now() - began) * 1e3);
    }
    // Against the same picture made by the graphics chip alone, all of it: a fault in moving the numbers over would show at an edge
    void compare(const std::vector<uint8_t> &chip, const std::vector<uint8_t> &real, bool own)
    {
        std::vector<uint8_t> made(size_t(W * H * 4));
        [out getBytes:made.data() bytesPerRow:NSUInteger(W) * 4 fromRegion:MTLRegionMake2D(0, 0, NSUInteger(W), NSUInteger(H)) mipmapLevel:0];
        uint64_t sum = 0, far = 0;
        for (size_t i = 0; i < made.size(); i += 4) {
            int worst = 0;
            for (size_t k = 0; k < 3; k++) { const int d = abs(made[i + k] - chip[i + k]); sum += uint64_t(d); worst = std::max(worst, d); }
            far += worst > 4;
            most = std::max(most, worst);
        }
        mean = std::max(mean, double(sum) / double(W * H * 3));
        over = std::max(over, 100.0 * double(far) / double(W * H));
        double &off_real = own ? ours : plain;
        off_real = std::max(off_real, off(made, real));
    }
    void say()
    {
        const double a = middle(acts[0]), b = middle(acts[1]), c = middle(acts[2]), first = middle(calls[0]), second = middle(calls[1]);
        neural_said = as_json ? rsnet::text(",\"neural\":{\"acts\":[%.2f,%.2f,%.2f],\"calls\":[%.2f,%.2f],\"ready\":%.2f,\"off\":%.3f,\"off_net\":%.3f,\"mean\":%.3f,\"over4\":%.3f,\"most\":%d}", a, b, c, first, second, middle(ready), ours, plain, mean, over, most)
            : rsnet::text("\n  with both networks on the Neural Engine: the graphics chip %.2f + %.2f + %.2f = %.2f ms, the Neural Engine %.2f + %.2f ms, there after %.2f ms\n", a, b, c, a + b + c, first, second, middle(ready)) +
              rsnet::text("  %.2f and %.2f of 255 off the real picture, %.2f off the other way (%.2f %% of the points by more than 4, the worst by %d)", ours, plain, mean, over, most);
    }
};
// A motion in pixels shown, 12 to the left for example, as motion vectors have it: 16-bit floats in rendered pixels, from now to before
static uint16_t vector_of(int shown, int rendered, int size) { const __fp16 v = __fp16(float(shown) * float(rendered) / float(size)); uint16_t bits; memcpy(&bits, &v, 2); return bits; }
int main(int argc, char **argv)
{
    @autoreleasepool {
        const char *way = nullptr;
        bool beside = false;
        for (int i = 2; i < argc; i++) {
            if (!strcmp(argv[i], "--json")) as_json = true;
            else if (!strcmp(argv[i], "--neural")) beside = true;
            else if (!strcmp(argv[i], "--way") && i + 1 < argc) way = argv[++i];
            else if (!strcmp(argv[i], "--size") && i + 1 < argc) { if (sscanf(argv[++i], "%dx%d", &W, &H) != 2) W = H = 0; }
            else if (!strcmp(argv[i], "--render") && i + 1 < argc) { if (sscanf(argv[++i], "%dx%d", &SW, &SH) != 2) SW = SH = 0; }
        }
        unsetenv("WINMAC_REDSTONE_LINEAR");
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> queue = [device newCommandQueue];
        if (!queue) end(false, 0, 0, 0, false, "no graphics chip");
        char why[400] = "";
        const double began = now();
        RSNet *net = rs_open(device, @(argv[1]), MTLPixelFormatBGRA8Unorm, { unsigned(W), unsigned(H), unsigned(SW), unsigned(SH) }, way, why, sizeof why);
        open_s = now() - began;
        if (!net) end(false, 0, 0, 0, false, why);
        way_name = rs_way(net);
        const auto texture = [&](MTLPixelFormat format, int w, int h) {
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:NSUInteger(w) height:NSUInteger(h) mipmapped:NO];
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            d.storageMode = MTLStorageModeShared;
            id<MTLTexture> t = [device newTextureWithDescriptor:d];
            if (!t) end(false, 0, 0, 0, false, "no memory");
            return t;
        };
        id<MTLTexture> colors[2], depths[2], motion = texture(MTLPixelFormatRG16Float, SW, SH), out = texture(MTLPixelFormatBGRA8Unorm, W, H);
        for (int i = 0; i < 2; i++) { colors[i] = texture(MTLPixelFormatBGRA8Unorm, W, H); depths[i] = texture(MTLPixelFormatR32Float, SW, SH); }
        std::unique_ptr<Neural> neural;
        if (beside) {
            neural = std::make_unique<Neural>();
            const char *library = getenv("REDSTONE_ENGINE");
            NSString *models = [NSString stringWithFormat:@"%s/neural/%dx%d", argv[1], W, H];
            std::string wrong;
            if (!neural->engine.open(library ? library : "", models.UTF8String, unsigned(W), unsigned(H), true, wrong)) end(false, 0, 0, 0, false, "the Neural Engine: " + wrong);
            neural->net = rs_open(device, @(argv[1]), MTLPixelFormatBGRA8Unorm, { unsigned(W), unsigned(H), unsigned(SW), unsigned(SH) }, way_name.c_str(), why, sizeof why);
            RSSurface fields[rsnet::SURFACES];
            for (int i = 0; i < rsnet::SURFACES; i++) fields[i].surface = neural->engine.surface(i, fields[i].w, fields[i].h);
            if (!neural->net || !rs_neural_open(neural->net, @(argv[1]), models, fields, why, sizeof why)) end(false, 0, 0, 0, false, why);
            neural->out = texture(MTLPixelFormatBGRA8Unorm, W, H);
            neural->before = queue;
            neural->behind = [device newCommandQueue];
            if (!neural->behind) end(false, 0, 0, 0, false, "no second queue");
        }
        // The camera goes sideways: a point at near / distance 1/64 moves by 12 pixels shown, as the wall does.
        id<MTLBuffer> camera = [device newBufferWithLength:208 options:MTLResourceStorageModeShared];
        id<MTLFence> fence = [device newFence];
        if (!camera || !fence) end(false, 0, 0, 0, false, "no memory");
        float *m = static_cast<float *>(camera.contents);
        memset(m, 0, 208);
        for (int k : { 0, 16, 36 }) for (int i = 0; i < 4; i++) m[k + 5 * i] = 1;
        const float step = 2 * float(goes(12)) * 64 / float(W);
        m[8] = -step; m[16 + 8] = step; m[36 + 8] = step;
        const uint32_t shown[2] = { uint32_t(W), uint32_t(H) };
        memcpy(m + 32, shown, 8);

        std::vector<double> times;
        double ours = 0, plain = 0;
        CC_SHA256_CTX sum;
        CC_SHA256_Init(&sum);
        for (int k = 0; k < PICTURES; k++) @autoreleasepool {
            std::vector<float> z(size_t(SW * SH));
            std::vector<uint16_t> v(size_t(SW * SH * 2));
            for (int y = 0; y < SH; y++) for (int x = 0; x < SW; x++) {
                const bool box = in_box((2 * x + 1) * W / (2 * SW), (2 * y + 1) * H / (2 * SH), 2 * k);       // the pixel shown at the middle of this one
                const size_t at = size_t(y * SW + x);
                z[at] = box ? 0.0625f : 0.015625f;
                v[2 * at] = vector_of(goes(box ? 24 : 12), SW, W);
                v[2 * at + 1] = vector_of(goes(box ? -12 : 0), SH, H);
            }
            [colors[k & 1] replaceRegion:MTLRegionMake2D(0, 0, NSUInteger(W), NSUInteger(H)) mipmapLevel:0 withBytes:color(2 * k).data() bytesPerRow:NSUInteger(W) * 4];
            [depths[k & 1] replaceRegion:MTLRegionMake2D(0, 0, NSUInteger(SW), NSUInteger(SH)) mipmapLevel:0 withBytes:z.data() bytesPerRow:NSUInteger(SW) * 4];
            [motion replaceRegion:MTLRegionMake2D(0, 0, NSUInteger(SW), NSUInteger(SH)) mipmapLevel:0 withBytes:v.data() bytesPerRow:NSUInteger(SW) * 4];
            const bool own = k < 4;              // the last two with AMD's own last step, which takes the network's picture everywhere
            RSInput in = {};
            in.color = colors[k & 1];
            in.color_before = k ? colors[!(k & 1)] : nil;
            in.depth = depths[k & 1];
            in.depth_before = k && own ? depths[!(k & 1)] : nil;
            in.motion = motion;
            in.output = out;
            in.camera = camera;
            in.fence = fence;
            RSFrame frame = rs_frame();
            frame.reset = k == 0;
            id<MTLCommandBuffer> commands = [queue commandBuffer];
            const int got = rs_encode(net, commands, &in, &frame, why, sizeof why);
            if (got < 0) end(false, 0, 0, 0, false, why);
            [commands commit];
            [commands waitUntilCompleted];
            if (commands.status != MTLCommandBufferStatusCompleted) end(false, 0, 0, 0, false, "the graphics chip gave up: " + rsnet::string_of(commands.error));
            const double ms = (commands.GPUEndTime - commands.GPUStartTime) * 1e3;
            if (ms > LONGEST) end(false, ms, 0, 0, false, rsnet::text("a picture took %.0f ms", ms));
            if (got != (k > 0)) end(false, ms, 0, 0, false, "the history does not begin with the second picture");
            if (neural) neural->picture(in, frame, k == 0);
            if (!k) continue;
            times.push_back(ms);
            std::vector<uint8_t> made(size_t(W * H * 4));
            [out getBytes:made.data() bytesPerRow:NSUInteger(W) * 4 fromRegion:MTLRegionMake2D(0, 0, NSUInteger(W), NSUInteger(H)) mipmapLevel:0];
            CC_SHA256_Update(&sum, made.data(), CC_LONG(made.size()));
            double &worst = own ? ours : plain;
            const std::vector<uint8_t> real = color(2 * k - 1);
            worst = std::max(worst, off(made, real));
            if (neural) neural->compare(made, real, own);
        }
        if (getenv("SMOKE_SUM")) {              // for whoever changes the pictures: how far off is it without a network, the mean of the two?
            const std::vector<uint8_t> a = color(2 * PICTURES - 4), b = color(2 * PICTURES - 2);
            std::vector<uint8_t> mean(a.size());
            for (size_t i = 0; i < a.size(); i++) mean[i] = uint8_t((a[i] + b[i]) / 2);
            fprintf(stderr, "the mean of two pictures: %.2f\n", off(mean, color(2 * PICTURES - 3)));
        }
        rs_close(net);
        if (neural) neural->say();
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(digest, &sum);
        char hex[2 * sizeof digest + 1] = "";
        for (size_t i = 0; i < sizeof digest; i++) snprintf(hex + 2 * i, 3, "%02x", digest[i]);
        std::sort(times.begin(), times.end());
        const double ms = times[times.size() / 2];
        // The pictures of each way, byte for byte, as an M5 Pro made them. Another chip may round differently: there the distance decides.
        static const struct { int w, sw; const char *m5, *simd; } known[] = {              // simd32 makes the same as simd
            { 1920, 1280, "e2e3e4f1fd11ac438b7ea49a5e4c5795bce59611e5473bbcbcecab20e72f0757", "79851ccbb11b1d41d7c374a7b302bd3cca062dd1cb3f2d480044dfe63dc62a78" },
            { 2560, 1280, "1cd89dfd3bdf3041831b9edf7452fe795d250e4aa64279b50b0490bef1a52751", "85aeb2704b3af280a4e4efec3f41cc0654b84fd87f3de4060f74574fb38d6041" },
            { 3840, 1920, "d794def31577cde61614893a0b7e3a92d12b7c531f7af5bc817081c8cf11e1a3", "779e0be9e4eb9a8fd571cbf2047631e3b4743b3629e6d2501fc403a9d14b4b5f" } };
        bool same = false;
        for (const auto &one : known) same = same || (W == one.w && 9 * W == 16 * H && SW == one.sw && 9 * SW == 16 * SH && !strcmp(way_name == "m5" ? one.m5 : one.simd, hex));
        if (getenv("SMOKE_SUM")) fprintf(stderr, "%s %s\n", way_name.c_str(), hex);
        const double most_ours = 1.4, most_net = 1.3;       // all three ways are well below on an M5 Pro, the mean of two pictures is many times that
        const bool good = ours <= most_ours && plain <= most_net;
        // Different rounding alone gives less than half of this; numbers in the wrong place give many times that.
        if (good && neural && (neural->ours > most_ours || neural->plain > most_net || neural->mean > 1.0))
            end(false, ms, ours, plain, same, rsnet::text("with the Neural Engine the pictures are %.2f and %.2f of 255 off, and %.2f off the ones without it", neural->ours, neural->plain, neural->mean));
        end(good, ms, ours, plain, same, good ? "" : rsnet::text("the pictures are %.2f and %.2f of 255 off, at most %.2f and %.2f are expected", ours, plain, most_ours, most_net));
    }
}
MM
/usr/bin/clang++ -arch arm64 -std=c++20 -mmacosx-version-min=15.0 -O2 -fobjc-arc -Wall -Wextra -I"$here/../../metal/bridge" "$work/smoke.mm" -framework Metal -framework Foundation -o "$work/smoke" 2> "$work/said" ||
    { head -20 "$work/said" >&2; no "the test program was not built (are the Xcode command line tools there?)"; }
[ ! -s "$work/said" ] || cat "$work/said" >&2
"$work/smoke" "$folder" "$@"
