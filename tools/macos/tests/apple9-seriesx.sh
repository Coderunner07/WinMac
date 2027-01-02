#!/bin/bash
# Verify the M4 Max / Apple family 9 Series X ray-tracing preset, family gating,
# and preservation of play-main-mac.sh macOS 26 / barrier / F10 guards (#484).
set -eu
cd "$(dirname "$0")/../../.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
mkdir -p "$root/tools/macos/sets" "$root/target/metal" "$root/bin"
cp tools/macos/repro-native.sh "$root/tools/macos/"
cp tools/macos/play-seriesx-rt.sh "$root/tools/macos/"
cp tools/macos/sets/m4max-seriesx.txt "$root/tools/macos/sets/"
cat > "$root/target/metal/gpu-family" <<'END'
#!/bin/sh
echo "$FAMILY"
END
chmod +x "$root/target/metal/gpu-family" "$root/tools/macos/play-seriesx-rt.sh"
cat > "$root/tools/macos/play-main-mac.sh" <<'END'
echo "${WINMAC_CONSOLE:-_} ${WINMAC_OUTPUT:-_} ${WINMAC_VIRTUAL_4K_UI:-_} ${WINMAC_UPSCALER:-_} ${WINMAC_UPSCALER_MODE:-_} ${WINMAC_METALFX_FG_HITCH_SKIP:-_} ${WINMAC_METAL_MTL4_COMPILER:-_} ${WINMAC_METAL_DIRECT_INDIRECT_COMPUTE:-_} ${WINMAC_METAL_SERIAL_COMPUTE:-_} ${WINMAC_METALFX_FG:-_} ${WINMAC_METAL_BOUNDS:-_} ${WINMAC_METAL_IR_FLAGS:-_} ${WINMAC_METAL_IR_YIELD:-_} ${RAYS:-_} $*"
END
launch() {
    env -i PATH="$PATH" "$@" bash "$root/tools/macos/repro-native.sh" test.exe
}
# Default launch without WINMAC_SET is untouched on every family.
for f in 1007 1008 1009 1010; do
    test "$(launch FAMILY=$f)" = '_ _ _ _ _ _ _ _ _ _ _ _ _ _ test.exe --console series-s'
done
# m4max-seriesx on Apple family 9 (M4/M3) and 10 (M5) sets Series X 1440p + Virtual 4K UI + MetalFX + FG hitch skip,
# applies bounds=0 and yield=0, and leaves MTL4_COMPILER / DIRECT_INDIRECT_COMPUTE / SERIAL_COMPUTE / METALFX_FG
# unset so play-main-mac.sh applies its macOS 26 (#484), barrier, and F10 guards.
for f in 1009 1010; do
    test "$(launch FAMILY=$f WINMAC_SET=m4max-seriesx)" = 'series-x 2560x1440 1 metalfx balanced 1 _ _ _ _ 0 _ 0 _ test.exe --console series-x'
done
# Apple families 7 and 8 (M1/M2) keep converter bounds checks, default IR flags, and yield unset even if the set is selected.
for f in 1007 1008; do
    test "$(launch FAMILY=$f WINMAC_SET=m4max-seriesx)" = 'series-x 2560x1440 1 metalfx balanced 1 _ _ _ _ _ _ _ _ test.exe --console series-x'
done
# Explicit caller overrides always win.
test "$(launch FAMILY=1009 WINMAC_SET=m4max-seriesx WINMAC_OUTPUT=1920x1080 WINMAC_METAL_BOUNDS=1 WINMAC_METAL_IR_YIELD=1)" = 'series-x 1920x1080 1 metalfx balanced 1 _ _ _ _ 1 _ 1 _ test.exe --console series-x'
# play-seriesx-rt.sh selects RAYS=1 and m4max-seriesx by default.
out=$(env -i PATH="$PATH" FAMILY=1009 sh "$root/tools/macos/play-seriesx-rt.sh" test.exe)
test "$out" = 'series-x 2560x1440 1 metalfx balanced 1 _ _ _ _ 0 _ 0 1 test.exe --console series-x'

# End-to-end check with real play-main-mac.sh and stub sw_vers / winmac.sh:
# verifies macOS 26 (#484) keeps MTL4_COMPILER=0, DIRECT_INDIRECT_COMPUTE=0,
# empty BARRIER_AFTER_PIPES falls back to SERIAL_COMPUTE=direct, and F10 FG is not forced explicit.
cp tools/macos/play-main-mac.sh "$root/tools/macos/"
cat > "$root/tools/macos/winmac.sh" <<'END'
#!/bin/sh
printf '%s %s %s %s %s %s %s\n' \
    "${WINMAC_CONSOLE-unset}" \
    "${WINMAC_OUTPUT-unset}" \
    "${WINMAC_METAL_MTL4_COMPILER-unset}" \
    "${WINMAC_METAL_DIRECT_INDIRECT_COMPUTE-unset}" \
    "${WINMAC_METAL_SERIAL_COMPUTE-unset}" \
    "${WINMAC_METALFX_FG-unset}" \
    "${WINMAC_METALFX_FG_EXPLICIT:-empty}"
END
cat > "$root/bin/sw_vers" <<'END'
#!/bin/sh
echo "$TEST_MACOS"
END
chmod +x "$root/tools/macos/winmac.sh" "$root/bin/sw_vers"
e2e() {
    env -i PATH="$root/bin:$PATH" RAYS=0 "$@" bash "$root/tools/macos/repro-native.sh" test.exe 2>/dev/null
}
test "$(e2e FAMILY=1009 TEST_MACOS=26.2 WINMAC_SET=m4max-seriesx)" = 'series-x 2560x1440 0 0 0 1 empty'
test "$(e2e FAMILY=1009 TEST_MACOS=27.2.1 WINMAC_SET=m4max-seriesx)" = 'series-x 2560x1440 1 0 0 1 empty'
test "$(e2e FAMILY=1009 TEST_MACOS=27.2.1 WINMAC_SET=m4max-seriesx WINMAC_METAL_BARRIER_AFTER_PIPES=)" = 'series-x 2560x1440 1 0 direct 1 empty'
test "$(e2e FAMILY=1009 TEST_MACOS=26.2 WINMAC_SET=m4max-seriesx WINMAC_METAL_MTL4_COMPILER=1 WINMAC_METALFX_FG=0)" = 'series-x 2560x1440 1 0 0 0 1'
# The reverb leaves AVX2 out on M2 and M5 only, unless the caller says otherwise. Newer chips report family 10 too.
mkdir -p "$root/bin"
printf '#!/bin/sh\necho "$CHIP"\n' > "$root/bin/sysctl"
chmod +x "$root/bin/sysctl"
PATH="$root/bin:$PATH"
echo 'echo "${WINMAC_AUDIO_AVX2:-_}"' > "$root/tools/macos/play-main-mac.sh"
for f in 1007 1008 1009; do test "$(launch FAMILY=$f CHIP='Apple M4')" = _; done
for chip in 'Apple M2' 'Apple M2 Max'; do test "$(launch FAMILY=1008 CHIP="$chip")" = 0; done
for chip in 'Apple M5' 'Apple M5 Pro'; do test "$(launch FAMILY=1010 CHIP="$chip")" = 0; done
for chip in 'Apple M6' 'Apple M7 Pro' ''; do test "$(launch FAMILY=1010 CHIP="$chip")" = _; done
test "$(launch FAMILY=1010 CHIP='Apple M5' WINMAC_AUDIO_AVX2=1)" = 1
echo "apple9-seriesx.sh: passed"
