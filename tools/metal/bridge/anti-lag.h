// SPDX-License-Identifier: GPL-3.0-or-later
// Anti-lag (WINMAC_ANTI_LAG): the title looks at the controller as late as it can without the graphics chip having to wait for the picture. What is shown is
// younger then.
//
// The title makes a picture in three steps: it works out the world, for which it looks at the controller first; it records the picture; and one thread hands
// it over, waits for its clock and presents it. Each step waits for the one behind it to take what it has made. So whatever is slowest, the chip or the clock
// of the title, all steps before it are full, and a press of a button stands in line with two finished pictures ahead of it: 64 ms from the look to the
// handing over, of which the title needs 17 (measured, 30 pictures a second). Here the same wait is moved to where it costs nothing, ahead of the look. AMD's
// Anti-Lag 2 and LatencyFleX follow the same idea; the first lives in a driver for Windows, the second learns by probing. Nothing of either is used.
//
// How late is late enough is worked out for every picture once the chip is done with it: backwards from the moment it began with the pair, over all the
// parts the title handed over, each with the time it took. That tells how much later they could have come with nothing any later (al_room). For how long the
// title's own lists had lain there before they were handed over is known too, and both together are how much later the title could have looked. The next
// picture is given what the last ones needed and a reserve, counted back from the moment the chip will be ready for its pair. That moment is known to 0.8 ms
// on average (measured), and it is worked out again and again while the title is held.
//
// The reserve is the price. What the title needs changes from picture to picture, by 1.2 ms or less for half of them and by 5 or more for one in ten
// (measured). One that needs more finds the chip waiting, where before it would have used up the lead. So the reserve is steered by just that: how long the
// chip waited for a title that is held, AL_SHARE of its time. A title that is itself what everything waits for is therefore not held.
//
// All times are seconds on the clock of mach_absolute_time.
#pragma once
#include <math.h>
#include <string.h>

enum { AL_PARTS = 96, AL_NEEDS = 32, AL_LATELY = 8, AL_WORKS = 8, AL_PACES = 16 };
#ifndef AL_SHARE
#define AL_SHARE 0.01           // so much of its time the chip may wait because the title was held
#endif
#ifndef AL_GAIN
#define AL_GAIN 0.1             // so much of a picture's wait goes into the reserve
#endif
typedef struct { double ready, begun, sent, from, to; } ALPart;     // the title handed it over; the bridge took it up and sent it off; the chip began and was done (0: not yet)
typedef struct {
    unsigned nr;
    double asked, origin;       // the title wanted to look at the controller for this picture, and did
    double slack;               // for so long at least its lists lay there, recorded, before it handed them over
    double flip;                // when its own clock lets the picture go at the soonest (0: it has none)
    double ready;               // it was done with it: from here on it waited for its clock, or handed it over
    double called, got, sent;   // the bridge took up the present, had the window's pictures, and sent the pair off
    double from, made, to;      // the chip began with the pair (or the picture alone), was done with the made one (0: there is none), and with both
    int parts, lost;            // lost: something of it is not known
    ALPart part[AL_PARTS];
} ALFrame;
typedef struct {
    // Of the last pictures: the lead they needed; what the chip took for the title's work, for the made picture and for the pair; from one pair to the
    // next, and that without what the window kept the chip waiting for; and the lead they would have had without being held
    double need[AL_NEEDS], work[AL_WORKS], made[AL_WORKS], pair[AL_WORKS], pace[AL_PACES], own[AL_PACES], alone[AL_PACES];
    unsigned needs, works, paces;
    unsigned nr; double from, to;       // the last one the chip is done with
    double reserve;                     // what the title gets beyond what it will need by al_needs
    int tried;                          // whether that has been steered already
    double lost, cost, did;             // of the last one: for how long everything waited for the title, how much of that came of holding it, and what the chip did for its work
    unsigned loose;                     // so many pictures in a row were not held
    int idle;                           // told by who holds the title: it is not held for now, so nothing is to be learned of the reserve
} ALState;

// What the chip did for a part, behind all before it, with which it was done at `before`. Parts run side by side, and a later one can be done before an
// earlier one: every moment counts once. (Counted part by part it was 0.75 ms a picture too much, as much as may be lost at all: measured.) Time it stood
// still although the part was there counts as well: it waited for another queue then, and would have to again.
static double al_took(const ALPart *p, double before)
{
    return fmax(0, p->to - (p->sent < before ? before : p->from));
}
static double al_work(const ALFrame *f, double before)              // `before`: when it was done with the pair before this picture
{
    double work = 0;
    for (int i = 0; i < f->parts; i++) { work += al_took(&f->part[i], before); before = fmax(before, f->part[i].to); }
    return work;
}
// How much later the title could have handed over this picture without the chip beginning later with its pair.
static double al_room(const ALFrame *f, double before)
{
    double took[AL_PARTS], gap[AL_PARTS + 1];                       // gap: from sent off to begun. A chip that has nothing to do takes a while (0.6 ms: measured)
    for (int i = 0; i < f->parts; i++) {
        const ALPart *p = &f->part[i];
        took[i] = al_took(p, before);
        gap[i] = p->sent < before ? 0.0001 : fmax(0, p->from - p->sent);
        before = fmax(before, p->to);
    }
    gap[f->parts] = f->sent < before ? 0.0001 : fmax(0, f->from - f->sent);
    double chip = f->from;                                          // the chip has to be done with the part in question by then
    double hand = f->from - gap[f->parts] - fmax(0, f->sent - f->got);           // and the bridge has to take up what comes after it by then
    double room = hand - f->ready;
    for (int i = f->parts - 1; i >= 0; i--) {
        const ALPart *p = &f->part[i];
        const double begin = chip - fmax(took[i], p->to - p->from); // one that ran beside others has to begin beside them again
        hand = fmin(begin - gap[i], hand) - fmax(0, p->sent - p->begun);
        room = fmin(room, hand - p->ready);
        chip -= took[i];
    }
    return fmax(0, room);
}
static double al_sorted(const double *of, int n, int which)         // the `which`-th smallest
{
    double v[AL_NEEDS];
    memcpy(v, of, sizeof *v * (size_t)n);
    for (int i = 1; i < n; i++) for (int j = i; j > 0 && v[j - 1] > v[j]; j--) { const double x = v[j]; v[j] = v[j - 1]; v[j - 1] = x; }
    return v[which];
}
static int al_knows(const ALState *s) { return s->needs >= AL_LATELY && s->paces >= AL_PACES; }
// The lead the title will need for its next picture: half way from the middle of the last eight to the last one. What it needs stays alike for some pictures
// and then goes elsewhere: of eight ways to tell it this one had the chip wait least for the same lead (tried on 2800 pictures measured).
static double al_needs(const ALState *s)
{
    double last[AL_LATELY];
    for (unsigned i = 0; i < AL_LATELY; i++) last[i] = s->need[(s->needs - 1 - i) % AL_NEEDS];
    return 0.5 * last[0] + 0.25 * (al_sorted(last, AL_LATELY, AL_LATELY / 2 - 1) + al_sorted(last, AL_LATELY, AL_LATELY / 2));
}
static double al_pace(const ALState *s) { return al_sorted(s->pace, AL_PACES, AL_PACES / 2); }
// What the title takes for a picture by itself. `clock`: how far apart the ticks of its own clock are, 0: it has none. A title that keeps up with that one takes just as long, and what the window keeps
// it waiting for is nothing it could make up: a plan of made pictures that goes by less sets the two unevenly (by 2.4 ms instead of 0.1 for 25 a second on a screen of 100: worked out).
static double al_own(const ALState *s, double clock)
{
    const double pace = al_pace(s);
    return pace < 1.03 * clock ? pace : al_sorted(s->own, AL_PACES, AL_PACES / 2);
}

// The chip is done with a picture. They come in order. Returns whether anything was learned from it: if not, `did`, `lost` and the like are still an older one's.
static int al_done(ALState *s, const ALFrame *f)
{
    if (s->nr && f->nr <= s->nr) return 0;
    const double before = s->to, pace = f->from - s->from, lead = f->from - f->origin;
    const int next = s->nr && f->nr == s->nr + 1 && pace > 0 && pace < 0.2;      // else something else lay between them: loading, a menu, a hitch
    s->nr = f->nr;
    s->from = f->from;
    s->to = f->to;
    if (!next) { s->needs = s->works = s->paces = 0; return 0; }     // it learns anew
    if (f->lost || !f->parts || !(f->origin > 0 && lead > 0 && lead < 0.4)) return 0;
    double end = before;                                            // when it was done with the title's work
    for (int i = 0; i < f->parts; i++) end = fmax(end, f->part[i].to);
    // Where the window had no pictures for the pair yet, the chip stood still behind that work. This is not the title's pace: told to the plan of made pictures (fg-pacing.h) as such,
    // the wait that came of a plan went into the next one, and a slow place left the title at 10 pictures a second where it could make 17 (seen on a screen of 60, for 15 seconds).
    s->own[s->paces % AL_PACES] = pace - fmax(0, fmin(f->got - f->called, f->from - end));
    s->pace[s->paces++ % AL_PACES] = pace;
    const double room = al_room(f, before) + fmax(0, f->slack - 0.0002);
    s->did = al_work(f, before);
    s->work[s->works % AL_WORKS] = s->did;
    s->made[s->works % AL_WORKS] = f->made > f->from ? f->made - f->from : f->to - f->from;
    s->pair[s->works++ % AL_WORKS] = f->to - f->from;
    s->alone[s->needs % AL_PACES] = f->from - f->asked;
    s->need[s->needs++ % AL_NEEDS] = lead - room;
    // For how long did everything wait for the title? Without it the pair would have begun once the chip had done this work behind the pair before, and not
    // before the title's clock let it go and the window had pictures for it: where the title was there ahead of these, `early`, the pair came when it could.
    // And where the pair was there before the chip was done with the rest, it is the rest that counts.
    const int early = f->got - f->called > 0.0005 || (f->flip > 0 && f->ready < f->flip);
    const double free = before + s->did, let = f->flip > 0 ? f->flip + f->sent - f->got : 0;       // let: when it would have been sent off with the title on time
    if (f->sent < end) s->lost = fmax(0, end - fmax(free, early ? f->sent : let));
    else s->lost = early ? 0 : fmax(0, f->from - fmax(free, let + f->from - f->sent));
    // Not held, two pictures would have lain there, and the chip would have gone on with them.
    s->loose = f->origin - f->asked > 0.0003 ? 0 : s->loose + 1;
    s->cost = s->loose < 4 ? s->lost : 0;
    if (!al_knows(s)) return 1;
    if (!s->tried++) s->reserve = 0.002;        // to begin with
    if (s->idle) return 1;
    // A hitch of the title's own counts as far as a reserve can help with it. (With one of 30 ms in every 40 pictures it was 20 ms: worked out.)
    s->reserve += AL_GAIN * (fmin(s->cost, 0.15 * al_pace(s)) - AL_SHARE * al_pace(s));
    // Below 0 where they hardly differ, or where the chip is ready later than forecast. More than the title has by itself is no use.
    s->reserve = fmax(-0.2 * al_pace(s), fmin(s->reserve, fmax(0, al_sorted(s->alone, AL_PACES, AL_PACES * 3 / 4) - al_needs(s)) + 0.004));
    return 1;
}

// When the chip will be done with the title's work for picture `f`, the next it has to do, if there is `work` of it: from what it has done already.
static double al_reaches(const ALState *s, const ALFrame *f, double work)
{
    double chip = s->to, did = 0;
    for (int i = 0, open = 0; i < f->parts; i++) {
        const ALPart *p = &f->part[i];
        if (p->to > 0) { did += al_took(p, chip); chip = fmax(chip, p->to); }
        else if (!open++) chip = fmax(chip, p->sent);               // it had nothing to do until then
    }
    return chip + fmax(0, work - did);
}
// When the chip will be ready for the pair of picture `f`, all of whose parts have been sent off. 0: not known.
static double al_ready(const ALState *s, const ALFrame *f, double now)
{
    if (!al_knows(s) || f->nr != s->nr + 1) return 0;
    return fmax(now, al_reaches(s, f, al_sorted(s->work, AL_WORKS, AL_WORKS / 2)));
}

// For how long the title is to be held that wants to look at the controller for picture `nr` now. `flying`: the first picture the chip is not done with, or NULL; what is known
// of it, its parts in order. `flip`: when the title's own clock lets the new one go, 0: it has none.
static double al_hold(const ALState *s, unsigned nr, double now, const ALFrame *flying, double flip)
{
    if (!al_knows(s) || nr <= s->nr || nr - s->nr > 5) return 0;
    const double work = al_sorted(s->work, AL_WORKS, AL_WORKS / 2 - 1), pair = al_sorted(s->pair, AL_WORKS, AL_WORKS / 2 - 1);
    const unsigned ahead = nr - s->nr - 1;                          // so many pictures the chip still has before this one
    double chip = s->to;
    if (ahead) {
        const double done = flying && flying->nr == s->nr + 1 ? al_reaches(s, flying, work) : chip + work;
        chip = fmax(now, done) + pair + (ahead - 1) * (work + pair);
    }
    // It is ready for the new pair once it has done the title's work for it, and not before the title's clock lets it go. Where neither is what it waits for
    // it is the window, and the pictures come at its pace.
    const double from = fmax(fmax(now, chip) + work, flip > 0 ? flip : s->from + (ahead + 1) * al_sorted(s->pace, AL_PACES, 1));
    const double held = from - al_needs(s) - s->reserve - now;
    return fmax(0, held);
}
