#!/bin/bash
# The FSR 4 installer on a Mac without Homebrew. It ended there without a word, before it had looked at anything.
set -euo pipefail
repo=$(cd "$(dirname "$0")/../../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "${tmp:?}"' EXIT
root=$tmp/WinMac
mkdir -p "$root/tools/macos/fsr4" "$tmp/bin" "$tmp/home"
cp "$repo/tools/macos/fsr4/install.sh" "$root/tools/macos/fsr4/"
try() { env -i HOME="$tmp/home" PATH="$tmp/bin:/usr/bin:/bin:/usr/sbin:/sbin" WINMAC_FSR4_ROOT=relative \
    sh "$root/tools/macos/fsr4/install.sh" 2>&1 || true; }
stub() { printf '#!/bin/sh\nexit %s\n' "$2" > "$tmp/bin/$1"; chmod +x "$tmp/bin/$1"; }
stub pgrep 1

stub xcrun 1
try | grep -q "Metal toolchain is missing" || { echo "FAIL: no word about the missing toolchain"; exit 1; }
stub xcrun 0
try | grep -q "no Windows compiler" || { echo "FAIL: no word about the missing compiler"; exit 1; }
# The ready-built engine has the Windows file, so no compiler is asked for: it comes as far as the folder's check.
mkdir -p "$root/target/metal/x86_64-windows"
echo x > "$root/target/metal/x86_64-windows/winmac_metal.dll"
try | grep -q "must be an absolute path" || { echo "FAIL: a ready-built engine still needs a compiler"; exit 1; }
# So has the ready-built ARM64 Wine, and only that one: a bridge built here comes with its compiler.
mv "$root/target/metal" "$tmp/metal"
mkdir -p "$root/target/metal-arm64/aarch64-windows" "$root/target/wine-arm64"
echo x > "$root/target/metal-arm64/aarch64-windows/winmac_metal.dll"
try | grep -q "no Windows compiler" || { echo "FAIL: a bridge built here was taken for a ready-built one"; exit 1; }
echo '{}' > "$root/target/wine-arm64/winmac-arm64.json"
try | grep -q "must be an absolute path" || { echo "FAIL: a ready-built ARM64 Wine still needs a compiler"; exit 1; }
mv "$tmp/metal" "$root/target/metal"
# Where the release goes: an empty folder is as good as none, one that holds something else is refused before the download.
into() { env -i HOME="$tmp/home" PATH="$tmp/bin:/usr/bin:/bin:/usr/sbin:/sbin" WINMAC_FSR4_ROOT="$tmp/$1" \
    sh "$root/tools/macos/fsr4/install.sh" >"$tmp/said" 2>&1 || true; }
printf '#!/bin/sh\necho asked >>"%s/asked"\nexit 22\n' "$tmp" > "$tmp/bin/curl"; chmod +x "$tmp/bin/curl"
mkdir "$tmp/empty" "$tmp/full"; echo mine > "$tmp/full/file"
into full
[ ! -e "$tmp/asked" ] && grep -q 'is not the port' "$tmp/said" && [ "$(cat "$tmp/full/file")" = mine ] ||
    { cat "$tmp/said"; echo "FAIL: a folder that holds something else was taken"; exit 1; }
ln -s "$tmp/empty" "$tmp/link"
into link
[ ! -e "$tmp/asked" ] && [ -L "$tmp/link" ] || { cat "$tmp/said"; echo "FAIL: a link to an empty folder was taken"; exit 1; }
into empty
[ -e "$tmp/asked" ] && [ -d "$tmp/empty" ] || { cat "$tmp/said"; echo "FAIL: an empty folder was not taken, or a failed download removed it"; exit 1; }
echo "PASS fsr4-install-tools"
