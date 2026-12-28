#!/bin/sh
# Run from the repository root with the Zig version in build.zig.zon.
set -eu

out=${1:?Usage: sh scripts/build-release.sh OUTPUT_DIR [ASSET ...]}
shift
if [ "$#" -eq 0 ]; then
    set -- badger-linux-x86_64 badger-linux-aarch64 badger-macos-x86_64 badger-macos-aarch64
fi
mkdir -p "$out"
out=$(cd "$out" && pwd -P)

build() {
    asset=$1
    case $asset in
        badger-linux-x86_64) target=x86_64-linux-musl ;;
        badger-linux-aarch64) target=aarch64-linux-musl ;;
        badger-macos-x86_64) target=x86_64-macos ;;
        badger-macos-aarch64) target=aarch64-macos ;;
        *) printf 'Unknown release asset: %s\n' "$asset" >&2; return 1 ;;
    esac
    zig build -Doptimize=ReleaseFast -Dtarget="$target" --prefix "$out/build/$asset"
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

for asset_name do
    build "$asset_name"
done
