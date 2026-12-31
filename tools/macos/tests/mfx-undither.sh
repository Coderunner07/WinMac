#!/bin/sh
# The steps before MetalFX's temporal scaler (tools/metal/bridge/mfx-undither.h) on the GPU, with made-up pictures:
# - what fades in a pattern of 3x3 rendered pixels becomes even and keeps its brightness (WINMAC_METALFX_UNDITHER);
# - a sign before it stays readable, and what is away from it stays bit for bit;
# - a railing, a fine check, bricks and an outline are not such a pattern and stay bit for bit; single-pixel noise loses little;
# - leaves that are loose dots are softened in motion to the brightness the scaler gives them (WINMAC_METALFX_FAST), and stay bit for bit when still,
#   also a few pixels beside what moves; without WINMAC_METALFX_CALM or WINMAC_METALFX_RIM the switch does nothing.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/mfx-undither.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/test.m" <<'OBJC'
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <math.h>
typedef uint64_t u64;
static id<MTLDevice> device;
// for mfx-calm.h, which has the switch; its own steps are tested in mfx-calm.sh
static int mfx_ensure_private_tex(__strong id<MTLTexture> *t, u64 *w, u64 *h, u64 *f, u64 *u, NSUInteger tw, NSUInteger th,
                                  MTLPixelFormat pf, MTLTextureUsage us, NSMutableArray *r) { return 0; }
#include "mfx-calm.h"
#include "mfx-undither.h"
enum { W = 192, H = 120 };
static id<MTLCommandQueue> q;
static __fp16 pic[H][W][4], shown[H][W][4];
static __fp16 mv[H][W][2];
static float z[H][W], undither = 1, fast;
static id<MTLTexture> tex(MTLPixelFormat f, int w, int h)
{
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead | (f == MTLPixelFormatDepth32Float ? 0 : MTLTextureUsageShaderWrite);
    d.storageMode = MTLStorageModePrivate;
    return [device newTextureWithDescriptor:d];
}
static void put(id<MTLCommandBuffer> cb, id<MTLTexture> t, const void *p, size_t px)
{
    id<MTLBuffer> b = [device newBufferWithBytes:p length:t.width * t.height * px options:MTLResourceStorageModeShared];
    id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
    [e copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:t.width * px sourceBytesPerImage:t.width * t.height * px
           sourceSize:MTLSizeMake(t.width, t.height, 1) toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [e endEncoding];
}
static void run(void)
{
    @autoreleasepool {
        static id<MTLTexture> cur, dep, mot, dots, out;
        if (!cur) { cur = tex(MTLPixelFormatRGBA16Float, W, H); dep = tex(MTLPixelFormatDepth32Float, W, H); out = tex(MTLPixelFormatRGBA16Float, W, H);
                    mot = tex(MTLPixelFormatRG16Float, W, H); dots = tex(MTLPixelFormatRG8Unorm, (W + 3) / 4, (H + 3) / 4); }
        id<MTLCommandBuffer> cb = [q commandBuffer];
        put(cb, cur, pic, 8); put(cb, dep, z, 4); put(cb, mot, mv, 4);
        float a[6] = { W, H, undither * mfx_undither_amount(), fast * mfx_fast_amount(), 1.48f, 1.48f }; // the output is 1.48 times as large
        id<MTLTexture> use[2][5] = { { cur, dots, dep, mot }, { cur, out, dots, dep, mot } };
        for (int k = 0; k < 2; k++) {
            id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
            assert(mfx_undither_pipeline(k));
            [e setComputePipelineState:mfx_undither_pipeline(k)];
            for (int i = 0; i < 5; i++) if (use[k][i]) [e setTexture:use[k][i] atIndex:(NSUInteger)i];
            [e setBytes:a length:sizeof a atIndex:0];
            [e dispatchThreadgroups:MTLSizeMake(((k ? W : (W + 3) / 4) + 7) / 8, ((k ? H : (H + 3) / 4) + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [e endEncoding];
        }
        id<MTLBuffer> back = [device newBufferWithLength:sizeof shown options:MTLResourceStorageModeShared];
        id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
        [e copyFromTexture:out sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
                  toBuffer:back destinationOffset:0 destinationBytesPerRow:W * 8 destinationBytesPerImage:sizeof shown];
        [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
        memcpy(shown, back.contents, sizeof shown);
    }
}
static void set(int x, int y, float v, float depth) { for (int c = 0; c < 4; c++) pic[y][x][c] = c == 3 ? 1 : v; z[y][x] = depth; }
static float noise(int x, int y, int f) { uint32_t h = (uint32_t)(x * 73856093 ^ y * 19349663 ^ f * 83492791); h = (h ^ (h >> 13)) * 1274126177u; return (h >> 16 & 255) / 255.0f; }
static int changed(int x0, int x1, int y0, int y1) { int n = 0; for (int y = y0; y < y1; y++) for (int x = x0; x < x1; x++) n += memcmp(shown[y][x], pic[y][x], 8) != 0; return n; }
enum { X0 = 48, X1 = 144, Y0 = 24, Y1 = 96, SX0 = 80, SX1 = 112, SY0 = 52, SY1 = 64 };
int main(int argc, char **argv)
{
    if (argc > 1) return mfx_fast_amount() != (float)atof(argv[1]); // only the switch: what it comes to
    device = MTLCreateSystemDefaultDevice(); q = [device newCommandQueue];
    // The order in which a tree's pixels go, as the title leaves them out: n of 9 are left.
    static const int order[9] = { 1, 5, 6, 0, 8, 4, 2, 3, 7 };
    for (int n = 2; n <= 7; n++) {
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            int on = 0; for (int i = 0; i < n; i++) on |= order[i] == y % 3 * 3 + x % 3;
            int in = x >= X0 && x < X1 && y >= Y0 && y < Y1, sign = x >= SX0 && x < SX1 && y >= SY0 && y < SY1;
            if (sign) set(x, y, noise(x / 2, y / 2, 7) > 0.5f ? 0.9f : 0.2f, 0.05f);
            else if (in && on) set(x, y, 0.1f, 0.02f);
            else set(x, y, 1.0f, 0.002f);
        }
        run();
        float want = 1 - 0.9f * n / 9, uneven = 0, before = 0, mean = 0, sign = 0; int c = 0, s = 0;
        for (int y = Y0 + 6; y < Y1 - 6; y++) for (int x = X0 + 6; x < X1 - 6; x++) {
            if (x >= SX0 && x < SX1 && y >= SY0 && y < SY1) { sign += fabsf(shown[y][x][0] - (float)pic[y][x][0]); s++; continue; }
            if (x >= SX0 - 6 && x < SX1 + 6 && y >= SY0 - 6 && y < SY1 + 6) continue;
            uneven += fabsf(shown[y][x][0] - want); before += fabsf(pic[y][x][0] - want); mean += shown[y][x][0]; c++;
        }
        int away = changed(0, X0 - 12, 0, H) + changed(X1 + 12, W, 0, H) + changed(0, W, 0, Y0 - 12) + changed(0, W, Y1 + 12, H);
        printf("%d of 9 pixels left: uneven by %.3f, blended %.4f; brightness %.3f, should be %.3f; the sign off by %.3f; %d pixels away from it changed\n",
               n, before / c, uneven / c, mean / c, want, sign / s, away);
        assert(uneven / c < 0.02f * before / c && fabsf(mean / c - want) < 0.005f && sign / s < 0.06f && away == 0);
    }
    static const char *what[] = { "a railing, a bar every third pixel", "a railing on its side", "a check of single pixels", "noise of single pixels", "a slanted outline", "bricks of 6x4 pixels" };
    for (int k = 0; k < 6; k++) {
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            int on = k == 0 ? x % 3 == 0 : k == 1 ? y % 3 == 0 : k == 2 ? (x + y) & 1 : k == 3 ? noise(x, y, 1) < 0.4f : k == 4 ? x < 40 + y : (y % 4 != 0 && (x + (y / 4 & 1) * 3) % 6 != 0);
            set(x, y, on ? 0.1f : 1.0f, on ? 0.02f : 0.002f);
        }
        run();
        int n = changed(0, W, 0, H); float by = 0;
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) by += fabsf(shown[y][x][0] - (float)pic[y][x][0]) / (W * H);
        printf("%s: %d of %d pixels changed, by %.4f on average\n", what[k], n, W * H, by);
        // noise repeats by chance here and there: it may lose a little, the rest nothing
        assert(k == 3 ? by < 0.02f : n == 0);
    }
    // A tree far away: single-pixel leaves before the sky. And a wall's outline with an upright wire beside it.
    undither = 0; fast = 1;
    static const float speeds[] = { 0, 3, 20 };
    for (int k = 0; k < 6; k++) {
        int tree = k < 3; float speed = speeds[k % 3];
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            int on = tree ? noise(x, y, 3) < 0.45f : x < 40 + y || x == 180;
            set(x, y, on ? 0.1f : 0.8f, on ? 0.02f : 0.002f); mv[y][x][0] = speed / 1.48f; mv[y][x][1] = 0;
        }
        run();
        float rough[2] = { 0, 0 }, mean[2] = { 0, 0 }; int n = changed(0, W, 0, H);
        for (int y = 2; y < H - 2; y++) for (int x = 2; x < W - 2; x++) {
            rough[0] += fabsf(pic[y][x][0] - pic[y][x + 1][0]); rough[1] += fabsf(shown[y][x][0] - shown[y][x + 1][0]); mean[0] += pic[y][x][0]; mean[1] += shown[y][x][0];
        }
        printf("%s at %.0f output pixels a frame: %d pixels changed, rough by %.2f of what it was, brightness %.2f of it\n", tree ? "a far tree" : "an outline and an upright wire", speed, n, rough[1] / rough[0], mean[1] / mean[0]);
        assert(tree && speed > 5 ? rough[1] < 0.4f * rough[0] && fabsf(mean[1] / mean[0] - 0.82f) < 0.04f : n == 0); // 0.82: where the scaler itself settles for such a tree that stands
    }
    // Dots that stand beside dots that cross the picture, the border at each place in the 4x4 pixels of a mark.
    for (int k = 0; k < 4; k++) {
        const int edge = 96 + k;
        for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
            int on = noise(x, y, 3) < 0.45f;
            set(x, y, on ? 0.1f : 0.8f, on ? 0.02f : 0.002f); mv[y][x][0] = x < edge ? 0 : 20 / 1.48f; mv[y][x][1] = 0;
        }
        run();
        int still = changed(0, edge - 1, 0, H), moves = changed(edge, W, 0, H);
        printf("dots that stand up to column %d, beside dots that move: %d changed that stand, %d that move\n", edge, still, moves);
        assert(still == 0 && moves > 0.9f * (W - edge) * H);
    }
    puts("mfx-undither: PASS");
    return 0;
}
OBJC
/usr/bin/clang -mmacosx-version-min=14.0 -O1 -fobjc-arc -Wall -Wno-unused-function -iquote "$ROOT/tools/metal/bridge" "$TMP/test.m" \
    -framework Foundation -framework Metal -o "$TMP/test"
WINMAC_METALFX_RIM=1 WINMAC_METALFX_FAST=1 "$TMP/test" 0 || { echo "mfx-undither: FAST is on without CALM"; exit 1; }
WINMAC_METALFX_CALM=1 WINMAC_METALFX_FAST=1 "$TMP/test" 0 || { echo "mfx-undither: FAST is on without RIM"; exit 1; }
WINMAC_METALFX_CALM=1 WINMAC_METALFX_RIM=1 WINMAC_METALFX_FAST=0.5 "$TMP/test" 0.5
WINMAC_METALFX_UNDITHER=1 WINMAC_METALFX_CALM=1 WINMAC_METALFX_RIM=1 WINMAC_METALFX_FAST=1 "$TMP/test"
