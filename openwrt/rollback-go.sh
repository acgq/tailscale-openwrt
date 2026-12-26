#!/bin/sh
set -eu
router=${1:?Usage: openwrt/rollback-go.sh root@<router-ip>}
backup=$(CDPATH= cd -- "$(dirname -- "$0")/backup-go-ax6" && pwd)
cd "$backup"
shasum -a 256 -c SHA256SUMS
shasum -a 256 -c SHA256SUMS.integration

ssh -o BatchMode=yes "$router" 'sh -s' <<'REMOTE'
set -eu
/etc/init.d/tailscale-settings stop || true
/etc/init.d/tailscale stop || true
for i in $(seq 1 30); do
    pidof tailscaled >/dev/null || break
    sleep 1
done
if pidof tailscaled >/dev/null; then
    echo "tailscaled has not stopped" >&2
    exit 1
fi
rm -f /usr/sbin/tailscaled /usr/sbin/tailscale /usr/sbin/tnet
REMOTE

files='usr/sbin/tailscaled usr/sbin/tailscale etc/init.d/tailscale etc/config/tailscale etc/tailscale/tailscaled.state etc/config/firewall etc/init.d/tailscale-settings usr/share/rpcd/ucode/tailscale.uc www/luci-static/resources/view/tailscale.js'
tar -cf - $files | ssh -o BatchMode=yes "$router" 'cd / && tar -xf -'
cat SHA256SUMS SHA256SUMS.integration |
    ssh -o BatchMode=yes "$router" 'cd / && sha256sum -c -'
ssh -o BatchMode=yes "$router" 'sh -s' <<'REMOTE'
set -eu
chmod 0755 /usr/sbin/tailscaled /etc/init.d/tailscale /etc/init.d/tailscale-settings
chmod 0600 /etc/tailscale/tailscaled.state
chmod 0644 /etc/config/firewall /etc/config/tailscale /usr/share/rpcd/ucode/tailscale.uc /www/luci-static/resources/view/tailscale.js
/etc/init.d/firewall reload
/etc/init.d/rpcd restart
/etc/init.d/tailscale enable
/etc/init.d/tailscale start
/etc/init.d/tailscale-settings enable
/etc/init.d/tailscale-settings start
REMOTE
