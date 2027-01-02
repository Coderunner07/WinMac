#!/bin/sh
# The second queue for ray tracing structures (tools/metal/bridge/ray-queue.h), the gate in front of the queues (queue-gate.h) and
# what ray programs start behind (ray-start.h), with the whole bridge and a small scene of its own:
# 1. every hit of 120 frames is the one of a run that builds on the main queue, with each switch that changes when builds run;
# 2. with the main queue given up in the middle the hits stay the same or end;
# 3. a block that never ends or ends with an error is played (nothing is really lost): from there on rays hit nothing, and never
#    something that was not built.
# Needs macOS 26 on an Apple silicon Mac; some ten seconds of light GPU work. WINMAC_TEST_FRAMES sets the frames.
set -eu
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/ray-queue-test.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
FRAMES=${WINMAC_TEST_FRAMES:-120}

sed -n '/^cat > "\$out\/winmac-family.h" <<.HEADER.$/,/^HEADER$/p' "$ROOT/tools/macos/metal-bridge.sh" | sed '1d;$d' > "$TMP/winmac-family.h"
{
    sed -n '/^#import <AppKit\/AppKit.h>/,/^OBJC$/p' "$ROOT/tools/macos/metal-bridge.sh" | sed '$d'
    cat <<'OBJC'
// Behind the whole bridge in one file: a small scene drawn by the bridge's own command stream. Each frame moves the
// corners of its meshes, copies them, updates or builds their structures and the top levels over them, then writes garbage over the
// title's corners, does work that needs no structure, and traces rays. Every hit goes to a file, which the script compares with a
// run without the second queue.
//
// arguments: result file, frames. The frames in flight share what they build into, as the title's do.
// Or: "compare", result file, file of the run without the second queue, "same", "lost" or "either". With "lost" every picture is
// the same up to some frame, and from there on no ray hits anything. "either": one of the two.
// SCENE_GIVE_UP=<frame>: there the main queue is said to be revoked, so mtl4-lifeline.h gives it up.
#if !WINMAC_HAVE_MTL4
int main(void) { return 77; }
#else
#define CHECK(x) do { if (!(x)) { printf("ray-queue-scene: line %d: %s\n", __LINE__, #x); fflush(NULL); _exit(1); } } while (0)
extern const void *__wine_unix_call_funcs[];
static NTSTATUS call(int n, void *a) { return ((NTSTATUS (*)(void *))__wine_unix_call_funcs[n])(a); }

enum { MESHES = 24, SIDE = 20, TRIANGLES = SIDE * SIDE * 2, CORNERS = (SIDE + 1) * (SIDE + 1), RING = 4, RAYS = 96 * 96, TOPS = 3, INSTANCES = 64 };
enum { HIT_WORDS = 4, ANSWERS = 8 };

static const char *const PROGRAMS =
    "#include <metal_stdlib>\n#include <metal_raytracing>\nusing namespace metal;\nusing namespace raytracing;\n"
    "struct Skin { device packed_float3 *out; uint side, mesh, frame, garbage; };\n"
    "kernel void skin(constant Skin &a [[buffer(2)]], uint i [[thread_position_in_grid]]) {\n"
    "  if (i >= (a.side + 1) * (a.side + 1)) return;\n"
    "  if (a.garbage) { a.out[i] = packed_float3(as_type<float>(0x7fc00000u + i), -1e9f * i, 3.0f); return; }\n"
    "  float x = float(i % (a.side + 1)) / a.side, y = float(i / (a.side + 1)) / a.side;\n"
    "  float t = 0.13f * a.frame + a.mesh;\n"
    "  a.out[i] = packed_float3(x - 0.5f, y - 0.5f, 0.2f * sin(6.0f * x + t) * cos(5.0f * y - 0.7f * t));\n"
    "}\n"
    "struct Busy { device uint *out; uint rounds, words; };\n"
    "kernel void busy(constant Busy &a [[buffer(2)]], uint i [[thread_position_in_grid]]) {\n"
    "  if (i >= a.words) return; uint x = i + 1; for (uint k = 0; k < a.rounds; k++) x = (x * 1664525u + 1013904223u) ^ (x >> 7); a.out[i] = x; }\n"
    "struct Sum { const device uint *from; device uint *out; uint n; };\n"
    "kernel void answers(constant Sum &a [[buffer(2)]], uint i [[thread_position_in_grid]]) { if (i < a.n) a.out[i] = a.from[2 * i]; }\n"
    "struct Trace { instance_acceleration_structure scene; device uint4 *out; const device uint *list; uint rays, frame, side, pad; };\n"
    "kernel void trace(constant Trace &a [[buffer(2)]], uint i [[thread_position_in_grid]]) {\n"
    "  if (i >= a.rays) return;\n"
    "  uint x = i % a.side, y = i / a.side;\n"
    "  ray r; r.origin = float3((x + 0.37f) / a.side * 8.0f - 4.0f, (y + 0.61f) / a.side * 8.0f - 4.0f, 10.0f);\n"
    "  r.direction = normalize(float3(0.11f * sin(0.31f * i), 0.13f * cos(0.17f * i), -1.0f)); r.min_distance = 0.0f; r.max_distance = 100.0f;\n"
    "  intersection_params p; p.assume_geometry_type(geometry_type::triangle); p.force_opacity(forced_opacity::opaque);\n"
    "  intersection_query<instancing, triangle_data> q; q.reset(r, a.scene, 0xff, p); q.next();\n"
    "  if (q.get_committed_intersection_type() == intersection_type::triangle) {\n"
    "    uint id = q.get_committed_instance_id();\n"
    "    a.out[i] = uint4(id + 1, q.get_committed_primitive_id(), as_type<uint>(q.get_committed_distance()), a.list[id]);\n"
    "  } else a.out[i] = uint4(0);\n"
    "}\n";

static u64 words[65536], words_n;
static void put(u64 kind, const u64 *o, u64 n)
{
    CHECK(words_n + n + 1 <= 65536);
    words[words_n++] = kind | (n + 1) << 16;
    memcpy(words + words_n, o, n * 8);
    words_n += n;
}
#define PUT(kind, ...) do { const u64 _o[] = { __VA_ARGS__ }; put(kind, _o, sizeof(_o) / 8); } while (0)

struct buffer { u64 handle, gpu, len; uint8_t *cpu; };
static struct buffer buffer(u64 len)
{
    struct new_buffer_args a = { .len = (len + 65535) & ~65535ull };
    call(16, &a);
    CHECK(a.ok && a.cpu && a.gpu);
    memset((void *)(uintptr_t)a.cpu, 0, a.len);
    return (struct buffer){ a.handle, a.gpu, a.len, (uint8_t *)(uintptr_t)a.cpu };
}
struct made { u64 handle, id, size, scratch, refit; };
static struct made structure_of(int top, u64 count, const u64 *geometries, u64 usage)
{
    struct rt_desc d = { .top = (u64)top, .count = count, .geometries = (u64)(uintptr_t)geometries, .usage = usage };
    struct structure_args a = { .op = 0, .count = 1, .descs = (u64)(uintptr_t)&d };
    call(22, &a);
    CHECK(a.ok && d.size);
    struct structure_args b = { .op = 1, .size = d.size + d.size / 2 };
    call(22, &b);
    CHECK(b.ok);
    return (struct made){ b.handle, b.resource_id, d.size + d.size / 2, d.scratch, d.refit_scratch };
}
static u64 program(id<MTLLibrary> l, NSString *name, int plain)
{
    NSError *e = nil;
    id<MTLComputePipelineState> p = [device newComputePipelineStateWithFunction:[l newFunctionWithName:name] error:&e];
    CHECK(p);
    rq_program(plain ? @"{\"ShaderType\":\"Compute\",\"UsesRayQuery\":false}" : @"{\"ShaderType\":\"Compute\",\"UsesRayQuery\":true}");
    rq_pipeline(p);
    return hand_out(p);
}
static void dispatch(u64 pipe, const void *args, u64 bytes, u64 threads)
{
    PUT(K_DISPATCH, pipe, 0, 0, (u64)(uintptr_t)args, bytes, (threads + 63) / 64, 1, 1, 64, 1, 1);
}
static u64 submit_words(void)
{
    struct submit_args a = { .stream = (u64)(uintptr_t)words, .words = words_n };
    call(7, &a);
    if (!a.ok) printf("stopped at word %llu, kind %llu\n", a.bad, words[a.bad] & 0xffff);
    CHECK(a.ok);
    words_n = 0;
    return a.serial;
}

static int compare(const char *got, const char *want, int lost, int either)
{
    NSData *a = [NSData dataWithContentsOfFile:@(got)], *b = [NSData dataWithContentsOfFile:@(want)];
    const NSUInteger one = RAYS * 16, frame = TOPS * one + ANSWERS * 4;
    CHECK(a.length && a.length == b.length && a.length % frame == 0);
    NSData *none = [NSMutableData dataWithLength:one];
    u64 same = 0, empty = 0, hit = 0;
    for (NSUInteger at = 0; at < a.length; at += frame) for (int t = 0; t < TOPS; t++) {
        const uint8_t *x = (const uint8_t *)a.bytes + at + (NSUInteger)t * one, *y = (const uint8_t *)b.bytes + at + (NSUInteger)t * one;
        hit += memcmp(y, none.bytes, one) != 0;
        if (!empty && !memcmp(x, y, one)) same++;
        else if (lost && !memcmp(x, none.bytes, one)) empty++;
        else { printf("ray-queue-scene: frame %lu, top level %d: other hits\n", (unsigned long)(at / frame), t); return 1; }
    }
    CHECK(hit == a.length / frame * TOPS); // the scene is there at all
    CHECK(either ? 1 : lost ? empty > 0 : empty == 0 && [a isEqualToData:b]);
    printf("%llu pictures the same, %llu without a hit\n", same, empty);
    return 0;
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        if (argc == 5 && !strcmp(argv[1], "compare")) return compare(argv[2], argv[3], strcmp(argv[4], "same") != 0, !strcmp(argv[4], "either"));
        CHECK(argc == 3);
        const u64 frames = strtoull(argv[2], NULL, 10);
        _Atomic u64 done = 0, errors = 0, gpu = 0;
        struct init_args in = { .abi = ABI, .completion = (u64)(uintptr_t)&done, .errors = (u64)(uintptr_t)&errors, .gpu_ns = (u64)(uintptr_t)&gpu };
        call(0, &in);
        if (!in.ok) printf("%s\n", in.err);
        CHECK(in.ok);
        if (!mtl4_cmd_active() || !device.supportsRaytracing) { fflush(NULL); _exit(77); }
        NSError *e = nil;
        id<MTLLibrary> l = [device newLibraryWithSource:@(PROGRAMS) options:nil error:&e];
        if (!l) printf("%s\n", e.localizedDescription.UTF8String);
        CHECK(l);
        const u64 skin = program(l, @"skin", 1), busy = program(l, @"busy", 1), answers = program(l, @"answers", 1), trace = program(l, @"trace", 0);

        const u64 copy_bytes = (12 + 36 * TRIANGLES + 15) & ~15ull;
        struct buffer corners = buffer(MESHES * CORNERS * 12), indices = buffer(TRIANGLES * 6), pool = buffer(RING * MESHES * copy_bytes),
            lists[RING], sides = buffer(TOPS * 4096), sizes = buffer(65536), title = buffer(65536), scrap = buffer(1 << 20),
            out = buffer(RING * TOPS * RAYS * 16), told = buffer(65536);
        for (int i = 0; i < RING; i++) lists[i] = buffer(TOPS * 16384);
        uint16_t *index = (uint16_t *)indices.cpu;
        for (int y = 0, n = 0; y < SIDE; y++) for (int x = 0; x < SIDE; x++) {
            const int a = y * (SIDE + 1) + x, b = a + 1, c = a + SIDE + 1, d = c + 1;
            for (int k = 0; k < 6; k++) index[n++] = (uint16_t)((int[]){ a, b, c, b, d, c }[k]);
        }
        // Geometry words as rt.rs gives them. Usage 1: it is refitted.
        u64 geometry[MESHES][RT_GEOMETRY_WORDS];
        struct made bottom[MESHES], clone[MESHES], top[TOPS];
        for (int m = 0; m < MESHES; m++) {
            const u64 g[RT_GEOMETRY_WORDS] = { corners.handle, (u64)m * CORNERS * 12, 12, MTLAttributeFormatFloat3, indices.handle, 0, 1,
                                               TRIANGLES, 1, 0, 0, CORNERS * 12, TRIANGLES * 6 };
            memcpy(geometry[m], g, sizeof(g));
            bottom[m] = structure_of(0, 1, geometry[m], 1);
            clone[m] = structure_of(0, 1, geometry[m], 1);
        }
        for (int t = 0; t < TOPS; t++) top[t] = structure_of(1, INSTANCES, NULL, 1);

        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:512 height:512 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget;
        td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> target = [device newTextureWithDescriptor:td];
        make_resident(target);
        FILE *f = fopen(argv[1], "wb");
        CHECK(f);
        u64 last[RING] = { 0 };
        int refits[MESHES] = { 0 };
        uint32_t *hits = malloc(TOPS * RAYS * 16);
        const char *give_up = getenv("SCENE_GIVE_UP");
        const u64 began = now_ns();
        for (u64 frame = 0; frame < frames + RING; frame++) {
            @autoreleasepool {
                const u64 ring = frame % RING;
                if (last[ring]) {
                    struct wait_args w = { .serial = last[ring], .timeout_ms = 30000 };
                    call(8, &w);
                    CHECK(w.done >= last[ring]);
                    memcpy(hits, out.cpu + ring * TOPS * RAYS * 16, TOPS * RAYS * 16);
                    fwrite(hits, 1, TOPS * RAYS * 16, f);
                    fwrite(told.cpu + ring * 256, 4, ANSWERS, f);
                    // Finished means finished: nothing may read this any more, on either queue.
                    memset(out.cpu + ring * TOPS * RAYS * 16, 0xee, TOPS * RAYS * 16);
                    memset(lists[ring].cpu, 0xff, lists[ring].len);
                    memset(pool.cpu + ring * MESHES * copy_bytes, 0xff, MESHES * copy_bytes);
                }
                if (frame >= frames) continue;

                struct { u64 out; uint32_t side, mesh, frame, garbage; } skins[MESHES], spoils[MESHES];
                for (uint32_t m = 0; m < MESHES; m++) {
                    skins[m] = (typeof(skins[0])){ corners.gpu + m * CORNERS * 12, SIDE, m, (uint32_t)frame, 0 };
                    spoils[m] = skins[m];
                    spoils[m].garbage = 1;
                    dispatch(skin, &skins[m], sizeof(skins[m]), CORNERS);
                }
                PUT(K_BARRIER, 0x1ff);
                // Two calls of the title's in some frames, one in the others.
                const int calls = frame % 3 == 1 ? 2 : 1;
                for (int c = 0; c < calls; c++) {
                    const int from = c * MESHES / calls, to = (c + 1) * MESHES / calls;
                    for (int m = from; m < to; m++) {
                        const u64 at = (ring * MESHES + (u64)m) * copy_bytes;
                        uint32_t *head = (uint32_t *)(pool.cpu + at);
                        head[0] = 1; head[1] = 0; head[2] = TRIANGLES;
                        const u64 *g = geometry[m];
                        if ((frame + (u64)m) % 37 == 5) continue; // no room in the pool now and then
                        PUT(K_RT_POSITIONS, pool.handle, at, 12, 0, CORNERS, 0, g[0], g[1], g[2], g[3], g[4], g[5], g[6], g[7], g[8], g[9], g[10], g[11], g[12]);
                    }
                    for (int m = from; m < to; m++) {
                        const u64 *g = geometry[m];
                        const int has = (frame + (u64)m) % 37 != 5, full = !frame || !has || refits[m]++ % 7 == 3;
                        const int spare = !has ? 0 : full; (void)spare;
                        PUT(K_BUILD_BOTTOM, bottom[m].handle, full ? 1 : 0x101, full ? bottom[m].scratch : bottom[m].refit, 1, 0,
                            g[0], g[1], g[2], g[3], g[4], g[5], g[6], g[7], g[8], g[9], g[10], g[11], g[12]);
                        if (!has) refits[m] = 3; // from title memory: the next one is a full build again
                        if (full && m < ANSWERS) PUT(K_RT_SIZE, bottom[m].handle, sizes.handle, (u64)m * 4);
                    }
                }
                if (frame % 5 == 2) for (int m = 0; m < 6; m++) { PUT(K_BARRIER, 0x1ff); PUT(K_RT_COPY, clone[m].handle, bottom[m].handle, 0); }
                if (frame % 2) PUT(K_BARRIER, 0x1ff);
                for (int t = 0; t < TOPS; t++) {
                    uint8_t *list = lists[ring].cpu + t * 16384;
                    MTLIndirectAccelerationStructureInstanceDescriptor *d = (void *)(list + 1024);
                    const uint32_t n = INSTANCES - (uint32_t)((frame + (u64)t) % 9);
                    *(uint32_t *)(list + 64) = n;
                    for (uint32_t i = 0; i < INSTANCES; i++) {
                        ((uint32_t *)(list + 128))[i] = 1000 * (uint32_t)t + i;
                        const float x = (float)(i % 8) - 3.5f + 0.01f * (float)t, y = (float)(i / 8) - 3.5f, z = 0.05f * (float)((i * 7 + frame) % 11);
                        const float matrix[12] = { 1, 0, 0, x, 0, 1, 0, y, 0, 0, 1, z };
                        memset(&d[i], 0, sizeof(d[i]));
                        memcpy(&d[i].transformationMatrix, matrix, sizeof(matrix));
                        d[i].mask = 0xff;
                        d[i].options = MTLAccelerationStructureInstanceOptionOpaque;
                        const int m = (int)((i + (uint32_t)t) % MESHES);
                        const u64 name = m < 6 && t == 1 && frame > 2 ? clone[m].id : bottom[m].id;
                        memcpy(&d[i].accelerationStructureID, &name, 8);
                    }
                    PUT(K_BUILD_TOP, top[t].handle, 1, top[t].scratch, lists[ring].handle, (u64)t * 16384 + 1024, lists[ring].handle, (u64)t * 16384 + 64, INSTANCES);
                }
                for (int t = 0; t < TOPS; t++)
                    PUT(K_COPY, lists[ring].handle, (u64)t * 16384 + 128, sides.handle, (u64)t * 4096, INSTANCES * 4);
                // The title asks for sizes, and a program of its reads what came back.
                struct { u64 from, out; uint32_t n, pad; } sum = { title.gpu, told.gpu + ring * 256, ANSWERS, 0 };
                const int asks = frame % 4 == 3;
                if (asks) {
                    for (int m = 0; m < ANSWERS; m++) PUT(K_COPY, sizes.handle, (u64)m * 4, title.handle, (u64)m * 8, 4);
                    PUT(K_BARRIER, 0x1ff);
                }
                // What needs no structure: garbage where the builds' corners were, and work.
                for (int m = 0; m < MESHES; m++) dispatch(skin, &spoils[m], sizeof(spoils[m]), CORNERS);
                if (asks) dispatch(answers, &sum, sizeof(sum), ANSWERS);
                struct { u64 out; uint32_t rounds, words; } work = { scrap.gpu, (uint32_t)(200 + frame % 5 * 200), 65536 };
                for (int k = 0; k < 4; k++) dispatch(busy, &work, sizeof(work), 65536);
                u64 pass[52] = { (u64)(uintptr_t)(__bridge void *)target, 0, 1, 0, 0 }; // cleared and stored
                pass[48] = pass[49] = 512; pass[50] = pass[51] = 1;
                if (frame % 7) { put(K_PASS, pass, 52); put(K_END_PASS, NULL, 0); }
                if (frame % 6 == 4) submit_words(); // the rays come with the next submission
                PUT(K_BARRIER, 0x1ff);
                struct { u64 scene, out, list; uint32_t rays, frame, side, pad; } rays[TOPS];
                for (int t = 0; t < TOPS; t++) {
                    rays[t] = (typeof(rays[0])){ top[t].id, out.gpu + (ring * TOPS + (u64)t) * RAYS * 16, sides.gpu + (u64)t * 4096, RAYS, (uint32_t)frame, 96, 0 };
                    dispatch(trace, &rays[t], sizeof(rays[t]), RAYS);
                    if (t == 0 && frame % 4 == 1) dispatch(busy, &work, sizeof(work), 65536);
                }
                PUT(K_BARRIER, 0x1ff);
                if (give_up && frame == strtoull(give_up, NULL, 10)) m4q_request(&m4q_lives[M4Q_MAIN], m4q_epoch(M4Q_MAIN), 1);
                last[ring] = submit_words();
            }
        }
        fclose(f);
        const double ms = (now_ns() - began) / 1e6 / (double)frames;
        printf("%.2f ms a frame, %llu GPU errors, %llu blocks, waits %llu %llu %llu %llu %llu, copied %llu, title %llu, left %llu, no slot %llu, not worth %llu, answers %llu, tight %llu, settled %llu, state %d\n",
               ms, atomic_load(&errors), rq_n_blocks, rq_n_joins[0], rq_n_joins[1], rq_n_joins[2], rq_n_joins[3], rq_n_joins[4],
               rq_n_copied, rq_n_title, rq_n_left, rq_n_busy, rq_n_not_worth, rq_n_answers, rq_n_tight, rq_n_settled, atomic_load(&rq_state));
        fflush(NULL);
        _exit(0);
    }
}
#endif
OBJC
} > "$TMP/scene.m"
/usr/bin/clang -include "$TMP/winmac-family.h" -arch arm64 -mmacosx-version-min=15.0 -O1 -w -fobjc-arc \
    -Werror=unguarded-availability-new -iquote "$ROOT/tools/metal/frame-replay" -iquote "$ROOT/tools/metal/bridge" \
    -I"$ROOT" -x objective-c "$TMP/scene.m" "$ROOT/tools/metal/bridge/dualsense.m" -x objective-c "$ROOT/tools/metal/bridge/redstone-none.h" -x none -framework CoreAudio \
    -framework GameController -framework CoreHaptics -framework Metal -framework MetalFX -framework QuartzCore \
    -framework Foundation -framework AppKit -framework IOKit -o "$TMP/scene"

fail() { cat "$TMP/$1.out" "$TMP/$1.log" >&2; echo "ray-queue.sh: $1: $2" >&2; exit 1; }
scene() { # name, then the environment. A run that hangs is ended after 40 s.
    name=$1; shift
    env WINMAC_METAL4_CMD=1 WINMAC_METAL_RT=only WINMAC_METAL_NO_CACHE=1 "$@" "$TMP/scene" "$TMP/$name" "$FRAMES" > "$TMP/$name.out" 2> "$TMP/$name.log" &
    pid=$!
    n=0
    while kill -0 $pid 2>/dev/null; do
        n=$((n + 1))
        [ $n -lt 400 ] || { kill -9 $pid; fail "$name" "it hangs"; }
        sleep 0.1
    done
    status=0
    wait $pid || status=$?
    [ $status != 77 ] || { echo "ray-queue.sh: no Metal 4 or no ray tracing here, nothing checked"; exit 0; }
    [ $status = 0 ] || fail "$name" "exit $status"
    if grep -qE 'failed: domain|halting|CommandQueueError|nothing more is sent' "$TMP/$name.log"; then fail "$name" "a GPU error"; fi
}
same() {
    scene "$@"
    "$TMP/scene" compare "$TMP/$1" "$TMP/plain" same > "$TMP/said" || { cat "$TMP/said"; fail "$1" "other hits"; }
    rm -f "$TMP/$1"
}
lost() {
    scene "$@"
    "$TMP/scene" compare "$TMP/$1" "$TMP/plain" lost > "$TMP/said" || { cat "$TMP/said"; fail "$1" "not empty after the loss"; }
    [ "$(grep -c 'mtl4 ray queue given up at block' "$TMP/$1.log")" = 1 ] || fail "$1" "the loss was not said once"
    rm -f "$TMP/$1"
}
Q=WINMAC_MTL4_RT_QUEUE=1

scene plain WINMAC_MTL4_RT_QUEUE=0
grep -q ', 0 blocks,' "$TMP/plain.out" || fail plain "there were blocks without the switch"
same queue $Q
grep -q ', 0 blocks,' "$TMP/queue.out" && fail queue "there were no blocks"
same turns1 $Q WINMAC_MTL4_TURNS=1
same turns2 $Q WINMAC_MTL4_TURNS=2
same turns-alone WINMAC_MTL4_TURNS=2
for way in 5 6 8; do same "start$way" $Q WINMAC_MTL4_RAY_START=$way; done
same start-alone WINMAC_MTL4_RAY_START=6 WINMAC_MTL4_RAY_START_AFTER_ERROR=8
same early $Q WINMAC_MTL4_EARLY_COMMIT=0.05
same no-overlap $Q WINMAC_METAL_RT_OVERLAP=0
same split $Q WINMAC_MTL4_RT_SPLIT=1 WINMAC_METAL_GPU_TIMES=2
same replaced $Q WINMAC_MTL4_TEST_QUEUE_REPLACE=$((FRAMES / 2))
grep -q 'mtl4 main queue replaced' "$TMP/replaced.log" || fail replaced "the main queue was not replaced"
scene given-up $Q SCENE_GIVE_UP=$((FRAMES / 2))
grep -q 'mtl4 main queue replaced.*macOS revoked it' "$TMP/given-up.log" || fail given-up "the main queue was not given up"
"$TMP/scene" compare "$TMP/given-up" "$TMP/plain" either > "$TMP/said" || { cat "$TMP/said"; fail given-up "something was traced that was not built"; }
lost stopped $Q WINMAC_MTL4_TEST_RAY_QUEUE=$((FRAMES / 2))
lost error $Q WINMAC_MTL4_TEST_RAY_QUEUE=$((FRAMES / 2)):error WINMAC_MTL4_TURNS=2 WINMAC_MTL4_RAY_START=6
lost first $Q WINMAC_MTL4_TEST_RAY_QUEUE=1:error
echo "ray-queue.sh: ok, $FRAMES frames each; with the second queue: $(cat "$TMP/queue.out")"
