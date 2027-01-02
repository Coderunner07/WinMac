# SPDX-License-Identifier: GPL-3.0-or-later
"""net.py: puts WinMac's own kernels for the network of FSR 4 (net_text.py) into the copy of the port that build.sh has just made.

They are for the chips before the M5 (Apple families 7 to 9) and compute the same numbers as the port's SIMD path. The names in WINMAC_FSR4_WAYS: netfp, net7, netds, netdirect
(net_text.py says what each does). Where a line of the port does not look as expected (another version of it), none of them exists and the port's own steps run as before.
Nothing here ends the build."""
from pathlib import Path

import net_text

NAMES = ['netfp', 'net7', 'netds', 'netdirect']
RUNTIME = 'fsr411_runtime.h'
# (short piece of the port, what stands there afterwards). Every piece must be there exactly once.
EDITS = [
    ('bool winograd = false;', 'bool winograd = false, net = false, along = false;'),
    ('winogradWeights = nil;', 'winogradWeights = nil, netWeights = nil;'),
    ('s.halfWeights,s.winogradWeights,', 's.halfWeights,s.winogradWeights,s.netWeights,'),
    ('struct FrameSlot {', '#include "winmac_net.h"\n\nstruct FrameSlot {'),
    ('s.halfWeights.gpuAddress', '(n.net ? s.netWeights : s.halfWeights).gpuAddress'),
    ('setBuffer:s.halfWeights ', 'setBuffer:(n.net ? s.netWeights : s.halfWeights) '),
    ('if(slot.stageProfiler) slot.stageProfiler->begin_stage(enc,pass==13', 'if(s.native.at(pass).along) return;      // computed with step 1\n        '
     'if(slot.stageProfiler) slot.stageProfiler->begin_stage(enc,pass==13'),
    ('if(s.mppFastPasses) fsr4_logf(', 'if(useSimd) winmac_net_install(device_, s, header, weights);\n        if(s.mppFastPasses) fsr4_logf(')]


def apply(out):
    """Changes the copy in the folder `out`. Returns the names that fit."""
    out = Path(out)
    file = out/RUNTIME
    text = file.read_text() if file.is_file() else ''
    for old, new in EDITS:
        if text.count(old) != 1:
            return []
        text = text.replace(old, new)
    file.write_text(text)
    (out/'winmac_net.h').write_text('static const char kWinmacNetMetal[] = R"msl(%s)msl";\n%s' % (net_text.METAL, net_text.HOST))
    return NAMES
