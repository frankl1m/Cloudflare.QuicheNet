#!/bin/bash
# Builds libquiche_bindgen.so for Android with the NDK installed by setup.sh.
#
# Usage: scripts/android/build.sh [abi...]
#   abi: arm64-v8a, armeabi-v7a, x86, x86_64 (default: all four)
#
# Sources are copied to $WORK (default ~/quichenet-build-android) so the build
# doesn't overwrite the generated bindings in the repository. Each library goes
# to $OUT/<rid>/native/libquiche_bindgen.so, with the .NET runtime identifier
# (android-arm64, android-arm, android-x86, android-x64); OUT defaults to
# $WORK/runtimes. The struct layouts that bindgen computed for each target
# (quiche_send_info, quiche_path_stats) are kept in $WORK/layout-<abi>.rs.
set -euo pipefail
# No grep -q after a pipe: it exits at the first match, and pipefail can then report no match.
. "$HOME/.cargo/env"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$(cd "$SCRIPT_DIR/../.." && pwd)"
WORK="${WORK:-$HOME/quichenet-build-android}"
OUT="${OUT:-$WORK/runtimes}"
API="${API:-21}"   # the minimum API level of .NET for Android
export ANDROID_NDK_HOME="${ANDROID_NDK_HOME:-/opt/android-ndk}"
LLVM="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64"
SYSROOT="$LLVM/sysroot"

ABIS=("$@")
[ ${#ABIS[@]} -eq 0 ] && ABIS=(arm64-v8a armeabi-v7a x86 x86_64)

triple_of() {
    case "$1" in
        arm64-v8a)   echo aarch64-linux-android ;;
        armeabi-v7a) echo armv7-linux-androideabi ;;
        x86)         echo i686-linux-android ;;
        x86_64)      echo x86_64-linux-android ;;
        *) echo "Unknown ABI: $1" >&2; exit 2 ;;
    esac
}
# The clang triple and the sysroot include directory, where they differ from Rust's.
clang_triple_of() {
    case "$1" in
        armv7-linux-androideabi) echo armv7a-linux-androideabi ;;
        *) echo "$1" ;;
    esac
}
include_of() {
    case "$1" in
        armv7-linux-androideabi) echo arm-linux-androideabi ;;
        *) echo "$1" ;;
    esac
}
rid_of() {
    case "$1" in
        arm64-v8a)   echo android-arm64 ;;
        armeabi-v7a) echo android-arm ;;
        x86)         echo android-x86 ;;
        x86_64)      echo android-x64 ;;
    esac
}

if ! grep -q 'quiche_config_set_initial_rtt' "$SRC/quiche-bindgen/include/quiche.h"; then
    echo "quiche-bindgen/include/quiche.h does not declare quiche_config_set_initial_rtt" >&2
    exit 1
fi

echo "=== sync sources to $WORK"
mkdir -p "$WORK/Cloudflare.QuicheNet"
rsync -a --delete --exclude /target --exclude .git "$SRC/quiche/" "$WORK/quiche/"
rsync -a --delete --exclude /target --exclude /src/quiche.rs --exclude /src/quiche_ffi.rs \
    "$SRC/quiche-bindgen/" "$WORK/quiche-bindgen/"

cd "$WORK/quiche-bindgen"

for abi in "${ABIS[@]}"; do
    triple="$(triple_of "$abi")"
    rid="$(rid_of "$abi")"
    lib="target/$triple/release/libquiche_bindgen.so"

    echo "=== build $abi ($triple, API $API)"
    # bindgen (ours and boring-sys's) parses the NDK headers, so the layout
    # checks it emits are the target's, not the host's. cargo-ndk sets
    # BINDGEN_EXTRA_CLANG_ARGS_<triple with underscores> without a --target, and
    # the headers of r30 reject a triple without the API level; bindgen looks up
    # the variable with dashes first, so this one wins. src/quiche.rs is shared
    # by all targets: removing it makes build.rs write this target's.
    # cargo only reruns build.rs when the header changes.
    rm -f src/quiche.rs
    touch include/quiche.h
    # BoringSSL 5 needs the C++ runtime: link it in, apps don't ship libc++_shared.so.
    # From a directory of its own, as the NDK's also has a static libc.
    cxx_libs="$WORK/cxx-$abi"
    mkdir -p "$cxx_libs"
    cp "$SYSROOT/usr/lib/$(include_of "$triple")/"libc++{_static,abi}.a "$cxx_libs/"
    # The 32-bit libraries also load on Android 4.1 (API 16): compat16.c has what its libc lacks.
    compat=""
    if [ "$rid" = android-arm ] || [ "$rid" = android-x86 ]; then
        "$LLVM/bin/clang" "--target=$(clang_triple_of "$triple")$API" -Os -fPIC -fno-builtin -ffunction-sections -Wall -Werror \
            -c "$SCRIPT_DIR/compat16.c" -o "$cxx_libs/compat16.o"
        compat="-C link-arg=$cxx_libs/compat16.o"
        touch src/lib.rs   # cargo doesn't track the object
    fi
    env "BINDGEN_EXTRA_CLANG_ARGS_$triple=--target=$(clang_triple_of "$triple")$API --sysroot=$SYSROOT -I$SYSROOT/usr/include/$(include_of "$triple")" \
        BORING_BSSL_RUST_CPPLIB=static=c++_static \
        RUSTFLAGS="-L native=$cxx_libs -l static=c++abi $compat" \
        cargo ndk -t "$abi" -P "$API" build --release
    # With or without rustfmt: as one line, pick each check.
    tr '\n' ' ' < src/quiche.rs | grep -oE '"(Size of |Alignment of |Offset of field: )(quiche_send_info|quiche_path_stats|quiche_stats|timespec|sockaddr_storage)[^"]*"\] *\[[^]]*- *[0-9]+usize' > "$WORK/layout-$abi.rs"

    "$LLVM/bin/llvm-strip" --strip-unneeded "$lib"

    echo "--- verify $abi"
    file -b "$lib"
    exports="$("$LLVM/bin/llvm-nm" -D --defined-only "$lib" | grep -c ' T _quiche_')"
    echo "exports: $exports with the _quiche_ prefix"
    "$LLVM/bin/llvm-nm" -D --defined-only "$lib" \
        | grep -E ' T _quiche_(config_set_initial_rtt|conn_set_brutal_rate|conn_export_keying_material)$'
    needed="$("$LLVM/bin/llvm-readelf" -d "$lib" | awk '/NEEDED/ {gsub(/[\[\]]/, "", $NF); print $NF}' | tr '\n' ' ')"
    echo "NEEDED: $needed"
    if echo "$needed" | grep 'c++_shared' >/dev/null; then
        echo "error: $abi needs libc++_shared.so, which apps don't ship by default" >&2
        exit 1
    fi
    if "$LLVM/bin/llvm-nm" -D --undefined-only "$lib" | grep '__ndk1' >/dev/null; then
        echo "error: $abi has unresolved libc++ symbols:" >&2
        "$LLVM/bin/llvm-nm" -D --undefined-only "$lib" | grep '__ndk1' | head >&2
        exit 1
    fi
    echo "LOAD alignment: $("$LLVM/bin/llvm-readelf" -lW "$lib" | awk '$1 == "LOAD" {print $NF}' | sort -u | tr '\n' ' ')"

    # What the dynamic linker of old API levels needs: DT_HASH (DT_GNU_HASH alone is API 23+),
    # no packed relocations (RELR is API 28+, Android's APS2 API 23+), no ELF TLS (API 29+), and
    # every strong symbol it imports present in the libraries of API $API (weak ones, like
    # BoringSSL's getrandom, resolve to null and fall back).
    dynamic="$("$LLVM/bin/llvm-readelf" -d "$lib")"
    old_api_errors=""
    echo "$dynamic" | grep '(HASH)' >/dev/null || old_api_errors+=" no-DT_HASH"
    echo "$dynamic" | grep -E '\((RELR|ANDROID_REL|ANDROID_RELA)\)' >/dev/null && old_api_errors+=" packed-relocations"
    "$LLVM/bin/llvm-readelf" -lW "$lib" | grep ' TLS ' >/dev/null && old_api_errors+=" PT_TLS"
    api_libs="$SYSROOT/usr/lib/$(include_of "$triple")/$API"
    api_symbols="$(for l in libc.so libm.so libdl.so liblog.so; do
        [ -f "$api_libs/$l" ] && "$LLVM/bin/llvm-nm" -D --defined-only "$api_libs/$l" | awk '{print $3}' | sed 's/@.*//'
    done | sort -u)"
    while read -r bind name; do
        [ "$bind" = GLOBAL ] || continue
        echo "$api_symbols" | grep -x "$name" >/dev/null || old_api_errors+=" $name"
    done < <("$LLVM/bin/llvm-readelf" --dyn-syms -W "$lib" | awk '$7 == "UND" && $8 != "" {sub(/@.*/, "", $8); print $5, $8}')
    loads_on="$API"
    if [ -n "$compat" ]; then
        # The NDK has no API 16 stubs: api16-imports.txt lists the imports found in the libraries of
        # Google's Android 4.1 images, ARM and x86. Add a new one only after finding it there.
        loads_on=16
        while read -r name; do
            grep -qxE "$name( $rid)?" "$SCRIPT_DIR/api16-imports.txt" || old_api_errors+=" $name(not-in-api16-imports.txt)"
        done < <("$LLVM/bin/llvm-readelf" --dyn-syms -W "$lib" | awk '$7 == "UND" && $8 != "" && $5 == "GLOBAL" {sub(/@.*/, "", $8); print $8}')
    fi
    if [ -n "$old_api_errors" ]; then
        echo "error: $abi would not load on API $loads_on:$old_api_errors" >&2
        exit 1
    fi
    echo "loads on API $loads_on: DT_HASH, no packed relocations, no ELF TLS, imports present"
    echo "layout:"
    sed -E 's/^"([^"]+)".*- *([0-9]+)usize$/  \1 = \2/' "$WORK/layout-$abi.rs"

    mkdir -p "$OUT/$rid/native"
    cp "$lib" "$OUT/$rid/native/libquiche_bindgen.so"
done

echo "=== copied to $OUT"
for abi in "${ABIS[@]}"; do
    sha256sum "$OUT/$(rid_of "$abi")/native/libquiche_bindgen.so"
done
echo "=== done"
