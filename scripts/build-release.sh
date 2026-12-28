#!/bin/sh
# Run from the repository root with the Zig version in build.zig.zon.
set -eu

out=${1:?Usage: sh scripts/build-release.sh OUTPUT_DIR}
mkdir -p "$out"
out=$(cd "$out" && pwd -P)

build() {
    asset=$1
    zig build -Doptimize=ReleaseFast -Dtarget="$2" --prefix "$out/build/$asset"
    cp "$out/build/$asset/bin/badger" "$out/$asset"
    (
        cd "$out"
        if command -v sha256sum >/dev/null 2>&1; then
            sha256sum "$asset" > "$asset.sha256"
        else
            shasum -a 256 "$asset" > "$asset.sha256"
        fi
    )
}

build badger-linux-x86_64 x86_64-linux-musl
build badger-linux-aarch64 aarch64-linux-musl
build badger-macos-x86_64 x86_64-macos
build badger-macos-aarch64 aarch64-macos
