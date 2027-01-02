#!/bin/sh
# Synthetic, windowless GPU functional check with independent input and output.
# 0: FSR 4 works here. Anything else: it does not, and the line "FSR 4 does not work here: ..." says where and why.
# WINMAC_FSR4_BACKEND=simd checks the path of the M1 to M4 on an M5, WINMAC_FSR4_WAYS the ways through it.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# The folder install.sh built the bridge against, where it noted one.
noted=$(cat "$here/../../../target/metal-fsr4/fsr4-root" 2>/dev/null || true)
export WINMAC_FSR4_ROOT="${WINMAC_FSR4_ROOT:-${noted:-$HOME/Library/Application Support/fsr4-native-macos}}"
export WINMAC_FSR4="${WINMAC_FSR4:-1}"
arch="${WINMAC_BRIDGE_ARCH:-x86_64}"
case "$arch" in
    arm64|aarch64) arch=arm64 ;;
    x86_64) ;;
    *) echo "unsupported WINMAC_BRIDGE_ARCH: $arch" >&2; exit 2 ;;
esac
export WINMAC_BRIDGE_ARCH="$arch"
sh "$here/build.sh" "$WINMAC_FSR4_ROOT" "$tmp/adapter.o"
/usr/bin/clang++ -arch "$arch" -std=c++17 -fobjc-arc -mmacosx-version-min=26.0 -O2 \
    -I"$tmp" -framework Foundation -framework Metal -framework MetalFX \
    "$tmp/adapter.o" -x objective-c++ - -o "$tmp/probe" <<'PROBE'
#include "winmac_fsr4.h"
#include <algorithm>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <unistd.h>
#include <vector>

#define NOT_HERE "FSR 4 does not work here: "
static char place[80] = "before the first picture";

// Out at once. Whoever still tidied up would throw half a command buffer away, and Metal ends a program that does.
[[noreturn]] static void no(const char *why) {
    fprintf(stderr, NOT_HERE "%s, %s\n", place, why);
    _exit(1);
}
#define CHECK(test, why) do { if (!(test)) no(why); } while (0)

// Also one from a thread of Metal's own
static void raised(NSException *e) { no([NSString stringWithFormat:@"%@: %@", e.name, e.reason].UTF8String); }

// Metal checks what it is given. If that is wrong, it says so in a line of its own and ends the program (SIGABRT, code 134), and nothing can catch that.
// So this only says where it was, and lets it end: macOS writes its crash report as always.
static void aborted(int) {
    for (const char *s : {NOT_HERE, (const char *)place, ", Metal or macOS ended the test (code 134)\n"}) write(2, s, strlen(s));
}

static id<MTLTexture> tex(id<MTLDevice> d, MTLPixelFormat format, int w, int h) {
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
    desc.storageMode = MTLStorageModeShared;
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    return [d newTextureWithDescriptor:desc];
}

// MetalFX's own scaler, set up for the same pictures as the frame
static id<MTLFXTemporalScaler> scaler_for(id<MTLDevice> d, const WinMacFSR4Frame &f, id<MTLTexture> exposure) {
    MTLFXTemporalScalerDescriptor *md = [MTLFXTemporalScalerDescriptor new];
    md.colorTextureFormat = f.color.pixelFormat;
    md.depthTextureFormat = f.depth.pixelFormat;
    md.motionTextureFormat = f.motion.pixelFormat;
    md.outputTextureFormat = f.output.pixelFormat;
    md.inputWidth = f.inWidth; md.inputHeight = f.inHeight;
    md.outputWidth = f.outWidth; md.outputHeight = f.outHeight;
    md.autoExposureEnabled = NO;
    md.requiresSynchronousInitialization = YES;
    id<MTLFXTemporalScaler> scaler = [md newTemporalScalerWithDevice:d];
    CHECK(scaler, "MetalFX makes no scaler");
    uint16_t one = 0x3c00;
    [exposure replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 withBytes:&one bytesPerRow:2];
    scaler.colorTexture = f.color;
    scaler.depthTexture = f.depth;
    scaler.motionTexture = f.motion;
    scaler.outputTexture = f.output;
    scaler.exposureTexture = exposure;
    scaler.inputContentWidth = f.inWidth;
    scaler.inputContentHeight = f.inHeight;
    scaler.motionVectorScaleX = scaler.motionVectorScaleY = 1;
    scaler.depthReversed = f.depthReversed;
    scaler.preExposure = 1;
    scaler.reset = YES;
    scaler.fence = f.fence;
    return scaler;
}

// Answers to nothing a scaler is asked for
@interface NoScaler : NSObject
@end
@implementation NoScaler
@end

int main() {
    signal(SIGABRT, aborted);
    NSSetUncaughtExceptionHandler(raised);
    @autoreleasepool {
        id<MTLDevice> d = MTLCreateSystemDefaultDevice();
        id<MTLCommandQueue> q = [d newCommandQueue];
        CHECK(q, "there is no graphics chip to compute on");
        constexpr int W=1280, H=720, OW=1920, OH=1080;
        const std::string mode = getenv("WINMAC_FSR4");
        const char *fsr_mode = getenv("WINMAC_FSR4_MODE");
        fprintf(stderr, "Testing %s on %s\n", (fsr_mode && *fsr_mode) ? fsr_mode : mode.c_str(), d.name.UTF8String);
        id<MTLTexture> color = tex(d, MTLPixelFormatRGBA16Float, W, H);
        id<MTLTexture> depth = tex(d, MTLPixelFormatR32Float, W, H);
        id<MTLTexture> motion = tex(d, MTLPixelFormatRG16Float, W, H);
        id<MTLTexture> output = tex(d, MTLPixelFormatRGBA16Float, OW, OH);
        id<MTLFence> fence = [d newFence];
        CHECK(color && depth && motion && output && fence, "its pictures could not be made");
        // Keep the frame's non-owning texture references alive until readback.
        __attribute__((objc_precise_lifetime)) NSArray *keep = @[color, depth, motion, output, fence];
        (void)keep;
        std::vector<uint16_t> rgba(W*H*4, 0x3c00); // binary16 = 1
        for (int y=0; y<H; ++y) for (int x=0; x<W/2; ++x)
            for (int c=0; c<3; ++c) rgba[(y*W+x)*4+c] = 0x3000; // 0.125
        auto region = MTLRegionMake2D(0,0,W,H);
        [color replaceRegion:region mipmapLevel:0 withBytes:rgba.data() bytesPerRow:8*W];
        std::vector<float> z(W*H, 0.5f);
        [depth replaceRegion:region mipmapLevel:0 withBytes:z.data() bytesPerRow:4*W];
        memset(z.data(), 0, z.size()*sizeof(float));
        [motion replaceRegion:region mipmapLevel:0 withBytes:z.data() bytesPerRow:4*W];
        WinMacFSR4Frame f = {};
        f.owner = &f;
        f.color = color; f.depth = depth; f.motion = motion; f.output = output;
        f.inWidth = W; f.inHeight = H; f.outWidth = OW; f.outHeight = OH;
        f.preExposure = f.mvScaleX = f.mvScaleY = 1;
        f.depthReversed = 1;
        f.fence = fence;

        setenv("WINMAC_FSR4", "0", 1);
        CHECK(!winmac_fsr4_encode_frame([q commandBuffer], &f), "it computes although it is off");
        setenv("WINMAC_FSR4", mode.c_str(), 1);
        WinMacFSR4Frame bad = f;
        bad.inWidth = 0;
        CHECK(!winmac_fsr4_encode_frame([q commandBuffer], &bad), "it takes a picture without a size");
        bad = f;
        bad.motion = nil;
        CHECK(!winmac_fsr4_encode_frame([q commandBuffer], &bad), "it takes a picture without motion");
        CHECK(!winmac_fsr4_encode([q commandBuffer], (id<MTLFXTemporalScaler>)[NoScaler new], 8), "it takes something that is no scaler");
        std::vector<uint16_t> result(OW*OH*4);
        auto exposure = tex(d, MTLPixelFormatR16Float, 1, 1);
        id<MTLFXTemporalScaler> scaler = nil;

        for (int n=0; n<6; ++n) {
            snprintf(place, sizeof place, "picture %d of 6", n + 1);
            // Not before it is needed: Then the first two pictures say whether FSR 4 itself works, whatever MetalFX does.
            if (n == 2) scaler = scaler_for(d, f, exposure);
            // A single invalid highlight must not black out auto exposure,
            // leak into the source or poison the next frame's history.
            if (n == 4 || n == 5) {
                uint16_t pixel[] = {0x7c00, 0x7e00, 0xfc00, 0x3c00};
                if (n == 5) std::copy_n(&rgba[(5*W+5)*4], 4, pixel);
                [color replaceRegion:MTLRegionMake2D(5,5,1,1) mipmapLevel:0 withBytes:pixel bytesPerRow:8];
                scaler.reset = NO;
            }
            f.reset = n == 0;
            f.jitterX = n ? 0.25f : -0.25f;
            f.jitterY = -f.jitterX;
            std::fill(result.begin(), result.end(), uint16_t(0x7e00));
            [output replaceRegion:MTLRegionMake2D(0,0,OW,OH) mipmapLevel:0 withBytes:result.data() bytesPerRow:OW*8];
            auto cb = [q commandBuffer];
            auto before = [cb blitCommandEncoder];
            [before updateFence:fence];
            [before endEncoding];
            if (n < 2) {
                CHECK(winmac_fsr4_encode_frame(cb, &f), "FSR 4 did not take it");
            } else {
                // Repeat with the game's auto-exposure flag while MetalFX
                // still has a unit-exposure texture attached.
                CHECK(winmac_fsr4_encode(cb, scaler, n >= 3 ? 0x29 : 0x8), "FSR 4 did not take it from MetalFX's scaler");
            }
            CHECK(cb.status == MTLCommandBufferStatusNotEnqueued, "FSR 4 sent it off itself");
            auto after = [cb blitCommandEncoder];
            [after waitForFence:fence];
            [after endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            if (cb.error) fprintf(stderr, "%s\n", cb.error.localizedDescription.UTF8String);
            CHECK(cb.status == MTLCommandBufferStatusCompleted, "the graphics chip gave up");
            if (n == 4) {
                uint16_t pixel[4] = {};
                [color getBytes:pixel bytesPerRow:8 fromRegion:MTLRegionMake2D(5,5,1,1) mipmapLevel:0];
                CHECK(pixel[0] == 0x7c00 && pixel[1] == 0x7e00 && pixel[2] == 0xfc00, "the small picture was changed");
            }
            [output getBytes:result.data() bytesPerRow:OW*8 fromRegion:MTLRegionMake2D(0,0,OW,OH) mipmapLevel:0];
            for (uint16_t h : result) CHECK((h & 0x7c00) != 0x7c00, "a value in it is no number");
            auto left = result[((OH/2)*OW+OW/4)*4], right = result[((OH/2)*OW+3*OW/4)*4];
            fprintf(stderr, "frame %d dark/bright samples (binary16) = %04x/%04x\n", n, left, right);
            CHECK(left > 0x2c00 && left < 0x3400 && right > 0x3800 && right < 0x4000, "dark and bright came out wrong");
        }
        winmac_fsr4_invalidate();
        snprintf(place, sizeof place, "after the pictures");
        // Innocent-victim cancellations during another queue's recovery reset history
        // rather than permanently disabling FSR 4.
        NSError *iogpuVictim = [NSError errorWithDomain:@"IOGPUCommandQueueErrorDomain" code:5 userInfo:nil];
        NSError *wrappedVictim = [NSError errorWithDomain:MTLCommandBufferErrorDomain
                                                     code:MTLCommandBufferErrorInternal
                                                 userInfo:@{NSUnderlyingErrorKey: iogpuVictim}];
        CHECK(!winmac_fsr4_note_cb_error(wrappedVictim), "another queue's error turned it off");
        NSError *multiVictim = [NSError errorWithDomain:MTLCommandBufferErrorDomain
                                                   code:MTLCommandBufferErrorInternal
                                               userInfo:@{NSMultipleUnderlyingErrorsKey: @[iogpuVictim]}];
        CHECK(!winmac_fsr4_note_cb_error(multiVictim), "another queue's error turned it off");
        NSError *descVictim = [NSError errorWithDomain:MTLCommandBufferErrorDomain
                                                  code:MTLCommandBufferErrorInternal
                                              userInfo:@{NSLocalizedDescriptionKey:
                                                  @"Discarded (victim of GPU error/recovery) (00000005:kIOGPUCommandBufferCallbackErrorInnocentVictim)"}];
        CHECK(!winmac_fsr4_note_cb_error(descVictim), "another queue's error turned it off");
        f.reset = 0;
        auto cbAfter = [q commandBuffer];
        auto beforeAfter = [cbAfter blitCommandEncoder];
        [beforeAfter updateFence:fence];
        [beforeAfter endEncoding];
        CHECK(winmac_fsr4_encode_frame(cbAfter, &f), "FSR 4 did not go on after another queue's error");
        auto afterAfter = [cbAfter blitCommandEncoder];
        [afterAfter waitForFence:fence];
        [afterAfter endEncoding];
        [cbAfter commit];
        [cbAfter waitUntilCompleted];
        if (cbAfter.error) fprintf(stderr, "%s\n", cbAfter.error.localizedDescription.UTF8String);
        CHECK(cbAfter.status == MTLCommandBufferStatusCompleted, "the graphics chip gave up");
        // Genuine GPU errors still disable FSR 4 for the rest of the session.
        NSError *realErr = [NSError errorWithDomain:MTLCommandBufferErrorDomain
                                               code:MTLCommandBufferErrorTimeout
                                           userInfo:@{NSLocalizedDescriptionKey: @"Caused GPU Hang Error"}];
        CHECK(winmac_fsr4_note_cb_error(realErr), "its own error did not turn it off");
        // A trailing innocent-victim completion after a real error stays disabled.
        CHECK(winmac_fsr4_note_cb_error(wrappedVictim), "another queue's error turned it on again");
        CHECK(!winmac_fsr4_encode_frame([q commandBuffer], &f), "it computes after an error of its own");
        puts("PASS");
        fflush(stdout);
        _exit(0);       // all six are right, and how the program would end is no part of the test
    }
}
PROBE
/usr/bin/codesign --force --sign - "$tmp/probe"
/usr/bin/codesign --verify "$tmp/probe"
"$tmp/probe"
