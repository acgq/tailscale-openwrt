#!/bin/sh
# Use the official 25.12.2 x86-64 imagebuilder's exact host tools.
set -eu
[ "$#" = 1 ] || { echo "Usage: $0 OUTPUT_DIRECTORY" >&2; exit 2; }
mkdir -p "$1"
out=$(CDPATH= cd -- "$1" && pwd)
[ "$(uname -m)" = x86_64 ] || { echo 'APK packaging requires an x86-64 Linux host.' >&2; exit 2; }
archive=openwrt-imagebuilder-25.12.2-x86-64.Linux-x86_64.tar.zst
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -fsSL --retry 3 "https://downloads.openwrt.org/releases/25.12.2/targets/x86/64/$archive" -o "$work/$archive"
(cd "$work" && printf '%s  %s\n' e7842c17855a7e7edb9c30da6999ed74d73626d8f4dd4063e2af61646a5ca8c1 "$archive" | sha256sum -c -)
tar --zstd -xf "$work/$archive" -C "$out" --strip-components=1 --wildcards '*/staging_dir/host/*'
"$out/staging_dir/host/bin/apk" --version
