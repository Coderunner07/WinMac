#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# WinMac's own ways through FSR 4 (tools/macos/fsr4: net.py, ways.py, inline_steps.py) go into a copy of the port as a whole or not at all, and chosen.sh
# passes on only a measurement that belongs to this Mac. With made-up files, without the port and without a GPU.
set -eu
fsr4="$(cd "$(dirname "$0")/../fsr4" && pwd)"
python3 -B - "$fsr4" <<'PY'
import hashlib, sys, tempfile
from pathlib import Path
from unittest import mock
sys.path.insert(0, sys.argv[1])
import inline_steps, net, net_text, ways, ways_text

with tempfile.TemporaryDirectory() as d:
    d, whole = Path(d), '\n'.join(old for old, _ in net.EDITS)
    file = d/net.RUNTIME
    assert net.apply(d) == [], 'no file, no way'
    for wrong in [whole.replace(old, 'something else', 1) for old, _ in net.EDITS] + [whole + '\n' + net.EDITS[0][0]]:
        file.write_text(wrong)
        assert net.apply(d) == [] and file.read_text() == wrong and not (d/'winmac_net.h').exists(), 'another version stays as it is'
    file.write_text(whole)
    assert net.apply(d) == net.NAMES and all(new in file.read_text() for _, new in net.EDITS)
    shader, host = net_text.METAL, net_text.HOST
    assert (d/'winmac_net.h').read_text().endswith(host) and shader in (d/'winmac_net.h').read_text() and ')msl"' not in shader
    assert all('winmac_way("%s")' % n in host for n in net.NAMES)

    # ways.py: each way by itself. in_direct needs both tiles, the others that are there already do not
    all_ways = ways.edits('')
    lines = '\n'.join(dict.fromkeys(old for changes in all_ways.values() for old, _ in changes))
    file.write_text(lines)
    assert ways.apply(d, ['netfp', 'in_direct']) == [*all_ways, 'netfp', 'in_direct']
    assert '#define WINMAC_FSR4_KNOWN "out_tile,in_tile,in_once,netfp,in_direct"' in (d/'winmac_ways.h').read_text()
    file.write_text(lines.replace(all_ways['in_tile'][0][0], 'something else'))
    assert ways.apply(d, ['netfp', 'in_direct']) == ['out_tile', 'in_once', 'netfp'] and 'winmac_way("in_tile")' not in file.read_text()
    file.write_text(lines.replace(all_ways['in_once'][-1][0], 'something else'))
    assert ways.apply(d) == ['out_tile', 'in_tile'] and 'winmacOnce' not in file.read_text(), 'a way that does not fit leaves nothing behind'

    # inline_steps.py: the changes of the port's own lines
    texts = {n: '\n'.join(old for f, old, _ in inline_steps.EDITS if f == n) for n in (inline_steps.RUNTIME, inline_steps.SESSION)}
    def lay(t):
        for n, x in t.items():
            (d/n).write_text(x)
    def read():
        return {n: (d/n).read_text() for n in texts}
    made = {'graph': ('one', 'two', 'three', bytes(range(256)) * 2)}
    with mock.patch.object(inline_steps, 'steps', lambda root: made):
        for name, old, _ in inline_steps.EDITS:
            for other in (texts[name].replace(old, 'something else', 1), texts[name] + '\n' + old):
                wrong = dict(texts, **{name: other})
                lay(wrong)
                assert inline_steps.apply(d, d) == [] and read() == wrong, 'another version stays as it is: ' + old[:40]
        lay(texts)
        assert inline_steps.apply(d, d) == ['in_direct', 'wide'] and all(new in read()[n] for n, _, new in inline_steps.EDITS)
        # ways.py looks for this name, so that a step before these keeps the checked color for them
        assert 'const bool inlineColor = ' in read()[inline_steps.RUNTIME]
        assert '{"graph", R"STEP(one)STEP", R"STEP(two)STEP", R"STEP(three)STEP", {0,1,2,' in (d/'inline_steps.h').read_text()
    # A text of the port with another checksum is not read any further
    lay(texts)
    assert inline_steps.steps(d) == {} and inline_steps.apply(d, d) == [] and read() == texts

    # The first step prepares the color where it loads it
    prepare = 'float exposure = 1;\n    float3 value = sqrt(r_input_color.read(pixel, 0u).xyz * exposure);\n'
    step = 'f(texture2d<float> r_prepared_color [[texture(8)]], x) { a = r_prepared_color.read(uint2(clamp(o + c, int2(0), m)), 0u).xyz; b = given.preExposure; }'
    assert inline_steps.inline(step, prepare) == ('f(x) { a = sqrt(r_input_color.read(uint2(clamp(o + c, int2(0), m)), 0u).xyz * '
                                          '(r_auto_exposure_texture.read(uint2(0u), 0u).x / given.preExposure)); b = given.preExposure; }')

    # The wide step from a made-up one: the numbers of the network come from the text itself, none stands in wide.py
    weights = [(7*i) % 255 - 127 for i in range(512)]
    table = 'constant spvUnsafeArray<float4, 128> table = spvUnsafeArray<float4, 128>({ %s });' % ', '.join('float4(%d, %d, %d, %d)' % tuple(weights[i:i+4]) for i in range(0, 512, 4))
    around = ' '.join('fsr412TapBase + %du' % (28*y+x) for y in range(3) for x in range(3))
    post = """#include <metal_stdlib>
%s
uint base() { return clamp(c, int2(0), int2(25)) * 28u; }
kernel void step(texture2d<float> r_prepared_color [[texture(8)]], uint3 l [[thread_position_in_threadgroup]])
{
    threadgroup packed_float3 fsr412PostTile[784];
        uint2 all = uint2(int2(int(given.width), int(given.height)) / int2(2));
        uint narrow = l.x;
        const int2 fsr412TileOrigin = floor(gl_WorkGroupID.xy * uint2(32u) * inv_scale * 32.0 + int2(28));
        for (; i < 784u; ) tile[i %% 28u][i / 28u] = r_prepared_color.read(uint2(clamp(o + c, int2(0), m)), 0u).xyz;
        if (any(cell >= all))
            break;
        uint word = (cell.y * 640u + cell.x * 16u) >> 2u;
        uint first = Cells.held[word + 0u];
        float factor = exposure.read(uint2(uint2(0u)), 0u).x / given.preExposure;
        bool soft = given.sharp == 0u;
            uint2 pixel = (cell * uint2(2u)) + uint2(corner[i]);
            start = int4(-1, -2, -3, -4);
            memories[i] = float4(1.0) / (float4(1.0) + exp(-start));
            other = int4(5, 6, 7, 8);
            float4 weight = float4(added) * k;
            sum = %s;
            colors[i] = color;
            pictures[i] = fast::clamp(done, float3(0.0), float3(9.0));
        a_memory.write(half4(memories[0]), uint2((at + uint2(corner[0]))));
        a_color.write(colors[0].xyzx, uint2((at + uint2(corner[0]))));
        a_picture.write(pictures[0].xyzx, uint2((at + uint2(corner[0]))));
""" % (table, around)
    text, bytes_ = inline_steps.wide(post, prepare)
    assert len(bytes_) == 512 and bytes_[32*3+5] == weights[16*5+3] & 255, 'the table of the weights is turned'
    for part in ('int4(-1, -2, -3, -4)', 'int4(5, 6, 7, 8)', 'fsr412PostTile[833]', '* 49u', 'int2(46, 14))', 'uint2(64u, 16u)', 'fsr412TapBase + 49u', 'fsr412TapBase + 100u', 'kernel void wide_post_layout(',
                 'const float factor = exposure.read(uint2(0u), 0u).x / given.preExposure;', 'const bool soft = given.sharp == 0u;', 'if (row >= all.y)', 'const int4 added = (',
                 'Cells.held + ((row * 640u + column * 16u) >> 2u)', 'a_memory.write(half4(memory), pixel);', 'a_color.write(color.xyzx, pixel);',
                 'a_picture.write(fast::clamp(done, float3(0.0), float3(9.0)).xyzx, pixel);'):
        assert text.count(part) >= 1, part
    assert not any(x in text for x in ('narrow', '28u', '784', 'colors[', 'pictures[', 'memories[', 'r_prepared_color', 'FACTORS', 'LIMIT', 'PIXEL', 'SUMS', 'WRITES', 'PRODUCT', 'KERNEL', 'MEMORY', 'REST', 'EXPOSURE', 'CELLS', 'WEIGHTS'))
    for old in ('fsr412PostTile[784]', 'other = int4(5, 6, 7, 8);', 'fsr412TapBase + 58u', 'colors[i] = color;', 'a_picture.write(pictures[0]', 'bool soft'):
        try:
            inline_steps.wide(post.replace(old, 'other'), prepare)
        except ValueError:
            continue
        raise AssertionError('another step is not taken: '+old)

    # steps(): only with the checksums it knows
    here = d/'build'/'graph'
    here.mkdir(parents=True)
    files = {'pre_tile.metal': step, 'post_tile.metal': post, 'prepare_color.metal': prepare}
    for n, x in files.items():
        (here/n).write_text(x)
    sums = {n: hashlib.sha256(x.encode()).hexdigest() for n, x in files.items()}
    with mock.patch.object(inline_steps, 'GRAPHS', {'graph': sums, 'another': sums}):
        found = inline_steps.steps(d)
        assert list(found) == ['graph'] and found['graph'] == (inline_steps.inline(step, prepare), inline_steps.inline(post, prepare), text, bytes_)
    with mock.patch.object(inline_steps, 'GRAPHS', {'graph': dict(sums, **{'post_tile.metal': '0'})}):
        assert inline_steps.steps(d) == {}
PY

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/port/src/fsr41x"
echo runtime > "$tmp/port/src/fsr41x/fsr411_runtime.h"
sum=$(/usr/bin/shasum -a 256 "$tmp/port/src/fsr41x/fsr411_runtime.h" | cut -d ' ' -f 1)
chip=$(/usr/sbin/sysctl -n machdep.cpu.brand_string)
result() { # chip, runtime, use, use above 1080
    printf '{"v": 1, "chip": "%s", "runtime": "%s", "use": "%s", "use_above_1080": "%s", "metalfx": {"fsr4_ms": 2.5, "metalfx_ms": 0.5}}' "$@" > "$tmp/ways.json"
}
is() { # size, what comes out
    got=$(sh "$fsr4/chosen.sh" "$tmp/ways.json" "$tmp/port" "$1" 2> "$tmp/said")
    [ "$got" = "$2" ] || { echo "chosen.sh gave \"$got\" for $1 instead of \"$2\"" >&2; exit 1; }
}
is 1920x1080 ''
result "$chip" "$sum" in_once,net7 out_tile
is 1920x1080 in_once,net7; grep -q 'FSR 4 on this chip: 2.50 ms of GPU time a picture, MetalFX temporal 0.50 ms' "$tmp/said"
is 1728x1080 in_once,net7
is 2304x1440 out_tile
is 1680x1200 out_tile
is '' in_once,net7
result "$chip" "$sum" in_once ''; is 3840x2160 ''; is 1280x720 in_once
result 'Apple M0' "$sum" in_once in_once; is 1920x1080 ''; [ ! -s "$tmp/said" ]
result "$chip" other in_once in_once; is 1920x1080 ''
result "$chip" "$sum" 'x; rm' in_once; is 1920x1080 ''

# repro-native.sh hands it to the game with FSR 4 Lite, and leaves a list of the player's own alone. The rest of the start is a stand-in.
repo="$tmp/repo"
mkdir -p "$repo/tools/macos/fsr4" "$repo/target/metal-fsr4/x86_64-windows" "$repo/target/metal-fsr4/x86_64-unix" "$tmp/home"
cp "$fsr4/../repro-native.sh" "$repo/tools/macos/"
cp "$fsr4/chosen.sh" "$repo/tools/macos/fsr4/"
echo 'echo "ways=${WINMAC_FSR4_WAYS-unset}"' > "$repo/tools/macos/play-main-mac.sh"
echo x > "$repo/target/metal-fsr4/x86_64-windows/winmac_metal.dll"
echo x > "$repo/target/metal-fsr4/x86_64-unix/winmac_metal.so"
echo "$tmp/port" > "$repo/target/metal-fsr4/fsr4-root"
result "$chip" "$sum" in_once,net7 out_tile
cp "$tmp/ways.json" "$repo/target/metal-fsr4/fsr4-ways.json"
starts() { # what the game gets, then the environment
    want=$1; shift
    got=$(env -i PATH="$PATH" HOME="$tmp/home" WINMAC_FSR4=1 "$@" bash "$repo/tools/macos/repro-native.sh" game.exe 2>/dev/null | tail -n 1)
    [ "$got" = "ways=$want" ] || { echo "repro-native.sh with $* gave $got instead of $want" >&2; exit 1; }
}
starts in_once,net7
starts in_once,net7 WINMAC_FSR4_MODE=lite WINMAC_OUTPUT=1920x1080
starts out_tile WINMAC_OUTPUT=2304x1440
starts out_tile WINMAC_CONSOLE=series-x
starts unset WINMAC_FSR4_MODE=full
starts unset WINMAC_FSR4=0
starts netfp WINMAC_FSR4_WAYS=netfp
starts '' WINMAC_FSR4_WAYS=
echo broken > "$tmp/ways.json"; is 1920x1080 ''
echo 'fsr4-ways: ok'
