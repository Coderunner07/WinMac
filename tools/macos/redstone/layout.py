#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""layout.py: what lies where. Places in the working buffer and in the model, sizes and steps of the layers. These are facts about the network, no text
and no weight out of it. The same table gives the weights (weights.py), the numbers in our kernels (metal) and the plan (plan.py). All in bytes.

Places and steps are the same for every output: the working buffer is large enough for 3840x2160, and a smaller output fills only the upper left corner
of every field. The output decides how many points a field has, the render size only how large depth and motion come in.

Wider than 3840 or higher than 2160 does not work: AMD has a second network with larger fields for that, which is not in here. So 16:10 ends at
3456x2160 and 21:9 at 3840x1620. tests/test_redstone.py calculates for every output that a field has room and that none meets another one (Room)."""
from collections import namedtuple

# What is shown. It is written only here: the plan tells the bridge what it has steps for. The first output and the render size hold as long as the compiler
# is told nothing else, and only for them there is our own last step. An output counts when tests/test_redstone.py finds room for it (Room) and smoke.sh has
# made its pictures. Every output of the launcher's list has to be here.
DISPLAYS = ((1920, 1080), (2560, 1440), (3840, 2160), (1920, 1200), (2560, 1600), (3456, 2160), (2560, 1080), (3440, 1440), (3840, 1600),
            (2304, 1440), (1728, 1080), (1664, 936), (1280, 720))
RENDER = (1280, 720)
SCRATCH = 58397248


def first(display):
    """The first network works in squares of 256 pixels, rounded up. Its fields have 2, 4, 8, 16 or 32 points for each square."""
    return tuple((n+255)//256 for n in display)


def second(display):
    """The second one in squares of 16 pixels, with 1, 2 or 4 points for each square"""
    return tuple((n+15)//16 for n in display)


def middle(display):
    """Motion and depth between the pictures"""
    return tuple(n//3 for n in display)


def flow(display):
    """The motion that the first network gives to the second"""
    return tuple((n+7)//8 for n in display)


# How a field lies in the working buffer: bytes from point to point, from row to row and from 16 channels to the next (0: all channels together)
Surface = namedtuple('Surface', 'pixel row plane')
S16, S32, S64, S128 = Surface(32, 1088, 21760), Surface(32, 2112, 80256), Surface(32, 4160, 307840), Surface(32, 8256, 1205376)
A64, A128, A256 = Surface(36, 4680, 0), Surface(64, 16512, 0), Surface(64, 30848, 0)

# A layer with weights in FP16. taps: 4 = 2x2 with step 2, 9 = 3x3; up: 2x2 back to twice the size; parts: in how many parts the sum is made
# (0: nothing goes around the layer). each: points for each square (first) that come out; with up, of twice the size.
Layer = namedtuple('Layer', 'step each inputs outputs model source target into out taps parts up')


def layers():
    out = []

    def add(step, each, inputs, outputs, model, source, target, into, to, taps, parts=0, up=False):
        out.append(Layer(step, each, inputs, outputs, model, source, target, into, to, taps, parts, up))
    p16, p32, p64, p128, p256 = 2, 4, 8, 16, 32                      # the fields are named after their width at 1920x1080
    add(20, p32, 32, 96, 91136, 5032080, 5378400, A64, S32, 4)
    add(22, p32, 96, 96, 116096, 5378400, 5859936, S32, S32, 9)
    add(24, p16, 96, 192, 282368, 5859936, 5032080, S32, S16, 4)
    for i in range(8):                                              # 192 channels, to and fro between two fields
        add(26+3*i, p16, 192, 192, 430592+i*664320, *((5032080, 5293200) if i % 2 == 0 else (5293200, 5032080)), S16, S16, 9, 4)
    add(50, p32, 192, 96, 5745152, 5032080, 5293200, S16, S32, 4, up=True)
    add(57, p64, 32, 64, 5905408, 6082576, 9611568, A128, S64, 4)
    add(59, p64, 64, 64, 5922048, 9611568, 5032080, S64, S64, 9)
    add(61, p32, 64, 128, 5996032, 5032080, 6263440, S64, S32, 4)
    for i in range(8):
        add(63+2*i, p32, 128, 128, 6062080+i*295424, 6263440 if i == 0 else 5032080 if i % 2 else 5674128, 5674128 if i % 2 else 5032080, S32, S32, 9, 2)
    add(79, p64, 128, 64, 8425472, 5674128, 6316176, S32, S64, 4, up=True)
    add(86, p128, 32, 48, 8499584, 9611568, 18557488, A256, S128, 4)
    add(88, p128, 48, 48, 8512128, 18557488, 7355696, S128, S128, 9)
    add(90, p64, 48, 96, 8553856, 7355696, 10971824, S128, S64, 4)
    for i in range(8):
        add(92+2*i, p64, 96, 96, 8591104+i*166272, 10971824 if i == 0 else 7355696 if i % 2 else 9202736, 9202736 if i % 2 else 7355696, S64, S64, 9, 1)
    add(108, p128, 96, 48, 9921280, 9202736, 11049776, S64, S128, 4, up=True)
    add(115, p128, 32, 32, 9964672, 19138864, 6150320, A256, A128, 4)
    add(117, p128, 32, 32, 9972992, 6150320, 8561072, A128, A128, 9)
    add(119, p64, 32, 48, 9991552, 8561072, 6150320, A128, S64, 4)
    for i in range(8):
        add(121+3*i, p64, 48, 48, 10004096+i*41728, 7073840 if i % 2 else 6150320, 6150320 if i % 2 else 7073840, S64, S64, 9, 1)
    add(145, p128, 48, 32, 10337920, 6150320, 7073840, S64, A128, 4, up=True)
    # The four whose result estimates the motion: 13 channels and three zeros
    add(52, p64, 96, 16, 5892992, 5293200, 5774736, S32, S64, 4, up=True)
    add(81, p128, 64, 16, 8491264, 6316176, 5032080, S64, S128, 4, up=True)
    add(110, p256, 48, 16, 9958400, 11049776, 14665904, S128, Surface(32, 15424, 0), 4, up=True)
    add(147, p256, 32, 16, 10350336, 7073840, 9484592, A128, Surface(32, 15424, 0), 4, up=True)
    return sorted(out)


LAYERS = layers()
LIFTS = (52, 81, 110, 147)
BLOCKS = [l for l in LAYERS if l.step not in LIFTS]


def tile(l):
    """Points and channels that a SIMD group calculates in one go on the M5"""
    if l.step in LIFTS:
        return 16 if l.each < 32 else 32, 32
    if l.parts == 1 and l.outputs == 48:
        return 32, 16
    return 16, 16 if l.parts == 4 else 48 if l.parts == 1 or l.outputs == 48 else 32


def simd_tile(l):
    """Points of a SIMD group without those units, and how many of the four places of a 2x2 it calculates at once"""
    return 8 if l.step in (20, 22) or l.parts > 1 or l.parts == 1 and l.inputs == 48 else 16, 2 if l.up else 1


# The 92 fields whose size AMD's programs read from a table: points for each square in the fields of the first network, twice the motion, those of the
# second, the output
EACH_FIRST = tuple(int(k) for k in ('32 32 16 16 16 32 16 16 16 32 8 4 4 2 2 2 2 2 2 2 2 2 4 8 16 32 8 8 4 4 4 4 4 4 4 4 4 8 16 32 32 16 16 8 8 8 8 8 8 8 8 8 16 32 32 32 16 16 '
                                    '8 8 8 8 8 8 8 8 8 16 32 32').split())
EACH_SECOND = tuple(int(k) for k in '4 4 2 2 2 2 2 1 1 1 1 1 2 2 2 2 2 4 4'.split())


def sizes(display):
    (x, y), (u, v) = first(display), second(display)
    return [(k*x, k*y) for k in EACH_FIRST]+[flow(display)]*2+[(k*u, k*v) for k in EACH_SECOND]+[tuple(display)]


# ---- Borders --------------------------------------------------------------------------------------------------------------------------------------------
# A 3x3 at the edge reads one point beside its field. That has to be 0: above, below and left one point, right up to 34. Where a layer writes only the
# inside, the border stays 0 from then on; so it is cleared only where something else lay before. A step clears up to three fields that do not overlap.
Field = namedtuple('Field', 'width height pixel row plane planes base')


def field(size, surface, channels, base):
    return Field(size[0], size[1], surface.pixel, surface.row, surface.plane, channels//16 if surface.plane else 1, base)


F8_240, F8_120 = Surface(16, 7712, 2097664), Surface(16, 4128, 565536)
F16_480 = Surface(32, 30784, 16684928)
PICTURES, WARPED, MOTION = Surface(36, 17352, 0), Surface(48, 46176, 0), Surface(8, 3856, 0)


def borders(display):
    """{step: fields}"""
    (x, y), (u, v) = first(display), second(display)

    def one(each, *where):
        return field((each*x, each*y), *where)

    def two(each, *where):
        return field((each*u, each*v), *where)
    return {
        1: [one(32, PICTURES, 16, 0), one(16, S128, 32, 5032080), one(16, S128, 32, 7442832)],
        19: [one(8, A64, 16, 5032080), one(4, S32, 96, 5378400)],
        25: [one(2, S16, 192, 5032080), one(2, S16, 192, 5293200)],
        58: [one(8, S64, 64, 9611568), one(4, S32, 128, 6263440)],
        64: [one(4, S32, 128, 5032080), one(4, S32, 128, 5674128)],
        87: [one(16, S128, 48, 18557488), one(8, S64, 96, 10971824)],
        93: [one(8, S64, 96, 7355696), one(8, S64, 96, 9202736)],
        116: [one(16, A128, 32, 6150320)],
        120: [one(8, S64, 48, 6150320), one(8, S64, 48, 7073840)],
        153: [two(4, WARPED, 24, 0), two(4, F16_480, 32, 25027392)],
        157: [two(2, F8_240, 48, 0), two(2, F8_240, 48, 6292992)],
        167: [two(1, F8_120, 64, 6292992), two(1, F8_120, 64, 8555136)],
        177: [two(2, F8_240, 48, 8555136)],
        181: [two(2, F8_240, 48, 6292992), two(4, F16_480, 32, 12585984)]}


def border(f):
    """How many points the border has, and how many of them are left and right of a row"""
    beside = min(f.row//f.pixel-f.width, 34)
    return 2*(f.width+beside)+f.height*beside, beside
