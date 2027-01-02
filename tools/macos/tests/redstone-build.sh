#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# What tools/macos/metal-bridge.sh builds for AMD Redstone: its own lines, for both kinds of bridge, on a Mac that can build it and on one that cannot. No GPU, and the bridge itself is not built.
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
work="$(mktemp -d "${TMPDIR:-/tmp}/winmac-redstone-build.XXXXXX")"
trap 'rm -rf "$work"' EXIT
sed -n '/^# AMD.s frame generation beside Apple.s/,/^# The launcher needs the same family/p' "$root/tools/macos/metal-bridge.sh" > "$work/lines"
[ "$(wc -l < "$work/lines")" -gt 20 ] || { echo "redstone-build: the lines are not in metal-bridge.sh" >&2; exit 1; }
# build NAME ARCH FOLDER_WITH_TOOLS: the lines as the script runs them
build() {
    mkdir -p "$work/$1/unix" "$work/$1/tmp"
    touch "$work/$1/unix/redstone-engine.dylib"                 # of an older bridge
    {
        echo 'set -e; set --'
        echo "clang_arch=$2 out='$work/$1' unix_dir=unix tmp_dir='$work/$1/tmp' bridge='$3/metal/bridge'"
        cat "$work/lines"
        echo 'printf "%s\n" "$@" > "$out/arguments"'
    } > "$3/macos/lines-$1.sh"
    sh "$3/macos/lines-$1.sh" 2> "$work/$1/said" || { cat "$work/$1/said"; echo "redstone-build: $1 stopped" >&2; exit 1; }
}
no() { echo "redstone-build: $1" >&2; exit 1; }
tools() { mkdir -p "$work/$1/macos/redstone" "$work/$1/metal/bridge"; cp "$root"/tools/metal/bridge/redstone*.h "$work/$1/metal/bridge/"; cp "$root/tools/macos/redstone/engine.sh" "$work/$1/macos/redstone/"; }
functions() { nm -gU "$1" | sed -n 's/.* T _\(redstone_[a-z_]*\)$/\1/p' | sort; }

tools whole
build arm arm64 "$work/whole"
build intel x86_64 "$work/whole"
for n in arm intel; do
    [ ! -s "$work/$n/said" ] || { cat "$work/$n/said"; no "$n: nothing was to be said"; }
    grep -qx "$work/$n/tmp/redstone.o" "$work/$n/arguments" || no "$n: the bridge does not get the library"
    [ "$(functions "$work/$n/tmp/redstone.o")" = "$(functions "$work/$n/tmp/redstone-none.o")" ] || no "$n: with and without Redstone there are other functions"
    for f in $(sed -n 's/^[a-z].*[ *]\(redstone_[a-z_]*\)(.*[;,]$/\1/p' "$root/tools/metal/bridge/redstone.h" | sort -u); do
        case "$f" in redstone_neural_asked) continue ;; esac
        functions "$work/$n/tmp/redstone.o" | grep -qx "$f" || no "$n: $f is not there"
    done
done
file "$work/arm/unix/redstone-engine.dylib" | grep -q 'arm64' || no "no library for the Neural Engine"
[ ! -e "$work/intel/unix/redstone-engine.dylib" ] || no "a library for the Neural Engine that Rosetta cannot use"
[ -z "$(otool -L "$work/arm/unix/redstone-engine.dylib" | grep '/Users/' || true)" ] || no "the library names a folder of this Mac"

# A Mac whose tools do not know something in it: one line, and a bridge without it.
tools poor
echo '#error "an older SDK"' >> "$work/poor/metal/bridge/redstone-net.h"
build none arm64 "$work/poor"
grep -qx "$work/none/tmp/redstone-none.o" "$work/none/arguments" || no "the bridge does not go without Redstone"
[ "$(wc -l < "$work/none/said")" -eq 1 ] && grep -q '^AMD Redstone is not in this bridge.*an older SDK' "$work/none/said" || { cat "$work/none/said"; no "one line has to say why"; }
[ ! -e "$work/none/unix/redstone-engine.dylib" ] || no "an old library for the Neural Engine was left"
# And one that only lacks the Neural Engine's side
tools half
echo '#error "no Core ML"' >> "$work/half/metal/bridge/redstone-neural.h"
build chip arm64 "$work/half"
grep -qx "$work/chip/tmp/redstone.o" "$work/chip/arguments" || no "without the Neural Engine Redstone is gone as well"
[ "$(wc -l < "$work/chip/said")" -eq 1 ] && grep -q '^AMD Redstone computes on the graphics chip alone.*no Core ML' "$work/chip/said" || { cat "$work/chip/said"; no "one line has to say why"; }
[ ! -e "$work/chip/unix/redstone-engine.dylib" ] || no "an old library for the Neural Engine was left"
echo 'redstone-build: ok'
