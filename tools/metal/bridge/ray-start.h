// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
// What a program that traces rays starts behind. On Apple family 9 (M3, M4) the GPU was seen to stop in such programs, most often
// where an encoder had begun with other work, or where something very short had run right in front of the rays. Why is not known,
// and nothing here is proven to help: it only adds waiting, and leaves out nothing.
// Included by mtl4-cmd-state.h; mtl4-cmd-submit.h asks for it in front of each program. submit_lock is held.
//
// WINMAC_MTL4_RAY_START (0 unless set; default 6 on Apple family 9, off elsewhere):
//   0  nothing
//   5  rays are never the first work of an encoder, nor right behind a barrier that writes the caches back for memory with two
//      addresses: a program of one thread that writes one word goes ahead, and an ordinary barrier behind it
//   6  as 5, and an encoder that began with something else ends before the first of these programs
//   8  as 6, and what runs right in front of an encoder with rays traces rays itself or takes its time: a program of one thread
//      that runs some 100 us goes to the end of what 6 parts off, or into an encoder of its own behind a render pass
// WINMAC_MTL4_RAY_START_AFTER_ERROR (0 unless set; default 8 on Apple family 9): takes the place of the other from the first GPU
// error on, until the game is started again. It costs time on every frame, and most errors came after an earlier one.

static int rs_read(const char *name)
{
    const char *e = getenv(name);
    const int n = e ? atoi(e) : 0;
    return n == 5 || n == 6 || n == 8 ? n : 0;
}

static _Atomic int rs_error;          // the GPU has reported an error
static int rs_way(void)
{
    static int way = -1, later;
    if (way < 0) {
        way = rs_read("WINMAC_MTL4_RAY_START");
        later = way ? rs_read("WINMAC_MTL4_RAY_START_AFTER_ERROR") : 0;
        if (way) fprintf(stderr, "winmac_metal: WINMAC_MTL4_RAY_START=%d, and %d from the first GPU error on\n", way, later ? later : way);
    }
    return later && atomic_load_explicit(&rs_error, memory_order_relaxed) ? later : way;
}

static void rs_note_error(void)
{
    if (rs_way() && !atomic_exchange(&rs_error, 1))
        fprintf(stderr, "winmac_metal: a GPU error: programs that trace rays start as with WINMAC_MTL4_RAY_START=%d from here on\n", rs_way());
}

static int rs_own;                    // the open compute encoder began with a program that traces rays
static int rs_good;                   // the last encoder did, or ends with the program that takes its time

// Encodes the program of one word, or the one that takes its time. `usual`: the encoder's argument table. 0: there is none.
static int rs_step(id<MTL4ComputeCommandEncoder> ce, id<MTL4ArgumentTable> usual, int long_one) API_AVAILABLE(macos(26.0))
{
    static id<MTLComputePipelineState> made[2];
    static id<MTL4ArgumentTable> table;
    static id<MTLBuffer> word;
    static int asked;
    if (!asked) {
        asked = 1;
        NSError *e = nil;
        id<MTLLibrary> l = [device newLibraryWithSource:
            @"#include <metal_stdlib>\nusing namespace metal;\n"
             "kernel void ray_start(device uint *word [[buffer(0)]]) { word[0] = 1; }\n"
             "kernel void ray_start_long(device uint *word [[buffer(0)]]) {\n"
             "    uint x = word[1] | 1;\n"
             "    for (uint i = 0; i < 8192; i++) x = (x * 1664525u + 1013904223u) ^ (x >> 7);\n"
             "    word[1] = x;\n"
             "}\n" options:nil error:&e];
        static NSString *const names[2] = { @"ray_start", @"ray_start_long" };
        for (int i = 0; i < 2; i++) {
            id<MTLFunction> f = [l newFunctionWithName:names[i]];
            made[i] = f ? [device newComputePipelineStateWithFunction:f error:&e] : nil;
        }
        word = [device newBufferWithLength:256 options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked];
        table = (id<MTL4ArgumentTable>)mtl4_make_arg_table(1, 0, 0, NO);
        if (made[0] && made[1] && word && table) {
            make_resident(word);
            [table setAddress:word.gpuAddress atIndex:0];
        } else {
            table = nil;
            fprintf(stderr, "winmac_metal: WINMAC_MTL4_RAY_START: its programs did not build, so it is off: %s\n", e.localizedDescription.UTF8String ?: "?");
        }
    }
    if (!table) return 0;
    [ce setComputePipelineState:made[long_one != 0]];
    [ce setArgumentTable:table];
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [ce setArgumentTable:usual];
    return 1;
}
