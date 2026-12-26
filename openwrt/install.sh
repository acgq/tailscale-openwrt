#!/bin/sh
set -eu
fail() { printf '%s\n' "$*" >&2; exit 1; }
[ "$(id -u)" = 0 ] && [ -f /etc/openwrt_release ] || fail 'Run as root on OpenWrt.'
[ -c /dev/net/tun ] || fail 'Install kmod-tun before continuing.'
command -v fw4 >/dev/null || fail 'Install firewall4 before continuing.'
case "$(uname -m)" in
    aarch64) arch=aarch64_generic ;;
    x86_64) arch=x86_64 ;;
    *) fail 'Unsupported CPU architecture.' ;;
esac
repo=https://github.com/acgq/tailscale-openwrt
url() {
    if [ -n "${GITHUB_PROXY:-}" ]; then
        printf '%s/%s\n' "${GITHUB_PROXY%/}" "$1"
    else
        printf '%s\n' "$1"
    fi
}
tag=${VERSION:-}
if [ -z "$tag" ]; then
    # Resolve the latest tag once so the checksum and archive use the same release.
    final=$(curl -fsSL --max-time 30 -o /dev/null -w '%{url_effective}' "$(url "$repo/releases/latest")")
    tag=${final##*/}
fi
case "$tag" in v[0-9]*) ;; *) fail 'Invalid release tag. Set VERSION explicitly if the proxy hides redirects.';; esac
case "$tag" in *[!a-zA-Z0-9.+~-]*) fail 'Invalid release tag.';; esac
asset="tailscale-openwrt-${tag#v}-linux-$arch.tar.gz"
base="$repo/releases/download/$tag"
umask 077
work=$(mktemp -d /tmp/tailscale-install.XXXXXX)
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
curl -fsSL --max-time 180 "$(url "$base/SHA256SUMS")" -o "$work/SHA256SUMS"
curl -fsSL --max-time 180 "$(url "$base/$asset")" -o "$work/$asset"
expected=$(awk -v name="$asset" '$2 == name { print $1 }' "$work/SHA256SUMS")
actual=$(sha256sum "$work/$asset")
[ "${actual%% *}" = "$expected" ] || fail 'SHA-256 verification failed.'
mkdir "$work/data"
tar -xzf "$work/$asset" -C "$work/data"
required=$(du -sk "$work/data" | awk '{ print $1 + 1024 }')
available=$(df -Pk /overlay | awk 'NR == 2 { print $4 }')
[ "${available:-0}" -ge "$required" ] || fail "Need at least $required KiB free on /overlay."
files='usr/sbin/tailscaled usr/sbin/tnet usr/sbin/tailscale etc/init.d/tailscale etc/init.d/tailscale-settings'
luci=0
if { command -v opkg >/dev/null && opkg list-installed luci-app-tailscale | grep -q '^luci-app-tailscale '; } ||
   { command -v apk >/dev/null && apk info -e luci-app-tailscale >/dev/null; }; then
    luci=1
    files="$files usr/share/rpcd/ucode/tailscale.uc www/luci-static/resources/view/tailscale.js"
fi
backup=$(mktemp -d "/tmp/tailscale-backup-$(date +%Y%m%d%H%M%S).XXXXXX")
for path in $files etc/config/tailscale etc/config/firewall; do
    if [ -e "/$path" ] || [ -L "/$path" ]; then
        mkdir -p "$backup/${path%/*}"
        cp -pP "/$path" "$backup/$path"
    fi
done
printf 'Backup: %s (temporary, lost on reboot)\n' "$backup"
for service in tailscale-settings tailscale; do
    if [ -x "/etc/init.d/$service" ]; then "/etc/init.d/$service" stop; fi
done
i=0
while pidof tailscaled >/dev/null; do
    [ "$i" -lt 30 ] || fail 'Existing tailscaled is still running.'
    sleep 1
    i=$((i + 1))
done
[ -e /etc/config/tailscale ] || files="$files etc/config/tailscale"
for path in $files; do
    mkdir -p "/${path%/*}"
    staged="/$path.tailscale-new.$$"
    cp -p "$work/data/$path" "$staged"
    mv -f "$staged" "/$path"
done
/etc/init.d/tailscale enable
/etc/init.d/tailscale-settings enable
/etc/init.d/tailscale-settings start
/etc/init.d/tailscale restart
[ "$luci" = 0 ] || /etc/init.d/rpcd restart
if ! tailscale status --json | jsonfilter -e '@.BackendState' | grep -qx Running; then
    printf '%s\n' 'If authentication is needed, run tailscale up.'
fi
