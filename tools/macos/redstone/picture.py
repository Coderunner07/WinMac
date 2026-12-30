#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""picture.py: makes, out of the Metal text that spirv-cross writes for AMD's picture programs, the programs our bridge calls. They are narrow
replacements: each tells how often it has to fit. If a place does not fit exactly so, the converter stops instead of writing something wrong. AMD's text
itself is nowhere in here."""
import re

from picture_text import HEAD, NETWORK, SPLAT, SPLAT_32, SPLAT_64, WARP

# So the sizes are called in the text (HEAD in picture_text.py): what is shown, what is rendered, and the picture of motion and depth in between
DISPLAY, RENDER, MIDDLE = ('RS_W', 'RS_H'), ('RS_RW', 'RS_RH'), ('RS_MW', 'RS_MH')
# number of the step: our name for it
NAMES = {388: 'rs_dilate', 393: 'rs_dilate_jitter', 391: 'rs_carry', 392: 'rs_splat', 0: 'rs_look', 18: 'rs_join', 54: 'rs_warp_64', 83: 'rs_warp_128', 112: 'rs_warp_256',
         149: 'rs_flow', 150: 'rs_flow_edge', 151: 'rs_flow_out', 152: 'rs_second', 190: 'rs_blend'}
# What is fixed in the constants once it is compiled: the sizes, the whole picture, SDR, reversed depth. The rest comes with every frame from the bridge (FRAME).
FIXED = {
    'CsFrameInterpolationConstants': {'renderSize': 'uint2(RS_RW, RS_RH)', 'displaySize': 'uint2(RS_W, RS_H)', 'backBufferTransferFunction': '0u', 'hudlessAttachedFactor': '0',
                                      'dispatchFlags': '0', 'minMaxLuminance': 'float2(0.0, 100.0)', 'generationRectMinUV': 'float2(0.0)', 'generationRectMaxUV': 'float2(1.0)'},
    'CsDilate': {'renderSize': 'int2(RS_RW, RS_RH)', 'displaySize': 'int2(RS_W, RS_H)', 'dispatchSize': 'int2(RS_MW, RS_MH)', 'generationRectMinUV': 'float2(0.0)',
                 'generationRectMaxUV': 'float2(1.0)', 'depthInverted': '1u', 'colorRectMinUV': 'float2(0.0)', 'colorRectMaxUV': 'float2(1.0)'},
    'CsAMDSplatting64Constants': {'dstSize': 'int2(RS_MW, RS_MH)', 'renderSize': 'int2(RS_RW, RS_RH)', 'generationRectMinUV': 'float2(0.0)', 'generationRectMaxUV': 'float2(1.0)',
                                  'depthInverted': '1u'}}


class Odd(Exception):
    """The text of spirv-cross looks different than expected."""


class Text:
    """A text and replacements in it, each with the number of places"""

    def __init__(self, number, text):
        self.number, self.text = number, text

    def swap(self, old, new, times=1):
        n = self.text.count(old)
        if n != times:
            raise Odd('step %d: %d places instead of %d for %.60r' % (self.number, n, times, old))
        self.text = self.text.replace(old, new)

    def change(self, pattern, new, times=1):
        self.text, n = re.subn(pattern, new, self.text)
        if n != times:
            raise Odd('step %d: %d places instead of %d for %.60r' % (self.number, n, times, pattern))

    def size(self, texture, width, height, times):
        """The size of a texture as a number the compiler knows, instead of a question to the graphics chip"""
        self.swap('%s.get_width()' % texture, width, times)
        self.swap('%s.get_height()' % texture, height, times)


def program(number, text, entry):
    """The text of one program: fixed numbers put in, reads limited, under our name and in a namespace of its own"""
    t = Text(number, text)
    t.text = text[text.index('using namespace metal;')+len('using namespace metal;'):].strip('\n')+'\n'
    if 'ScratchBuffer' in t.text:
        # In the text the working buffer is an array of length 1. As a plain pointer the graphics chip calculates without a wrong assumption about its end.
        t.change(r'struct type_RWByteAddressBuffer\s*\{\s*uint _m0\[1\];\s*\};\s*', '')
        t.swap('device type_RWByteAddressBuffer& ScratchBuffer', 'device uint* ScratchBuffer')
        t.text = t.text.replace('ScratchBuffer._m0[', 'ScratchBuffer[')
        if 'ScratchBuffer.' in t.text or 'RWByteAddressBuffer' in t.text:
            raise Odd('step %d: another use of the arena' % number)
    before = ''
    # 151 divides by the size of a field. By a number it knows already the compiler divides differently, and the last bit comes out different: here the table stays.
    if 'CsTensorSizes' in t.text and number != 151:
        t.change(r'constant type_CsTensorSizes& CsTensorSizes \[\[buffer\(\d+\)\]\], ', '')
        before = 'constant type_CsTensorSizes CsTensorSizes = {{RS_SIZES}};\n'
    inside = ''
    for name, values in FIXED.items():
        if name in t.text:
            t.swap('constant type_%s& %s [[' % (name, name), 'constant type_%s& rs_frame [[' % name)
            for field in values:
                if not re.search(r'struct type_%s\s*\{[^}]*\b%s;' % (name, field), t.text):
                    raise Odd('step %d: no field %s' % (number, field))
            inside += '    type_%s %s = rs_frame;\n' % (name, name)+''.join('    %s.%s = %s;\n' % (name, f, v) for f, v in values.items())
    if number in READS:
        for texture, size in READS[number].items():
            t.text, n = re.subn(r'\b%s\.read\(' % texture, 'rs_read<%s, %s>(%s, ' % (size+(texture,)), t.text)
            if not n:
                raise Odd('step %d: %s is not read' % (number, texture))
    if number in SPECIAL:
        SPECIAL[number](t)
    kernel = 'kernel void %s(' % entry
    t.swap(kernel, before+kernel)
    at = t.text.index('{', t.text.index(kernel))
    t.text = t.text[:at+1]+'\n'+inside+t.text[at+1:].lstrip('\n')
    t.swap(kernel, 'kernel void %s(' % NAMES[number])
    return t


# Textures that are read at calculated places, and their size: outside is 0
READS = {388: {'r_input_mv': RENDER, 'r_input_depth': RENDER}, 393: {'r_input_mv': RENDER, 'r_input_depth': RENDER},
         391: {'r_input_mv0': MIDDLE, 'r_input_depth0': MIDDLE},
         152: {'r_input_packed_splatted0to05': MIDDLE, 'r_input_packed_splatted1to05': MIDDLE},
         190: {'r_input_packed_splatted0to05': MIDDLE, 'r_input_packed_splatted1to05': MIDDLE}}


def dilate(t):
    # The picture of the distortion is always empty here.
    t.change(r'r_distortion_field\.sample\(g_sampler_linear, _\d+, level\(0\.0\)\)\.xy', 'float2(0.0)')
    t.change(r'texture2d<float> r_distortion_field \[\[texture\(\d+\)\]\], ', '')


def carry(t):
    # Two vectors get their last field only after they were read as a whole once.
    t.change(r'float4 (_\d+);\n(\s+\1\.z = precise::max)', r'float4 \1 = {};\n\2', 2)
    # The picture with 64 bits for each point is read as two times 32 bits, which works on every chip.
    t.swap('texture2d<ulong> r_packed_splatted1to0', 'texture2d<uint> r_packed_splatted1to0')
    t.change(r'ulong4 (_\d+) = (r_packed_splatted1to0\.read\(.*\));\s+ulong (_\d+) = \1\.x;', r'uint4 \1 = \2; ulong \3 = as_type<ulong>(\1.xy);')
    for texture, times in (('r_input_mv0', 2), ('r_input_depth0', 1)):
        t.size(texture, *MIDDLE, times)


def gather(t):
    # Integers cannot be mixed: fetching four points takes a sampler that does not ask for it either.
    t.swap('.gather(g_sampler_linear,', '.gather(rs_nearest,', 4)
    for texture in READS[t.number]:
        t.size(texture, *MIDDLE, t.text.count(texture+'.get_width()'))


def second(t):
    gather(t)
    t.size('r_input_rgb0', *DISPLAY, 1)
    # The picture of the second network is a quarter of the one shown. At 1920x1080 it is 270 rows in a field of 272: AMD's program stretches it to 272 and is
    # up to two rows off at the bottom. At the other outputs the field is exactly as large as the picture.
    t.change(r'(int2 (_\d+) = int2\(CsTensorSizes\.tensorSizes\[72\]\.xy\);[\s\S]*float2 _\d+ = )float2\(\2\);', r'\1float2(RS_W / 4.0, RS_H / 4.0);')


def blend(t):
    gather(t)
    weights(t)
    t.size('r_input_rgb0', *DISPLAY, 1)
    t.change(r'r_hudless_ui\.read\(uint2\(gl_GlobalInvocationID\.xy\), 0u\)', 'float4(0.0)', t.text.count('r_hudless_ui.read('))
    t.change(r'texture2d<float> r_hudless_ui \[\[texture\(\d+\)\]\], ', '')
    t.change(r'(rw_prediction\.write\(float4\(\w+, )0\.0\)', r'\g<1>1.0)')


def weights(t):
    """The six weights of a point lie side by side. 190 fetches two at a time and calculates every place anew; this way it fetches the six of each of the four
    neighbors together."""
    n = 0

    def place(m):
        nonlocal n
        n += 1
        return 'const uint %s = 3u * (962u * (uint(%s.y) + 1u) + uint(%s.x) + 1u) + (uint(%s.z) >> 1u);' % (m[4], m[2], m[2], m[3])
    t.text = re.sub(r'uint4 (_\d+) = uint4\((_\d+) \+ (_\d+)\) \+ uint4\(1u, 1u, 0u, 0u\);\s+'
                    r'uint (_\d+) = \(\(\(\(12u \* \1\.x\) \+ \(11544u \* \1\.y\)\) \+ \(2u \* \1\.z\)\) \+ \(6256848u \* \1\.w\)\) >> 2u;', place, t.text)
    if n != 4:
        raise Odd('step 190: %d places in the arena instead of 4' % n)


def pointers(t):
    """The programs calculate a place of its own for every word in the working buffer. The compiler then does not see that words lie side by side and fetches
    each by itself. With one pointer for each point and fixed distances behind it, it fetches them together. They are the same places."""
    names = []

    def pointer(m):
        name, point, z, x, y, more, pixel, row, base = m[8], m[2] or m[4], int(m[3] or 0), m[5], m[6], int(m[7]), m[9], m[10], m[11] or '0'
        if int(pixel) % 4 or int(row) % 4 or int(base) % 4 or (z+more) % 2:
            raise Odd('step %d: a word that does not start at a word' % t.number)
        names.append(name)
        # The point itself is sometimes needed for something else.
        kept = m[0][:m[0].index(';')+1]+' ' if len(re.findall(r'\b%s\b' % m[1], t.text)) > 5 else ''
        return kept+'device uint* %s = ScratchBuffer + ((%su * (uint(%s.x) + %su) + %su * (uint(%s.y) + %su) + %su) >> 2u) + %d;' % (name, pixel, point, x, row, point, y, base, (z+more)//2)
    t.text = re.sub(r'uint4 (_\d+) = (?:uint4\((_\d+)(?: \+ int4\(0, 0, (\d+), 0\))?\)|(_\d+)) \+ uint4\((\d)u, (\d)u, (\d+)u, 0u\);\s+'
                    r'uint (_\d+) = \(+(\d+)u \* \1\.x\) \+ \((\d+)u \* \1\.y\)\) \+ \(2u \* \1\.z\)\) \+ \(\d+u \* \1\.w\)\)(?: \+ (\d+)u\))? >> 2u;', pointer, t.text)
    if len(names) != POINTERS[t.number]:
        raise Odd('step %d: %d places in the arena instead of %d' % (t.number, len(names), POINTERS[t.number]))
    known = '|'.join(names)
    t.text = re.sub(r'\buint (_\d+) = (%s) \+ (\d+)u;' % known, lambda m: names.append(m[1]) or 'device uint* %s = %s + %s;' % (m[1], m[2], m[3]), t.text)
    known = '|'.join(names)
    t.text = re.sub(r'\bScratchBuffer\[(%s)\]' % known, r'\1[0]', t.text)
    t.text = re.sub(r'\bScratchBuffer\[(%s) \+ (\d+)u\]' % known, r'\1[\2]', t.text)


def summands(t, text):
    """The summands of a sum, even if the program keeps partial sums under names"""
    while text.startswith('(') and closing(text, 0) == len(text)-1:
        text = text[1:-1]
    depth = 0
    for i, c in enumerate(text):
        depth += (c == '(')-(c == ')')
        if not depth and text.startswith(' + ', i):
            return summands(t, text[:i])+summands(t, text[i+3:])
    if re.fullmatch(r'_\d+', text):
        named = re.search(r'\bhalf %s = (.*);' % text, t.text)
        if named and ' + ' in named[1]:
            return summands(t, named[1])
    return [text]


def closing(text, at):
    """Where the parenthesis closes that opens at `at`"""
    depth = 0
    for i in range(at, len(text)):
        depth += (text[i] == '(')-(text[i] == ')')
        if not depth:
            return i
    raise Odd('unbalanced text')


def quarter(t):
    """54 calculates four points of the finer field for each of its 128x80 points and takes their mean. Those are too few threads with too much work to fill the
    graphics chip. So here a thread calculates only one of the four, the one at rs_place, and gives its summands away; WARP in picture_text.py adds them up, in
    the same order."""
    pointers(t)
    t.change(r'(uint4 _\d+ = _\d+ \* uint4\(2u\));(\s+float2)', r'\1 + uint4(rs_place, 0u, 0u);\2')
    value = r'as_type<uint>\(half2\(float2\(float\((.*?)\), 0\.0\)\)\)'
    rows = list(re.finditer(r'\n\s+_\d+\[\d\] = %s \| \(%s << 16u\);' % (value, value), t.text))
    if len(rows) != 24:
        raise Odd('step %d: %d results instead of 24' % (t.number, len(rows)))
    out = []
    for k, text in enumerate(v for row in rows[8:] for v in row.groups()):
        if k >= 28:                                     # the motion itself, halved once more
            text = re.fullmatch(r'\((.*)\) / half\(2\.0\)', text)[1]
        all_four = re.fullmatch(r'(.*) / half\(4\.0\)', text)[1]
        if all_four == '(half(0.5) * half(4.0))':
            four = ['half(0.5)']*4
        else:
            four = summands(t, all_four)
        if len(four) != 4:
            raise Odd('step %d: %d summands instead of 4' % (t.number, len(four)))
        out.append('\n        rs_part[%d] = %s;' % (k, four[0]))
    # What the three other points write is dropped, and with it everything that is only calculated for it.
    t.text = t.text[:rows[8].start()]+''.join(out)+t.text[rows[-1].end():]
    for row in reversed(rows[2:8]):
        t.text = t.text[:row.start()]+t.text[row.end():]


# How many places the programs calculate this way
POINTERS = {54: 112}
SPECIAL = {54: quarter, 388: dilate, 393: dilate, 391: carry, 152: second, 190: blend}


def function(t, name, more):
    """The program becomes a function that our own program calls."""
    head = re.search(r'kernel void %s\((.*)\)\n' % NAMES[t.number], t.text)
    t.swap(head[0], 'inline void %s(%s, %s)\n' % (name, re.sub(r' \[\[\w+(\(\d+\))?\]\]', '', head[1]), more))


def splat(t):
    """392 only calculates where a point goes and with which value; SPLAT in picture_text.py puts it in."""
    t.change(r'bool (_\d+) = (_\d+)\.x != 65504\.0;', r'bool \1 = \2.x != 65504.0 && !isnan(\2.x);')
    t.change(r'int2 (_\d+) = int2\((\(float2\(0\.5\) \+ float2\(_\d+\)\) \+ \(_\d+ \* _\d+\))\);', r'hit.to = \2; int2 \1 = int2(hit.to);')
    t.change(r'rw_splatted\.write\(as_type<uint2>\((.*)\)\.xyyy, uint2\(uint2\(_\d+\)\)\);', r'hit.word = \1;')
    t.change(r'texture2d<uint, access::write> rw_splatted \[\[texture\(2\)\]\], ', '')
    # The value is the same for all four points: calculated once, without the questions in between. SPLAT asks whether a point lies in the picture.
    t.change(r'for \(int (_\d+) = 0; \1 < 2; \1\+\+\)', r'const int \1 = 0;', 2)
    t.change(r'if \(all\((_\d+) < CsAMDSplatting64Constants\.dstSize\)\)', '')
    # Picture and target have the same size: the nearest point is its own.
    t.change(r'(r_input_flow|r_depth)\.sample\(g_sampler_nearest, _\d+, level\(0\.0\)\)', r'\1.read(gl_GlobalInvocationID.xy)', 2)
    function(t, 'splat', 'thread rs_splat_hit &hit')


def text(raw, entries, numbers, words=False):
    """raw: {number: text of spirv-cross}. Gives the text of the picture programs. words: 392 for chips without 64-bit atomics in textures"""
    out = [HEAD]
    for n in numbers:
        t = program(n, raw[n], entries[n])
        if n == 392:
            splat(t)
        if n == 54:
            function(t, 'warp', 'uint2 rs_place, thread half (&rs_part)[32]')
        out.append('namespace rs_step_%d {\n%s}\n' % (n, t.text if n in (54, 392) else re.sub(r'kernel void (\w+)\(', r'[[host_name("\1")]] kernel void \1(', t.text)))
        if n == 54:
            out.append(WARP)
        if n == 392:
            out.append(SPLAT+(SPLAT_32 if words else SPLAT_64))
    return '\n'.join(out)


def network(raw, entry):
    """AMD's last step as a function for our own one (clean_text.py): rs_network calculates one point."""
    t = program(190, raw, entry)
    t.change(r'rw_prediction\.write\(float4\((\w+), 1\.0\), uint2\(gl_GlobalInvocationID\.xy\)\);', r'rs_color = \1;')
    t.change(r'texture2d<float, access::write> rw_prediction \[\[texture\(\d+\)\]\], ', '')
    t.change(r'constant type_CsFrameInterpolationConstants& rs_frame \[\[buffer\(\d+\)\]\], ', '')
    t.swap('CsFrameInterpolationConstants = rs_frame;', 'CsFrameInterpolationConstants = {};')
    function(t, 'blend', 'thread float3 &rs_color')
    return 'namespace rs_step_190 {\n%s}\n%s' % (t.text, NETWORK)
