#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Not a test: prints the stand-in for AMD's network that redstone-handover.sh and redstone-present.sh are built with.
cat <<'OBJC'
// SPDX-License-Identifier: GPL-3.0-or-later
// A stand-in for AMD's network behind the functions of tools/metal/bridge/redstone.h, for tests: it mixes the two pictures half and half.
// It keeps the rules the real one has: `before` is the `now` of the last call, a fresh start gives no picture, the acts come in their order.
// How long it takes and what goes wrong is up to the test (stub).
#pragma once
#import <Foundation/Foundation.h>
#include "redstone.h"
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <unistd.h>

static struct {
    int rounds;                 // of work on the GPU for each pixel
    int refuses;                // every so many-th picture is refused, 0: none
    int ready;                  // what redstone_ready says
    int neural;                 // redstone_neural
    int network_us;             // what a network takes
    int slow_us;                // what it takes when that is not what redstone_neural_takes says, 0: it is
    int times;                  // pictures at other times than the middle: what redstone_times_ready says
    int beside;                 // how many of those were made
    int breaks;                 // from this network call on it fails, 0: never
    _Atomic int wrong;          // rules that were broken
    int asked, networks;
    unsigned long format;       // what redstone_ready was asked for last
} stub = { .ready = 1 };
static const void *stub_last;
enum { STUB_ORDERS = 4096 };
static struct { double from, to; } stub_orders[STUB_ORDERS];       // when the GPU was at each of them (s)
static _Atomic int stub_orders_n;
// The longest time a single one of them kept the GPU busy between `from` and `to`.
static double stub_busy(double from, double to)
{
    double most = 0;
    for (int i = 0; i < STUB_ORDERS && i < atomic_load(&stub_orders_n); i++) most = fmax(most, fmin(to, stub_orders[i].to) - fmax(from, stub_orders[i].from));
    return most;
}
static id<MTLComputePipelineState> stub_mix;
struct redstone_ahead { __unsafe_unretained id<MTLTexture> now, before, out; int next; };

static int stub_encode_at(id<MTLCommandBuffer> cb, float t, id<MTLTexture> now, id<MTLTexture> before, id<MTLTexture> out, id<MTLFence> wait, id<MTLFence> tell)
{
    if (!stub_mix) {
        NSError *e = nil;
        id<MTLLibrary> lib = [cb.device newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
            "kernel void mix_two(texture2d<float, access::read> a [[texture(0)]], texture2d<float, access::read> b [[texture(1)]],\n"
            "    texture2d<float, access::write> o [[texture(2)]], constant uint &rounds [[buffer(0)]], constant float &t [[buffer(1)]], uint2 p [[thread_position_in_grid]]) {\n"
            "    float4 c = mix(b.read(p), a.read(p), t); float x = c.r;\n"
            "    for (uint i = 0; i < rounds; i++) x = fract(sin(x + float(i)) * 43758.5f);\n"
            "    o.write(x > 2 ? float4(x) : c, p); }" options:nil error:&e];
        stub_mix = lib ? [cb.device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"mix_two"] error:&e] : nil;
        if (!stub_mix) { printf("stub: %s\n", e.localizedDescription.UTF8String); return 0; }
    }
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        if (done.status != MTLCommandBufferStatusCompleted) return;
        const int n = atomic_fetch_add(&stub_orders_n, 1) & (STUB_ORDERS - 1);
        stub_orders[n].from = done.GPUStartTime;
        stub_orders[n].to = done.GPUEndTime;
    }];
    id<MTLComputeCommandEncoder> e = [cb computeCommandEncoder];
    if (wait) [e waitForFence:wait];
    [e setComputePipelineState:stub_mix];
    [e setTexture:now atIndex:0];
    [e setTexture:before atIndex:1];
    [e setTexture:out atIndex:2];
    uint32_t rounds = (uint32_t)stub.rounds;
    [e setBytes:&rounds length:sizeof rounds atIndex:0];
    [e setBytes:&t length:sizeof t atIndex:1];
    [e dispatchThreads:MTLSizeMake(out.width, out.height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    if (tell) [e updateFence:tell];
    [e endEncoding];
    return 1;
}
static int stub_encode(id<MTLCommandBuffer> cb, id<MTLTexture> now, id<MTLTexture> before, id<MTLTexture> out, id<MTLFence> wait, id<MTLFence> tell)
{
    return stub_encode_at(cb, 0.5f, now, before, out, wait, tell);
}
// 1, 0 or -1 as the real one, before anything is encoded.
static __weak id<MTLCommandQueue> stub_queue;
static int stub_takes(id<MTLCommandBuffer> cb, const struct redstone_picture *p, char *why, size_t room)
{
    // As the real one: within a history all come on one queue.
    if (stub_queue && cb.commandQueue != stub_queue && !p->reset) { snprintf(why, room, "no open command buffer of the queue the pictures began on"); return -1; }
    if (!p->now || !p->before || !p->out || !p->depth || !p->motion) { atomic_fetch_add(&stub.wrong, 1); printf("stub: a texture is missing\n"); }
    if (stub.refuses && ++stub.asked % stub.refuses == 0) { snprintf(why, room, "the test wants it"); return -1; }
    const void *now = (__bridge const void *)p->now, *before = (__bridge const void *)p->before;
    if (!p->reset && before != stub_last) { atomic_fetch_add(&stub.wrong, 1); printf("stub: `before` is not the last `now`\n"); }
    stub_last = now;
    stub_queue = cb.commandQueue;
    return p->reset ? 0 : 1;
}
int redstone_asked(void) { const char *e = getenv("WINMAC_REDSTONE_FG"); return e && !strcmp(e, "1"); }
int redstone_there(id<MTLDevice> d, char *why, size_t room) { (void)d; (void)why; (void)room; return 1; }
static int stub_no_size;            // it has no steps for any size
int redstone_has_size(uint64_t w, uint64_t h, uint64_t iw, uint64_t ih) { (void)w; (void)h; (void)iw; (void)ih; return !stub_no_size; }
int redstone_ready(MTLPixelFormat f, uint64_t w, uint64_t h, uint64_t iw, uint64_t ih, char *why, size_t room)
{
    (void)w; (void)h; (void)iw; (void)ih;
    stub.format = f;
    // As the real one (redstone-net.h).
    if (f != MTLPixelFormatRGBA8Unorm && f != MTLPixelFormatBGRA8Unorm && f != MTLPixelFormatRGBA16Float) { snprintf(why, room, "pictures of this format are not made"); return -1; }
    if (stub.ready < 0) snprintf(why, room, "the test wants it");
    return stub.ready;
}
id<MTLComputePipelineState> redstone_take_program(int depth_is_r32f)
{
    static id<MTLComputePipelineState> made[2];
    if (!made[!!depth_is_r32f]) {
        NSString *d = depth_is_r32f ? @"texture2d<float, access::read>" : @"depth2d<float, access::read>";
        id<MTLDevice> gpu = MTLCreateSystemDefaultDevice();
        id<MTLLibrary> lib = [gpu newLibraryWithSource:[NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct T { uint w, h; float sx, sy, zs, zb; };\nkernel void f(%@ d [[texture(0)]], texture2d<float, access::read> m [[texture(1)]],\n"
            "    texture2d<float, access::write> td [[texture(2)]], texture2d<float, access::write> tm [[texture(3)]], constant T &a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
            "    if (p.x >= a.w || p.y >= a.h) return; td.write(float4(float4(d.read(p)).x * a.zs + a.zb), p); tm.write(float4(m.read(p).xy * float2(a.sx, a.sy), 0, 1), p); }", d] options:nil error:nil];
        made[!!depth_is_r32f] = [gpu newComputePipelineStateWithFunction:[lib newFunctionWithName:@"f"] error:nil];
    }
    return made[!!depth_is_r32f];
}
struct redstone_take redstone_take_args(uint32_t w, uint32_t h, float sx, float sy, float near_plane, float far_plane, int reversed)
{
    (void)near_plane; (void)far_plane; (void)reversed;
    return (struct redstone_take){ w, h, sx, sy, 1, 0 };
}
int redstone_make(id<MTLCommandBuffer> cb, const struct redstone_picture *p, char *why, size_t room)
{
    const int got = stub_takes(cb, p, why, room);
    if (got > 0) stub_encode(cb, p->now, p->before, p->out, p->fence, p->fence);
    return got;
}
int redstone_neural(void) { return stub.neural; }
double redstone_neural_takes(void) { return 2 * stub.network_us * 1e-6; }
int redstone_ahead(id<MTLCommandBuffer> cb, const struct redstone_picture *p, struct redstone_ahead **to, char *why, size_t room)
{
    *to = NULL;
    const int got = stub_takes(cb, p, why, room);
    if (got < 1) return got;
    struct redstone_ahead *a = calloc(1, sizeof *a);
    a->now = p->now; a->before = p->before; a->out = p->out;
    stub_encode(cb, p->now, p->before, p->out, p->fence, p->fence);
    *to = a;
    return 1;
}
int redstone_act(struct redstone_ahead *a, int act, id<MTLCommandBuffer> cb, id<MTLFence> fence, char *why, size_t room)
{
    (void)why; (void)room;
    if (act != a->next + 1) { atomic_fetch_add(&stub.wrong, 1); printf("stub: act %d behind %d\n", act, a->next); }
    a->next = act;
    return stub_encode(cb, a->now, a->before, a->out, nil, fence);
}
int redstone_network(struct redstone_ahead *a, int which, char *why, size_t room)
{
    (void)a; (void)which;
    if (stub.breaks && ++stub.networks >= stub.breaks) { snprintf(why, room, "the test wants it"); return 0; }
    usleep((useconds_t)(stub.slow_us ?: stub.network_us));
    return 1;
}
void redstone_let_go(struct redstone_ahead *a) { free(a); }
int redstone_times_ready(MTLPixelFormat f, uint64_t w, uint64_t h) { (void)f; (void)w; (void)h; return stub.times; }
int redstone_times(id<MTLCommandBuffer> cb, struct redstone_ahead *a, float t, id<MTLTexture> b, id<MTLTexture> n, id<MTLTexture> m, id<MTLTexture> o, id<MTLFence> f, char *why, size_t room)
{
    // Without the middle it stands behind the first act, else behind the last one.
    if (a && a->next != (m ? 2 : 0) && m) { atomic_fetch_add(&stub.wrong, 1); printf("stub: a picture at %.2f behind act %d\n", t, a->next); }
    if (!stub.times || !b || !n || !o || o == m) { snprintf(why, room, "the stand-in was not ready"); atomic_fetch_add(&stub.wrong, 1); return 0; }
    stub.beside++;
    return stub_encode_at(cb, t, n, b, o, f, f);
}
float redstone_camera_share(void) { return 1; }
const char *redstone_way(void) { return "the stand-in"; }
OBJC
