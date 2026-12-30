# SPDX-License-Identifier: GPL-3.0-or-later
"""inline_steps.py: the first and the last step of FSR 4 without the prepared picture between them, for the port's v4.7 release.

The port makes a picture of 16 bytes a pixel with the color as the network wants it, and both ends of the network read it. The texts of these steps lie in the
port's build folder, made there by its own tools. From them this file makes, while build.sh runs:
  pre_tile_inline   the first step prepares the color itself where it loads its tile
  post_tile_inline  the last step does the same (with the first: the way in_direct, Apple families 7 to 9)
  post_wide         the last step in 64 x 16 pixels at once on the M5's matrix unit instead of 16 x 16 (Apple family 10)
All of them compute the same picture. The texts go into the adapter that is being built and nowhere else; the port's folder stays as it is. A text with another
checksum is not touched, and where one is missing the port's own steps run."""
import hashlib
import re
from pathlib import Path

RUNTIME, SESSION = 'fsr411_runtime.h', 'fsr412_session.inc'
INSIDE = '    bool ensure_helpers(std::string &error) {'
# The graphs of FSR 4 Lite as a game uses them: reversed depth, motion at render size without jitter, automatic exposure. SHA-256 of the texts that are read
PREPARE = '45662364e14c487e0c8897e4c580719c3d500715434d95d41006b5193e4ed1cf'
GRAPHS = {
    'fsr412_1080_di1_lm1_jm0_cs0_ae1_o1_up0_pc1_v5': {
        'pre_tile.metal': 'eeea77c4a40678f72757e3d537de8a9c1bde82069491fd39ee82c8327a7ec670',
        'post_tile.metal': '3dadc422fd0cd222b8a0aa88979bb3c9e466807b59625833fbd05ad2d3d6b771', 'prepare_color.metal': PREPARE},
    'fsr412_2160_di1_lm1_jm0_cs0_ae1_o1_up0_pc1_v5': {
        'pre_tile.metal': '725f33f1874d3d59de70c2c9078d749b66670f516cd53a26b014f6cd0b1da347',
        'post_tile.metal': '5913e909df9a31d605529d22f759f967c9ee90a08bcd64cc18fe515661f29ca4', 'prepare_color.metal': PREPARE}}
EXPOSURE = 'r_auto_exposure_texture.read(uint2(0u), 0u).x'
PICTURE = 8                                                         # the number of the prepared picture among the textures of a step


def once(text, old, new):
    if text.count(old) != 1:
        raise ValueError('not there exactly once: '+old[:60])
    return text.replace(old, new)


def only(pattern, text):
    """What `pattern` finds in the lines of `text`, which must hold it exactly once"""
    found = re.findall(pattern, text, re.M)
    if len(found) != 1:
        raise ValueError('not there exactly once: '+pattern[:60])
    return found[0]


def inline(text, prepare, step=None):
    """The step prepares the color where it loads it, with the formula of the step that would have made the prepared picture. `text` may be a part of `step`"""
    text = once(text, 'texture2d<float> r_prepared_color [[texture(%d)]], ' % PICTURE, '')
    load = re.findall(r'r_prepared_color\.read\((uint2\(clamp\(.*?\)\)), 0u\)\.xyz', text)
    formula, = re.findall(r'float3 value = (.+);', prepare)
    numbers = set(re.findall(r'(\w+)\.preExposure', step or text))    # the name of the numbers that every step gets
    if len(load) != 1 or len(numbers) != 1:
        raise ValueError('the prepared color is read in another way')
    formula = formula.replace('pixel', load[0]).replace('exposure', '(%s / %s.preExposure)' % (EXPOSURE, *numbers))
    return once(text, 'r_prepared_color.read(%s, 0u).xyz' % load[0], formula)


# The matrix unit of the M5 takes 16 cells of a row (16 values each) and the 32 rows of weights at once
PRODUCT = '''
        using namespace mpp::tensor_ops;
        auto cells = tensor<device int8_t, extents<int, 16, 16>, tensor_inline>((device int8_t *)(CELLS), extents<int, 16, 16>());
        auto weights = tensor<device int8_t, extents<int, 32, 16>, tensor_inline>((device int8_t *)(WEIGHTS), extents<int, 32, 16>());
        constexpr auto shape = matmul2d_descriptor(16, 32, 16, false, false, false, matmul2d_descriptor::mode::multiply);
        matmul2d<shape, execution_simdgroup> product;
        auto sums = product.template get_destination_cooperative_tensor<decltype(cells), decltype(weights), int>();
        product.run(cells, weights, sums);
'''
# Our own frame around the pixels. The words in capitals are filled in from the text of the port on the player's Mac, no line of it stands here
BODY = '''
FACTORS
        // Each of the eight SIMD groups takes a row of 32 cells, in two halves. A cell is 2 x 2 pixels, a pixel gets eight values
        const uint row = gl_WorkGroupID.y * 8u + sg;
        if (row >= LIMIT.y)
            break;
        #pragma clang loop unroll(disable)
        for (uint part = 0u; part < 2u; part++)
        {
        const uint column = gl_WorkGroupID.x * 32u + 16u * part;
PRODUCT
        // A lane holds four of the eight values of four pixels, the lane beside it the other four. Each finishes two pixels and hands over the rest
        #pragma unroll
        for (uint s = 0u; s < 8u; s += 4u)
        {
            const auto place = sums.get_multidimensional_index(s);
            const uint value = uint(place[0]), lower = (value >> 2u) & 1u;
            const uint2 PIXEL = uint2(2u * (column + uint(place[1])) + (value >> 3u), 2u * row + lower);
            const int4 a(sums[s], sums[s + 1u], sums[s + 2u], sums[s + 3u]), b(sums[s + 8u], sums[s + 9u], sums[s + 10u], sums[s + 11u]);
            const int4 kept = lower ? b : a, handed = simd_shuffle_xor(lower ? a : b, 1u);
            const int4 SUMS = (lower ? handed : kept) + KERNEL;
            const float4 memory = 1.0 / (1.0 + exp(-(float4((lower ? kept : handed) + MEMORY) * 0.0009765625)));
REST
WRITES
        }
        }
    } while(false);
}
'''
# The port asks this one first which lane holds which value, and leaves the wide step out if it is not as above
LAYOUT = '''
kernel void wide_post_layout(device int8_t *x [[buffer(0)]], device int8_t *y [[buffer(1)]], device uint *held [[buffer(2)]], uint lane [[thread_index_in_simdgroup]])
{
PRODUCT
        for (ushort i = 0; i < 16; i++)
        {
            const bool there = sums.get_capacity() == 16 && sums.is_valid_element(i);
            const auto place = sums.get_multidimensional_index(there ? i : ushort(0));
            held[lane * 16 + i] = there ? uint(place[1]) * 32u + uint(place[0]) : ~0u;
        }
}
'''


def wide(text, prepare):
    """(text, weights) of the wide last step, from the text of the one with 16 x 16 pixels"""
    row = only(r'^constant spvUnsafeArray<float4, 128> \w+ = (.+);$', text)
    numbers = [int(x) for four in re.findall(r'float4\(([-0-9, ]+)\)', row) for x in four.split(',')]
    if len(numbers) != 512:
        raise ValueError('other weights')
    weights = bytes(numbers[16*o+i] & 255 for i in range(16) for o in range(32))
    start = re.findall(r'^            \w+ = (int4\([-0-9, ]+\));$', text, re.M)      # what the sums start with: of the memory, of the kernel
    if len(start) != 2:
        raise ValueError('other sums')
    factor, sharp = only(r'^        float (\w+ = .+\.preExposure;)\n        bool (\w+ = .+;)$', text)
    limit = only(r'^        uint2 (\w+) = uint2\(int2\(.+ / int2\(2\)\);$', text)
    pixel = only(r'^            uint2 (\w+) = .+ \+ uint2\(\w+\[\w+\]\);$', text)
    begin, sums = only(r'^(            float4 \w+ = float4\((\w+)\) \* .+;)$', text)
    kept, place, history = only(r'^            (\w+)\[(\w+)\] = (\w+);$', text)
    shown, picture = only(r'^            (\w+)\[\w+\] = (fast::clamp\(.+\));$', text)
    remembered = only(r'^            (\w+)\[\w+\] = float4\(1\.0\) / .+;$', text)
    buffer = only(r'^        uint \w+ = (\w+\.\w+)\[\w+ \+ 0u\];$', text)
    down, across = only(r'^        uint \w+ = \(\w+\.y \* (\d+u) \+ \w+\.x \* (\d+u)\) >> 2u;$', text)
    # The step writes its four pixels one after the other. Here each is written as soon as it is done
    writes = []
    for name, value in ((remembered, 'memory'), (kept, history), (shown, picture)):
        before, after = only(r'^        (\w+\.write\(.*)%s\[0\](.*), uint2\(\(.+\)\)\);$' % name, text)
        writes.append('            %s%s%s, %s);' % (before, value, after, pixel))
    rest = text[text.index(begin):text.index('            %s[%s] =' % (shown, place))]
    rest = once(rest, '            %s[%s] = %s;\n' % (kept, place, history), '')
    # The colors around the pixels: 49 x 17 instead of 28 x 28
    for y in (1, 2):
        for x in range(3):
            rest = once(rest, 'fsr412TapBase + %du' % (28*y+x), 'fsr412TapBase + %du' % (49*y+x))
    first, tested = (re.search(p, text, re.M).start() for p in (r'^        uint \w+ = ', r'^        if \(any\('))
    head = text[:first]+text[text.index('        const int2 fsr412TileOrigin'):tested]
    for old, new, n in ((' 28u', ' 49u', 3), ('int2(25))', 'int2(46, 14))', 1), ('int2(28));', 'int2(49, 17));', 1), ('Tile[784]', 'Tile[833]', 1), ('< 784u', '< 833u', 1),
                        ('ID.xy * uint2(32u)', 'ID.xy * uint2(64u, 16u)', 1), ('inv_scale * 32.0', 'inv_scale * float2(64.0, 16.0)', 1),
                        ('#include <metal_stdlib>\n', '#include <metal_stdlib>\n#include <metal_tensor>\n#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>\n', 1),
                        ('[[thread_position_in_threadgroup]])', '[[thread_position_in_threadgroup]], uint sg [[simdgroup_index_in_threadgroup]], '
                         'const device uchar *Fsr411Tables [[buffer(7)]])', 1)):
        if head.count(old) != n:
            raise ValueError('not there %d times: %s' % (n, old))
        head = head.replace(old, new)
    product = PRODUCT.strip('\n').replace('CELLS', '%s + ((row * %s + column * %s) >> 2u)' % (buffer, down, across)).replace('WEIGHTS', 'Fsr411Tables')
    body = BODY
    for word, new in (('FACTORS', '        const float %s\n        const bool %s' % (once(factor, 'uint2(uint2(0u))', 'uint2(0u)'), sharp)), ('LIMIT', limit), ('PIXEL', pixel),
                      ('SUMS', sums), ('KERNEL', start[1]), ('MEMORY', start[0]), ('PRODUCT', product), ('REST\n', rest), ('WRITES', '\n'.join(writes))):
        body = once(body, word, new)
    return inline(head, prepare, text)+body+LAYOUT.replace('PRODUCT', PRODUCT.strip('\n').replace('CELLS', 'x').replace('WEIGHTS', 'y')), weights


def steps(root):
    """{graph: (first step, last step, wide last step, its weights)} from the port's folder `root`, without the graphs that are not as expected"""
    found = {}
    for graph, sums in GRAPHS.items():
        try:
            read = {n: (Path(root)/'build'/graph/n).read_bytes() for n in sums}
            if any(hashlib.sha256(read[n]).hexdigest() != s for n, s in sums.items()):
                continue
            text = {n: b.decode() for n, b in read.items()}
            prepare = text['prepare_color.metal']
            found[graph] = (inline(text['pre_tile.metal'], prepare), inline(text['post_tile.metal'], prepare), *wide(text['post_tile.metal'], prepare))
        except (OSError, ValueError):
            continue
    return found


# (file, what the port has there, what stands there afterwards). Every line must be there exactly once
EDITS = [
    (RUNTIME, INSIDE, '#include "inline_steps.inc"\n' + INSIDE),
    (RUNTIME, '        const bool metal4Buffer = [commandBuffer respondsToSelector',
     '''        const bool winmacWide = winmac_wide_fits(*session, options, p, kind == Kernels::Mpp && !rgGeom.active && !options.snapshot);
        const bool inlineColor = winmacWide || winmac_direct_fits(*session, options, p, kind == Kernels::Simd && !rgGeom.active && !options.snapshot);
        winmacInline_ = inlineColor;
        view.winmacInline = inlineColor;
        view.winmacWide = winmacWide;
        const bool metal4Buffer = [commandBuffer respondsToSelector'''),
    (RUNTIME, '        if (s.preparedColor) {\n', '        if (winmacInline_) v.preparedColor = nil;      // nobody reads it\n        else if (s.preparedColor) {\n'),
    (RUNTIME, 'const bool needNetPrepare = !rgSkip && session->preparedColor;', 'const bool needNetPrepare = !rgSkip && session->preparedColor && !inlineColor;'),
    (RUNTIME, '                    // Lite pad1 and pad1b clear disjoint planes.',
     '''                    if (inlineColor && name == "pre") stage = "pre_tile_inline";
                    if (inlineColor && name == "post") stage = winmacWide ? "post_wide" : "post_tile_inline";
                    if (winmacWide && name == "post") groups = MTLSizeMake(p.uw / 64u, ceil_div(p.uh, 16), 1);
                    // Lite pad1 and pad1b clear disjoint planes.'''),
    (RUNTIME, 'bool usedMetal4Intermediates = false;', 'bool usedMetal4Intermediates = false;\n    bool winmacInline = false, winmacWide = false;      // inline_steps.py'),
    (SESSION, '    for(const char *name:{"ae","ae_finalize","rcas"})', '    winmac_add_steps(*s,key,kind);\n    for(const char *name:{"ae","ae_finalize","rcas"})')]

HOST = r'''// Both ends of the network without the prepared picture between them (inline_steps.py, which also makes the texts in inline_steps.h). This file stands inside
// class Runtime of a copy of the port. Whatever does not fit, the port's own steps run, without an error: they compute the same picture.
    bool winmacInline_ = false;
    int winmacWideReady_ = -1;

    id<MTLComputePipelineState> winmac_step(const char *text, NSString *entry, MTLLanguageVersion version, NSUInteger threads, id<MTLLibrary> __strong *keep = nullptr) {
        NSError *e = nil;
        MTLCompileOptions *how = [MTLCompileOptions new];
        how.languageVersion = version;      // the port compiles these steps for 2.3 too, with the same fast math
        id<MTLLibrary> lib = [device_ newLibraryWithSource:[NSString stringWithUTF8String:text] options:how error:&e];
        MTLComputePipelineDescriptor *d = [MTLComputePipelineDescriptor new];
        d.computeFunction = [lib newFunctionWithName:entry];
        d.maxTotalThreadsPerThreadgroup = threads;
        d.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
        id<MTLComputePipelineState> pso = d.computeFunction ? [device_ newComputePipelineStateWithDescriptor:d options:MTLPipelineOptionNone reflection:nil error:&e] : nil;
        if (!pso) fprintf(stderr, "winmac_fsr4: a step without the prepared picture cannot be built here (%s)\n", metal_error(e).c_str());
        if (pso && keep) *keep = lib;
        return pso.threadExecutionWidth == 32 && pso.maxTotalThreadsPerThreadgroup >= threads ? pso : nil;
    }
    // The wide step takes for granted which lane of a SIMD group holds which value of the product. Metal does not promise it, so the GPU is asked once.
    bool winmac_wide_ready(id<MTLLibrary> lib) {
        if (winmacWideReady_ >= 0) return winmacWideReady_ == 1;
        winmacWideReady_ = 0;
        NSError *e = nil;
        id<MTLFunction> fn = [lib newFunctionWithName:@"wide_post_layout"];
        id<MTLComputePipelineState> pso = fn ? [device_ newComputePipelineStateWithFunction:fn error:&e] : nil;
        id<MTLBuffer> zeros = [device_ newBufferWithLength:1024 options:MTLResourceStorageModeShared], held = [device_ newBufferWithLength:2048 options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb = [[device_ newCommandQueue] commandBuffer];
        id<MTLComputeCommandEncoder> enc = pso.threadExecutionWidth == 32 && zeros && held ? [cb computeCommandEncoder] : nil;
        if (!enc) return false;
        [enc setComputePipelineState:pso];
        [enc setBuffer:zeros offset:0 atIndex:0]; [enc setBuffer:zeros offset:512 atIndex:1]; [enc setBuffer:held offset:0 atIndex:2];
        [enc dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        [enc endEncoding]; [cb commit]; [cb waitUntilCompleted];
        bool same = cb.status == MTLCommandBufferStatusCompleted;
        const uint32_t *is = (const uint32_t *)held.contents;
        for (uint32_t lane = 0; same && lane < 32; ++lane) for (uint32_t i = 0; i < 16; ++i) {
            const uint32_t cell = (lane >> 1 & 3) + 4 * (lane >> 4) + 8 * (i >> 2 & 1), value = (i & 3) + 4 * (lane & 1) + 8 * (lane >> 3 & 1) + 16 * (i >> 3);
            same = same && is[lane * 16 + i] == cell * 32 + value;
        }
        if (!same) fprintf(stderr, "winmac_fsr4: this GPU lays the wide last step out in another way, the port's own stays\n");
        winmacWideReady_ = same;
        return same;
    }
    // Called where a session of the Lite model has all steps of the port. `graph`: the folder they come from.
    void winmac_add_steps(Session &s, const std::string &graph, Kernels kind) {
        const bool wide = kind == Kernels::Mpp && supportsApple10_ && winmac_wide_on(), direct = kind == Kernels::Simd && winmac_way("in_direct");
        if ((!wide && !direct) || s.preTileSide != 16 || s.postTileSide != 28 || !s.kernels.count("pre_tile") || !s.kernels.count("post_tile")) return;
        const WinmacSteps *t = nullptr;
        for (const WinmacSteps &x : kWinmacSteps) if (x.graph && graph == x.graph) t = &x;
        if (!t) return;
        auto like = [&](const char *base, id<MTLComputePipelineState> pso) {
            Kernel k = s.kernels.at(base);
            k.pso = pso;
            k.textures.erase(std::remove_if(k.textures.begin(), k.textures.end(), [](const KernelTexture &x) { return x.kind == KernelTextureBinding::PreparedColor; }), k.textures.end());
            return k;
        };
        NSString *first = @"fsr412_fsr4_model_v07_fp8_no_scale_prepass", *last = @"fsr412_fsr4_model_v07_fp8_no_scale_postpass";
        id<MTLLibrary> lib = nil;
        id<MTLComputePipelineState> pre = winmac_step(t->pre, first, MTLLanguageVersion2_3, 256), post = nil;
        if (pre && wide) if (@available(macOS 26.0, *)) post = winmac_step(t->wide, last, MTLLanguageVersion4_0, 256, &lib);
        if (pre && direct) post = winmac_step(t->post, last, MTLLanguageVersion2_3, 256);
        if (!post || (wide && !winmac_wide_ready(lib))) return;
        Kernel k = like("post_tile", post);
        if (wide) {
            k.literalTables = [device_ newBufferWithBytes:t->weights length:sizeof t->weights options:MTLResourceStorageModeShared];
            if (!k.literalTables) return;
            KernelBuffer b;
            b.index = 7;
            b.kind = KernelBufferBinding::LiteralTables;
            k.buffers.push_back(b);
        }
        s.kernels.emplace("pre_tile_inline", like("pre_tile", pre));
        s.kernels.emplace(wide ? "post_wide" : "post_tile_inline", std::move(k));
    }
    bool winmac_inline_fits(const Session &s, const Options &o, const Fsr4InputPrepared &p) const {
        return s.modelLite && o.modelLite && o.profile == Profile::Int8Lite && !o.ultraPerformance && p.autoExposure && s.splitAutoExposure && s.preparedColor &&
            s.kernels.count("pre_tile_inline") && lite_pre_tile_fits(s, p) && lite_post_tile_fits(s, p);
    }
    bool winmac_direct_fits(const Session &s, const Options &o, const Fsr4InputPrepared &p, bool fits) const {
        return fits && winmac_inline_fits(s, o, p) && s.kernels.count("post_tile_inline");
    }
    // A group of the wide step holds 49 x 17 colors for its 64 x 16 pixels: enough up to two thirds of the output's size, the Quality setting.
    bool winmac_wide_fits(const Session &s, const Options &o, const Fsr4InputPrepared &p, bool fits) const {
        return fits && winmac_inline_fits(s, o, p) && s.kernels.count("post_wide") && p.uw == p.alignedUW && p.uh == p.alignedUH && p.uw % 64 == 0 &&
            std::ceil(float(p.rw) / p.uw * 64.f) + 6.f <= 49.f && std::ceil(float(p.rh) / p.uh * 16.f) + 6.f <= 17.f &&
            std::abs(p.jitter[0]) <= 1.f && std::abs(p.jitter[1]) <= 1.f;
    }
'''


def apply(out, root):
    """Changes the copy in the folder `out` that build.sh has just made from the port in `root`. All or nothing; another version of the port stays as it is.
    Returns the names of the ways that are now in it: in_direct (Apple families 7 to 9) and wide (family 10)."""
    out = Path(out)
    files = {n: (out/n).read_text() for n in (RUNTIME, SESSION) if (out/n).is_file()}
    made = steps(root) if len(files) == 2 else {}
    for name, old, new in EDITS if made else ():
        if files[name].count(old) != 1:
            return []
        files[name] = files[name].replace(old, new)
    if not made:
        return []
    for name, text in files.items():
        (out/name).write_text(text)
    (out/'inline_steps.inc').write_text(HOST)
    rows = ',\n'.join('{"%s", %s, %s, %s, {%s}}' % (graph, *('R"STEP(%s)STEP"' % t for t in texts[:3]), ','.join(map(str, texts[3]))) for graph, texts in made.items())
    (out/'inline_steps.h').write_text('struct WinmacSteps { const char *graph, *pre, *post, *wide; unsigned char weights[512]; };\n'
                                      'static const WinmacSteps kWinmacSteps[] = {\n%s};\n' % rows)
    return ['in_direct', 'wide']
