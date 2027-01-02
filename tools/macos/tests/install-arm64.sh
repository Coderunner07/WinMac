#!/bin/bash
# tools/macos/install-arm64.sh with a made-up Wine and toolkit: a first install, one that does not start (all goes back,
# the new prefix too), one built from source (kept), a stop half way, and the refusals. Touches nothing outside its own
# temporary folder, and downloads nothing.
set -euo pipefail
repo=$(cd "$(dirname "$0")/../../.." && pwd)
tmp=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "${tmp:?}"' EXIT
fail() { echo "FAIL install-arm64: $*" >&2; [ ! -f "$tmp/log" ] || tail -5 "$tmp/log" >&2; exit 1; }
export HOME=$tmp/home
mkdir -p "$HOME/Downloads" "$tmp/bin"

# The macOS version, the look for a running game, the signature and the disk images (install-engine.sh mounts real
# ones) are not what is tested here: an image is an archive that is unpacked where it would be mounted.
printf '#!/bin/sh\necho "${TEST_MACOS:-27.1}"\n' > "$tmp/bin/sw_vers"
printf '#!/bin/sh\nexit 1\n' > "$tmp/bin/pgrep"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/codesign"
cat > "$tmp/bin/hdiutil" <<'T'
#!/bin/bash
for last; do :; done
case $1 in
    attach) while [ "$1" != -mountpoint ]; do shift; done; tar -xf "$last" -C "$2" ;;
    detach) rm -rf "${last:?}"/* ;;
esac
T
chmod +x "$tmp/bin/"*
export PATH=$tmp/bin:$PATH

toolkit() { # toolkit <file> [old]
    local lib=$tmp/in/redist/lib
    rm -rf "${tmp:?}/in" "${tmp:?}/outer"
    mkdir -p "$tmp/outer" "$lib/external/D3DMetal.framework/Versions/A/Resources" "$lib/wine/aarch64-unix" "$lib/wine/aarch64-windows"
    printf 'int converter;\n' | /usr/bin/clang -arch arm64 -dynamiclib -x c - -o "$lib/external/D3DMetal.framework/Versions/A/Resources/libmetalirconverter.dylib"
    if [ -z "${2:-}" ]; then
        mkdir "$lib/external/CrossArchitecture.framework"
        echo apple > "$lib/external/CrossArchitecture.framework/CrossArchitecture"
        echo apple > "$lib/wine/aarch64-unix/libcrossarchitecture.so"
        echo apple > "$lib/wine/aarch64-windows/libcrossarchitecture.dll"
    fi
    tar -C "$tmp/in" -cf "$tmp/outer/Evaluation environment.dmg" redist
    tar -C "$tmp/outer" -cf "$1" .
}
toolkit "$tmp/old.dmg" old
toolkit "$HOME/Downloads/Game_Porting_Toolkit_test.dmg"

root=$tmp/WinMac
mkdir -p "$root/tools/macos" "$root/target/engine"
cp "$repo/tools/macos/install-arm64.sh" "$root/tools/macos/"
printf '[workspace.package]\nversion = "9.8.7"\n' > "$root/Cargo.toml"
echo x > "$root/winmac.example.toml"
# Stand in for the loader's download, the prefix and the real start: the Wine under test says whether it runs.
cat > "$root/tools/macos/fetch-arm64-loader.sh" <<'T'
mkdir -p "$HOME/loader/wine.app/Contents/MacOS"
printf '#!/bin/sh\n' > "$HOME/loader/wine.app/Contents/MacOS/wine"; chmod +x "$HOME/loader/wine.app/Contents/MacOS/wine"
[ ! -e "$HOME/offline" ] || exit 1
echo "$HOME/loader/wine.app"
T
printf '#!/bin/sh\n[ "$1" = --prefix ] && mkdir -p target/wineprefix-arm64-play-crossarch\n' > "$root/tools/macos/setup-arm64.sh"
printf '#!/bin/sh\n[ "$WINMAC_WINE_ARM64" = 1 ] || exit 1\ncat target/wine-arm64/mark\n[ "$(cat target/wine-arm64/mark)" != broken ]\n' > "$root/tools/macos/winmac.sh"
chmod +x "$root/tools/macos/"*.sh

package() { # package <mark> <version>
    local w=$tmp/package/target/wine-arm64 b=$tmp/package/target/metal-arm64
    rm -rf "${tmp:?}/package"; mkdir -p "$w/bin" "$w/lib/wine/aarch64-unix" "$w/lib/wine/aarch64-windows" "$b/aarch64-unix"
    printf '#!/bin/sh\n' | tee "$w/bin/wine" > "$w/bin/wineserver"; chmod +x "$w/bin/"*
    echo "$1" > "$w/mark"; echo "$1" > "$b/aarch64-unix/winmac_metal.so"
    printf '{"version": "%s"}\n' "$2" > "$w/winmac-arm64.json"
    tar -C "$tmp/package" -cJf "$tmp/$1.tar.xz" target
}
package one 9.8.7; package two 9.8.7; package broken 9.8.7; package other 1.2.3
run() { (cd / && "$root/tools/macos/install-arm64.sh" "$@") > "$tmp/log" 2>&1; }
mark() { cat "$root/target/wine-arm64/mark"; }
bridge() { cat "$root/target/metal-arm64/aarch64-unix/winmac_metal.so"; }
clean() { [ -z "$(find "$root/target" -maxdepth 1 -name 'arm64-new.*')" ] || fail "a work folder was left"; }
prefix=$root/target/wineprefix-arm64-play-crossarch

! run --archive "$tmp/one.tar.xz" || fail "installed without an engine"
grep -q '^error: Install the engine first' "$tmp/log" || fail "no word about the engine"
echo '{"version": "9.8.7"}' > "$root/target/engine/engine.json"
! TEST_MACOS=26.4 run --archive "$tmp/one.tar.xz" || fail "installed on macOS 26"
! run --archive "$tmp/one.tar.xz" --dmg "$tmp/old.dmg" || fail "an older toolkit was accepted"
grep -q '^error: .*beta 4 or newer' "$tmp/log" || fail "no word about the toolkit"
[ ! -e "$root/target/wine-arm64" ] || fail "a refusal left something"
clean

! run --archive "$tmp/broken.tar.xz" || fail "a broken first install was accepted"
[ ! -e "$root/target/wine-arm64" ] && [ ! -e "$root/target/metal-arm64" ] && [ ! -e "$prefix" ] || fail "a broken first install left something"
clean

run --archive "$tmp/one.tar.xz" || fail "first install"
lib=$root/target/wine-arm64/lib
[ "$(mark)" = one ] && [ "$(bridge)" = one ] && [ -d "$prefix" ] && [ -f "$root/winmac.toml" ] || fail "parts are missing"
[ -f "$lib/external/CrossArchitecture.framework/CrossArchitecture" ] && [ -f "$lib/external/libmetalirconverter.dylib" ] &&
    [ -f "$lib/wine/aarch64-unix/libcrossarchitecture.so" ] && [ -f "$lib/wine/aarch64-windows/libcrossarchitecture.dll" ] || fail "Apple's files are missing"
[ -x "$lib/wine/aarch64-unix/wine.app/Contents/MacOS/wine" ] || fail "the loader is missing"
grep -q '^STEP 5 5 ' "$tmp/log" || fail "no steps for the app"
clean

echo save > "$prefix/save"
! run --archive "$tmp/broken.tar.xz" || fail "a broken update was accepted"
[ "$(mark)" = one ] && [ "$(bridge)" = one ] && [ -f "$prefix/save" ] || fail "the old Wine did not come back"
grep -q '^error: .*Nothing was changed' "$tmp/log" || fail "no reason given"
clean
touch "$HOME/offline"
! run --archive "$tmp/two.tar.xz" || fail "installed without the loader"
rm "$HOME/offline"
[ "$(mark)" = one ] || fail "a missing loader changed something"
! run --archive "$tmp/other.tar.xz" || fail "another version was accepted"
grep -q 'v1.2.3' "$tmp/log" && [ "$(mark)" = one ] || fail "wrong version"
run --archive "$tmp/two.tar.xz" && [ "$(mark)" = two ] && [ -f "$prefix/save" ] || fail "an update of a ready-built one"
[ ! -e "$root/target/arm64-built-from-source" ] || fail "a ready-built one is not worth keeping"

rm "$root/target/wine-arm64/winmac-arm64.json"; echo mine > "$root/target/wine-arm64/mark"
! run --archive "$tmp/one.tar.xz" || fail "a Wine built here was replaced without being asked"
[ "$(mark)" = mine ] || fail "the Wine built here was touched"
cp "$root/tools/macos/winmac.sh" "$tmp/winmac.sh"
for signal in TERM HUP; do
    printf '#!/bin/sh\nkill -%s $PPID\nsleep 1\n' $signal > "$root/tools/macos/winmac.sh"
    ! run --archive "$tmp/one.tar.xz" --replace || fail "$signal was taken for success"
    [ "$(mark)" = mine ] && [ "$(bridge)" = two ] && [ -f "$prefix/save" ] || fail "$signal lost the Wine built here"
    clean
done
cp "$tmp/winmac.sh" "$root/tools/macos/winmac.sh"
run --archive "$tmp/one.tar.xz" --replace && [ "$(mark)" = one ] || fail "--replace"
[ "$(cat "$root/target/arm64-built-from-source/wine-arm64/mark")" = mine ] || fail "the Wine built here was not kept"
clean
echo "PASS install-arm64"
