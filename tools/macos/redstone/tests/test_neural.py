# SPDX-License-Identifier: GPL-3.0-or-later
"""The two networks for the Neural Engine, without AMD's file, without the graphics chip and without starting Core ML: with a made-up model and a second, simple calculation.
/usr/bin/python3 -I -B tools/macos/redstone/tests/test_neural.py          Whether the models run on the Neural Engine is what ../neural.sh tests."""
from array import array
import json
from pathlib import Path
import platform
import random
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parents[1]
BRIDGE = HERE.parents[1]/'metal/bridge'
sys.path.insert(0, str(HERE))
import amd                                                           # noqa: E402
import coreml                                                        # noqa: E402
import layout                                                        # noqa: E402
import neural                                                        # noqa: E402
import neural_text                                                   # noqa: E402
import plan                                                          # noqa: E402
from weights import wide                                             # noqa: E402

BYTES = amd.MODEL[1]
CLANG = shutil.which('clang++')
METAL = shutil.which('xcrun') and not subprocess.run(['xcrun', '-f', 'metal'], stdout=subprocess.PIPE, stderr=subprocess.PIPE).returncode


def read(data):
    """Protobuf: [(field, value)], a second reader beside the writer"""
    out, at = [], 0

    def number():
        nonlocal at
        n = shift = 0
        while True:
            b = data[at]
            at += 1
            n |= (b & 127) << shift
            shift += 7
            if b < 128:
                return n
    while at < len(data):
        key = number()
        if key & 7 == 0:
            out.append((key >> 3, number()))
        elif key & 7 == 2:
            n = number()
            if at+n > len(data):
                raise ValueError('a field reaches beyond its message')
            out.append((key >> 3, data[at:at+n]))
            at += n
        else:
            raise ValueError('a kind of field nobody writes here')
    return out


def one(data, *path):
    for field in path:
        found = [v for f, v in read(data) if f == field]
        if len(found) != 1:
            raise ValueError('field %d is there %d times' % (field, len(found)))
        data = found[0]
    return data


def numbers(data):
    out = []
    while data:
        n = next(i for i, b in enumerate(data) if b < 128)+1
        out.append(sum((b & 127) << 7*i for i, b in enumerate(data[:n])))
        data = data[n:]
    return out


def shapes(model, field):
    """{name: size} of what goes in (1) or comes out (10)"""
    return {one(d, 1).decode(): tuple(numbers(one(d, 3, 5, 1))) for f, d in read(one(model, 2)) if f == field}


def invented():
    """A model full of numbers between -1 and 1, others at every place"""
    r = random.Random(4)
    return bytearray(array('H', (r.getrandbits(1) << 15 | r.randrange(0x3c00) for _ in range(BYTES//2))).tobytes())


class Package(unittest.TestCase):
    def test_package(self):
        """What is in the package can be read, and every weight lies where the model looks for it."""
        net = coreml.Net(x=(1, 3, 8, 6))
        a = net.conv('x', coreml.halves([i/8 for i in range(5*3*9)]), (5, 3, 3, 3), coreml.halves([1, 2, 3, 4, 5]), 2, 1, 1)
        net.output(net.softmax(net.leaky(a, 0.2)), 'y')
        with tempfile.TemporaryDirectory() as d:
            net.write(Path(d)/'a.mlpackage')
            net.write(Path(d)/'b.mlpackage')
            files = {p.relative_to(Path(d)/'a.mlpackage'): p.read_bytes() for p in (Path(d)/'a.mlpackage').rglob('*') if p.is_file()}
            self.assertEqual(files, {p.relative_to(Path(d)/'b.mlpackage'): p.read_bytes() for p in (Path(d)/'b.mlpackage').rglob('*') if p.is_file()})
        told = json.loads(files[Path('Manifest.json')].decode())
        self.assertEqual({i['path'] for i in told['itemInfoEntries'].values()}, {'com.apple.CoreML/model.mlmodel', 'com.apple.CoreML/weights'})
        self.assertEqual(told['itemInfoEntries'][told['rootModelIdentifier']]['name'], 'model.mlmodel')
        model, weights = files[Path('Data/com.apple.CoreML/model.mlmodel')], files[Path('Data/com.apple.CoreML/weights/weight.bin')]
        self.assertEqual((shapes(model, 1), shapes(model, 10)), ({'x': (1, 3, 8, 6)}, {'y': (1, 5, 4, 3)}))
        self.assertEqual(struct.unpack_from('<II', weights), (2, 2))
        block = one(model, 502, 2, 2, 3, 2)
        steps = [v for f, v in read(block) if f == 3]
        self.assertEqual([one(s, 1).decode() for s in steps if one(s, 1) != b'const'], ['conv', 'leaky_relu', 'softmax', 'identity'])
        self.assertEqual([v for f, v in read(block) if f == 2], [b'y'])
        places = [int(numbers(b'\x10'+m[1])[1]) for s in steps for m in [re.search(rb'@model_path/weights/weight\.bin\x10([\x80-\xff]*[\x00-\x7f])', s, re.S)] if m]
        self.assertEqual(len(places), 2)
        for at, values in zip(places, ([i/8 for i in range(135)], [1, 2, 3, 4, 5])):
            mark, half, n, begin = struct.unpack_from('<IIQQ', weights, at)
            self.assertEqual((mark, half, n, begin % 64), (0xDEADBEEF, 1, 2*len(values), 0))
            self.assertEqual(list(struct.unpack_from('<%de' % len(values), weights, begin)), values)

    def test_wrong_size(self):
        with self.assertRaises(ValueError):
            coreml.Net(x=(1, 3, 8, 6)).conv('x', coreml.halves([0.0]*8), (5, 3, 3, 3))


class Models(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.model = invented()

    def test_places(self):
        """Every weight looked up by itself: tile, row, column"""
        w, r = neural.Weights(self.model), random.Random(1)
        full, small = array('H', self.model), None
        for at, outs, ins, taps, tiny, up, used in ((91136, 96, 32, 4, 0, 0, (96, 18)), (430592, 192, 192, 9, 0, 0, None), (8491264, 16, 64, 4, 0, 1, (13, 64)), (10434816, 64, 48, 4, 1, 0, None),
                                                    (10641536, 32, 48, 4, 1, 1, None)):
            o_, i_ = used or (outs, ins)
            got = w.tiles(at, outs, ins, taps, tiny, up, used)
            self.assertEqual(len(got), o_*i_*taps)
            small = wide(self.model[at:at+outs*ins*taps]) if tiny else None
            for _ in range(3000):
                o, i, t = r.randrange(o_), r.randrange(i_), r.randrange(taps)
                place = 256*((o//16*(ins//16)+i//16)*taps+t)+16*(o % 16)+i % 16
                self.assertEqual(got[((i*o_+o) if up else (o*i_+i))*taps+t], small[place] if tiny else full[at//2+place], (at, o, i, t))

    def test_nothing_left(self):
        """The five models together read every number of AMD's model exactly once, but for small gaps between the layers. In AMD's
        file there is 0 in each of those."""
        class Seen(bytearray):
            parts = []

            def __getitem__(self, k):
                self.parts.append((k.start, k.stop))
                return bytes(bytearray.__getitem__(self, k))

        class Told(neural.Weights):
            def bias(self, at, n):
                Seen.parts.append((at, at+4*n))
                return super().bias(at, n)
        w = Told(Seen(self.model))
        for name in neural.PARTS:
            neural.MAKE[name](w, layout.DISPLAYS[0])
        at = 0
        for a, b in sorted(set(Seen.parts))+[(BYTES, BYTES)]:
            self.assertGreaterEqual(a, at, 'read twice')
            self.assertLess(a-at, 128, 'left out')
            at = b

    def test_sizes(self):
        """At every output: what goes in and out is as large as the bridge makes it."""
        w, lines = neural.Weights(self.model), []
        for display in layout.DISPLAYS:
            for k, name in enumerate(neural.PARTS):
                net = neural.MAKE[name](w, display)
                fields = [net.shape[n] for n in net.inputs]+[net.shape[n] for n in ('features', 'found', 'shares') if n in net.outputs]
                self.assertEqual((len(net.inputs), len(net.outputs)), (1, len(fields)-1))
                for i, (_, c, h, v) in enumerate(fields):
                    lines.append('static_assert(same(shape(%d, %d, %d, %d), %d, %d, %d));' % (k, i, *display, c, h, v))
            made = neural_text.surfaces(display)
            for name, k, i in (('pictures', 0, 0), ('warped', 4, 0), ('shares', 4, 1)):
                lines.append('static_assert(same(shape(%d, %d, %d, %d), %d, %d, %d));' % (k, i, *display, made[name][0], made[name][2], made[name][1]))
        if not CLANG:
            self.skipTest('no clang++')
        program = '#include "redstone-neural.h"\nusing namespace rsneural;\nconstexpr bool same(Shape s, unsigned c, unsigned h, unsigned w) { return s.channels == c && s.height == h && s.width == w; }\n'
        r = subprocess.run([CLANG, '-arch', 'arm64', '-std=c++20', '-fobjc-arc', '-Wall', '-Wextra', '-Werror', '-mmacosx-version-min=15.0', '-I', str(BRIDGE), '-x', 'objective-c++', '-fsyntax-only', '-'],
                           input=(program+'\n'.join(lines)).encode(), stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.assertEqual(r.returncode, 0, r.stdout.decode()[:2000])


# The same calculation once more, as one would write it down: one point after the other in FP32, every step in between as a field of its own
MOVES = r'''
#include "redstone-moves.h"
#include <algorithm>
#include <cstdio>
#include <random>
using namespace rsneural;
struct F { unsigned c, w, h; std::vector<float> v; F(unsigned c_, unsigned w_, unsigned h_) : c(c_), w(w_), h(h_), v(size_t(c_) * w_ * h_) {}
           float &at(unsigned k, unsigned x, unsigned y) { return v[(size_t(k) * h + y) * w + x]; } };
static float between(F &f, unsigned k, float x, float y)
{
    const float l = std::floor(x), t = std::floor(y), a = x - l, b = y - t;
    const auto in = [](float p, unsigned n) { return unsigned(std::min(std::max(p, 0.0f), float(n - 1))); };
    const auto p = [&](float u, float v) { return f.at(k, in(u, f.w), in(v, f.h)); };
    return (p(l, t) * (1 - a) + p(l + 1, t) * a) * (1 - b) + (p(l, t + 1) * (1 - a) + p(l + 1, t + 1) * a) * b;
}
static F larger(F f, unsigned n) { F o(f.c, f.w * n, f.h * n); for (unsigned k = 0; k < o.c; k++) for (unsigned y = 0; y < o.h; y++) for (unsigned x = 0; x < o.w; x++) o.at(k, x, y) = between(f, k, (float(x) + .5f) / float(n) - .5f, (float(y) + .5f) / float(n) - .5f); return o; }
static F smaller(F f) { F o(f.c, f.w / 2, f.h / 2); for (unsigned k = 0; k < o.c; k++) for (unsigned y = 0; y < o.h; y++) for (unsigned x = 0; x < o.w; x++) o.at(k, x, y) = (f.at(k, 2 * x, 2 * y) + f.at(k, 2 * x + 1, 2 * y) + f.at(k, 2 * x, 2 * y + 1) + f.at(k, 2 * x + 1, 2 * y + 1)) / 4; return o; }
static F part(F &f, unsigned from, unsigned n, float by) { F o(n, f.w, f.h); for (size_t i = 0; i < o.v.size(); i++) o.v[i] = f.v[size_t(from) * f.w * f.h + i] * by; return o; }
static void plus(F &a, const F &b) { for (size_t i = 0; i < a.v.size(); i++) a.v[i] += b.v[i]; }
// picture before, picture now, features before, features now, 0.5, the nine of the level before, the way
static F whole(F &pictures, F &features, F &way, F nine)
{
    F o(32, way.w, way.h);
    for (unsigned y = 0; y < o.h; y++) for (unsigned x = 0; x < o.w; x++) {
        const auto to = [&](F &f, unsigned k, unsigned i) { return between(f, k, float(x) + way.at(2 * i, x, y), float(y) + way.at(2 * i + 1, x, y)); };
        for (unsigned k = 0; k < 6; k++) o.at(k, x, y) = to(pictures, k, k / 3);
        for (unsigned k = 0; k < 12; k++) o.at(6 + k, x, y) = to(features, k, k / 6);
        o.at(18, x, y) = 0.5f;
        for (unsigned k = 0; k < 9; k++) o.at(19 + k, x, y) = nine.at(k, x, y);
        for (unsigned k = 0; k < 4; k++) o.at(28 + k, x, y) = way.at(k, x, y);
    }
    return o;
}
struct Real { std::vector<__fp16> v; Rows r; Real(unsigned c, unsigned w, unsigned h) : v(size_t(c) * h * (w + 32), __fp16(77)), r{ v.data(), w + 32, w, h } {} };
static Real real(F &f) { Real o(f.c, f.w, f.h); for (unsigned k = 0; k < f.c; k++) for (unsigned y = 0; y < f.h; y++) for (unsigned x = 0; x < f.w; x++) o.r.line(k, y)[x] = __fp16(f.at(k, x, y)); return o; }
static bool good = true;
static void same(const char *what, F f, Real &o)
{
    double worst = 0;
    for (unsigned k = 0; k < f.c; k++) for (unsigned y = 0; y < f.h; y++) for (unsigned x = 0; x < f.w + 32; x++)
        worst = std::max(worst, std::abs(double(o.r.line(k, y)[x]) - (x < f.w ? double(f.at(k, x, y)) : 77)));       // beside a row there is still what was there
    printf("%s %.5f\n", what, worst);
    good = good && worst < 0.03;                                    // the way is more than 20 points long, FP16 goes in steps of 1/64 there, and it is made of three sums
}
int main()
{
    const unsigned W = 256, H = 160;
    std::mt19937 r(1);
    const auto some = [&](unsigned c, unsigned w, unsigned h, float size) { F f(c, w, h); for (float &v : f.v) v = float(__fp16((float(r() % 20001) / 10000 - 1) * size)); return f; };
    F pictures = some(6, W, H, 1), features = some(12, W, H, 1), one = some(13, W / 4, H / 4, 1), two = some(13, W / 2, H / 2, 1), three = some(13, W, H, 1), four = some(13, W, H, 1);
    // In the corners the way leads far out of the picture.
    for (unsigned k = 0; k < 4; k++) one.at(k, 0, 0) = -5, one.at(k, W / 4 - 1, H / 4 - 1) = 5;
    Moves m(W, H, 3);
    Real p = real(pictures), f = real(features), a = real(one), b = real(two), c = real(three), d = real(four), x(32, W / 2, H / 2), y(32, W, H), z(32, W, H), end(4, W, H);
    m.take(p.r, f.r);
    m.half(a.r, x.r);
    F way = part(one, 0, 4, 4);
    way = larger(way, 4);
    F all = smaller(whole(pictures, features, way, larger(part(one, 4, 9, 1), 4)));
    for (unsigned k = 28; k < 32; k++) for (unsigned q = 0; q < H / 2; q++) for (unsigned u = 0; u < W / 2; u++) all.at(k, u, q) /= 2;
    same("half", all, x);
    m.full(b.r, y.r);
    plus(way, larger(part(two, 0, 4, 2), 2));
    same("full", whole(pictures, features, way, larger(part(two, 4, 9, 1), 2)), y);
    m.again(c.r, z.r);
    plus(way, part(three, 0, 4, 1));
    same("again", whole(pictures, features, way, part(three, 4, 9, 1)), z);
    m.last(d.r, end.r);
    plus(way, part(four, 0, 4, 1));
    same("last", way, end);
    // A way that is not a number or endless must not read anywhere where nothing is.
    for (unsigned k = 0; k < 4; k++) for (unsigned q = 0; q < H / 4; q++) for (unsigned u = 0; u < W / 4; u++) a.r.line(k, q)[u] = u % 3 ? u % 3 == 1 ? __fp16(INFINITY) : __fp16(-INFINITY) : __fp16(NAN);
    m.half(a.r, x.r);
    m.full(b.r, y.r);
    m.again(c.r, z.r);
    puts("inside");
    return !good;
}
'''


# The helpers: every part exactly once, even if one job follows right after the other, and no helper takes something of the next. And macOS really gives them their deadline
CREW = r'''
#include "redstone-moves.h"
#include <cstdio>
using namespace rsneural;
int main()
{
    unsigned wrong = 0, seen = 0;
    for (unsigned threads : { 0u, 1u, 2u, 4u, 9u }) for (int again = 0; again < 20; again++) {
        Crew crew(threads);
        for (unsigned round = 0; round < 60; round++) {
            const unsigned n = round % 7 * (round % 5);
            std::vector<unsigned> done(n + 1);                      // not atomic: two who do the same part are told by the sanitizer as well
            crew.all(n, [&](unsigned i) { done[i] += round + 1; });
            for (unsigned i = 0; i < n; i++) { wrong += done[i] != round + 1; seen++; }
            wrong += done[n] != 0;
        }
    }
    printf("%u parts, %u wrong\n", seen, wrong);
    const int given = rs_deadline(3, 10);
    thread_time_constraint_policy_data_t is = {};
    mach_msg_type_number_t n = THREAD_TIME_CONSTRAINT_POLICY_COUNT;
    boolean_t made_up = FALSE;
    const kern_return_t k = thread_policy_get(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&is, &n, &made_up);
    printf("deadline %d %d %d\n", given, k, made_up || !is.computation);
    return wrong != 0;
}
'''


class Moves(unittest.TestCase):
    @unittest.skipUnless(CLANG and platform.machine() == 'arm64', 'needs clang++ and an Apple chip')
    def test_crew(self):
        """The helpers do every part exactly once, and they have their deadline"""
        with tempfile.TemporaryDirectory() as d:
            (Path(d)/'a.cpp').write_text(CREW)
            r = subprocess.run([CLANG, '-arch', 'arm64', '-std=c++20', '-O1', '-g', '-Wall', '-Wextra', '-Werror', '-fsanitize=thread', '-mmacosx-version-min=15.0', '-I', str(BRIDGE), d+'/a.cpp', '-o', d+'/a'],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            self.assertEqual(r.returncode, 0, r.stdout.decode()[:3000])
            r = subprocess.run([d+'/a'], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            self.assertEqual((r.returncode, r.stdout.decode().splitlines()[-2:]), (0, ['34900 parts, 0 wrong', 'deadline 1 0 0']), r.stdout.decode()[:3000])

    @unittest.skipUnless(CLANG and platform.machine() == 'arm64', 'needs clang++ and an Apple chip')
    def test_moves(self):
        """The moving between the levels against the simple calculation, and nothing reads or writes beside its field"""
        with tempfile.TemporaryDirectory() as d:
            (Path(d)/'a.cpp').write_text(MOVES)
            r = subprocess.run([CLANG, '-arch', 'arm64', '-std=c++20', '-O2', '-Wall', '-Wextra', '-Werror', '-fsanitize=address,undefined', '-fno-sanitize-recover=undefined', '-mmacosx-version-min=15.0',
                                '-I', str(BRIDGE), d+'/a.cpp', '-o', d+'/a'], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            self.assertEqual(r.returncode, 0, r.stdout.decode()[:3000])
            r = subprocess.run([d+'/a'], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            self.assertEqual((r.returncode, r.stdout.decode().splitlines()[-1]), (0, 'inside'), r.stdout.decode()[:3000])


class Acts(unittest.TestCase):
    def test_acts(self):
        """The three acts are the plan of the graphics chip without the steps that the Neural Engine and the processor do now. Order, textures and buffers stay."""
        for display, way in [(d, w) for d in layout.DISPLAYS for w in ('simd', 'simd32')]:
            acts = neural_text.acts(display, way)
            self.assertEqual(neural_text.written(display, '')['acts32' if way == 'simd32' else 'acts'], acts)
            # no program that the way does not have itself: the bridge refuses it (redstone-net.h, read_acts)
            known = {(s['source'], s['kernel']) for s in plan.before(way, display)+plan.network(way, {'model': 0, 'decoder': 0, 'edge': 0}, display)+plan.last(display)}
            self.assertLessEqual({(s['source'], s['kernel']) for act in acts for s in act if s['at'] != 'neural'}, known)
            whole = [dict({'when': 'always'}, **s) for s in plan.before(way, display)+plan.network(way, {'model': 0, 'decoder': 0, 'edge': 0}, display)+plan.last(display)]
            kept = [s for act in acts for s in act if s['at'] != 'neural']
            self.assertEqual(kept, [s for s in whole if not s['at'].isdigit() or int(s['at']) not in range(1, 190) or s['at'] == '152'])
            own = [s for act in acts for s in act if s['at'] == 'neural']
            self.assertEqual([s['kernel'] for s in own], ['rs_neural_pictures', 'rs_neural_way', 'rs_neural_warped', 'rs_neural_shares'])
            self.assertEqual({s['kernel'] for s in own}, set(re.findall(r'kernel void (\w+)\(', neural_text.TEXT)))
            for s, name in zip(own, ('pictures', 'way', 'warped', 'shares')):
                size = layout.flow(display) if name == 'way' else neural_text.surfaces(display)[name][1:]
                self.assertTrue(all((g-1)*e < n <= g*e for g, e, n in zip(s['groups'], s['threads'], size)))
                self.assertIn('neural_'+name, [b[2] for b in s['bind']])
                self.assertLessEqual(neural_text.surfaces(display)[name][0]*neural_text.surfaces(display)[name][2], 16384)      # a texture may be as high as that

    @unittest.skipUnless(METAL, 'no Metal compiler')
    def test_kernels(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d)/'a.metal').write_text(neural_text.TEXT)
            for display in layout.DISPLAYS:
                r = subprocess.run(['xcrun', 'metal', '-std=metal3.1', '-Wall', '-Wextra', '-Werror', '-fno-fast-math', '-DRS_W=%d' % display[0], '-DRS_H=%d' % display[1], '-fsyntax-only', d+'/a.metal'],
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
                self.assertEqual(r.returncode, 0, r.stdout.decode()[:2000])


class Folder(unittest.TestCase):
    """The folder of one output: made, checked, made anew, and never half"""
    SIZE = '1920x1080'

    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.redstone = Path(d.name)
        (self.redstone/'amd').mkdir()
        (self.redstone/'amd/model.bin').write_bytes(invented())
        self.plan('ab'*32)

    def plan(self, of):
        (self.redstone/'redstone.json').write_text(json.dumps({'v': 1, 'files': {'plan.json': of}}))

    def call(self, *words):
        r = subprocess.run((sys.executable, '-E', '-s', '-B', str(HERE/'neural.py'))+words, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        return r.returncode, r.stdout.decode()

    def test_folder(self):
        self.assertEqual(self.call('--check', str(self.redstone), self.SIZE)[0], 4)
        code, said = self.call('--make', str(self.redstone), self.SIZE)
        self.assertEqual((code, json.loads(said)['ok']), (0, True), said)
        folder = self.redstone/'neural'/self.SIZE
        self.assertEqual([p.name for p in folder.parent.iterdir()], [self.SIZE])
        self.assertEqual(neural.check(self.redstone, self.SIZE), (0, ''))
        plan_, mark = json.loads((folder/'plan.json').read_text()), json.loads((folder/'redstone.json').read_text())
        self.assertEqual((plan_['of'], mark['of'], mark['tested'], mark['made_by']), ('ab'*32, 'ab'*32, {}, neural.made_by()))
        self.assertEqual(plan_['acts'], json.loads(json.dumps(neural_text.acts((1920, 1080)))))
        self.assertEqual(plan_['surfaces'], {'neural_pictures': [256, 6*160], 'neural_way': [256, 4*160], 'neural_warped': [480, 24*272], 'neural_shares': [480, 5*272]})
        self.assertEqual({p.name for p in folder.iterdir()}, {'plan.json', 'neural.metal', 'redstone.json', *(n+'.mlpackage' for n in neural.PARTS)})
        # What macOS puts beside it and what setup.py writes into it does not belong to the checksums. A new folder begins without both.
        (folder/'look.mlmodelc').mkdir()
        (folder/'redstone.json').write_text(json.dumps(dict(mark, tested={'ok': True})))
        self.assertEqual(neural.check(self.redstone, self.SIZE)[0], 0)
        (folder/'redstone.json').write_text(json.dumps(dict(mark, made_by='ef'*32)))      # from another version of these files
        self.assertEqual(neural.check(self.redstone, self.SIZE)[0], 3)
        (folder.parent/('.%s.left' % self.SIZE)).mkdir()
        neural.make(self.redstone, self.SIZE)
        self.assertEqual([p.name for p in folder.parent.iterdir()], [self.SIZE])
        self.assertFalse((folder/'look.mlmodelc').exists())
        self.assertEqual(json.loads((folder/'redstone.json').read_text())['tested'], {})
        self.plan('cd'*32)                                          # Redstone was made anew: the acts belong to another plan.
        self.assertEqual(neural.check(self.redstone, self.SIZE)[0], 3)
        neural.make(self.redstone, self.SIZE)
        weights = folder/'blend.mlpackage/Data/com.apple.CoreML/weights/weight.bin'
        data = bytearray(weights.read_bytes())
        data[5000] ^= 1
        weights.write_bytes(data)
        self.assertEqual(neural.check(self.redstone, self.SIZE)[0], 4)

    def test_everything_that_makes_it_counts(self):
        """If a file changes that the folder is made of, it has to be made anew: neural.py and everything it takes from here"""
        seen, rest = set(), ['neural.py']
        while rest:
            name = rest.pop()
            if name not in seen:
                seen.add(name)
                rest += [n+'.py' for line in re.findall(r'(?m)^(?:import|from) (.+)$', (HERE/name).read_text()) for n in re.findall(r'\w+', line) if (HERE/(n+'.py')).is_file()]
        self.assertEqual(set(neural.MADE_OF), seen)

    def test_refused(self):
        for size in ('1920x1088', '1920', 'x', '', '../1920x1080', '1920x1080x', '-1920x1080'):
            self.assertEqual(self.call('--make', str(self.redstone), size)[0], 1, size)
            self.assertEqual(neural.check(self.redstone, size)[0], 4, size)
        self.assertFalse((self.redstone/'neural').exists())
        (self.redstone/'amd/model.bin').write_bytes(b'short')        # something goes wrong in the middle of the work
        self.assertEqual(self.call('--make', str(self.redstone), self.SIZE)[0], 1)
        self.assertEqual(list((self.redstone/'neural').iterdir()), [])
        self.assertEqual(self.call('--make')[0], 2)

    @unittest.skipUnless(CLANG and platform.machine() == 'arm64', 'needs clang++ and an Apple chip')
    def test_what_the_test_refuses(self):
        """The test says no if the numbers are wrong, if the generated frame would not be in time at the pace of a title, and if in truth the processor calculates: Core ML hands it without a
        word what the Neural Engine cannot do, and the numbers are right then."""
        late = 'both take %.1f ms for a picture, and even at 15 frames a second there is only time for 19.0'
        cases = ((3.3, 4.32, 1.8, 4.44, ''), (2.7, 6.87, 2.4, 7.21, ''), (3.0, 15.33, 4.4, 15.74, ''), (3.0, 7.36, 2.05, 7.5, ''), (3.0, 7.36, 2.05, 19.23, late % 19.23), (3, 5, 1, 19.1, late % 19.1),
                  (24.1, 8, 3, 8, 'the numbers are too far off'), (0.4, 40, 160, 40, 'macOS calculates them on the processor'), (3, 12, 11, 12, 'macOS calculates them on the processor'),
                  (3, 5, 1, float('nan'), late % float('nan')), (float('nan'), 5, 2, 5, 'the numbers are too far off'))
        program = '#include "redstone-neural.h"\n#include <cmath>\nint main() {\n'+''.join('puts(rsneural::refused(%s, %s, %s, %s).c_str());\n' % tuple('NAN' if x != x else repr(float(x)) for x in f[:4]) for f in cases)+(
                  'printf("%.0f %.0f %.0f\\n", rs_paces(0.009), rs_paces(0.014), rs_paces(rs_spare(1 / 42.0)));\n}')
        with tempfile.TemporaryDirectory() as d:
            r = subprocess.run([CLANG, '-arch', 'arm64', '-std=c++20', '-fobjc-arc', '-Wall', '-Wextra', '-Werror', '-mmacosx-version-min=15.0', '-I', str(BRIDGE), '-x', 'objective-c++', '-', '-framework', 'CoreML',
                                '-framework', 'CoreVideo', '-framework', 'IOSurface', '-framework', 'Foundation', '-o', d+'/test'], input=program.encode(), stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            self.assertEqual(r.returncode, 0, r.stdout.decode()[:2000])
            self.assertEqual(subprocess.run([d+'/test'], stdout=subprocess.PIPE).stdout.decode().split('\n')[:-1], [f[4] for f in cases]+['30 20 42'])
        self.assertIn('refused(square, Times::at(fast.all, .5), cost, half)', (HERE/'neural.sh').read_text())
        # setup.py tells it with the same calculation and writes it down as the bridge reads it
        setup = (HERE/'setup.py').read_text()
        self.assertIn('return round(0.3/(ms*1e-3+0.001))', setup)
        self.assertIn('{ return 0.3 / (needs + 0.001); }', (BRIDGE/'redstone-spare.h').read_text())
        self.assertIn('\\"paced\\":%.2f', (HERE/'neural.sh').read_text())

    @unittest.skipUnless(CLANG and platform.machine() == 'arm64', 'needs clang++ and an Apple chip')
    def test_engine(self):
        """The library can be built and opened, and says why it does not go without a test, after another macOS or without a folder, before it asks Core ML anything.
        Who does not open it has no Core ML."""
        program = r'''
#include "redstone-engine.h"
#include <cstdio>
#include <mach-o/dyld.h>
#include <cstring>
static bool there(const char *what) { for (uint32_t i = 0; i < _dyld_image_count(); i++) if (strstr(_dyld_get_image_name(i), what)) return true; return false; }
int main(int, char **argv)
{
    std::string why;
    rsengine::Engine e;
    printf("%d", there("CoreML.framework"));
    for (const char *library : { "", "/nowhere.dylib", (const char *)argv[1] }) { why.clear(); const bool got = e.open(library, argv[2], 1920, 1080, false, why); printf("|%d %d %s", got, bool(e), why.c_str()); }
    printf("|%d", there("CoreML.framework"));
}
'''
        neural.make(self.redstone, self.SIZE)
        folder = self.redstone/'neural'/self.SIZE
        mark = json.loads((folder/'redstone.json').read_text())
        here = {n: subprocess.run(['/usr/sbin/sysctl', '-n', k], stdout=subprocess.PIPE).stdout.decode().strip() for n, k in (('chip', 'machdep.cpu.brand_string'), ('build', 'kern.osversion'))}
        with tempfile.TemporaryDirectory() as d:
            library, test = d+'/engine.dylib', d+'/test'
            r = subprocess.run(['/bin/sh', str(HERE/'engine.sh'), library], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            self.assertEqual((r.returncode, r.stdout), (0, b''))
            r = subprocess.run([CLANG, '-arch', 'arm64', '-std=c++20', '-Wall', '-Wextra', '-Werror', '-mmacosx-version-min=15.0', '-I', str(BRIDGE), '-x', 'c++', '-', '-o', test], input=program.encode(),
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            self.assertEqual(r.returncode, 0, r.stdout.decode()[:2000])
            for tested, says in (({}, 'Setup has not tested'), ({'ok': False, **here}, 'did not pass'), ({'ok': True, 'chip': here['chip']}, 'another chip or another macOS'),
                                 ({'ok': True, **here, 'build': '1A1'}, 'another chip or another macOS'), ({'ok': True, **here, 'chip': 'Apple M0'}, 'another chip or another macOS')):
                (folder/'redstone.json').write_text(json.dumps(dict(mark, tested=tested)))
                said = subprocess.run([test, library, str(folder)], stdout=subprocess.PIPE).stdout.decode().split('|')
                self.assertEqual((said[0], said[-1]), ('0', '1'))
                self.assertTrue(said[1].startswith('0 0 its library is not there') and said[2].startswith('0 0 its library is not there'), said)
                self.assertTrue(said[3].startswith('0 0 ') and says in said[3], said)


if __name__ == '__main__':
    unittest.main()
