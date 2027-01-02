// `WINMAC_METALFX_UNDITHER=<0..1>` (off unless set, Metal 4 path): two steps before MetalFX's temporal scaler. The title fades things
// in and out by leaving pixels out in a fixed pattern of 3x3 rendered pixels and counts on its own temporal filter to blend them.
// MetalFX keeps the holes, most of all in a drive, where the picture never stands. The first step looks at every fourth pixel
// for a spot whose brightness repeats every third pixel, across and down, but not every pixel or every second one. The second
// gives the pixels there the mean of their 3x3, the pattern's true coverage. Next to such spots it does so only where the depth
// is in pieces too and the pixels repeat to one side: a sign before a fading tree stays readable.
// Railings, checks and outlines do not repeat so and pass bit for bit; single-pixel noise does by chance in places and loses a little.
//
// With `WINMAC_METALFX_FAST=<0..1>` the same steps soften leaves in motion: a far tree's leaves are smaller than a rendered pixel, so
// each frame is loose dots of leaf and sky, which the scaler can only average where the picture stands. Where the depth breaks between
// very many neighbours (an outline or an upright wire has far fewer) and the spot moves by more than 5 output pixels a frame, fully from
// 18, a pixel gets a weighted mean of its 3x3. What stands or moves slowly passes bit for bit, unless it touches what is fast.
static const char *MFX_UNDITHER_SOURCE =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "static inline float lum(half3 c) { float l = dot(float3(c), float3(0.25f, 0.6f, 0.15f)); return isfinite(l) ? max(l, 0.0f) : 0.0f; }\n"
    "struct Undither { float2 in; float amount; float fast; float2 mv; };\n"
    "kernel void undither_find(texture2d<half> src [[texture(0)]], texture2d<half, access::write> mark [[texture(1)]], depth2d<float> dep [[texture(2)]], texture2d<float> mot [[texture(3)]], constant Undither &a [[buffer(0)]], uint2 t [[thread_position_in_grid]]) {\n"
    "    if (t.x >= mark.get_width() || t.y >= mark.get_height()) return;\n"
    "    const int2 top = int2(a.in) - 1, g = int2(t) * 4 + 2;\n"
    "    float loose = 0.0f;\n"
    "    if (a.fast > 0.0f) {\n"
    "        float speed = 0.0f;\n"
    "        for (int i = 0; i < 4; i++) { float s = length(mot.read(uint2(clamp(g + int2(i & 1 ? 1 : -2, i & 2 ? 1 : -2), int2(0), top))).xy * a.mv); if (isfinite(s)) speed = max(speed, s); }\n"
    "        if (speed > 5.0f) {\n"
    "            float z[7][7]; int breaks = 0;\n"
    "            for (int y = 0; y < 7; y++) for (int x = 0; x < 7; x++) z[y][x] = dep.read(uint2(clamp(g + int2(x, y) - 3, int2(0), top)));\n"
    "            for (int y = 0; y < 7; y++) for (int x = 0; x < 6; x++) { breaks += int(max(z[y][x], z[y][x + 1]) > 1.03f * min(z[y][x], z[y][x + 1])) + int(max(z[x][y], z[x + 1][y]) > 1.03f * min(z[x][y], z[x + 1][y])); }\n"
    "            loose = a.fast * smoothstep(0.17f, 0.34f, float(breaks) / 84.0f);\n"
    "        }\n"
    "    }\n"
    "    if (a.amount <= 0.0f) { mark.write(half4(0.0h, half(loose), 0.0h, 0.0h), t); return; }\n"
    "    float v[9][3], u[9][3], sum = 0.0f, lo = 1e9f, hi = 0.0f;\n"
    "    for (int i = -4; i <= 4; i++) for (int j = -1; j <= 1; j++) {\n"
    "        float p = lum(src.read(uint2(clamp(g + int2(i, j), int2(0), top))).rgb), q = lum(src.read(uint2(clamp(g + int2(j, i), int2(0), top))).rgb);\n"
    "        v[i + 4][j + 1] = p; u[i + 4][j + 1] = q; sum += p + q; lo = min(lo, min(p, q)); hi = max(hi, max(p, q)); }\n"
    "    if (!(hi - lo > 0.06f * (hi + lo))) { mark.write(half4(0.0h, half(loose), 0.0h, 0.0h), t); return; }\n"
    "    const float m = sum / 54.0f + 1e-6f;\n"
    "    for (int i = 0; i < 9; i++) for (int j = 0; j < 3; j++) { v[i][j] = v[i][j] / (v[i][j] + m); u[i][j] = u[i][j] / (u[i][j] + m); }\n"
    "    float3 X = 0.0f, Y = 0.0f;\n"
    "    for (int j = 0; j < 3; j++) for (int i = 0; i < 8; i++) for (int k = 1; k <= 3 && i + k < 9; k++) {\n"
    "        float dx = v[i][j] - v[i + k][j], dy = u[i][j] - u[i + k][j]; X[k - 1] += dx * dx; Y[k - 1] += dy * dy; }\n"
    "    X /= float3(24.0f, 21.0f, 18.0f); Y /= float3(24.0f, 21.0f, 18.0f);\n"
    "    float rx = X.z / (min(X.x, X.y) + 1e-5f), ry = Y.z / (min(Y.x, Y.y) + 1e-5f);\n"
    "    float w = (1.0f - smoothstep(0.45f, 0.8f, rx)) * (1.0f - smoothstep(0.45f, 0.8f, ry)) * smoothstep(2e-4f, 1e-3f, min(min(X.x, X.y), min(Y.x, Y.y)));\n"
    "    mark.write(half4(half(w), half(loose), 0.0h, 0.0h), t); }\n"
    "kernel void undither(texture2d<half> src [[texture(0)]], texture2d<half, access::write> dst [[texture(1)]], texture2d<half> mark [[texture(2)]], depth2d<float> dep [[texture(3)]], texture2d<float> mot [[texture(4)]], constant Undither &a [[buffer(0)]], uint2 g [[thread_position_in_grid]]) {\n"
    "    const int2 top = int2(a.in) - 1, at = int2(g);\n"
    "    if (any(at > top)) return;\n"
    "    half4 c = src.read(g);\n"
    "    constexpr sampler ls(coord::pixel, filter::nearest, address::clamp_to_edge), ln(coord::pixel, filter::linear, address::clamp_to_edge);\n"
    "    const float2 t = (float2(g) + 0.5f) / 4.0f;\n"
    "    half4 q = mark.gather(ls, t - float2(0.5f)), r = mark.gather(ls, t + float2(1.0f, -0.5f)), s = mark.gather(ls, t + float2(-0.5f, 1.0f)), o = mark.gather(ls, t + float2(1.0f));\n"
    "    half4 n = max(max(q, r), max(s, o)); half near = max(max(n.x, n.y), max(n.z, n.w));\n"
    "    half speck = mark.sample(ln, t).g;\n"
    // the marks reach a few pixels past what moves: only a pixel that moves, or that touches one that does, is softened. The sky between
    // a passing tree's leaves stands still and is half of the dots, so the pixel's own motion alone would keep them.
    "    if (speck > 0.01h) {\n"
    "        float speed = 0.0f;\n"
    "        for (int i = 0; i < 9; i++) { float s = length(mot.read(uint2(clamp(at + int2(i % 3 - 1, i / 3 - 1), int2(0), top))).xy * a.mv); if (isfinite(s)) speed = max(speed, s); }\n"
    "        speck *= half(smoothstep(5.0f, 18.0f, speed));\n"
    "    }\n"
    "    if (speck > 0.01h) {\n"
    // weighted as the scaler's own mean over time comes out, so that a tree does not change its brightness as it starts to move: 45 %
    // leaves of 0.1 before a sky of 0.8 settle at 0.82 of the plain mean there and give 0.82 here
    "        float3 sum = 0.0f; float all = 0.0f, m = 1e-6f; half3 p[9]; float k[9];\n"
    "        for (int i = 0; i < 9; i++) { p[i] = src.read(uint2(clamp(at + int2(i % 3 - 1, i / 3 - 1), int2(0), top))).rgb; k[i] = lum(p[i]); m += k[i] / 9.0f; }\n"
    "        for (int i = 0; i < 9; i++) { float w = (i == 4 ? 4.0f : i & 1 ? 2.0f : 1.0f) / (2.0f * m + k[i]); sum += w * float3(p[i]); all += w; }\n"
    "        sum /= all; if (isfinite(sum.x + sum.y + sum.z)) c.rgb = mix(c.rgb, half3(sum), speck);\n"
    "    }\n"
    "    if (near <= 0.01h) { dst.write(c, g); return; }\n"
    "    half3 mean = 0.0h; float l[3][3], lx[2][3], ly[2][3];\n"
    "    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) { half3 p = src.read(uint2(clamp(at + int2(x, y), int2(0), top))).rgb; mean += p; l[y + 1][x + 1] = lum(p); }\n"
    "    for (int e = 0; e < 2; e++) for (int j = -1; j <= 1; j++) {\n"
    "        lx[e][j + 1] = lum(src.read(uint2(clamp(at + int2(e ? 3 : -3, j), int2(0), top))).rgb); ly[e][j + 1] = lum(src.read(uint2(clamp(at + int2(j, e ? 3 : -3), int2(0), top))).rgb); }\n"
    // at the pattern's border one side is enough: the three pixels three to the left or to the right, above or below, are like the three here
    "    float4 d = 0.0f; float lo = 1e9f, hi = 0.0f;\n"
    "    for (int j = 0; j < 3; j++) { d += abs(float4(l[j][1] - lx[0][j], l[j][1] - lx[1][j], l[1][j] - ly[0][j], l[1][j] - ly[1][j])); for (int i = 0; i < 3; i++) { lo = min(lo, l[j][i]); hi = max(hi, l[j][i]); } }\n"
    "    float like = max(min(d.x, d.y), min(d.z, d.w)) / (3.0f * (hi - lo) + 1e-6f);\n"
    "    float dl = 1e9f, dh = 0.0f;\n"
    "    for (int y = -1; y <= 1; y++) for (int x = -1; x <= 1; x++) { float z = dep.read(uint2(clamp(at + int2(x, y), int2(0), top))); dl = min(dl, z); dh = max(dh, z); }\n"
    "    half w = half(a.amount * (1.0f - smoothstep(0.35f, 0.7f, like)) * smoothstep(1.004f, 1.02f, dh / max(dl, 1e-9f))) * near;\n"
    "    w = max(w, half(a.amount) * mark.read(uint2(g / 4)).r * half(1.0f - smoothstep(0.5f, 0.9f, like)));\n"
    "    mean /= 9.0h;\n"
    "    dst.write(all(isfinite(mean)) ? half4(mix(c.rgb, mean, w), c.a) : c, g); }\n";

static float mfx_undither_amount(void)
{
    static float amount;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *e = getenv("WINMAC_METALFX_UNDITHER");
        float v = e && e[0] ? strtof(e, NULL) : 0.0f;
        amount = v > 0.0f ? (v < 1.0f ? v : 1.0f) : 0.0f;
        if (amount > 0.0f) fprintf(stderr, "winmac_metal: WINMAC_METALFX_UNDITHER=%.2f: the dots of what fades are blended before the upscale\n", amount);
    });
    return amount;
}

// 0: the search; 1: the blend. nil when it cannot be made: the picture then goes on as it is.
static id<MTLComputePipelineState> mfx_undither_pipeline(int i)
{
    static id<MTLComputePipelineState> pso[2];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSError *e = nil;
        id<MTLLibrary> lib = [device newLibraryWithSource:@(MFX_UNDITHER_SOURCE) options:nil error:&e];
        for (int k = 0; k < 2; k++) {
            id<MTLFunction> f = [lib newFunctionWithName:k ? @"undither" : @"undither_find"];
            if (f) pso[k] = [device newComputePipelineStateWithFunction:f error:&e];
            if (!pso[k]) fprintf(stderr, "winmac_metal: WINMAC_METALFX_UNDITHER: %s\n", e.localizedDescription.UTF8String ?: "?");
        }
    });
    return pso[0] && pso[1] ? pso[i] : nil;
}
