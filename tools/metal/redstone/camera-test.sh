#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# How well AMD Redstone's camera is found (tools/metal/bridge/redstone-camera.h): the graphics chip's own text on the processor, in made-up streets
# whose camera is known, with traffic, one's own car and people in them. No graphics chip, no file of a game. How wide the title sees is what the line in
# redstone-glue.h says.
#   camera-test.sh [ROUNDS [NOISE_IN_PIXELS [WRONG_VIEW_FACTOR]]]
set -e
here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -r "$work"' EXIT
wide="$(sed -n 's/^ *const float ty = .*, tx = \(.*\);$/\1/p' "$here/../bridge/redstone-glue.h")"
case "$wide" in *ty*c.*) ;; *) echo "redstone-glue.h: the line with how wide the title sees is another one"; exit 1 ;; esac
cat > "$work/test.cpp" <<'CPP'
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <random>
#include <string>
#include <vector>
#include <algorithm>
#include <array>
using namespace std;
typedef unsigned uint;
#define thread
#define constant static constexpr
#define RS_CODE(...) __VA_ARGS__
#include "redstone-camera.h"
#undef thread
#undef constant

struct V { double x, y, z; };
static V operator+(V a, V b) { return {a.x + b.x, a.y + b.y, a.z + b.z}; }
static V operator-(V a, V b) { return {a.x - b.x, a.y - b.y, a.z - b.z}; }
static V operator*(V a, double k) { return {a.x * k, a.y * k, a.z * k}; }
static double dot(V a, V b) { return a.x * b.x + a.y * b.y + a.z * b.z; }
struct Cam { V pos; double yaw, pitch, roll, fov; };
struct Axes { V r, u, f; };
static Axes axes(const Cam &c)
{
    const double cy = cos(c.yaw), sy = sin(c.yaw), cp = cos(c.pitch), sp = sin(c.pitch), cr = cos(c.roll), sr = sin(c.roll);
    const V f{sy * cp, sp, cy * cp}, r0{cy, 0, -sy}, u0{-sy * sp, cp, -cy * sp};
    return {r0 * cr + u0 * sr, u0 * cr - r0 * sr, f};
}
static const double NEAR = 0.1;
static double ASPECT = 16 / 9.0;                             // what the title sees: how many times as wide as it is high
static bool project(const Cam &c, V p, double &x, double &y, double &d)
{
    const Axes a = axes(c);
    const V q = p - c.pos;
    const double z = dot(q, a.f), t = tan(c.fov / 2);
    if (z < 1e-3) return false;
    x = dot(q, a.r) / (z * t * ASPECT);
    y = dot(q, a.u) / (z * t);
    d = NEAR / z;
    return true;
}
struct Box { V lo, hi, moves; };     // a box; `moves`: how far it moves by itself until now
struct Scene { vector<Box> boxes; bool ground = true, sky = true; };
// The first hit from c through (x, y): the point, and how far what it belongs to has moved since the picture before.
static bool ray(const Scene &s, const Cam &c, double x, double y, V &p, V &moves)
{
    const Axes a = axes(c);
    const double t = tan(c.fov / 2);
    const V dir = a.f + a.r * (x * t * ASPECT) + a.u * (y * t);
    double best = 1e30;
    moves = {0, 0, 0};
    if (s.ground && dir.y < -1e-6) best = -c.pos.y / dir.y;
    for (const auto &k : s.boxes) {
        double lo = 0, hi = 1e30;
        const double o[3] = {c.pos.x, c.pos.y, c.pos.z}, v[3] = {dir.x, dir.y, dir.z}, l[3] = {k.lo.x, k.lo.y, k.lo.z}, h[3] = {k.hi.x, k.hi.y, k.hi.z};
        for (int i = 0; i < 3; i++) {
            double p0 = (l[i] - o[i]) / v[i], p1 = (h[i] - o[i]) / v[i];
            if (p0 > p1) swap(p0, p1);
            lo = max(lo, p0); hi = min(hi, p1);
        }
        if (lo < hi && lo > 1e-3 && lo < best) { best = lo; moves = k.moves; }
    }
    if (best > 9000) { if (!s.sky) return false; best = 9000; moves = {0, 0, 0}; }
    p = c.pos + dir * best;
    return true;
}
static float half(double v) { return (float)(_Float16)v; }

static int W = 1280, H = 720, OW = 1920, OH = 1080;          // rendered, and the picture it is for
static float wide_of(float ty)
{
    const struct { unsigned width, height, render_width, render_height; } c = { unsigned(OW), unsigned(OH), unsigned(W), unsigned(H) };
    return WIDE;
}

struct Result { double share, off_still, p95, back, p95_back; bool good; };
static Result run(const Scene &s, const Cam &now, const Cam &before, int rounds, double noise, unsigned seed, double wrong)
{
    mt19937 g(seed);
    normal_distribution<double> n(0, 1);
    // What the title says it sees, `wrong` times what it does.
    const float ty = tan(now.fov / 2) * wrong, Ty = tan(before.fov / 2) * wrong, tx = wide_of(ty), Tx = wide_of(Ty);
    const float pixels = H / 2.0f / Ty;
    vector<RsPoint> pp(RS_POINTS);
    double d2 = 0; int da = 0;
    for (int i = 0; i < RS_POINTS; i++) {
        const int px = (2 * (i % RS_COLUMNS) + 1) * W / (2 * RS_COLUMNS), py = (2 * (i / RS_COLUMNS) + 1) * H / (2 * RS_ROWS);
        const double x = (px + 0.5) / (W / 2) - 1, y = 1 - (py + 0.5) / (H / 2);
        V p, moves; double X, Y, D;
        RsPoint q{float(x) * tx, float(y) * ty, -1, 0, 0};
        if (ray(s, now, x, y, p, moves) && project(before, p - moves, X, Y, D)) {
            double x0, y0, d0; project(now, p, x0, y0, d0);
            // Motion as the title writes it: pixels of the render size, half floats.
            const float mx = half((X - x) * (W / 2) + noise * n(g)), my = half((y - Y) * (H / 2) + noise * n(g));
            if (fabs(mx) < W && fabs(my) < H) { q.d = d0; q.X = (x + mx / (W / 2)) * Tx; q.Y = (y - my / (H / 2)) * Ty; }
        }
        if (q.d >= 0) { d2 += q.d * q.d; da++; }
        pp[i] = q;
    }
    const float ds = 1 / sqrt(max(d2 / max(da, 1), 1e-12));
    for (auto &q : pp) if (q.d >= 0) q.d *= ds;
    // As the kernel does it.
    RsPose c = rs_rest(); float best = -1;
    for (int guess = 0; guess < RS_GUESSES; guess++) {
        RsPoint three[3]; for (int k = 0; k < 3; k++) three[k] = pp[rs_pick(guess, k)];
        RsPose v;
        if (!rs_guess(three, v)) continue;
        float sum_of = 0;
        for (int i = 0; i < RS_POINTS / 4; i++) { const RsPoint &q = pp[i * 4 + ((i >> 3) & 3)]; if (q.d >= 0) sum_of += rs_agrees(rs_off(v, q, pixels)); }
        if (sum_of > best) { best = sum_of; c = v; }
    }
    for (int round_ = 0; round_ < rounds; round_++) {
        float sum[RS_SUMS] = {}, z[6];
        for (auto &q : pp) if (q.d >= 0) rs_add(sum, c, q, rs_weight(round_, rs_off(c, q, pixels)));
        if (!rs_solve(sum, z)) break;
        rs_move(c, z);
    }
    int inside = 0;
    for (auto &q : pp) if (q.d >= 0 && rs_off(c, q, pixels) < 1) inside++;
    float there[16], home[16];
    rs_matrix(c, ds, tx, ty, Tx, Ty, there);
    const RsPose way_back = rs_back(c);
    rs_matrix(way_back, ds, Tx, Ty, tx, ty, home);
    Result e{};
    e.share = double(inside) / pp.size();
    e.good = true;
    // Against the truth, on other points than those looked at: from now to before, and from before to now with the depth of before.
    vector<double> f, fz;
    for (int r = 0; r < 60; r++) for (int cc = 0; cc < 100; cc++) {
        const double x = (cc + 0.5) / 50 - 1, y = 1 - (r + 0.5) / 30;
        V p, moves; double X, Y, D;
        auto times = [](const float *M, double x, double y, double d, double &X, double &Y) {
            const double w = M[3] * x + M[7] * y + M[11] * d + M[15];
            X = (M[0] * x + M[4] * y + M[8] * d + M[12]) / w; Y = (M[1] * x + M[5] * y + M[9] * d + M[13]) / w;
            return (M[2] * x + M[6] * y + M[10] * d + M[14]) / w;
        };
        if (ray(s, now, x, y, p, moves) && dot(moves, moves) == 0 && project(before, p, X, Y, D) && fabs(X) < 1.2 && fabs(Y) < 1.2) {
            double x0, y0, d0, X1, Y1; project(now, p, x0, y0, d0); const double d1 = times(there, x, y, d0, X1, Y1);
            f.push_back(hypot((X1 - X) * 960, (Y1 - Y) * 540)); e.good &= fabs(d1 / D - 1) < 0.03;
        }
        if (ray(s, before, x, y, p, moves) && dot(moves, moves) == 0 && project(now, p, X, Y, D) && fabs(X) < 1.2 && fabs(Y) < 1.2) {
            double x0, y0, d0, X1, Y1; project(before, p, x0, y0, d0); const double d1 = times(home, x, y, d0, X1, Y1);
            fz.push_back(hypot((X1 - X) * 960, (Y1 - Y) * 540)); e.good &= fabs(d1 / D - 1) < 0.03;
        }
    }
    sort(f.begin(), f.end()); sort(fz.begin(), fz.end());
    if (!f.empty()) { e.off_still = f[f.size() / 2]; e.p95 = f[f.size() * 95 / 100]; }
    if (!fz.empty()) { e.back = fz[fz.size() / 2]; e.p95_back = fz[fz.size() * 95 / 100]; }
    return e;
}

int main(int argc, char **argv)
{
    const int rounds = argc > 1 ? atoi(argv[1]) : RS_ROUNDS;
    const double noise = argc > 2 ? atof(argv[2]) : 0.03, wrong = argc > 3 ? atof(argv[3]) : 1;
    const double G = M_PI / 180;
    auto street = [](unsigned seed) {
        Scene s; mt19937 g(seed); uniform_real_distribution<double> u(0, 1);
        for (int i = 0; i < 26; i++) for (int side = -1; side <= 1; side += 2) {
            const double z = -40 + i * 14, b = 9 + 4 * u(g), h = 5 + 30 * u(g) * u(g), x = side * (9 + 3 * u(g));
            s.boxes.push_back({{min(x, x + side * b), 0, z}, {max(x, x + side * b), h, z + 10 + 3 * u(g)}, {0, 0, 0}});
        }
        return s;
    };
    int bad = 0;
    auto say = [&](const char *what, const Scene &s, Cam j, Cam d, double limit) {
        double a = 1, f = 0, p = 0, z = 0, pz = 0; bool good = true;
        for (unsigned seed = 1; seed <= 5; seed++) {
            const auto e = run(s, j, d, rounds, noise, seed, wrong);
            a = min(a, e.share); f = max(f, e.off_still); p = max(p, e.p95); z = max(z, e.back); pz = max(pz, e.p95_back); good &= e.good;
        }
        const bool ok = good && p < limit && pz < limit;
        bad += !ok;
        printf("%-44s fits %3.0f %%  now->before median %.3f p95 %.3f   before->now median %.3f p95 %.3f px  %s\n", what, a * 100, f, p, z, pz, ok ? "ok" : "BAD");
    };
    Scene s = street(7);
    Cam c{{0, 1.7, 0}, 0, -3 * G, 0, 45 * G};
    auto moved = [&](Cam v, V step, double yaw, double pitch, double roll = 0, double fov = 0) { v.pos = v.pos - step; v.yaw -= yaw * G; v.pitch -= pitch * G; v.roll -= roll * G; v.fov -= fov * G; return v; };
    say("nothing moves", s, c, c, 0.5);
    say("slow turn, 0.2 degrees", s, c, moved(c, {0, 0, 0}, 0.2, 0), 0.5);
    say("turn of 2 degrees", s, c, moved(c, {0, 0, 0}, 2, 0.3), 0.5);
    say("fast turn of 6 degrees", s, c, moved(c, {0, 0, 0}, 6, 0.5), 0.6);
    say("walk", s, c, moved(c, {0, 0, 0.05}, 0.1, 0), 0.5);
    say("drive, 120 km/h", s, c, moved(c, {0, 0, 1.1}, 0.1, 0), 0.6);
    say("drive and turn", s, c, moved(c, {0.05, 0, 0.8}, 1.5, 0.1, 0.2), 0.6);
    say("zoom", s, c, moved(c, {0, 0, 0.3}, 0.1, 0, 0, 1.0), 0.6);
    // The title's own car ahead of the camera, moving with it, and traffic.
    Scene a = s;
    a.boxes.push_back({{-1.0, 0.1, 5}, {1.0, 1.5, 9}, {0, 0, 1.1}});
    a.boxes.push_back({{-4.5, 0.1, 14}, {-2.6, 1.6, 18}, {0, 0, -0.9}});
    a.boxes.push_back({{2.6, 0.1, 20}, {4.6, 2.9, 28}, {0, 0, 0.7}});
    say("drive behind one's own car, traffic", a, c, moved(c, {0, 0, 1.1}, 0.1, 0), 0.6);
    say("the same in a bend", a, c, moved(c, {0.05, 0, 1.0}, 1.8, 0, 0.3), 0.6);
    Scene n = s;
    n.boxes.push_back({{-1.3, 0.1, 3.4}, {1.3, 1.65, 8}, {0, 0, 1.1}});
    say("the car large before the camera", n, c, moved(c, {0, 0, 1.1}, 0.4, 0), 0.6);
    // A person near the camera that turns around them.
    Scene p = s;
    p.boxes.push_back({{-0.75, 0, 2.2}, {0.05, 1.85, 2.6}, {0.08, 0, 0.02}});
    say("person near, camera circles", p, c, moved(c, {0.1, 0, 0.01}, 2.2, 0.2), 0.6);
    Scene w; w.ground = false; w.sky = false; w.boxes.push_back({{-20, -20, 6}, {20, 20, 8}, {0, 0, 0}});
    say("a wall alone", w, c, moved(c, {0.1, 0, 0}, 1, 0), 0.6);
    Scene h; h.ground = false;
    say("the sky alone", h, c, moved(c, {0, 0, 1.1}, 1, 0.5), 0.6);
    Scene l = s; Cam o = c; o.pos.y = 120; o.pitch = -35 * G;
    say("from above", l, o, moved(o, {0, 0.3, 1.5}, 0.8, 0.2), 0.6);
    // Rendered in tiles of 16 the picture is not quite 16:9, and what the title sees still is.
    for (const auto &[ow, oh] : {pair{1920, 1080}, pair{2560, 1440}}) for (const auto &[w, h] : {pair{960, 544}, pair{992, 560}, pair{1120, 624}}) {
        W = w; H = h; OW = ow; OH = oh;
        const string size = to_string(w) + "x" + to_string(h) + " to " + to_string(oh);
        say((size + ", fast turn of 6 degrees").c_str(), s, c, moved(c, {0, 0, 0}, 6, 0.5), 0.1);
        say((size + ", drive in a bend, traffic").c_str(), a, c, moved(c, {0.05, 0, 1.0}, 1.8, 0, 0.3), 0.1);
    }
    // 16:10 and 21:9: the title sees more, and the picture shown says how much. Nothing may take it for 16:9.
    for (const auto &[ow, oh, w, h] : {array{1920, 1200, 960, 600}, array{1920, 1200, 1280, 800}, array{2560, 1600, 1472, 920}, array{3456, 2160, 1280, 800}, array{3456, 2160, 1664, 1040},
                                       array{2560, 1080, 1288, 544}, array{2560, 1080, 1720, 720},
                                       array{3440, 1440, 1328, 560}, array{3440, 1440, 1720, 720}, array{3840, 1600, 1920, 800}}) {
        W = w; H = h; OW = ow; OH = oh; ASPECT = double(ow) / oh;
        const string size = to_string(w) + "x" + to_string(h) + " to " + to_string(ow) + "x" + to_string(oh);
        say((size + ", fast turn").c_str(), s, c, moved(c, {0, 0, 0}, 6, 0.5), 0.1);
        say((size + ", bend, traffic").c_str(), a, c, moved(c, {0.05, 0, 1.0}, 1.8, 0, 0.3), 0.1);
    }
    printf("%d bad\n", bad);
    return bad != 0;
}
CPP
c++ -std=c++20 -O2 -Wall -Wno-unused-function -I"$here/../bridge" "-DWIDE=$wide" -o "$work/test" "$work/test.cpp"
"$work/test" "$@"
