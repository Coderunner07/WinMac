#!/bin/sh
# Not a test, but what some of them are built with: the Objective-C source inside metal-bridge.sh, and behind it a main of the
# test's own, which hands command words to the real submit and can look at what the bridge keeps.
#
#   with-bridge.sh OUTPUT < MAIN
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
out="$1"
trap 'rm -f "$out.m" "$out.h"' EXIT
script="$root/tools/macos/metal-bridge.sh"
sed -n "/^cat > \"\$out\/winmac-family.h\" <<'HEADER'\$/,/^HEADER\$/p" "$script" | sed '1d;$d' > "$out.h"
{ sed -n "/^cat > \"\$bridge_src\" <<'OBJC'\$/,/^OBJC\$/p" "$script" | sed '1d;$d'; cat; } > "$out.m"
/usr/bin/clang -arch arm64 -O1 -mmacosx-version-min=15.0 -fobjc-arc -Wall -Wno-unused-function -include "$out.h" \
    -iquote "$root/tools/metal/frame-replay" -iquote "$root/tools/metal/bridge" -I"$root" -DWM_USB_AUDIO_TRIAL \
    "$out.m" "$root/tools/metal/bridge/dualsense.m" -x objective-c "$root/tools/metal/bridge/redstone-none.h" -x none -o "$out" -framework Metal -framework MetalFX -framework QuartzCore \
    -framework Foundation -framework AppKit -framework CoreAudio -framework GameController -framework CoreHaptics \
    -framework IOKit -framework AudioToolbox
