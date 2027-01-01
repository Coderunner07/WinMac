#!/bin/sh
# Capture the launcher defaults without running Wine or changing settings.ini.
set -eu
cd "$(dirname "$0")/../../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir/tools/macos" "$dir/target/metal"
cp tools/macos/play-main-mac.sh "$dir/tools/macos/"
cat > "$dir/tools/macos/winmac.sh" <<'STUB'
#!/bin/sh
set -u
echo "$WINMAC_METALFX_FG/$WINMAC_METALFX_FG_EXPLICIT/$WINMAC_METALFX_FG_CLEAN/$WINMAC_METALFX_FG_CLEAN_EXPLICIT"
echo "${WINMAC_REDSTONE_ROOT:-}|${WINMAC_REDSTONE_NEURAL:-}" > "${RS_SAID:-/dev/null}"
echo "catch up $WINMAC_METALFX_FG_CATCH_UP" >&2
STUB
chmod +x "$dir/tools/macos/winmac.sh"
launch() {
    env -i PATH="$PATH" WINMAC_GPU=metal RAYS=0 "$@" sh "$dir/tools/macos/play-main-mac.sh" test.exe
}
test "$(launch)" = '1//1/'
test "$(launch WINMAC_METALFX_FG=0)" = '0/1/1/'
test "$(launch WINMAC_METALFX_FG_CLEAN=0)" = '1//0/1'
test "$(launch WINMAC_METALFX_FG=1 WINMAC_METALFX_FG_CLEAN=1)" = '1/1/1/1'
# AMD Redstone: chosen for a launch it beats the choice saved by F10; its folder is named whenever it is there, and the Neural Engine
# only from Apple family 9 on, under ARM64 Wine, with networks made for it.
redstone() { launch HOME="$dir/home" RS_SAID="$dir/said" "$@" > "$dir/fg" 2> "$dir/err"; cat "$dir/said"; }
root="$dir/home/Library/Application Support/WinMac/redstone"
test "$(redstone WINMAC_REDSTONE_FG=1)" = '|'
grep -q 'is not set up' "$dir/err"
test "$(cat "$dir/fg")" = '1/1/1/'
mkdir -p "$root/neural"
echo '{}' > "$root/redstone.json"
test "$(redstone)" = "$root|"
test "$(cat "$dir/fg")" = '1//1/'
test "$(redstone WINMAC_REDSTONE_FG=1 WINMAC_WINE_ARM64=1)" = "$root|" # no GPU family known here
# With a GPU family: allowed whether or not Redstone was chosen, for F10 can choose it later. Only from family 9, under ARM64 Wine.
mkdir -p "$dir/a/b" "$dir/target/metal"
cp "$dir/play-main-mac.sh" "$dir/winmac.sh" "$dir/a/b/"
mkdir -p "$dir/a/b/../../target/metal"
family() { printf '#!/bin/sh\necho %s\n' "$1" > "$dir/target/metal/gpu-family"; chmod +x "$dir/target/metal/gpu-family"; }
placed() { env -i PATH="$PATH" WINMAC_GPU=metal RAYS=0 HOME="$dir/home" RS_SAID="$dir/said" "$@" sh "$dir/a/b/play-main-mac.sh" test.exe > /dev/null 2>&1; cat "$dir/said"; }
family 1010
test "$(placed WINMAC_WINE_ARM64=1)" = "$root|1"
test "$(placed WINMAC_WINE_ARM64=1 WINMAC_REDSTONE_FG=1)" = "$root|1"
test "$(placed WINMAC_WINE_ARM64=1 WINMAC_REDSTONE_NEURAL=0)" = "$root|0"
test "$(placed)" = "$root|"
family 1009
test "$(placed WINMAC_WINE_ARM64=1)" = "$root|1"
family 1008
test "$(placed WINMAC_WINE_ARM64=1 WINMAC_REDSTONE_FG=1)" = "$root|"
rmdir "$root/neural"
family 1010
test "$(placed WINMAC_WINE_ARM64=1)" = "$root|"
# Leaving a made picture out was measured on Apple family 10 only: on there, off elsewhere, and the player's choice wins.
catch_up() {
    family=$1; shift
    printf '#!/bin/sh\necho %s\n' "$family" > "$dir/target/metal/gpu-family"
    chmod +x "$dir/target/metal/gpu-family"
    launch "$@" 2>&1 >/dev/null | sed -n 's/^catch up //p'
}
test "$(catch_up 1010)" = 1
test "$(catch_up 1009)" = 0
test "$(catch_up 1007)" = 0
test "$(catch_up 1010 WINMAC_METALFX_FG_CATCH_UP=0)" = 0
test "$(catch_up 1009 WINMAC_METALFX_FG_CATCH_UP=1)" = 1
