#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# A steady rate with AMD Redstone (tools/metal/bridge/redstone-steady.h), worked out without a screen: titles of 14 to 60 pictures a second that tremble, stop and change, networks that take longer than expected, and
# screens of 60 and 120 Hz. What shows has to come evenly, in order, and each picture has to show what belongs to its time.
set -eu
cd "$(dirname "$0")/../../.."
check=$(mktemp "${TMPDIR:-/tmp}/winmac-steady.XXXXXX")
trap 'rm -f "$check"' EXIT
clang -std=c11 -O1 -Wall -Werror -Wno-unused-function -fsanitize=bounds -fsanitize-trap=bounds -x c -o "$check" - <<'C'
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "tools/metal/bridge/redstone-steady.h"
static double chance(void) { return rand() / (RAND_MAX + 1.0); }
typedef struct { double rate, error, uneven, wait, real; int shown, late, gaps; } Got;
// `tremble`: a share of the title's picture. `wrong`: how much later than expected the networks are at times (s). `way`: from asking to the screen.
static Got run(double fps, double tremble, double wrong, int target, double hz, double way, int hitches)
{
    enum { PICTURES = 1500 };
    FGSteady s = {0};
    const double least = 1 / hz;
    double now = 100, title = 0, before = 0, named = 0, last_shown = 0, last_step = 0, first = 0, last = 0, offset = 0;
    Got g = {0};
    srand(7);
    for (int k = 0; k < PICTURES; k++) {
        double dt = (1 + tremble * (2 * chance() - 1)) / fps;
        if (hitches && k % 400 == 399) dt *= 4;
        now += dt;
        before = title;
        title += dt;
        const int made = steady_next(&s, dt, now, k > 0, target, least);
        assert(made >= 1 && made <= PLAN_ROOM);
        if (!k) continue;
        FGPair p = { .steady = 1 };
        const double expected = now + 0.011, ready = expected + (chance() < 0.1 ? wrong : 0.001 * chance());
        steady_pair(&s, &p, expected);
        assert(p.planned && p.row && p.n <= made && (p.n || p.unseen || s.plan.count == 1));
        for (int i = 0; i <= p.n; i++) {
            const int real = i == p.n;
            if (real && p.unseen) { steady_shown(&s, &p, 1, 0, least); continue; }
            const double at = real ? p.real : p.at[i], part = real ? 1 : p.part[i];
            assert(at > named - 1e-9 && part > 0 && part <= 1);                 // never two for one time, nor the wrong way round
            if (!real && ready + 0.0015 > steady_last(&p, i, s.plan.step)) { g.late++; steady_shown(&s, &p, 0, 0, least); continue; }
            named = at;
            double on = ceil((fmax(at, ready + 0.0015) + way) * hz - 1e-6) / hz;
            if (on <= last_shown) on = last_shown + least;
            steady_shown(&s, &p, real, on, least);
            const double shows = before + (title - before) * part;              // the title's time that is seen
            if (k > 300 && !(hitches && k % 400 < 60)) {
                if (last_shown > 0) {
                    const double step = on - last_shown;
                    if (last_step > 0) g.uneven += fabs(step - last_step);
                    g.gaps += step > 1.6 * fmax(1.0 / target, least);
                    last_step = step;
                }
                if (!first) { first = on; offset = on - shows; }
                offset += 0.02 * (on - shows - offset);
                g.error += fabs(on - shows - offset);
                g.wait += on - now;
                g.real += real;
                g.shown++;
                last = on;
            } else last_step = 0;
            last_shown = on;
        }
        steady_done(&s, &p, ready);
    }
    g.rate = (g.shown - 1) / (last - first);
    g.error *= 1e3 / g.shown; g.uneven *= 1e3 / g.shown; g.wait *= 1e3 / g.shown; g.real /= g.shown;
    return g;
}
int main(void)
{
    static const double titles[] = { 14, 18, 20, 21.7, 23, 24, 25.3, 27, 30, 33, 41, 50, 60 };
    for (int h = 0; h < 2; h++) for (int t = 0; t < 2; t++) for (unsigned i = 0; i < sizeof titles / sizeof *titles; i++) {
        const double hz = h ? 60 : 120;
        const int target = t ? 80 : 60;
        if (target > hz) continue;
        const Got g = run(titles[i], 0.08, 0.003, target, hz, 0.004, 0);
        printf("%4.1f to %d on %3.0f Hz: %.1f a second, %4.1f ms from step to step, each %.1f ms off its time, %d left out, %.0f ms after the call, %2.0f %% the title's own\n",
               titles[i], target, hz, g.rate, g.uneven, g.error, g.late, g.wait, 100 * g.real);
        const double most = titles[i] * (PLAN_ROOM + 1), want = target < most ? target : most;
        assert(fabs(g.rate - want) < 0.03 * want);
        if (!t && titles[i] > 15) { assert(g.uneven < 1.2 && g.error < 3); assert(g.gaps * 100 <= g.shown); }
        assert(g.late * 50 <= g.shown);
    }
    // Networks that are late at times, a title that trembles more, and one that stops now and then.
    const Got late = run(23, 0.08, 0.009, 60, 120, 0.004, 0), shakes = run(23, 0.25, 0.003, 60, 120, 0.004, 0), stops = run(23, 0.08, 0.003, 60, 120, 0.004, 1);
    printf("late networks: %.1f ms, %d left out, waits %.0f ms; trembling: %.1f ms, %.1f off; stops: %.1f ms, %d left out\n", late.uneven, late.late, late.wait, shakes.uneven, shakes.error, stops.uneven, stops.late);
    assert(late.uneven < 1.5 && late.late * 50 <= late.shown && shakes.uneven < 2 && stops.uneven < 1.5);
    puts("redstone steady: PASS");
}
C
"$check"
