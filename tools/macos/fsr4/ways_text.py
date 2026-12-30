# SPDX-License-Identifier: GPL-3.0-or-later
"""The text of WinMac's own ways through FSR 4 (ways.py says what they do and where they go): two small programs for the graphics chip and the functions that
call them. All of it is our own; no line of the runtime is in here."""

METER = r'''// WinMac's own first step for FSR 4 on the chips before the M5 (ways.py, in_once). It replaces up to three steps of the port that each walk over the
// whole picture: the checked copy of the color, the copy of the depth, and the brightness of every 64x64 tile. The numbers are those of the three steps,
// bit for bit, so this file is compiled without fast math and every sum keeps its order.
#include <metal_stdlib>
using namespace metal;

struct WinmacInputs { uint2 color, depth, size; float preExposure; uint reserved; };
constant bool keep_color [[function_constant(0)]];      // also write the checked color, for steps that read it themselves (in_direct)
constant bool keep_depth [[function_constant(1)]];      // also copy the depth, where PRE cannot read it in place

// One invalid HDR sample would poison the exposure and the history. A channel that is infinite or no number counts as zero.
static float4 winmac_finite(float4 c) {
    const uint4 bits = as_type<uint4>(c);
    return as_type<float4>(select(bits, uint4(0), (bits & 0x7f800000u) == 0x7f800000u));
}

// The mean of four in this order. Another order would round differently.
static float winmac_mean(float a, float b, float c, float d) { return (((a + b) + c) + d) * 0.25f; }

// The threads of a group lie on a Z curve: a quad is a 2x2 block, sixteen threads are a 4x4 block, all 256 are 16x16.
static uint2 winmac_curve(uint i) {
    return uint2((i & 1) | (i >> 1 & 2) | (i >> 2 & 4) | (i >> 3 & 8), (i >> 1 & 1) | (i >> 2 & 2) | (i >> 3 & 4) | (i >> 4 & 8));
}
static float winmac_mean4(threadgroup const float *v) { return winmac_mean(v[0], v[1], v[2], v[3]); }

// One group is one 64x64 tile. Its 256 threads walk over it together, 16x16 pixels at a time, so neighbours are read and written at the same moment.
kernel void winmac_meter(texture2d<float, access::read> color [[texture(0)]], texture2d<float, access::write> tiles [[texture(1)]],
                         texture2d<float, access::write> color_out [[texture(2), function_constant(keep_color)]],
                         depth2d<float, access::read> depth [[texture(3), function_constant(keep_depth)]],
                         texture2d<float, access::write> depth_out [[texture(4), function_constant(keep_depth)]], constant WinmacInputs &in [[buffer(0)]],
                         uint2 group [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]], uint simd [[simdgroup_index_in_threadgroup]]) {
    threadgroup float fours[256], sixteens[16];      // the means of 4x4 pixels and of 16x16 pixels
    const uint i = simd * 32 + lane;
    const uint2 corner = group * 64 + winmac_curve(i);
    for (uint block = 0; block < 16; ++block) {
        const uint2 p = corner + winmac_curve(block) * 16;
        const bool inside = all(p < in.size);
        float4 c = 0;
        if (inside) c = winmac_finite(color.read(p + in.color));
        float v = log(max(1e-6f, dot(float3(0.2126f, 0.7152f, 0.0722f), c.rgb / in.preExposure)));
        if (inside) {
            if (keep_depth) depth_out.write(float4(depth.read(p + in.depth)), p);
            if (keep_color) color_out.write(c, p);
        }
        v = winmac_mean(v, quad_shuffle_xor(v, 2), quad_shuffle_xor(v, 1), quad_shuffle_xor(v, 3));          // right for the first lane of a quad. The port adds these four down first
        v = winmac_mean(v, simd_shuffle_xor(v, 4), simd_shuffle_xor(v, 8), simd_shuffle_xor(v, 12));         // right for the first of sixteen lanes
        if ((lane & 15) == 0) fours[block * 16 + (i >> 4)] = v;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (i < 16) {
        float v[4];
        for (uint q = 0; q < 4; ++q) v[q] = winmac_mean4(fours + i * 16 + q * 4);
        sixteens[i] = winmac_mean(v[0], v[1], v[2], v[3]);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (i == 0) tiles.write(float4(winmac_mean(winmac_mean4(sixteens), winmac_mean4(sixteens + 4), winmac_mean4(sixteens + 8), winmac_mean4(sixteens + 12))), group);
}
'''

PREPARE = r'''// WinMac's own form of the step that prepares the color for FSR 4 (ways.py, in_once): it checks the color itself, so no copy of it is needed.
// The port compiles this step with fast math, so this file is compiled the same way.
#include <metal_stdlib>
using namespace metal;

struct WinmacInputs { uint2 color, depth, size; float preExposure; uint reserved; };

kernel void winmac_prepare(texture2d<float, access::read> color [[texture(0)]], texture2d<float, access::read> exposure [[texture(1)]],
                           texture2d<float, access::write> prepared [[texture(2)]], constant WinmacInputs &in [[buffer(0)]],
                           uint2 p [[thread_position_in_grid]]) {
    if (any(p >= in.size)) return;
    const float scale = exposure.read(uint2(0)).x / in.preExposure;
    const uint4 bits = as_type<uint4>(color.read(p + in.color));
    const float4 c = as_type<float4>(select(bits, uint4(0), (bits & 0x7f800000u) == 0x7f800000u));
    prepared.write(float4(max(log(c.rgb * 150.0f * scale + 1.0f) * 0x1.e0ded2p-4f, 0.0f), 0.0f), p);
}
'''

ONCE = r'''// WinMac's own ways through the port's steps, for the chips before the M5. ways.py puts this file inside class Runtime of a copy of the port and calls
// it from there. Every way computes the same picture, bit for bit. Which ones are faster differs from chip to chip, so each has a name (winmac_way) and
// tune.sh measures them on the Mac itself. Anything that is not as expected here answers no, and the port's own steps run.
    struct WinmacInputs { uint32_t color[2], depth[2], size[2]; float preExposure; uint32_t reserved; };
    static constexpr NSUInteger kWinmacInputs = 8448;      // where "copyColor" keeps its constants: that step does not run together with ours
    id<MTLComputePipelineState> winmacMeter_[2][2] = {}, winmacPrepare_ = nil;      // the first by what it also copies: [color][depth]
    int winmacReady_ = -1;

    // The first step is compiled exact and the second with fast math, as the port does it with the steps they replace.
    bool winmac_ready() {
        if (winmacReady_ >= 0) return winmacReady_ == 1;
        winmacReady_ = 0;
        NSError *e = nil;
        auto library = [&](const char *text, bool exact) {
            MTLCompileOptions *how = [MTLCompileOptions new];
            how.languageVersion = MTLLanguageVersion2_3;
            how.mathMode = exact ? MTLMathModeSafe : MTLMathModeFast;
            how.mathFloatingPointFunctions = exact ? MTLMathFloatingPointFunctionsPrecise : MTLMathFloatingPointFunctionsFast;
            return [device_ newLibraryWithSource:[NSString stringWithUTF8String:text] options:how error:&e];
        };
        auto pipeline = [&](id<MTLLibrary> lib, NSString *name, bool color, bool depth) -> id<MTLComputePipelineState> {
            MTLFunctionConstantValues *values = [MTLFunctionConstantValues new];
            [values setConstantValue:&color type:MTLDataTypeBool atIndex:0];
            [values setConstantValue:&depth type:MTLDataTypeBool atIndex:1];
            MTLComputePipelineDescriptor *d = [MTLComputePipelineDescriptor new];
            d.computeFunction = [lib newFunctionWithName:name constantValues:values error:&e];
            d.maxTotalThreadsPerThreadgroup = 256;
            d.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
            id<MTLComputePipelineState> pso = d.computeFunction ? [device_ newComputePipelineStateWithDescriptor:d options:MTLPipelineOptionNone reflection:nil error:&e] : nil;
            return pso.threadExecutionWidth == 32 && pso.maxTotalThreadsPerThreadgroup >= 256 ? pso : nil;
        };
        id<MTLLibrary> meter = library(kWinmacMeterMetal, true), prepare = library(kWinmacPrepareMetal, false);
        bool all = meter && prepare && (winmacPrepare_ = pipeline(prepare, @"winmac_prepare", false, false));
        for (int c = 0; c < 2; ++c) for (int d = 0; d < 2; ++d) all = all && (winmacMeter_[c][d] = pipeline(meter, @"winmac_meter", c, d));
        if (all) winmacReady_ = 1;
        else fprintf(stderr, "winmac_fsr4: the way in_once cannot be built here (%s)\n", metal_error(e).c_str());
        return winmacReady_ == 1;
    }

    // in_once: one walk over the picture instead of three. Usually without any copy of the depth. The formats are the ones the adapter checks for invalid values.
    bool winmac_once(const Frame &f, const Fsr4InputPrepared &p, const Session &s, bool fits) {
        const MTLPixelFormat color = f.color.pixelFormat;
        return fits && winmac_way("in_once") && s.modelLite && s.splitAutoExposure && s.preparedColor && p.autoExposure && std::max(p.rw, p.rh) >= 128 &&
            (depth_format(f.depth.pixelFormat) || !(p.copyMask & FSR4_INPUT_COPY_DEPTH)) &&
            (color == MTLPixelFormatRGBA16Float || color == MTLPixelFormatRGBA32Float || color == MTLPixelFormatRG11B10Float) && winmac_ready();
    }

    void winmac_step(id __strong &enc, bool m4, FrameSlot &slot, const std::string &tag, id<MTLComputePipelineState> pso, std::initializer_list<id<MTLTexture>> textures,
                     MTLSize groups, MTLSize threads, bool publish) {
        if (slot.stageProfiler) slot.stageProfiler->begin_stage(enc, tag);
        bind_dense(enc, m4, slot, tag, {{slot.constants, kWinmacInputs}}, textures);
        [enc setComputePipelineState:pso];
        [enc dispatchThreadgroups:groups threadsPerThreadgroup:threads];
        if (publish || slot.stageProfiler) barrier(enc, m4);
        if (slot.stageProfiler) slot.stageProfiler->end_stage(enc);
    }
    // After a copy the port sets a barrier itself. Without one the brightness needs its own.
    void winmac_meter(id __strong &enc, bool m4, FrameSlot &slot, const Frame &f, const Fsr4InputPrepared &p, const View &v, bool color, bool depth) {
        const WinmacInputs in = {{p.colorRegion.x, p.colorRegion.y}, {p.depthRegion.x, p.depthRegion.y}, {p.rw, p.rh}, p.preExposure, 0};
        put(slot, kWinmacInputs, in);
        winmac_step(enc, m4, slot, "winmacMeter", winmacMeter_[color][depth], {f.color, v.luma, v.colorCopy ?: v.luma, f.depth, v.depthCopy ?: v.luma},
                    MTLSizeMake(ceil_div(p.rw, 64), ceil_div(p.rh, 64), 1), MTLSizeMake(256, 1, 1), !color && !depth);
    }
    void winmac_prepare(id __strong &enc, bool m4, FrameSlot &slot, const Frame &f, const Fsr4InputPrepared &p, const View &v) {
        winmac_step(enc, m4, slot, "winmacPrepare", winmacPrepare_, {f.color, v.autoExposure, v.preparedColor},
                    MTLSizeMake(ceil_div(p.rw, 16), ceil_div(p.rh, 16), 1), MTLSizeMake(16, 16, 1), true);
    }
'''
