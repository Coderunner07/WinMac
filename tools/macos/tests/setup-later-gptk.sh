#!/bin/bash
# WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
# setup.sh without the Game Porting Toolkit: it stops by default, and WINMAC_LATER_GPTK=1 goes on and asks at the end.
# Runs only the toolkit step and the closing text, with stand-ins for what they call. Nothing is built or mounted.
set -euo pipefail
cd "$(dirname "$0")/../../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/home/Downloads" "$work/wine/lib"
{
    cat <<'STUBS'
set -eu
say() { print -r -- "$*"; }
die() { print -r -- "died: $*"; exit 1; }
hdiutil() { [[ $1 != attach ]] || print -r -- "mount"; return 1; }
STUBS
    sed -n '/^# 6\. /,/^# 7\. /p' setup.sh
    echo 'print -r -- "build gpu=${WINMAC_GPU:-unset}"'
    sed -n '/^# Leave the running app intact/,$p' setup.sh
} > "$work/steps"
run() {
    status=0
    out=$(env -u GPTK_DMG -u WINMAC_GPU HOME="$work/home" WINE_DIR="$work/wine" WINMAC_SKIP_LAUNCHER_BUILD=1 "$@" \
        /bin/zsh -f "$work/steps" 2>&1) || status=$?
}
has() { grep -qF -- "$1" <<< "$out" || { echo "missing: $1"; echo "$out"; exit 1; }; }
lacks() { ! grep -qF -- "$1" <<< "$out" || { echo "unexpected: $1"; echo "$out"; exit 1; }; }

run A=1
[[ $status == 1 ]]; has "One manual step is left."; lacks "build gpu"

run WINMAC_LATER_GPTK=1
[[ $status == 0 ]]; has "build gpu=metal"; has "One manual step is left."; lacks "Setup finished."

# A named file that is not there is a mistake to report, not a toolkit to wait for.
run WINMAC_LATER_GPTK=1 GPTK_DMG="$work/none.dmg"
[[ $status == 1 ]]; lacks "build gpu"

# A toolkit in Downloads is used although the switch is on.
touch "$work/home/Downloads/Game_Porting_Toolkit_4.dmg"
run WINMAC_LATER_GPTK=1
[[ $status == 1 ]]; has "mount"; lacks "build gpu"

mkdir -p "$work/wine/lib/external/D3DMetal.framework"
run WINMAC_LATER_GPTK=1
[[ $status == 0 ]]; has "D3DMetal already added"; has "build gpu=unset"; has "Setup finished."; lacks "manual step"
echo "PASS setup-later-gptk"
