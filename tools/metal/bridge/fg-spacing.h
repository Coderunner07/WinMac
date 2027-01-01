// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
// The requested minimum is relative to presentation scheduling. The display
// can show a shorter gap, so correct it using the two actual presentation times.
#pragma once
#include <math.h>

typedef struct {
    double correction;
    unsigned long long epoch, last;
} FGSpacing;

// At higher rates a small adjustment can move a pair across a display
// refresh boundary. Keep stock pacing there, with hysteresis around 22 FPS.
static int spacing_active(int active, double interval)
{
    return interval >= (active ? 0.042 : 0.046);
}

// Holding the real frame back lengthens the interval spacing_active looks at,
// so once on it could keep itself on: frames that need less time stayed at 50
// or 66.7 ms (#250, #453). So spacing is left out for a moment now and then. If
// the frames then come clearly faster it stays off for a few minutes, else
// something other than spacing is slow and it returns. Soon and often where the
// GPU needs clearly less than the interval. Seldom where it seems to need it
// all: it clocks down while frames are held back, and looks busy then.
enum { SPACING_SETTLE = 30, SPACING_TRIAL = 30, SPACING_AGAIN = 1200, SPACING_BUSY = 300, SPACING_FREE = 4800 };
typedef struct {
    int on, trial, wait;
    int busy;      // frames until spacing is left out although the GPU seems to need the interval
    int fruitless; // such looks in a row that changed nothing: each doubles the time to the next, up to 8 times
    int free;      // frames it still stays off
    double before; // the interval when it was left out
} SpacingGate;

static int spacing_gate(SpacingGate *g, double interval, double gpu)
{
    if (g->free) {
        --g->free;
        return 0;
    }
    if (g->trial) {
        if (!spacing_active(1, interval)) g->trial = 0;
        else if (!--g->trial) {
            if (interval < 0.92 * g->before) {
                g->free = SPACING_FREE;
                g->fruitless = 0;
                return 0;
            }
            g->on = 1;
            g->wait = SPACING_AGAIN;
            g->busy = SPACING_AGAIN << g->fruitless;
            if (g->fruitless < 3) ++g->fruitless;
        }
        return g->on;
    }
    int was = g->on;
    g->on = spacing_active(was, interval);
    if (!g->on) return 0;
    if (!was) {
        g->wait = SPACING_SETTLE;
        g->busy = SPACING_BUSY;
        g->fruitless = 0;
    }
    if (g->busy) --g->busy;
    if (g->wait) --g->wait;
    else if ((gpu > 0 && gpu < 0.85 * interval) || !g->busy) {
        g->on = 0;
        g->trial = SPACING_TRIAL;
        g->before = interval;
    }
    return g->on;
}

static void spacing_sample(FGSpacing *s, unsigned long long epoch, unsigned long long frame,
                           double target, double generated, double real)
{
    double gap = real - generated;
    if (epoch != s->epoch || frame <= s->last || !(generated > 0 && gap > 0 && gap < 2 * target)) return;
    s->last = frame;
    // Limit changes to one millisecond per pair, and never add more
    // than half the desired gap or 10 ms. Ignore sub-millisecond jitter.
    double error = target - gap;
    if (fabs(error) < 0.0005) return;
    double step = fmax(-0.001, fmin(0.001, error * 0.2));
    s->correction = fmax(-0.004, fmin(fmin(0.010, target * 0.5), s->correction + step));
}

static double spacing_delay(FGSpacing *s, double target, int reset)
{
    if (reset) *s = (FGSpacing){ .epoch = s->epoch + 1 };
    return fmax(0.004, fmin(0.035, target + s->correction));
}
