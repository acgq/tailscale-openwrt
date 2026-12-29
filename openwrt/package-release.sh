#!/bin/sh
set -eu
[ "$#" -ge 2 ] && [ "$#" -le 4 ] || {
    echo "Usage: $0 VERSION ARCH [BINARY_DIR [OUTPUT_DIR]]" >&2
    exit 2
}
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
version=${1#v}
# OpenWrt apk uses APK-style versions: map the project's release tag to
# upstream-version-rN, retaining the existing IPK names/version.
apk_version=$(printf '%s' "$version" | sed -nE 's/^([0-9]+\.[0-9]+\.[0-9]+)-openwrt\.([0-9]+)$/\1-r\2/p')
[ -n "$apk_version" ] || { echo "Expected vX.Y.Z-openwrt.N" >&2; exit 2; }
: "${APK_HOST:?Set APK_HOST to OpenWrt imagebuilder staging_dir/host (see fetch-apk-host.sh)}"
[ -x "$APK_HOST/bin/apk" ] || exit 2
apk() { "$APK_HOST/bin/apk" "$@"; }
fake_apk() { "$APK_HOST/bin/fakeroot" -l "$APK_HOST/lib/libfakeroot.so" -f "$APK_HOST/bin/faked" -- "$APK_HOST/bin/apk" "$@"; }
apk version --check "$apk_version"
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
    option enabled '0'
    option service_enabled '0'
    option port '41641'
    option fw_mode 'nftables'
    option accept_dns '0'
    option accept_routes '0'
    option access 'none'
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
Depends: libc, ca-bundle, kmod-tun, firewall4, ip-full, jsonfilter
Provides: tailscale, tailscaled
Conflicts: tailscale
Installed-Size: $size
License: BSD-3-Clause
Description: Low-memory Rust Tailscale daemon and CLI for OpenWrt
META
echo /etc/config/tailscale > "$control/conffiles"
cat > "$control/preinst" <<'HOOK'
#!/bin/sh
[ -z "${IPKG_INSTROOT:-}" ] || exit 0
# Refuse unsafe unattended cutovers; the migration guide explains backup,
# service shutdown and moving only old unmanaged files out of the way.
if pidof tailscaled >/dev/null 2>&1 || pidof tailnetd >/dev/null 2>&1; then
    echo 'Stop the existing Tailscale daemon before installation or upgrade (LAN SSH).' >&2
    exit 1
fi
if [ ! -f /lib/apk/packages/tailscale-openwrt.list ] &&
   [ ! -f /usr/lib/opkg/info/tailscale-openwrt.list ]; then
    for path in /usr/sbin/tailscaled /usr/sbin/tnet /usr/sbin/tailscale /etc/init.d/tailscale; do
        if [ -e "$path" ] || [ -L "$path" ]; then
            echo "Existing core file $path: follow the migration guide before installation." >&2
            exit 1
        fi
    done
fi
HOOK
cat > "$control/postinst" <<'HOOK'
#!/bin/sh
[ -z "${IPKG_INSTROOT:-}" ] || exit 0
# Installation is inert; explicitly enable/start or restart after reviewing UCI.
exit 0
HOOK
cat > "$control/prerm" <<'HOOK'
#!/bin/sh
[ -z "${IPKG_INSTROOT:-}" ] || exit 0
/etc/init.d/tailscale stop
[ "${PKG_UPGRADE:-0}" = 1 ] || /etc/init.d/tailscale disable
HOOK
chmod 0755 "$control/preinst" "$control/postinst" "$control/prerm"
pack_ipk() {
    tar --format=ustar -czf "$work/ipk/control.tar.gz" -C "$2" .
    tar --format=ustar -czf "$work/ipk/data.tar.gz" -C "$3" .
    tar --format=ustar -czf "$out/$1" -C "$work/ipk" ./debian-binary ./control.tar.gz ./data.tar.gz
}

printf '2.0\n' > "$work/ipk/debian-binary"
ipk="tailscale-openwrt_${version}_$arch.ipk"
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
Depends: tailscale-openwrt (= $version), luci-base, ucode
Provides: luci-app-tailscale-community
Conflicts: luci-app-tailscale, luci-app-tailscale-community
Installed-Size: $size
License: MIT AND Apache-2.0
Description: LuCI adapter for the Rust Tailscale daemon
META
cat > "$luci_control/postinst" <<'HOOK'
#!/bin/sh
[ -z "${IPKG_INSTROOT:-}" ] || exit 0
rm -f /tmp/luci-indexcache.*
/etc/init.d/rpcd restart
HOOK
cat > "$luci_control/prerm" <<'HOOK'
#!/bin/sh
[ -z "${IPKG_INSTROOT:-}" ] || exit 0
/etc/init.d/tailscale-settings stop
[ "${PKG_UPGRADE:-0}" = 1 ] || /etc/init.d/tailscale-settings disable
HOOK
chmod 0755 "$luci_control/postinst" "$luci_control/prerm"
# OpenWrt 25.12 APK v3 layout mirrors package-pack.mk:
# versioned provides, noarch for LuCI, .list and conffiles metadata.
# No generic Alpine .PKGINFO/tar construction.
pack_apk() {
    name=$1
    pkgarch=$2
    payload=$3
    ctl=$4
    deps=$5
    provides=$6
    desc=$7
    lic=$8
    meta="$payload/lib/apk/packages"
    mkdir -p "$meta"
    (cd "$payload" && find . \( -type f -o -type l \) -print | sed 's|^\./|/|' | LC_ALL=C sort) > "$work/$name.list"
    mv -f "$work/$name.list" "$meta/$name.list"
    if [ -f "$ctl/conffiles" ]; then
        cp "$ctl/conffiles" "$meta/$name.conffiles"
        while IFS= read -r path; do
            [ -f "$payload$path" ] || continue
            sum=$(sha256sum "$payload$path")
            printf '%s %s\n' "$path" "${sum%% *}"
        done < "$ctl/conffiles" > "$meta/$name.conffiles_static"
    fi
    pkg="$out/${name}_${version}_${pkgarch}.apk"
    set --
    if [ -f "$ctl/preinst" ]; then
        set -- --script "pre-install:$ctl/preinst" --script "pre-upgrade:$ctl/preinst"
    fi
    fake_apk mkpkg "$@" --info "name:$name" --info "version:$apk_version" \
        --info "arch:$pkgarch" --info "description:$desc" --info "license:$lic" \
        --info "origin:tailscale-openwrt" --info "url:https://github.com/acgq/tailscale-openwrt" \
        --info "depends:$deps" --info "provides:$provides" \
        --script "post-install:$ctl/postinst" --script "post-upgrade:$ctl/postinst" \
        --script "pre-deinstall:$ctl/prerm" --files "$payload" --output "$pkg"
    apk verify --allow-untrusted "$pkg"
}
core_apk="tailscale-openwrt_${version}_${arch}.apk"
pack_apk tailscale-openwrt "$arch" "$data" "$control" \
    'libc ca-bundle kmod-tun firewall4 ip-full jsonfilter' \
    "tailscale=$apk_version tailscaled=$apk_version" \
    'Low-memory Rust Tailscale daemon and CLI for OpenWrt' BSD-3-Clause
set -- "$ipk" "$core_apk"
if [ "${PACKAGE_LUCI:-1}" = 1 ]; then
    luci_ipk="luci-app-tailscale-openwrt_${version}_all.ipk"
    luci_apk="luci-app-tailscale-openwrt_${version}_noarch.apk"
    pack_ipk "$luci_ipk" "$luci_control" "$luci"
    pack_apk luci-app-tailscale-openwrt noarch "$luci" "$luci_control" \
        "tailscale-openwrt=$apk_version luci-base ucode" \
        "luci-app-tailscale-community=$apk_version" \
        'LuCI adapter for the Rust Tailscale daemon' 'MIT AND Apache-2.0'
    set -- "$@" "$luci_ipk" "$luci_apk"
fi
cd "$out"
sha256sum -- *.ipk *.apk > SHA256SUMS
