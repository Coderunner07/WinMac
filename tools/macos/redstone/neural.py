#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""neural.py: AMD's two networks as small Core ML models for Apple's Neural Engine. They are made on the player's Mac out of amd/model.bin.

  neural.py --make REDSTONE WIDTHxHEIGHT ...      writes the folder REDSTONE/neural/WIDTHxHEIGHT anew for every output named
  neural.py --check REDSTONE WIDTHxHEIGHT         0 = good, 3 = made by another version or for another plan.json (make it anew), 4 = missing or changed
  neural.py --made-by                             checksum of what makes the files here
A line of JSON tells how it ended. Such a folder has five packages (macOS compiles them there to .mlmodelc), neural.metal and plan.json with the three acts
of the graphics chip (neural_text.py), and redstone.json with the checksums, as in the folder above. Why not all of it is in the one plan.json: who does
not want the Neural Engine is to read nothing of it, and no Mac has to make its Redstone folder anew for it.

Between the levels of the first network the pictures are moved (steps 54, 83, 112), so it is several models. The processor does the moving
(redstone-moves.h); that saves three trips to the graphics chip and back for every picture. As an operation of the Neural Engine (resample) it was much
slower on an M5 Pro.
  look    steps 2 to 52: features of both pictures, made a quarter of the size (18), first estimate
  flow2   57 to 81
  flow3   86 to 110
  flow4   115 to 147
  blend   154 to 188: the second network, five shares for every point
AMD's program rounds the values in the second network to FP8 between the layers. Core ML cannot do that; here they stay FP16, so more exact than there."""
from array import array
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import sys
import tempfile
import time

import coreml
import layout
import neural_text
from layout import LAYERS, LIFTS
from weights import wide

HERE = Path(__file__).resolve().parent
MADE_OF = ('coreml.py', 'layout.py', 'neural.py', 'neural_text.py', 'plan.py', 'weights.py')
MARK = 'redstone.json'
PARTS = ('look', 'flow2', 'flow3', 'flow4', 'blend')
SLOPE = 0.2                                                             # so much stays of a negative value
FOUND = 13                                                              # channels that a level finds: four of motion, nine for the next level


class Weights:
    """The model: tiles of 16x16 (output, input), behind them the biases in FP32. Core ML wants every output with all of its inputs together."""

    def __init__(self, model):
        self.model = model

    def bias(self, at, n):
        return coreml.halves(struct.unpack_from('<%df' % n, self.model, at))

    def tiles(self, at, outputs, inputs, taps, small=False, up=False, used=None):
        """outputs, inputs: as in the model, multiples of 16. used: how many of them really exist; the rest is 0. up: first the input, then the output."""
        outs, ins = used or (outputs, inputs)
        n = outputs*inputs*taps
        values = wide(self.model[at:at+n]) if small else array('H', self.model[at:at+2*n])
        out = array('H', bytes(2*outs*ins*taps))
        step = taps if up else ins*taps
        for z in range(0, outs, 16):
            rows = min(16, outs-z)
            for i in range(0, ins, 16):
                for t in range(taps):
                    tile = 256*((z//16*(inputs//16)+i//16)*taps+t)
                    for k in range(min(16, ins-i)):
                        to = ((i+k)*outs+z if up else z*ins+i+k)*taps+t
                        out[to:to+(rows-1)*step+1:step] = values[tile+k:tile+k+16*(rows-1)+1:16]
        return out


def side(taps):
    return (3, 3) if taps == 9 else (2, 2) if taps == 4 else (1, 1)


def layer(net, w, x, at, outputs, inputs, taps, stride=1, small=False, up=False, used=None, bias_at=None):
    """A layer with weights. A 3x3 sees zeros at the edge."""
    outs, ins = used or (outputs, inputs)
    values = w.tiles(at, outputs, inputs, taps, small, up, (outs, ins))
    bias = w.bias(at+outputs*inputs*taps*(1 if small else 2) if bias_at is None else bias_at, outs)
    if up:
        return net.double(x, values, (ins, outs, 2, 2), bias)
    edge = int(taps == 9)
    return net.conv(x, values, (outs, ins, *side(taps)), bias, stride, edge, edge)


def level(net, w, x, first, last):
    """A level of the first network: the layers first to last out of layout.LAYERS"""
    for l in LAYERS:
        if not first <= l.step <= last:
            continue
        lift = l.step in LIFTS
        # Fields in which all channels lie together have 24 of them and eight zeros.
        used = FOUND if lift else l.outputs if l.out.plane else 24, net.shape[x][1]
        y = layer(net, w, x, l.model, l.outputs, l.inputs, l.taps, 2 if l.taps == 4 and not l.up else 1, up=l.up, used=used)
        # First what goes around the layer, then its result: the other way round macOS 27.2 compiles flow3 wrongly at 3840x2160, every second tile is off (M5 Pro).
        # Only a test on the Mac itself finds such faults, at every output (neural.sh).
        x = y if lift else net.leaky(net.add(x, y) if l.parts else y, SLOPE)
    return x


def look(w, display):
    x, y = layout.first(display)
    net = coreml.Net(pictures=(1, 6, 32*y, 32*x))
    found = []
    for i, at in enumerate((0, 45568)):                                 # four layers for each picture, the same ones with weights of their own
        a = net.channels('pictures', 3*i, 3*i+3)
        # The program reads 16 channels from the second one on (i = 1); needed are the three of the picture.
        first = array('H')
        tiles = w.tiles(at, 32, 16, 4)
        for o in range(32):
            first += tiles[(o*16+i)*4:(o*16+i+3)*4]
        a = net.leaky(net.conv(a, first, (32, 3, 2, 2), w.bias(at+4096, 32), 2), SLOPE)
        for from_ in (4224, 22784):
            a = net.leaky(layer(net, w, a, at+from_, 32, 32, 9), SLOPE)
        found.append(layer(net, w, a, at+41344, 16, 32, 4, up=True, used=(6, 32)))
    features = net.join(*found)
    # 18: the mean of the four points in the middle of four by four
    mean = coreml.halves([0.25 if t in (5, 6, 9, 10) else 0.0 for t in range(16)]*18)
    small = net.conv(net.join('pictures', features), mean, (18, 1, 4, 4), stride=4, groups=18)
    net.output(features, 'features')
    net.output(level(net, w, small, 20, 52), 'found')
    return net


def flow(first, last, each):
    def make(w, display):
        x, y = layout.first(display)
        net = coreml.Net(warped=(1, 32, each*y, each*x))
        net.output(level(net, w, 'warped', first, last), 'found')
        return net
    return make


def blend(w, display):
    u, v = layout.second(display)
    net = coreml.Net(warped=(1, 24, 4*v, 4*u))

    def around(x, k, at, places=None):
        """3x3 over the first k channels, then all of them to twice as many and back, plus what went in. places: where weights and biases of the three layers
        lie, if not one after the other"""
        c = net.shape[x][1]
        two = at+9*k*k+128
        three = two+2*c*c+8*c
        (a, a_bias), (b, b_bias), (d, d_bias) = places or ((at, at+9*k*k), (two, two+2*c*c), (three, three+2*c*c))
        first = layer(net, w, net.channels(x, 0, k), a, k, k, 9, small=True, bias_at=a_bias)
        y = net.relu(layer(net, w, net.join(first, net.channels(x, k, c)), b, 2*c, c, 1, small=True, bias_at=b_bias))
        return net.add(layer(net, w, y, d, c, 2*c, 1, small=True, bias_at=d_bias), x)
    x = net.relu(layer(net, w, 'warped', 10354560, 32, 32, 9, used=(32, 24)))                        # 154
    x = layer(net, w, x, 10373120, 48, 32, 4, 2)                                                     # 156
    for at in (10385664, 10397952, 10410240, 10422528):                                              # 158 to 164
        x = around(x, 16, at)
    kept = x
    x = layer(net, w, x, 10434816, 64, 48, 4, 2, small=True, bias_at=10447104)                       # 166
    for at in (10447360, 10473856, 10500352, 10526848):                                              # 168 to 174
        x = around(x, 32, at)
    x = around(x, 32, 0, ((10553344, 10562560), (10562688, 10570880), (10571392, 10579584)))         # 176
    # This one does not lie in tiles: for each place and output 64 inputs one after the other.
    values, wide_ = array('H', bytes(2*4*48*64)), wide(w.model[10579840:10579840+4*48*64])
    for t in range(4):
        for o in range(48):
            values[o*4+t::48*4] = wide_[(t*48+o)*64:(t*48+o+1)*64]
    x = net.add(net.double(x, values, (64, 48, 2, 2), w.bias(10592128, 48)), kept)
    for at in (10592384, 10604672, 10616960, 10629248):                                              # 178 to 184
        x = around(x, 16, at)
    x = layer(net, w, x, 10641536, 32, 48, 4, small=True, up=True, bias_at=10647680)                 # 186
    net.output(net.softmax(layer(net, w, x, 10647808, 16, 32, 9, used=(5, 32))), 'shares')           # 188
    return net


MAKE = {'look': look, 'flow2': flow(57, 81, 16), 'flow3': flow(86, 110, 32), 'flow4': flow(115, 147, 32), 'blend': blend}


def write(model, to, display):
    """The five packages of one output"""
    w = Weights(model)
    for name in PARTS:
        MAKE[name](w, display).write(Path(to)/(name+'.mlpackage'))


# ---- The folder of one output ----------------------------------------------------------------------------------------------------------------------------
def digest(data):
    return hashlib.sha256(data).hexdigest()


def made_by():
    """A checksum over everything that decides the content, except AMD's model: there is only one of those (amd.py)."""
    h = hashlib.sha256()
    for name in MADE_OF:
        data = (HERE/name).read_bytes()
        h.update(b'%s %d\n' % (name.encode(), len(data))+data)
    return h.hexdigest()


def display_of(size):
    display = tuple(int(n) for n in size.split('x')) if size.replace('x', '', 1).isdigit() and size.count('x') == 1 else ()
    if display not in layout.DISPLAYS:
        raise ValueError('no pictures of %s are made' % size)
    return display


def belongs_to(redstone):
    """The checksum of the plan.json that the acts belong to"""
    return json.loads((Path(redstone)/MARK).read_text())['files']['plan.json']


def make(redstone, size):
    """First beside it, then into its place in one move. What macOS compiled of the old packages and the result of their test go with the old ones."""
    display, redstone = display_of(size), Path(redstone)
    of = belongs_to(redstone)
    to = redstone/'neural'/size
    to.parent.mkdir(exist_ok=True)
    for left in to.parent.glob('.'+size+'.*'):                          # left from a time that did not come to its end
        shutil.rmtree(left, ignore_errors=True)
    temporary = Path(tempfile.mkdtemp(prefix='.'+size+'.', dir=str(to.parent)))
    try:
        write((redstone/'amd/model.bin').read_bytes(), temporary, display)
        (temporary/'neural.metal').write_text(neural_text.TEXT)
        (temporary/'plan.json').write_text(json.dumps(neural_text.written(display, of), separators=(',', ':'))+'\n')
        files = {str(p.relative_to(temporary)): digest(p.read_bytes()) for p in sorted(temporary.rglob('*')) if p.is_file()}
        (temporary/MARK).write_text(json.dumps({'v': 1, 'made_by': made_by(), 'of': of, 'files': files, 'tested': {}}, indent=1)+'\n')
        os.chmod(temporary, 0o755)
        if to.exists():
            shutil.rmtree(to)
        temporary.rename(to)
    except BaseException:
        shutil.rmtree(temporary, ignore_errors=True)
        raise


def check(redstone, size):
    try:
        display_of(size)
        folder = Path(redstone)/'neural'/size
        data = json.loads((folder/MARK).read_text())
        files = data['files']
        if data['v'] != 1 or not isinstance(files, dict) or not {'plan.json', 'neural.metal', *(n+'.mlpackage/Manifest.json' for n in PARTS)} <= set(files):
            return 4, 'it is of another kind'
        for name, sha in files.items():
            if '..' in Path(name).parts or Path(name).is_absolute() or not (folder/name).is_file():
                return 4, '%s is missing' % name
            if digest((folder/name).read_bytes()) != sha:
                return 4, '%s is not as it was written' % name
        return (0, '') if data['made_by'] == made_by() and data['of'] == belongs_to(redstone) else (3, 'made by another version or for another plan')
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as e:
        return 4, str(e) or type(e).__name__


def main(argv):
    start, code, why = time.monotonic(), 0, ''
    if argv == ['--made-by']:
        print(made_by())
        return 0
    if len(argv) == 3 and argv[0] == '--check':
        code, why = check(*argv[1:])
    elif len(argv) > 2 and argv[0] == '--make':
        try:
            for size in argv[2:]:
                make(argv[1], size)
        except (OSError, ValueError, KeyError, TypeError) as e:
            code, why = 1, str(e) or type(e).__name__
    else:
        print('usage: neural.py --make REDSTONE SIZE ... | --check REDSTONE SIZE | --made-by', file=sys.stderr)
        return 2
    print(json.dumps({'ok': not code, 'why': why, 'seconds': round(time.monotonic()-start, 2)}))
    return code


if __name__ == '__main__':
    sys.dont_write_bytecode = True
    sys.exit(main(sys.argv[1:]))
