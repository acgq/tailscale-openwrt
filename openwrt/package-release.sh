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
install -m 0755 "$root/openwrt/tailscale.init" "$data/etc/init.d/tailscale"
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
mkdir -p "$data/lib/upgrade/keep.d"
printf '%s\n' /etc/tailnetd/ /etc/config/tailscale > "$data/lib/upgrade/keep.d/tailscale"
chmod 0644 "$data/lib/upgrade/keep.d/tailscale"
size=$(du -sk "$data" | awk '{print $1 * 1024}')
cat > "$control/control" <<META
Package: tailscale-openwrt
Version: $version
Architecture: $arch
Depends: libc, ca-bundle, kmod-tun, firewall4
Provides: tailscale, tailscaled
Replaces: tailscale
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
/etc/init.d/tailscale restart
HOOK
cat > "$control/prerm" <<'HOOK'
#!/bin/sh
[ -z "${IPKG_INSTROOT:-}" ] || exit 0
/etc/init.d/tailscale stop
HOOK
chmod 0755 "$control/postinst" "$control/prerm"
pack_ipk() {
    tar --format=ustar -czf "$work/ipk/control.tar.gz" -C "$2" .
    tar --format=ustar -czf "$work/ipk/data.tar.gz" -C "$3" .
    tar --format=ustar -czf "$out/$1" -C "$work/ipk" ./debian-binary ./control.tar.gz ./data.tar.gz
}

printf '2.0\n' > "$work/ipk/debian-binary"
ipk="tailscale-openwrt_${version}_$arch.ipk"
bundle="tailscale-openwrt-$version-linux-$arch.tar.gz"
pack_ipk "$ipk" "$control" "$data"

luci=$work/luci
luci_control=$work/luci-control
mkdir -p "$luci/etc/init.d" "$luci/usr/share/rpcd/ucode" "$luci/usr/share/rpcd/acl.d" \
    "$luci/usr/share/luci/menu.d" "$luci/www/luci-static/resources/view" \
    "$luci/usr/share/licenses/luci-app-tailscale-openwrt" "$luci_control"
install -m 0755 "$root/openwrt/tailscale-settings.init" "$luci/etc/init.d/tailscale-settings"
install -m 0644 "$root/openwrt/tailscale.uc" "$luci/usr/share/rpcd/ucode/tailscale.uc"
install -m 0644 "$root/openwrt/tailscale-luci.js" "$luci/www/luci-static/resources/view/tailscale.js"
install -m 0644 "$root/openwrt/luci-app-tailscale-menu.json" "$luci/usr/share/luci/menu.d/luci-app-tailscale-community.json"
install -m 0644 "$root/openwrt/luci-app-tailscale-acl.json" "$luci/usr/share/rpcd/acl.d/luci-app-tailscale-community.json"
install -m 0644 "$root/openwrt/LICENSE.luci" "$root/openwrt/LICENSE.luci-community" \
    "$luci/usr/share/licenses/luci-app-tailscale-openwrt/"
size=$(du -sk "$luci" | awk '{print $1 * 1024}')
cat > "$luci_control/control" <<META
Package: luci-app-tailscale-openwrt
Version: $version
Architecture: all
Depends: tailscale, luci-base, ucode
Provides: luci-app-tailscale-community
Replaces: luci-app-tailscale-community
Conflicts: luci-app-tailscale-community
Installed-Size: $size
License: MIT AND Apache-2.0
Description: LuCI adapter for the Rust Tailscale daemon
META
cat > "$luci_control/postinst" <<'HOOK'
#!/bin/sh
[ -z "${IPKG_INSTROOT:-}" ] || exit 0
/etc/init.d/tailscale-settings enable &&
/etc/init.d/tailscale-settings start &&
/etc/init.d/rpcd restart
HOOK
cat > "$luci_control/prerm" <<'HOOK'
#!/bin/sh
[ -z "${IPKG_INSTROOT:-}" ] || exit 0
/etc/init.d/tailscale-settings stop
/etc/init.d/tailscale-settings disable
HOOK
chmod 0755 "$luci_control/postinst" "$luci_control/prerm"
set -- "$ipk" "$bundle"
if [ "${PACKAGE_LUCI:-1}" = 1 ]; then
    luci_ipk="luci-app-tailscale-openwrt_${version}_all.ipk"
    pack_ipk "$luci_ipk" "$luci_control" "$luci"
    set -- "$@" "$luci_ipk"
fi
cp -R "$luci/." "$data/"
tar --format=ustar -czf "$out/$bundle" -C "$data" .
cd "$out"
if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$@" > SHA256SUMS
else
    shasum -a 256 "$@" > SHA256SUMS
fi
