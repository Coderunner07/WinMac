#!/bin/sh
# What of the title's own motion the clouds may take the place of (WINMAC_CLOUD_MOTION, tools/metal/bridge/cloud-motion.h): the lines the
# kernels share with this test, and with them the way of a cloud past a camera. Then the kernels themselves on this Mac's GPU, where there
# is one: a cloud before the sky, before a far wall and behind a near one.
set -eu
cd "$(dirname "$0")/../../.."
tmp="$(mktemp -d "${TMPDIR:-/tmp}/winmac-clouds.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
clang -std=c11 -Wall -Werror -x c -o "$tmp/check" - <<'C'
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "tools/metal/bridge/cloud-motion.h"
CLOUD_MATH

static int near(double a, double b, double by) { return fabs(a - b) <= by; }

int main(int argc, char **argv)
{
    // The light that gets through: the brightest of the three colours counts, and what is no light at all hides nothing.
    assert(cloud_hides(0, 0, 0) == 1 && cloud_hides(1, 1, 1) == 0 && near(cloud_hides(0.1f, 0.4f, 0.2f), 0.6, 1e-6));
    assert(cloud_hides(2, 0, 0) == 0 && cloud_hides(-1, -1, -1) == 0 && cloud_hides(NAN, NAN, NAN) == 0 && cloud_hides(INFINITY, 0, 0) == 0);
    // Depth where 1 is near and 0 endlessly far: 0 stands for the sky.
    assert(cloud_wall(0, 0.05f) == 0 && near(cloud_wall(1, 0.05f), 0.05, 1e-7) && near(cloud_wall(0.0005f, 0.05f), 100, 1e-3) && cloud_wall(NAN, 0.05f) == 0);
    // No cloud, a thin one, one that hides most, one that hides all; before the sky.
    assert(cloud_part(1, 0, 0) == 0 && cloud_part(1, -5, 0) == 0 && cloud_part(1, NAN, 0) == 0 && cloud_part(NAN, 100, 0) == 0);
    assert(cloud_part(0, 100, 0) == 0 && cloud_part(0.5f, 100, 0) == 0 && near(cloud_part(0.7f, 100, 0), 0.5, 1e-5) && cloud_part(0.9f, 100, 0) == 1 && cloud_part(1, 100, 0) == 1);
    // Before a wall: only when next to nothing of the wall is left, and never where the cloud reaches it or lies behind it.
    assert(cloud_part(0.9f, 100, 1000) == 0 && near(cloud_part(0.94f, 100, 1000), 0.5, 1e-4) && cloud_part(0.99f, 100, 1000) == 1);
    assert(cloud_part(1, 100, 100) == 0 && cloud_part(1, 100, 124) == 0 && cloud_part(1, 100, 126) == 1 && cloud_part(1, 100, 5) == 0);
    // Clouds of three sixteenths of the picture, with their height rounded up, of a half and of all of it. Not those of a square view, nor any larger or far smaller.
    assert(cloud_shape(240, 136, 1280, 720) && cloud_shape(276, 156, 1472, 828) && cloud_shape(480, 270, 2560, 1440) && cloud_shape(480, 272, 2560, 1440));
    assert(cloud_shape(640, 360, 1280, 720) && cloud_shape(1280, 720, 1280, 720) && cloud_shape(240, 135, 1280, 720));
    // The sizes below that are not 16:9 to the pixel, and neither are their clouds.
    assert(cloud_shape(180, 104, 960, 544) && cloud_shape(188, 108, 992, 560) && cloud_shape(212, 120, 1120, 624) && !cloud_shape(256, 256, 960, 544));
    assert(!cloud_shape(256, 256, 1280, 720) && !cloud_shape(240, 160, 1280, 720) && !cloud_shape(240, 126, 1280, 720) && !cloud_shape(260, 136, 1280, 720));
    assert(!cloud_shape(0, 0, 1280, 720) && !cloud_shape(1920, 1080, 1280, 720) && !cloud_shape(64, 36, 1280, 720));
    // It never jumps: a little more cloud is a little more of its motion, up to all of it.
    for (int wall = 0; wall <= 1000; wall += 1000) for (float last = 0, h = 0; h <= 1; h += 0.001f) {
        const float part = cloud_part(h, 100, (float)wall);
        assert(part >= last && part <= 1 && part - last < 0.02f);
        last = part;
    }
    // A camera that flies sideways past a cloud: the points of the cloud move by more than the turn of the camera, which is what the title says
    // of the sky. With the part above the upscaler looks where the cloud was. The picture is 1280x720 at an angle of 50 degrees.
    const double f = 360 / tan(25 * M_PI / 180), go = 4, turn = 0.01;
    for (double far = 50; far <= 3200; far *= 4) for (double x = -600; x <= 600; x += 200) {
        // Where a point `far` away at column x was in the picture before: the camera stood `go` to the left and looked `turn` further to the right.
        const double X = x / f * far + go, Z = far, was_x = X * cos(turn) - Z * sin(turn), was_z = X * sin(turn) + Z * cos(turn);
        const double cloud = (was_x / was_z * f - x) / 1280, sky = tan(atan(x / f) - turn) * f - x;
        const float part = cloud_part(0.97f, (float)far, cloud_wall(0, 0.05f));
        const double given = sky * (1 - part) + cloud * 1280 * part;
        assert(near(given, was_x / was_z * f - x, 0.01));
        assert(fabs(sky - given) > (far < 1000 ? 0.9 * f * go / far : 0.5));
    }
    // What the log is told: nothing for three minutes, then in how many pictures there was something, and "none" only once until there is.
    struct cloud_count count = { 0 };
    char line[256] = "";
    const uint64_t second = 1000000000ull;
    uint64_t now = 5 * second;
    for (int i = 0; i < 180; i++, now += second) assert(!cloud_told(&count, now, i % 3 == 0, line, sizeof line) && !line[0]);
    assert(cloud_told(&count, now, 0, line, sizeof line) && strstr(line, "in 60 of the last 181 pictures") && !strstr(line, "not said again"));
    for (int i = 0; i < 179; i++) assert(!cloud_told(&count, now += second, 0, line, sizeof line));
    assert(cloud_told(&count, now += second, 0, line, sizeof line) && strstr(line, "in 0 of the last 180 pictures") && strstr(line, "not said again"));
    for (int i = 0; i < 1000; i++) assert(!cloud_told(&count, now += second, 0, line, sizeof line));
    int told = 0;
    for (int i = 0; i < 360; i++) told += cloud_told(&count, now += second, 1, line, sizeof line);
    assert(told == 2 && strstr(line, "in 180 of the last 180 pictures"));
    if (argc > 1) {
        FILE *to = fopen(argv[1], "w");
        assert(to && fputs(CLOUD_SOURCE, to) >= 0 && !fclose(to));
    }
}
C
"$tmp/check" "$tmp/kernels.metal"
# The kernels are compiled while the game runs. Where Apple's compiler is there, their text is tried here.
if xcrun -sdk macosx -f metal > /dev/null 2>&1; then
    xcrun -sdk macosx metal -Wall -Werror -c -o "$tmp/kernels.air" "$tmp/kernels.metal"
fi
# The bridge's own part of the header, with the few things it takes from the bridge.
cat > "$tmp/gpu.m" <<'M'
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
typedef uint64_t u64;
static id<MTLDevice> device;
static u64 now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static int mfx_is_depth_format(MTLPixelFormat f) { return f == MTLPixelFormatDepth32Float; }
static int made_textures;
static id<MTLTexture> mfx_ensure_private_tex(__strong id<MTLTexture> *slot, u64 *sw, u64 *sh, u64 *sf, u64 *su, NSUInteger w, NSUInteger h, MTLPixelFormat f, MTLTextureUsage u, NSMutableArray *r)
{
    (void)r;
    if (*slot && *sw == w && *sh == h && *sf == f && (*su & u) == u) return *slot;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.usage = u; d.storageMode = MTLStorageModeShared; made_textures++;
    *sw = w; *sh = h; *sf = f; *su = u;
    return *slot = [device newTextureWithDescriptor:d];
}
#include "tools/metal/bridge/cloud-motion.h"

enum { W = 320, H = 180, CW = 160, CH = 90 };
static id<MTLTexture> shared(MTLPixelFormat f, int w, int h)
{
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead; d.storageMode = MTLStorageModeShared;
    return [device newTextureWithDescriptor:d];
}
static void groups(id<MTLComputeCommandEncoder> e, int w, int h) { [e dispatchThreadgroups:MTLSizeMake((w + 7) / 8, (h + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)]; }

int main(void)
{ @autoreleasepool {
    device = MTLCreateSystemDefaultDevice();
    if (!device) { puts("no GPU here: the kernels were not run"); return 0; }
    for (int i = 0; i < 6000 && !cloud_ready(); i++) usleep(10000); // compiled in the background, slow on a busy Mac
    assert(cloud_ready());
    static float cm[CH][CW][4], cl[CH][CW][4], dep[H][W], own[H][W][2], out[H][W][2];
    // Left half: a cloud 100 away that hides all and moved by 1/10 of the width and 1/20 of the height; beside it none, but values that are no numbers.
    for (int y = 0; y < CH; y++) for (int x = 0; x < CW; x++) {
        const int c = x < CW / 2;
        const float m[4] = { c ? 0.1f : NAN, c ? -0.05f : INFINITY, c ? 100 : NAN, 0 };
        memcpy(cm[y][x], m, sizeof m);
        for (int k = 0; k < 4; k++) cl[y][x][k] = c ? 0 : 1;
    }
    // From above: sky, a wall 1000 away, a wall 20 away. near = 0.05, 1 near and 0 far.
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        dep[y][x] = y < 60 ? 0 : y < 120 ? 0.05f / 1000 : 0.05f / 20;
        own[y][x][0] = 1.5f; own[y][x][1] = -2.5f;
    }
    id<MTLTexture> motion = shared(MTLPixelFormatRGBA32Float, CW, CH), light = shared(MTLPixelFormatRGBA32Float, CW, CH), small = shared(MTLPixelFormatRGBA32Float, CW, CH / 2);
    id<MTLTexture> depth = shared(MTLPixelFormatR32Float, W, H), title = shared(MTLPixelFormatRG32Float, W, H);
    [motion replaceRegion:MTLRegionMake2D(0, 0, CW, CH) mipmapLevel:0 withBytes:cm bytesPerRow:sizeof cm[0]];
    [light replaceRegion:MTLRegionMake2D(0, 0, CW, CH) mipmapLevel:0 withBytes:cl bytesPerRow:sizeof cl[0]];
    [depth replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:dep bytesPerRow:sizeof dep[0]];
    [title replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:own bytesPerRow:sizeof own[0]];
    NSMutableArray *retain = [NSMutableArray new];
    struct cloud_args a;
    const u64 reversed = 0x8;
    assert(!cloud_lay_in(&a, depth, title, W, H, 2, 1, 0.05f, reversed, retain));                     // no clouds kept yet
    assert(!cloud_keep_in(motion, small, retain) && !cloud_keep_in(nil, light, retain));
    id<MTLTexture> kept = cloud_keep_in(motion, light, retain);
    assert(kept);
    // Not reversed, motion at the output's size, clouds that are old: the title's motion stays, and the clouds are used up.
    cloud_lies = now_ns(); assert(!cloud_lay_in(&a, depth, title, W, H, 2, 1, 0.05f, 0, retain) && !cloud_lies);
    cloud_lies = now_ns(); assert(!cloud_lay_in(&a, depth, title, W, H, 2, 1, 0.05f, reversed | 0x2, retain) && !cloud_lies);
    cloud_lies = now_ns() - 2 * (u64)CLOUD_AGE; assert(!cloud_lay_in(&a, depth, title, W, H, 2, 1, 0.05f, reversed, retain));
    cloud_lies = now_ns();
    // The title's motion is in halves across: its own factor is 2 there.
    id<MTLTexture> laid = cloud_lay_in(&a, depth, title, W, H, 2, 1, 0.05f, reversed, retain);
    assert(laid && laid != title && laid.width == W && laid.pixelFormat == title.pixelFormat && made_textures == 2);
    id<MTLCommandBuffer> cb = [[device newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    [e setComputePipelineState:cloud_pso[CLOUD_KEEP]];
    [e setTexture:motion atIndex:0]; [e setTexture:light atIndex:1]; [e setTexture:kept atIndex:2];
    groups(e, CW, CH);
    [e memoryBarrierWithScope:MTLBarrierScopeTextures];
    [e setComputePipelineState:cloud_lay_pso(depth)];
    [e setTexture:title atIndex:0]; [e setTexture:depth atIndex:1]; [e setTexture:kept atIndex:2]; [e setTexture:laid atIndex:3];
    [e setBytes:&a length:sizeof a atIndex:0];
    groups(e, W, H);
    [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted);
    [laid getBytes:out bytesPerRow:sizeof out[0] fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        if (x > W / 2 - 8 && x < W / 2 + 8) continue;                                                 // the cloud's rim: between the two
        const int cloud = x < W / 2 && y < 120;
        const float want_x = cloud ? 0.1f * W / 2 : 1.5f, want_y = cloud ? -0.05f * H : -2.5f;
        if (!(fabsf(out[y][x][0] - want_x) < 0.02f && fabsf(out[y][x][1] - want_y) < 0.02f)) {
            printf("FAILED at %d,%d: %g %g, not %g %g\n", x, y, out[y][x][0], out[y][x][1], want_x, want_y);
            return 1;
        }
    }
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) assert(isfinite(out[y][x][0]) && isfinite(out[y][x][1]));
    printf("the kernels ran on %s\n", device.name.UTF8String);
} return 0; }
M
clang -fobjc-arc -Wall -Werror -Wno-unused-function -I. -o "$tmp/gpu" "$tmp/gpu.m" -framework Foundation -framework Metal
"$tmp/gpu"
echo 'Cloud motion checks passed'
