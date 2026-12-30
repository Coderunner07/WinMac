#!/bin/sh
# WINMAC_CLOUD_MOTION on this Mac's GPU, no game: the bridge's own submit gets K_CLOUD_MOTION and then K_TEMPORAL_UPSCALE, as the title's
# picture has them (with-bridge.sh), on the Metal 4 queue and the Metal 3 one. What the upscaler and frame generation were given is read
# back: the clouds' own motion where a cloud hides the sky, the title's elsewhere, and in the picture after it, which has no clouds, the
# title's everywhere.
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/winmac-clouds.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
sh "$root/tools/macos/tests/with-bridge.sh" "$tmp/check" <<'TEST'
enum { W = 320, H = 180, CW = 160, CH = 90 };
static u64 words[256], n_words;
static _Atomic u64 completion, errors, gpu_ns;
static u64 two(uint32_t a, uint32_t b) { return a | (u64)b << 32; }
static u64 pair(float a, float b) { uint32_t x, y; memcpy(&x, &a, 4); memcpy(&y, &b, 4); return two(x, y); }
static u64 handle(id o) { return (u64)(uintptr_t)(__bridge void *)o; }
static void word(u64 kind, int n, const u64 *o) { words[n_words++] = kind | (u64)(n + 1) << 16; for (int i = 0; i < n; i++) words[n_words++] = o[i]; }
static void go(void)
{
    struct submit_args s = { (u64)(uintptr_t)words, n_words, 0, 0, 0 };
    submit(&s);
    if (!s.ok) { printf("a submission was refused at word %llu\n", s.bad); exit(2); }
    struct wait_args wait = { s.serial, 8000, 0 };
    wait_serial(&wait);
    if (wait.done < s.serial || atomic_load(&errors)) { printf("the GPU did not finish, or reported an error\n"); exit(2); }
    n_words = 0;
}
static id<MTLTexture> made(MTLPixelFormat f, int w, int h, MTLTextureUsage u, const void *bytes, int row)
{
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:f width:w height:h mipmapped:NO];
    d.usage = u | MTLTextureUsageShaderRead; d.storageMode = MTLStorageModeShared; d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    id<MTLTexture> t = [device newTextureWithDescriptor:d];
    if (bytes) [t replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:bytes bytesPerRow:row];
    make_resident(t);
    return t;
}
static float seen[H][W][2];
static void read_back(id<MTLTexture> t)
{
    id<MTLBuffer> b = [device newBufferWithLength:W * H * 8 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [[device newCommandQueue] commandBuffer];
    id<MTLBlitCommandEncoder> e = [cb blitCommandEncoder];
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1) toBuffer:b
     destinationOffset:0 destinationBytesPerRow:W * 8 destinationBytesPerImage:W * H * 8];
    [e endEncoding]; [cb commit]; [cb waitUntilCompleted];
    memcpy(seen, b.contents, sizeof seen);
}
// The clouds are in the left half, and only the upper third has sky behind them (the rest a near wall).
static int check(const char *what, int clouds, float unit_x)
{
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        if ((x > W / 2 - 8 && x < W / 2 + 8) || (y > 56 && y < 64)) continue;
        const int c = clouds && x < W / 2 && y < 60;
        const float want_x = (c ? 0.05f * W / 2 : 1.5f) * unit_x, want_y = c ? -0.05f * H : -2.5f;
        if (fabsf(seen[y][x][0] - want_x) < 0.03f && fabsf(seen[y][x][1] - want_y) < 0.03f) continue;
        printf("FAILED: %s at %d,%d: %g %g, not %g %g\n", what, x, y, seen[y][x][0], seen[y][x][1], want_x, want_y);
        return 1;
    }
    return 0;
}
int main(int argc, char **argv)
{ @autoreleasepool {
    struct init_args i = { ABI, 0, (u64)(uintptr_t)&completion, (u64)(uintptr_t)&errors, (u64)(uintptr_t)&gpu_ns };
    init(&i);
    if (!i.ok) { printf("skipped: no GPU for the bridge here (%s)\n", i.err); return 77; }
    const int metal4 = argc > 1 && !strcmp(argv[1], "4");
    if (metal4 && !mtl4_cmd_active()) { printf("skipped: no Metal 4 here\n"); return 77; }
    static float cm[CH][CW][4], cl[CH][CW][4], dep[H][W], own[H][W][2], colour[H][W][4];
    for (int y = 0; y < CH; y++) for (int x = 0; x < CW; x++) {
        const int c = x < CW / 2;
        cm[y][x][0] = c ? 0.05f : NAN; cm[y][x][1] = c ? -0.05f : NAN; cm[y][x][2] = c ? 100 : NAN;
        for (int k = 0; k < 4; k++) cl[y][x][k] = c ? 0 : 1;
    }
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        dep[y][x] = y < 60 ? 0 : 0.05f / 20;
        own[y][x][0] = 1.5f; own[y][x][1] = -2.5f;
        for (int k = 0; k < 4; k++) colour[y][x][k] = 0.5f;
    }
    const MTLTextureUsage all = MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    id<MTLTexture> clouds = made(MTLPixelFormatRGBA32Float, CW, CH, 0, cm, sizeof cm[0]), light = made(MTLPixelFormatRGBA32Float, CW, CH, 0, cl, sizeof cl[0]);
    id<MTLTexture> depth = made(MTLPixelFormatR32Float, W, H, all, dep, sizeof dep[0]), motion = made(MTLPixelFormatRG32Float, W, H, all, own, sizeof own[0]);
    id<MTLTexture> scene = made(MTLPixelFormatRGBA32Float, W, H, all, colour, sizeof colour[0]), out = made(MTLPixelFormatRGBA16Float, 2 * W, 2 * H, all, NULL, 0);
    const u64 of_clouds[2] = { handle(clouds), handle(light) };
    const u64 upscale[15] = { handle(scene), handle(depth), handle(motion), 0, 0, handle(out), two(W, H), two(2 * W, 2 * H), two(W, H), 0, pair(2, 1), pair(1, 0),
                              0x8 | 0x20, pair(0.05f, 1000), pair(1, 1 / 30.0f) };
    for (int k = 0; k < 1000 && !cloud_ready(); k++) usleep(10000);
    if (!cloud_ready()) { printf("FAILED: the kernels were not made\n"); return 1; }
    word(K_CLOUD_MOTION, 2, of_clouds);
    word(K_BARRIER, 0, NULL);
    word(K_TEMPORAL_UPSCALE, 15, upscale);
    go();
    if (!cloud_laid || cloud_lies) { printf("FAILED: no motion with the clouds in it was made\n"); return 1; }
    read_back(cloud_laid);
    if (check("what the upscaler got", 1, 1)) return 1;
    if (!mfx_fg_ok) { puts("no frame generation here: its copy is not checked"); return 0; }
    if (!fg_motion_snap) { printf("FAILED: frame generation took no motion\n"); return 1; }
    if (fg_motion_snap.pixelFormat != MTLPixelFormatRG32Float) { printf("FAILED: format %lu\n", (unsigned long)fg_motion_snap.pixelFormat); return 1; }
    read_back(fg_motion_snap);
    if (check("what frame generation got", 1, 1)) return 1;
    // The next picture has no clouds: what is left of these is not used again.
    word(K_TEMPORAL_UPSCALE, 15, upscale);
    go();
    read_back(fg_motion_snap);
    return check("the picture after it", 0, 1);
} }
TEST
for queue in 4 3; do
    r=0
    env WINMAC_CLOUD_MOTION=1 WINMAC_METAL4_CMD=$((queue - 3)) WINMAC_MTL4_FX=1 WINMAC_METALFX_FG=1 WINMAC_METALFX_FG_CLEAN=0 "$tmp/check" "$queue" > "$tmp/out" 2>&1 || r=$?
    if [ "$r" = 77 ]; then grep '^skipped' "$tmp/out"; continue; fi
    if [ "$r" != 0 ]; then cat "$tmp/out"; echo "FAILED ($r) on the Metal $queue queue"; exit 1; fi
    grep '^no frame generation' "$tmp/out" || true
    echo "  the clouds' motion went to the upscaler and frame generation on the Metal $queue queue"
done
echo 'Cloud motion on the GPU passed'
