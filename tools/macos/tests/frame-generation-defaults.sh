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
