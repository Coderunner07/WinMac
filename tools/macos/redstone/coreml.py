#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""coreml.py: writes a small network as a Core ML package (.mlpackage), with the standard library only. CoreML.framework itself compiles it on the same
Mac (MLModel.compileModel); that takes neither Xcode nor coremltools.

A package is three files: Manifest.json, the model as a protobuf (here an ML Program of version 7, macOS 13) and weight.bin with the weights. Apple
describes all three openly in its coremltools (mlmodel/format/*.proto, MILBlob/Blob/StorageFormat.hpp). Here is only what the networks in neural.py need:
FP16, fixed sizes, few kinds of layers. All fields lie as (1, channels, rows, columns)."""
from array import array
import json
from pathlib import Path
import struct
import uuid

VERSION, OPSET = 7, 'CoreML6'
BOOL, STRING, HALF, INT = 1, 2, 10, 23                                  # MIL.proto, DataType
ARRAY_HALF = 65552                                                      # FeatureTypes.proto, ArrayDataType.FLOAT16
BLOB_HALF = 1                                                           # BlobDataType.Float16


# ---- Protobuf: number of the field and its kind, then the value -------------------------------------------------------------------------------------------
def varint(n):
    n &= (1 << 64)-1
    out = bytearray()
    while n > 127:
        out.append(n & 127 | 128)
        n >>= 7
    out.append(n)
    return bytes(out)


def number(field, n):
    return varint(field << 3)+varint(n)


def part(field, *data):
    """A text or a message in a field"""
    data = b''.join(d.encode() if isinstance(d, str) else d for d in data)
    return varint(field << 3 | 2)+varint(len(data))+data


def entry(field, name, value):
    """An entry of a map<string, ...>"""
    return part(field, part(1, name), part(2, value))


# ---- MIL ---------------------------------------------------------------------------------------------------------------------------------------------------
def kind(data, shape=()):
    """ValueType: a field of numbers"""
    return part(1, number(1, data), number(2, len(shape)), *[part(3, part(1, number(1, n))) for n in shape])


def value(data, shape, field, packed):
    """Value with the numbers in it. field: which list in TensorValue"""
    return part(2, kind(data, shape))+part(3, part(1, part(field, part(1, packed))))


def constant(v):
    """Value for a text, a yes or no, an integer, a fraction (FP16) or a list of integers"""
    if isinstance(v, str):
        return value(STRING, (), 4, v)
    if isinstance(v, bool):
        return value(BOOL, (), 3, varint(v))
    if isinstance(v, int):
        return value(INT, (), 2, varint(v))
    if isinstance(v, float):
        return value(HALF, (), 7, struct.pack('<e', v))
    return value(BOOL if isinstance(v[0], bool) else INT, (len(v),), 3 if isinstance(v[0], bool) else 2, b''.join(map(varint, v)))


class Net:
    """A network. Every layer gives the name of its result; shape tells its size."""

    def __init__(self, **inputs):
        self.shape = {n: tuple(s) for n, s in inputs.items()}
        self.inputs, self.outputs, self.steps, self.count = list(inputs), [], [], 0
        self.weights, self.blobs = bytearray(64), 0                     # the front tells how many pieces follow

    # ---- Building blocks
    def name(self, what):
        self.count += 1
        return '%s_%d' % (what, self.count)

    def step(self, op, shapes, arguments, attributes=b'', names=None):
        names = names or [self.name(op) for _ in shapes]
        self.shape.update(zip(names, shapes))
        binds = b''.join(entry(2, key, b''.join(part(1, part(1, n)) for n in ([v] if isinstance(v, str) else v))) for key, v in arguments.items())
        self.steps.append(part(3, part(1, op), binds, *[part(3, part(1, n), part(2, kind(HALF, s))) for n, s in zip(names, shapes)], entry(5, 'name', constant(names[0])), attributes))
        return names

    def const(self, v):
        """A number, a list or a text as a step of its own"""
        name, listed = self.name('c'), isinstance(v, (list, tuple))
        data = STRING if isinstance(v, str) else BOOL if isinstance(v[0] if listed else v, bool) else HALF if isinstance(v, float) else INT
        self.steps.append(part(3, part(1, 'const'), part(3, part(1, name), part(2, kind(data, (len(v),) if listed else ()))), entry(5, 'name', constant(name)), entry(5, 'val', constant(v))))
        return name

    def blob(self, halves, shape):
        """Weights in weight.bin: 64 bytes of description, behind them the numbers, both at multiples of 64 bytes"""
        data = halves.tobytes()
        want = 2
        for n in shape:
            want *= n
        if len(data) != want:
            raise ValueError('%d bytes of weights instead of %d' % (len(data), want))
        self.weights += bytes(-len(self.weights) % 64)
        at = len(self.weights)
        self.weights += struct.pack('<IIQQQ32x', 0xDEADBEEF, BLOB_HALF, len(data), at+64, 0)+data
        self.blobs += 1
        name = self.name('w')
        where = part(2, kind(HALF, shape))+part(5, part(1, '@model_path/weights/weight.bin'), number(2, at))
        self.steps.append(part(3, part(1, 'const'), part(3, part(1, name), part(2, kind(HALF, shape))), entry(5, 'name', constant(name)), entry(5, 'val', where)))
        return name

    # ---- Layers
    def conv(self, x, weights, shape, bias=None, stride=1, before=0, after=0, groups=1):
        """weights: (outputs, inputs per group, rows, columns). before, after: zeros before and behind rows and columns"""
        _, _, h, w = self.shape[x]
        size = [(n+before+after-k)//stride+1 for n, k in zip((h, w), shape[2:])]
        a = {'x': x, 'weight': self.blob(weights, shape), 'strides': self.const([stride]*2), 'pad_type': self.const('custom'), 'pad': self.const([before, after]*2),
             'dilations': self.const([1, 1]), 'groups': self.const(groups)}
        if bias is not None:
            a['bias'] = self.blob(bias, (shape[0],))
        return self.step('conv', [(1, shape[0], *size)], a)[0]

    def double(self, x, weights, shape, bias):
        """2x2 back to twice the size. weights: (inputs, outputs, 2, 2)"""
        _, _, h, w = self.shape[x]
        return self.step('conv_transpose', [(1, shape[1], 2*h, 2*w)], {
            'x': x, 'weight': self.blob(weights, shape), 'bias': self.blob(bias, (shape[1],)), 'strides': self.const([2, 2]), 'pad_type': self.const('valid'),
            'pad': self.const([0]*4), 'dilations': self.const([1, 1]), 'groups': self.const(1)})[0]

    def leaky(self, x, slope):
        return self.step('leaky_relu', [self.shape[x]], {'x': x, 'alpha': self.const(slope)})[0]

    def relu(self, x):
        return self.step('relu', [self.shape[x]], {'x': x})[0]

    def add(self, x, y):
        return self.step('add', [self.shape[x]], {'x': x, 'y': y})[0]

    def softmax(self, x):
        """Over the channels"""
        return self.step('softmax', [self.shape[x]], {'x': x, 'axis': self.const(1)})[0]

    def join(self, *xs):
        """Channels one after the other"""
        shape = self.shape[xs[0]]
        return self.step('concat', [(1, sum(self.shape[x][1] for x in xs), *shape[2:])], {'values': list(xs), 'axis': self.const(1), 'interleave': self.const(False)})[0]

    def channels(self, x, first, end):
        """A part of the channels"""
        _, c, h, w = self.shape[x]
        return self.step('slice_by_index', [(1, end-first, h, w)], {'x': x, 'begin': self.const([0, first, 0, 0]), 'end': self.const([1, end, h, w]),
                                                                    'end_mask': self.const([True, False, True, True])})[0]

    def output(self, x, name):
        """What comes out, under this name"""
        self.outputs += self.step('identity', [self.shape[x]], {'x': x}, names=[name])

    # ---- Writing
    def model(self):
        def told(name):                                                 # FeatureDescription
            return part(1, name)+part(3, part(5, part(1, b''.join(map(varint, self.shape[name]))), number(2, ARRAY_HALF)))
        block = b''.join(part(2, n) for n in self.outputs)+b''.join(self.steps)
        function = b''.join(part(1, part(1, n), part(2, kind(HALF, self.shape[n]))) for n in self.inputs)+part(2, OPSET)+entry(3, OPSET, block)
        about = b''.join(part(1, told(n)) for n in self.inputs)+b''.join(part(10, told(n)) for n in self.outputs)
        return number(1, VERSION)+part(2, about)+part(502, number(1, 1), entry(2, 'main', function))

    def write(self, folder):
        """The package. The same content gives the same bytes."""
        folder = Path(folder)
        data = folder/'Data/com.apple.CoreML'
        (data/'weights').mkdir(parents=True)
        struct.pack_into('<II', self.weights, 0, self.blobs, 2)
        (data/'model.mlmodel').write_bytes(self.model())
        (data/'weights/weight.bin').write_bytes(self.weights)
        ids = [str(uuid.uuid5(uuid.NAMESPACE_URL, 'com.apple.CoreML/'+n)).upper() for n in ('model.mlmodel', 'weights')]
        items = [{'author': 'com.apple.CoreML', 'description': 'CoreML Model '+what, 'name': n, 'path': 'com.apple.CoreML/'+n}
                 for what, n in (('Specification', 'model.mlmodel'), ('Weights', 'weights'))]
        (folder/'Manifest.json').write_text(json.dumps({'fileFormatVersion': '1.0.0', 'itemInfoEntries': dict(zip(ids, items)), 'rootModelIdentifier': ids[0]}, indent=1)+'\n')


def halves(values):
    """Fractions as FP16"""
    return array('H', struct.pack('<%de' % len(values), *values))
