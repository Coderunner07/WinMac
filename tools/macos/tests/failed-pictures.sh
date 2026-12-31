#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# WINMAC_HIDE_FAILED_PICTURES (tools/metal/bridge/failed-pictures.h) without a GPU: orders that end when the test says so, well or not. Nothing may be held before the first failure, and everything has to be named to the
# screen in its order; behind one no picture whose drawing failed may show, and after a while without another nothing is held again. The same with the switch off has to show the failed ones, or this tests nothing.
set -eu
REPO="$(cd "$(dirname "$0")/../../.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/winmac-failed-pictures.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/test.m" <<'OBJC'
#import <Foundation/Foundation.h>
#include <pthread.h>
#include <time.h>
#include <unistd.h>
typedef unsigned long long u64;
static u64 now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
#define FP_WATCHED 0.4
#include "failed-pictures.h"
#define IS(x, ...) do { if (!(x)) { printf("failed-pictures: not so (line %d, %s) ", __LINE__, #x); printf("" __VA_ARGS__); printf("\n"); _exit(1); } } while (0)
static int shown[4000], shown_n, dropped[4000], dropped_n;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static void sees(int *list, int *n, int k) { pthread_mutex_lock(&lock); list[(*n)++] = k; pthread_mutex_unlock(&lock); }
static int has(const int *list, int n, int k) { int is = 0; for (int i = 0; i < n; i++) is += list[i] == k; return is; }
// Picture `k`, whose order is over after `us`. Returns whether it was named at once, on this thread.
static int picture(int k, int us, int well)
{
    WinMacDrawn *const d = fp_watches();
    pthread_t me = pthread_self();
    __block int at_once = 0;
    void (^over)(void) = ^{ fp_drawn(d, well); };
    if (us < 0) { }                                  // nobody ever tells of it
    else if (us) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, us * 1000ll), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), over);
    fp_shows(d, ^{ at_once = pthread_equal(me, pthread_self()); sees(shown, &shown_n, k); }, ^{ sees(dropped, &dropped_n, k); });
    if (!us) over();
    return at_once;
}
static void settles(void) { for (int i = 0; i < 4000 && atomic_load(&fp_line_has); i++) usleep(1000); usleep(30000); }
int main(void)
{
    @autoreleasepool {
        const int on = getenv("WINMAC_HIDE_FAILED_PICTURES") != NULL;
        int k = 0;
        for (; k < 200; k++) IS(picture(k, 500, 1), "picture %d was held though none ever failed", k);
        settles();
        // The first failure: known when it is on its way
        const int first = k++;
        IS(picture(first, 1000, 0) && (usleep(20000), 1));
        // From here on: every fifth fails, and some orders take longer than the ones behind them
        int bad = 0, slow = 0;
        const int from = k;
        for (; k < from + 60; k++) { const int well = k % 5 != 0; bad += !well; slow += !picture(k, 200 + (k * 7919) % 4000, well); usleep(500); }
        settles();
        IS(has(shown, shown_n, first) == 1, "the first one cannot be had back");
        if (!on) {
            IS(!slow && !dropped_n && shown_n == k, "with the switch off all are shown as ever");
            puts("failed-pictures: off, and every failed picture was shown");
            return 0;
        }
        IS(slow == 60, "%d of 60 waited until they were drawn", slow);
        for (int i = from; i < k; i++) IS(has(shown, shown_n, i) == (i % 5 != 0) && has(dropped, dropped_n, i) == (i % 5 == 0), "picture %d", i);
        IS(dropped_n == bad && atomic_load(&fp_shown_bad) == 1);
        for (int i = 1; i < shown_n; i++) IS(shown[i] > shown[i - 1], "picture %d behind %d", shown[i], shown[i - 1]);
        // One nobody tells of is let go after a second, and holds up those behind it for no longer
        const double t = now_ns() * 1e-9;
        const int never = k++, behind = k++;
        picture(never, -1, 1);
        picture(behind, 500, 1);
        settles();
        IS(!has(shown, shown_n, never) && has(shown, shown_n, behind) == 1 && now_ns() * 1e-9 - t < 1.5);
        // Without another failure nothing is held again. The one that comes first does not overtake those that are still held.
        fp_drawn(nil, 0);
        const int held = k++;
        picture(held, 420000, 1);
        usleep(405000);
        IS(!fp_watches());
        const int next = k++;
        IS(!picture(next, 100, 1), "it would have overtaken picture %d", held);
        settles();
        IS(shown[shown_n - 1] == next && shown[shown_n - 2] == held);
        IS(picture(k++, 100, 1) && shown[shown_n - 1] == k - 1, "held for good");
        puts("failed-pictures: PASS");
        fflush(NULL);
        _exit(0);
    }
}
OBJC
/usr/bin/clang -O1 -fobjc-arc -Wall -Wno-unused-function -Werror -I"$REPO/tools/metal/bridge" "$TMP/test.m" -framework Foundation -o "$TMP/test"
"$TMP/test" 2> "$TMP/off"
WINMAC_HIDE_FAILED_PICTURES=1 "$TMP/test" 2> "$TMP/log" || { cat "$TMP/log"; exit 1; }
[ ! -s "$TMP/off" ] && [ "$(grep -c 'failed behind its present' "$TMP/log")" -ge 1 ] && grep -q 'a picture whose drawing failed is not shown (12 so far)' "$TMP/log" || { cat "$TMP/off" "$TMP/log"; exit 1; }
