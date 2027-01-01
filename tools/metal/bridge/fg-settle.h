// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
// WINMAC_METALFX_FG_SETTLE (fg-settle-source.h) on the Metal 4 presenter: the optical flow between the two real
// pictures, encoded before the projection it helps. Included by mtl4-fx.h; its caller holds submit_lock.
enum { FG_FLOW_LEVELS = 6, FG_FLOW_WIDE = 8, FG_FLOW_FINE = 4 };
enum { FG_BESIDE = 3 }; // steps of the projection that run beside the flow's
static id<MTLComputePipelineState> fg_flow_luma, fg_flow_search[3], fg_flow_median, fg_flow_widen, fg_flow_half, fg_flow_histo, fg_flow_histo_plain, fg_flow_differ, fg_flow_verdict, fg_flow_light, fg_flow_dim[2];
static id<MTLTexture> fg_flow_pic[2], fg_flow_level[2][FG_FLOW_LEVELS], fg_flow_vec[2][FG_FLOW_LEVELS];
static id<MTLBuffer> fg_flow_field, fg_flow_scene, fg_flow_bins, fg_flow_around;
static NSUInteger fg_flow_w, fg_flow_h, fg_flow_ow, fg_flow_oh, fg_flow_cells;
static BOOL fg_flow_failed;
static BOOL fg_flow_parallel;
static __weak id<MTLTexture> fg_flow_prev_tex;
static u64 fg_flow_prev_frame;
static BOOL fg_flow_prev_layered;
static BOOL fg_flow_prev_valid;
static _Atomic u64 fg_flow_fault_seq;
static u64 fg_flow_prev_fault_seq;
static u64 fg_flow_prev_logged_faults;
static uint32_t fg_flow_prev_qgen;
#define FG_FLOW_HAS_LUMA_REUSE 1
static u64 fg_flow_cur_frame;
static u64 fg_flow_cur_logged_faults;
static uint32_t fg_flow_cur_qgen;
static BOOL fg_flow_cur_armed;
__attribute__((unused)) static u64 fg_flow_luma_reuse_hits;

static void fg_flow_note_fault(void)
{
    atomic_fetch_add_explicit(&fg_flow_fault_seq, 1, memory_order_release);
}

static void fg_flow_begin_frame(u64 frame_id, u64 logged_faults, uint32_t qgen)
{
    fg_flow_cur_frame = frame_id;
    fg_flow_cur_logged_faults = logged_faults;
    fg_flow_cur_qgen = qgen;
    fg_flow_cur_armed = YES;
}

// `WINMAC_METALFX_FG_LUMA_REUSE=1` (off unless set): reuses the previous settled frame's
// half-size luma pyramid (`fg_flow_pic[0]` -> `fg_flow_pic[1]`) when `previous` is the exact
// `current` texture from `frame_id - 1` with no reset, cut, or fault. Exact.
static BOOL fg_flow_luma_reuse_on(void)
{
    static int on = -1;
    if (on < 0) {
        const char *e = getenv("WINMAC_METALFX_FG_LUMA_REUSE");
        on = (e && !strcmp(e, "1")) ? 1 : 0;
        if (on) fprintf(stderr, "winmac_metal: FG settle: reusing previous frame flow luma pyramid (WINMAC_METALFX_FG_LUMA_REUSE=1)\n");
    }
    return on != 0;
}

static void fg_flow_invalidate(void)
{
    fg_flow_prev_tex = nil;
    fg_flow_prev_frame = 0;
    fg_flow_prev_layered = NO;
    fg_flow_prev_valid = NO;
    fg_flow_cur_armed = NO;
}

// `WINMAC_METALFX_FG_FLOW_DIV=4` (2 unless set; not the same picture): the flow is looked for in pictures a quarter of the
// output's width in place of half. It only speaks where next to nothing moves and the two real pictures still disagree (smoke,
// a wire in front of the sky), for a reflection that drifts over a fast road (a scene without its HUD only), and for hard cuts.
static NSUInteger fg_flow_div(void)
{
    static NSUInteger div;
    if (!div) {
        const char *e = getenv("WINMAC_METALFX_FG_FLOW_DIV");
        div = e && !strcmp(e, "4") ? 4 : 2;
        if (div == 4) fprintf(stderr, "winmac_metal: FG settle: the flow in quarter size pictures (WINMAC_METALFX_FG_FLOW_DIV=4)\n");
    }
    return div;
}

// How many sizes it is looked for in, each half the one before. The coarsest reaches 8 of its pixels to every side: six in half
// size pictures 512 output pixels. In the quarter size ones three do: 128. Over a fast road wmSettle takes none over 64.
static int fg_flow_levels(void) { return fg_flow_div() == 4 ? 3 : FG_FLOW_LEVELS; }

static void fg_flow_release(void)
{
    fg_flow_invalidate();
    for (int i = 0; i < 2; i++) {
        if (fg_flow_pic[i]) defer_unresident(fg_flow_pic[i]);
        fg_flow_pic[i] = nil;
        for (int k = 0; k < FG_FLOW_LEVELS; k++) {
            if (fg_flow_vec[i][k]) defer_unresident(fg_flow_vec[i][k]);
            fg_flow_vec[i][k] = fg_flow_level[i][k] = nil;
        }
    }
    if (fg_flow_field) defer_unresident(fg_flow_field);
    if (fg_flow_scene) defer_unresident(fg_flow_scene);
    if (fg_flow_bins) defer_unresident(fg_flow_bins);
    if (fg_flow_around) defer_unresident(fg_flow_around);
    fg_flow_field = fg_flow_scene = fg_flow_bins = fg_flow_around = nil;
    fg_flow_w = fg_flow_h = fg_flow_cells = 0;
}

static id<MTLComputePipelineState> fg_flow_kernel(id<MTLLibrary> lib, NSString *name, int radius, bool top, bool finest)
{
    MTLFunctionConstantValues *v = [MTLFunctionConstantValues new];
    [v setConstantValue:&radius type:MTLDataTypeInt atIndex:0];
    [v setConstantValue:&top type:MTLDataTypeBool atIndex:1];
    [v setConstantValue:&finest type:MTLDataTypeBool atIndex:2];
    NSError *e = nil;
    id<MTLFunction> f = [lib newFunctionWithName:name constantValues:v error:&e];
    id<MTLComputePipelineState> p = f ? [device newComputePipelineStateWithFunction:f error:&e] : nil;
    if (!p) {
        fprintf(stderr, "winmac_metal: FG settle: %s: %s\n", name.UTF8String, e.localizedDescription.UTF8String ?: "not made");
        fg_flow_failed = YES;
    }
    return p;
}

// Programs once, textures for this output size and `cells` drawn pixels. NO: this and later pictures go without the step.
static BOOL fg_flow_init(NSUInteger outW, NSUInteger outH, NSUInteger cells)
{
    if (fg_flow_failed) return NO;
    if (!fg_flow_luma) {
        NSError *e = nil;
        // Measured on M5 Pro only. Keep the shader and its dispatch width together.
        fg_flow_parallel = [device supportsFamily:(MTLGPUFamily)1010] && ![device supportsFamily:(MTLGPUFamily)1011];
        NSString *source = fg_flow_parallel ? [@"#define FLOW_PARALLEL 1\n" stringByAppendingString:FG_FLOW_SOURCE] : FG_FLOW_SOURCE;
        id<MTLLibrary> lib = [device newLibraryWithSource:source options:nil error:&e];
        if (!lib) {
            fprintf(stderr, "winmac_metal: FG settle: flow: %s\n", e.localizedDescription.UTF8String ?: "not compiled");
            fg_flow_failed = YES;
            return NO;
        }
        fg_flow_search[0] = fg_flow_kernel(lib, @"search", FG_FLOW_WIDE, true, false);
        fg_flow_search[1] = fg_flow_kernel(lib, @"search", FG_FLOW_WIDE, false, false);
        fg_flow_search[2] = fg_flow_kernel(lib, @"search", FG_FLOW_FINE, false, true);
        fg_flow_median = fg_flow_kernel(lib, @"median9", 8, false, false);
        fg_flow_widen = fg_flow_kernel(lib, @"widen", 8, false, false);
        fg_flow_half = fg_flow_kernel(lib, @"half_time", 8, false, false);
        fg_flow_histo = fg_flow_kernel(lib, @"histo", 8, false, false);
        fg_flow_histo_plain = fg_flow_kernel(lib, @"histo_plain", 8, false, false);
        fg_flow_differ = fg_flow_kernel(lib, @"differ", 8, false, false);
        fg_flow_verdict = fg_flow_kernel(lib, @"verdict", 8, false, false);
        fg_flow_light = fg_flow_kernel(lib, @"light", 8, false, false);
        for (int i = 0; i < 2; i++) fg_flow_dim[i] = fg_flow_kernel(lib, @"dim", 8, i, false);
        fg_flow_luma = fg_flow_kernel(lib, @"luma", 8, false, false);
        if (fg_flow_failed) return NO;
    }
    NSUInteger w = outW / fg_flow_div(), h = outH / fg_flow_div();
    if (fg_flow_w == w && fg_flow_h == h && fg_flow_ow == outW && fg_flow_oh == outH && fg_flow_cells == cells) return YES;
    // Preserve the current frame's armed state across texture (re)allocation while
    // dropping any cached previous-frame pyramid from the old size.
    BOOL was_armed = fg_flow_cur_armed;
    fg_flow_release();
    fg_flow_cur_armed = was_armed;
    BOOL ok = YES;
    for (int i = 0; i < 2; i++) {
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:w height:h mipmapped:YES];
        d.mipmapLevelCount = (NSUInteger)fg_flow_levels();
        d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        d.storageMode = MTLStorageModePrivate;
        fg_flow_pic[i] = [device newTextureWithDescriptor:d];
        ok = ok && fg_flow_pic[i];
        if (fg_flow_pic[i]) make_resident(fg_flow_pic[i]);
        for (int k = 0; ok && k < fg_flow_levels(); k++) {
            fg_flow_level[i][k] = [fg_flow_pic[i] newTextureViewWithPixelFormat:MTLPixelFormatR8Unorm textureType:MTLTextureType2D
                                                                         levels:NSMakeRange(k, 1) slices:NSMakeRange(0, 1)];
            MTLTextureDescriptor *v = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Sint
                width:((w >> k) + 7) / 8 height:((h >> k) + 7) / 8 mipmapped:NO];
            v.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            v.storageMode = MTLStorageModePrivate;
            fg_flow_vec[i][k] = [device newTextureWithDescriptor:v];
            ok = fg_flow_level[i][k] && fg_flow_vec[i][k];
            if (fg_flow_vec[i][k]) make_resident(fg_flow_vec[i][k]);
        }
    }
    if (ok) {
        NSUInteger blocks = fg_flow_vec[0][0].width * fg_flow_vec[0][0].height;
        fg_flow_field = [device newBufferWithLength:blocks * 8 options:MTLResourceStorageModePrivate];
        fg_flow_scene = [device newBufferWithLength:256 + ((outW + 7) / 8) * ((outH + 7) / 8) * 16 options:MTLResourceStorageModePrivate];
        fg_flow_bins = [device newBufferWithLength:(18 * 256 + 4) * 4 options:MTLResourceStorageModePrivate];
        fg_flow_around = [device newBufferWithLength:cells * 16 options:MTLResourceStorageModePrivate];
        ok = fg_flow_field && fg_flow_scene && fg_flow_bins && fg_flow_around;
        if (fg_flow_around) make_resident(fg_flow_around);
        if (fg_flow_field) make_resident(fg_flow_field);
        if (fg_flow_scene) make_resident(fg_flow_scene);
        if (fg_flow_bins) make_resident(fg_flow_bins);
    }
    if (!ok) {
        fg_flow_release();
        fg_flow_failed = YES;
        fprintf(stderr, "winmac_metal: FG settle: no memory for the flow, going without it\n");
        return NO;
    }
    fg_flow_ow = outW;
    fg_flow_oh = outH;
    fg_flow_w = w;
    fg_flow_h = h;
    fg_flow_cells = cells;
    return YES;
}

// `beside`: the projection's steps, each needing the one before. They, the light, the dark edges and the check
// for a hard cut have nothing to do with the flow, so each runs in one of the flow's steps instead of after them: the same
// work with four waits fewer. A step sets all it needs and may leave the argument table as it likes.
static void fg_flow_encode(id<MTL4ComputeCommandEncoder> ce, id<MTL4ArgumentTable> at, id<MTLTexture> current, id<MTLTexture> previous,
                           id<MTLTexture> motion, u64 scale, u64 back, BOOL layered, BOOL can_reuse,
                           void (^const beside[FG_BESIDE])(void)) API_AVAILABLE(macos(26.0))
{
#define FLOW_SIZE(t) MTLSizeMake((t).width, (t).height, 1)
#define FLOW_THEN(a, b) [ce barrierAfterEncoderStages:(a) beforeEncoderStages:(b) visibilityOptions:MTL4VisibilityOptionDevice]
    MTLSize eight = MTLSizeMake(8, 8, 1), one = MTLSizeMake(1, 1, 1);
    BOOL armed = fg_flow_cur_armed;
    fg_flow_cur_armed = NO;
    u64 frame_id = fg_flow_cur_frame;
    u64 logged_faults = fg_flow_cur_logged_faults;
    uint32_t qgen = fg_flow_cur_qgen;
    u64 fault_seq = atomic_load_explicit(&fg_flow_fault_seq, memory_order_acquire);
    id<MTLTexture> prev_cached = fg_flow_prev_tex;
    BOOL reuse = armed && fg_flow_luma_reuse_on() && can_reuse && fg_flow_prev_valid
        && prev_cached != nil && prev_cached == previous
        && fg_flow_prev_frame && frame_id == fg_flow_prev_frame + 1
        && fg_flow_prev_layered == layered
        && fault_seq == fg_flow_prev_fault_seq
        && logged_faults == fg_flow_prev_logged_faults
        && qgen == fg_flow_prev_qgen;
    if (reuse) {
        fg_flow_luma_reuse_hits++;
        id<MTLTexture> tmp = fg_flow_pic[0];
        fg_flow_pic[0] = fg_flow_pic[1];
        fg_flow_pic[1] = tmp;
        for (int k = 0; k < FG_FLOW_LEVELS; k++) {
            id<MTLTexture> tl = fg_flow_level[0][k];
            fg_flow_level[0][k] = fg_flow_level[1][k];
            fg_flow_level[1][k] = tl;
        }
    }
    id<MTLTexture> pictures[2] = { current, previous };
    const int luma_count = reuse ? 1 : 2;
    [ce setComputePipelineState:fg_flow_luma];
    for (int i = 0; i < luma_count; i++) {
        [at setTexture:pictures[i].gpuResourceID atIndex:0];
        [at setTexture:fg_flow_level[i][0].gpuResourceID atIndex:1];
        [ce dispatchThreads:FLOW_SIZE(fg_flow_level[i][0]) threadsPerThreadgroup:eight];
    }
    beside[0]();
    [ce setComputePipelineState:fg_flow_light]; // behind the scene check's place in its buffer
    [at setTexture:current.gpuResourceID atIndex:0];
    [at setTexture:previous.gpuResourceID atIndex:1];
    [at setAddress:fg_flow_scene.gpuAddress atIndex:0];
    [ce dispatchThreads:MTLSizeMake((current.width + 7) / 8, (current.height + 7) / 8, 1) threadsPerThreadgroup:eight];
    [ce setComputePipelineState:fg_flow_dim[layered]]; // the pictures as for the light
    [at setTexture:motion.gpuResourceID atIndex:2];
    [at setAddress:scale atIndex:1];
    [ce dispatchThreadgroups:one threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
    FLOW_THEN(MTLStageDispatch, MTLStageBlit | MTLStageDispatch);
    for (int i = 0; i < luma_count; i++) [ce generateMipmapsForTexture:fg_flow_pic[i]];
    [ce fillBuffer:fg_flow_field range:NSMakeRange(0, fg_flow_field.length) value:0];
    [ce fillBuffer:fg_flow_bins range:NSMakeRange(0, fg_flow_bins.length) value:0];
    FLOW_THEN(MTLStageBlit, MTLStageDispatch);
    const int coarsest = fg_flow_levels() - 1;
    for (int k = coarsest; k >= 0; k--) {
        int which = k == coarsest ? 0 : k ? 1 : 2, side = 8 + 2 * (k ? FG_FLOW_WIDE : FG_FLOW_FINE);
        [ce setComputePipelineState:fg_flow_search[which]];
        [at setTexture:fg_flow_level[0][k].gpuResourceID atIndex:0];
        [at setTexture:fg_flow_level[1][k].gpuResourceID atIndex:1];
        [at setTexture:fg_flow_vec[0][k].gpuResourceID atIndex:2];
        [at setTexture:fg_flow_vec[1][k].gpuResourceID atIndex:3];
        [ce setThreadgroupMemoryLength:128 atIndex:0];
        [ce setThreadgroupMemoryLength:(NSUInteger)(side * side * 2 + 15) & ~(NSUInteger)15 atIndex:1];
        [ce setThreadgroupMemoryLength:16 atIndex:2];
        [ce dispatchThreadgroups:FLOW_SIZE(fg_flow_vec[1][k]) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        if (k == 1) { // few threads that take long: beside one of the two long searches
            [ce setComputePipelineState:fg_flow_differ];
            [at setAddress:fg_flow_bins.gpuAddress atIndex:0];
            [at setAddress:fg_flow_scene.gpuAddress atIndex:1];
            [ce dispatchThreadgroups:MTLSizeMake(27, 1, 1) threadsPerThreadgroup:fg_flow_parallel ? MTLSizeMake(64, 1, 1) : one];
        }
        if (!which) {
            beside[1]();
            [ce setComputePipelineState:layered ? fg_flow_histo_plain : fg_flow_histo];
            [at setTexture:fg_flow_level[0][1].gpuResourceID atIndex:0];
            [at setTexture:fg_flow_level[1][1].gpuResourceID atIndex:1];
            [at setAddress:fg_flow_bins.gpuAddress atIndex:0];
            if (!layered) {
                [at setTexture:motion.gpuResourceID atIndex:2];
                [at setAddress:scale atIndex:1];
                [at setAddress:fg_flow_scene.gpuAddress atIndex:2]; // fitted edge darkening from dim
            }
            [ce dispatchThreads:FLOW_SIZE(fg_flow_level[0][1]) threadsPerThreadgroup:eight];
        }
        FLOW_THEN(MTLStageDispatch, MTLStageDispatch);
        [ce setComputePipelineState:fg_flow_median];
        [at setTexture:fg_flow_vec[1][k].gpuResourceID atIndex:0];
        [at setTexture:fg_flow_vec[0][k].gpuResourceID atIndex:1];
        [ce dispatchThreads:FLOW_SIZE(fg_flow_vec[0][k]) threadsPerThreadgroup:eight];
        if (!which) {
            beside[2]();
        }
        FLOW_THEN(MTLStageDispatch, MTLStageDispatch);
        if (!k) break;
        [ce setComputePipelineState:fg_flow_widen];
        [at setTexture:fg_flow_vec[0][k].gpuResourceID atIndex:0];
        [at setTexture:fg_flow_vec[0][k - 1].gpuResourceID atIndex:1];
        [at setTexture:fg_flow_level[0][k - 1].gpuResourceID atIndex:2];
        [at setTexture:fg_flow_level[1][k - 1].gpuResourceID atIndex:3];
        [ce dispatchThreads:FLOW_SIZE(fg_flow_vec[0][k - 1]) threadsPerThreadgroup:eight];
        FLOW_THEN(MTLStageDispatch, MTLStageDispatch);
    }
    [ce setComputePipelineState:fg_flow_verdict];
    [at setAddress:fg_flow_scene.gpuAddress atIndex:0];
    [ce dispatchThreads:one threadsPerThreadgroup:one];
    [ce setComputePipelineState:fg_flow_half];
    [at setTexture:fg_flow_vec[0][0].gpuResourceID atIndex:0];
    [at setTexture:fg_flow_pic[0].gpuResourceID atIndex:1];
    [at setTexture:fg_flow_pic[1].gpuResourceID atIndex:2];
    [at setAddress:fg_flow_field.gpuAddress atIndex:0];
    [at setAddress:back atIndex:1];
    [ce dispatchThreads:FLOW_SIZE(fg_flow_vec[0][0]) threadsPerThreadgroup:eight];
    FLOW_THEN(MTLStageDispatch, MTLStageDispatch);
    if (armed) {
        fg_flow_prev_tex = current;
        fg_flow_prev_frame = frame_id;
        fg_flow_prev_layered = layered;
        fg_flow_prev_fault_seq = fault_seq;
        fg_flow_prev_logged_faults = logged_faults;
        fg_flow_prev_qgen = qgen;
        fg_flow_prev_valid = YES;
    } else {
        fg_flow_invalidate();
    }
#undef FLOW_SIZE
#undef FLOW_THEN
}

// The same flow's field at another time between the two pictures. The caller has the field's readers done.
static void fg_flow_field_at(id<MTL4ComputeCommandEncoder> ce, id<MTL4ArgumentTable> at, u64 back) API_AVAILABLE(macos(26.0))
{
    [ce fillBuffer:fg_flow_field range:NSMakeRange(0, fg_flow_field.length) value:0];
    [ce barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    [ce setComputePipelineState:fg_flow_half];
    [at setTexture:fg_flow_vec[0][0].gpuResourceID atIndex:0];
    [at setTexture:fg_flow_pic[0].gpuResourceID atIndex:1];
    [at setTexture:fg_flow_pic[1].gpuResourceID atIndex:2];
    [at setAddress:fg_flow_field.gpuAddress atIndex:0];
    [at setAddress:back atIndex:1];
    [ce dispatchThreads:MTLSizeMake(fg_flow_vec[0][0].width, fg_flow_vec[0][0].height, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
    [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
}

// Whether the next made picture is this step's.
static BOOL fg_settle_now(void)
{
    int mode = fg_settle_mode();
    if (!mode || fg_flow_failed || fg_project_failed || !fg_settle_pso) return NO;
    return mode == 1 || (now_ns() / 8000000000ull) % 2 == 0;
}
