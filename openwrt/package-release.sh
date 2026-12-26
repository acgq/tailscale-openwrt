#!/bin/sh
set -eu
[ "$#" -ge 2 ] && [ "$#" -le 4 ] || {
    echo "Usage: $0 VERSION ARCH [BINARY_DIR [OUTPUT_DIR]]" >&2
    exit 2
}
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
version=${1#v}
case "$version" in ''|*[!a-zA-Z0-9.+~-]*) exit 2;; esac
case "$2" in aarch64_generic|aarch64_cortex-a53|x86_64) arch=$2;; *) exit 2;; esac
bins=${3:-"$root/openwrt/dist"}
out=${4:-"$root/openwrt/dist"}
mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
export COPYFILE_DISABLE=1
data=$work/data
control=$work/control
mkdir -p "$data/usr/sbin" "$data/etc/init.d" "$data/etc/config" "$control" "$work/ipk"
install -m 0755 "$bins/tailnetd" "$data/usr/sbin/tailscaled"
install -m 0755 "$bins/tnet" "$data/usr/sbin/tnet"
install -m 0755 "$root/openwrt/tailscale-wrapper.sh" "$data/usr/sbin/tailscale"
for name in tailscale tailscale-settings; do
    install -m 0755 "$root/openwrt/$name.init" "$data/etc/init.d/$name"
done
cat > "$data/etc/config/tailscale" <<'UCI'
config tailscale 'settings'
    option enabled '1'
    option service_enabled '1'
    option port '41641'
    option fw_mode 'nftables'
    option accept_dns '0'
    option accept_routes '0'
    list access 'lan_ac_ts'
    list access 'ts_ac_lan'
UCI
chmod 0644 "$data/etc/config/tailscale"
mkdir -p "$data/usr/share/licenses/tailscale-openwrt"
install -m 0644 "$root/LICENSE" "$root/NOTICE" "$data/usr/share/licenses/tailscale-openwrt/"
size=$(du -sk "$data" | awk '{print $1 * 1024}')
cat > "$control/control" <<META
Package: tailscale-openwrt
Version: $version
Architecture: $arch
Depends: libc, kmod-tun, firewall4
Provides: tailscale
Conflicts: tailscale
Installed-Size: $size
License: BSD-3-Clause
Description: Low-memory Rust Tailscale daemon and CLI for OpenWrt
META
echo /etc/config/tailscale > "$control/conffiles"
cat > "$control/postinst" <<'HOOK'
#!/bin/sh
[ -z "${IPKG_INSTROOT:-}" ] || exit 0
/etc/init.d/tailscale enable &&
/etc/init.d/tailscale-settings enable &&
/etc/init.d/tailscale-settings start &&
/etc/init.d/tailscale restart
HOOK
cat > "$control/prerm" <<'HOOK'
#!/bin/sh
[ -z "${IPKG_INSTROOT:-}" ] || exit 0
/etc/init.d/tailscale-settings stop
/etc/init.d/tailscale stop
HOOK
chmod 0755 "$control/postinst" "$control/prerm"
printf '2.0\n' > "$work/ipk/debian-binary"
tar --format=ustar -czf "$work/ipk/control.tar.gz" -C "$control" .
tar --format=ustar -czf "$work/ipk/data.tar.gz" -C "$data" .
ipk="tailscale-openwrt_${version}_$arch.ipk"
bundle="tailscale-openwrt-$version-linux-$arch.tar.gz"
tar --format=ustar -czf "$out/$ipk" -C "$work/ipk" ./debian-binary ./control.tar.gz ./data.tar.gz

mkdir -p "$data/usr/share/rpcd/ucode" "$data/www/luci-static/resources/view" \
    "$data/usr/share/licenses/tailscale-openwrt"
install -m 0644 "$root/openwrt/tailscale.uc" "$data/usr/share/rpcd/ucode/tailscale.uc"
install -m 0644 "$root/openwrt/tailscale-luci.js" "$data/www/luci-static/resources/view/tailscale.js"
install -m 0644 "$root/openwrt/LICENSE.luci" \
    "$data/usr/share/licenses/tailscale-openwrt/"
tar --format=ustar -czf "$out/$bundle" -C "$data" .
cd "$out"
if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$ipk" "$bundle" > SHA256SUMS
else
    shasum -a 256 "$ipk" "$bundle" > SHA256SUMS
fi
