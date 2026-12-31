#!/bin/sh
# AMD Redstone makes the generated frames by default on Apple family 9 and later under native ARM64 Wine, once its networks passed their test for
# the output size; everywhere else MetalFX does. Whoever named a maker gets it, and a choice saved with F10 is left alone. Runs the launcher
# without Wine, with a stand-in GPU probe and stand-ins for AMD's files.
set -eu
cd "$(dirname "$0")/../../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir/tools/macos" "$dir/target/metal" "$dir/red/neural/2304x1440" "$dir/red/neural/1920x1080" "$dir/red/neural/2560x1440"
cp tools/macos/play-main-mac.sh tools/macos/rays.sh "$dir/tools/macos/"
cat > "$dir/tools/macos/winmac.sh" <<'STUB'
#!/bin/sh
echo "${WINMAC_METALFX_FG-u} ${WINMAC_REDSTONE_FG-u} ${WINMAC_REDSTONE_NEURAL-u} ${WINMAC_METALFX_FG_EXPLICIT:-no}"
STUB
cat > "$dir/target/metal/gpu-family" <<'STUB'
#!/bin/sh
[ -n "$TEST_FAMILY" ] || exit 1
echo "$TEST_FAMILY"
STUB
chmod +x "$dir/tools/macos/winmac.sh" "$dir/target/metal/gpu-family"
echo '{"tested": {"ok": true}}' > "$dir/red/redstone.json"
echo '{"tested": {"ok": true, "ms": 6.3}}' > "$dir/red/neural/2304x1440/redstone.json"
echo '{"tested": {"ok": true}}' > "$dir/red/neural/1920x1080/redstone.json"
echo '{"tested": {"ok": false}}' > "$dir/red/neural/2560x1440/redstone.json"
want() { # what, family, then the environment: MetalFX's switch, Redstone's, the Neural Engine's, whether the caller chose
    want=$1 family=$2; shift 2
    got=$(env -i PATH="$PATH" TEST_FAMILY="$family" WINMAC_GPU=metal WINMAC_REDSTONE_ROOT="$dir/red" "$@" sh "$dir/tools/macos/play-main-mac.sh" test.exe --console series-s 2>/dev/null)
    [ "$got" = "$want" ] || { echo "redstone-default: $family $*: $got, not $want" >&2; exit 1; }
}
arm=WINMAC_WINE_ARM64=1
for family in 1009 1010 1011; do
    want "1 1 1 no" "$family" $arm WINMAC_OUTPUT=2304x1440
    want "1 1 1 no" "$family" $arm                               # 1920x1080
    want "1 u u no" "$family" WINMAC_OUTPUT=2304x1440            # Rosetta
    want "1 u 1 no" "$family" $arm WINMAC_OUTPUT=2560x1440       # its test failed
    want "1 u 1 no" "$family" $arm WINMAC_OUTPUT=1728x1080       # not prepared
    want "1 u 0 no" "$family" $arm WINMAC_REDSTONE_NEURAL=0
    want "1 u 1 1" "$family" $arm WINMAC_METALFX_FG=1            # MetalFX by name
    want "0 u 1 1" "$family" $arm WINMAC_METALFX_FG=0
    want "1 0 1 1" "$family" $arm WINMAC_REDSTONE_FG=0
    want "1 1 1 1" "$family" $arm WINMAC_REDSTONE_FG=1 WINMAC_OUTPUT=1728x1080
done
for family in 1007 1008 ''; do want "1 u u no" "$family" $arm; want "1 1 u 1" "$family" $arm WINMAC_REDSTONE_FG=1; done
rm "$dir/red/redstone.json"
want "1 u u no" 1010 $arm                                        # not installed
echo "redstone-default: ok"
