#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# tools/metal/bridge/redstone-moves.h, what its threads with a deadline may not do: ask for memory in the middle of a picture. And however many of them there are, the numbers are the same to the bit.
# MOVES_BEFORE names the header of an older state, to hold the numbers against that one as well. No GPU, no Neural Engine, no file of AMD's.
# (That the numbers are right: tools/macos/redstone/tests/test_neural.py.)
set -eu
[ "$(uname -m)" = arm64 ] || { echo "redstone-moves: skipped, needs an Apple chip"; exit 0; }
here="$(cd "$(dirname "$0")/../../metal/bridge" && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/winmac-redstone-moves.XXXXXX")"
trap 'rm -r "$work"' EXIT
cat > "$work/test.cpp" <<'CPP'
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <new>
#include <random>
static std::atomic<long> asked{0};
void *operator new(size_t n) { asked++; if (void *p = malloc(n ? n : 1)) return p; abort(); }
void operator delete(void *p) noexcept { free(p); }
void operator delete(void *p, size_t) noexcept { free(p); }
#include "redstone-moves.h"
#ifdef MOVES_BEFORE
#define rsneural before
#include "before.h"
#undef rsneural
#endif
struct Real {
    unsigned c, w, h; std::vector<__fp16> v;
    Real(unsigned c_, unsigned w_, unsigned h_) : c(c_), w(w_), h(h_), v(size_t(c_) * h_ * (w_ + 32), __fp16(77)) {}
    template <typename R> R rows() { return { v.data(), w + 32, w, h }; }
    bool operator==(const Real &o) const { return v.size() == o.v.size() && !memcmp(v.data(), o.v.data(), v.size() * 2); }
};
struct Given { Real pictures, features, one, two, three, four; };
struct Got { Real half, full, again, last; bool operator==(const Got &o) const { return half == o.half && full == o.full && again == o.again && last == o.last; } };
static long most = 0;
template <typename M, typename R> static Got picture(M &m, Given &g, unsigned w, unsigned h)
{
    Got o{ { 32, w / 2, h / 2 }, { 32, w, h }, { 32, w, h }, { 4, w, h } };
    const long was = asked;
    m.take(g.pictures.rows<R>(), g.features.rows<R>());
    m.half(g.one.rows<R>(), o.half.rows<R>());
    m.full(g.two.rows<R>(), o.full.rows<R>());
    m.again(g.three.rows<R>(), o.again.rows<R>());
    m.last(g.four.rows<R>(), o.last.rows<R>());
    most = asked - was;
    return o;
}
int main()
{
    int bad = 0, pictures = 0;
    std::mt19937 r(5);
    // The fields of 1280x720, 1920x1080, 2304x1440 and 3840x2160: an eighth, in whole squares of 32
    for (const auto &[w, h] : { std::pair{160u, 96u}, std::pair{256u, 160u}, std::pair{288u, 192u}, std::pair{480u, 288u} }) for (int kind = 0; kind < 2; kind++) {
        const auto some = [&](unsigned c, unsigned a, unsigned b, float size) {
            Real f(c, a, b);
            for (__fp16 &v : f.v) v = __fp16((float(r() % 20001) / 10000 - 1) * size);
            if (kind) for (int i = 0; i < 40; i++) f.v[r() % f.v.size()] = i % 3 ? __fp16(i % 3 == 1 ? INFINITY : -INFINITY) : __fp16(NAN);
            return f;
        };
        Given g{ some(6, w, h, 1), some(12, w, h, 1), some(13, w / 4, h / 4, 3), some(13, w / 2, h / 2, 2), some(13, w, h, 1), some(13, w, h, 1) };
        rsneural::Moves alone(w, h, 1);
        const Got first = picture<rsneural::Moves, rsneural::Rows>(alone, g, w, h);
        for (unsigned threads : { 1u, 3u, 4u }) {
            rsneural::Moves m(w, h, threads);
            for (int again = 0; again < 3; again++) {
                const Got o = picture<rsneural::Moves, rsneural::Rows>(m, g, w, h);
                pictures++;
                if (!(o == first)) { bad++; printf("%ux%u, %u threads: other numbers\n", w, h, threads); }
                if (most) { bad++; printf("%ux%u, %u threads: asked for memory %ld times\n", w, h, threads, most); }
            }
        }
#ifdef MOVES_BEFORE
        before::Moves old(w, h, 4);
        if (!(picture<before::Moves, before::Rows>(old, g, w, h) == first)) { bad++; printf("%ux%u: not the numbers of before\n", w, h); }
        else printf("%ux%u: the numbers of before, which asked for memory %ld times\n", w, h, most);
#endif
    }
    printf("redstone-moves: %d pictures, %d wrong\n", pictures, bad);
    return bad != 0;
}
CPP
flags=
[ -z "${MOVES_BEFORE:-}" ] || { sed '/^#pragma once/d; /^#include/d' "$MOVES_BEFORE" > "$work/before.h"; flags=-DMOVES_BEFORE; }
clang++ -arch arm64 -std=c++20 -O2 -Wall -Wextra -Werror $flags -I"$here" -I"$work" "$work/test.cpp" -o "$work/test"
"$work/test"
