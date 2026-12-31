// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
// WINMAC_MTL4_RT_QUEUE=1: ray tracing structures are built on a Metal 4 queue of their own, in command buffers of their own
// ("blocks"), beside work of the main queue that needs no structure. Off unless set; play-main-mac.sh sets it with hardware
// rays, on every Apple family. Included by mtl4-cmd-state.h; used by mtl4-cmd-submit.h, under submit_lock unless said otherwise.
//
//   main queue   ... skinning, copies of positions | work that needs no structure ...  | waits for the block | first ray program
//   ray queue                                      | waits for all that is in front    | block |
//
// Order. An MTLFence holds within one queue only, so the queues follow each other by shared events, through the gate
// (queue-gate.h). A block begins when everything the main queue got before it is done, so all it reads is there. Behind a
// block the main queue goes on only with commands that are known not to touch what the block reads or writes (rq_judge).
// Whatever is not known waits for the block. No fence or barrier of the main queue is left out for any of this.
//
// What a block reads. A bottom level is built from the layer's own copy of its triangles (K_RT_POSITIONS: 36 bytes a triangle,
// no index), never from title memory, which the title may write again while the block runs. A structure built from the copy is
// updated from the copy as well, for Metal wants the same layout; one without a copy is built on the main queue as before.
//
// Completion. A submission counts as finished when its blocks are too: its number wakes the title and frees memory.
//
// Loss. If a block ends with an error or never ends, nothing it should have built may be traced: a ray in a structure that was
// never built can hang the GPU. The main queue is held back in the gate until Metal reported the block without an error. If
// that does not come, every top level is built anew with no instance in it, on a queue made for that, before the main queue goes
// on, and until the title is started again structures are not built any more: rays hit nothing (rq_recover). If even that
// fails, nothing is handed to the GPU any more. mtl4-lifeline.h looks after the main queue as before; where it gives that queue
// up it asks here what becomes of the blocks (rq_main_given_up).
//   For that to hold, no command buffer of the main queue that is still held back may build or update a structure: it would do so
// on top of one that was never built. So as long as a block has not been reported, structures are built in blocks only, also where
// that wins nothing (rq_quiet). Of those that read title memory the main queue waits for the end at once (rq_out.tight).

enum { RQ_RING = 32, RQ_TOPS = 128, RQ_READS = 512, RQ_WRITES = 256, RQ_TABLE = 4096, RQ_BUILDS = 128, RQ_LEAST = 4 };
enum { RQ_RUNS, RQ_FAILS, RQ_GONE };
static const u64 RQ_STALL_NS = 1500000000ull; // after a GPU error a block that does not end for so long never will

static int rq_ready;                  // the ray queue is there
static _Atomic int rq_state;          // goes up only
static _Atomic int rq_error;          // a block ended with an error
static id<MTLFence> rq_fence;         // block after block
static id<MTLBuffer> rq_zeros;        // no instances
static __strong id rq_alloc[RQ_RING], rq_cb[RQ_RING];
static dispatch_semaphore_t rq_sem[RQ_RING];
static dispatch_queue_t rq_reports;   // where Metal reports the blocks
static u64 rq_ring;

static u64 rq_n_blocks, rq_n_joins[5], rq_n_copied, rq_n_title, rq_n_left, rq_n_busy, rq_n_not_worth, rq_n_answers, rq_n_tight, rq_n_settled;
static _Atomic u64 rq_gpu_ns, rq_n_late;

static int rq_asked(void)
{
    static int on = -1;
    if (on < 0) {
        const char *e = getenv("WINMAC_MTL4_RT_QUEUE"), *rt = getenv("WINMAC_METAL_RT");
        on = e && !strcmp(e, "1") && rt && rt[0] && strcmp(rt, "0");
    }
    return on;
}

// --- Which programs trace rays ---

static __thread int rq_plain_program;    // what this thread converted last traces no rays
static _Atomic int rq_draws_trace;       // a program that draws traces rays, or nothing is known of it: passes wait for blocks
static const char rq_plain_key = 0;      // associated object of a compute pipeline that traces no rays
static int rs_way(void);                 // ray-start.h

// The converter's reflection of a program, nil without one.
static void rq_program(NSString *json)
{
    rq_plain_program = json && [json containsString:@"\"UsesRayQuery\":false"] && ![json containsString:@"\"UsesTraceRay\":true"];
    if (!rq_plain_program && !(json && [json containsString:@"\"ShaderType\":\"Compute\""])) atomic_store(&rq_draws_trace, 1);
}

static void rq_pipeline(id pipeline)
{
    if (rq_plain_program && pipeline) objc_setAssociatedObject(pipeline, &rq_plain_key, @1, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    rq_plain_program = 0;
}

// 0 for one of which nothing is known.
static int rq_is_plain(u64 pipe) { return pipe && objc_getAssociatedObject(OBJ(pipe), &rq_plain_key) != nil; }

// --- Top levels that a ray may meet ---

@interface WinMacRayTop : NSObject {
@public
    id<MTLAccelerationStructure> top;
    u64 most, usage;
}
@end
@implementation WinMacRayTop
@end

// Every top level that was built and not released, by handle. Written under rq_tops_lock; read without it by rq_top_forget.
static struct { _Atomic u64 handle; u64 most, usage; } rq_tops[RQ_TOPS];
static _Atomic int rq_tops_n;         // places ever used
static _Atomic int rq_tops_missed;    // one had no place: nobody could empty it, so there are no more blocks
static os_unfair_lock rq_tops_lock = OS_UNFAIR_LOCK_INIT;

static void rq_top_note(u64 handle, u64 most, u64 usage)
{
    os_unfair_lock_lock(&rq_tops_lock);
    int at = -1, n = atomic_load(&rq_tops_n);
    for (int i = 0; i < n; i++) {
        const u64 h = atomic_load(&rq_tops[i].handle);
        if (h == handle) { at = i; break; }
        if (!h && at < 0) at = i;
    }
    if (at < 0 && n < RQ_TOPS) { at = n; atomic_store(&rq_tops_n, n + 1); }
    if (at >= 0) {
        rq_tops[at].most = most;
        rq_tops[at].usage = usage;
        atomic_store(&rq_tops[at].handle, handle);
    } else {
        atomic_store(&rq_tops_missed, 1);
    }
    os_unfair_lock_unlock(&rq_tops_lock);
}

static int rq_top_known(u64 handle)
{
    for (int i = 0, n = atomic_load(&rq_tops_n); i < n; i++) if (atomic_load(&rq_tops[i].handle) == handle) return 1;
    return 0;
}

// Before any handle is released. On any thread.
static void rq_top_forget(u64 handle)
{
    if (!handle || !rq_top_known(handle)) return;
    os_unfair_lock_lock(&rq_tops_lock);
    for (int i = 0, n = atomic_load(&rq_tops_n); i < n; i++)
        if (atomic_load(&rq_tops[i].handle) == handle) atomic_store(&rq_tops[i].handle, 0);
    os_unfair_lock_unlock(&rq_tops_lock);
}

static NSMutableArray<WinMacRayTop *> *rq_tops_all(void)
{
    NSMutableArray *all = [NSMutableArray new];
    os_unfair_lock_lock(&rq_tops_lock);
    for (int i = 0, n = atomic_load(&rq_tops_n); i < n; i++) {
        const u64 h = atomic_load(&rq_tops[i].handle);
        if (!h) continue;
        WinMacRayTop *t = [WinMacRayTop new];
        t->top = OBJ(h);
        t->most = rq_tops[i].most;
        t->usage = rq_tops[i].usage;
        [all addObject:t];
    }
    os_unfair_lock_unlock(&rq_tops_lock);
    return all;
}

// --- A submission and its blocks ---

// What the end of a submission waits for: its last command buffer on the main queue and each of its blocks.
@interface WinMacRaySub : NSObject {
@public
    _Atomic int left;
    u64 serial;                       // set before the main queue's part can end
    NSMutableArray<id<MTLAllocation>> *memory; // scratch that is in no pool
}
@end
@implementation WinMacRaySub
@end

static WinMacRaySub *rq_sub_new(void)
{
    WinMacRaySub *s = [WinMacRaySub new];
    atomic_store(&s->left, 1);
    return s;
}

static void rq_sub_keep(WinMacRaySub *s, id<MTLAllocation> memory)
{
    if (!s->memory) s->memory = [NSMutableArray new];
    [s->memory addObject:memory];
}

static void rq_sub_part_done(WinMacRaySub *s, int main_part)
{
    if (atomic_fetch_sub(&s->left, 1) != 1) { if (main_part) atomic_fetch_add(&rq_n_late, 1); return; }
    for (id<MTLAllocation> a in s->memory) unresident(a);
    mtl4_comp_mark(s->serial);
}

// Blocks by number, until they are over. `over` is called once: by Metal's report, or when the block is given up (gone: its
// queue may still be at it, so its slot stays taken).
static struct { u64 number, since; void (^over)(int gone); } rq_blocks[64];
static os_unfair_lock rq_lock = OS_UNFAIR_LOCK_INIT; // for these, and while a step goes to the ray queue
static u64 rq_got;                    // the last block the ray queue has got
static u64 rq_told;                   // the last submission whose end the ray queue is to tell; as rq_got under rq_lock
static _Atomic u64 rq_got_n, rq_reported_n;

static void rq_over(u64 number, int gone)
{
    void (^over)(int) = nil;
    os_unfair_lock_lock(&rq_lock);
    if (rq_blocks[number % 64].number == number) {
        over = rq_blocks[number % 64].over;
        rq_blocks[number % 64].over = nil;
        rq_blocks[number % 64].number = 0;
    }
    os_unfair_lock_unlock(&rq_lock);
    if (over) over(gone);
}

// --- When a block is lost ---

static pthread_mutex_t rq_mend = PTHREAD_MUTEX_INITIALIZER; // one thread at a time; nobody holds it while waiting for a row
static NSMutableArray *rq_kept;       // what the queue that was given up may still use

// Builds these top levels with no instance on a queue of its own and waits for that. rq_mend is held. 0: it did not work.
static int rq_empty(NSArray<WinMacRayTop *> *tops) API_AVAILABLE(macos(26.0))
{
    static id<MTL4CommandQueue> spare;
    static id<MTLResidencySet> room;
    static id<MTLBuffer> scratch;
    if (!spare) {
        MTLResidencySetDescriptor *d = [MTLResidencySetDescriptor new];
        room = [device newResidencySetWithDescriptor:d error:nil];
        spare = [device newMTL4CommandQueue];
        if (!spare || !room) { spare = nil; return 0; }
        [spare addResidencySet:room];
        if (residency && !detach_on()) [spare addResidencySet:residency];
    }
    u64 need = 65536;
    for (WinMacRayTop *t in tops) {
        const MTLAccelerationStructureSizes s = [device accelerationStructureSizesWithDescriptor:rt_top(0, 0, 0, 0, t->most, t->usage)];
        if (s.accelerationStructureSize > t->top.size) return 0; // cannot be: it was built with these
        if (s.buildScratchBufferSize > need) need = s.buildScratchBufferSize;
    }
    if (scratch.length < need) {
        scratch = [device newBufferWithLength:(NSUInteger)((need + 65535) & ~65535ull)
                                      options:MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked];
        if (!scratch) return 0;
        [room addAllocation:scratch];
    }
    for (WinMacRayTop *t in tops) [room addAllocation:t->top];
    [room addAllocation:rq_zeros];
    [room commit];
    [room requestResidency];
    id<MTL4CommandAllocator> alloc = [device newCommandAllocator];
    id<MTL4CommandBuffer> cb = [device newCommandBuffer];
    if (!alloc || !cb) return 0;
    [cb beginCommandBufferWithAllocator:alloc];
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    if (!ce) { [cb endCommandBuffer]; return 0; }
    const u64 zeros = (u64)(uintptr_t)(__bridge void *)rq_zeros;
    for (WinMacRayTop *t in tops) { // one after the other: they share the scratch
        [ce barrierAfterEncoderStages:MTLStageAccelerationStructure beforeEncoderStages:MTLStageAccelerationStructure
                    visibilityOptions:MTL4VisibilityOptionDevice];
        [ce buildAccelerationStructure:t->top descriptor:rt_top4(zeros, 0, zeros, 0, t->most, t->usage & 0xff)
                         scratchBuffer:MTL4BufferRangeMake(scratch.gpuAddress, scratch.length)];
    }
    [ce fillBuffer:scratch range:NSMakeRange(0, 256) value:0]; // so that there is work without any top level too
    [ce endEncoding];
    [cb endCommandBuffer];
    __block _Atomic int well = 0;
    dispatch_semaphore_t over = dispatch_semaphore_create(0);
    MTL4CommitOptions *options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
        (void)alloc; (void)cb; (void)tops;
        atomic_store(&well, fb.error == nil);
        dispatch_semaphore_signal(over);
    }];
    [spare commit:&cb count:1 options:options];
    if (dispatch_semaphore_wait(over, dispatch_time(DISPATCH_TIME_NOW, 2000000000ll))) return 0;
    return atomic_load(&well);
}

// No way to make sure that nothing unbuilt is traced: nothing goes to the GPU any more. rq_mend is held.
static void rq_end(const char *why)
{
    fprintf(stderr, "winmac_metal: mtl4 ray queue: %s; nothing more is sent to the GPU\n", why);
    atomic_store(&m4q_ended, 1);
    atomic_store(&qg_dead, 1);
    atomic_store(&mtl4_gpu_halted, 1);
    mtl4_wake_all_waiters();
}

// Blocks are lost. Afterwards every top level is empty and the blocks count as over. Any thread but Metal's own.
static void rq_recover(const char *why)
{
    if (@available(macOS 26.0, *)) {
        pthread_mutex_lock(&rq_mend);
        if (atomic_load(&rq_state) == RQ_GONE || atomic_load(&qg_dead)) { pthread_mutex_unlock(&rq_mend); return; }
        const u64 from = now_ns();
        os_unfair_lock_lock(&rq_lock);
        atomic_store(&rq_state, RQ_FAILS); // from here on the ray queue gets nothing
        const u64 got = rq_got;
        os_unfair_lock_unlock(&rq_lock);
        // Others of its blocks may be running, and write what is emptied here.
        while (atomic_load(&rq_reported_n) != atomic_load(&rq_got_n) && now_ns() - from < RQ_STALL_NS) usleep(500);
        const u64 open = atomic_load(&rq_got_n) - atomic_load(&rq_reported_n);
        NSArray *tops = rq_tops_all();
        if (atomic_load(&rq_tops_missed)) rq_end("a lost block, and more top levels than it can empty");
        else if (!rq_empty(tops)) rq_end("a lost block, and the top levels could not be emptied");
        else {
            if (!rq_kept) rq_kept = [NSMutableArray new];
            [rq_kept addObject:mtl4_ray_queue];
            const u64 first = got > 63 ? got - 63 : 1;
            for (u64 n = first; n <= got; n++) rq_over(n, 1);
            atomic_store(&rq_state, RQ_GONE);
            qg_catch_up(QG_RAYS, got);
            qg_raise(event, rq_told); // the main queue was through with it, and its blocks are over now
            fprintf(stderr, "winmac_metal: mtl4 ray queue given up at block %llu: %s; %llu of its blocks never reported, %lu top levels "
                    "emptied in %.0f ms. Rays hit nothing until the game is started again\n",
                    got, why, open, (unsigned long)tops.count, (now_ns() - from) / 1e6);
        }
        pthread_mutex_unlock(&rq_mend);
    }
}

// WINMAC_MTL4_TEST_RAY_QUEUE=<block>[:error] (tests only): from this block on the ray queue is not given anything, as if macOS
// began nothing more of it, or the block counts as ended with an error.
static u64 rq_test_from;
static int rq_test_error;

// The main queue's row waits for block `number`. 1: look again at once.
static int rq_watch(u64 number, u64 now)
{
    (void)number;
    if (atomic_load(&rq_error)) { rq_recover("a block ended with an error"); return 1; }
    u64 oldest = 0, since = 0;
    os_unfair_lock_lock(&rq_lock);
    for (int i = 0; i < 64; i++)
        if (rq_blocks[i].number && rq_blocks[i].since && (!oldest || rq_blocks[i].number < oldest)) { oldest = rq_blocks[i].number; since = rq_blocks[i].since; }
    os_unfair_lock_unlock(&rq_lock);
    if (!oldest) return 0; // the ray queue's row waits itself, and not for ever
    const int suspect = (atomic_load(&mtl4_fault_logged) || rq_test_from)
        && atomic_load(&qg_sides[QG_MAIN].back) >= atomic_load(&qg_sides[QG_MAIN].handed);
    if (now <= since || now - since < (suspect ? RQ_STALL_NS : QG_LONG_NS)) return 0;
    rq_recover("a block does not end");
    return 1;
}

static void rq_overdue(void) { rq_recover("the main queue does not come to a block"); }

// Every step of the ray queue, in its order. 0: the queue is to get it.
static int rq_instead(const struct qg_step *s)
{
    int kept = 0;
    os_unfair_lock_lock(&rq_lock);
    if (atomic_load(&rq_state) == RQ_RUNS) {
        if (s->kind == QG_HAND) {
            rq_got = s->own;
            atomic_fetch_add(&rq_got_n, 1);
            if (rq_blocks[s->own % 64].number == s->own) rq_blocks[s->own % 64].since = now_ns();
        }
        if (s->kind == QG_TELL && s->event == event && s->value > rq_told) rq_told = s->value;
        if (rq_test_from && rq_got >= rq_test_from && s->kind != QG_WAIT) {
            kept = 1;
            if (rq_test_error && s->kind == QG_HAND) atomic_store(&rq_error, 1);
        }
        if (!kept) qg_do(s); // inside the lock: a block is either given, and lost with its queue, or left out
        os_unfair_lock_unlock(&rq_lock);
        return 1;
    }
    os_unfair_lock_unlock(&rq_lock);
    rq_recover("steps are left"); // or wait for the thread that is at it
    if (s->kind == QG_TELL) { // in the order of the row: what it says is true once all in front of it was dealt with
        qg_raise(s->event, s->value);
    } else if (s->kind == QG_HAND) {
        // Never handed over. What it should have built is empty instead; the main queue is through with all in front of it.
        pthread_mutex_lock(&rq_mend);
        if (!atomic_load(&qg_dead) && !rq_empty(s->tops)) rq_end("the top levels of a block that was left out could not be emptied");
        pthread_mutex_unlock(&rq_mend);
        if (!atomic_load(&qg_dead)) {
            rq_over(s->own, 0);
            qg_catch_up(QG_RAYS, s->own);
        }
    }
    return 1;
}

// mtl4-lifeline.h gives the main queue up, submit_lock held: what it had is lost, the copies the next blocks read among it.
static void rq_main_given_up(void)
{
    if (!qg_on) return;
    // It may only be slow: what it still does is not to meet what is emptied.
    for (int i = 0; i < 1000 && atomic_load(&qg_sides[QG_MAIN].back) < qg_sides[QG_MAIN].given; i++) usleep(1000);
    if (rq_ready && atomic_load(&qg_sides[QG_RAYS].back) < qg_sides[QG_RAYS].given) rq_recover("the main queue was given up");
    qg_catch_up(QG_MAIN, qg_sides[QG_MAIN].given);
}

// --- What the blocks touch that the main queue has not waited for ---

struct rq_range { u64 from, to; };
static struct {
    u64 open;                         // the last of these blocks, 0: none
    int full;                         // more places than fit
    int tight;                        // one reads title memory: everything waits for it
    int reads, writes;
    struct rq_range r[RQ_READS], w[RQ_WRITES];
} rq_out;

static void rq_out_clear(void) { rq_out.open = 0; rq_out.full = rq_out.tight = rq_out.reads = rq_out.writes = 0; }

// The same memory can have two buffers, but the CPU sees it in one place.
static u64 rq_place(u64 handle, u64 offset)
{
    __unsafe_unretained id<MTLBuffer> b = OBJ(handle);
    const u64 cpu = b.storageMode == MTLStorageModePrivate ? 0 : (u64)(uintptr_t)b.contents;
    return (cpu ? cpu : b.gpuAddress) + offset;
}

static void rq_note(struct rq_range *list, int *n, int most, u64 from, u64 len)
{
    if (!len || rq_out.full) return;
    if (*n && list[*n - 1].to == from) { list[*n - 1].to += len; return; }
    if (*n == most) { rq_out.full = 1; return; }
    list[(*n)++] = (struct rq_range){ from, from + len };
}
static void rq_reads(u64 handle, u64 offset, u64 len) { rq_note(rq_out.r, &rq_out.reads, RQ_READS, rq_place(handle, offset), len); }
static void rq_writes(u64 handle, u64 offset, u64 len) { rq_note(rq_out.w, &rq_out.writes, RQ_WRITES, rq_place(handle, offset), len); }

static int rq_meets(const struct rq_range *list, int n, u64 from, u64 to)
{
    for (int i = 0; i < n; i++) if (from < list[i].to && list[i].from < to) return 1;
    return 0;
}

// Whether a command of the main queue that reads (or writes) this has to wait for the blocks. len ~0: to the buffer's end.
static int rq_clash(u64 handle, u64 offset, u64 len, int write)
{
    if (!handle || !len) return 0;
    if (rq_out.full) return 1;
    if (!rq_out.writes && !(write && rq_out.reads)) return 0;
    if (len == ~0ull) {
        const u64 all = ((id<MTLBuffer>)OBJ(handle)).length;
        if (offset >= all) return 0;
        len = all - offset;
    }
    const u64 from = rq_place(handle, offset);
    return rq_meets(rq_out.w, rq_out.writes, from, from + len) || (write && rq_meets(rq_out.r, rq_out.reads, from, from + len));
}

// --- Bottom levels from the copies of their positions ---

static const char rq_form_key = 0;    // associated object of a structure built from a copy: the scratch bytes its refit takes
static u64 rq_form(u64 handle)        // 0: built from title memory
{
    NSNumber *n = objc_getAssociatedObject(OBJ(handle), &rq_form_key);
    return n ? n.unsignedLongLongValue + 1 : 0;
}
static void rq_form_set(u64 handle, u64 form)
{
    if (rq_form(handle) != form)
        objc_setAssociatedObject(OBJ(handle), &rq_form_key, form ? @(form - 1) : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// The copies of the call in work, by the words of their geometry.
static struct { u64 at; uint32_t call; } rq_table[RQ_TABLE];
static uint32_t rq_call;

static uint32_t rq_slot(const u64 *g)
{
    u64 x = g[0] ^ g[1] * 0x9e3779b97f4a7c15ull ^ g[4] * 0xc2b2ae3d27d4eb4full ^ g[5] * 0x165667b19e3779f9ull ^ g[7] << 40;
    x ^= x >> 29;
    x *= 0xbf58476d1ce4e5b9ull;
    return (uint32_t)(x >> 40) & (RQ_TABLE - 1);
}

// Fills the table with the copies in [from, to) of the stream. 0: none, or too many.
static int rq_collect(const u64 *w, u64 from, u64 to)
{
    int n = 0;
    rq_call++;
    if (!rt_positions_pipeline()) return 0;
    for (u64 i = from; i < to;) {
        const u64 kind = w[i] & 0xffff, len = (w[i] >> 16) & 0xffff, *o = w + i + 1;
        if (!len) return 0;
        if (kind == K_RT_POSITIONS && len == 7 + RT_GEOMETRY_WORDS && o[0] && o[4] && o[6] && o[6 + 7]) {
            if (++n > RQ_TABLE / 2) return 0;
            uint32_t p = rq_slot(o + 6);
            while (rq_table[p].call == rq_call && memcmp(w + rq_table[p].at + 7, o + 6, RT_GEOMETRY_WORDS * 8)) p = (p + 1) & (RQ_TABLE - 1);
            rq_table[p].at = i;
            rq_table[p].call = rq_call;
        }
        i += len;
    }
    return n;
}

static const u64 *rq_find(const u64 *w, const u64 *g)
{
    for (uint32_t p = rq_slot(g); rq_table[p].call == rq_call; p = (p + 1) & (RQ_TABLE - 1))
        if (!memcmp(w + rq_table[p].at + 7, g, RT_GEOMETRY_WORDS * 8)) return w + rq_table[p].at + 1;
    return NULL;
}

// The MTLAttributeFormats the copying kernel reads (vertex_at); any other gives zeros there.
static int rq_format(u64 format)
{
    switch (format) {
    case 7: case 9: case 10: case 12: case 19: case 21: case 22: case 24: case 25: case 27: case 30: case 41: return 1;
    }
    return 0;
}

// --- One submission ---

// Where a command goes: the main queue; a block; the main queue once it waited for the blocks; nowhere; not known before all
// blocks are reported (rq_settle), then ask again.
enum { RQ_MAIN, RQ_BLOCK, RQ_JOIN, RQ_SKIP, RQ_SETTLE };
enum { RQ_JOIN_RAYS, RQ_JOIN_PLACE, RQ_JOIN_BUILD, RQ_JOIN_POSITIONS, RQ_JOIN_OTHER };

struct rq_turn {
    int runs, lost;                   // blocks can be made; they were lost, so nothing is built
    int dirty;                        // the main queue's open command buffer may hold something
    int why;                          // the last RQ_JOIN
    int here;                         // the command in work cannot have a block
    u64 copies_at;                    // place + 1 of the first copy of positions of the call in work
    int built, table;                 // a build came after it; the table holds its copies (-1: there are none)
    u64 looked_to; int worth;         // rq_worth's answer holds up to here
    u64 *words; u64 words_n;          // the geometry of a bottom level from the copy
    // The open block.
    __strong id cb, ce;
    int reads_title;
    int slot, builds, bar, n, bottoms, tops;
    NSUInteger dirty_stages;          // MTLStages
    u64 after;                        // the main queue's command buffer it follows
    __strong NSMutableArray *built_tops, *keep;
    u64 dst[256], src[256], from[256], to[256]; // since the last barrier: written, copied from, scratch
    u64 lists[64]; int lists_n;       // the buffers its top levels read their instances from
};
static struct rq_turn rq_now;

static void rq_begin_turn(struct rq_turn *t)
{
    t->runs = rq_ready && atomic_load(&rq_state) == RQ_RUNS;
    t->lost = rq_ready && !t->runs;
    t->dirty = 0;
    t->copies_at = 0;
    t->built = t->table = 0;
    t->looked_to = 0;
    t->here = 0;
}

// No block can be lost any more: all of them were reported, without an error.
static int rq_quiet(void)
{
    return atomic_load(&qg_sides[QG_RAYS].back) >= qg_sides[QG_RAYS].given && !atomic_load(&rq_error)
        && atomic_load(&rq_state) == RQ_RUNS;
}

// Waits on the CPU until that is so, or until they are lost. Only where there is no room for another block. submit_lock is held;
// what the blocks wait for was handed over before them, and rq_watch ends a wait that is in vain.
static void rq_settle(void)
{
    const u64 number = qg_sides[QG_RAYS].given;
    struct qg_clock clock = { 0 };
    rq_n_settled++;
    while (!rq_quiet() && atomic_load(&rq_state) == RQ_RUNS && !atomic_load(&qg_dead) && !atomic_load(&mtl4_gpu_halted))
        if (!rq_watch(number, qg_time(&clock))) usleep(100);
}

// A bottom level: from the copies if each geometry has one and the structure and the scratch have the room. RQ_BLOCK: *g has
// its words and *need its scratch. RQ_JOIN: from title memory. RQ_SKIP: it keeps the shape it has.
static int rq_bottom(struct rq_turn *t, const u64 *w, u64 at, u64 room, const u64 **g, u64 *need) API_AVAILABLE(macos(26.0))
{
    const u64 *o = w + at + 1, n = o[3];
    const int refit = (o[1] & 0x100) != 0;
    const u64 form = rq_form(o[0]);
    if (refit && !form) { rq_n_title++; return RQ_JOIN; }
    if (t->copies_at && !t->table) t->table = rq_collect(w, t->copies_at - 1, at) > 0 ? 1 : -1;
    t->built = 1;
    if (t->words_n < n * RT_GEOMETRY_WORDS) {
        free(t->words);
        t->words_n = 2 * n * RT_GEOMETRY_WORDS;
        t->words = malloc(t->words_n * 8);
        if (!t->words) { t->words_n = 0; return refit ? RQ_SKIP : RQ_JOIN; }
    }
    int all = t->copies_at && t->table > 0;
    for (u64 i = 0; i < n && all; i++) {
        const u64 *have = o + 5 + i * RT_GEOMETRY_WORDS, *copy = have[7] ? rq_find(w, have) : NULL;
        if (have[7] && (!copy || !rq_format(have[3]))) { all = 0; break; }
        const u64 words[RT_GEOMETRY_WORDS] = {
            copy ? copy[0] : have[0], copy ? copy[1] + copy[2] + 36 * copy[3] : have[1], 12, MTLAttributeFormatFloat3,
            0, 0, 0, have[7], have[8], 0, 0, 36 * have[7], 0 };
        memcpy(t->words + i * RT_GEOMETRY_WORDS, words, sizeof(words));
    }
    u64 bytes = o[2];
    if (refit) {
        if (form - 1 > bytes) bytes = form - 1;
        // Without a copy it cannot be updated at all: Metal wants the layout it was built with.
        if (!all || ((bytes + 255) & ~255ull) > room) { rq_n_left++; return RQ_SKIP; }
    } else {
        if (all) {
            const MTLAccelerationStructureSizes s = [device accelerationStructureSizesWithDescriptor:rt_bottom4(t->words, n, o[1] | 0x200, 0)];
            if (s.buildScratchBufferSize > bytes) bytes = s.buildScratchBufferSize;
            all = s.accelerationStructureSize && s.accelerationStructureSize <= ((id<MTLAccelerationStructure>)OBJ(o[0])).size
                && ((bytes + 255) & ~255ull) <= room;
            if (all) rq_form_set(o[0], s.refitScratchBufferSize + 1);
        }
        if (!all) { rq_form_set(o[0], 0); rq_n_title++; return RQ_JOIN; }
    }
    rq_n_copied++;
    *g = t->words;
    *need = bytes;
    return RQ_BLOCK;
}

// Commands inside a render pass: whether one waits is asked where the pass begins.
static int rq_in_pass(u64 kind)
{
    switch (kind) {
    case K_END_PASS: case K_RENDER_PIPELINE: case K_RASTER: case K_VIEWPORTS: case K_SCISSORS: case K_BLEND_COLOR: case K_STENCIL_REF:
    case K_ARGS: case K_DRAW: case K_DRAW_INDEXED: case K_DRAW_MESH: case K_DRAW_GEOMETRY: case K_VERTEX_BUFFERS:
    case K_EXPAND_RECTS_INDIRECT: return 1;
    }
    return 0;
}

// Whether something is left for the main queue to do beside a block that begins at `at`, before a command waits for it: a render
// pass or a few programs that trace no rays. The end of the submission counts as that too. Not where the title asks for the
// size of a structure behind its builds: it gets it in its own memory, where a program can read it at any address, so every
// program behind that would have to wait.
static int rq_worth(struct rq_turn *t, const u64 *w, u64 words, u64 at)
{
    if (at < t->looked_to) return t->worth;
    u64 sizes[8], p = at;
    int n_sizes = 0, plain = 0, worth = -1, asked = 0;
    for (int n = 0; p < words && n < 4000 && worth < 0; n++) {
        const u64 kind = w[p] & 0xffff, len = (w[p] >> 16) & 0xffff, *o = w + p + 1;
        if (!len || len > words - p) break;
        switch (kind) {
        case K_RT_SIZE: {
            int known = 0;
            for (int i = 0; i < n_sizes; i++) known |= sizes[i] == o[1];
            if (known) break;
            if (n_sizes < 8) sizes[n_sizes++] = o[1]; else worth = 0;
            break;
        }
        case K_COPY: for (int i = 0; i < n_sizes; i++) if (o[0] == sizes[i]) { worth = 0; asked = 1; } break;
        case K_PASS: worth = !atomic_load(&rq_draws_trace); break;
        case K_INDIRECT: if (o[0] != 2) break; // fall through
        case K_DISPATCH:
            if (!rq_is_plain(kind == K_DISPATCH ? o[0] : o[8])) worth = 0;
            else if (++plain >= RQ_LEAST) worth = 1;
            break;
        case K_RT_VIEW: worth = 0; break;
        }
        p += len;
    }
    t->looked_to = p > at ? p : at + 1;
    t->worth = worth != 0;
    if (!t->worth) { rq_n_not_worth++; rq_n_answers += (u64)asked; }
    return t->worth;
}

static int rq_is_list(const struct rq_turn *t, u64 handle)
{
    for (int i = 0; i < t->lists_n; i++) if (t->lists[i] == handle) return 1;
    return 0;
}

// Where the command at `at` goes. A block is closed by any command that goes elsewhere, a barrier excepted.
static int rq_judge(struct rq_turn *t, const u64 *w, u64 words, u64 at, u64 kind, u64 len, u64 room, const u64 **g, u64 *need)
    API_AVAILABLE(macos(26.0))
{
    const u64 *o = w + at + 1;
    if (t->runs && atomic_load(&rq_state) != RQ_RUNS) { t->runs = 0; t->lost = 1; }
    const int busy = rq_out.open || t->ce;
    if (t->lost) {
        if (kind == K_BARRIER || rq_in_pass(kind)) return RQ_MAIN;
        if (kind == K_BUILD_BOTTOM || kind == K_RT_COPY || kind == K_RT_SIZE) return RQ_SKIP;
        if (kind == K_BUILD_TOP && len == 9 && rq_top_known(o[0])) return RQ_SKIP; // empty already, or before anything traces it
        t->why = RQ_JOIN_OTHER;
        return busy ? RQ_JOIN : RQ_MAIN;
    }
#define RQ_WAITS(reason) do { t->why = (reason); return busy ? RQ_JOIN : RQ_MAIN; } while (0)
#define RQ_BUILDS(wins) do { \
        t->why = RQ_JOIN_BUILD; \
        if (t->ce) return RQ_BLOCK; \
        const int _quiet = rq_quiet(); \
        if (t->here || atomic_load(&rq_tops_missed)) return _quiet ? RQ_JOIN : RQ_SETTLE; \
        return !_quiet || ((wins) && rq_worth(t, w, words, at)) ? RQ_BLOCK : RQ_JOIN; \
    } while (0)
    switch (kind) {
    case K_BARRIER: return RQ_MAIN;
    case K_BUILD_BOTTOM: {
        if (len < 6 || !o[0] || !o[3] || len != 6 + o[3] * RT_GEOMETRY_WORDS || !room) RQ_WAITS(RQ_JOIN_BUILD);
        const int how = rq_bottom(t, w, at, room, g, need);
        if (how == RQ_SKIP) return how;
        RQ_BUILDS(how == RQ_BLOCK);
    }
    case K_BUILD_TOP:
        if (len != 9 || !o[0] || !o[3] || !o[5] || !room) RQ_WAITS(RQ_JOIN_BUILD);
        RQ_BUILDS(1);
    case K_RT_COPY:
        if (len != 4 || !o[0] || !o[1] || o[0] == o[1]) RQ_WAITS(RQ_JOIN_BUILD);
        rq_form_set(o[0], rq_form(o[1]));
        RQ_BUILDS(1);
    case K_RT_SIZE:
        if (len != 4 || !o[0] || !o[1] || o[2] % 4 || o[2] + 4 > ((id<MTLBuffer>)OBJ(o[1])).length || !room) RQ_WAITS(RQ_JOIN_BUILD);
        RQ_BUILDS(0);
    case K_RT_DECODE: case K_RT_POSITIONS:
        if (rq_out.tight || (t->ce && t->reads_title)) t->why = RQ_JOIN_BUILD;
        if (!t->copies_at || t->built) { t->copies_at = at + 1; t->built = 0; t->table = 0; }
        if (!busy) return RQ_MAIN;
        if (rq_out.tight || (t->ce && t->reads_title)) return RQ_JOIN;
        if (kind == K_RT_DECODE) {
            if (len != 10 || rq_clash(o[1], o[2], ~0ull, 0) || rq_clash(o[3], o[4], 12 * o[5] + 16, 1)) RQ_WAITS(RQ_JOIN_POSITIONS);
        } else if (len != 7 + RT_GEOMETRY_WORDS || rq_clash(o[6], o[7], ~0ull, 0) || rq_clash(o[6 + 4], o[6 + 5], ~0ull, 0)
                   || rq_clash(o[6 + 9], o[6 + 10], 48, 0) || rq_clash(o[0], o[1] + o[2] + 36 * o[3], 36 * o[6 + 7], 1)) {
            RQ_WAITS(RQ_JOIN_POSITIONS);
        }
        return RQ_MAIN;
    case K_COPY:
        t->copies_at = 0;
        if (len != 6 || !busy) return RQ_MAIN;
        if (t->ce && rq_is_list(t, o[0])) return RQ_BLOCK; // a top level's list, into the buffer beside it that ray programs read
        if (rq_out.tight || (t->ce && t->reads_title)) RQ_WAITS(RQ_JOIN_BUILD);
        if (rq_clash(o[0], o[1], o[4], 0) || rq_clash(o[2], o[3], o[4], 1)) RQ_WAITS(RQ_JOIN_PLACE);
        return RQ_MAIN;
    }
    if (rq_in_pass(kind)) return RQ_MAIN;
    t->copies_at = 0;
    if (!busy) return RQ_MAIN;
    if (rq_out.tight || (t->ce && t->reads_title)) RQ_WAITS(RQ_JOIN_BUILD);
    switch (kind) {
    case K_DISPATCH:
        if (len != 12 || !rq_is_plain(o[0])) RQ_WAITS(RQ_JOIN_RAYS);
        return RQ_MAIN;
    case K_INDIRECT:
        if (len != 17 || (o[0] == 2 && !rq_is_plain(o[8]))) RQ_WAITS(RQ_JOIN_RAYS);
        return RQ_MAIN;
    case K_PASS:
        if (atomic_load(&rq_draws_trace)) RQ_WAITS(RQ_JOIN_RAYS);
        return RQ_MAIN;
    case K_FILL:
        if (len != 5 || rq_clash(o[0], o[1], o[2], 1)) RQ_WAITS(RQ_JOIN_PLACE);
        return RQ_MAIN;
    case K_UPLOAD:
        if (len != 14 || rq_clash(o[0], o[1], ~0ull, 0)) RQ_WAITS(RQ_JOIN_PLACE);
        return RQ_MAIN;
    case K_DOWNLOAD: {
        const u64 bytes = len == 14 ? (o[12] ? o[12] * (o[8] ? o[8] : 1) : o[11] * (o[7] ? o[7] : 1)) : 0;
        if (len != 14 || rq_clash(o[9], o[10], bytes ? bytes : ~0ull, 1)) RQ_WAITS(RQ_JOIN_PLACE);
        return RQ_MAIN;
    }
    case K_CLEAR_UAV:
        if (len != 8 || (!o[0] && rq_clash(o[1], o[2], ~0ull, 1))) RQ_WAITS(RQ_JOIN_PLACE);
        return RQ_MAIN;
    // Textures, and memory of the layer's own that no block names.
    case K_COPY_TEXTURE: case K_RESOLVE: case K_CLEAR_RECT: case K_SYNC_DEPTH: case K_AMBIENT: return RQ_MAIN;
    // The CPU waits until the GPU has run what is in front, for the title's counts: a block writes none of them.
    case K_DRAIN: return RQ_MAIN;
    }
    RQ_WAITS(RQ_JOIN_OTHER);
#undef RQ_WAITS
#undef RQ_BUILDS
}

// Whether a slot is free here and two on the main queue: one for the cut in front of the block, one for the cut where a command
// waits for it. Without them the builds go to the main queue, for nobody is to wait here for the GPU.
static int rq_room(struct rq_turn *t)
{
    for (int i = 0; i < 2; i++) {
        dispatch_semaphore_t s = mtl4_sem[(mtl4_ring_idx + (u64)i) & (MTL4_CMD_RING - 1)];
        if (dispatch_semaphore_wait(s, DISPATCH_TIME_NOW)) { rq_n_busy++; return 0; }
        dispatch_semaphore_signal(s);
    }
    const int slot = (int)(rq_ring % RQ_RING);
    if (dispatch_semaphore_wait(rq_sem[slot], DISPATCH_TIME_NOW)) { rq_n_busy++; return 0; }
    rq_ring++;
    t->slot = slot;
    return 1;
}

#define RQ_STAGES (MTLStageDispatch | MTLStageBlit | MTLStageAccelerationStructure)

// Everything in front of the block has been handed to the main queue. 0: Metal gave no encoder.
static int rq_open_block(struct rq_turn *t) API_AVAILABLE(macos(26.0))
{
    qg_settled();
    id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)rq_cb[t->slot];
    [(id<MTL4CommandAllocator>)rq_alloc[t->slot] reset];
    [cb beginCommandBufferWithAllocator:(id<MTL4CommandAllocator>)rq_alloc[t->slot]];
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    if (!ce) {
        [cb endCommandBuffer];
        dispatch_semaphore_signal(rq_sem[t->slot]);
        return 0;
    }
    [ce waitForFence:rq_fence beforeEncoderStages:RQ_STAGES];
    // The event orders the queues; what the main one wrote through another address is made visible here.
    [ce barrierAfterQueueStages:MTLStageAll beforeStages:RQ_STAGES
              visibilityOptions:MTL4VisibilityOptionDevice | MTL4VisibilityOptionResourceAlias];
    t->cb = cb;
    t->ce = ce;
    t->after = qg_sides[QG_MAIN].given;
    t->builds = t->bar = t->n = t->bottoms = t->tops = t->lists_n = t->reads_title = 0;
    t->dirty_stages = 0;
    t->built_tops = [NSMutableArray new];
    t->keep = [NSMutableArray new];
    return 1;
}

static void rq_barrier(struct rq_turn *t) API_AVAILABLE(macos(26.0))
{
    if (t->dirty_stages)
        [(id<MTL4ComputeCommandEncoder>)t->ce barrierAfterEncoderStages:t->dirty_stages
                                                    beforeEncoderStages:MTLStageAccelerationStructure | MTLStageBlit
                                                      visibilityOptions:MTL4VisibilityOptionDevice];
    t->dirty_stages = 0;
    t->bar = t->n = t->bottoms = t->tops = 0;
}

// `bytes` of the submission's scratch. It starts over behind a barrier when it is full.
static u64 rq_scratch(struct rq_turn *t, u64 bytes, u64 room, u64 *used) API_AVAILABLE(macos(26.0))
{
    bytes = (bytes + 255ull) & ~255ull;
    if (*used + bytes > room) { rq_barrier(t); *used = 0; }
    const u64 at = *used;
    *used += bytes;
    return at;
}

// Before a command that writes structure `dst`: a barrier if one of the block's since the last touches the same, or if a top
// level and what it names would meet.
static void rq_order(struct rq_turn *t, u64 dst, u64 src, u64 from, u64 to, int top) API_AVAILABLE(macos(26.0))
{
    int meets = t->bar || t->n >= 255 || (t->dirty_stages & MTLStageBlit) || (top ? t->bottoms : t->tops);
    for (int i = 0; i < t->n && !meets; i++)
        meets = t->dst[i] == dst || (src && t->dst[i] == src) || t->src[i] == dst || (from < t->to[i] && t->from[i] < to);
    if (meets) rq_barrier(t);
    t->dst[t->n] = dst;
    t->src[t->n] = src;
    t->from[t->n] = from;
    t->to[t->n] = to;
    t->n++;
    if (top) t->tops = 1; else t->bottoms = 1;
    t->dirty_stages |= MTLStageAccelerationStructure;
}

// Encodes the command at `at` into the open block.
static void rq_encode(struct rq_turn *t, const u64 *w, u64 at, u64 kind, const u64 *g, u64 need, id<MTLBuffer> scratch, u64 *used)
    API_AVAILABLE(macos(26.0))
{
    const u64 *o = w + at + 1;
    id<MTL4ComputeCommandEncoder> ce = (id<MTL4ComputeCommandEncoder>)t->ce;
    switch (kind) {
    case K_BUILD_BOTTOM: {
        m4q_note_work(M4Q_RT, 0);
        const int from_title = !g;
        if (from_title) { g = o + 5; need = o[2]; t->reads_title = 1; }
        const u64 place = rq_scratch(t, need, scratch.length, used);
        rq_order(t, o[0], 0, place, place + need, 0);
        MTL4PrimitiveAccelerationStructureDescriptor *d = rt_bottom4(g, o[3], o[1], from_title ? o[4] : 0);
        const MTL4BufferRange range = MTL4BufferRangeMake(scratch.gpuAddress + place, need);
        if (o[1] & 0x100)
            [ce refitAccelerationStructure:OBJ(o[0]) descriptor:d destination:nil scratchBuffer:range
                                   options:MTLAccelerationStructureRefitOptionVertexData];
        else
            [ce buildAccelerationStructure:OBJ(o[0]) descriptor:d scratchBuffer:range];
        for (u64 i = 0; i < o[3] && !from_title; i++, g += RT_GEOMETRY_WORDS) if (g[7]) rq_reads(g[0], g[1], g[11]);
        [t->keep addObject:OBJ(o[0])];
        t->builds++;
        break;
    }
    case K_BUILD_TOP: {
        m4q_note_work(M4Q_RT, 0);
        const u64 place = rq_scratch(t, o[2], scratch.length, used);
        rq_order(t, o[0], 0, place, place + o[2], 1);
        if (t->lists_n < 64) t->lists[t->lists_n++] = o[3]; // the copies behind it are known by that
        MTL4IndirectInstanceAccelerationStructureDescriptor *d = rt_top4(o[3], o[4], o[5], o[6], o[7], o[1] & 0xff);
        const MTL4BufferRange range = MTL4BufferRangeMake(scratch.gpuAddress + place, (o[2] + 255ull) & ~255ull);
        if (o[1] & 0x100) [ce refitAccelerationStructure:OBJ(o[0]) descriptor:d destination:nil scratchBuffer:range];
        else [ce buildAccelerationStructure:OBJ(o[0]) descriptor:d scratchBuffer:range];
        rq_reads(o[3], o[4], o[7] * sizeof(MTLIndirectAccelerationStructureInstanceDescriptor));
        rq_reads(o[5], o[6], 4);
        rq_top_note(o[0], o[7], o[1] & 0xff);
        WinMacRayTop *top = [WinMacRayTop new];
        top->top = OBJ(o[0]);
        top->most = o[7];
        top->usage = o[1] & 0xff;
        [t->built_tops addObject:top];
        t->builds++;
        break;
    }
    case K_RT_COPY:
        m4q_note_work(M4Q_RT, 0);
        rq_order(t, o[0], o[1], 0, 0, 0);
        if (o[2]) [ce copyAndCompactAccelerationStructure:OBJ(o[1]) toAccelerationStructure:OBJ(o[0])];
        else [ce copyAccelerationStructure:OBJ(o[1]) toAccelerationStructure:OBJ(o[0])];
        [t->keep addObject:OBJ(o[0])];
        [t->keep addObject:OBJ(o[1])];
        t->builds++;
        break;
    case K_RT_SIZE: { // 8 bytes from Metal, of which the title's side wants 4
        const u64 place = rq_scratch(t, 8, scratch.length, used);
        rq_barrier(t);
        [ce writeCompactedAccelerationStructureSize:OBJ(o[0]) toBuffer:MTL4BufferRangeMake(scratch.gpuAddress + place, 8)];
        [ce barrierAfterEncoderStages:MTLStageAccelerationStructure beforeEncoderStages:MTLStageBlit
                    visibilityOptions:MTL4VisibilityOptionDevice];
        [ce copyFromBuffer:scratch sourceOffset:(NSUInteger)place toBuffer:OBJ(o[1]) destinationOffset:(NSUInteger)o[2] size:4];
        rq_writes(o[1], o[2], 4);
        t->dirty_stages |= MTLStageAccelerationStructure | MTLStageBlit;
        break;
    }
    case K_COPY: {
        if (!o[4]) break;
        const u64 to = rq_place(o[2], o[3]);
        if (t->bar || rq_meets(rq_out.w, rq_out.writes, to, to + o[4])) rq_barrier(t);
        [ce copyFromBuffer:OBJ(o[0]) sourceOffset:(NSUInteger)o[1] toBuffer:OBJ(o[2]) destinationOffset:(NSUInteger)o[3] size:(NSUInteger)o[4]];
        rq_reads(o[0], o[1], o[4]);
        rq_writes(o[2], o[3], o[4]);
        t->dirty_stages |= MTLStageBlit;
        break;
    }
    }
}

// The open block goes to the ray queue, behind all that the main queue got before it.
static void rq_close_block(struct rq_turn *t, WinMacRaySub *sub) API_AVAILABLE(macos(26.0))
{
    if (!t->ce) return;
    id<MTL4CommandBuffer> cb = (id<MTL4CommandBuffer>)t->cb;
    [(id<MTL4ComputeCommandEncoder>)t->ce updateFence:rq_fence afterEncoderStages:RQ_STAGES];
    [(id<MTL4ComputeCommandEncoder>)t->ce endEncoding];
    [cb endCommandBuffer];
    os_unfair_lock_lock(&residency_lock);
    drain_pending_residency();
    if (residency_dirty) { pace_residency(residency); if (keep_ms() || detach_on()) keep_resident(); residency_dirty = 0; }
    os_unfair_lock_unlock(&residency_lock);

    const u64 number = ++qg_sides[QG_RAYS].given;
    dispatch_semaphore_t sem = rq_sem[t->slot];
    atomic_fetch_add(&sub->left, 1);
    os_unfair_lock_lock(&rq_lock);
    rq_blocks[number % 64].number = number;
    rq_blocks[number % 64].since = 0;
    rq_blocks[number % 64].over = ^(int gone) {
        rq_sub_part_done(sub, 0);
        if (!gone) dispatch_semaphore_signal(sem);
    };
    os_unfair_lock_unlock(&rq_lock);
    NSArray *keep = t->keep, *tops = t->built_tops;
    MTL4CommitOptions *options = [MTL4CommitOptions new];
    const double handed = now_ns() * 1e-9;
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
        gg_note("rays", handed, fb.GPUStartTime, fb.GPUEndTime);
        (void)keep; (void)tops; // for as long as the GPU may be at them
        atomic_fetch_add(&rq_reported_n, 1);
        if (fb.error) {
            if (error_word) atomic_fetch_add(error_word, 1);
            fprintf(stderr, "winmac_metal: mtl4 ray queue: block %llu failed: domain=%s code=%ld iogpu=%ld (%s)\n", number,
                    fb.error.domain.UTF8String ?: "?", (long)fb.error.code, mtl4_iogpu_err_code(fb.error, 0),
                    fb.error.localizedDescription.UTF8String ?: "?");
            atomic_store(&rq_error, 1); // it is over, and counts as that, when nothing can meet what it should have built
            for (int r = 0; r < QG_ROWS; r++) if (atomic_load(&qg_listens[r])) dispatch_semaphore_signal(qg_news[r]);
            return;
        }
        if (fb.GPUEndTime > fb.GPUStartTime && fb.GPUEndTime - fb.GPUStartTime < 60.0)
            atomic_fetch_add(&rq_gpu_ns, (u64)((fb.GPUEndTime - fb.GPUStartTime) * 1e9));
        if (atomic_load(&rq_error)) return; // behind one that failed: rq_recover sees to it
        rq_over(number, 0);
        qg_came(QG_RAYS, number);
    }];
    qg_follow(QG_RAYS, mtl4_ray_queue, QG_MAIN, t->after);
    // Only once the block before it was reported: it updates and copies what that one built.
    qg_give(QG_RAYS, (struct qg_step){ .kind = QG_HAND, .side = QG_RAYS, .number = number - 1, .queue = mtl4_ray_queue, .what = cb, .options = options, .tops = tops, .own = number });
    qg_tell(QG_RAYS, mtl4_ray_queue, qg_sides[QG_RAYS].done, number);
    rq_out.open = number;
    rq_out.tight |= t->reads_title;
    rq_n_blocks++;
    rq_n_tight += (u64)t->reads_title;
    t->cb = t->ce = nil;
    t->keep = t->built_tops = nil;
}

// What the main queue gets from here on comes behind the blocks.
static void rq_join(int why) API_AVAILABLE(macos(26.0))
{
    if (!rq_out.open) return;
    qg_follow(QG_MAIN, mtl4_queue, QG_RAYS, rq_out.open);
    rq_out_clear();
    mtl4_need_queue_bar = 1; // the first encoder sees all that they wrote
    rq_n_joins[why]++;
}

// The scratch of the pool may still be written by blocks of a queue that was given up: it is not used again.
static void rq_forget_scratch(__strong id<MTLBuffer> *buffers, int n)
{
    static int done;
    if (done++) return;
    pthread_mutex_lock(&rq_mend);
    if (!rq_kept) rq_kept = [NSMutableArray new];
    for (int i = 0; i < n; i++) if (buffers[i]) { [rq_kept addObject:buffers[i]]; buffers[i] = nil; }
    pthread_mutex_unlock(&rq_mend);
}

// The end of a submission, all of it handed over: its number is told when its blocks are done as well.
static void rq_tell_serial(id<MTLSharedEvent> done, u64 serial) API_AVAILABLE(macos(26.0))
{
    if (!done) return;
    if (!rq_out.open) { qg_tell(QG_MAIN, mtl4_queue, done, serial); return; }
    qg_follow(QG_RAYS, mtl4_ray_queue, QG_MAIN, qg_sides[QG_MAIN].given);
    qg_tell(QG_RAYS, mtl4_ray_queue, done, serial);
}

// At the start of a submission.
static void rq_tend(void)
{
    if (!rq_ready) return;
    if (atomic_load(&rq_error) && atomic_load(&rq_state) == RQ_RUNS) rq_recover("a block ended with an error");
    static u64 said;
    const u64 now = now_ns();
    if (!said) said = now;
    if (now - said < 60000000000ull || !rq_n_blocks) return;
    said = now;
    fprintf(stderr, "winmac_metal: mtl4 ray queue: %llu blocks, %.1f ms of GPU time in them; the main queue waited for them before: ray programs %llu, "
            "the same memory %llu, builds %llu, copies of positions %llu, other %llu; bottom levels from the copy "
            "%llu, from title memory %llu, left as they were %llu; on the main queue for want of a slot %llu, of work beside them %llu (%llu for a size "
            "the title asks for); blocks that read title memory %llu; waits here until all were reported %llu; submissions that ended before their blocks %llu; held back here: main queue %llu times, %.1f ms, ray queue %llu, %.1f ms\n",
            rq_n_blocks, atomic_load(&rq_gpu_ns) / 1e6, rq_n_joins[RQ_JOIN_RAYS], rq_n_joins[RQ_JOIN_PLACE],
            rq_n_joins[RQ_JOIN_BUILD], rq_n_joins[RQ_JOIN_POSITIONS], rq_n_joins[RQ_JOIN_OTHER], rq_n_copied, rq_n_title, rq_n_left, rq_n_busy,
            rq_n_not_worth, rq_n_answers, rq_n_tight, rq_n_settled, atomic_load(&rq_n_late), atomic_load(&qg_held_n[QG_MAIN]), atomic_load(&qg_held_ns[QG_MAIN]) / 1e6,
            atomic_load(&qg_held_n[QG_RAYS]), atomic_load(&qg_held_ns[QG_RAYS]) / 1e6);
}

// Once, before the main queue gets anything.
static void rq_start(void) API_AVAILABLE(macos(26.0))
{
    const int blocks = rq_asked(), turns = qg_turns();
    if (!blocks && !turns) return;
    if (!qg_start()) {
        fprintf(stderr, "winmac_metal: mtl4 gate: could not be made; WINMAC_MTL4_RT_QUEUE and WINMAC_MTL4_TURNS are off\n");
        return;
    }
    if (turns) fprintf(stderr, "winmac_metal: WINMAC_MTL4_TURNS=%d: %s goes to the main queue when the one before it is done\n", turns,
                       turns == 1 ? "a command buffer" : "a command buffer that traces rays, and each of the two after it,");
    if (!blocks) return;
    id<MTLFence> f = [device newFence];
    rq_zeros = [device newBufferWithLength:65536 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
    rq_reports = dispatch_queue_create("winmac.ray-blocks", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    MTL4CommandQueueDescriptor *d = [MTL4CommandQueueDescriptor new];
    d.label = @"winmac.ray-structures";
    d.feedbackQueue = rq_reports; // the main queue's row waits for these reports
    id<MTL4CommandQueue> q = [device newMTL4CommandQueueWithDescriptor:d error:nil];
    int made = q && f && rq_zeros && rq_reports;
    for (int i = 0; i < RQ_RING && made; i++) {
        rq_alloc[i] = [device newCommandAllocator];
        rq_cb[i] = [device newCommandBuffer];
        rq_sem[i] = dispatch_semaphore_create(1);
        made = rq_alloc[i] && rq_cb[i] && rq_sem[i];
    }
    if (!made) {
        fprintf(stderr, "winmac_metal: mtl4 ray queue: could not be made; structures are built on the main queue\n");
        return;
    }
    memset(rq_zeros.contents, 0, rq_zeros.length);
    make_resident(rq_zeros);
    if (residency && !detach_on()) [q addResidencySet:residency];
    mtl4_bootstrap_fence(q, f);
    mtl4_ray_queue = q;
    rq_fence = f;
    const char *e = getenv("WINMAC_MTL4_TEST_RAY_QUEUE");
    rq_test_from = e ? strtoull(e, NULL, 10) : 0;
    rq_test_error = e && strstr(e, ":error") != NULL;
    rq_ready = 1;
    fprintf(stderr, "winmac_metal: WINMAC_MTL4_RT_QUEUE=1: ray tracing structures are built on a queue of their own\n");
}
