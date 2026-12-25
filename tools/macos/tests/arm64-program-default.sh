#!/bin/sh
# Which winmac.exe winmac.sh builds under ARM64 Wine, for each translator and set of tools, without running Wine or Cargo.
set -eu
root="$(cd "$(dirname "$0")/../../.." && pwd)"
fixture="$(mktemp -d "${TMPDIR:-/tmp}/winmac-program.XXXXXX")"
trap 'rm -rf "$fixture"' EXIT
wine="$fixture/target/wine-arm64"; app="$wine/lib/wine/aarch64-unix/wine.app/Contents/MacOS"
mkdir -p "$fixture/tools/macos" "$fixture/bin" "$fixture/home" "$fixture/sdk/crt/lib/arm64ec" "$wine/bin" "$app" \
    "$wine/lib/external/D3DMetal.framework" "$wine/lib/wine/aarch64-windows" "$fixture/rust/lib/rustlib"
sed '/^export PATH=.*rustup\/bin:/d' "$root/tools/macos/winmac.sh" > "$fixture/tools/macos/winmac.sh"
touch "$fixture/sdk/crt/lib/arm64ec/msvcrt.lib"
printf '#!/bin/sh\nexit 0\n' | tee "$wine/bin/wine" "$app/wine" "$fixture/bin/codesign" > /dev/null
printf '#!/bin/sh\necho "Mach-O 64-bit executable arm64"\n' > "$fixture/bin/file"
printf '#!/bin/sh\necho "%s"\n' "$fixture/rust" > "$fixture/bin/rustc"
cat > "$fixture/bin/cargo" <<'CARGO'
#!/bin/sh
[ "$1" = metadata ] && { printf '%s\n' '{"target_directory":"target"}'; exit 0; }
while [ $# -gt 0 ]; do [ "$1" = --target ] && printf '%s\n' "$2" > "$BUILT"; shift; done
CARGO
chmod +x "$wine/bin/wine" "$app/wine" "$fixture/bin/"*

# check <what> <expected target> <says the stutter line: yes|no> [NAME=value ...]
check() {
    what=$1 want=$2 says=$3; shift 3
    rm -f "$fixture/built"
    out=$(env -u WINMAC_ARM64EC -u WINMAC_ARM64_TRANSLATOR HOME="$fixture/home" PATH="$fixture/bin:/usr/bin:/bin" BUILT="$fixture/built" \
        WINE= WINMAC_WINE_ARM64=1 WINMAC_GPU= WINMAC_SET= WINMAC_SAVES_FOLDER=0 WINMAC_ARM64EC_SDK="$fixture/sdk" \
        MINGW_PREFIX="$fixture/mingw" "$@" sh "$fixture/tools/macos/winmac.sh" --version 2>&1) || { echo "$what: $out" >&2; exit 1; }
    got=$(cat "$fixture/built")
    [ "$got" = "$want" ] || { echo "$what: built $got, expected $want" >&2; exit 1; }
    said=no; case "$out" in *'sound can stutter'*) said=yes ;; esac
    [ "$said" = "$says" ] || { echo "$what: stutter line $said, expected $says" >&2; exit 1; }
}
x86=x86_64-pc-windows-gnullvm ec=arm64ec-pc-windows-msvc
crossarch="$wine/lib/wine/aarch64-windows/libcrossarchitecture.dll"
mkdir -p "$fixture/rust/lib/rustlib/$ec" "$fixture/rust/lib/rustlib/$x86" "$fixture/mingw"
check "FEX only" $ec no
touch "$crossarch"
check "CrossArchitecture" $x86 no
check "CrossArchitecture by name" $x86 no WINMAC_ARM64_TRANSLATOR=crossarch
check "FEX by name" $ec no WINMAC_ARM64_TRANSLATOR=fex
check "ARM64EC asked for" $ec no WINMAC_ARM64EC=1
check "x86-64 asked for with FEX" $x86 no WINMAC_ARM64EC=0 WINMAC_ARM64_TRANSLATOR=fex
rmdir "$fixture/mingw"
check "older setup, no mingw-w64" $ec yes
mkdir "$fixture/mingw"; rmdir "$fixture/rust/lib/rustlib/$x86"
check "older setup, no Rust target" $ec yes
rmdir "$fixture/rust/lib/rustlib/$ec"
check "no ARM64EC target" $x86 no
echo "arm64-program-default.sh: passed"
