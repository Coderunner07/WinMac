// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
// What the main Metal 4 queue and the queue for ray tracing structures (ray-queue.h) get goes through here, so that neither
// waits on the GPU for the other. Included by mtl4-cmd-state.h before mtl4-lifeline.h.
//
// Each queue has a row. What it is to get (waits, signals, command buffers) keeps its order. As long as nothing in front of it
// waits, the thread that brings a step hands it over itself, as without the gate. A step whose number has not come yet, and all
// behind it, stays in the row, and the row's own thread hands it over when the number is there. A wait is still given to its
// queue then, for what it makes visible, but it is over already: a queue of Metal 4 that stands in an open wait for another
// queue can hold up the report of its last command buffer, and with it the other queue, for seconds.
//
// Numbers: the command buffers of a queue are counted, and behind each the queue signals its count on an event of its own
// (qg_side.done). A command buffer also counts as done once Metal reported it, for macOS can drop a signal after a GPU error.
//
// Who holds what: only the holder of submit_lock puts steps into a row. A row's thread takes neither submit_lock nor any lock
// that is held while waiting for a row, so whoever waits for a row under submit_lock waits for something that goes on. A step
// waits only for what was put into a row before it: the rows cannot wait for each other in a circle.
//
// WINMAC_MTL4_TURNS=1 (off unless set): a command buffer goes to the main queue only when the one before it is done. 2: only one
// that traces rays, and the two after it. A GPU that stops in ray work then has nothing queued behind it that macOS takes back
// along with it. Default 2 on Apple family 9 (M3, M4), where the GPU was seen to stop there; off elsewhere.
//
// With neither the second queue nor turns every step goes straight to its queue and nothing of this is made.

enum { QG_MAIN, QG_RAYS, QG_ROWS };
enum { QG_WAIT, QG_TELL, QG_HAND };
enum { QG_ROOM = 1024, QG_NUMBERS = 1024, QG_LOOK_MS = 2, QG_NEAR = 2 };
static const u64 QG_LOST_NS = 100000000ull;   // a signal that has not come so long after its command buffer was reported is lost
static const u64 QG_LONG_NS = 12000000000ull; // macOS ends a command buffer that hangs after 10 s

struct qg_step {
    int kind;
    int side;                 // the queue whose `number` this step waits for in the row, -1: it does not wait
    u64 number;
    __strong id queue, what;  // what: a command buffer
    __strong id<MTLSharedEvent> event;
    u64 value;
    __strong id options, tops; // of a command buffer; the top levels it builds (ray-queue.h)
    u64 own;                  // a command buffer's number
};
struct qg_side {
    __strong id<MTLSharedEvent> done;
    u64 given;                // numbers given out. submit_lock
    _Atomic u64 handed;       // the last one its queue has got
    _Atomic u64 back;         // all up to here are done
    os_unfair_lock lock;      // for came
    uint8_t came[QG_NUMBERS]; // done, but one before them is not
};
static const char *const qg_name[QG_ROWS] = { "main queue", "ray queue" };
static int qg_on;             // set once, before anything is committed
static _Atomic int qg_dead;   // nothing more goes to either queue (ray-queue.h)
static struct qg_side qg_sides[QG_ROWS] = { { .lock = OS_UNFAIR_LOCK_INIT }, { .lock = OS_UNFAIR_LOCK_INIT } };
static struct qg_step qg_rows[QG_ROWS][QG_ROOM];
// Steps put into a row, and those of them that are done. The first is written under submit_lock, the second by the row's thread.
static _Atomic u64 qg_in[QG_ROWS], qg_out[QG_ROWS];
static dispatch_semaphore_t qg_there[QG_ROWS]; // something came into the empty row
static dispatch_semaphore_t qg_news[QG_ROWS];  // for a row's thread that waits for a report
static _Atomic int qg_listens[QG_ROWS];
static _Atomic int qg_handing;                 // commits that have not returned
static _Atomic u64 qg_held_n[QG_ROWS], qg_held_ns[QG_ROWS];

// ray-queue.h. Both are called without a lock.
static int rq_watch(u64 number, u64 now);                                         // the main queue waits for this block. 1: look again at once
static int rq_instead(const struct qg_step *s) API_AVAILABLE(macos(26.0));         // 1: a step of the ray queue that is dealt with
static void rq_overdue(void);                                                     // the ray queue waits too long for the main one
static void rq_main_given_up(void);                                               // for mtl4-lifeline.h, submit_lock held

static int qg_turns(void)
{
    static int turns = -1;
    if (turns < 0) {
        const char *e = getenv("WINMAC_MTL4_TURNS");
        const int n = e ? atoi(e) : 0;
        turns = n < 0 ? 0 : n > 2 ? 2 : n;
    }
    return turns;
}

// Command buffer `n` of a queue is done. Reports can come out of order.
static void qg_came(int side, u64 n)
{
    struct qg_side *s = &qg_sides[side];
    os_unfair_lock_lock(&s->lock);
    u64 back = atomic_load(&s->back);
    if (n > back) {
        s->came[n % QG_NUMBERS] = 1;
        while (s->came[(back + 1) % QG_NUMBERS]) s->came[++back % QG_NUMBERS] = 0;
        atomic_store(&s->back, back);
    }
    os_unfair_lock_unlock(&s->lock);
    for (int r = 0; r < QG_ROWS; r++) if (atomic_load(&qg_listens[r])) dispatch_semaphore_signal(qg_news[r]);
}

static void qg_raise(id<MTLSharedEvent> event, u64 value)
{
    if (event && event.signaledValue < value) event.signaledValue = value;
}

// All up to `n` count as done, whether they are or not: their queue was given up.
static void qg_catch_up(int side, u64 n)
{
    struct qg_side *s = &qg_sides[side];
    os_unfair_lock_lock(&s->lock);
    u64 back = atomic_load(&s->back);
    while (back < n) s->came[++back % QG_NUMBERS] = 0;
    while (s->came[(back + 1) % QG_NUMBERS]) s->came[++back % QG_NUMBERS] = 0;
    atomic_store(&s->back, back);
    os_unfair_lock_unlock(&s->lock);
    qg_raise(s->done, n);
}

// A block of structures counts only once Metal reported it without an error: its signal comes after an error too, and what a
// lost block should have built must not be traced.
static int qg_is_there(int side, u64 number)
{
    if (side < 0) return 1;
    struct qg_side *s = &qg_sides[side];
    return atomic_load(&s->back) >= number || (side == QG_MAIN && s->done.signaledValue >= number);
}

// Whether a step can be handed over now. A wait goes to its queue only when the event says so too, else it would last there.
static int qg_is_ready(const struct qg_step *s)
{
    return qg_is_there(s->side, s->number)
        && (s->kind != QG_WAIT || s->side < 0 || qg_sides[s->side].done.signaledValue >= s->number);
}

static void qg_do(const struct qg_step *s) API_AVAILABLE(macos(26.0))
{
    id<MTL4CommandQueue> queue4 = (id<MTL4CommandQueue>)s->queue;
    switch (s->kind) {
    case QG_WAIT: [queue4 waitForEvent:s->event value:s->value]; break;
    case QG_TELL: [queue4 signalEvent:s->event value:s->value]; break;
    case QG_HAND: {
        const id<MTL4CommandBuffer> one[1] = { (id<MTL4CommandBuffer>)s->what };
        atomic_fetch_add(&qg_handing, 1);
        [queue4 commit:one count:1 options:(MTL4CommitOptions *)s->options];
        atomic_fetch_sub(&qg_handing, 1);
        break;
    }
    }
}

// The time for a limit: without what passed while the whole process stood still, when nothing could be reported to it.
struct qg_clock { u64 last, stood; };
static u64 qg_time(struct qg_clock *c)
{
    const u64 now = now_ns();
    if (c->last && now - c->last > 500000000ull) c->stood += now - c->last;
    c->last = now;
    return now - c->stood;
}

// The first step of a row waits: returns when its number is there, or when nothing is to be waited for any more.
static void qg_hold(int row, const struct qg_step *s)
{
    struct qg_side *side = &qg_sides[s->side];
    struct qg_clock clock = { 0 };
    const u64 from = qg_time(&clock);
    atomic_store(&qg_listens[row], 1);
    while (!qg_is_there(s->side, s->number) && !atomic_load(&qg_dead) && !atomic_load(&mtl4_residency_released)) {
        const u64 now = qg_time(&clock);
        if (s->side == QG_RAYS) {
            if (rq_watch(s->number, now)) continue;
            dispatch_semaphore_wait(qg_news[row], dispatch_time(DISPATCH_TIME_NOW, QG_LOOK_MS * 1000000ll));
            continue;
        }
        if (now - from >= QG_LONG_NS) {
            if (row == QG_RAYS) rq_overdue();
            fprintf(stderr, "winmac_metal: mtl4 gate: the %s waited %.1f s for command buffer %llu of the %s\n",
                    qg_name[row], (now - from) / 1e9, s->number, qg_name[s->side]);
            break;
        }
        [side->done waitUntilSignaledValue:s->number timeoutMS:QG_LOOK_MS];
    }
    atomic_store(&qg_listens[row], 0);
    if (atomic_load(&qg_dead)) return;
    // Done by its report, and the signal behind it? It comes at the same time, or an error took it.
    const u64 told = now_ns();
    while (qg_is_there(s->side, s->number) && side->done.signaledValue < s->number) {
        if (now_ns() - told >= QG_LOST_NS) {
            fprintf(stderr, "winmac_metal: mtl4 gate: the signal behind command buffer %llu of the %s is lost: told here\n",
                    s->number, qg_name[s->side]);
            qg_raise(side->done, s->number);
            break;
        }
        [side->done waitUntilSignaledValue:s->number timeoutMS:QG_LOOK_MS];
    }
    atomic_fetch_add(&qg_held_n[row], 1);
    atomic_fetch_add(&qg_held_ns[row], now_ns() - from);
}

static void qg_step_now(int row, const struct qg_step *s) API_AVAILABLE(macos(26.0))
{
    if (atomic_load(&qg_dead)) return;
    // A halt takes all memory off the queues (mtl4_release_residency_on_halt): nothing may run after it.
    if (s->kind == QG_HAND && atomic_load(&mtl4_residency_released)) return;
    if (row != QG_RAYS || !rq_instead(s)) {
        qg_do(s);
        if (s->kind == QG_HAND) atomic_store(&qg_sides[row].handed, s->own);
    }
}

static void *qg_thread(void *arg) API_AVAILABLE(macos(26.0))
{
    const int row = (int)(intptr_t)arg;
    char name[64];
    snprintf(name, sizeof(name), "winmac-gate, %s", qg_name[row]);
    pthread_setname_np(name);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    // It runs for microseconds, and the GPU has nothing to do until it has.
    mach_timebase_info_data_t base;
    if (mach_timebase_info(&base) == KERN_SUCCESS && base.numer) {
        const double ms = 1e6 * base.denom / base.numer;
        thread_time_constraint_policy_data_t p = {
            .period = 0, .computation = (uint32_t)(0.3 * ms), .constraint = (uint32_t)ms, .preemptible = 1 };
        thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY,
                          (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    }
    for (;;) {
        dispatch_semaphore_wait(qg_there[row], DISPATCH_TIME_FOREVER);
        for (u64 at = atomic_load(&qg_out[row]); at != atomic_load(&qg_in[row]); atomic_store(&qg_out[row], ++at)) {
            @autoreleasepool {
                struct qg_step *s = &qg_rows[row][at % QG_ROOM];
                if (!qg_is_ready(s)) qg_hold(row, s);
                qg_step_now(row, s);
                *s = (struct qg_step){ .side = -1 };
            }
        }
    }
    return NULL;
}

static int qg_start(void) API_AVAILABLE(macos(26.0))
{
    for (int r = 0; r < QG_ROWS; r++) {
        qg_sides[r].done = [device newSharedEvent];
        qg_there[r] = dispatch_semaphore_create(0);
        qg_news[r] = dispatch_semaphore_create(0);
        if (!qg_sides[r].done || !qg_there[r] || !qg_news[r]) return 0;
    }
    for (int r = 0; r < QG_ROWS; r++) {
        pthread_t th;
        if (pthread_create(&th, NULL, qg_thread, (void *)(intptr_t)r)) return 0; // a thread made before it sleeps for good
        pthread_detach(th);
    }
    qg_on = 1;
    return 1;
}

// submit_lock is held from here on.
static void qg_give(int row, struct qg_step s) API_AVAILABLE(macos(26.0))
{
    const u64 in = atomic_load(&qg_in[row]);
    if (!qg_on || (in == atomic_load(&qg_out[row]) && qg_is_ready(&s))) { qg_step_now(row, &s); return; }
    while (in - atomic_load(&qg_out[row]) >= QG_ROOM) usleep(200);
    qg_rows[row][in % QG_ROOM] = s;
    atomic_store(&qg_in[row], in + 1);
    // Else the row's thread is not through with the row and finds the step by itself.
    if (atomic_load(&qg_out[row]) == in) dispatch_semaphore_signal(qg_there[row]);
}

static void qg_wait(int row, id queue4, id<MTLSharedEvent> event, u64 value) API_AVAILABLE(macos(26.0))
{
    qg_give(row, (struct qg_step){ .kind = QG_WAIT, .side = -1, .queue = queue4, .event = event, .value = value });
}

static void qg_tell(int row, id queue4, id<MTLSharedEvent> event, u64 value) API_AVAILABLE(macos(26.0))
{
    qg_give(row, (struct qg_step){ .kind = QG_TELL, .side = -1, .queue = queue4, .event = event, .value = value });
}

// This queue goes on when command buffer `number` of the other one is done.
static void qg_follow(int row, id queue4, int side, u64 number) API_AVAILABLE(macos(26.0))
{
    qg_give(row, (struct qg_step){ .kind = QG_WAIT, .side = side, .number = number, .queue = queue4,
                                   .event = qg_sides[side].done, .value = number });
}

static int qg_traces;         // the command buffer that is being encoded for the main queue traces rays
static int qg_near;           // so many after the last one that did take turns as well

// A command buffer for the main queue.
static void qg_hand_main(id queue4, id<MTL4CommandBuffer> cb, MTL4CommitOptions *options) API_AVAILABLE(macos(26.0))
{
    if (!qg_on) {
        [(id<MTL4CommandQueue>)queue4 commit:&cb count:1 options:options];
        return;
    }
    struct qg_side *side = &qg_sides[QG_MAIN];
    const u64 number = ++side->given;
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> fb) { (void)fb; qg_came(QG_MAIN, number); }];
    struct qg_step s = { .kind = QG_HAND, .side = -1, .queue = queue4, .what = cb, .options = options, .own = number };
    const int turns = qg_turns();
    if (turns == 1 || (turns == 2 && (qg_traces || qg_near > 0))) { s.side = QG_MAIN; s.number = number - 1; }
    qg_near = qg_traces ? QG_NEAR : qg_near > 0 ? qg_near - 1 : 0;
    qg_traces = 0;
    qg_give(QG_MAIN, s);
    qg_tell(QG_MAIN, queue4, side->done, number);
}

// Waits until a row is empty, for whoever is about to use its queue directly. 0: it is not after `limit_ns`.
static int qg_flush(int row, u64 limit_ns)
{
    const u64 from = now_ns();
    while (atomic_load(&qg_out[row]) != atomic_load(&qg_in[row])) {
        if (now_ns() - from > limit_ns) return 0;
        usleep(100);
    }
    return 1;
}

// A command buffer can be reported, and its slot be taken again, before the row's thread is back from the commit.
static void qg_settled(void)
{
    while (atomic_load(&qg_handing)) sched_yield();
}
