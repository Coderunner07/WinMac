#!/bin/bash
# Installs the ready-built native ARM64 Wine and its Metal bridge beside the engine, in a few minutes and without
# developer tools:
#   tools/macos/install-arm64.sh [--archive <WinMac-arm64-v….tar.xz>] [--dmg <Game Porting Toolkit .dmg>] [--replace]
# WinMac.app runs this from Setup. It needs macOS 27 and the engine (tools/macos/install-engine.sh, or setup.sh), whose
# winmac.exe it uses. Without --archive it downloads the package of this version from the release on GitHub and checks it
# against the release's checksum. Two things are never in the package and are fetched here: Apple's files (its
# translator and its shader converter), out of the .dmg you downloaded yourself, 4.0 beta 4 or newer, and the signed
# loader (tools/macos/fetch-arm64-loader.sh).
# Everything is put together beside the old Wine and changes places at the end, so a run that stops changes nothing.
# A Wine that setup-arm64.sh built here is only replaced with --replace, and is kept as target/arm64-built-from-source.
# STEP and PROGRESS lines are for the app. setup-arm64.sh builds the same from source.
set -euo pipefail
cd "$(dirname "$0")/../.."
root=$PWD archive= dmg=${GPTK_DMG:-} replace=no
while [ $# -gt 0 ]; do
    case $1 in
        --archive) archive=$2; shift 2 ;;
        --dmg) dmg=$2; shift 2 ;;
        --replace) replace=yes; shift ;;
        *) sed -n '4p' "$0" >&2; exit 2 ;;
    esac
done
fail() { echo "error: $*" >&2; exit 1; }
step() { echo "STEP $1 5 $2"; }
version=$(awk -F'"' '/^version = "/ {print $2; exit}' Cargo.toml)
note=target/wine-arm64/winmac-arm64.json
prefix=wineprefix-arm64-play-crossarch

step 1 "Checking this Mac"
[ "$(uname -m)" = arm64 ] || fail "WinMac needs a Mac with Apple Silicon."
[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 27 ] || fail "Native ARM64 Wine needs macOS 27 or newer. Rosetta 2 runs the game on this Mac."
[ -f target/engine/engine.json ] || [ -x target/wine-cx/bin/wine ] || fail "Install the engine first."
! pgrep -f 'winmac[.]exe run' >/dev/null || fail "Quit the game first."
free=$(df -Pk "$root" | awk 'NR == 2 {print int($4 / 1048576)}')
[ "$free" -ge 4 ] || fail "Native ARM64 Wine needs 4 GB of free space, and this disk has $free GB."
if [ -z "$dmg" ]; then dmg=$(ls -t "$HOME"/Downloads/Game_Porting_Toolkit*.dmg 2>/dev/null | head -1 || true); fi
[ -f "$dmg" ] || fail "Download Apple's Game Porting Toolkit 4.0 (beta 4 or newer) first, and leave the .dmg in your Downloads folder."
[ ! -L target ] || fail "target is a link here: build with setup-arm64.sh instead."
if [ -e target/wine-arm64 ] && [ ! -f $note ] && [ $replace = no ]; then
    fail "This folder has a native ARM64 Wine that was built from source. Add --replace to use the ready-built one instead; the old one is kept."
fi

work=$(mktemp -d "$root/target/arm64-new.XXXXXX")
outer=$(mktemp -d)
inner=$(mktemp -d)
pid=
undo=
parts="wine-arm64 metal-arm64"
stop_wine() { WINEPREFIX=$root/target/$prefix target/wine-arm64/bin/wineserver -k 2>/dev/null || true; }
# The Wine that was here goes back. A stop can come between any two moves, in here as well: a part still in $new was
# not put in place, and one in failed was taken out already. A prefix made by this run goes too.
put_back() {
    mkdir -p "$work/failed"
    if [ -e "$work/no-prefix" ] && [ -e "target/$prefix" ] && [ ! -e "$work/failed/$prefix" ]; then
        stop_wine
        mv "target/$prefix" "$work/failed/$prefix"
    fi
    for p in $parts; do
        if [ -e "$work/had/$p" ] && [ ! -e "$new/$p" ] && [ ! -e "$work/failed/$p" ]; then mv "target/$p" "$work/failed/$p"; fi
        if [ -e "$old/$p" ]; then mv "$old/$p" "target/$p"; fi
    done
    undo=
}
cleanup() {
    trap '' INT TERM HUP
    if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
    fi
    [ -z "$undo" ] || put_back
    hdiutil detach -quiet "$inner" 2>/dev/null || true
    hdiutil detach -quiet "$outer" 2>/dev/null || true
    rmdir "$inner" "$outer" 2>/dev/null || true
    rm -rf "${work:?}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Before the download: with an older toolkit there is nothing to download for.
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$outer" "$dmg" || fail "$(basename "$dmg") could not be opened. It may be an incomplete download."
image=$(ls "$outer"/Evaluation*.dmg 2>/dev/null | head -1 || true)
[ -n "$image" ] || fail "$(basename "$dmg") is not Apple's Game Porting Toolkit."
hdiutil attach -quiet -nobrowse -readonly -mountpoint "$inner" "$image" || fail "The image inside $(basename "$dmg") could not be opened."
apple=$inner/redist/lib
converter=$apple/external/D3DMetal.framework/Versions/A/Resources/libmetalirconverter.dylib
[ -d "$apple/external/CrossArchitecture.framework" ] && [ -f "$apple/wine/aarch64-unix/libcrossarchitecture.so" ] &&
    [ -f "$apple/wine/aarch64-windows/libcrossarchitecture.dll" ] && file -b "$converter" 2>/dev/null | grep -q arm64 ||
    fail "$(basename "$dmg") has no parts for native ARM64 Wine. Download Game Porting Toolkit 4.0 beta 4 or newer from Apple."

step 2 "Downloading Native ARM64 Wine"
if [ -z "$archive" ]; then
    name=WinMac-arm64-v$version.tar.xz
    base=${WINMAC_ENGINE_URL:-https://github.com/sahib453/WinMac/releases/download/v$version}
    cache=$HOME/Library/Caches/WinMac
    archive=$cache/$name
    mkdir -p "$cache"
    want=$(curl -fsSL --retry 3 "$base/$name.sha256" | cut -c1-64) ||
        fail "The ready-built ARM64 Wine of v$version could not be reached. Check your connection, or build it from source."
    [ ${#want} = 64 ] || fail "The checksum of the download could not be read."
    have() { [ -f "$archive" ] && [ "$(shasum -a 256 "$archive" | cut -c1-64)" = "$want" ]; }
    if ! have; then
        size=$(curl -fsSLI "$base/$name" | tr -d '\r' | awk 'tolower($1) == "content-length:" {n = $2} END {print n + 0}') || size=0
        # Goes on where a stopped download was. The percentage is read from the file as it grows.
        curl -fsSL --retry 3 -C - -o "$archive.part" "$base/$name" &
        pid=$!
        shown=
        while kill -0 $pid 2>/dev/null; do
            sleep 1
            now=$(stat -f %z "$archive.part" 2>/dev/null || echo 0)
            [ "$size" -gt 0 ] || continue
            # Only a new number: the app reads the end of the log, and the STEP line has to stay in it.
            percent=$((now * 100 / size))
            [ "$percent" = "$shown" ] || echo "PROGRESS $percent"
            shown=$percent
        done
        wait $pid || fail "The download stopped. Start again, it goes on where it was."
        pid=
        mv -f "$archive.part" "$archive"
        have || { rm -f "${archive:?}"; fail "The download does not match its checksum. Start again."; }
    fi
elif [ -f "$archive.sha256" ]; then
    [ "$(shasum -a 256 "$archive" | cut -c1-64)" = "$(cut -c1-64 "$archive.sha256")" ] || fail "The archive does not match its checksum."
fi
[ -f "$archive" ] || fail "No package at $archive."

step 3 "Unpacking"
tar -xf "$archive" -C "$work" || fail "The package could not be unpacked."
new=$work/target
[ -f "$new/wine-arm64/winmac-arm64.json" ] && [ -x "$new/wine-arm64/bin/wine" ] && [ -f "$new/metal-arm64/aarch64-unix/winmac_metal.so" ] ||
    fail "This is not WinMac's native ARM64 Wine."
got=$(plutil -extract version raw -o - "$new/wine-arm64/winmac-arm64.json")
[ "$got" = "$version" ] || fail "This package is for WinMac v$got, and this is v$version."

step 4 "Adding Apple's files and the signed loader"
mkdir -p "$new/wine-arm64/lib/external"
ditto "$apple/external/CrossArchitecture.framework" "$new/wine-arm64/lib/external/CrossArchitecture.framework" &&
    ditto "$apple/wine/aarch64-unix/libcrossarchitecture.so" "$new/wine-arm64/lib/wine/aarch64-unix/libcrossarchitecture.so" &&
    ditto "$apple/wine/aarch64-windows/libcrossarchitecture.dll" "$new/wine-arm64/lib/wine/aarch64-windows/libcrossarchitecture.dll" &&
    ditto "$converter" "$new/wine-arm64/lib/external/libmetalirconverter.dylib" || fail "Apple's files could not be copied."
loader=$(bash tools/macos/fetch-arm64-loader.sh | tail -1) && [ -x "$loader/Contents/MacOS/wine" ] ||
    fail "The signed loader could not be downloaded. Check your connection and start again."
# As it is: another signature than its own, and macOS does not start it.
ditto --norsrc "$loader" "$new/wine-arm64/lib/wine/aarch64-unix/wine.app" || fail "The signed loader could not be copied."
codesign --verify --deep --strict "$new/wine-arm64/lib/wine/aarch64-unix/wine.app" 2>/dev/null || fail "The signed loader did not arrive whole. Start again."

step 5 "First start"
# As new as this moment: the scripts build a part again when its source looks newer. Not the loader, which is signed.
find "$new/metal-arm64" -type f -exec touch -h {} +
built=no
if [ -e target/wine-arm64 ] && [ ! -f $note ]; then built=yes; fi
old=$work/old
mkdir "$old" "$work/had"
for p in $parts; do touch "$work/had/$p"; done
[ -e "target/$prefix" ] || touch "$work/no-prefix"
undo=yes
for p in $parts; do
    [ ! -e "target/$p" ] || mv "target/$p" "$old/$p"
    mv "$new/$p" "target/$p"
done
[ -f winmac.toml ] || cp winmac.example.toml winmac.toml
if ! tools/macos/setup-arm64.sh --prefix || ! WINMAC_WINE_ARM64=1 WINMAC_GPU=metal tools/macos/winmac.sh --version; then
    put_back
    fail "Native ARM64 Wine did not start on this Mac. Nothing was changed, and Rosetta 2 still runs the game. The lines above say more."
fi
# From here to the end no stop: until it is moved, the old Wine exists only in $work.
trap '' INT TERM HUP
undo=
if [ $built = yes ]; then
    kept=target/arm64-built-from-source
    [ ! -e $kept ] || kept=$kept-$(date +%Y%m%d-%H%M%S)
    mv "$old" "$kept"
    echo "The Wine you built is kept in $kept."
fi
echo "Native ARM64 Wine of WinMac v$version is ready."
