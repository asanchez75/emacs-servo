#!/bin/sh
# Copyright (C) 2026 Adam Sanchez
# SPDX-License-Identifier: GPL-3.0-or-later
# Fill vendor/: download the pinned Servo release, verify it, and build our two programs.
# Usage: ./install.sh [already-downloaded servo-x86_64-linux-gnu.tar.gz]
set -eu
VERSION=v0.9.0
SHA256=c4426acafa27794883e852bda70a68abf04e26dbe1ffe8d8099571bba3bac9ab
cd "$(dirname "$0")"
[ "$(uname -sm)" = "Linux x86_64" ] || { echo "Only Linux x86_64 is supported." >&2; exit 1; }
command -v cargo >/dev/null || { echo "Install Rust (https://rustup.rs), then run this again" >&2; exit 1; }
mkdir -p vendor
tmp=$(mktemp -d "$PWD/vendor/tmp.XXXXXX"); trap 'rm -rf "$tmp"' EXIT
if [ $# -ge 1 ]; then cp "$1" "$tmp/servo.tar.gz"
else curl -fL --proto '=https' -o "$tmp/servo.tar.gz" \
  "https://github.com/servo/servo/releases/download/$VERSION/servo-x86_64-linux-gnu.tar.gz"; fi
echo "$SHA256  $tmp/servo.tar.gz" | sha256sum -c -
tar -xzf "$tmp/servo.tar.gz" -C "$tmp"
cc -O2 -Wall -shared -fPIC -o "$tmp/localbind.so" localbind.c -ldl
rm -rf vendor/servo
mv "$tmp/servo" vendor/servo
mv "$tmp/localbind.so" vendor/localbind.so
echo "Installed Servo $VERSION in $PWD/vendor"
cargo build --release --locked --manifest-path layout/Cargo.toml
install -m 755 layout/target/release/cellpage vendor/cellpage
echo "Built the layout program"
