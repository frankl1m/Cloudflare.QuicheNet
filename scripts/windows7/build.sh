#!/bin/bash
# Builds quiche_bindgen.dll for Windows 7 SP1 / Server 2008 R2 to 8.1 / Server 2012 R2.
#
# Usage, from Git Bash on Windows: scripts/windows7/build.sh [win7-x64] [win7-x86] [winxp-x86]
#
# winxp-x86 is for Windows XP SP3 / Server 2003 / Vista. It links YY-Thunks, which supplies the
# functions XP lacks and makes thread-local storage work in a DLL loaded at run time.
# It needs a processor with SSE2.
#
# The regular DLL imports ProcessPrng and WaitOnAddress, which older Windows lacks.
# This one uses Rust's *-win7-windows-msvc targets (tier 3: nightly + build-std) and
# a patched boring-sys. Output goes to $OUT/<target> (default entrega-quiche/<target>).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(cd "$HERE/../.." && pwd)"
WORK="${WORK:-/c/qn-win7}" # short: BoringSSL's build exceeds MAX_PATH in deep directories
OUT="${OUT:-$SRC/entrega-quiche}"
TARGETS=("$@")
[ ${#TARGETS[@]} -eq 0 ] && TARGETS=(win7-x64 win7-x86 winxp-x86)

YY_VERSION=v1.2.3
YY_SHA256=4dc68ec8784e0afed7284e4393aec672873608161c3a5ae52faf618875d95b81

rustup component add rust-src --toolchain nightly
rm -rf "$WORK/src"
mkdir -p "$WORK/src/Cloudflare.QuicheNet"
tar -C "$SRC" -cf - --exclude=target --exclude=.git quiche quiche-bindgen | tar -C "$WORK/src" -xf -

cd "$WORK/src/quiche-bindgen"
cargo fetch --locked
version="$(cargo metadata --locked --format-version 1 | grep -oE '"name":"boring-sys","version":"[^"]+"' | head -1 | cut -d'"' -f8)"
cp -r "$(ls -d "${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/boring-sys-"$version" | head -1)" ../boring-sys
patch -d ../boring-sys -p1 < "$HERE/boring-sys-rand.patch"
printf '\n[patch.crates-io]\nboring-sys = { path = "../boring-sys" }\n' >> Cargo.toml

STATIC_CRT='-C target-feature=+crt-static'
export CARGO_PROFILE_RELEASE_DEBUG=0 CARGO_PROFILE_RELEASE_STRIP=debuginfo
for target in "${TARGETS[@]}"; do
    export RUSTFLAGS="$STATIC_CRT" CARGO_TARGET_DIR="$(cygpath -m "$WORK/target")"
    case "$target" in
        win7-x64) triple=x86_64-win7-windows-msvc ;;
        win7-x86) triple=i686-win7-windows-msvc ;;
        winxp-x86)
            triple=i686-win7-windows-msvc
            zip="$WORK/yy-thunks-$YY_VERSION.zip"
            [ -f "$zip" ] || curl -fsSL -o "$zip" \
                "https://github.com/Chuyu-Team/YY-Thunks/releases/download/$YY_VERSION/YY-Thunks-Objs.zip"
            echo "$YY_SHA256  $zip" | sha256sum -c -
            unzip -qo "$zip" objs/x86/YY_Thunks_for_WinXP.obj -d "$WORK/yy-thunks"
            RUSTFLAGS+=" -C link-arg=$(cygpath -m "$WORK/yy-thunks/objs/x86/YY_Thunks_for_WinXP.obj")"
            RUSTFLAGS+=' -C link-arg=/SUBSYSTEM:WINDOWS,5.01 -C link-arg=/ENTRY:DllMainCRTStartupForYY_Thunks'
            RUSTFLAGS+=' -C link-arg=/ALTERNATENAME:_YY_ThunksOriginalDllMainCRTStartup@12=__DllMainCRTStartup@12'
            CARGO_TARGET_DIR+=-xp # the flags differ from win7-x86, which shares the triple
            ;;
        *) echo "Unknown target: $target" >&2; exit 2 ;;
    esac
    # src/quiche.rs is shared by all targets; cargo only reruns build.rs when the header changes.
    rm -f src/quiche.rs
    touch include/quiche.h
    cargo +nightly build -Zbuild-std=std,panic_abort --release --target "$triple"
    lib="$CARGO_TARGET_DIR/$triple/release/quiche_bindgen.dll"
    # Names that only exist from Windows 8 or 10 on must not be in the import table.
    if objdump -p "$lib" | sed -n '/Import Tables/,/Export Tables/p' \
        | grep -E 'ProcessPrng|WaitOnAddress|WakeByAddress|GetSystemTimePreciseAsFileTime|api-ms-win-core-synch'; then
        echo "error: $target imports functions that Windows 7 lacks" >&2
        exit 1
    fi
    mkdir -p "$OUT/$target"
    cp "$lib" "$OUT/$target/"
    sha256sum "$OUT/$target/quiche_bindgen.dll"
done
