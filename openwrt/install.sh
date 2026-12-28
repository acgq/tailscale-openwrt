#!/bin/sh
set -eu
fail() { printf '%s\n' "$*" >&2; exit 1; }
exists() { [ -e "$1" ] || [ -L "$1" ]; }
[ "$(id -u)" = 0 ] && [ -f /etc/openwrt_release ] || fail 'Run as root on OpenWrt.'
[ -c /dev/net/tun ] || fail 'Install kmod-tun before continuing.'
for command in curl sha256sum tar fw4 ip nft uci jsonfilter pidof; do
    command -v "$command" >/dev/null || fail "Required command not found: $command"
done

# The tarball is unmanaged. Never silently overwrite files owned by the
# package manager; a later upgrade/removal would overwrite or delete them.
installed() {
    { command -v opkg >/dev/null && opkg list-installed "$1" | grep -q "^$1 "; } ||
    { command -v apk >/dev/null && apk info -e "$1" >/dev/null 2>&1; }
}
for package in tailscale tailscale-openwrt; do
    if installed "$package"; then
        fail "$package is installed via a package manager. Back up its config/state and migrate using the instructions in README.md before using the tarball installer."
    fi
done
# Alternate packages may own the same paths (e.g. tailscale variants).
for path in /usr/sbin/tailscaled /usr/sbin/tailscale /usr/sbin/tnet /etc/init.d/tailscale /etc/init.d/tailscale-settings; do
    if [ "$path" = /etc/init.d/tailscale-settings ] &&
       { installed luci-app-tailscale || installed luci-app-tailscale-community || installed luci-app-tailscale-openwrt; }; then
        continue
    fi
    if exists "$path"; then
        if { command -v opkg >/dev/null && opkg search "$path" 2>/dev/null | grep -q ' - '; } ||
           { command -v apk >/dev/null && apk info --who-owns "$path" >/dev/null 2>&1; }; then
            fail "Package-managed file: $path. Remove its owning package using the documented migration procedure."
        fi
    fi
done
if [ -x /etc/init.d/tailnetd ] &&
   { /etc/init.d/tailnetd enabled || /etc/init.d/tailnetd running; }; then
    fail 'Disable and stop the separate legacy tailnetd service before migrating.'
fi
if pidof tailnetd >/dev/null 2>&1; then
    fail 'A separate tailnetd process is running. Stop it before migrating.'
fi
if pidof tailscaled >/dev/null 2>&1 && [ ! -x /etc/init.d/tailscale ]; then
    fail 'Existing tailscaled is not managed by /etc/init.d/tailscale.'
fi
[ -z "$(uci changes tailscale)" ] && [ -z "$(uci changes firewall)" ] ||
    fail 'Resolve pending Tailscale and firewall UCI changes before installing.'
fw4 check >/dev/null || fail 'Existing firewall configuration does not validate.'

# ARM64 tarballs are built from the same generic static binary. Prefer the
# advertised package architecture if available; fall back to generic ARM64.
case "$(uname -m)" in
    aarch64|arm64)
        arch=aarch64_generic
        arches=''
        if command -v opkg >/dev/null; then arches=$(opkg print-architecture 2>/dev/null || true); fi
        if command -v apk >/dev/null; then arches="$arches $(apk --print-arch 2>/dev/null || true)"; fi
        if printf '%s\n' "$arches" | grep -qw aarch64_cortex-a53; then arch=aarch64_cortex-a53; fi
        ;;
    x86_64) arch=x86_64 ;;
    *) fail 'Unsupported CPU architecture (requires 64-bit ARM or x86-64).' ;;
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
    final=$(curl -fsSL --max-time 30 -o /dev/null -w '%{url_effective}' "$(url "$repo/releases/latest")")
    tag=${final##*/}
fi
case "$tag" in v[0-9]*) ;; *) fail 'Invalid release tag. Set VERSION explicitly if the proxy hides redirects.';; esac
case "$tag" in *[!a-zA-Z0-9.+~-]*) fail 'Invalid release tag.';; esac
asset="tailscale-openwrt-${tag#v}-linux-$arch.tar.gz"
base="$repo/releases/download/$tag"
umask 077
work_base=${WORK_DIR:-/tmp}
backup_base=${BACKUP_DIR:-/tmp}
[ -d "$work_base" ] && [ -d "$backup_base" ] || fail 'WORK_DIR and BACKUP_DIR must be existing directories.'
work_base=$(CDPATH= cd -- "$work_base" && pwd -P)
backup_base=$(CDPATH= cd -- "$backup_base" && pwd -P)
for directory in "$work_base" "$backup_base"; do
    case "$directory/" in
        /etc/tailscale/*|/etc/tailnetd/*)
            fail 'Do not store work or backup directories inside a Tailscale identity directory.' ;;
    esac
done
work=$(mktemp -d "$work_base/tailscale-install.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
curl -fsSL --max-time 180 "$(url "$base/SHA256SUMS")" -o "$work/SHA256SUMS"
expected=$(awk -v name="$asset" '$2 == name { print $1 }' "$work/SHA256SUMS")
if [ -z "$expected" ] && [ "$arch" = aarch64_cortex-a53 ]; then
    arch=aarch64_generic
    asset="tailscale-openwrt-${tag#v}-linux-$arch.tar.gz"
    expected=$(awk -v name="$asset" '$2 == name { print $1 }' "$work/SHA256SUMS")
fi
[ "${#expected}" -eq 64 ] || fail 'Release manifest has no unique checksum for the selected architecture.'
curl -fsSL --max-time 180 "$(url "$base/$asset")" -o "$work/$asset"
actual=$(sha256sum "$work/$asset")
[ "${actual%% *}" = "$expected" ] || fail 'SHA-256 verification failed.'
mkdir "$work/data"
tar -xzf "$work/$asset" -C "$work/data"
rm -f "$work/$asset"
required=$(du -sk "$work/data" | awk '{ print $1 + 1024 }')
overlay=/
[ ! -d /overlay/upper ] || overlay=/overlay
available=$(df -Pk "$overlay" | awk 'NR == 2 { print $4 }')
[ "${available:-0}" -ge "$required" ] || fail "Need at least $required KiB free on $overlay."

files='usr/sbin/tailscaled usr/sbin/tnet usr/sbin/tailscale etc/init.d/tailscale etc/init.d/tailscale-settings'
luci=0
if installed luci-app-tailscale || installed luci-app-tailscale-community ||
   installed luci-app-tailscale-openwrt ||
   [ -f /usr/share/rpcd/ucode/tailscale.uc ] ||
   [ -f /www/luci-static/resources/view/tailscale.js ]; then
    luci=1
    files="$files usr/share/rpcd/ucode/tailscale.uc www/luci-static/resources/view/tailscale.js"
    for path in usr/share/luci/menu.d/luci-app-tailscale-community.json usr/share/rpcd/acl.d/luci-app-tailscale-community.json; do
        [ ! -f "$work/data/$path" ] || files="$files $path"
    done
    printf '%s\n' 'Existing LuCI integration will be patched; re-run this installer after any LuCI package update.'
fi
config=etc/config/tailscale
# Never replace an existing configuration, including a symlink.
if ! exists "/$config"; then
    files="$files $config"
    # Fresh tarball installations are inert until the operator configures
    # routing and enables the services explicitly.
    cat > "$work/data/$config" <<'UCI'
config tailscale 'settings'
    option enabled '0'
    option service_enabled '0'
    option port '41641'
    option fw_mode 'nftables'
    option accept_dns '0'
    option accept_routes '0'
    option access 'none'
UCI
    chmod 0644 "$work/data/$config"
fi
for path in $files; do
    [ -f "$work/data/$path" ] && [ ! -L "$work/data/$path" ] ||
        fail "Release is missing a regular file: $path"
    [ ! -d "/$path" ] || fail "Destination is a directory: /$path"
done
for path in usr/sbin/tailscaled usr/sbin/tnet usr/sbin/tailscale etc/init.d/tailscale etc/init.d/tailscale-settings; do
    [ -x "$work/data/$path" ] || fail "Release file is not executable: $path"
done

# Record actual service state, preserving disabled/stopped installations.
old_main=0
old_listener=0
main_enabled=0
main_running=0
listener_enabled=0
listener_running=0
if [ -x /etc/init.d/tailscale ]; then
    old_main=1
    main_enabled=0
    main_running=0
    if /etc/init.d/tailscale enabled; then main_enabled=1; fi
    if /etc/init.d/tailscale running || pidof tailscaled >/dev/null 2>&1; then main_running=1; fi
fi
if [ -x /etc/init.d/tailscale-settings ]; then
    old_listener=1
    listener_enabled=0
    listener_running=0
    if /etc/init.d/tailscale-settings enabled; then listener_enabled=1; fi
    if /etc/init.d/tailscale-settings running; then listener_running=1; fi
elif [ "$old_main" = 1 ]; then
    listener_enabled=$main_enabled
    listener_running=$main_enabled
fi

# Do not stop a working installation when the supported routing scopes
# cannot be identified. Fresh installations remain stopped for review.
if [ "$main_running" = 1 ]; then
    access=$(uci -q get tailscale.settings.access || printf '%s' 'lan_ac_ts ts_ac_lan')
    case " $access " in
        *" lan_ac_ts "*|*" ts_ac_lan "*)
            if ! uci show firewall | grep -Eq "\.name='?lan'?$"; then
                fail 'No firewall zone named lan. Configure compatible routing scopes before installing.'
            fi ;;
    esac
    case " $access " in
        *" ts_ac_wan "*)
            if ! uci show firewall | grep -Eq "\.name='?wan'?$"; then
                fail 'No firewall zone named wan. Configure compatible routing scopes before installing.'
            fi ;;
    esac
fi

backup=$(mktemp -d "$backup_base/tailscale-backup-$(date +%Y%m%d%H%M%S).XXXXXX")
backup_paths="$files etc/config/tailscale etc/config/firewall etc/tailscale etc/tailnetd"
# Include absent paths in a distinct manifest; a manual restore can then
# remove files introduced by this installation, without model-specific paths.
for path in $backup_paths; do
    if exists "/$path"; then
        printf '%s\n' "$path"
    else
        printf '%s\n' "$path" >> "$backup/ABSENT"
    fi
done | sort -u > "$backup/PRESENT"
touch "$backup/ABSENT"
sort -u "$backup/ABSENT" > "$backup/ABSENT.sorted"
mv -f "$backup/ABSENT.sorted" "$backup/ABSENT"
printf 'main_enabled=%s\nmain_running=%s\nlistener_enabled=%s\nlistener_running=%s\nold_main=%s\nold_listener=%s\n' \
    "$main_enabled" "$main_running" "$listener_enabled" "$listener_running" "$old_main" "$old_listener" > "$backup/SERVICES"
# The backup must be complete and checked before stopping the current service.
# Both identity directories are left untouched by the installer.
tar -cf "$backup/files.tar" -C / -T "$backup/PRESENT"
(cd "$backup" && sha256sum files.tar PRESENT ABSENT SERVICES > SHA256SUMS && sha256sum -c SHA256SUMS)
printf 'Backup: %s (copy privately off the router before reboot if on tmpfs)\n' "$backup"

# Stage every replacement on the destination filesystem before stopping.
staged=''
cleanup() {
    for path in $staged; do rm -f "/$path.tailscale-new.$$"; done
    rm -rf "$work"
}
trap cleanup EXIT
for path in $files; do
    mkdir -p "/${path%/*}"
    cp -p "$work/data/$path" "/$path.tailscale-new.$$"
    staged="$staged $path"
done

# Once cutover starts, failures are visible with an exact recovery directory.
trap 'rc=$?; cleanup; if [ "$rc" -ne 0 ]; then printf "Installation stopped. For recovery use %s and README.md (LAN SSH).\n" "$backup" >&2; fi' EXIT
for service in tailscale-settings tailscale; do
    if [ -x "/etc/init.d/$service" ]; then "/etc/init.d/$service" stop; fi
done
i=0
while pidof tailscaled >/dev/null 2>&1; do
    [ "$i" -lt 30 ] || fail 'Existing tailscaled is still running.'
    sleep 1
    i=$((i + 1))
done
for path in $files; do
    mv -f "/$path.tailscale-new.$$" "/$path"
done
if [ "$main_enabled" = 1 ]; then /etc/init.d/tailscale enable; else /etc/init.d/tailscale disable; fi
if [ "$listener_enabled" = 1 ]; then /etc/init.d/tailscale-settings enable; else /etc/init.d/tailscale-settings disable; fi
if [ "$listener_running" = 1 ]; then /etc/init.d/tailscale-settings start; fi
if [ "$main_running" = 1 ]; then
    /etc/init.d/tailscale start
    if ! tailscale status --json | jsonfilter -e '@.BackendState' | grep -qx Running; then
        printf '%s\n' 'Check service status and logs. If authentication is needed, run tailscale up.'
    fi
fi
[ "$luci" = 0 ] || /etc/init.d/rpcd restart
printf '%s\n' "Installed $tag ($arch). Existing identity and UCI configuration were preserved."
