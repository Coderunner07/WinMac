// SPDX-License-Identifier: GPL-3.0-or-later
// WINMAC_REDSTONE_AGREE: a last look at the picture that AMD's networks made, against what both real pictures say. The second network mixes five sources with shares it knows for every fourth pixel only. Where
// a shadow goes over a car it takes the wrong ones now and then: a number plate is seen twice, and sunlit road lies in the shadow under a bumper, as the road that comes out there was in the sun in one of them.
// There are three ways in which a place may have gone from one picture to the other: along the title's motion, along the first network's, or not at all. A way along which both pictures show the same is likely the
// right one, and the made picture then lies between the two. What lies beyond is brought back to them. Where no way is sure the network knows best, and its picture stays as it is.
// Nothing here is AMD's. C++ on top of redstone-net.h.
#pragma once
#include "redstone-net.h"

namespace rsnet {

static const char *const AGREE = R"METAL(
#include <metal_stdlib>
using namespace metal;
constexpr sampler soft(coord::normalized, address::clamp_to_edge, filter::linear);
#define SIZE float2(RS_W, RS_H)
#define MOVED float2(RS_W / 3, RS_H / 3)
inline float ramp(float a, float b, float x) { const float k = clamp((x - a) / (b - a), 0.0f, 1.0f); return k * k * (3.0f - 2.0f * k); }
inline float most(half3 v) { return float(max(max(v.x, v.y), v.z)); }
inline float pixels(float2 way) { return length(way * SIZE); }
// What a difference of 1 in the codes of an SDR picture is in those of this one (redstone-times.h)
#ifdef RS_PQ
inline float code(half3 a) { return 3.0f * exp(-4.5f * most(a)); }
#else
inline float code(half3) { return 1.0f; }
#endif

struct Thing { float2 way; bool there; };
inline Thing thing(texture2d<uint, access::read> from, float2 at)
{
    const uint2 raw = from.read(uint2(clamp(int2(at * MOVED), int2(0), int2(MOVED) - 1))).xy;
    const bool there = raw.x != 0x7bff7bffu && raw.y != 0u;
    return { there ? float2(as_type<half2>(raw.x)) : float2(0.0f), there };
}
struct Pair { half3 a, b; };
#define PICTURES texture2d<half> before, texture2d<half> now, texture2d<float> way_before, texture2d<float> way_now, texture2d<uint, access::read> half_before, texture2d<uint, access::read> half_now, \
    texture2d<half, access::read> made
#define GIVEN before, now, way_before, way_now, half_before, half_now, made
#define BEFORE(u) before.sample(soft, (u), level(0)).xyz
#define NOW(u) now.sample(soft, (u), level(0)).xyz

// What belongs at `p`. closer: with a look around; without one it only says in `fits` whether there is anything to do.
inline half3 agreed(PICTURES, uint2 p, bool closer, thread bool &fits)
{
    const float2 at = (float2(p) + 0.5f) / SIZE, dot = 1.0f / SIZE;
    const half3 n = made.read(p).xyz;
    const Thing a = thing(half_before, at), b = thing(half_now, at);
    const bool both = a.there && b.there && pixels(a.way + b.way) < 2.0f;
    const float2 half_way = a.there ? a.way : -b.way;            // from the picture before to the middle, as the title has it
    const float far = pixels(half_way);

    Pair way[3] = { { BEFORE(at - a.way), NOW(at - b.way) }, { before.read(p).xyz, now.read(p).xyz }, { n, n } };
    const float unit = code(max(n, max(way[1].a, way[1].b)));
#define UNLIKE(x, y) (most(abs((x) - (y))) / unit)
    // Most of a picture lies between both real ones along every way that can count at all: there is nothing to do.
    float off[3] = { both ? UNLIKE(way[0].a, way[0].b) : 1.0f, UNLIKE(way[1].a, way[1].b), 1.0f };
    const half near = half(0.025f * unit);
#define FITS(k) (off[k] > 0.16f || (all(n >= min(way[k].a, way[k].b) - near) && all(n <= max(way[k].a, way[k].b) + near)))
    fits = FITS(0) && FITS(1);
    // The network's own way is only asked where the others say something else, or nothing.
    if (fits && min(off[0], off[1]) <= 0.16f) return n;
    const float2 f0 = way_before.sample(soft, at, level(0)).xy, f1 = way_now.sample(soft, at, level(0)).xy;
    way[2] = { BEFORE(at + f0), NOW(at + f1) };
    if (all(at + f0 >= 0.0f) && all(at + f0 <= 1.0f) && all(at + f1 >= 0.0f) && all(at + f1 <= 1.0f)) off[2] = UNLIKE(way[2].a, way[2].b);
    fits = fits && FITS(2);
    if (fits || !closer) return n;

    // How much both pictures differ along each way: here and around it ...
    const float2 around[4] = { float2(1.5f, 0.5f), float2(-0.5f, 1.5f), float2(-1.5f, -0.5f), float2(0.5f, -1.5f) };
    float narrow[3] = { 1.0f, 1.0f, 1.0f };                       // just here, which is enough to leave the network's picture alone: a letter that stands still over a road, a thin arm of a lamp
    for (int k = 0; k < 3; k++) {
        if (off[k] > 0.16f) { off[k] = 1.0f; continue; }
        const float2 to_a = k == 0 ? -a.way : k == 1 ? float2(0.0f) : f0, to_b = k == 0 ? -b.way : k == 1 ? float2(0.0f) : f1;
        float sum = off[k];
        for (int i = 0; i < 4; i++) { const float2 u = at + around[i] * dot; sum += UNLIKE(BEFORE(u + to_a), NOW(u + to_b)); }
        off[k] = max(0.5f * off[k], sum / 5.0f);
        // The network's way is known for squares of eight pixels: where it is right it is so for more than a few of them.
        narrow[k] = off[k];
        if (k == 2 && off[2] < 0.1f) {
            float wide = 0.0f;
            for (int i = 0; i < 4; i++) { const float2 u = at + around[i] * dot * 6.0f; wide += UNLIKE(BEFORE(u + to_a), NOW(u + to_b)); }
            off[2] = max(off[2], wide / 4.0f);
        }
    }
    // ... and for the first two on the way itself. Road that lies in the sun in both pictures may be in a shadow between them, and a line may go by between two looks at the same place. Here both look alike, but what
    // does not fit differs on the way there.
    if (far > 2.0f && min(off[0], off[1]) < 0.08f) {
        float along = 0.0f, still = 0.0f, seen = 0.0f;
        for (int i = 0; i < 4; i++) {
            const float2 u = at + half_way * (i == 0 ? -1.0f : i == 1 ? -0.5f : i == 2 ? 0.5f : 1.0f);
            still = max(still, UNLIKE(BEFORE(u), NOW(u)));
            const Thing c = thing(half_before, u), d = thing(half_now, u);
            if (!c.there || !d.there || pixels(c.way - half_way) > 2.0f + 0.35f * far) continue;
            along = max(along, UNLIKE(BEFORE(u - c.way), NOW(u - d.way)));
            seen += 1.0f;
        }
        off[0] = seen < 2.0f ? 1.0f : max(off[0], along);
        off[1] = max(off[1], still);
    }
    // A shadow that slides over a car goes along the network's way alone, so that one speaks for the picture even where another is surer. So does what stands still. The title's motion does not: road goes along it that
    // was in the sun and is so again.
    const float least = min(off[0], min(off[1], off[2]));
    float sure = 0.0f, backed = 0.0f;
    half3 right = n;
    for (int k = 0; k < 3; k++) {
        const float good = 1.0f - ramp(0.03f, 0.08f, off[k]), speaks = 1.0f - ramp(0.04f, 0.10f, narrow[k]), counts = good * (1.0f - ramp(0.015f, 0.05f, off[k] - least));
        const half slack = half((0.012f + 0.5f * min(off[k], 0.1f)) * unit);
        const half3 inside = clamp(n, min(way[k].a, way[k].b) - slack, max(way[k].a, way[k].b) + slack);
        backed = max(backed, (k ? speaks : counts) * (1.0f - ramp(0.01f, 0.04f, UNLIKE(n, inside))));
        if (counts > sure) { sure = counts; right = inside; }
    }
    return mix(n, right, half(sure * (1.0f - backed)));
}

// One place in ten or so has to be looked at more closely, and those lie scattered. A group collects its own first, and then its threads share them out: so they are next to each other, and the rest is done.
kernel void rs_agree(texture2d<half> before [[texture(0)]], texture2d<half> now [[texture(1)]], texture2d<float> way_before [[texture(2)]], texture2d<float> way_now [[texture(3)]],
    texture2d<uint, access::read> half_before [[texture(4)]], texture2d<uint, access::read> half_now [[texture(5)]], texture2d<half, access::read> made [[texture(6)]],
    texture2d<half, access::write> to [[texture(7)]], uint2 p [[thread_position_in_grid]], uint i [[thread_index_in_threadgroup]],
    threadgroup uint *places [[threadgroup(0)]], threadgroup atomic_uint &many [[threadgroup(1)]])
{
    if (i == 0) atomic_store_explicit(&many, 0u, memory_order_relaxed);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    bool fits = true;
    const half3 n = agreed(GIVEN, p, false, fits);
    if (fits) to.write(half4(n, 1.0h), p);
    const uint mine = fits ? 0u : 1u, here = simd_sum(mine), before_me = simd_prefix_exclusive_sum(mine);
    uint first = 0;
    if (here) { if (simd_is_first()) first = atomic_fetch_add_explicit(&many, here, memory_order_relaxed); first = simd_broadcast_first(first); }
    if (!fits) places[first + before_me] = p.x | p.y << 16;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (i >= atomic_load_explicit(&many, memory_order_relaxed)) return;
    const uint2 q = uint2(places[i] & 0xffffu, places[i] >> 16);
    to.write(half4(agreed(GIVEN, q, true, fits), 1.0h), q);
}
)METAL";

struct Agree {
    __strong id<MTLComputePipelineState> program = nil;
    __strong id<MTLTexture> made = nil;          // what the network's last step writes to, in place of the picture that is shown
    uint16_t before = 0, now = 0, half_before = 0, half_now = 0;
};

// Everything that can fail. Not where pictures are waited for: it compiles. made: like the pictures that are shown
inline std::shared_ptr<Agree> agree_open(const RSNet *net, MTLPixelFormat made, std::string &why)
{
    @autoreleasepool {
        const Plan &plan = net->plan;
        const auto none = [&](const std::string &what) { why = what; return std::shared_ptr<Agree>(); };
        const std::vector<std::string> textures = texture_names(plan);
        auto g = std::make_shared<Agree>();
        const auto named = [&](const char *name, uint16_t &to) { const int i = find(textures, name); to = uint16_t(std::max(i, 0)); return i >= 0; };
        if (!named("flow_before", g->before) || !named("flow_now", g->now) || !named("splat_before", g->half_before) || !named("splat_now", g->half_now)) return none("the plan names its pictures otherwise");
        for (const Picture &p : plan.textures)
            if ((p.name == "splat_now" || p.name == "splat_before") && (p.format != MTLPixelFormatRG32Uint || p.w != plan.w / 3 || p.h != plan.h / 3)) return none("the plan moves pictures otherwise");
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:made width:plan.w height:plan.h mipmapped:NO];
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        d.storageMode = MTLStorageModePrivate;
        g->made = [net->device newTextureWithDescriptor:d];
        if (!g->made) return none("no memory for it");
        g->made.label = @"Redstone, as the network made it";
        MTLCompileOptions *options = [MTLCompileOptions new];
        options.mathMode = MTLMathModeRelaxed;
        NSMutableDictionary *macros = [@{ @"RS_W": @(plan.w), @"RS_H": @(plan.h) } mutableCopy];
        if (net->format == MTLPixelFormatRGBA16Float) macros[@"RS_PQ"] = @1;
        options.preprocessorMacros = macros;
        NSError *error = nil;
        id<MTLLibrary> library = [net->device newLibraryWithSource:@(AGREE) options:options error:&error];
        id<MTLFunction> f = [library newFunctionWithName:@"rs_agree"];
        g->program = f ? [net->device newComputePipelineStateWithFunction:f error:&error] : nil;
        if (!g->program || g->program.maxTotalThreadsPerThreadgroup < 64) return none(string_of(error));
        return g;
    }
}

// Behind the network's last step, which wrote to `made`: `to` gets what is shown. Waits for `fence` and updates it. false: nothing was put in.
inline bool agree_put(const RSNet *net, const Agree &g, id<MTLCommandBuffer> commands, id<MTLTexture> before, id<MTLTexture> now, id<MTLTexture> made, id<MTLTexture> to, id<MTLFence> fence)
{
    id<MTLComputeCommandEncoder> e = [commands computeCommandEncoder];
    if (!e) return false;
    e.label = @"Redstone, against both real pictures";
    if (fence) [e waitForFence:fence];
    [e setComputePipelineState:g.program];
    id<MTLTexture> const all[8] = { before, now, net->textures[g.before], net->textures[g.now], net->textures[g.half_before], net->textures[g.half_now], made, to };
    for (NSUInteger i = 0; i < 8; i++) [e setTexture:all[i] atIndex:i];
    const NSUInteger side = g.program.maxTotalThreadsPerThreadgroup >= 1024 ? 32 : g.program.maxTotalThreadsPerThreadgroup >= 256 ? 16 : 8;
    [e setThreadgroupMemoryLength:side * side * 4 atIndex:0];
    [e setThreadgroupMemoryLength:16 atIndex:1];
    [e dispatchThreads:MTLSizeMake(net->plan.w, net->plan.h, 1) threadsPerThreadgroup:MTLSizeMake(side, side, 1)];
    if (fence) [e updateFence:fence];
    [e endEncoding];
    return true;
}

} // namespace rsnet
