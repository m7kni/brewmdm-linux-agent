#!/usr/bin/env bash
set -euo pipefail

# Match the Swift 6.3.3 compiler and Just 1.58.0 in the Linux CI job.
swift_version=6.3.3
just_version=1.58.0
architecture=$(uname -m)
case "$architecture" in
    x86_64)
        swift_suffix=
        just_sha=4a5cc2f53e6f0f8c59092a6cc38291eb729d46a7dd95d3ae582008881b84931d
        ;;
    aarch64)
        swift_suffix=-aarch64
        just_sha=748237128c4c40cbdabc65e841d05ceba13cc23a91eaba395495894c1d9764df
        ;;
    *) printf 'Unsupported Cursor Cloud architecture: %s\n' "$architecture" >&2; exit 1 ;;
esac

tool_cache="${XDG_CACHE_HOME:-$HOME/.cache}/brewmdm-linux-agent"
swift_home="$tool_cache/swift-$swift_version"
just_bin="$tool_cache/just-$just_version"
# The Swift signer fingerprint in the pinned CI image is 52BB7E3DE28A71BE22EC05FFEF80A866B47A981F.
swift_key="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/swift-signing-key.gpg"

install_tools() (
    flock 9
    if [[ -x "$swift_home/usr/bin/swift" && -x "$just_bin/just" ]]; then
        exit 0
    fi

    scratch=$(mktemp -d "$tool_cache/download.XXXXXX")
    trap 'rm -rf -- "$scratch"' EXIT

    if [[ ! -x "$swift_home/usr/bin/swift" ]]; then
        release="swift-$swift_version-RELEASE"
        url="https://download.swift.org/swift-$swift_version-release/ubuntu2404$swift_suffix/$release"
        archive="$url/$release-ubuntu24.04$swift_suffix.tar.gz"
        curl --fail --silent --show-error --location --retry 3 "$archive" -o "$scratch/swift.tar.gz"
        curl --fail --silent --show-error --location --retry 3 "$archive.sig" -o "$scratch/swift.tar.gz.sig"
        gpgv --homedir "$scratch" --keyring "$swift_key" "$scratch/swift.tar.gz.sig" "$scratch/swift.tar.gz"
        mkdir "$scratch/swift"
        tar -xzf "$scratch/swift.tar.gz" -C "$scratch/swift" --strip-components=1
        mv -T "$scratch/swift" "$swift_home"
    fi

    if [[ ! -x "$just_bin/just" ]]; then
        asset="just-$just_version-$architecture-unknown-linux-musl.tar.gz"
        curl --fail --silent --show-error --location --retry 3 \
            "https://github.com/casey/just/releases/download/$just_version/$asset" -o "$scratch/just.tar.gz"
        printf '%s  %s\n' "$just_sha" "$scratch/just.tar.gz" | sha256sum --check
        tar -xzf "$scratch/just.tar.gz" -C "$scratch" just
        mkdir -p "$just_bin"
        mv "$scratch/just" "$just_bin/just"
    fi
) 9>"$tool_cache/install.lock"

export PATH="$swift_home/usr/bin:$just_bin:$PATH"
if [[ "${1:-}" == bootstrap ]]; then
    mkdir -p "$tool_cache"
    install_tools
    exec just manifest-check
fi
exec "$@"
