#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# What the test of FSR 4 says when it goes wrong (tools/macos/fsr4/smoke.sh): one line, where and why, and never only "code 134".
# Its own program and the adapter's own code from build.sh, with a stand-in for the port, so nothing of AMD's is needed. The stand-in paints with a few
# copies on the graphics chip, less than a millisecond of work. Metal ends the test twice here on purpose, so macOS writes two crash reports of "probe".
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/winmac-fsr4-probe.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

part() { sed -n "/<<'$1'\$/,/^$1\$/p" "$root/tools/macos/fsr4/$2" | sed '1d;$d'; }
part HEADER build.sh > "$tmp/winmac_fsr4.h"
part SOURCE build.sh > "$tmp/adapter.mm"
part PROBE smoke.sh > "$tmp/probe.mm"
printf '#define WINMAC_FSR4_GRAPH_V5 0\n#define WINMAC_FSR4_WIDE 0\n' > "$tmp/winmac_version.h"
printf '#define WINMAC_FSR4_KNOWN ""\n#define WINMAC_FSR4_KNOWN_M5 ""\n' > "$tmp/winmac_ways.h"
cat > "$tmp/fsr411_runtime.h" <<'PORT'
// Stands in for the port. GOES_WRONG names what happens at which picture: "raise 2"
#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <objc/runtime.h>
#include <cstdlib>
#include <string>
#include <unistd.h>
struct Fsr4InputSurface { uint32_t width, height, x, y; };
struct Fsr4InputDesc {
    struct { Fsr4InputSurface color, depth, motion, output; uint32_t maxInputWidth, maxInputHeight; } geometry;
    uint32_t rw, rh, uw, uh;
    float jitterX, jitterY, mvScaleX, mvScaleY, preExposure;
    bool reset, depthReversed, jitteredMV, outputResMV, autoExposure, hasExposureTexture, inputContentProperties;
};
static bool wrong(const char *what, int picture) {
    const char *asked = getenv("GOES_WRONG");
    return asked && asked == std::string(what) + " " + std::to_string(picture);
}
static void cannot() { [NSException raise:@"Made up" format:@"no such thing"]; }
// Like a macOS whose MetalFX lacks something: it raises where the scaler is made
__attribute__((constructor)) static void scaler() {
    if (!wrong("scaler", 3)) return;
    method_setImplementation(class_getInstanceMethod([MTLFXTemporalScalerDescriptor class], @selector(newTemporalScalerWithDevice:)),
                             imp_implementationWithBlock(^id(id, id) { cannot(); return nil; }));
}
namespace fsr411 {
enum class Profile { Int8Lite, ExactFast, Exact, Lossy };
enum class Backend { Native, Simd };
struct Options { bool allowCompile, modelLite, pixelFix; Profile profile; Backend backend; };
struct View { std::string variantKey = "a stand-in", backendLabel = "copies"; void invalidate() {} };
struct Frame { id<MTLTexture> color, depth, motion, output, exposure; id<MTLFence> fence; Fsr4InputDesc input; };
struct Runtime {
    int picture = 0;
    id<MTLDevice> device;
    Runtime(id<MTLDevice> d, const std::string &, const std::string &) : device(d) {}
    bool encode(id cb, View &, const Frame &f, const Options &, std::string &error) {
        ++picture;
        if (wrong("refuse", picture)) { error = "its passes are not there"; return false; }
        if (wrong("raise", picture)) cannot();
        if (wrong("c++", picture)) throw std::runtime_error("no such file");
        if (wrong("thread", picture)) { [NSThread detachNewThreadWithBlock:^{ cannot(); }]; sleep(5); }
        if (wrong("metal", picture))
            [device newTextureWithDescriptor:[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:0 height:8 mipmapped:NO]];
        // The left half of the small picture all over the left half of the large one, the right half over the right one. Not from its first rows: there the
        // test puts something in that is no number.
        id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
        [e waitForFence:f.fence];
        if (wrong("open", picture)) { [cb commit]; return true; }
        for (int x : {0, 320, 960, 1280}) for (int y : {0, 380})
            [e copyFromTexture:f.color sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x < 960 || wrong("dark", picture) ? 0 : 640, 20, 0) sourceSize:MTLSizeMake(640, 700, 1)
                     toTexture:f.output destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(x, y, 0)];
        [e updateFence:f.fence];
        [e endEncoding];
        return true;
    }
};
}
PORT
/usr/bin/clang++ -arch arm64 -std=c++17 -fobjc-arc -mmacosx-version-min=26.0 -O2 -I"$tmp" "$tmp/adapter.mm" "$tmp/probe.mm" \
    -framework Foundation -framework Metal -framework MetalFX -o "$tmp/probe"
export WINMAC_FSR4=1 WINMAC_FSR4_ROOT=/nowhere

goes() { # what goes wrong, the exit code, the line (none: nothing does), what the line before it has
    code=0
    { GOES_WRONG="$1" "$tmp/probe" > "$tmp/out" 2>&1; } 2>/dev/null || code=$?      # without the shell's own "Abort trap"
    if [ "$code" != "$2" ] || { [ -n "$3" ] && [ "$(grep -c '^FSR 4 does not work here: ' "$tmp/out")" != 1 ]; } ||
       ! grep -B 1 -F -x -- "${3:-PASS}" "$tmp/out" | grep -q -F -- "${4:-${3:-PASS}}" || { [ "$code" != 0 ] && grep -q '^PASS' "$tmp/out"; }; then
        echo "fsr4-probe: \"$1\" ended with code $code instead of $2, or without the right line:" >&2
        cat "$tmp/out" >&2
        exit 1
    fi
}
no='FSR 4 does not work here: '
goes '' 0 ''
grep -q '^winmac_fsr4: fallback (-\[NoScaler [a-zA-Z]*\]: unrecognized selector' "$tmp/out" || { echo 'fsr4-probe: the adapter did not refuse what is no scaler' >&2; exit 1; }
goes 'refuse 1' 1 "${no}picture 1 of 6, FSR 4 did not take it" 'winmac_fsr4: fallback (its passes are not there)'
goes 'raise 2' 1 "${no}picture 2 of 6, FSR 4 did not take it" 'winmac_fsr4: fallback (no such thing)'
goes 'c++ 4' 1 "${no}picture 4 of 6, FSR 4 did not take it from MetalFX's scaler" 'winmac_fsr4: fallback (no such file)'
goes 'thread 2' 1 "${no}picture 2 of 6, Made up: no such thing"
goes 'scaler 3' 1 "${no}picture 3 of 6, Made up: no such thing"
goes 'dark 5' 1 "${no}picture 5 of 6, dark and bright came out wrong" 'frame 4 dark/bright samples (binary16) = 3000/3000'
goes 'metal 3' 134 "${no}picture 3 of 6, Metal or macOS ended the test (code 134)" "'"
grep -q 'failed assertion `Texture Descriptor Validation' "$tmp/out" || { echo 'fsr4-probe: what Metal said is missing' >&2; exit 1; }
goes 'open 2' 134 "${no}picture 2 of 6, Metal or macOS ended the test (code 134)" 'commit command buffer with uncommitted encoder'
echo 'fsr4-probe: ok'
