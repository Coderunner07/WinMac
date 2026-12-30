#!/bin/sh
# The converter and the setup of AMD Redstone (tools/macos/redstone), without AMD's file, a download or the graphics chip. Then: nothing of AMD's is in the folder.
# REDSTONE_DLL=/path/to/amd_fidelityfx_framegeneration_vk.dll tests the real conversion too (REDSTONE_SPIRV_CROSS names the translator).
set -eu
here=$(cd "$(dirname "$0")/../redstone" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
# At the same time: they do not touch each other.
for t in redstone neural setup; do
    { /usr/bin/python3 -I -B "$here/tests/test_$t.py" >"$work/$t.log" 2>&1 && touch "$work/$t.good"; } &
done
wait
bad=0
for t in redstone neural setup; do
    [ -f "$work/$t.good" ] || { cat "$work/$t.log"; echo "redstone-convert: test_$t.py failed" >&2; bad=1; }
    [ ! -f "$work/$t.good" ] || echo "test_$t.py: $(grep '^Ran ' "$work/$t.log"), $(tail -n 1 "$work/$t.log")"
done
/usr/bin/python3 -I -B - "$here" <<'PY' || bad=1
import re, sys
from pathlib import Path
here, wrong = Path(sys.argv[1]), []
for p in sorted(here.rglob('*')):
    if p.is_dir() or p.name == '.DS_Store':
        continue
    data, name = p.read_bytes(), str(p.relative_to(here))
    if p.suffix not in ('.py', '.sh', '.md') or len(data) > 200000:
        wrong.append(name+': only scripts and their README belong here')
    if b'\0' in data or data[:2] == b'MZ' or data[:4] in (b'\x03\x02\x23\x07', b'\x07\x23\x02\x03'):
        wrong.append(name+': holds a program or other binary data')
    if any(len(m) > 512 for m in re.findall(rb'[A-Za-z0-9+/=]{65,}', data)) or re.search(rb'(?:0x[0-9a-fA-F]{2,8}\s*,\s*){64}', data):
        wrong.append(name+': holds a long run of encoded data')
    if re.search(rb'kernel void (?:mlfi_|main0)|OpEntryPoint|%\w+ = Op[A-Z]', data):      # the text of a program of AMD's, as Metal or SPIR-V
        wrong.append(name+": holds the text of one of AMD's programs")
print('\n'.join(wrong) or "nothing of AMD's is in tools/macos/redstone")
sys.exit(bool(wrong))
PY
exit $bad
