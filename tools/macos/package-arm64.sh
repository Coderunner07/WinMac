#!/bin/bash
# Packs the ready-built native ARM64 Wine that WinMac.app installs in place of building it (tools/macos/install-arm64.sh):
#   tools/macos/package-arm64.sh [--dmg <Game Porting Toolkit .dmg>] [--sources]
# It holds Wine 12, FEX and the ARM64 Metal bridge for the version in Cargo.toml, as
# target/engine-assets/WinMac-arm64-v<version>.tar.xz with its .sha256. winmac.exe comes with the engine
# (tools/macos/package-engine.sh). For the maintainer: it needs macOS 27 and what setup-arm64.sh installs. Upload both
# files to the release of the same version.
#
# Wine is built for this in target/arm64-package, beside the one that is played with, and with its own FreeType, GnuTLS
# and SDL2 in place of Homebrew's. The first time takes about 20 minutes.
#
# Nothing of Apple's goes in, and not the signed loader: the installer takes the first from the player's own .dmg and
# fetches the second. Nothing of Microsoft's does either: what is linked with their SDK stays out. Debug data and the
# paths of this Mac go too, and the packing stops when one is left. --sources also packs Wine's source, which has to be
# offered with the binaries (LGPL-2.1-or-later); SOURCES.txt in the package says where the rest is.
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD dmg= sources=no
while [ $# -gt 0 ]; do
    case $1 in
        --dmg) dmg=$2; shift 2 ;;
        --sources) sources=yes; shift ;;
        *) sed -n '3p' "$0" >&2; exit 2 ;;
    esac
done
fail() { echo "package-arm64: $*" >&2; exit 1; }
version=$(awk -F'"' '/^version = "/ {print $2; exit}' Cargo.toml)
[ -n "$dmg" ] || dmg=$(ls -t "$HOME"/Downloads/Game_Porting_Toolkit*.dmg 2>/dev/null | head -1 || true)
[ -f "$dmg" ] || fail "name Apple's Game Porting Toolkit with --dmg"
mingw=
for dir in "${WINMAC_LLVM_MINGW:-}" "$root/target/llvm-mingw" "$HOME/Library/Caches/winmac-macos-arm64/target/llvm-mingw"; do
    if [ -x "$dir/bin/arm64ec-w64-mingw32-clang" ]; then mingw=$(cd "$dir" && pwd -P); break; fi
done
[ -n "$mingw" ] || fail "no llvm-mingw: run setup-arm64.sh first, or name one with WINMAC_LLVM_MINGW"

# 1. Wine and FEX. Through a link without spaces, like every build of Wine here.
made=$root/target/arm64-package
export WINMAC_ARM64_TARGET=$made WINMAC_ARM64_CACHE=$HOME/Library/Caches/winmac-macos-arm64-package
mkdir -p "$made" "$WINMAC_ARM64_CACHE"
ln -sfn "$made" "$WINMAC_ARM64_CACHE/target"
export MACOSX_DEPLOYMENT_TARGET=27.0 LLVM_MINGW=$mingw WINMAC_ARM64_DEPS=$WINMAC_ARM64_CACHE/target/deps-arm64
stamp=$(cat tools/macos/patches-wine12/*.patch tools/macos/patches-fex/*.patch tools/macos/build-wine-arm64.sh tools/macos/build-fex-arm64.sh tools/macos/build-deps.sh | shasum -a 256 | cut -c1-64)
wine=$made/wine-arm64
if [ "$(cat "$wine/.winmac-package" 2>/dev/null)" != "$stamp" ]; then
    echo "building Wine 12 and FEX (about 20 minutes the first time)"
    WINMAC_DEPS_ARCH=arm64 tools/macos/build-deps.sh "$WINMAC_ARM64_DEPS"
    loader=$(bash tools/macos/fetch-arm64-loader.sh | tail -1)
    WINE_SIGNED_LOADER=$loader tools/macos/build-wine-arm64.sh
    echo "$stamp" > "$wine/.winmac-package"
fi
unset MACOSX_DEPLOYMENT_TARGET

# 2. The Metal bridge.
bridge=$made/metal-arm64
if [ ! -s "$bridge/arm64-unix/winmac_metal.dylib" ] ||
    [ -n "$(find tools/macos/metal-bridge.sh tools/macos/redstone tools/metal -newer "$bridge/arm64-unix/winmac_metal.dylib" -type f | head -1)" ]; then
    echo "building the Metal bridge"
    WINMAC_BRIDGE_ARCH=arm64 sh tools/macos/metal-bridge.sh "$bridge" "$mingw/bin/arm64ec-w64-mingw32-clang" >/dev/null
fi
# A bridge whose AMD Redstone does not build is made without it and only says so. Nobody would see that in a package.
grep -aq "AMD Redstone's networks are not opened on the Neural Engine" "$bridge/aarch64-unix/winmac_metal.so" &&
    [ -s "$bridge/aarch64-unix/redstone-engine.dylib" ] || fail "the bridge was built without AMD Redstone: see what tools/macos/metal-bridge.sh says"

mkdir -p target/engine-assets
stage=$(mktemp -d "$root/target/arm64-stage.XXXXXX")
outer=$(mktemp -d)
inner=$(mktemp -d)
cleanup() {
    hdiutil detach -quiet "$inner" 2>/dev/null || true
    hdiutil detach -quiet "$outer" 2>/dev/null || true
    rmdir "$inner" "$outer" 2>/dev/null || true
    rm -rf "${stage:?}"
}
trap cleanup EXIT
t=$stage/target
w=$t/wine-arm64
mkdir -p "$w/bin" "$w/lib" "$w/licences"

# 3. Wine without what only builds programs, and without every file that comes from elsewhere on the player's Mac.
echo "collecting Wine"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$outer" "$dmg" || fail "could not open $dmg"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$inner" "$outer"/Evaluation*.dmg || fail "no evaluation image in $dmg"
[ -d "$inner/redist/lib/external/CrossArchitecture.framework" ] || fail "$dmg is not the toolkit 4.0 beta 4 or newer"
cp "$wine/bin/wine" "$wine/bin/wineserver" "$w/bin/"
rsync -a --exclude='*.a' --exclude='wine.app' --exclude='*crossarchitecture*' "$wine/lib/wine/" "$w/lib/wine/"
rsync -a --exclude='man' "$wine/share/" "$w/share/"
for lib in libgmp.10 libnettle.8 libhogweed.6 libgnutls.30 libfreetype.6 libSDL2-2.0.0; do
    cp -L "$made/deps-arm64/lib/$lib.dylib" "$w/lib/"
done
rsync -a --exclude='*.dSYM' --exclude='*-test' --exclude='*.tmp*' --exclude='*.h' "$bridge/" "$t/metal-arm64/"

# 4. No debug data, no path of this Mac, and libraries that find each other wherever the folder is.
echo "stripping"
find "$t" -type f -print0 | xargs -0 file -N -0 | python3 -I -c '
import sys
for line in sys.stdin.buffer.read().split(b"\n"):
    path, _, kind = line.partition(b"\0")
    if b"PE32" in kind: sys.stdout.buffer.write(path + b"\0")' |
    xargs -0 -n 20 -P 8 "$mingw/bin/llvm-strip" --strip-debug
deps=$(cd "$made" && pwd -P)/deps-arm64/lib
for lib in "$w"/lib/*.dylib; do
    install_name_tool -id "@rpath/${lib##*/}" "$lib" 2>/dev/null
    otool -L "$lib" | awk 'NR > 1 {print $1}' | { grep '^/Users/' || true; } | while IFS= read -r ref; do
        install_name_tool -change "$ref" "@loader_path/${ref##*/}" "$lib" 2>/dev/null
    done
done
# Wine opens the three by name, and looks beside its own libraries first.
for lib in "$w"/lib/wine/aarch64-unix/*.so "$w"/bin/*; do
    otool -l "$lib" | awk '$1 == "path" && $2 ~ /^\// {print $2}' | sort -u | while IFS= read -r path; do
        install_name_tool -delete_rpath "$path" "$lib" 2>/dev/null
        case $lib in *.so) install_name_tool -add_rpath "@loader_path/../.." "$lib" 2>/dev/null ;; esac
    done
done
# The folders Wine was built in are compiled into it, and it needs them: it works out where its libraries are from how
# its bin and lib folders lie to each other. So only the front, this Mac's home folder, is replaced, at the same length.
python3 -I - "$t" "$HOME" <<'P'
import os, subprocess, sys
from concurrent.futures import ThreadPoolExecutor
top, home = sys.argv[1], sys.argv[2].encode()
stand_in = b'/winmac'.ljust(len(home), b'_')[:len(home)]
def clean(path):
    with open(path, 'rb') as f:
        mach = f.read(4) in (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe')
    if mach:
        subprocess.run(['strip', '-S', path], stderr=subprocess.DEVNULL)
    with open(path, 'rb') as f:
        data = f.read()
    new = data.replace(home, stand_in)
    if new != data:
        mode = os.stat(path).st_mode
        with open(path, 'wb') as f:
            f.write(new)
        os.chmod(path, mode)
    if mach:
        subprocess.run(['codesign', '-f', '-s', '-', path], check=True, stderr=subprocess.DEVNULL)
paths = [os.path.join(d, n) for d, _, names in os.walk(top) for n in names]
with ThreadPoolExecutor(8) as pool:
    list(pool.map(clean, [p for p in paths if not os.path.islink(p)]))
P
left=$(grep -rlaF "$HOME" "$t" || true)
[ -z "$left" ] || fail "paths of this Mac are left in: $left"
find "$t" -type f \( -name '*.so' -o -name '*.dylib' -o -path '*/bin/*' \) -print0 | xargs -0 otool -L 2>/dev/null |
    awk '/^\t/ && $1 !~ /^(@rpath|@loader_path|\/usr\/lib|\/System)\// {print $1; bad = 1} END {exit bad}' || fail "a library from outside the package is used"

# 5. Nothing of Apple's, by content as well as by name, no loader, and nothing linked with Microsoft's SDK.
(cd "$inner/redist/lib" && find . -type f -exec shasum -a 256 {} +) | cut -c1-64 | sort -u > "$stage/apple"
(cd "$t" && find . -type f -exec shasum -a 256 {} +) | cut -c1-64 | sort -u > "$stage/ours"
[ -z "$(comm -12 "$stage/apple" "$stage/ours")" ] || fail "a file of Apple's toolkit is in the package"
[ -z "$(find "$t" -iname '*D3DMetal*' -o -iname '*metalirconverter*' -o -iname 'libdxcompiler*' -o -iname '*crossarchitecture*' -o -name wine.app -o -name '*.provisionprofile' -o -name winmac.exe)" ] ||
    fail "a file that is not ours to hand out is in the package"

# 6. What it is, and where its sources are.
commit=$(git rev-parse HEAD)
winecommit=$(git -C "$made/wine-arm64-src" rev-parse HEAD)
fex=$made/fex-darwin-src/build/hadron-plus-perf/source
cat > "$w/SOURCES.txt" <<T
WinMac's native ARM64 Wine v$version, built from commit $commit of https://github.com/sahib453/WinMac (GPL-3.0-or-later).

Wine (LGPL-2.1-or-later): $(cat "$made/wine-arm64-src/VERSION"), commit $winecommit of
  https://gitlab.winehq.org/wine/wine.git
with the patches in tools/macos/patches-wine12 of WinMac's commit, built by tools/macos/build-wine-arm64.sh. The same
source is attached to the release.
FEX (MIT): commit $(git -C "$fex" rev-parse HEAD) of https://github.com/FEX-Emu/FEX.git, with the patches that
tools/macos/build-fex-arm64.sh names. It is libarm64ecfex.dll, xtajit64.dll and the two .so files beside Wine's.
FreeType, GnuTLS, Nettle, GMP and SDL2 are built by tools/macos/build-deps.sh, which names their sources.
You may replace any of them: each is a library of its own.

Apple's Game Porting Toolkit and the signed loader are not in this package. tools/macos/install-arm64.sh takes the
first from your own copy and fetches the second from its own release (see NOTICE).
T
cp "$made/wine-arm64-src/COPYING.LIB" "$w/licences/Wine-LGPL-2.1.txt"
cp "$fex/LICENSE" "$w/licences/FEX.txt"
for part in fmt range-v3 rpmalloc unordered_dense xxhash; do
    file=$(find "$fex/External/$part" -maxdepth 1 -iname 'LICEN[SC]E*' | sort | head -1)
    [ -n "$file" ] || fail "no licence of $part"
    cp "$file" "$w/licences/FEX-$part.txt"
done
cp "$fex/Source/Common/cpp-optparse/LICENSE" "$w/licences/FEX-cpp-optparse.txt"
licence() { # licence <source folder> <file> <name>
    local file
    file=$(ls -d "$made"/deps-build/$1-*/"$2" | head -1) && cp "$file" "$w/licences/$3.txt" || fail "no licence of $1"
}
licence freetype docs/FTL.TXT FreeType
licence SDL2 LICENSE.txt SDL2
licence gmp COPYING.LESSERv3 GMP-Nettle-LGPL-3
licence gnutls COPYING.LESSERv2 GnuTLS-LGPL-2.1
cp LICENSE "$w/licences/WinMac.txt"
printf '{"version": "%s", "commit": "%s", "format": 1}\n' "$version" "$commit" > "$w/winmac-arm64.json"

name=WinMac-arm64-v$version.tar.xz
echo "packing"
tar -C "$stage" --no-mac-metadata --uid 0 --gid 0 --uname root --gname wheel -cJf "target/engine-assets/$name" --options xz:compression-level=6,xz:threads=0 target
(cd target/engine-assets && shasum -a 256 "$name" > "$name.sha256")
if [ $sources = yes ]; then
    git -C "$made/wine-arm64-src" archive --prefix="wine-${winecommit:0:12}/" "$winecommit" |
        xz -T0 -6 > "target/engine-assets/wine-arm64-source-${winecommit:0:12}.tar.xz"
fi
du -sh "$t" | awk '{print "unpacked: " $1}'
ls -lh target/engine-assets | awk 'NR > 1 {print $5, $9}'
