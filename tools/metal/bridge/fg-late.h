// SPDX-License-Identifier: GPL-3.0-or-later
// The window is asked for a picture only when there is something to show in it (WINMAC_FG_LATE, on unless 0, and only while AMD Redstone makes the pictures in between). Included by metal-bridge.sh ahead of present().
//
// A window has three pictures to go round. One is on the screen, and both of a pair, the made one and the title's own, are taken from the other two when the title presents, long before either is drawn. So the next
// pair gets something to draw to only when the title's picture ahead of it shows, and all that it takes to make a picture in between has to fit into the time from there until half a picture later (redstone-spare.h).
// For more than one made picture in between there is no room at all.
//
// With this both are drawn to textures of the bridge's own, as large as the window's pictures and in their format. A thread of its own waits until one is drawn, asks the window then, copies it and names the time at
// which it is to show. It does so in the order in which they were named, so nothing overtakes. Whoever asked for a picture of the window gets a WinMacLate in its place. It answers to all that one of the window's is
// asked here: it has a texture, is told when to show, and tells when it did.
//
// One thing the window did beside that has to be done here: by keeping its pictures back it held up a title that keeps the GPU busy all the time. Without that such a title runs ahead of the screen for as long as
// there are textures, and what the player does shows twice as late. See fl_lets.
//
// It costs one copy for each picture that shows, and memory for as many as are drawn and not copied yet: 6 textures, 8 or 10 with more than one made picture ahead of each real one (WINMAC_FG_PICTURES), and two or more
// besides while the GPU draws nothing for longer than a picture of the title's.
//
// With more than one there may be no time to spare on the screen: one that is late pushes all behind it. So each of those is named with the time until which it is worth while, and one that is not with the window by
// then is left out. The title's own never is.
//
// Nothing here waits for ever: a picture whose order does not come back within a second counts as lost, and the title gets no texture then instead of standing still.
#pragma once
#include "redstone-deadline.h"
#include "redstone-pacing.h"
#include "redstone-steady.h"
#include "window-reuse.h"

enum { FL_PAIRS = 6, FL_MOST = 2 * (PLAN_ROOM + 1) + 4 };          // so many textures at the most: two pairs, one that is being copied, and two or more that only the title's own may have
#define FL_SHARE 0.7                                // of the time from one pair to the next the title is held from when the GPU began with the one before. The window did so for about as much
#define FL_MOST_HELD 1.25                           // and for so many pictures of its own at the most, whatever the GPU does
#define FL_HOLD 0.040                               // s of it at the most
#define FL_LOST 1.0                                 // s

// WINMAC_FG_PICTURES=3 or 4 (2 unless set), or the settings menu's multiplier: so many pictures the window shows for each of the title's at the most, with that one.
static _Atomic int fg_pictures_asked;               // the menu's: 2, 3 or 4, and 0 for what the environment says
static void fg_pictures_ask(int n) { atomic_store(&fg_pictures_asked, n >= 2 && n <= 4 ? n : 0); }
static int fg_pictures(void)
{
    static int most;
    const int asked = atomic_load(&fg_pictures_asked);
    if (asked) return asked;
    if (!most) { const char *e = getenv("WINMAC_FG_PICTURES"); most = !e ? 2 : !strcmp(e, "3") ? 3 : !strcmp(e, "4") ? 4 : 2; }
    return most;
}
static int fl_asked(void)
{
    static int on = -1;
    if (on < 0) { const char *e = getenv("WINMAC_FG_LATE"); on = !e || strcmp(e, "0") != 0; }
    return on;
}

@interface WinMacLate : NSObject { @public
    id<MTLTexture> picture;                         // what it is drawn to
    BOOL unseen;                                    // it only has its place in the line, and never shows (redstone-steady.h)
    int place;                                      // which of the textures that is, -1: it is copied, and somebody else's by now
    double at, after, shown;                        // when it is to show (0: at once), or for how long the one before it does at the least; and when it did (0: never)
    double (^when)(double got);                     // asked in place of `at` once the window has something to copy it to, at `got`: when it is to show (WINMAC_FG_AT_ONCE). nil: nobody knows better. Of the thread once it is named
    double last;                                    // until when the window has to have it, or it is left out. 0: it never is
    double got;                                     // when the window had something to copy it to (0: it has not been asked)
    double named;                                   // when it came into the line
    double copied;                                  // when the GPU was done with its copy to the window (0: not yet). Under fl_lock, like `seen`
    double seen;                                    // when that one showed (0: not yet)
    NSMutableArray *told;                           // who wants to hear when it showed
    _Atomic int drawn;                              // 1: the order that draws it is over, -1: that was lost
    _Atomic int over;                               // the window has it, or never will
}
- (instancetype)initAt:(int)where;
- (void)isDrawn:(int)how;
- (void)leftOut;
@end

static pthread_mutex_t fl_lock = PTHREAD_MUTEX_INITIALIZER;        // these, and `drawn` where somebody waits for it
static pthread_cond_t fl_news = PTHREAD_COND_INITIALIZER;
static NSMutableArray<WinMacLate *> *fl_due;        // named and not copied yet, in that order
static int fl_open;                                 // so many were given out that are not over
static unsigned fl_handed, fl_through;              // pairs whose first order went to the GPU, and how many of those it has begun with and is through with
static double fl_began, fl_pace;                    // when it began with the last of them, and how far apart these are
static int fl_new;                                  // a pair begins, and none of its orders is with the GPU. The presenting thread's
static struct { __strong id<MTLTexture> of; int used; } fl_places[FL_MOST];
static int fl_taken;                                // so many are used. Under fl_lock
static _Atomic int fl_more;                         // so many made ones of those that may be left out have come to the window since the counter looked
static id<MTLCommandQueue> fl_queue;
static _Atomic int fl_ever;                         // a picture went this way
static int fl_ahead;                                // the thread asks the window for the next picture as soon as it is done with one, for the title waits for that (fl_lets). Under fl_lock
static int fl_going;                                // the usual way is on again: whose place comes free now gives its texture back. Under fl_lock
static struct { double since, waits, longest, copies, spare, least; int n, lost, passed, both, broken; } fl_told;      // for the log, under fl_lock

static void fl_wait(double seconds) { pthread_cond_timedwait_relative_np(&fl_news, &fl_lock, &(struct timespec){ (time_t)seconds, (long)((seconds - floor(seconds)) * 1e9) }); }
static double fl_clock(void) { return now_ns() * 1e-9; }

@implementation WinMacLate
- (instancetype)init { if ((self = [super init])) { place = -1; over = 1; } return self; }
- (instancetype)initAt:(int)where
{
    if ((self = [super init])) {
        place = where;
        pthread_mutex_lock(&fl_lock);
        fl_open++;
        pthread_mutex_unlock(&fl_lock);
    }
    return self;
}
// The first to say so is right: an order that comes back later is that of one that was left out.
- (void)isDrawn:(int)how
{
    pthread_mutex_lock(&fl_lock);
    if (!atomic_load(&drawn)) atomic_store(&drawn, how);
    pthread_cond_broadcast(&fl_news);
    pthread_mutex_unlock(&fl_lock);
}
- (void)isOver
{
    if (atomic_exchange(&over, 1)) return;
    [self isDrawn:-1];
    pthread_mutex_lock(&fl_lock);
    fl_open--;
    pthread_cond_broadcast(&fl_news);
    pthread_mutex_unlock(&fl_lock);
}
- (id<MTLTexture>)texture { return picture; }
- (CFTimeInterval)presentedTime { return shown; }
- (void)addPresentedHandler:(void (^)(id<MTLDrawable>))h { if (!told) told = [NSMutableArray new]; [told addObject:[h copy]]; }
- (void)presentAtTime:(CFTimeInterval)t
{
    at = t;
    named = fl_clock();
    pthread_mutex_lock(&fl_lock);
    [fl_due addObject:self];
    pthread_cond_broadcast(&fl_news);
    pthread_mutex_unlock(&fl_lock);
}
- (void)present { [self presentAtTime:0]; }
- (void)presentAfterMinimumDuration:(CFTimeInterval)t { after = t; [self presentAtTime:0]; }
// The place is somebody else's from here on.
- (void)leaves
{
    id<MTLTexture> gone = nil;
    pthread_mutex_lock(&fl_lock);
    const int was = place;
    place = -1;
    if (was >= 0) {
        fl_places[was].used = 0;
        fl_taken--;
        pthread_cond_broadcast(&fl_news);           // fl_next may wait for it
        if (fl_going) { gone = fl_places[was].of; fl_places[was].of = nil; }
    }
    pthread_mutex_unlock(&fl_lock);
    if (gone) unresident(gone);
}
// It is not to show after all: who wanted to hear when it did hears that, as from one of the window's. What it is drawn to stays taken for as long as somebody has it: the order that draws it may be on its way.
- (void)leftOut
{
    [self isOver];
    NSArray *const all = told;
    told = nil;
    if (!all.count) return;
    WinMacLate *const none = [WinMacLate new];      // in its place: this one may be going
    for (void (^h)(id<MTLDrawable>) in all) h((id)none);
}
- (void)dealloc { [self leaves]; [self leftOut]; }
@end

static int fl_is(id d) { return d && [d isKindOfClass:WinMacLate.class]; }
static double fl_got(id d) { return fl_is(d) ? ((WinMacLate *)d)->got : 0; }
static int fl_counts(id d) { return fl_is(d) && ((WinMacLate *)d)->last > 0; }        // the counter hears of it here (fl_more), for it may be left out yet
// The order that draws it is over, from whatever thread. Nothing for one of the window's own.
static void fl_is_drawn(id d, int well) { if (fl_is(d)) [(WinMacLate *)d isDrawn:well ? 1 : -1]; }
// The first order of a pair is about to go to the GPU: 1, and then fl_begun is to be called when that is over. 0: it is not the first, or this way is not on.
static int fl_first(void)
{
    if (!fl_new) return 0;
    fl_new = 0;
    pthread_mutex_lock(&fl_lock);
    fl_handed++;
    pthread_mutex_unlock(&fl_lock);
    return 1;
}
static void fl_begun(double from)
{
    pthread_mutex_lock(&fl_lock);
    if ((int)(fl_handed - fl_through) > 0) fl_through++;
    const double at = from > 0 ? from : fl_clock(), every = at - fl_began;
    // A faster scene counts soon: until then the title is held for longer than the GPU has work.
    if (fl_began > 0 && every > 0 && every < 0.5) fl_pace = fl_pace > 0 ? fl_pace + (every < fl_pace ? 0.6 : 0.2) * (fmin(every, 2 * fl_pace) - fl_pace) : every;
    fl_began = at;
    pthread_cond_broadcast(&fl_news);
    pthread_mutex_unlock(&fl_lock);
}

// The copy: texel by texel, for whatever format the window has. Light of HDR and codes of any other go through as they are.
static id<MTLRenderPipelineState> fl_program(MTLPixelFormat format)
{
    static NSMutableDictionary *all;                // under `lock`
    static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
    pthread_mutex_lock(&lock);
    if (!all) all = [NSMutableDictionary new];
    id<MTLRenderPipelineState> p = all[@(format)];
    pthread_mutex_unlock(&lock);
    if (p) return p;
    NSError *e = nil;
    id<MTLLibrary> const library = [device newLibraryWithSource:
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        @"vertex float4 v(uint i [[vertex_id]]) { return float4(i == 1 ? 3.0f : -1.0f, i == 2 ? 3.0f : -1.0f, 0, 1); }\n"
        @"fragment float4 f(float4 at [[position]], texture2d<float, access::read> t [[texture(0)]]) {\n"
        @"    return t.read(min(uint2(at.xy), uint2(t.get_width(), t.get_height()) - 1u));\n}\n" options:nil error:&e];
    MTLRenderPipelineDescriptor *const d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = [library newFunctionWithName:@"v"];
    d.fragmentFunction = [library newFunctionWithName:@"f"];
    d.colorAttachments[0].pixelFormat = format;
    p = library ? [device newRenderPipelineStateWithDescriptor:d error:&e] : nil;
    if (p) {
        pthread_mutex_lock(&lock);
        all[@(format)] = p;
        pthread_mutex_unlock(&lock);
    } else { static int said; if (!said++) fprintf(stderr, "winmac_metal: WINMAC_FG_LATE: no program for the window's format %lu: %s\n", (unsigned long)format, e.localizedDescription.UTF8String ?: "?"); }
    return p;
}
// Both are known, the end of the copy and when it showed, in whatever order they came: did the screen begin with a picture that was not all there? Where nothing else is on the screen it may (redstone-pacing.h), and what is
// seen then is broken: new above, and what was there before below. fl_lock held.
static void fl_whole(const WinMacLate *l)
{
    if (!(l->copied > 0) || !(l->seen > 0)) return;
    const double spare = l->seen - l->copied;
    fl_told.least = fl_told.both++ ? fmin(fl_told.least, spare) : spare;
    fl_told.spare += spare;
    fl_told.broken += spare < 0;
}
static void fl_tells(WinMacLate *l, double time)
{
    pthread_mutex_lock(&fl_lock);
    l->seen = time;
    fl_whole(l);
    pthread_mutex_unlock(&fl_lock);
    l->shown = time;
    NSArray *const all = l->told;
    l->told = nil;
    for (void (^h)(id<MTLDrawable>) in all) h((id)l);
}
// It came too late: the one behind it would have to wait for it.
static int fl_passes(WinMacLate *l)
{
    if (!(l->last > 0) || fl_clock() <= l->last) return 0;
    pthread_mutex_lock(&fl_lock);
    fl_told.passed++;
    pthread_mutex_unlock(&fl_lock);
    [l leftOut];
    return 1;
}
static __strong id<CAMetalDrawable> fl_kept;        // what the window gave for one that was too late by then: the next one gets it. Of the thread
static double fl_named;                             // the time the last one was named for. Of the thread
// Asks the window, copies and names it. On the thread.
static void fl_copies(WinMacLate *l)
{
    if (fl_passes(l)) return;
    const double asked = fl_clock();
    id<CAMetalDrawable> const d = fl_kept ?: wr_next(layer);
    fl_kept = nil;
    // The window gives one back as soon as it is its turn, and that may be before the screen is done with it.
    if (d && wr_hold() >= 0) wr_waits(d, wr_hold());
    if (d && fl_passes(l)) { fl_kept = d; return; }
    const double got = l->got = fl_clock();
    id<MTLRenderPipelineState> const program = d ? fl_program(d.texture.pixelFormat) : nil;
    id<MTLCommandBuffer> const cb = program ? [fl_queue commandBuffer] : nil;
    if (!cb) return;                                // it is let go of, and says itself that it was not shown
    const u64 put = wr_goes(d);
    MTLRenderPassDescriptor *const pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = d.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> const e = [cb renderCommandEncoderWithDescriptor:pass];
    [e setRenderPipelineState:program];
    [e setFragmentTexture:l->picture atIndex:0];
    [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [e endEncoding];
    [d addPresentedHandler:^(id<MTLDrawable> x) { fl_tells(l, x.presentedTime); }];
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        const int well = done.status == MTLCommandBufferStatusCompleted;
        [l leaves];
        wr_begins(put, well ? done.GPUStartTime : 0);
        gg_note("copy to the window", done.kernelStartTime, done.GPUStartTime, done.GPUEndTime);
        if (!well) {
            if (error_word) atomic_fetch_add(error_word, 1);
            note_present_error(done.error);
            static _Atomic int said;
            if (atomic_fetch_add(&said, 1) < 4) fprintf(stderr, "winmac_metal: the copy of a picture for the window failed: code %ld, %s\n", (long)done.error.code, done.error.localizedDescription.UTF8String ?: "?");
        } else if (gpu_word && done.GPUEndTime > done.GPUStartTime) atomic_fetch_add(gpu_word, (u64)((done.GPUEndTime - done.GPUStartTime) * 1e9));
        pthread_mutex_lock(&fl_lock);
        l->copied = well ? done.GPUEndTime : 0;
        fl_whole(l);
        fl_told.copies += well ? done.GPUEndTime - got : 0;
        fl_told.n++;
        fl_told.lost += !well;
        fl_told.waits += got - asked;
        fl_told.longest = fmax(fl_told.longest, got - asked);
        const double now = fl_clock();
        if (!fl_told.since) fl_told.since = now;
        const int say = now - fl_told.since >= 30;
        typeof(fl_told) t = fl_told;
        if (say) { memset(&fl_told, 0, sizeof fl_told); fl_told.since = now; }
        pthread_mutex_unlock(&fl_lock);
        if (say) fprintf(stderr, "winmac_metal: the window was asked late for %d pictures (%.0f s): it gave one after %.1f ms, %.1f at most; %d lost, %d made ones came too late and were left out; "
                         "copied %.1f ms after that, %.1f ms ahead of showing, %.1f at the least; %d of %d showed before their copy was done\n",
                         t.n, now - t.since, t.waits * 1e3 / t.n, t.longest * 1e3, t.lost, t.passed, t.copies * 1e3 / t.n, t.both ? t.spare * 1e3 / t.both : 0.0, t.least * 1e3, t.broken, t.both);
    }];
    [cb commit];
    // What presentDrawable: does when the order is scheduled, but on this thread: so the window hears of them one after the other whatever threads macOS has for that, and nobody can come ahead of this one afterwards (fl_drain).
    [cb waitUntilScheduled];
    // And none for a time ahead of the one before it: that would be seen the wrong way round. Where a plan begins behind pictures that had none it can come to that.
    double at = l->when ? l->when(got) : l->at;
    l->when = nil;
    if (!(l->after > 0) && got < fl_named && at < fl_named + 0.002) at = fl_named + 0.002;
    fl_named = at;
    if (at > 0) [d presentAtTime:at];
    else if (l->after > 0) [d presentAfterMinimumDuration:l->after];
    else [d present];
    if (l->last > 0) atomic_fetch_add(&fl_more, 1);
}
static void *fl_thread(void *none)
{
    (void)none;
    pthread_setname_np("winmac-window");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    if (!rs_deadline(1, 4)) fprintf(stderr, "winmac_metal: WINMAC_FG_LATE: macOS gives its thread no deadline, so pictures may show late\n");
    for (;;) @autoreleasepool {
        pthread_mutex_lock(&fl_lock);
        WinMacLate *l;
        for (double empty = fl_clock(); !(l = fl_due.firstObject) || !atomic_load(&l->drawn);) {
            if (l && fl_clock() - l->named > FL_LOST) { atomic_store(&l->drawn, -1); break; }       // a queue that was given up tells nobody
            if (!l && (!fl_ahead || fl_clock() - empty > 0.2)) fl_kept = nil;           // nobody is there to get it, or nobody came: so the window has it back
            if (l || fl_kept) fl_wait(0.2);
            else pthread_cond_wait(&fl_news, &fl_lock);
        }
        [fl_due removeObjectAtIndex:0];
        pthread_mutex_unlock(&fl_lock);
        if (l->unseen) [l leftOut];
        else if (atomic_load(&l->drawn) > 0) fl_copies(l);
        pthread_mutex_lock(&fl_lock);
        const int ahead = fl_ahead && !fl_due.count;
        pthread_mutex_unlock(&fl_lock);
        if (ahead && !fl_kept) fl_kept = wr_next(layer);
        [l isOver];
    }
    return NULL;
}
// macOS wakes an ordinary thread later than it asked to be, and the more so the longer it sleeps; a thread with a deadline it wakes on time. The title's is not made one for this: one of our own looks at the clock for it.
// For one thread at a time, the presenting one.
static dispatch_semaphore_t fl_asleep, fl_awake;
static double fl_rise;                              // s from now. fl_asleep hands it over
static void *fl_alarm(void *none)
{
    pthread_setname_np("winmac.alarm");
    mach_timebase_info_data_t base;
    mach_timebase_info(&base);
    const double ms = 1e6 * base.denom / base.numer;
    thread_time_constraint_policy_data_t p = { .period = 0, .computation = (uint32_t)(0.3 * ms), .constraint = (uint32_t)ms, .preemptible = 1 };
    thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    for (;;) {
        dispatch_semaphore_wait(fl_asleep, DISPATCH_TIME_FOREVER);
        mach_wait_until(mach_absolute_time() + (u64)(fl_rise * 1e3 * ms));
        dispatch_semaphore_signal(fl_awake);
    }
    return none;
}
static void fl_sleep(double seconds)
{
    static dispatch_once_t once;
    static int there;
    dispatch_once(&once, ^{
        fl_asleep = dispatch_semaphore_create(0);
        fl_awake = dispatch_semaphore_create(0);
        pthread_t t;
        there = !pthread_create(&t, NULL, fl_alarm, NULL);
        if (there) pthread_detach(t);
    });
    if (!there) { al_sleep(seconds); return; }
    fl_rise = seconds;
    dispatch_semaphore_signal(fl_asleep);
    dispatch_semaphore_wait(fl_awake, DISPATCH_TIME_FOREVER);
}
// Ahead of a pair, on the title's thread: until the GPU has begun with the pair before and FL_SHARE of the time from one to the next has passed. It is at the title's work for this pair by then, and there is enough of
// that left for the title to be back with the next. It never takes longer than about one picture of the title's: where the GPU is busy with something else for longer, there are textures left for the title to go on.
// Returns the ns it took.
// `bare`: the title fills the screen by itself (plan_bare). Then all of its pictures have to be with the window first, and that has to have another one: what the title waited for before there were textures of our own.
static double fl_until(double called)               // so long the title is held at the most, for all of this together
{
    pthread_mutex_lock(&fl_lock);
    const double until = called + (fl_pace > 0 ? fmin(fmax(FL_MOST_HELD * fl_pace, 0.010), FL_HOLD) : FL_HOLD);
    pthread_mutex_unlock(&fl_lock);
    return until;
}
static double fl_share_held;                        // how much of the last hold was for FL_SHARE, on purpose, and not for anybody (s). The presenting thread's
static u64 fl_lets(int bare, double until)
{
    const u64 began = now_ns();
    pthread_mutex_lock(&fl_lock);
    fl_ahead = bare;
    while (((int)(fl_handed - fl_through) > 0 || (bare && fl_open > 0)) && fl_clock() < until) fl_wait(fmax(0.0001, 0.6 * (until - fl_clock())));     // in parts: one long wait would end well behind `until` (fl_sleep)
    fl_through = fl_handed;                         // one that is late, or never comes back, holds up nobody twice
    const double left = fmin(fl_began + fmin(FL_SHARE * fl_pace, FL_HOLD), until) - fl_clock();
    pthread_mutex_unlock(&fl_lock);
    gg_ends("waits until the GPU begins with the pair before", began * 1e-9);
    const double slept = fl_clock();
    if (left > 0) { fl_sleep(fmin(left, FL_HOLD)); gg_woken(slept + fmin(left, FL_HOLD)); gg_ends("held on purpose", slept); }
    fl_share_held = fl_clock() - slept;
    fl_new = 1;
    return now_ns() - began;
}
// In place of -[CAMetalLayer nextDrawable], on the title's thread: it waits until one of the textures is free, until `until`. Behind that there is none for a made picture; for the title's own (`own`) there are spare
// ones, so it only stands on if all of those are taken as well, for a second at the most. `row`: so many pictures this one of the title's gets, its own as well. Where there
// are fewer of them than there could be not all textures are used either: on a screen that is a little slower than the title they fill up, and each is a picture more that the title runs ahead.
static id<CAMetalDrawable> fl_next(int row, double until, int own)
{
    static dispatch_once_t once;
    static int thread;
    dispatch_once(&once, ^{
        pthread_t th;
        fl_due = [NSMutableArray new];
        fl_queue = [device newCommandQueueWithMaxCommandBufferCount:8];
        fl_queue.label = @"winmac.window";
        thread = fl_queue && !pthread_create(&th, NULL, fl_thread, NULL);
        if (thread) pthread_detach(th);
        fprintf(stderr, thread ? "winmac_metal: the window is asked for a picture only when there is one to show (WINMAC_FG_LATE)\n" : "winmac_metal: WINMAC_FG_LATE: off, its thread cannot be made\n");
    });
    if (!thread) return [layer nextDrawable];
    const CGSize size = layer.drawableSize;
    const NSUInteger w = (NSUInteger)size.width, h = (NSUInteger)size.height;
    const MTLPixelFormat format = layer.pixelFormat;
    if (!w || !h) return nil;
    const int usual = fg_pictures() > 2 || row > 2 ? MAX(FL_PAIRS, 2 * row + 2) : FL_PAIRS;
    const double lost = fl_clock() + FL_LOST;
    int place = -1;
    pthread_mutex_lock(&fl_lock);
    while (fl_taken >= usual && fl_clock() < until) fl_wait(fmax(0.0001, 0.6 * (until - fl_clock())));
    while (own && fl_taken >= FL_MOST && fl_clock() < lost) fl_wait(fmax(0.0001, lost - fl_clock()));
    if (fl_taken >= (own ? FL_MOST : usual)) { pthread_mutex_unlock(&fl_lock); return nil; }
    for (int pass = 0; pass < 2 && place < 0; pass++)                  // one that is there already, else any
        for (int i = 0; i < FL_MOST && place < 0; i++) {
            id<MTLTexture> const t = fl_places[i].of;
            if (!fl_places[i].used && (pass || (t && t.width == w && t.height == h && t.pixelFormat == format))) place = i;
        }
    if (place < 0) { pthread_mutex_unlock(&fl_lock); return nil; }
    fl_places[place].used = 1;
    fl_taken++;
    fl_going = 0;
    id<MTLTexture> t = fl_places[place].of;
    pthread_mutex_unlock(&fl_lock);
    WinMacLate *const l = [[WinMacLate alloc] initAt:place];           // from here on the place is free again when that goes
    if (!t || t.width != w || t.height != h || t.pixelFormat != format) {
        MTLTextureDescriptor *const d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:w height:h mipmapped:NO];
        d.storageMode = MTLStorageModePrivate;
        d.hazardTrackingMode = MTLHazardTrackingModeUntracked;       // it is copied when the order that draws it is over, and drawn to again when the copy is
        d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> const old = t;
        t = [device newTextureWithDescriptor:d];
        pthread_mutex_lock(&fl_lock);
        fl_places[place].of = t;
        pthread_mutex_unlock(&fl_lock);
        if (old) unresident(old);
        if (!t) return nil;
        make_resident(t);
    }
    l->picture = t;
    atomic_store(&fl_ever, 1);
    return (id)l;
}
// Whether all that went this way is with the window, or was left out.
static int fl_over(void)
{
    pthread_mutex_lock(&fl_lock);
    const int open = fl_open;
    pthread_mutex_unlock(&fl_lock);
    return !open;
}
// The program of the copy for the window's format, made in the background when it is first asked for: the first picture would wait for it. 0: not yet.
static int fl_ready(void)
{
    static MTLPixelFormat asked;                    // the presenting thread's
    static _Atomic unsigned long there;
    const MTLPixelFormat format = layer.pixelFormat;
    if (atomic_load(&there) == format) return 1;
    if (asked != format) {
        asked = format;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ if (fl_program(format)) atomic_store(&there, format); });
    }
    return 0;
}
// Until all that went this way is with the window, also what is still to be named to it. Whoever asks the window itself again comes behind them then. Not for ever: what is left after that is shown when it can be.
static void fl_drain(void)
{
    if (!atomic_exchange(&fl_ever, 0)) return;
    const double until = fl_clock() + 0.5;
    NSMutableArray<id<MTLTexture>> *const gone = [NSMutableArray new];
    pthread_mutex_lock(&fl_lock);
    fl_ahead = 0;
    while (fl_open > 0 && fl_clock() < until) fl_wait(fmax(0.0001, until - fl_clock()));
    pthread_cond_broadcast(&fl_news);               // the thread gives back what it has of the window's
    fl_going = 1;
    for (int i = 0; i < FL_MOST; i++) if (!fl_places[i].used && fl_places[i].of) { [gone addObject:fl_places[i].of]; fl_places[i].of = nil; }
    pthread_mutex_unlock(&fl_lock);
    for (id<MTLTexture> t in gone) unresident(t);
}
