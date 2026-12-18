#!/bin/bash
# Installs the toolchain to build quiche-bindgen for Linux (glibc and musl) on Debian 12.
# Run as root.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

apt-get update
apt-get install -y --no-install-recommends \
    ca-certificates curl git rsync file binutils \
    build-essential cmake ninja-build perl golang pkg-config \
    clang libclang-dev xz-utils

ZIG=0.15.2
if [ "$(zig version 2>/dev/null)" != "$ZIG" ]; then
    curl --proto '=https' -fsSLo /tmp/zig.tar.xz "https://ziglang.org/download/$ZIG/zig-x86_64-linux-$ZIG.tar.xz"
    echo "02aa270f183da276e5b5920b1dac44a63f1a49e55050ebde3aecc9eb82f93239  /tmp/zig.tar.xz" | sha256sum -c
    mkdir -p /opt/zig
    tar xf /tmp/zig.tar.xz -C /opt/zig --strip-components=1
    rm /tmp/zig.tar.xz
    ln -sf /opt/zig/zig /usr/local/bin/zig
fi

if [ ! -x "$HOME/.cargo/bin/rustup" ]; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain stable
fi
. "$HOME/.cargo/env"
# boring-sys 5 looks for names in the bindings as rustfmt writes them.
rustup component add rustfmt
rustup target add {x86_64,aarch64,i686}-unknown-linux-gnu armv7-unknown-linux-gnueabihf \
    {x86_64,aarch64}-unknown-linux-musl
command -v cargo-zigbuild >/dev/null || cargo install --locked cargo-zigbuild

echo "--- versions"
cat /etc/debian_version
ldd --version | head -1
rustc --version
cmake --version | head -1
clang --version | head -1
zig version
