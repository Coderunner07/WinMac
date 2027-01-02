#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-or-later
# Sets up AMD Redstone, a second maker of generated frames for WinMac (tools/macos/redstone/README.md):
#   sh tools/macos/redstone/install.sh
# It fetches one file of AMD's FidelityFX SDK, takes the model and the programs out of it, converts them for Metal on this Mac, tests the result on the graphics chip and deletes the
# file again. It asks before it fetches anything. The result is in ~/Library/Application Support/WinMac/redstone (WINMAC_REDSTONE_ROOT names another folder). Safe to run again:
# what is there and good stays, and nothing changes until every step is done.
#   install.sh --neural 2304x1440     both networks for the Neural Engine too, for one output size, with a test
#   install.sh --check                0 ready, 1 missing, 3 made by another version, 4 incomplete or not tested here
#   install.sh --neural-ready SIZE    0 good for this chip and this macOS, 1 has to be made, 2 the test failed here
#   install.sh --remove               deletes the folder again
#   install.sh --help                 the rest
# Needs macOS 26 or newer on Apple silicon and the Xcode command line tools (they bring Python 3 and clang++).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
xcode-select -p >/dev/null 2>&1 || { echo "redstone: the Xcode command line tools are missing: xcode-select --install" >&2; exit 1; }
exec /usr/bin/python3 -I -B "$here/setup.py" "$@"
