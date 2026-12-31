#!/bin/sh
# The change to short speaker frames on a slow Bluetooth link is automatic on Apple family 10 (M5, M6), not on 7 to 9
# or an unknown GPU. Captures the launcher defaults without running Wine, with a stand-in for the GPU probe.
set -eu
cd "$(dirname "$0")/../../.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir -p "$dir/tools/macos" "$dir/target/metal"
cp tools/macos/play-main-mac.sh "$dir/tools/macos/"
cat > "$dir/tools/macos/winmac.sh" <<'STUB'
#!/bin/sh
echo "${WINMAC_DUALSENSE_BT_SHORT-unset}"
STUB
cat > "$dir/target/metal/gpu-family" <<'STUB'
#!/bin/sh
[ -n "$TEST_FAMILY" ] || exit 1
echo "$TEST_FAMILY"
STUB
chmod +x "$dir/tools/macos/winmac.sh" "$dir/target/metal/gpu-family"
launch() {
    family=$1; shift
    env -i PATH="$PATH" TEST_FAMILY="$family" WINMAC_GPU=metal RAYS=0 "$@" \
        sh "$dir/tools/macos/play-main-mac.sh" test.exe --console series-s
}
test "$(launch 1010)" = auto
for family in 1007 1008 1009 ''; do test "$(launch "$family")" = unset; done
for value in 0 1; do
    test "$(launch 1010 WINMAC_DUALSENSE_BT_SHORT=$value)" = $value
    test "$(launch 1009 WINMAC_DUALSENSE_BT_SHORT=$value)" = $value
done
echo "dualsense-bt-short-default: ok"
