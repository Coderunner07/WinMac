#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""weights.py: puts the weights of the model into the order in which our kernels read them. No value changes; what is FP8 (E4M3) in the model becomes
FP16, which hits each of those values exactly. The model lies in tiles of 16x16 (output, input). All of it goes through slices of arrays, or it would take
Python minutes."""
from array import array
import sys

from layout import BLOCKS, LAYERS, LIFTS, tile

SMALL = 10385664                                    # from here on the weights are FP8
# The twelve layers with FP8, for each the start in the model and channels / 16
SMALLS = [(b, 3) for b in (10385664, 10397952, 10410240, 10422528)]+[(b, 4) for b in (10447360, 10473856, 10500352, 10526848)]+[
    (b, 3) for b in (10592384, 10604672, 10616960, 10629248)]
# In which order the 32 lanes of a SIMD group hold the 8x8 matrices: row and column in the tile for the values 8*lane+j
LANES = [((l & 1)*2+(l >> 1 & 4)+(j & 1)+(j & 2)*4)*16+(l >> 1 & 3)+(l >> 2 & 4)+(j & 4)*2 for l in range(32) for j in range(8)]
COLUMNS = [(i % 16)*16+i//16 for i in range(256)]   # turned: first the input, then the output


def halves():
    """The two bytes of the FP16 value for every FP8 value, as tables for bytes.translate"""
    out = []
    for b in range(256):
        e, m = b >> 3 & 15, b & 7
        if b & 127 == 127:
            h = 0x7E00                              # not a number
        elif e:
            h = (e+8) << 10 | m << 7
        else:                                       # m / 512
            k = m.bit_length()
            h = (k+5) << 10 | (m << (11-k) & 0x3FF) if m else 0
        out.append(h | (0x8000 if 128 <= b < 255 else 0))
    return bytes(h & 255 for h in out), bytes(h >> 8 for h in out)


LOW, HIGH = halves()


def wide(data):
    """FP8 -> FP16"""
    out = bytearray(2*len(data))
    out[0::2], out[1::2] = data.translate(LOW), data.translate(HIGH)
    return array('H', bytes(out))


def tiles(values, order):
    """The same new order in every tile"""
    out = array('H', bytes(2*len(values)))
    for to, at in enumerate(order):
        out[to::256] = values[at::256]
    return out


class Bank:
    def __init__(self, model, size):
        self.model, self.half, self.out = model, array('H', model), array('H', bytes(size))

    def bytes(self):
        return self.out.tobytes()

    def copy(self, to, at, size):
        self.out[to//2:(to+size)//2] = self.half[at//2:(at+size)//2]

    def column(self, to, tile, k, n=16, row=0):
        """n outputs of input k of a tile (place in values) one after the other"""
        self.out[to:to+n] = self.half[tile+row*16+k:tile+(row+n)*16:16]


def pyramid(model):
    """2 to 16: twice four layers with 32 outputs"""
    b = Bank(model, 2*45568)
    for base in (0, 45568):
        for offset, inputs, up in ((0, 64, False), (4224, 288, False), (22784, 288, False), (41344, 32, True)):
            at = (base+offset)//2
            for k in range(inputs):
                for n in range(4 if up else 2):
                    tile = k//16*4+n if up else n*(inputs//16)+k//16
                    b.column(at+k*32+n*(8 if up else 16), at+tile*256, k % 16, 8 if up else 16)
            for i in range(4 if up else 1):
                b.copy(2*at+inputs*64+i*32, 2*at+(4096 if up else inputs*64), 32 if up else 128)
    return b.bytes()


def edge(model):
    """154 and 188"""
    first, last = 10354560, 10647808
    base = 9*24*32*2+32*4
    b = Bank(model, base+6*64*16*2+16*4)
    for p in range(9):
        for c in range(24):
            for o in range(2):
                b.column((p*24+c)*32+o*16, first//2+(o*18+c//16*9+p)*256, c % 16)
    b.copy(9*24*32*2, first+36*512, 32*4)
    # Two points side by side in one go: the windows [0,1,2] and [1,2,3] overlap, outside of them is 0.
    for plane in range(2):
        for y in range(3):
            for k in range(64):
                for n in range(2):
                    x = k//16-n
                    if 0 <= x < 3:
                        b.column(base//2+((plane*3+y)*64+k)*16+n*8, last//2+(plane*9+3*y+x)*256, k % 16, 8)
    for i in range(2):
        b.copy(base+6*64*16*2+i*32, last+18*512, 32)
    return b.bytes()


def edge_simd(model):
    first, last = 10354560, 10647808
    base = 9*24*32*2+32*4
    b = Bank(model, base+9*32*8*2+8*4)
    to = 0

    def pairs(at, p, lane, i, k):
        nonlocal to
        t = at//2+(i//2*18+k//2*9+p)*256+((lane & 1)*2+(lane >> 1 & 4)+i % 2*8)*16+(lane >> 1 & 3)+(lane >> 2 & 4)+k % 2*8
        b.out[to], b.out[to+1] = b.half[t], b.half[t+16]
        to += 2
    for p in range(9):
        for k in range(3):
            for lane in range(32):
                for i in range(4):
                    pairs(first, p, lane, i, k)
    b.copy(9*24*32*2, first+36*512, 32*4)
    to += 64
    for p in range(9):
        for k in (0, 2):
            for lane in range(32):
                for j in range(2):
                    pairs(last, p, lane, 0, k+j)
    b.copy(base+9*32*8*2, last+18*512, 32)
    return b.bytes()


def blocks(model):
    first = BLOCKS[0].model
    b = Bank(model, 10350336-first)
    for l in BLOCKS:
        rows, deep = l.inputs*l.taps, tile(l)[1]
        at, to = l.model//2, (l.model-first)//2
        for z in range(0, l.outputs, deep):
            for c in range(0, l.inputs, 16):
                for t in range(l.taps):
                    k = c*l.taps+t*16 if l.parts else t*l.inputs+c
                    for n in range(0, deep, 16):
                        start = at+(((z+n)//16*(l.inputs//16)+c//16)*l.taps+t)*256
                        for j in range(16):
                            b.column(to+z*rows+(k+j)*deep+n, start, j)
        b.copy((l.model-first)+2*rows*l.outputs, l.model+2*rows*l.outputs, 4*l.outputs)
    return b.bytes()


def lifts(model):
    size = sum(128*l.inputs+64 for l in LAYERS if l.step in LIFTS)
    b = Bank(model, size)
    to = 0
    for l in LAYERS:
        if l.step not in LIFTS:
            continue
        for phase in range(4):
            for c in range(l.inputs):
                b.column(to//2+(phase//2*l.inputs+c)*32+phase % 2*16, l.model//2+(c//16*4+phase)*256, c % 16)
        b.copy(to+128*l.inputs, l.model+128*l.inputs, 64)
        to += 128*l.inputs+64
    return b.bytes()


def small(model, order):
    """The tiles of the twelve layers with FP8. Between them lie biases in FP32; their place stays 0."""
    out = array('H', bytes(2*(len(model)-SMALL)))
    for at, c in SMALLS:
        k = c-2
        second = at+9*k*k*256+128
        third = second+2*c*c*256+2*c*64
        for start, n in ((at, 9*k*k), (second, 2*c*c), (third, 2*c*c)):
            # (place - SMALL) / 256 tiles, rounded down: the kernels calculate it the same way
            to = (start-SMALL)//256*256
            out[to:to+n*256] = tiles(wide(model[start:start+n*256]), order)
    return out.tobytes()


def residual(model):
    """158 to 184 on the M5: the end of the model with the biases, behind it the tiles"""
    return bytes(model[SMALL:])+small(model, COLUMNS)


def decoder(model, order):
    """156, 166, 176, 186"""
    out = [tiles(array('H', model[10373120:10373120+24*512]), order)]

    def run(at, n):
        out.append(tiles(wide(model[at:at+n*256]), order))
    run(10434816, 48)
    run(10553344, 36)
    run(10562688, 32)
    run(10571392, 32)
    # Here four tiles lie side by side, 64 bytes in a row.
    side = bytearray(48*256)
    for i in range(48):
        at = 10579840+1024*(i//4)+16*(i % 4)
        for r in range(16):
            side[i*256+r*16:i*256+r*16+16] = model[at+64*r:at+64*r+16]
    out.append(tiles(wide(bytes(side)), order))
    run(10641536, 24)
    bias = b''.join(bytes(model[at:at+n*64]) for n, at in ((3, 10385408), (4, 10447104), (2, 10562560), (8, 10570880), (4, 10579584), (3, 10592128), (2, 10647680)))
    return b''.join(t.tobytes() for t in out)+bias


def whole(model):
    """The strict way keeps the structure of the model; only the order in the tiles is that of the lanes."""
    values = array('H', model)
    for at, n in [(base+start, tiles_*512) for base in (0, 45568) for start, tiles_ in ((0, 8), (4224, 36), (22784, 36), (41344, 8))]+[
            (l.model, 2*l.inputs*l.outputs*l.taps) for l in LAYERS]:
        values[at//2:(at+n)//2] = tiles(values[at//2:(at+n)//2], LANES)
    return values.tobytes()+small(model, LANES)


def join(banks):
    """All banks one after the other, each at a multiple of 256 bytes: (content, {name: place})"""
    data, where = bytearray(), {}
    for name, bank in banks:
        data += bytes(-len(data) % 256)
        where[name] = len(data)
        data += bank
    return bytes(data), where


def m5(model):
    return join([('pyramid', pyramid(model)), ('edge', edge(model)), ('blocks', blocks(model)), ('lift', lifts(model)), ('residual', residual(model)),
                 ('decoder', decoder(model, COLUMNS))])


def simd(model):
    return join([('model', whole(model)), ('decoder', decoder(model, LANES)), ('edge', edge_simd(model))])


assert sys.byteorder == 'little'
