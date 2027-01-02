#!/bin/sh
# The look at the window's size while the game presents (`refit_layer`, tools/macos/metal-bridge.sh): a main thread that
# is busy holds the presenting thread for 100 ms at most and once, and the look is still done later. No window, no GPU.
set -eu
REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/winmac-window-look.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
{
    cat <<'OBJC'
#import <Foundation/Foundation.h>
#include <assert.h>
#include <stdatomic.h>
#include <time.h>
#include <unistd.h>
static _Atomic int looks;
static void fit_layer_main(void) { assert(NSThread.isMainThread); atomic_fetch_add(&looks, 1); }
OBJC
    sed -n '/^static void refit_layer(void)/,/^}/p' "$REPO/tools/macos/metal-bridge.sh"
    cat <<'OBJC'
static double now(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }
int main(void)
{
    static _Atomic int step;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^{
        // The main thread is busy: one wait with an end, and none while that look is still to come.
        double t = now();
        refit_layer();
        double first = now() - t;
        t = now();
        for (int i = 0; i < 100; i++) refit_layer();
        double more = now() - t;
        assert(atomic_load(&looks) == 0);
        assert(first > 0.09 && first < 1 && more < 0.05);
        atomic_store(&step, 1);
        // It is free again: the late look is done, and the next one is waited for.
        dispatch_sync(dispatch_get_main_queue(), ^{});
        assert(atomic_load(&looks) == 1);
        refit_layer();
        assert(atomic_load(&looks) == 2);
        printf("window-look: PASS (busy main thread: %.0f ms, then %.3f ms for 100 more)\n", first * 1e3, more * 1e3);
        exit(0);
    });
    double t = now();
    while (!atomic_load(&step)) { assert(now() - t < 5); usleep(1000); }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5, false);
    puts("window-look: the look was never done");
    return 1;
}
OBJC
} > "$TMP/test.m"
/usr/bin/clang -arch arm64 -mmacosx-version-min=15.0 -O2 -fobjc-arc -Wall -Werror -x objective-c "$TMP/test.m" \
    -framework Foundation -o "$TMP/test"
"$TMP/test"
