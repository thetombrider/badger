#!/bin/sh
set -eu

fail() {
    printf 'badger installer: %s\n' "$*" >&2
    exit 1
}

fetch() {
    curl -q --fail --silent --show-error --location \
        --proto '=https' --proto-redir '=https' --connect-timeout 15 \
        --output "$2" "$1"
}

main() {
    replace=false
    case $# in
        0) ;;
        1)
            case $1 in
                --replace) replace=true ;;
                -h|--help)
                    printf 'Usage: sh install.sh [--replace]\nInstall the latest Badger release in $HOME/.local/bin.\n'
                    return
                    ;;
                *) fail 'Usage: sh install.sh [--replace]' ;;
            esac
            ;;
        *) fail 'Usage: sh install.sh [--replace]' ;;
    esac

    case $(uname -s) in
        Darwin) os=macos ;;
        Linux) os=linux ;;
        *) fail 'Badger releases are available for macOS and Linux.' ;;
    esac
    case $(uname -m) in
        arm64|aarch64) arch=aarch64 ;;
        x86_64|amd64) arch=x86_64 ;;
        *) fail 'Badger releases are available for ARM64 and x86-64.' ;;
    esac
    case ${HOME:-} in
        /*) ;;
        *) fail 'Set HOME to an absolute path.' ;;
    esac
    command -v curl >/dev/null 2>&1 || fail 'Install curl, then retry.'
    if command -v sha256sum >/dev/null 2>&1; then
        checksum() { sha256sum < "$1"; }
    elif command -v shasum >/dev/null 2>&1; then
        checksum() { shasum -a 256 < "$1"; }
    else
        fail 'Install sha256sum or shasum, then retry.'
    fi

    bin_dir=$HOME/.local/bin
    dest=$bin_dir/badger
    if [ -L "$dest" ] || { [ -e "$dest" ] && [ ! -f "$dest" ]; }; then
        fail "Not a regular file: $dest"
    fi
    if [ -f "$dest" ] && [ "$replace" = false ]; then
        fail "Badger already exists at $dest. Use --replace to replace it."
    fi

    umask 077
    mkdir -p "$bin_dir"
    stage=$(mktemp -d "$bin_dir/.badger-install.XXXXXXXX")
    trap 'rm -rf "$stage"' 0
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    asset=badger-$os-$arch
    base=https://github.com/thetombrider/badger/releases/latest/download
    fetch "$base/$asset.sha256" "$stage/checksum" || fail "Could not download the checksum for $asset."
    fetch "$base/$asset" "$stage/badger" || fail "Could not download $asset."
    IFS=' ' read -r expected _ < "$stage/checksum" || fail 'Could not read the checksum.'
    case $expected in
        *[!0123456789abcdef]*) fail 'Invalid SHA-256 checksum.' ;;
    esac
    [ "${#expected}" -eq 64 ] || fail 'Invalid SHA-256 checksum.'
    actual=$(checksum "$stage/badger") || fail 'Could not calculate the checksum.'
    [ "${actual%% *}" = "$expected" ] || fail 'SHA-256 checksum mismatch. No binary was installed.'

    chmod 755 "$stage/badger"
    if [ "$replace" = true ]; then
        [ ! -L "$dest" ] || fail "Not a regular file: $dest"
        mv -f "$stage/badger" "$bin_dir"
    else
        ln "$stage/badger" "$bin_dir"
    fi
    printf 'Installed Badger at %s\n' "$dest"
    case :${PATH:-}: in
        *:"$bin_dir":*) ;;
        *) printf 'To use badger from this shell, run:\n  %s\n' 'export PATH="$HOME/.local/bin:$PATH"' ;;
    esac
}

main "$@"
