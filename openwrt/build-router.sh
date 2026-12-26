#!/bin/sh
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"
arch=${TARGET_ARCH:-aarch64}
case "$arch" in
    aarch64) platform=arm64 ;;
    x86_64) platform=amd64 ;;
    *) echo "Unsupported TARGET_ARCH: $arch" >&2; exit 1 ;;
esac
target="$arch-unknown-linux-musl"
rev=$(sed -n 's/^tailscale = .*rev = "\([a-f0-9]*\)".*/\1/p' Cargo.toml)
test "${#rev}" = 40
cache=${XDG_CACHE_HOME:-"$HOME/.cache"}/tailscaled-rs-router
mkdir -p "$cache" target openwrt/dist
archive="$cache/engine-$rev.tar.gz"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
if [ ! -f "$archive" ]; then
    curl --fail --location --retry 3 \
        "https://codeload.github.com/GeiserX/tailscale-rs/tar.gz/$rev" \
        -o "$work/engine.tar.gz"
    mv -f "$work/engine.tar.gz" "$archive"
fi
mkdir -p "$work/engine" "$work/daemon"
tar -xzf "$archive" --strip-components=1 -C "$work/engine"
for patch in "$root"/patches/*.patch; do
    git -C "$work/engine" apply --check "$patch"
    git -C "$work/engine" apply "$patch"
done
tar --exclude=.git --exclude=.beads --exclude=target --exclude=openwrt/dist --exclude=openwrt/backup-go-ax6 -cf "$work/daemon.tar" .
tar -xf "$work/daemon.tar" -C "$work/daemon"
# Convert only the pinned engine dependencies to paths in the throwaway manifest,
# and tune router-only feature flags without touching checked-in Cargo.toml/Cargo.lock.
sed -E \
    -e "s@^(tailscale = \\{ package = \"[^\"]+\").*rev = \"$rev\".*@\\1, default-features = false, path = \"../engine\" }@" \
    -e "s@^(ts_[a-z_]+)( = \\{ package = \"[^\"]+\").*rev = \"$rev\".*@\\1\\2, path = \"../engine/\\1\" }@" \
    -e 's@^tracing = "0\.1"$@tracing = { version = "0.1", features = ["release_max_level_info"] }@' \
    -e 's@(rustls = \{ .*), "logging"(\] \})@\1\2@' \
    -e 's@(tokio-rustls = \{ .*), "logging"(\] \})@\1\2@' \
    Cargo.toml > "$work/daemon/Cargo.toml"

run_cargo() {
    directory=$1
    shift
    docker run --rm --platform "linux/$platform" \
        -v "$work:/work" -v "$root/target:/target" \
        -v tailscaled-router-cargo:/usr/local/cargo/registry \
        -v tailscaled-router-git:/usr/local/cargo/git \
        -e CARGO_PROFILE_TEST_DEBUG -e CARGO_INCREMENTAL \
        -e CARGO_TARGET_DIR="${ROUTER_TARGET:-/target}" \
        ${ROUTER_RUSTFLAGS:+-e "RUSTFLAGS=$ROUTER_RUSTFLAGS"} \
        -w "$directory" rust:1.95-alpine cargo "$@"
}

if [ "${1:-}" = --test ]; then
    export ROUTER_TARGET=/target/router-tests
    export CARGO_PROFILE_TEST_DEBUG=0 CARGO_INCREMENTAL=0
    run_cargo /work/engine test --locked -p geiserx_ts_host_net --lib connected_lan_stays_out_of_table_52
    run_cargo /work/engine test --locked -p geiserx_ts_control --lib -- every_request_carries_the_last_advertised_endpoints map_stream
    run_cargo /work/engine test --locked -p geiserx_ts_runtime --features tun --lib -- host_routes inbound_split endpoint_snapshot bind_underlay_addr_v6 enable_ipv6_stun
    run_cargo /work/daemon test --bin tailnetd -- runtime_flavor parse_runtime_size
    exit
fi
test "$#" = 0
cat >> "$work/daemon/Cargo.toml" <<'PROFILE'

[profile.router]
inherits = "release"
opt-level = "z"
lto = "fat"
codegen-units = 1
strip = true
panic = "abort"
PROFILE
# Drop DWARF unwind tables (.eh_frame / .eh_frame_hdr / .gcc_except_table) on top
# of panic=abort, keeping crtbegin/crtend sentinels intact: saves ~2.1 MiB on
# tailnetd (~0.8 MiB on tnet) and shrinks the read-only LOAD segment in RAM.
cat > "$work/drop-eh.ld" <<'LD'
SECTIONS {
  /DISCARD/ : {
    *(EXCLUDE_FILE (*crtbegin*.o *crtend*.o) .eh_frame)
    *(EXCLUDE_FILE (*crtbegin*.o *crtend*.o) .eh_frame.*)
    *(.eh_frame_hdr)
    *(.gcc_except_table)
    *(.gcc_except_table.*)
  }
}
INSERT AFTER .rodata;
LD
export ROUTER_RUSTFLAGS="-C force-unwind-tables=no -C link-arg=-Wl,--no-eh-frame-hdr -C link-arg=-Wl,-T,/work/drop-eh.ld"
run_cargo /work/daemon build --profile router --target "$target" \
    --no-default-features --features tun --bin tailnetd --bin tnet
cp -f "target/$target/router/tailnetd" "target/$target/router/tnet" openwrt/dist/
