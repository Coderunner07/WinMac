#!/bin/sh
# WINMAC_METALFX_FG_SETTLE: on by default and off on request, and its shaders compile in every Metal version Wine may
# hand out (native ARM64 Wine gets an older one than Rosetta's). No Wine, no title files.
set -eu
cd "$(dirname "$0")/../../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/tools/macos"
cp tools/macos/play-main-mac.sh "$root/tools/macos/"
printf '#!/bin/sh\nprintf "%%s\\n" "${WINMAC_METALFX_FG_SETTLE-unset}"\n' > "$root/tools/macos/winmac.sh"
chmod +x "$root/tools/macos/winmac.sh"
for want in 1 0 swap; do
    given=; [ "$want" = 1 ] || given=WINMAC_METALFX_FG_SETTLE=$want
    got=$(env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin WINMAC_GPU=metal RAYS=0 $given sh "$root/tools/macos/play-main-mac.sh" test.exe 2>/dev/null)
    [ "$got" = "$want" ] || { echo "WINMAC_METALFX_FG_SETTLE is $got, not $want" >&2; exit 1; }
done
{
    printf '#import <Foundation/Foundation.h>\n#import <Metal/Metal.h>\n#include "%s"\nstatic NSString *projection(void)\n{\n' "$PWD/tools/metal/bridge/fg-settle-source.h"
    awk '/NSString \*code =/{on=1} on{print} on && /@"}\\n";$/{exit}' tools/metal/fg-projection/projected.h
    cat <<'TEST'
    return [code stringByAppendingString:FG_SETTLE_SOURCE];
}
// A car that stays still in both pictures above a fast road, and the road's motion landing on its lower part, as that of
// something that passes close by the camera does: the car must still be there between them.
static int still_car(id<MTLDevice> d, id<MTLLibrary> lib)
{
    enum { W = 512, H = 320, EDGE = 256, FAST = 80, N = W * H };
    static uint8_t pic[N * 4], back[N * 4]; static float z[N], mv[N * 2];
    struct { uint32_t w, h, ow, oh; float sx, sy; uint32_t reverse, flags; float f, invF, aspect, pad; } a = { W, H, W, H, 1, 1, 1, 1, 500, 1 / 500.f, 1, 0 };
    id<MTLBuffer> mid = [d newBufferWithLength:N * 4 options:0], camera = [d newBufferWithLength:16 options:0], field = [d newBufferWithLength:N * 8 options:0];
    id<MTLBuffer> scene = [d newBufferWithLength:256 + (W / 8) * (H / 8) * 16 options:0];
    float *light = (float *)scene.contents + 64; // behind the scene check
    for (int i = 0; i < (W / 8) * (H / 8) * 4; i++) light[i] = i % 4 == 3 ? 1.0f : 0.3f;
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
        int i = y * W + x, car = y < EDGE, from = y + FAST / 2;
        pic[i * 4] = car ? 200 : 70; pic[i * 4 + 1] = car ? 40 : 70; pic[i * 4 + 2] = car ? 30 : 70; pic[i * 4 + 3] = 255;
        z[i] = 0.5f; mv[i * 2 + 1] = car ? 0 : -FAST;
        ((uint32_t *)mid.contents)[i] = from >= EDGE && from < H ? 1000u << 22 | (uint32_t)(from * W + x) : 900u << 22 | (uint32_t)i;
    }
    id<MTLTexture> t[8];
    for (int i = 0; i < 8; i++) {
        BOOL depth = i == 0 || i == 6, motion = i == 1 || i == 7;
        MTLTextureDescriptor *q = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:depth ? MTLPixelFormatR32Float : motion ? MTLPixelFormatRG32Float : MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
        q.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        t[i] = [d newTextureWithDescriptor:q];
        [t[i] replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:depth ? (void *)z : motion ? (void *)mv : (void *)pic bytesPerRow:W * (motion ? 8 : 4)];
    }
    NSError *e = nil;
    id<MTLComputePipelineState> run = [d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"wmSettle"] error:&e];
    if (!run) { fprintf(stderr, "wmSettle: %s\n", e.localizedDescription.UTF8String); return 1; }
    id<MTLCommandBuffer> cb = [[d newCommandQueue] commandBuffer];
    id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
    int32_t fl[4] = { W / 16, H / 16, 2, 0 };
    [ce setComputePipelineState:run];
    [ce setTextures:t withRange:NSMakeRange(0, 8)];
    [ce setBuffer:mid offset:0 atIndex:0]; [ce setBytes:&a length:sizeof a atIndex:1]; [ce setBuffer:camera offset:0 atIndex:2];
    [ce setBuffer:field offset:0 atIndex:3]; [ce setBuffer:scene offset:0 atIndex:4]; [ce setBytes:fl length:sizeof fl atIndex:5];
    [ce dispatchThreads:MTLSizeMake(W, H, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [ce endEncoding]; [cb commit]; [cb waitUntilCompleted];
    if (cb.error) { fprintf(stderr, "wmSettle: %s\n", cb.error.localizedDescription.UTF8String); return 1; }
    [t[5] getBytes:back bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
    int gone = 0;
    for (int y = 100; y < EDGE - 4; y++) for (int x = 40; x < W - 40; x++) gone += abs(back[(y * W + x) * 4] - 200) > 12;
    if (gone) fprintf(stderr, "the road shows through a car that stays still: %d pixels\n", gone);
    return gone != 0;
}
int main(void)
{
    @autoreleasepool {
        id<MTLDevice> d = MTLCreateSystemDefaultDevice();
        if (!d) { puts("fg-settle: no Metal device, shaders not compiled"); return 0; }
        static const MTLLanguageVersion versions[] = { MTLLanguageVersion2_3, MTLLanguageVersion2_4, MTLLanguageVersion3_0, MTLLanguageVersion3_1, MTLLanguageVersion3_2 };
        for (int i = 0; i < 5; i++) for (int k = 0; k < 2; k++) {
            MTLCompileOptions *o = [MTLCompileOptions new];
            o.languageVersion = versions[i];
            NSError *e = nil;
            if (![d newLibraryWithSource:k ? FG_FLOW_SOURCE : projection() options:o error:&e]) {
                fprintf(stderr, "Metal %lu.%lu, %s: %s\n", (unsigned long)versions[i] >> 16, (unsigned long)versions[i] & 0xffff, k ? "flow" : "settle", e.localizedDescription.UTF8String);
                return 1;
            }
        }
        if (still_car(d, [d newLibraryWithSource:projection() options:nil error:nil])) return 1;
    }
    return 0;
}
TEST
} > "$root/t.m"
clang -Wall -Wno-unused-function -fobjc-arc -mmacosx-version-min=15.0 -framework Foundation -framework Metal "$root/t.m" -o "$root/t"
"$root/t"
echo 'FG settle checks passed'
