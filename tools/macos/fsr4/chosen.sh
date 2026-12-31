#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# What tune.sh chose for this Mac, for the launch scripts:
#   sh chosen.sh RESULT.json RUNTIME_FOLDER WIDTHxHEIGHT
# Prints the value for WINMAC_FSR4_WAYS (nothing: leave it unset), and one line about the measurement to the error output. A result that is missing,
# broken, or from another chip or another version of the port says nothing, and FSR 4 computes as it does without one.
result=$1 root=$2 size=$3
[ -s "$result" ] || exit 0
get() { /usr/bin/plutil -extract "$1" raw -o - "$result" 2>/dev/null; }
runtime="$root/src/fsr41x/fsr411_runtime.h"
[ -f "$runtime" ] || runtime="$root/src/fsr411_runtime.h"
[ "$(get v)" = 1 ] && [ "$(get chip)" = "$(/usr/sbin/sysctl -n machdep.cpu.brand_string)" ] &&
    [ "$(get runtime)" = "$(/usr/bin/shasum -a 256 "$runtime" 2>/dev/null | cut -d ' ' -f 1)" ] || exit 0
key=use at=metalfx from='1280x720 to 1920x1080'
case "$size" in
    *[!0-9x]*|x*|*x|*x*x*) ;;
    *x*) if [ "${size%x*}" -gt 1920 ] || [ "${size#*x}" -gt 1080 ]; then key=use_above_1080 at=in_4k.metalfx from='2560x1440 to 3840x2160'; fi ;;
esac
use=$(get "$key") || exit 0
case "$use" in *[!a-z0-9_,]*) exit 0 ;; esac
fsr=$(get "$at.fsr4_ms") && mfx=$(get "$at.metalfx_ms") &&
    LC_ALL=C printf 'WinMac: FSR 4 on this chip: %.2f ms of GPU time a picture, MetalFX temporal %.2f ms (%s); ways: %s\n' "$fsr" "$mfx" "$from" "${use:-none}" >&2
printf '%s' "$use"
