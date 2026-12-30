#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Which of WinMac's own ways through FSR 4 (ways.py, net.py, inline_steps.py, simd_kernels.py) are faster on this Mac's GPU, and what FSR 4 costs more
# than MetalFX temporal here. For Apple families 7 to 9 (M1 to M4); a few seconds, without a window.
#   sh tune.sh RESULT.json
#   sh tune.sh --test RESULT.json    on an M5 too, where it compares the wide last step; then every way's pictures at the sizes games use, chosen or not
# install.sh runs it once the bridge is built, and the launch scripts hand the chosen names to the game as WINMAC_FSR4_WAYS (fsr4-ways.sh). All ways
# compute the same picture. On an M5 there is nothing to choose, and no file is written; WINMAC_FSR4_BACKEND=simd measures there all the same, to test this.
set -eu
test=0
if [ "${1:-}" = --test ]; then test=1; shift; fi
[ "$#" -eq 1 ] || { echo 'Usage: sh tune.sh [--test] RESULT.json' >&2; exit 2; }
here=$(cd "$(dirname "$0")" && pwd)
chip=$(/usr/sbin/sysctl -n machdep.cpu.brand_string)
case "$chip" in
    'Apple M'[1-4]|'Apple M'[1-4]' '*) ;;
    *) [ "${WINMAC_FSR4_BACKEND:-}" = simd ] || [ "$test" = 1 ] || { echo "fsr4: nothing to measure on this chip ($chip)"; exit 0; } ;;
esac
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
noted=$(cat "$here/../../../target/metal-fsr4/fsr4-root" 2>/dev/null || true)
export WINMAC_FSR4_ROOT="${WINMAC_FSR4_ROOT:-${noted:-$HOME/Library/Application Support/fsr4-native-macos}}" WINMAC_FSR4=1
arch="${WINMAC_BRIDGE_ARCH:-arm64}"        # the GPU's work is the same for both, and arm64 needs no Rosetta
[ "$arch" != aarch64 ] || arch=arm64
unset WINMAC_FSR4_WAYS WINMAC_FSR4_KERNELS WINMAC_FSR4_MODE WINMAC_FSR4_WIDE_POST
WINMAC_BRIDGE_ARCH="$arch" sh "$here/build.sh" "$WINMAC_FSR4_ROOT" "$tmp/adapter.o"
/usr/bin/clang++ -arch "$arch" -std=c++17 -fobjc-arc -mmacosx-version-min=26.0 -O2 -Wall -Wextra -I"$tmp" -framework Foundation -framework Metal \
    -framework MetalFX "$tmp/adapter.o" -x objective-c++ - -o "$tmp/probe" <<'PROBE'
// Measures each of WinMac's own ways through FSR 4 against the port's own steps, on a small made-up scene.
//   probe RESULT.json CHIP SUM_OF_THE_ADAPTER SUM_OF_THE_RUNTIME
// One picture is one job for the graphics chip, 1280x720 to 1920x1080, in the formats and through the Metal 4 entry the game uses. A name is chosen when it is
// clearly faster, on its own and on top of the others, and when the pictures are the same byte for byte. The choice is then compared once more in 4K,
// and with MetalFX temporal at both sizes.
#include "winmac_fsr4.h"
#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <map>
#include <stdexcept>
#include <string>
#include <vector>

namespace {
constexpr double kTooLong = 40;      // ms a picture. Then this is no place to try things, and the port's own steps stay
constexpr int kPictures = 36;        // two rounds of the jitter
using Clock = std::chrono::steady_clock;

void need(bool ok, const char *what) {
    if (!ok) throw std::runtime_error(what);
}
struct NotHere : std::runtime_error { using std::runtime_error::runtime_error; };       // no fault, there is only nothing to compare at this size
void possible(bool ok, const char *what) {
    if (!ok) throw NotHere(what);
}

const char *kScene = R"msl(
#include <metal_stdlib>
using namespace metal;
struct Shot { float2 jitter; float time, cut; };
kernel void scene(texture2d<float, access::write> color [[texture(0)]], texture2d<float, access::write> motion [[texture(1)]], device float *depth [[buffer(0)]],
                  constant Shot &s [[buffer(1)]], uint2 p [[thread_position_in_grid]]) {
    const float2 at = float2(p) + 0.5f + s.jitter, ball = at - float2(300 + 9 * s.time, 420 - 4 * s.time);
    const float x = at.x + 3 * s.time;
    const bool front = dot(ball, ball) < 150 * 150;
    float a = front ? 3 + 3 * sin(ball.x * 0.35f) * cos(ball.y * 0.27f) : 0.4f + 0.3f * sin(x * 0.9f * s.cut) * sin(at.y * 0.07f * s.cut) + 0.2f * (fmod(x + 2 * at.y, 23.0f) < 2);
    if (!front && fmod(x, 97.0f) < 1.2f) a = 14;                                                    // thin and bright, like a wire in the sun
    float4 c = float4(a, a * 0.7f + 0.05f, a * (front ? 0.1f : 0.9f) * s.cut, 1);
    if (all(p == uint2(77 + uint(s.time) * 3, 200))) c = float4(INFINITY, NAN, -INFINITY, 1);        // the adapter has to take these out
    color.write(c, p);
    motion.write(float4(front ? float2(-9, 4) : float2(-3, 0), 0, 0), p);
    depth[p.y * color.get_width() + p.x] = front ? 0.6f : 0.1f + 0.0001f * p.y;
}
)msl";

float halton(int i, int base) {
    float f = 1, r = 0;
    for (; i > 0; i /= base) r += (f /= base) * (i % base);
    return r;
}

double median(std::vector<double> v) {
    std::sort(v.begin(), v.end());
    return v.empty() ? 0 : (v[(v.size() - 1) / 2] + v[v.size() / 2]) / 2;
}
// How far the values usually are from their middle, for an even spread the same as the standard deviation. Single slow pictures do not count.
double spread(const std::vector<double> &v) {
    std::vector<double> away;
    for (double x : v) away.push_back(std::abs(x - median(v)));
    return 1.4826 * median(away);
}
bool clearly_faster(const std::vector<double> &percent) {
    return median(percent) < -1 && -median(percent) > 2 * spread(percent);
}

struct Bench {
    const int W, H, OW, OH;
    id<MTLDevice> device = MTLCreateSystemDefaultDevice();
    id<MTLCommandQueue> plain = [device newCommandQueue];                 // draws the scene and reads pictures back
    id<MTL4CommandQueue> queue = [device newMTL4CommandQueue];
    id<MTL4CommandAllocator> memory = [device newCommandAllocator];
    id<MTL4CommandBuffer> commands = [device newCommandBuffer];
    id<MTLComputePipelineState> draw;
    id<MTLTexture> color, depth, motion, output;
    id<MTLBuffer> flat, pixels;
    id<MTL4FXTemporalScaler> metalfx = nil;      // nil: this Mac has none for Metal 4
    float jx = 0, jy = 0, pre = 1;

    id<MTLTexture> texture(MTLPixelFormat format, int w, int h, MTLTextureUsage usage) {
        auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        d.usage = usage;
        return [device newTextureWithDescriptor:d];
    }
    Bench(int w, int h, int ow, int oh) : W(w), H(h), OW(ow), OH(oh) {
        need(plain && queue && memory && commands, "no Metal 4 queue");
        NSError *e = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:[NSString stringWithUTF8String:kScene] options:nil error:&e];
        draw = lib ? [device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"scene"] error:&e] : nil;
        const MTLTextureUsage both = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        color = texture(MTLPixelFormatRGBA16Float, W, H, both);
        motion = texture(MTLPixelFormatRG16Float, W, H, both);
        depth = texture(MTLPixelFormatDepth32Float_Stencil8, W, H, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
        output = texture(MTLPixelFormatRGBA16Float, OW, OH, both);
        flat = [device newBufferWithLength:size_t(W) * H * 4 options:MTLResourceStorageModePrivate];
        pixels = [device newBufferWithLength:size_t(OW) * OH * 8 options:MTLResourceStorageModeShared];
        id<MTLResidencySet> set = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&e];
        need(draw && color && motion && depth && output && flat && pixels && set, "no scene");
        MTLFXTemporalScalerDescriptor *d = [MTLFXTemporalScalerDescriptor new];
        d.colorTextureFormat = color.pixelFormat;
        d.depthTextureFormat = depth.pixelFormat;
        d.motionTextureFormat = motion.pixelFormat;
        d.outputTextureFormat = output.pixelFormat;
        d.inputWidth = W; d.inputHeight = H; d.outputWidth = OW; d.outputHeight = OH;
        d.autoExposureEnabled = YES;
        d.requiresSynchronousInitialization = YES;
        id<MTL4Compiler> compiler = [device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&e];
        if (compiler && [MTLFXTemporalScalerDescriptor supportsMetal4FX:device]) metalfx = [d newTemporalScalerWithDevice:device compiler:compiler];
        for (id<MTLTexture> t : {color, motion, depth, output}) [set addAllocation:t];
        [set commit];
        [queue addResidencySet:set];
    }
    void finish(id<MTLCommandBuffer> cb) {
        [cb commit];
        [cb waitUntilCompleted];
        need(cb.status == MTLCommandBufferStatusCompleted, "the scene failed");
    }
    bool cut(int n) const { return n == 0 || n == 23; }
    void scene(int n) {
        jx = halton(n % 18 + 1, 2) - 0.5f;
        jy = halton(n % 18 + 1, 3) - 0.5f;
        pre = 1 + 0.35f * std::sin(n * 0.7f);
        const float shot[4] = {jx, jy, float(n), n < 23 ? 1.0f : 1.7f};
        id<MTLCommandBuffer> cb = [plain commandBuffer];
        id<MTLComputeCommandEncoder> c = [cb computeCommandEncoder];
        [c setComputePipelineState:draw];
        [c setTexture:color atIndex:0];
        [c setTexture:motion atIndex:1];
        [c setBuffer:flat offset:0 atIndex:0];
        [c setBytes:shot length:sizeof shot atIndex:1];
        [c dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [c endEncoding];
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromBuffer:flat sourceOffset:0 sourceBytesPerRow:W * 4 sourceBytesPerImage:W * H * 4 sourceSize:MTLSizeMake(W, H, 1) toTexture:depth
             destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0) options:MTLBlitOptionDepthFromDepthStencil];
        [b endEncoding];
        finish(cb);
    }
    // One picture, the time of the graphics chip in ms. Each list of ways has its own history (winmac_fsr4_try).
    double picture(const std::string &ways, bool reset) {
        winmac_fsr4_try(ways.c_str());
        WinMacFSR4Frame f = {};
        f.owner = (__bridge const void *)device;
        f.color = color; f.depth = depth; f.motion = motion; f.output = output;
        f.inWidth = W; f.inHeight = H; f.outWidth = OW; f.outHeight = OH;
        f.jitterX = jx; f.jitterY = jy; f.mvScaleX = f.mvScaleY = 1;
        f.preExposure = pre;
        f.reset = reset; f.depthReversed = 1; f.autoExposure = 1;
        const bool ok = record([&] { return bool(winmac_fsr4_encode_mtl4(commands, queue, device, &f)); });
        possible(ok, "FSR 4 did not take the picture");
        return run();
    }
    // The same picture with MetalFX temporal, as the bridge asks for it on the Metal 4 queue
    double metalfx_picture(bool reset) {
        metalfx.colorTexture = color; metalfx.depthTexture = depth; metalfx.motionTexture = motion; metalfx.outputTexture = output;
        metalfx.inputContentWidth = W; metalfx.inputContentHeight = H;
        metalfx.jitterOffsetX = jx; metalfx.jitterOffsetY = jy;
        metalfx.motionVectorScaleX = metalfx.motionVectorScaleY = 1;
        metalfx.preExposure = pre;
        metalfx.depthReversed = YES;
        metalfx.reset = reset;
        record([&] { [metalfx encodeToCommandBuffer:commands]; return true; });
        return run();
    }
    template <typename Work> bool record(Work work) {
        [memory reset];
        [commands beginCommandBufferWithAllocator:memory];
        const bool ok = work();
        [commands endCommandBuffer];
        return ok;
    }
    // Commits what is recorded and waits for it; the time of the graphics chip in ms
    double run() {
        __block double ms = -1;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        MTL4CommitOptions *options = [MTL4CommitOptions new];
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> x) {
            if (!x.error) ms = (x.GPUEndTime - x.GPUStartTime) * 1000;
            dispatch_semaphore_signal(done);
        }];
        const id<MTL4CommandBuffer> list[] = {commands};
        [queue commit:list count:1 options:options];
        need(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) && ms >= 0, "the graphics chip reported an error");
        return ms;
    }
    const uint8_t *read() {
        id<MTLCommandBuffer> cb = [plain commandBuffer];
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromTexture:output sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(OW, OH, 1) toBuffer:pixels
             destinationOffset:0 destinationBytesPerRow:OW * 8 destinationBytesPerImage:size_t(OW) * OH * 8];
        [b endEncoding];
        finish(cb);
        return static_cast<const uint8_t *>(pixels.contents);
    }
};

struct Result { std::vector<double> ms, percent; };      // percent: each round against the first list of the same round

// In turns: every list has two pictures a round, and every other round goes the other way through the lists. The faster of the two counts: whatever else
// uses the graphics chip at that moment can only make a picture slower.
std::vector<Result> compare(Bench &b, const std::vector<std::string> &lists, int rounds, double seconds) {
    std::vector<Result> r(lists.size());
    const auto start = Clock::now();
    for (int n = 0; n < rounds; ++n) {
        if (n >= 6 && std::chrono::duration<double>(Clock::now() - start).count() > seconds) break;
        std::vector<double> now(lists.size());
        for (size_t k = 0; k < lists.size(); ++k) {
            const size_t i = n & 1 ? lists.size() - 1 - k : k;
            const double first = b.picture(lists[i], false), second = b.picture(lists[i], false);
            now[i] = std::min(first, second);
            possible(now[i] < kTooLong, "a picture takes too long here");
        }
        for (size_t i = 0; i < lists.size(); ++i) {
            r[i].ms.push_back(now[i]);
            r[i].percent.push_back(100 * (now[i] / now[0] - 1));
        }
    }
    return r;
}

// Is `more` clearly faster than `less`? Where something disturbs the measurement, the spread hides the answer, so that is measured again, three times at most.
bool gains(Bench &b, const std::string &less, const std::string &more, Clock::time_point until, Result *result = nullptr) {
    for (int n = 1;; ++n) {
        const Result r = compare(b, {less, more}, 12, 0.5)[1];
        if (result) *result = r;
        if (clearly_faster(r.percent)) return true;
        if (median(r.percent) >= -1 || n == 3 || Clock::now() > until) return false;
    }
}

// Two rounds of the jitter, with movement, a cut, a changing exposure and pixels that are no numbers
bool same_pictures(Bench &b, const std::string &ways, int first = 0, int pictures = kPictures) {
    std::vector<uint8_t> want(size_t(b.OW) * b.OH * 8);
    for (int n = first; n < first + pictures; ++n) @autoreleasepool {
        const bool cut = n == first || b.cut(n);
        b.scene(n);
        b.picture("", cut);
        memcpy(want.data(), b.read(), want.size());
        b.picture(ways, cut);
        if (memcmp(want.data(), b.read(), want.size())) return false;
    }
    return std::any_of(want.begin(), want.end(), [](uint8_t x) { return x != 0; });
}

NSString *text(const std::string &s) { return [NSString stringWithUTF8String:s.c_str()]; }
NSNumber *rounded(double v) { return @(std::round(v * 1000) / 1000); }
NSDictionary *numbers(const Result &r) {
    return @{@"ms": rounded(median(r.ms)), @"percent": rounded(median(r.percent)), @"spread": rounded(spread(r.percent)), @"rounds": @(r.ms.size())};
}

// Builds the passes of every list, and wakes the graphics chip up.
void warm_up(Bench &b, const std::vector<std::string> &lists) {
    b.scene(0);
    for (const auto &w : lists) for (int n = 0; n < 3; ++n) @autoreleasepool {
        const double ms = b.picture(w, n == 0);
        possible(n == 0 || ms < kTooLong, "a picture takes too long here");
    }
}

// FSR 4 the chosen way and MetalFX temporal in turns, on the same picture: what FSR 4 costs more. nil = this Mac has no MetalFX for Metal 4.
NSDictionary *against_metalfx(Bench &b, const std::string &chosen) {
    if (!b.metalfx) return nil;
    b.scene(0);
    for (int n = 0; n < 3; ++n) b.metalfx_picture(n == 0);
    std::vector<double> fsr, mfx;
    for (int n = 0; n < 12; ++n) @autoreleasepool {
        for (bool first : {n % 2 == 0, n % 2 != 0}) {
            auto one = [&] { return first ? b.picture(chosen, false) : b.metalfx_picture(false); };
            const double x = one(), y = one();
            (first ? fsr : mfx).push_back(std::min(x, y));
        }
    }
    return @{@"metalfx_ms": rounded(median(mfx)), @"fsr4_ms": rounded(median(fsr)), @"fsr4_costs_more_ms": rounded(median(fsr) - median(mfx))};
}

// The choice against the port from 2560x1440 to 3840x2160, where the port has other programs: the times, and twelve pictures with movement and a cut.
// `running`: what a game uses, the choice or, without one, what the family has. nil = the runtime has no 4K, or a picture takes too long there to try it.
NSDictionary *in_4k(const std::string &chosen, const std::string &running) {
    winmac_fsr4_try(nullptr);            // gives the memory of all lists back first
    try {
        Bench b(2560, 1440, 3840, 2160);
        warm_up(b, {"", running});
        NSMutableDictionary *result = [NSMutableDictionary new];
        if (!chosen.empty()) {
            result = [numbers(compare(b, {"", chosen}, 12, 1)[1]) mutableCopy];
            if (!same_pictures(b, chosen, 18, 12)) result[@"same_pictures"] = @NO;
        }
        if (NSDictionary *x = against_metalfx(b, running)) result[@"metalfx"] = x;
        return result;
    } catch (const NotHere &) {
        return nil;
    }
}

void tune(char **argv) {
    const auto start = Clock::now();
    Bench b(1280, 720, 1920, 1080);
    std::vector<std::string> lists = {""};
    std::string known = winmac_fsr4_try("");
    for (size_t at = 0; at < known.size();) {
        const size_t end = std::min(known.find(',', at), known.size());
        lists.push_back(known.substr(at, end - at));
        at = end + 1;
    }
    warm_up(b, lists);
    const auto built = Clock::now(), until = built + std::chrono::seconds(4);
    const auto alone = compare(b, lists, 24, 2);
    NSMutableDictionary *ways = [NSMutableDictionary new];
    std::vector<size_t> order;
    for (size_t i = 1; i < lists.size(); ++i) {
        ways[text(lists[i])] = numbers(alone[i]);
        if (median(alone[i].percent) < -1) order.push_back(i);
    }
    std::sort(order.begin(), order.end(), [&](size_t x, size_t y) { return median(alone[x].percent) < median(alone[y].percent); });
    // The gains do not add up, and some names do the same work in two ways: each next one has to be faster on top of what is chosen already. At the end the
    // pictures have to be the same. If they are not, a second try looks at every name before it takes it.
    std::string chosen;
    NSMutableArray *names = [NSMutableArray new];
    for (bool careful : {false, true}) {
        chosen.clear();
        [names removeAllObjects];
        for (size_t i : order) {
            const std::string more = chosen.empty() ? lists[i] : chosen + "," + lists[i];
            if (!gains(b, chosen, more, until)) continue;
            if (careful && !same_pictures(b, more)) {
                NSMutableDictionary *way = [ways[text(lists[i])] mutableCopy];
                way[@"same_pictures"] = @NO;
                ways[text(lists[i])] = way;
                continue;
            }
            chosen = more;
            [names addObject:text(lists[i])];
        }
        if (careful || chosen.empty() || same_pictures(b, chosen)) break;
    }
    NSMutableDictionary *result = [@{@"v": @1, @"chip": text(argv[2]), @"macos": NSProcessInfo.processInfo.operatingSystemVersionString, @"adapter": text(argv[3]), @"runtime": text(argv[4]),
        @"port_ms": rounded(median(alone[0].ms)), @"ways": ways, @"low_power": @(bool(NSProcessInfo.processInfo.lowPowerModeEnabled))} mutableCopy];
    if (!chosen.empty()) {
        Result all;
        if (!gains(b, "", chosen, until, &all)) [names removeAllObjects];
        result[@"together"] = numbers(all);
    }
    if (!names.count) chosen.clear();
    // What the launch scripts pass on, for an output up to 1920x1080 and for a larger one. "" leaves WINMAC_FSR4_WAYS alone: then family 9 keeps WinMac's
    // kernels, which `port` takes away where they were clearly slower here. The larger size keeps the choice only if it was faster there too.
    NSString *use = text(chosen);
    std::string running = chosen;
    if (chosen.empty()) for (size_t i = 1; i < lists.size(); ++i) if (lists[i] == "kernels" && [b.device supportsFamily:MTLGPUFamilyApple9]) {
        if (median(alone[i].percent) > 1 && median(alone[i].percent) > 2 * spread(alone[i].percent)) use = @"port";
        else running = "kernels";
    }
    if (NSDictionary *x = against_metalfx(b, running)) result[@"metalfx"] = x;
    NSDictionary *large = in_4k(chosen, running);
    if (large) result[@"in_4k"] = large;
    result[@"chosen"] = names;
    const bool everywhere = chosen.empty() || !large || ([large[@"percent"] doubleValue] < 0 && !large[@"same_pictures"]);
    result[@"use"] = use;
    result[@"use_above_1080"] = everywhere ? use : @"";
    result[@"seconds"] = @[rounded(std::chrono::duration<double>(built - start).count()), rounded(std::chrono::duration<double>(Clock::now() - built).count())];
    NSData *json = [NSJSONSerialization dataWithJSONObject:result options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
    need([json writeToFile:text(argv[1]) atomically:YES], "the result could not be written");
    fwrite(json.bytes, 1, json.length, stdout);
    puts("");
}
// --test: every way and some of them together against the port's own steps, whether they are faster here or not
void test_pictures() {
    std::string known = winmac_fsr4_try(nullptr);
    std::vector<std::string> lists;
    for (size_t at = 0; at < known.size();) {
        const size_t end = std::min(known.find(',', at), known.size());
        lists.push_back(known.substr(at, end - at));
        at = end + 1;
    }
    if (lists.size() > 1) for (const char *more : {"net7,netds,netdirect", "kernels,net7", "kernels,netds,in_once", "in_once,in_direct,net7", "out_tile,in_tile,in_once,netfp"}) lists.push_back(more);
    bool good = true;
    for (const auto &size : {std::array<int, 4>{1280, 720, 1920, 1080}, {1120, 624, 1920, 1080}, {1536, 960, 2304, 1440}, {1484, 834, 2560, 1440}}) {
        winmac_fsr4_try(nullptr);
        Bench b(size[0], size[1], size[2], size[3]);
        for (const auto &list : lists) {
            const bool same = same_pictures(b, list);
            printf("%s %dx%d to %dx%d: %s\n", same ? "same" : "OTHER", size[0], size[1], size[2], size[3], list.c_str());
            good = good && same;
        }
    }
    need(good, "a way gave another picture");
}
} // namespace

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 5) return 2;
        @try {
            try {
                tune(argv);
                if (argc > 5) test_pictures();
                return 0;
            } catch (const std::exception &e) {
                fprintf(stderr, "not measured: %s\n", e.what());
            }
        } @catch (NSException *e) {
            fprintf(stderr, "not measured: %s\n", e.reason.UTF8String);
        }
        return 1;
    }
}
PROBE
/usr/bin/codesign --force --sign - "$tmp/probe"
runtime="$WINMAC_FSR4_ROOT/src/fsr41x/fsr411_runtime.h"
[ -f "$runtime" ] || runtime="$WINMAC_FSR4_ROOT/src/fsr411_runtime.h"
sum() { cat "$@" | /usr/bin/shasum -a 256 | cut -d ' ' -f 1; }
"$tmp/probe" "$tmp/result.json" "$chip" "$(sum "$here/build.sh" "$here"/*.py "$here/../../metal/fsr4"/*)" "$(sum "$runtime")" $([ "$test" = 0 ] || echo test)
mv -f "$tmp/result.json" "$1"
