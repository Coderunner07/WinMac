#!/bin/sh
# Verifies and benchmarks WINMAC_WIRE_OVERLAY_STEADY_2X2 (wire_resolve_steady / wire_resolve_rgb9e5_steady)
# against the original 1x1 wire_resolve / wire_resolve_rgb9e5 on the real wire-overlay.h header,
# checking bit-exact equality (diff == 0) across RGB9E5, RGBA16F, border pixels, negative wire depth,
# NaN coverage texels, reversed=0/1, and odd output dimensions.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/wire-resolve-steady.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/test.m" <<'OBJC'
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef uint64_t u64;
static id<MTLDevice> device;
static int gpu_family = 1009;
static void apply_mesh_req_tpg(id d, NSUInteger x, NSUInteger y, NSUInteger z) { (void)d; (void)x; (void)y; (void)z; }
static double hdr_headroom(void) { return 0; } // SDR, as hdr.h says without an HDR screen
#include "wire-overlay.h"

enum { W = 1040, H = 656, OUTW = 1728, OUTH = 1080, ODDW = 101, ODDH = 77 };

static int cmp_double(const void *a, const void *b) {
    double da = *(const double *)a, db = *(const double *)b;
    return (da > db) - (da < db);
}

static void sync_cb(id<MTLCommandBuffer> cb) {
    [cb commit];
    [cb waitUntilCompleted];
    if (cb.status != MTLCommandBufferStatusCompleted) {
        NSLog(@"GPU error: %@", cb.error);
        exit(1);
    }
}

static double bench_gpu(id<MTLCommandQueue> q, int warmup, int iters, void (^encode)(id<MTLCommandBuffer>)) {
    for (int i = 0; i < warmup; i++) @autoreleasepool {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        encode(cb);
        sync_cb(cb);
    }
    double times[64];
    int n = iters > 64 ? 64 : iters;
    for (int i = 0; i < n; i++) @autoreleasepool {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        encode(cb);
        sync_cb(cb);
        times[i] = (cb.GPUEndTime - cb.GPUStartTime) * 1000.0;
    }
    qsort(times, n, sizeof(double), cmp_double);
    return times[n / 2];
}

static id<MTLTexture> make_priv_tex(id<MTLDevice> d, id<MTLCommandQueue> q, int w, int h, MTLPixelFormat fmt, const void *src, size_t bpp) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> priv = [d newTextureWithDescriptor:td];
    if (src) {
        id<MTLBuffer> stg = [d newBufferWithBytes:src length:(size_t)w * h * bpp options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromBuffer:stg sourceOffset:0 sourceBytesPerRow:(size_t)w * bpp sourceBytesPerImage:(size_t)w * h * bpp
               sourceSize:MTLSizeMake(w, h, 1) toTexture:priv destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [b endEncoding];
        sync_cb(cb);
    }
    return priv;
}

static void readback_tex(id<MTLDevice> d, id<MTLCommandQueue> q, id<MTLTexture> priv, void *dst, size_t bpp) {
    size_t len = priv.width * priv.height * bpp;
    id<MTLBuffer> stg = [d newBufferWithLength:len options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
    [b copyFromTexture:priv sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
            sourceSize:MTLSizeMake(priv.width, priv.height, 1) toBuffer:stg destinationOffset:0
     destinationBytesPerRow:priv.width * bpp destinationBytesPerImage:len];
    [b endEncoding];
    sync_cb(cb);
    memcpy(dst, stg.contents, len);
}

static uint16_t f32_to_f16(float f) {
    __fp16 h = (__fp16)f;
    uint16_t u;
    memcpy(&u, &h, 2);
    return u;
}

int main(void) { @autoreleasepool {
    device = MTLCreateSystemDefaultDevice();
    if (!device) { fprintf(stderr, "No Metal device\n"); return 1; }
    id<MTLCommandQueue> q = [device newCommandQueue];
    printf("wire-resolve-steady (%s, %dx%d):\n", device.name.UTF8String, OUTW, OUTH);

    static float zbuf[W * H];
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++)
        zbuf[y * W + x] = (y < H / 4) ? 0.0f : (0.1f / (2.0f + (float)(x % 50) * 0.4f));
    MTLTextureDescriptor *dtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:W height:H mipmapped:NO];
    dtd.storageMode = MTLStorageModePrivate; dtd.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> sceneDep = [device newTextureWithDescriptor:dtd];
    {
        id<MTLBuffer> stg = [device newBufferWithBytes:zbuf length:sizeof zbuf options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [q commandBuffer]; id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromBuffer:stg sourceOffset:0 sourceBytesPerRow:W * 4 sourceBytesPerImage:sizeof zbuf sourceSize:MTLSizeMake(W, H, 1)
                toTexture:sceneDep destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [b endEncoding]; sync_cb(cb);
    }

    uint16_t *wcov = calloc(OUTW * OUTH, 2);
    float *wdep = calloc(OUTW * OUTH, 4);
    uint32_t *winit = malloc(OUTW * OUTH * 4);
    uint16_t *wfinit = malloc((size_t)OUTW * OUTH * 8);
    for (int y = 0; y < OUTH; y++) for (int x = 0; x < OUTW; x++) {
        winit[y * OUTW + x] = (16u << 27) | (200u << 18) | (180u << 9) | 160u;
        wfinit[(y * OUTW + x) * 4 + 0] = f32_to_f16(0.8f); wfinit[(y * OUTW + x) * 4 + 1] = f32_to_f16(0.9f);
        wfinit[(y * OUTW + x) * 4 + 2] = f32_to_f16(1.0f); wfinit[(y * OUTW + x) * 4 + 3] = f32_to_f16(1.0f);
        if (y == 220 || y == 221 || y == 340 || x == OUTW - 1 || y == OUTH - 1 || (x + y * 3) % 400 == 0) {
            wcov[y * OUTW + x] = f32_to_f16(0.6f);
            wdep[y * OUTW + x] = (x % 23 == 0) ? -0.1f : 0.05f;
        }
    }
    // Exercise NaN coverage texel alongside a live pixel in the same 2x2 quad.
    wcov[100 * OUTW + 100] = 0x7e00;
    wcov[100 * OUTW + 101] = f32_to_f16(0.75f); wdep[100 * OUTW + 101] = 0.08f;

    id<MTLTexture> wCovTex = make_priv_tex(device, q, OUTW, OUTH, MTLPixelFormatR16Float, wcov, 2);
    id<MTLTexture> wDepTex = make_priv_tex(device, q, OUTW, OUTH, MTLPixelFormatR32Float, wdep, 4);
    id<MTLTexture> wSrc  = make_priv_tex(device, q, OUTW, OUTH, MTLPixelFormatR32Uint, winit, 4);
    id<MTLTexture> wD0   = make_priv_tex(device, q, OUTW, OUTH, MTLPixelFormatR32Uint, winit, 4);
    id<MTLTexture> wD1   = make_priv_tex(device, q, OUTW, OUTH, MTLPixelFormatR32Uint, winit, 4);
    id<MTLTexture> wfSrc = make_priv_tex(device, q, OUTW, OUTH, MTLPixelFormatRGBA16Float, wfinit, 8);
    id<MTLTexture> wfD0  = make_priv_tex(device, q, OUTW, OUTH, MTLPixelFormatRGBA16Float, wfinit, 8);
    id<MTLTexture> wfD1  = make_priv_tex(device, q, OUTW, OUTH, MTLPixelFormatRGBA16Float, wfinit, 8);

    struct wire_resolve_params wp = {
        .size = { OUTW, OUTH }, .gain = 0.85f, .k = 1.0f, .color = { 0.05f, 0.05f, 0.05f },
        .reversed = 1, .shift = { 0.0f, 0.0f }, .scale = { (float)W / OUTW, (float)H / OUTH },
        .depth = sceneDep.gpuResourceID._impl, .look = { 0.0f, 0.0f }, .dark = 0.2f, .knee = 1.0f, .edge = 0.0f
    };
    id<MTLComputePipelineState> wr_p0 = wire_resolve_pipeline(1), wr_p1 = wire_resolve_steady_pipeline(1);
    id<MTLComputePipelineState> wf_p0 = wire_resolve_pipeline(0), wf_p1 = wire_resolve_steady_pipeline(0);
    assert(wr_p0 && wr_p1 && wf_p0 && wf_p1);

    // Verify bit-exact equality first (fresh copy of source into D0 and D1).
    {
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromTexture:wSrc toTexture:wD0];
        [b copyFromTexture:wSrc toTexture:wD1];
        [b copyFromTexture:wfSrc toTexture:wfD0];
        [b copyFromTexture:wfSrc toTexture:wfD1];
        [b endEncoding];
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
        [en setComputePipelineState:wr_p0]; [en setTexture:wCovTex atIndex:0]; [en setTexture:wD0 atIndex:1]; [en setTexture:wDepTex atIndex:2];
        [en setBytes:&wp length:sizeof wp atIndex:0]; [en useResource:sceneDep usage:MTLResourceUsageRead];
        [en dispatchThreadgroups:MTLSizeMake((OUTW + 7) / 8, (OUTH + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [en setComputePipelineState:wr_p1]; [en setTexture:wCovTex atIndex:0]; [en setTexture:wD1 atIndex:1]; [en setTexture:wDepTex atIndex:2];
        [en setBytes:&wp length:sizeof wp atIndex:0]; [en useResource:sceneDep usage:MTLResourceUsageRead];
        [en dispatchThreadgroups:MTLSizeMake(((OUTW + 1) / 2 + 15) / 16, ((OUTH + 1) / 2 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [en setComputePipelineState:wf_p0]; [en setTexture:wCovTex atIndex:0]; [en setTexture:wfD0 atIndex:1]; [en setTexture:wDepTex atIndex:2];
        [en setBytes:&wp length:sizeof wp atIndex:0]; [en useResource:sceneDep usage:MTLResourceUsageRead];
        [en dispatchThreadgroups:MTLSizeMake((OUTW + 7) / 8, (OUTH + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [en setComputePipelineState:wf_p1]; [en setTexture:wCovTex atIndex:0]; [en setTexture:wfD1 atIndex:1]; [en setTexture:wDepTex atIndex:2];
        [en setBytes:&wp length:sizeof wp atIndex:0]; [en useResource:sceneDep usage:MTLResourceUsageRead];
        [en dispatchThreadgroups:MTLSizeMake(((OUTW + 1) / 2 + 15) / 16, ((OUTH + 1) / 2 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [en endEncoding];
        sync_cb(cb);
    }

    uint32_t *po0 = malloc((size_t)OUTW * OUTH * 4), *po1 = malloc((size_t)OUTW * OUTH * 4);
    readback_tex(device, q, wD0, po0, 4); readback_tex(device, q, wD1, po1, 4);
    int wdiff = 0; for (size_t i = 0; i < (size_t)OUTW * OUTH; i++) wdiff += (po0[i] != po1[i]);
    assert(wdiff == 0);

    uint16_t *fo0 = malloc((size_t)OUTW * OUTH * 8), *fo1 = malloc((size_t)OUTW * OUTH * 8);
    readback_tex(device, q, wfD0, fo0, 8); readback_tex(device, q, wfD1, fo1, 8);
    int wfdiff = 0; for (size_t i = 0; i < (size_t)OUTW * OUTH * 4; i++) wfdiff += (fo0[i] != fo1[i]);
    assert(wfdiff == 0);

    // Time each dispatch directly without blit subtraction (control flow depends only on read-only cov/wire/depth).
    double ms_wr0 = bench_gpu(q, 10, 25, ^(id<MTLCommandBuffer> cb) {
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder]; [en setComputePipelineState:wr_p0];
        [en setTexture:wCovTex atIndex:0]; [en setTexture:wD0 atIndex:1]; [en setTexture:wDepTex atIndex:2];
        [en setBytes:&wp length:sizeof wp atIndex:0]; [en useResource:sceneDep usage:MTLResourceUsageRead];
        [en dispatchThreadgroups:MTLSizeMake((OUTW + 7) / 8, (OUTH + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)]; [en endEncoding];
    });
    double ms_wr1 = bench_gpu(q, 10, 25, ^(id<MTLCommandBuffer> cb) {
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder]; [en setComputePipelineState:wr_p1];
        [en setTexture:wCovTex atIndex:0]; [en setTexture:wD1 atIndex:1]; [en setTexture:wDepTex atIndex:2];
        [en setBytes:&wp length:sizeof wp atIndex:0]; [en useResource:sceneDep usage:MTLResourceUsageRead];
        [en dispatchThreadgroups:MTLSizeMake(((OUTW + 1) / 2 + 15) / 16, ((OUTH + 1) / 2 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)]; [en endEncoding];
    });
    printf("  wire_resolve_rgb9e5: base %.3f ms -> steady 2x2 %.3f ms (%.2fx) diff=%d\n", ms_wr0, ms_wr1, ms_wr0 / ms_wr1, wdiff);

    double ms_wf0 = bench_gpu(q, 10, 25, ^(id<MTLCommandBuffer> cb) {
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder]; [en setComputePipelineState:wf_p0];
        [en setTexture:wCovTex atIndex:0]; [en setTexture:wfD0 atIndex:1]; [en setTexture:wDepTex atIndex:2];
        [en setBytes:&wp length:sizeof wp atIndex:0]; [en useResource:sceneDep usage:MTLResourceUsageRead];
        [en dispatchThreadgroups:MTLSizeMake((OUTW + 7) / 8, (OUTH + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)]; [en endEncoding];
    });
    double ms_wf1 = bench_gpu(q, 10, 25, ^(id<MTLCommandBuffer> cb) {
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder]; [en setComputePipelineState:wf_p1];
        [en setTexture:wCovTex atIndex:0]; [en setTexture:wfD1 atIndex:1]; [en setTexture:wDepTex atIndex:2];
        [en setBytes:&wp length:sizeof wp atIndex:0]; [en useResource:sceneDep usage:MTLResourceUsageRead];
        [en dispatchThreadgroups:MTLSizeMake(((OUTW + 1) / 2 + 15) / 16, ((OUTH + 1) / 2 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)]; [en endEncoding];
    });
    printf("  wire_resolve_float:  base %.3f ms -> steady 2x2 %.3f ms (%.2fx) diff=%d\n", ms_wf0, ms_wf1, ms_wf0 / ms_wf1, wfdiff);

    // Odd-dimension + non-reversed depth check
    {
        for (int y = 0; y < ODDH; y++) for (int x = 0; x < ODDW; x++) {
            wcov[y * ODDW + x] = (x == ODDW - 1 || y == ODDH - 1 || (x + y) % 13 == 0) ? f32_to_f16(0.55f) : 0;
            wdep[y * ODDW + x] = 0.04f;
        }
        id<MTLTexture> oc = make_priv_tex(device, q, ODDW, ODDH, MTLPixelFormatR16Float, wcov, 2);
        id<MTLTexture> ow = make_priv_tex(device, q, ODDW, ODDH, MTLPixelFormatR32Float, wdep, 4);
        id<MTLTexture> d0 = make_priv_tex(device, q, ODDW, ODDH, MTLPixelFormatR32Uint, winit, 4);
        id<MTLTexture> d1 = make_priv_tex(device, q, ODDW, ODDH, MTLPixelFormatR32Uint, winit, 4);
        struct wire_resolve_params owp = wp;
        owp.size[0] = ODDW; owp.size[1] = ODDH; owp.reversed = 0;
        owp.scale[0] = (float)W / ODDW; owp.scale[1] = (float)H / ODDH;
        id<MTLCommandBuffer> cb = [q commandBuffer];
        id<MTLComputeCommandEncoder> en = [cb computeCommandEncoder];
        [en setComputePipelineState:wr_p0]; [en setTexture:oc atIndex:0]; [en setTexture:d0 atIndex:1]; [en setTexture:ow atIndex:2];
        [en setBytes:&owp length:sizeof owp atIndex:0]; [en useResource:sceneDep usage:MTLResourceUsageRead];
        [en dispatchThreadgroups:MTLSizeMake((ODDW + 7) / 8, (ODDH + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [en setComputePipelineState:wr_p1]; [en setTexture:oc atIndex:0]; [en setTexture:d1 atIndex:1]; [en setTexture:ow atIndex:2];
        [en setBytes:&owp length:sizeof owp atIndex:0]; [en useResource:sceneDep usage:MTLResourceUsageRead];
        [en dispatchThreadgroups:MTLSizeMake(((ODDW + 1) / 2 + 15) / 16, ((ODDH + 1) / 2 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [en endEncoding]; sync_cb(cb);
        readback_tex(device, q, d0, po0, 4); readback_tex(device, q, d1, po1, 4);
        int odd_diff = 0; for (int i = 0; i < ODDW * ODDH; i++) odd_diff += (po0[i] != po1[i]);
        assert(odd_diff == 0);
    }

    free(wcov); free(wdep); free(winit); free(wfinit); free(po0); free(po1); free(fo0); free(fo1);
    puts("wire-resolve-steady: PASS");
    return 0;
} }
OBJC
/usr/bin/clang -mmacosx-version-min=15.0 -O2 -fobjc-arc -iquote "$ROOT/tools/metal/bridge" "$TMP/test.m" -framework Foundation -framework Metal -o "$TMP/test"
"$TMP/test"
