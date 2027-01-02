// `WINMAC_CLOUD_MOTION` (crates/winmac-gpu/src/cloud_motion.rs): clouds near the camera tell the upscaler where they were.
//
// An upscaler gathers a picture over time, and finds each point of it in the last one by the title's motion picture. For the sky that
// holds nothing but the turn of the camera: whatever has no wall behind it counts as endlessly far away. A cloud the camera flies past
// moves more than that. It is looked for in the wrong place, what has been gathered is thrown away, and the noise of the cloud stays.
// A title that marches rays through its clouds knows better: for its own use it keeps, in a picture smaller than the one it shows, where each
// point of the cloud was in the picture before. K_CLOUD_MOTION copies that out behind the program that uses it (later in the same picture its
// memory is something else's). K_TEMPORAL_UPSCALE lays it over the title's motion, in a picture of its own that only the upscaler and MetalFX
// frame generation get. The title's own is never written, and a point no cloud hides keeps its motion as it is. Without that program in a
// picture nothing changes.

// What decides, written once: these lines are part of the kernels below, and tools/macos/tests/cloud-motion.sh runs them on the processor.
// The names of fmax and fmin stand in brackets: where <tgmath.h> has been read they are macros, and would end up in the kernels as that.
#define CLOUD_MATH \
    /* How much of what lies behind is hidden, 0 to 1, from the light the cloud lets through. */ \
    static float cloud_hides(float r, float g, float b) \
    { \
        const float through = (fmax)(r, (fmax)(g, b)); \
        return through >= 0.0f && through < 1.0f ? 1.0f - through : 0.0f; \
    } \
    /* How far a point is, from its depth where 1 is near and 0 endlessly far; 0: only sky is there. */ \
    static float cloud_wall(float depth, float near_z) { return depth > 0.0f ? near_z / depth : 0.0f; } \
    /* The cloud's part in the motion of a point. Sky has nothing in it to smear: from half hidden on, all of it from nine tenths. */ \
    /* A wall that still shows through keeps its own motion until next to nothing of it is left, and one the cloud touches always. */ \
    static float cloud_part(float hides, float cloud, float wall) \
    { \
        const float from = wall > 0.0f ? 0.90f : 0.50f, all = wall > 0.0f ? 0.98f : 0.90f; \
        if (!(cloud > 0.0f) || (wall > 0.0f && !(wall > 1.25f * cloud))) return 0.0f; \
        const float x = (fmin)((fmax)((hides - from) / (all - from), 0.0f), 1.0f); \
        return x * x * (3.0f - 2.0f * x); \
    }

#define CLOUD_TEXT2(...) #__VA_ARGS__
#define CLOUD_TEXT(...) CLOUD_TEXT2(__VA_ARGS__)
struct cloud_args { uint32_t w, h, kept_w, kept_h; float scale_x, scale_y, near_z, pad; };

static const char *CLOUD_SOURCE =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    CLOUD_TEXT(CLOUD_MATH) "\n"
    "struct Args { uint2 size; uint2 kept; float2 scale; float near_z; float pad; };\n"
    // The cloud's own picture is as noisy as the cloud: the middle of nine points, each as much as it hides.
    "kernel void cloud_keep(texture2d<float, access::read> motion [[texture(0)]], texture2d<float, access::read> light [[texture(1)]],\n"
    "                       texture2d<float, access::write> kept [[texture(2)]], uint2 p [[thread_position_in_grid]])\n"
    "{\n"
    "    const int2 size = int2(kept.get_width(), kept.get_height());\n"
    "    if (any(int2(p) >= size)) return;\n"
    "    float4 sum = 0.0f;\n"
    "    float points = 0.0f;\n"
    "    for (int i = 0; i < 9; i++) {\n"
    "        const int2 q = int2(p) + int2(i % 3, i / 3) - 1;\n"
    "        if (any(q < 0) || any(q >= size)) continue;\n"
    "        points += 1.0f;\n"
    "        const float4 m = motion.read(uint2(q));\n"
    "        const float3 t = light.read(uint2(q)).rgb;\n"
    "        const float hides = cloud_hides(t.r, t.g, t.b);\n"
    "        if (hides > 0.0f && m.z > 0.0f && all(isfinite(m.xyz))) sum += float4(m.xyz, 1.0f) * hides;\n"
    "    }\n"
    "    kept.write(sum.w > 0.0f ? float4(sum.xyz / sum.w, sum.w / points) : float4(0.0f), p);\n"
    "}\n"
    // The clouds at a point of the larger picture: between the four next to it, each as much as it hides, so that none without a cloud slows them down.
    "static float4 around(texture2d<float, access::read> kept, uint2 p, constant Args &a)\n"
    "{\n"
    "    const float2 at = (float2(p) + 0.5f) * float2(a.kept) / float2(a.size) - 0.5f, low = floor(at), part = at - low;\n"
    "    float4 sum = 0.0f;\n"
    "    for (int i = 0; i < 4; i++) {\n"
    "        const int2 to = int2(i % 2, i / 2);\n"
    "        const float4 c = kept.read(uint2(clamp(int2(low) + to, int2(0), int2(a.kept) - 1)));\n"
    "        sum += float4(c.xyz, 1.0f) * c.w * (to.x ? part.x : 1.0f - part.x) * (to.y ? part.y : 1.0f - part.y);\n"
    "    }\n"
    "    return sum.w > 0.0f ? float4(sum.xyz / sum.w, sum.w) : float4(0.0f);\n"
    "}\n"
    "static float4 laid(float4 own, float depth, float4 cloud, constant Args &a)\n"
    "{\n"
    "    const float part = cloud_part(cloud.w, cloud.z, cloud_wall(depth, a.near_z));\n"
    "    return part > 0.0f ? float4(mix(own.xy, cloud.xy * a.scale, part), own.zw) : own;\n"
    "}\n"
    "typedef depth2d<float, access::read> Deep;\n"
    "typedef texture2d<float, access::read> Deep32;\n"
    "#define LAY(NAME, DEEP, VALUE) \\\n"
    "kernel void NAME(texture2d<float, access::read> own [[texture(0)]], DEEP deep [[texture(1)]], \\\n"
    "                 texture2d<float, access::read> kept [[texture(2)]], texture2d<float, access::write> to [[texture(3)]], \\\n"
    "                 constant Args &a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) \\\n"
    "{ \\\n"
    "    if (any(p >= a.size)) return; \\\n"
    "    to.write(laid(own.read(p), VALUE, around(kept, p, a), a), p); \\\n"
    "}\n"
    "LAY(cloud_lay, Deep, deep.read(p))\n"
    "LAY(cloud_lay_r32f, Deep32, deep.read(p).r)\n";

// Whether clouds of kw by kh points belong to a picture of w by h: of the same shape, as far as a title that rounds its sizes up to whole tiles of
// eight leaves it, not larger, and not a small view of something else. How much smaller they are is the title's choice.
static int cloud_shape(uint64_t kw, uint64_t kh, uint64_t w, uint64_t h)
{
    return kw && kh && kw <= w && kh <= h && 16 * kw >= w && 16 * kh >= h && kw * h < kh * w + 8 * h && kh * w < kw * h + 8 * w;
}

// In how many pictures it did anything, for the log. Counts one that has been scaled up, `with`: the clouds' own motion is in it. 1: `line` is to be
// said, every three minutes. While it is none at all that is said once, and then not again until there have been some.
#define CLOUD_TELL 180000000000ull
struct cloud_count { uint64_t since, pictures, with; int none_said; };
static int cloud_told(struct cloud_count *c, uint64_t now, int with, char *line, size_t room)
{
    if (!c->since) c->since = now;
    c->pictures++;
    c->with += with != 0;
    if (now - c->since < CLOUD_TELL) return 0;
    const int say = c->with || !c->none_said;
    if (say) snprintf(line, room, "WINMAC_CLOUD_MOTION: the clouds' own motion went to the upscaler in %llu of the last %llu pictures%s", (unsigned long long)c->with,
                      (unsigned long long)c->pictures, c->with ? "" : ": it gets the title's motion as it is, and this is not said again until that changes");
    *c = (struct cloud_count){ .since = now, .none_said = !c->with };
    return say;
}

#ifdef __OBJC__
// Below: on the thread that encodes, in the order the title's work goes to the GPU.
static id<MTLTexture> cloud_kept, cloud_laid;
static u64 cloud_kept_is[4], cloud_laid_is[4];   // width, height, format, usage of the two (mfx_ensure_private_tex)
static u64 cloud_lies;                          // when cloud_kept got the clouds of the picture in work; 0: they have been used
enum { CLOUD_AGE = 100000000 };                 // nanoseconds: what is older is from a picture nobody scaled up

// Compiled beside the title: 0 until then, and when they were refused (said).
enum { CLOUD_KEEP, CLOUD_LAY, CLOUD_LAY_R32F, CLOUD_KERNELS };
static id<MTLComputePipelineState> cloud_pso[CLOUD_KERNELS];
static int cloud_ready(void)
{
    static _Atomic int made;                    // 1: on the way, 2: there
    if (!device) return 0;
    int none = 0;
    if (!atomic_compare_exchange_strong(&made, &none, 1)) return none == 2;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *e = nil;
        MTLCompileOptions *o = [MTLCompileOptions new];
        // The kernels ask whether a number is one: not with fast maths, which takes that for granted.
        if (@available(macOS 15.0, *)) o.mathMode = MTLMathModeSafe;
        id<MTLLibrary> lib = [device newLibraryWithSource:@(CLOUD_SOURCE) options:o error:&e];
        NSString *names[CLOUD_KERNELS] = { @"cloud_keep", @"cloud_lay", @"cloud_lay_r32f" };
        for (int i = 0; i < CLOUD_KERNELS; i++) {
            id<MTLFunction> f = [lib newFunctionWithName:names[i]];
            cloud_pso[i] = f ? [device newComputePipelineStateWithFunction:f error:&e] : nil;
            if (!cloud_pso[i]) {
                fprintf(stderr, "winmac_metal: WINMAC_CLOUD_MOTION: no kernel (%s), the upscaler gets the title's motion\n", e.localizedDescription.UTF8String ?: "?");
                return;
            }
        }
        atomic_store_explicit(&made, 2, memory_order_release);
    });
    return 0;
}

static id<MTLTexture> cloud_texture(__strong id<MTLTexture> *slot, u64 is[4], NSUInteger w, NSUInteger h, MTLPixelFormat format, MTLTextureUsage usage, NSMutableArray *retain)
{
    return mfx_ensure_private_tex(slot, &is[0], &is[1], &is[2], &is[3], w, h, format, usage, retain);
}

// WINMAC_CLOUD_MOTION_BEAT=SECONDS, for one flight that shows both: so long with it, then so long without, in turn. The log says when.
static int cloud_now(void)
{
    static long beat = -1;
    static u64 from;
    static int was = -1;
    if (beat < 0) {
        const char *e = getenv("WINMAC_CLOUD_MOTION_BEAT");
        beat = e && atol(e) > 0 ? atol(e) : 0;
        from = now_ns();
    }
    const int on = !beat || (now_ns() - from) / 1000000000ull / (u64)beat % 2 == 0;
    if (on != was) fprintf(stderr, "winmac_metal: WINMAC_CLOUD_MOTION: from here on the upscaler gets %s\n", on ? "the clouds' own motion" : "the title's motion as it is");
    was = on;
    return on;
}

// A picture has been scaled up, with the clouds' own motion or without.
static void cloud_picture(int with)
{
    static int asked = -1;
    static struct cloud_count count;
    char line[256];
    if (asked < 0) {
        const char *e = getenv("WINMAC_CLOUD_MOTION");
        asked = e && *e && strcmp(e, "0") != 0;
    }
    if (asked && cloud_told(&count, now_ns(), with, line, sizeof line)) fprintf(stderr, "winmac_metal: %s\n", line);
}

// What the second kernel is told; 0 when the two pictures do not belong together, which is said once.
static int cloud_fit(struct cloud_args *a, id<MTLTexture> depth, id<MTLTexture> motion, uint32_t w, uint32_t h, float scale_x, float scale_y, float near_z, int reversed,
                     int at_output_size)
{
    const int fits = !at_output_size && cloud_shape(cloud_kept.width, cloud_kept.height, w, h) && depth.width >= w && depth.height >= h && motion.width >= w && motion.height >= h
                     && reversed && near_z > 0.0f;
    static int said;
    if (!fits && !said++)
        fprintf(stderr, "winmac_metal: WINMAC_CLOUD_MOTION: left alone, clouds %lux%lu do not fit %ux%u (depth %lux%lu, near %g, reversed %d)\n", (unsigned long)cloud_kept.width,
                (unsigned long)cloud_kept.height, w, h, (unsigned long)depth.width, (unsigned long)depth.height, (double)near_z, reversed);
    // The clouds' motion is in parts of the picture, the title's in points once its own factor is on it.
    *a = (struct cloud_args){ w, h, (uint32_t)cloud_kept.width, (uint32_t)cloud_kept.height, (float)w / (isfinite(scale_x) && scale_x != 0.0f ? scale_x : 1.0f),
                              (float)h / (isfinite(scale_y) && scale_y != 0.0f ? scale_y : 1.0f), near_z, 0.0f };
    return fits;
}

// The two halves without their encoder, so that the Metal 4 and the Metal 3 path do the same.
//
// K_CLOUD_MOTION: the texture the clouds are kept in, nil: nothing to do (said nowhere: the title may have none yet).
static id<MTLTexture> cloud_keep_in(id<MTLTexture> motion, id<MTLTexture> light, NSMutableArray *retain)
{
    if (!motion || !light || motion.width != light.width || motion.height != light.height || !cloud_ready()) return nil;
    return cloud_texture(&cloud_kept, cloud_kept_is, motion.width, motion.height, MTLPixelFormatRGBA16Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, retain);
}

// K_TEMPORAL_UPSCALE: the texture this picture's motion goes to with the clouds in it, and what the kernel is told; nil: the title's own is used.
static id<MTLTexture> cloud_lay_in(struct cloud_args *a, id<MTLTexture> depth, id<MTLTexture> motion, uint32_t w, uint32_t h, float scale_x, float scale_y, float near_z, u64 flags,
                                   NSMutableArray *retain)
{
    const int asked = cloud_lies && now_ns() - cloud_lies < CLOUD_AGE;
    cloud_lies = 0;
    if (!asked || !depth || !motion || !(depth.usage & MTLTextureUsageShaderRead) || !(motion.usage & MTLTextureUsageShaderRead)) return nil;
    if (depth.pixelFormat != MTLPixelFormatR32Float && !mfx_is_depth_format(depth.pixelFormat)) return nil;
    if (!cloud_fit(a, depth, motion, w, h, scale_x, scale_y, near_z, (flags & 0x8ull) != 0, (flags & 0x2ull) != 0) || !cloud_now()) return nil;
    // Whatever the title's may be used for this one may be too: MetalFX looks at that.
    return cloud_texture(&cloud_laid, cloud_laid_is, motion.width, motion.height, motion.pixelFormat, motion.usage | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, retain);
}
static id<MTLComputePipelineState> cloud_lay_pso(id<MTLTexture> depth) { return cloud_pso[depth.pixelFormat == MTLPixelFormatR32Float ? CLOUD_LAY_R32F : CLOUD_LAY]; }
#endif
