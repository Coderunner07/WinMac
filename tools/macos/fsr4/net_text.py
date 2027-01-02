# SPDX-License-Identifier: GPL-3.0-or-later
"""net_text.py: the two texts of net.py: HOST, the C++ part that builds and binds our own kernels for the network of FSR 4, and METAL, the kernels."""

HOST = r'''// Builds WinMac's own kernels for the network of FSR 4 (METAL below) and their weights, for the chips before the M5. net.py puts this text into
// the copy of the port, behind its Session. Whatever does not fit, the port's own steps stay, without an error: they compute the same numbers.
// Ways of WINMAC_FSR4_WAYS: netfp (rounding in FP32), and on top of it net7 (seven matrix products instead of eight), netds (step 4 inside step 1)
// and netdirect (no threadgroup memory).
struct WinmacNet {
    bool seven = false;
    std::vector<_Float16> w;
    double worst = 0;           // the largest sum any kernel can meet, counted in its last place: FP32 is exact below 2^24
    double peak = 0;            // the largest value that gets rounded: it goes through FP16, which ends at 65504
    bool exact = true;

    void put(double v) {
        const _Float16 h = (_Float16)v;
        exact = exact && (double)h == v;
        w.push_back(h);
    }
    void put_float(double v) {
        const float f = (float)v;
        exact = exact && (double)f == v;
        _Float16 h[2];
        std::memcpy(h, &f, 4);
        w.insert(w.end(), h, h + 2);
    }
    // x * m + bias: m(row, column) and bias(column) are whole numbers, |x| at most 128, a column counts 2^-shift(column), and the step adds at most
    // more(column) at its end. Rows and columns come in pairs of 8.
    template <typename M, typename B, typename S, typename E> void product(unsigned rows, unsigned columns, M m, B bias, S shift, E more) {
        // The other side of the seven products: a11, a12, a21+a22-a11, a21+a22, a12-a21-a22+a11, a11-a21, a22
        static const double most[7] = {128, 128, 384, 256, 512, 256, 128};
        for (unsigned c = 0; c < columns; c += 16) {
            double sum[8] = {};
            for (unsigned t = 0; t < (seven ? 7u : 2u); ++t) for (unsigned r = 0; r < rows; r += seven ? 16 : 8) for (unsigned i = 0; i < 8; ++i) for (unsigned j = 0; j < 8; ++j) {
                auto at = [&](unsigned k, unsigned n) { return std::ldexp((double)m(r + k * 8 + i, c + n * 8 + j), -int(shift(c + n * 8 + j))); };
                double v;
                if (seven) {
                    const double b11 = at(0, 0), b12 = at(0, 1), b21 = at(1, 0), b22 = at(1, 1);
                    const double all[7] = {b11, b21, b22 - b12 + b11, b12 - b11, b22, b22 - b12, b21 - b22 + b12 - b11};
                    v = all[t];
                } else v = at(0, t);
                put(v);
                sum[j] += (seven ? most[t] : 128.) * std::fabs(v);          // of both columns where there are eight products: more than enough
            }
            for (unsigned j = 0; j < 8; ++j) {
                const unsigned a = c + j, b = a + 8;
                const double x = std::fabs(std::ldexp((double)bias(a), -int(shift(a)))), y = std::fabs(std::ldexp((double)bias(b), -int(shift(b))));
                worst = std::max(worst, std::ldexp(sum[j] + 2 * x + y + std::max(more(a), more(b)), int(std::max(shift(a), shift(b)))));
            }
        }
        for (unsigned c = 0; c < columns; ++c) {
            const double v = std::ldexp((double)bias(c), -int(shift(c)));
            double sum = 0;
            for (unsigned r = 0; r < rows; ++r) sum += 128. * std::abs(m(r, c));
            peak = std::max(peak, std::ldexp(sum, -int(shift(c))) + std::fabs(v) + more(c));
            put_float(seven && c & 8 ? v - std::ldexp((double)bias(c - 8), -int(shift(c - 8))) : v);
        }
    }
    // One block, and `down`, the step with stride 2 behind it. `t4`: the port's own transformed 3x3 (4 times the true value), its sums at most `t4most`.
    uint32_t block(const uint8_t *blob, const PassParams &p, const PassParams *down, const std::vector<_Float16> &t4, double t4most, int sevens) {
        const uint32_t start = uint32_t(w.size());
        const unsigned nf = p.input.channels, s = p.q[0].rightShift, o = nf / 2;
        auto weight = [&](u32 at, unsigned columns) { return [=](unsigned r, unsigned c) { return int((int8_t)blob[at + r * columns + c]); }; };
        auto bias = [&](u32 at, unsigned columns) { return [=](unsigned c) { int32_t b = 0; if (at != kNoOffset) std::memcpy(&b, blob + at + 4 * (c % columns), 4); return b; }; };
        auto shift = [](const PassParams &from, unsigned q, unsigned columns) { return [&from, q, columns](unsigned c) { return from.q[c % columns < columns / 2 ? q : q + 1].rightShift; }; };
        auto before = [&](unsigned i, unsigned columns) { return [&p, i, columns](unsigned c) { const Epilogue &q = p.q[c % columns < columns / 2 ? i : i + 1]; return std::ldexp(128., int(q.residualShift) - int(q.rightShift)); }; };
        auto nothing = [](unsigned) { return 0.; };
        for (unsigned i = 0; i < 4096; ++i) {
            const unsigned at = i / 256;        // the sign that the kernels want at this place: minus on the right side, and the other way round in the last row
            const bool minus = at < 12 ? at % 4 == 3 : at == 12;
            put(std::ldexp((double)t4[2 * size_t(p.weights[0]) + i], -int(s + 2)) * (minus ? -1 : 1));
        }
        for (unsigned c = 0; c < 16; ++c) {
            const double b = bias(p.biases[0], 16)(c);
            put_float(std::ldexp(b, -int(s)));
            worst = std::max(worst, t4most + 4 * std::fabs(b));
            peak = std::max(peak, std::ldexp(t4most + 4 * std::fabs(b), -int(s + 2)));
        }
        const bool up = p.skip.channels != 0;
        seven = sevens > 0;
        product(nf, 2 * nf, weight(p.weights[1], 2 * nf), bias(p.biases[1], 2 * nf), [&](unsigned) { return p.q[1].rightShift; }, nothing);
        seven = up ? sevens == 2 : sevens > 0;
        product(2 * nf, nf, weight(p.weights[2], nf), bias(p.biases[2], nf), shift(p, 2, nf), before(2, nf));
        seven = sevens > 0;
        if (up) product(nf, 4 * o, weight(p.weights[3], 4 * o), bias(p.biases[3], o), shift(p, 4, o), before(4, o));
        if (down) {
            const unsigned columns = 2 * nf;
            const auto m = weight(down->weights[0], columns);
            const auto b = bias(down->biases[0], columns);
            const auto e = shift(*down, 4, columns);
            for (unsigned r = 0; r < 4 * nf; ++r) for (unsigned c = 0; c < columns; ++c) put(std::ldexp((double)m(r, c), -int(e(c))));
            for (unsigned c = 0; c < columns; ++c) {
                double sum = std::fabs((double)b(c));
                for (unsigned r = 0; r < 4 * nf; ++r) sum += 128. * std::abs(m(r, c));
                worst = std::max(worst, sum);
                peak = std::max(peak, std::ldexp(sum, -int(e(c))));
                put_float(std::ldexp((double)b(c), -int(e(c))));
            }
        }
        return start;
    }
};

// Is this the network the kernels are written for? Everything they take for granted is asked here, step by step.
inline bool winmac_net_fits(const Session &s) {
    if (!s.modelLite || s.profile != Profile::Int8Lite || s.neuralTileSize || s.native.size() != 5) return false;
    // simd_epilogue.h marks a step whose rounding simd_kernels.metal does in float. These kernels bring their own rounding and never read the mark.
    auto own = [](const Epilogue &q) { return q.flags & ~kFloatRound; };
    for (int id : {1, 2, 3, 4, 13}) {
        const auto it = s.native.find(id);
        if (it == s.native.end()) return false;
        const PassParams &p = it->second.parameters;
        const unsigned nf = p.input.channels;
        auto plain = [&](unsigned i, unsigned flags) { const Epilogue &q = p.q[i]; return !q.accumulatorShift && !q.residualShift && q.rightShift && q.rightShift <= 10 && own(q) == flags; };
        auto rest = [&](unsigned i) { const Epilogue &q = p.q[i]; return !q.accumulatorShift && q.residualShift <= 10 && q.rightShift && q.rightShift <= 10 && !own(q); };
        if (id == 4) {
            const PassParams &one = s.native.at(1).parameters;
            if (nf != 16 || p.output.channels != 32 || !plain(4, 0) || !plain(5, 0) || std::memcmp(&p.input, &one.output, sizeof(Tensor))
                || p.output.width * 2 != p.input.width || p.output.height * 2 != p.input.height || !p.output.bankStride) return false;
            continue;
        }
        if (!it->second.winograd || nf != (id == 2 || id == 3 ? 32u : 16u) || p.input.strideX != 16 || !plain(0, 0) || !plain(1, kReluBeforeRound) || !rest(2) || !rest(3)) return false;
        if (id == 3 ? !it->second.inputDispatch || p.output.channels != 16 || p.skip.channels != 16 || !rest(4) || !rest(5)
                    : it->second.inputDispatch || p.output.channels != nf || p.skip.channels) return false;
    }
    return true;
}

// Called once per session, after the port has built its own steps. `text`: the shader header of the port, `blob`: the INT8 weights.
inline void winmac_net_install(id<MTLDevice> device, Session &s, NSString *text, NSData *blob) {
    const bool seven = winmac_way("net7"), along = winmac_way("netds"), direct = winmac_way("netdirect");
    if (!seven && !along && !direct && !winmac_way("netfp")) return;
    auto leave = [](const char *why) { fsr4_logf("WinMac network: %s, the port's own steps stay", why); };
    if (!winmac_net_fits(s)) return leave("another model");
    const uint8_t *bytes = (const uint8_t *)blob.bytes;
    WinmacNet net;
    // M3 and later have room for it in every layer (seen in the compiled programs: on M1 and M2 step 3 would have to put 240 instead of 64 bytes per thread aside).
    const int sevens = !seven ? 0 : [device supportsFamily:MTLGPUFamilyApple9] ? 2 : 1;
    std::map<int, uint32_t> start;
    for (int id : {1, 2, 3, 13}) {
        const PassParams &p = s.native.at(id).parameters;
        std::vector<_Float16> t4;
        uint32_t most = 0;
        if (!prepare_simd_winograd_weights(bytes, blob.length, p, t4, &most)) return leave("no exact 3x3");
        start[id] = net.block(bytes, p, id == 1 && along ? &s.native.at(4).parameters : nullptr, t4, most, sevens);
    }
    if (!net.exact || net.worst >= 16777216. || net.peak >= 65504.) return leave("its sums do not fit into 24 bits");
    NSError *e = nil;
    MTLCompileOptions *co = [MTLCompileOptions new];
    co.languageVersion = MTLLanguageVersion3_0;
    co.preprocessorMacros = @{@"FSR411_SPECIALIZE": @1, @"WINMAC_NET_SEVEN": @(sevens), @"WINMAC_NET_DIRECT": @(int(direct))};
    id<MTLLibrary> lib = [device newLibraryWithSource:[text stringByAppendingString:[NSString stringWithUTF8String:kWinmacNetMetal]] options:co error:&e];
    if (!lib) return leave(metal_error(e).c_str());
    const unsigned threads = direct ? 32 : 128;
    std::map<int, id<MTLComputePipelineState>> made;
    for (int id_ : {1, 2, 3, 13}) {
        const auto &n = s.native.at(id_);
        const Tensor &d = s.native.at(4).parameters.output;
        const auto spec = specialize_metadata(n.parameters, id_ == 13);
        const uint32_t out[4] = {d.offset, d.strideX, d.strideY, d.bankStride};
        const bool down = id_ == 1 && along;
        MTLFunctionConstantValues *v = [MTLFunctionConstantValues new];
        [v setConstantValues:spec.values type:MTLDataTypeUInt4 withRange:NSMakeRange(0, kPassSpecializationCount)];
        [v setConstantValue:&start[id_] type:MTLDataTypeUInt atIndex:20];
        [v setConstantValue:out type:MTLDataTypeUInt4 atIndex:21];
        [v setConstantValue:&down type:MTLDataTypeBool atIndex:22];
        MTLComputePipelineDescriptor *desc = [MTLComputePipelineDescriptor new];
        desc.computeFunction = [lib newFunctionWithName:id_ == 3 ? @"winmac_net32_up" : id_ == 2 ? @"winmac_net32" : @"winmac_net16" constantValues:v error:&e];
        desc.maxTotalThreadsPerThreadgroup = threads;
        desc.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
        id<MTLComputePipelineState> pso = desc.computeFunction ? [device newComputePipelineStateWithDescriptor:desc options:MTLPipelineOptionNone reflection:nil error:&e] : nil;
        if (!pso) return leave(metal_error(e).c_str());
        if (pso.threadExecutionWidth != 32 || pso.maxTotalThreadsPerThreadgroup < threads || pso.staticThreadgroupMemoryLength > device.maxThreadgroupMemoryLength) return leave("too large for this chip");
        made[id_] = pso;
    }
    s.netWeights = [device newBufferWithBytes:net.w.data() length:net.w.size() * sizeof(_Float16) options:MTLResourceStorageModeShared];
    if (!s.netWeights) return leave("no memory");
    for (auto &m : made) {
        auto &n = s.native.at(m.first);
        n.pso = m.second;
        n.net = true;
        n.tileX = direct ? 16 : 32;
        n.tileY = direct ? 2 : 4;
        n.threads = threads;
    }
    s.native.at(4).along = along;
    fsr4_logf("WinMac network:%s%s%s, largest sum %.0f of 16777216, largest value %.0f of 65504", seven ? " seven products" : " eight products", along ? ", step 4 inside step 1" : "", direct ? ", no threadgroup memory" : "", net.worst, net.peak);
}
'''

METAL = r'''// WinMac's own kernels for the network of FSR 4 on the chips before the M5 (HOST above builds them, net.py puts them in).
// They compute the same whole numbers as the port's SIMD path, so the picture is the same bit for bit. What is different:
//   - Weights and biases carry the power of two of their step already. A sum of products then only has to be rounded and clamped, in FP32 and
//     without a detour through 32-bit integers. Every such sum is a whole number of at most 24 bits times one power of two, so FP32 holds it.
//   - WINMAC_NET_SEVEN: pairs of 8x8 blocks take seven matrix products instead of eight (Strassen's way, in Winograd's order). The operands are sums
//     of up to four INT8 values and exact in FP16. HOST proves the bound of every sum from the weights in use before it allows this.
//     2 is everywhere, 1 leaves out the middle layer of step 3: M1 and M2 would run out of registers there.
//   - WINMAC_NET_DOWN: the 2x2 step with stride 2 that follows the first block is computed with it. Its four taps are the four pixels at hand.
//   - WINMAC_NET_DIRECT: the 3x3 reads its window from the tensor instead of a copy in threadgroup memory.
// The host puts fsr411_model.h of the port (tensors, steps, function constants) and the three switches in front of this text.
using namespace metal;

#define NET_INLINE __attribute__((always_inline)) inline
#define NET_EACH(I, N) _Pragma("clang loop unroll(full)") for (uint I = 0; I < (N); ++I)

typedef simdgroup_matrix<half, 8, 8> Operand;
typedef simdgroup_matrix<float, 8, 8> Sum;

constant uint netStart [[function_constant(20)]];     // where the weights of this step begin
constant uint4 netDownOut [[function_constant(21)]];  // offset, strideX, strideY, bankStride of the step computed along
constant bool netDown [[function_constant(22)]];

// Each of the 32 lanes holds two neighbours of an 8x8 matrix: first column and row of the pair. The port checks this layout on every device first.
NET_INLINE ushort2 own_place(ushort lane) { return ushort2(((lane & 8u) >> 1) | ((lane & 1u) << 1), ((lane & 16u) >> 2) | ((lane >> 1) & 3u)); }
NET_INLINE Operand operand(half2 v) { Operand m; m.thread_elements()[0] = v.x; m.thread_elements()[1] = v.y; return m; }
NET_INLINE Sum begin(float2 v) { Sum m; m.thread_elements()[0] = v.x; m.thread_elements()[1] = v.y; return m; }
NET_INLINE float2 pair(thread const Sum &m) { return float2(m.thread_elements()[0], m.thread_elements()[1]); }
// Rounded in FP32, to the even neighbour, and clamped in FP16 (HOST asks that no sum is too large for it)
NET_INLINE half2 whole(float2 v, half low) { return clamp(half2(rint(v)), low, 127.h); }
NET_INLINE ushort packed(half2 v) { return as_type<ushort>(char2(short2(v))); }
NET_INLINE float2 numbers(device const half *w, uint i) { return *(device const float2 *)(w + i * 2u); }
NET_INLINE float power(uint up, uint down) { return float(1u << up) / float(1u << down); }

// The 4x4 windows of eight 2x2 tiles, seen from one lane. Outside the picture every value is zero.
#if WINMAC_NET_DIRECT
struct Window {
    device const uchar *base;
    uint strideY;
    bool4 inX, inY;
    half2 at(uint y, uint x, uint k) const {
        return select(half2(0), half2(*(device const char2 *)(base + y * strideY + x * 16u + k * 8u)), inX[x] && inY[y]);
    }
};
#else
constant uint kWide = 34, kHigh = 6;      // 32x4 pixels and one more on every side, 16 channels
struct Window {
    threadgroup const half *base;
    half2 at(uint y, uint x, uint k) const { return *(threadgroup const half2 *)(base + (y * kWide + x) * 16u + k * 8u); }
};
#endif

// 16 channels to 16 at one of the 16 places of the transformed 3x3 (Winograd, 2x2 out of 4x4), added to s
struct Sixteen { Sum low, high; };
NET_INLINE void place(thread Sixteen &s, uint i, half2 a, half2 b, device const half *w) {
    const Operand x = operand(a), y = operand(b);
    Operand m;
    w += i * 256u;
    simdgroup_load(m, w, 16);        simdgroup_multiply_accumulate(s.low, x, m, s.low);
    simdgroup_load(m, w + 8, 16);    simdgroup_multiply_accumulate(s.high, x, m, s.high);
    simdgroup_load(m, w + 128, 16);  simdgroup_multiply_accumulate(s.low, y, m, s.low);
    simdgroup_load(m, w + 136, 16);  simdgroup_multiply_accumulate(s.high, y, m, s.high);
}
NET_INLINE Sixteen begin(float4 v) { return {begin(v.xy), begin(v.zw)}; }
NET_INLINE float4 numbers(thread const Sixteen &s) { return float4(pair(s.low), pair(s.high)); }

// The way back out of the 4x4 places is a sum with signs. Each place that only one side needs is added by its own products (HOST has put the sign
// into its weights), so few additions are left: with p = place 1 and q = place 2 of a row, left = place 0 + p + q and right = p - q - place 3.
NET_INLINE void convolve(thread const Window &in, device const half *w, float4 bias, thread float4 v[4]) {
#define NET_ROW(Y) const half2 a##Y##0 = in.at(Y, 0, 0), a##Y##1 = in.at(Y, 1, 0), a##Y##2 = in.at(Y, 2, 0), a##Y##3 = in.at(Y, 3, 0), \
                               b##Y##0 = in.at(Y, 0, 1), b##Y##1 = in.at(Y, 1, 1), b##Y##2 = in.at(Y, 2, 1), b##Y##3 = in.at(Y, 3, 1);
#define NET_ACROSS(Y, P, OP, Q) const half2 a0 = a##P##0 OP a##Q##0, a1 = a##P##1 OP a##Q##1, a2 = a##P##2 OP a##Q##2, a3 = a##P##3 OP a##Q##3, \
                                            b0 = b##P##0 OP b##Q##0, b1 = b##P##1 OP b##Q##1, b2 = b##P##2 OP b##Q##2, b3 = b##P##3 OP b##Q##3; \
    place(left, Y * 4u, a0 - a2, b0 - b2, w); place(right, Y * 4u + 3u, a1 - a3, b1 - b3, w); place(q, Y * 4u + 2u, a2 - a1, b2 - b1, w);
    NET_ROW(1) NET_ROW(2)
    float4 l, r;
    {   // row 1 is in all four pixels, so the bias comes along with it
        Sixteen p = begin(bias), q = begin(float4(0));
        place(p, 5u, a11 + a12 + a21 + a22, b11 + b12 + b21 + b22, w);
        Sixteen left = p, right = p;
        NET_ACROSS(1u, 1, +, 2)
        l = numbers(left) + numbers(q); r = numbers(right) - numbers(q);
    }
    {   // row 2 with a sign
        Sixteen p = begin(float4(0)), q = p;
        place(p, 9u, a21 - a11 + a22 - a12, b21 - b11 + b22 - b12, w);
        Sixteen left = p, right = p;
        NET_ACROSS(2u, 2, -, 1)
        const float4 x = numbers(left) + numbers(q), y = numbers(right) - numbers(q);
        v[0] = l + x; v[1] = r + y; v[2] = l - x; v[3] = r - y;
    }
    {   // row 0 only above, row 3 only below: they add to what is there
        NET_ROW(0)
        Sixteen left = begin(v[0]), right = begin(v[1]), p = begin(float4(0)), q = p;
        place(p, 1u, a01 - a21 + a02 - a22, b01 - b21 + b02 - b22, w);
        NET_ACROSS(0u, 0, -, 2)
        v[0] = numbers(left) + (numbers(p) + numbers(q)); v[1] = numbers(right) + (numbers(p) - numbers(q));
    }
    {
        NET_ROW(3)
        Sixteen left = begin(v[2]), right = begin(v[3]), p = begin(float4(0)), q = p;
        place(p, 13u, a11 - a31 + a12 - a32, b11 - b31 + b12 - b32, w);
        NET_ACROSS(3u, 1, -, 3)
        v[2] = numbers(left) - (numbers(p) + numbers(q)); v[3] = numbers(right) - (numbers(p) - numbers(q));
    }
#undef NET_ROW
#undef NET_ACROSS
}

// Four pixels times weights: KP pairs of 8 channels in, one pair of 8 channels out. `b`: the biases of both, in the seven-product form the second
// one is what it has more than the first.
template <uint KP, bool SEVEN> NET_INLINE void product(thread const half2 a[4][2 * KP], device const half *w, float2 b0, float2 b1, thread float2 c[4][2]) {
    if (SEVEN) {
        Sum s[2] = {begin(b0), begin(b0)}, five[2] = {begin(b1), begin(b1)}, t[2];
#define NET_ADD(INTO, N, X) NET_EACH(k, KP) { Operand m; simdgroup_load(m, w + (N * KP + k) * 64u, 8); NET_EACH(i, 2u) { \
            const half2 a11 = a[2u * i][2u * k], a12 = a[2u * i][2u * k + 1u], a21 = a[2u * i + 1u][2u * k], a22 = a[2u * i + 1u][2u * k + 1u]; \
            (void)a11; (void)a12; (void)a21; (void)a22; simdgroup_multiply_accumulate(INTO[i], operand(X), m, INTO[i]); } }
        NET_ADD(s, 0u, a11)
        t[0] = s[0]; t[1] = s[1];
        NET_ADD(t, 1u, a12)
        NET_EACH(i, 2u) c[2u * i][0] = pair(t[i]);
        NET_ADD(s, 2u, a21 + a22 - a11)
        NET_ADD(five, 3u, a21 + a22)
        NET_EACH(i, 2u) t[i] = begin(pair(s[i]) + pair(five[i]));
        NET_ADD(t, 4u, a12 - (a21 + a22 - a11))
        NET_EACH(i, 2u) c[2u * i][1] = pair(t[i]);
        NET_ADD(s, 5u, a11 - a21)
        NET_EACH(i, 2u) c[2u * i + 1u][1] = pair(s[i]) + pair(five[i]);
        NET_ADD(s, 6u, a22)
        NET_EACH(i, 2u) c[2u * i + 1u][0] = pair(s[i]);
#undef NET_ADD
    } else {
        NET_EACH(n, 2u) {
            Sum s[4];
            NET_EACH(i, 4u) s[i] = begin(n ? b1 : b0);
            NET_EACH(k, 2u * KP) {
                Operand m;
                simdgroup_load(m, w + (n * 2u * KP + k) * 64u, 8);
                NET_EACH(i, 4u) simdgroup_multiply_accumulate(s[i], operand(a[i][k]), m, s[i]);
            }
            NET_EACH(i, 4u) c[i][n] = pair(s[i]);
        }
    }
}

// One block of the network on 16x2 pixels. NF channels, the 3x3 takes the first 16 of them. UP: with the transposed 2x2 step at its end.
template <uint NF, bool UP> NET_INLINE void block(device uchar *scratch, device const half *w, thread const fsr411::PassParams &p, thread const Window &in, uint x0, uint y0, ushort2 lo) {
    constexpr bool SEVEN = WINMAC_NET_SEVEN, INNER = UP ? WINMAC_NET_SEVEN == 2 : SEVEN;
    constexpr uint KB = NF / 8u, CELL = SEVEN ? 28u * NF : 16u * NF, CELL2 = INNER ? 56u * NF : 32u * NF;      // weights to one pair of 8 channels
    constexpr uint WIDE = 4128u, NARROW = WIDE + CELL * KB + 4u * NF, NEXT = NARROW + CELL2 * KB / 2u + 2u * NF;
    const uint bx = x0 + 2u * lo.y;
    w += netStart;

    half2 a[4][KB];
    {
        float4 v[4];
        convolve(in, w, float4(numbers(w + 4096u, lo.x), numbers(w + 4096u, 8u + lo.x)), v);
        NET_EACH(m, 4u) { a[m][0] = whole(v[m].xy, -128.h); a[m][1] = whole(v[m].zw, -128.h); }
    }
    NET_EACH(k, KB) if (k >= 2u) NET_EACH(m, 4u)
        a[m][k] = half2(*(device const char2 *)(scratch + fsr411::tensor_address(p.input, bx + (m & 1u), y0 + (m >> 1u), k * 8u + lo.x)));

    half2 wide[4][2u * KB];
    NET_EACH(n, KB) {
        float2 c[4][2];
        product<KB / 2u, SEVEN>(a, w + WIDE + n * CELL, numbers(w + WIDE + CELL * KB, n * 16u + lo.x), numbers(w + WIDE + CELL * KB, n * 16u + 8u + lo.x), c);
        NET_EACH(m, 4u) NET_EACH(j, 2u) wide[m][2u * n + j] = whole(c[m][j], 0.h);
    }
    half2 out[4][KB];
    NET_EACH(n, KB / 2u) {
        float2 c[4][2];
        product<KB, INNER>(wide, w + NARROW + n * CELL2, numbers(w + NARROW + CELL2 * KB / 2u, n * 16u + lo.x), numbers(w + NARROW + CELL2 * KB / 2u, n * 16u + 8u + lo.x), c);
        NET_EACH(j, 2u) {
            const uint k = 2u * n + j;
            const fsr411::Epilogue q = k < KB / 2u ? p.q[2] : p.q[3];
            NET_EACH(m, 4u) {
                const uint x = bx + (m & 1u), y = y0 + (m >> 1u);
                const half2 before = k < 2u ? in.at((m >> 1u) + 1u, (m & 1u) + 1u, k)
                    : half2(*(device const char2 *)(scratch + fsr411::tensor_address(p.input, x, y, k * 8u + lo.x)));
                const half2 v = whole(fma(float2(before), power(q.residualShift, q.rightShift), c[m][j]), -128.h);
                out[m][k] = v;
                if (!UP && x < p.output.width && y < p.output.height) *(device ushort *)(scratch + fsr411::tensor_address(p.output, x, y, k * 8u + lo.x)) = packed(v);
            }
        }
    }
    if (UP) NET_EACH(n, KB) {
        constexpr uint OUT = NF / 2u;
        float2 c[4][2];
        product<KB / 2u, SEVEN>(out, w + NEXT + n * CELL, numbers(w + NEXT + CELL * KB, n * 16u + lo.x), numbers(w + NEXT + CELL * KB, n * 16u + 8u + lo.x), c);
        NET_EACH(j, 2u) {
            const uint column = n * 16u + j * 8u + lo.x, tap = column / OUT, ch = column % OUT;
            const fsr411::Epilogue q = ch < OUT / 2u ? p.q[4] : p.q[5];
            NET_EACH(m, 4u) {
                const uint x = (bx + (m & 1u)) * 2u + (tap & 1u), y = (y0 + (m >> 1u)) * 2u + (tap >> 1u);
                if (x >= p.output.width || y >= p.output.height) continue;
                float2 before(0);
                if (x < p.skip.width && y < p.skip.height) before = float2(*(device const char2 *)(scratch + fsr411::tensor_address(p.skip, x, y, ch)));
                *(device ushort *)(scratch + fsr411::tensor_address(p.output, x, y, ch)) = packed(whole(fma(before, power(q.residualShift, q.rightShift), c[m][j]), -128.h));
            }
        }
    }
    if (!UP && netDown) {
        // Width and height are even, so a 2x2 tile is inside or outside as a whole. All lanes take part in the products, only the writing asks.
        w += NEXT;
        Sum s[2u * KB];
        NET_EACH(n, 2u * KB) s[n] = begin(numbers(w + 8u * NF * NF, n * 8u + lo.x));
        NET_EACH(m, 4u) NET_EACH(k, KB) NET_EACH(n, 2u * KB) {
            Operand t;
            simdgroup_load(t, w + (m * NF + k * 8u) * 2u * NF + n * 8u, 2u * NF);
            simdgroup_multiply_accumulate(s[n], operand(out[m][k]), t, s[n]);
        }
        if (bx < p.output.width && y0 < p.output.height) NET_EACH(n, 2u * KB)
            *(device ushort *)(scratch + netDownOut.x + (y0 / 2u) * netDownOut.z + (bx / 2u) * netDownOut.y + (n / 2u) * netDownOut.w + (n & 1u) * 8u + lo.x) =
                packed(whole(pair(s[n]), -128.h));
    }
}

#if WINMAC_NET_DIRECT       // 16x2 pixels, 32 threads
#define NET_KERNEL(NAME, NF, UP) kernel void NAME(device uchar *scratch [[buffer(0)]], constant fsr411::PassParams &raw [[buffer(2)]], \
        device const half *w [[buffer(3)]], uint2 group [[threadgroup_position_in_grid]], ushort lane [[thread_index_in_simdgroup]]) { \
    FSR411_LOCAL_PARAMS; \
    const ushort2 lo = own_place(lane); \
    const uint x = group.x * 16u, y = group.y * 2u; \
    const int left = int(x + 2u * lo.y) - 1, top = int(y) - 1; \
    const int4 xs = left + int4(0, 1, 2, 3), ys = top + int4(0, 1, 2, 3); \
    const Window in = {scratch + p.input.offset + top * int(p.input.strideY) + left * 16 + int(lo.x), p.input.strideY, \
        xs >= 0 && xs < int(p.input.width), ys >= 0 && ys < int(p.input.height)}; \
    block<NF, UP>(scratch, w, p, in, x, y, lo); \
}
#else                       // 32x4 pixels, 128 threads
#define NET_KERNEL(NAME, NF, UP) kernel void NAME(device uchar *scratch [[buffer(0)]], constant fsr411::PassParams &raw [[buffer(2)]], \
        device const half *w [[buffer(3)]], uint2 group [[threadgroup_position_in_grid]], uint thread_ [[thread_index_in_threadgroup]], \
        ushort sg [[simdgroup_index_in_threadgroup]], ushort lane [[thread_index_in_simdgroup]]) { \
    FSR411_LOCAL_PARAMS; \
    threadgroup half4 tile[kWide * kHigh * 4]; \
    for (uint i = thread_; i < kWide * kHigh; i += 128u) { \
        const int2 at = int2(group * uint2(32u, 4u)) + int2(i % kWide, i / kWide) - 1; \
        uint4 v(0); \
        if (all(at >= 0) && at.x < int(p.input.width) && at.y < int(p.input.height)) \
            v = *(device const uint4 *)(scratch + fsr411::tensor_address(p.input, uint(at.x), uint(at.y), 0u)); \
        NET_EACH(k, 4u) tile[i * 4u + k] = half4(as_type<char4>(v[k])); \
    } \
    threadgroup_barrier(mem_flags::mem_threadgroup); \
    const ushort2 lo = own_place(lane); \
    const uint sx = (sg & 1u) * 16u, sy = (sg >> 1u) * 2u, x = group.x * 32u + sx, y = group.y * 4u + sy; \
    if (y >= p.input.height) return; \
    const Window in = {(threadgroup const half *)tile + (sy * kWide + sx + 2u * lo.y) * 16u + lo.x}; \
    block<NF, UP>(scratch, w, p, in, x, y, lo); \
}
#endif
NET_KERNEL(winmac_net16, 16, false)
NET_KERNEL(winmac_net32, 32, false)
NET_KERNEL(winmac_net32_up, 32, true)
'''
