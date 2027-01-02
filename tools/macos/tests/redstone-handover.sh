#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# How a picture of AMD Redstone gets to the window (tools/metal/bridge/redstone-line.h), with a network of the test's own that mixes the two
# pictures (redstone-stub.sh) and real queues: two of Metal 4 for the title and the window, one of Metal 3 between them. A few thousand
# pictures as they come, then with a network that is too slow, one that refuses, orders that are lost, and a title's picture that never
# ends. What has to hold: the title's own pictures are all shown, once and in their order; a made one has the colour between its two and
# stands ahead of the second; nothing waits for longer than it may; no place is written while somebody still reads it.
# macOS 26, any Apple silicon Mac; light GPU work, under 20 s.
set -eu
REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/winmac-redstone-handover.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
sh "$REPO/tools/macos/tests/redstone-stub.sh" > "$TMP/redstone-stub.h"
cat > "$TMP/test.m" <<'OBJC'
#include <stdatomic.h>
static _Atomic int loses;           // the next order of the network counts as lost
#define RL_WELL(done) ((done).status == MTLCommandBufferStatusCompleted && !atomic_exchange(&loses, 0))
#include "redstone-line.h"
#include "redstone-stub.h"
#include <unistd.h>
#define CHECK(x, ...) do { if (!(x)) { printf("not so (line %d, %s): ", __LINE__, #x); printf(__VA_ARGS__); printf("\n"); fflush(NULL); _exit(1); } } while (0)
enum { SIDE = 256, RING = 16, MOST_SHOWN = 16384, OWN = 0x10000 };
static id<MTLDevice> device;
static id<MTLTexture> color[RL_PLACES], depth, motion, out[RL_OUTS];
static id<MTLBuffer> back;          // a pixel of every picture shown, 256 bytes each
static int shown[MOST_SHOWN], shown_n;     // the title's number, OWN on top for its own ones. The line's thread alone
static double shown_at[MOST_SHOWN];

API_AVAILABLE(macos(26.0))
static void run(const char *name, int pictures, double most, int slow, int lose_every, int stuck_at)
{
    const double began = rl_now();
    id<MTL4CommandQueue> title = [device newMTL4CommandQueue], window = [device newMTL4CommandQueue];
    id<MTLCommandQueue> network = [device newCommandQueue];
    id<MTLSharedEvent> drawn = [device newSharedEvent], made_ev = [device newSharedEvent];
    MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
    id<MTLResidencySet> set = [device newResidencySetWithDescriptor:rd error:nil];
    for (int i = 0; i < RL_PLACES; i++) [set addAllocation:color[i]];
    for (int i = 0; i < RL_OUTS; i++) [set addAllocation:out[i]];
    [set addAllocation:back];
    [set commit];
    [title addResidencySet:set];
    [window addResidencySet:set];
    NSError *e = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct A { float c; uint rounds; };\n"
        "kernel void fill(texture2d<float, access::write> o [[texture(0)]], constant A &a [[buffer(0)]], uint2 p [[thread_position_in_grid]]) {\n"
        "    float x = a.c; for (uint i = 0; i < a.rounds; i++) x = fract(sin(x + float(i)) * 43758.5f);\n"
        "    o.write(x > 2 ? float4(x) : float4(a.c), p); }" options:nil error:&e];
    id<MTLComputePipelineState> fill = [device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"fill"] error:&e];
    CHECK(fill, "%s", e.localizedDescription.UTF8String);
    MTL4ArgumentTableDescriptor *td = [MTL4ArgumentTableDescriptor new];
    td.maxTextureBindCount = 1; td.maxBufferBindCount = 1;
    id<MTL4ArgumentTable> table = [device newArgumentTableWithDescriptor:td error:&e];
    id<MTLBuffer> args = [device newBufferWithLength:256 * RING options:MTLResourceStorageModeShared];
    [set addAllocation:args]; [set commit];
    id<MTL4CommandAllocator> alloc[RING];
    id<MTL4CommandBuffer> cbs[RING];
    dispatch_semaphore_t room[RING];
    for (int i = 0; i < RING; i++) { alloc[i] = [device newCommandAllocator]; cbs[i] = [device newCommandBuffer]; room[i] = dispatch_semaphore_create(1); }
    dispatch_queue_t line = dispatch_queue_create("line", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    dispatch_semaphore_t flying = dispatch_semaphore_create(2);        // as a window's three pictures hold the title up
    static int counts[RL_NEVER + 1];
    memset(counts, 0, sizeof counts);
    __block double longest = 0;
    shown_n = 0;
    memset(back.contents, 0, back.length);
    int before = -1, fresh = 1, refused = 0;
    static unsigned chain;
    unsigned slot = 0;
    atomic_store(&stub.wrong, 0);
    stub.asked = 0;
    for (int n = 1; n <= pictures; n++) @autoreleasepool {
        CHECK(!dispatch_semaphore_wait(flying, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)), "%s: nothing goes on at picture %d", name, n);
        // The title draws into a place of ours: one nobody reads any more.
        const int now = rl_place_free(before, -1);
        CHECK(now >= 0, "%s: no place is free at picture %d", name, n);
        const unsigned s = slot++ % RING;
        dispatch_semaphore_wait(room[s], DISPATCH_TIME_FOREVER);
        struct { float c; uint32_t rounds; } *a = (void *)((char *)args.contents + 256 * s);
        a->c = (float)(n % 200) / 255; a->rounds = 200;
        [alloc[s] reset];
        [cbs[s] beginCommandBufferWithAllocator:alloc[s]];
        id<MTL4ComputeCommandEncoder> ce = [cbs[s] computeCommandEncoder];
        [ce setComputePipelineState:fill];
        [table setTexture:color[now].gpuResourceID atIndex:0];
        [table setAddress:args.gpuAddress + 256 * s atIndex:0];
        [ce setArgumentTable:table];
        [ce dispatchThreads:MTLSizeMake(SIDE, SIDE, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce endEncoding];
        [cbs[s] endCommandBuffer];
        MTL4CommitOptions *o = [MTL4CommitOptions new];
        dispatch_semaphore_t free_again = room[s];
        [o addFeedbackHandler:^(id<MTL4CommitFeedback> fb) { (void)fb; dispatch_semaphore_signal(free_again); }];
        const id<MTL4CommandBuffer> one[1] = { cbs[s] };
        [title commit:one count:1 options:o];
        // One that hangs: its number does not come until long after.
        if (!stuck_at || (n != stuck_at && n != stuck_at + 1)) [title signalEvent:drawn value:(uint64_t)n];

        const int to = rl_out_free();
        id<MTLCommandBuffer> act = nil;
        int made = -1;
        const unsigned broken = atomic_load(&rl_broken);
        if (chain <= broken) fresh = 1;
        if (before >= 0 && to >= 0) {
            act = [network commandBuffer];
            [act encodeWaitForEvent:drawn value:(uint64_t)n];
            id<MTLFence> fence = [device newFence];         // its own: one whose order never runs is never told
            const struct redstone_picture p = { .now = color[now], .before = color[before], .depth = depth, .motion = motion, .out = out[to], .fence = fence, .fov = 60, .reset = fresh };
            char why[200] = "";
            made = redstone_make(act, &p, why, sizeof why);
            if (made >= 0 && fresh) chain = (chain > broken ? chain : broken) + 1;
            fresh = made < 0;
            refused += made < 0;
            if (made < 0) act = nil;
            else [act encodeSignalEvent:made_ev value:(uint64_t)n];
        } else fresh = 1;
        WinMacRedHold *hold = [WinMacRedHold now:now before:made < 0 ? -1 : before out:made > 0 ? to : -1];
        if (act) [act addCompletedHandler:^(id<MTLCommandBuffer> done) { (void)done; (void)hold; if (lose_every && n % lose_every == 0) atomic_store(&loses, 1); }];
        void (^show)(id<MTLTexture>, int) = ^(id<MTLTexture> t, int what) {
            const int at = shown_n++;
            CHECK(at < MOST_SHOWN, "too many");
            shown[at] = what; shown_at[at] = rl_now();
            id<MTL4CommandAllocator> wa = [device newCommandAllocator];
            id<MTL4CommandBuffer> cb = [device newCommandBuffer];
            [cb beginCommandBufferWithAllocator:wa];
            id<MTL4ComputeCommandEncoder> b = [cb computeCommandEncoder];
            [b copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(SIDE - 1, SIDE - 1, 0) sourceSize:MTLSizeMake(1, 1, 1)
                      toBuffer:back destinationOffset:(NSUInteger)at * 256 destinationBytesPerRow:256 destinationBytesPerImage:256];
            [b endEncoding];
            [cb endCommandBuffer];
            [window waitForEvent:drawn value:(uint64_t)n];
            if (!(what & OWN)) [window waitForEvent:made_ev value:(uint64_t)n];
            MTL4CommitOptions *w = [MTL4CommitOptions new];
            [w addFeedbackHandler:^(id<MTL4CommitFeedback> fb) { (void)fb; (void)hold; (void)wa; if (what & OWN) dispatch_semaphore_signal(flying); }];
            const id<MTL4CommandBuffer> two[1] = { cb };
            [window commit:two count:1 options:w];
        };
        WinMacRedJob *j = [WinMacRedJob new];
        j->after = drawn; j->value = (uint64_t)n; j->limit = 0.2; j->most = most;
        j->act = act; j->makes = made > 0; j->chain = chain;
        j->good = ^BOOL { return YES; };
        id<MTLTexture> between = to >= 0 ? out[to] : nil, own = color[now];
        j->made = ^{ show(between, n); };
        j->left = ^{ };
        j->real = ^(BOOL behind) {
            (void)behind;
            if (stuck_at && drawn.signaledValue < (uint64_t)n) drawn.signaledValue = (uint64_t)n;       // what mtl4-lifeline.h does for a queue it gives up
            show(own, n | OWN);
        };
        j->told = ^(int how, double took) { counts[how]++; if (how == RL_SHOWN) longest = fmax(longest, took); };
        rl_send(line, j);
        before = now;
        if (slow) usleep((useconds_t)slow);
    }
    CHECK(rl_drain(5), "%s: the line does not end", name);
    CHECK(!dispatch_semaphore_wait(flying, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) && !dispatch_semaphore_wait(flying, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), "%s: the window does not end", name);
    dispatch_semaphore_signal(flying); dispatch_semaphore_signal(flying);
    if (rl_last) CHECK(rl_wait(rl_last, rl_now() + 5), "the last order does not end");
    usleep(20000);
    int next = 1, made = 0;
    double gap = 0;
    for (int i = 0; i < shown_n; i++) {
        const int n = shown[i] & ~OWN, own = shown[i] & OWN;
        const int is = ((uint8_t *)back.contents)[256 * i], now = n % 200, was = (n - 1) % 200;
        CHECK(n == next, "%s: picture %d where %d should be", name, n, next);
        if (own) { CHECK(is == now, "%s: picture %d has the colour %d and not %d", name, n, is, now); next++; }
        else { CHECK(abs(2 * is - now - was) <= 1, "%s: the one ahead of %d has the colour %d, not between %d and %d", name, n, is, was, now); made++; }
        if (i) gap = fmax(gap, shown_at[i] - shown_at[i - 1]);
    }
    CHECK(next == pictures + 1, "%s: %d of %d pictures were shown", name, next - 1, pictures);
    CHECK(!atomic_load(&stub.wrong), "%s: the network's rules were broken", name);
    CHECK(made == counts[RL_SHOWN], "%s: %d made ones and %d said to be", name, made, counts[RL_SHOWN]);
    for (int i = 0; i < RL_PLACES; i++) CHECK(!atomic_load(&rl_place_holds[i]), "%s: place %d is still held", name, i);
    for (int i = 0; i < RL_OUTS; i++) CHECK(!atomic_load(&rl_out_holds[i]), "%s: out %d is still held", name, i);
    printf("redstone-handover: %-28s %5d pictures, %5d made, %d begin, %d late, %d lost, %d never, %d refused; order %.2f ms at most, longest gap %.1f ms (%.1f s)\n",
           name, pictures, made, counts[RL_BEGINS], counts[RL_LATE], counts[RL_LOST], counts[RL_NEVER], refused, longest * 1e3, gap * 1e3, rl_now() - began);
    // What the title's own waits for: the made one, and in the one case its own picture.
    CHECK(gap < most + (stuck_at ? 0.4 : 0) + 0.15, "%s: a stall", name);
    if (!strcmp(name, "as it comes")) CHECK(made >= pictures - 4 - counts[RL_LATE] * 1, "%s: too few made ones", name);
    if (!strcmp(name, "too slow")) CHECK(counts[RL_LATE] > 0, "%s: none was late", name);
    if (lose_every) CHECK(counts[RL_LOST] > 0 && made > pictures / 2, "%s: %d lost", name, counts[RL_LOST]);
    if (stub.refuses) CHECK(refused > 0 && made > pictures / 2, "%s: %d refused, %d made", name, refused, made);
}
int main(void)
{
    @autoreleasepool {
        device = MTLCreateSystemDefaultDevice();
        if (@available(macOS 26.0, *)) if (device && [device supportsFamily:MTLGPUFamilyMetal4]) {
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:SIDE height:SIDE mipmapped:NO];
            d.storageMode = MTLStorageModePrivate;
            d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
            d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            for (int i = 0; i < RL_PLACES; i++) color[i] = [device newTextureWithDescriptor:d];
            for (int i = 0; i < RL_OUTS; i++) out[i] = [device newTextureWithDescriptor:d];
            depth = motion = color[0];
            back = [device newBufferWithLength:256 * MOST_SHOWN options:MTLResourceStorageModeShared];
            stub.rounds = 200;
            run("as it comes", 3000, 0.1, 0, 0, 0);
            stub.refuses = 7;
            run("refuses every 7th", 600, 0.1, 0, 0, 0);
            stub.refuses = 0;
            run("loses every 50th", 600, 0.1, 0, 50, 0);
            run("a title's picture hangs", 200, 0.1, 0, 0, 100);
            stub.rounds = 60000;
            run("too slow", 150, 0.003, 4000, 0, 0);
            puts("redstone-handover: PASS");
            return 0;
        }
        puts("redstone-handover: needs macOS 26 and Metal 4; skipping");
    }
    return 0;
}
OBJC
/usr/bin/clang -arch arm64 -mmacosx-version-min=15.0 -O2 -fobjc-arc -Wall -Wno-unused-function -Werror -iquote "$REPO/tools/metal/bridge" -iquote "$TMP" \
    -x objective-c "$TMP/test.m" -framework Foundation -framework Metal -o "$TMP/test"
"$TMP/test"
