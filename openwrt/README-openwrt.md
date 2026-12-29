# OpenWrt installation and historical Redmi AX6 trial

## General installation and migration

Use native packages only: IPK for opkg or APK v3 for OpenWrt 25.12 apk. Select the matching architecture with `opkg print-architecture` or `apk --print-arch`; verify release SHA256SUMS. Install the core and optional same-version LuCI adapter. APKs are unsigned local release artifacts: after verification use `apk add --allow-untrusted ./<core>.apk ./<luci>.apk` (omit LuCI if not needed). This exception is for verified local files only. Do not use force-overwrite or global signature bypass. For IPK use `opkg install ./<core>.ipk ./<luci>.ipk`.

Before migration, connect via LAN SSH, record original packages and versions, save their original packages, record enabled/running services, and copy /etc/config/tailscale, /etc/config/firewall, /etc/tailscale and /etc/tailnetd (if present) to private off-router storage. Do not mix the incompatible Go and Rust identity directories. Stop and disable other Tailscale services, including the historical tailnetd trial. Confirm no tailscaled/tailnetd process remains.

If replacing a Go or incompatible LuCI package, use the original package manager to remove conflicting packages without forced removal or violating dependencies. Preserve original package files for recovery. Do not proceed if package ownership is unclear.

For legacy unmanaged tarball installs, do **not** reinstall over the old unmanaged binaries. After backup and shutdown, examine ownership (opkg search or apk info --who-owns); move aside only old, unowned paths from the former install: /usr/sbin/tailscaled, /usr/sbin/tnet, /usr/sbin/tailscale, /etc/init.d/tailscale, /etc/init.d/tailscale-settings and, if the old installer added them, the LuCI RPC/view/menu/ACL files. Leave /etc/config/tailscale, /etc/config/firewall, /etc/tailnetd and /etc/tailscale untouched. If the older tar installer overlaid an existing LuCI package, remove/reinstall the owning package with the manager rather than moving its files manually. Review any old temporary backup; a router reboot may already have deleted it. The old install.sh now only displays migration guidance.

For native upgrades, stop the daemon first and install the matching core/LuCI versions together. Installation does not automatically start or restart Tailscale. Fresh config disables the service and automatic forwarding. Package manager config preservation and sysupgrade keep metadata cover /etc/config/tailscale and /etc/tailnetd; always keep an independent backup and review .apk-new or opkg conffile changes. Restore the old recorded service state after reviewing configuration.

The firewall helper assumes zones lan and wan. Configure the actual LAN CIDR via tailscale.settings.lan_masq_src when necessary. For fresh activation review firewall and UCI first, set enabled and service_enabled to 1, commit tailscale, then explicitly enable/start /etc/init.d/tailscale and the optional /etc/init.d/tailscale-settings listener. Login using tailscale up if necessary. Check both traffic directions before advertising new routes. If installation fails, restore the exact original package versions via the package manager, original private config/state, and recorded boot/running status; verify firewall before reloading. Do not install another device's backup.

## Historical AX6 trial notes

The remainder records the original single-device development trial and measurements, not a generic command sequence for another board.

Use a LAN SSH session to `root@<router-ip>`. The Rust engine and the Go daemon share Linux policy routing table 52, rule priorities, and netfilter chain names. Use one active kernel-TUN daemon at a time in the router's network namespace.

## Build on the Mac

From the repository root:

```sh
openwrt/build-router.sh --test
openwrt/build-router.sh
out=openwrt/dist
file "$out/tailnetd" "$out/tnet"
wc -c "$out/tailnetd" "$out/tnet"
shasum -a 256 "$out/tailnetd" "$out/tnet"
```

The build caches the engine source archive for the exact revision in the daemon manifest. It applies the patches in `patches/` to a fresh extraction, redirects the pinned engine dependencies in a temporary daemon copy, disables the engine `portmapper` feature and `rustls` internal logging, caps `tracing` to `release_max_level_info`, adds the size profile (`opt-level = "z"`, `lto = "fat"`, `codegen-units = 1`, `panic = "abort"`, `strip = true`), and strips DWARF unwind tables (`.eh_frame` / `.eh_frame_hdr` / `.gcc_except_table`, keeping `crtbegin`/`crtend` sentinels) at link time. The checked-in Cargo manifest and lockfile stay upstream-shaped.

The endpoint startup patch seeds the control runner from the current UDP socket after it subscribes to endpoint updates. This covers restarts where the direct actor publishes the first endpoint list before control is listening. The zstd map-stream patch releases `zrip::DecompressContext` after each netmap frame instead of pinning its decode workspace in RAM across idle long-poll waits.

To sync an existing branch with the daemon upstream, run `git fetch upstream && git rebase upstream/main`. Follow the upstream daemon's engine pin. For an intentional engine bump, update the engine dependency pins and lockfile together, then refresh the patches against that revision. Run the regression tests and rebuild after rebasing. A patch that no longer applies stops the build before compilation.

For ELF verification, check for the absence of a program interpreter and shared library dependencies with Linux `readelf -lW` and `readelf -dW`. Keep both binaries uncompressed.

Stage the build on the router's tmpfs:

```sh
ssh -o BatchMode=yes 'root@<router-ip>' 'umask 077; mkdir -p /tmp/tailnetd-test'
scp -O -o BatchMode=yes "$out/tailnetd" "$out/tnet" 'root@<router-ip>:/tmp/tailnetd-test/'
```

Linux TUN mode uses `/dev/net/tun` and full iproute2. The engine invokes `ip` and `nft` through PATH. This router has both and already has IPv4 forwarding enabled.

## Authenticated routing trial in /tmp

On this AX6, Honk's direct rule matches the name `tailscaled`. For the trial, stage the Rust daemon as an actual executable named `/tmp/tailnetd-test/tailscaled` (copy `openwrt/dist/tailnetd` to that path after stopping any trial instance using it). This gives the main process that name as well as an executable path with that basename. Set `TAILNETD_THREAD_NAME=tailscaled` to give Tokio worker and blocking threads the same name. Leaving the variable unset preserves Tokio's default naming.

Set `TAILNETD_ENABLE_IPV6=1` on this dual-stack WAN to enable native IPv6 underlay discovery and dialing. The engine attempts a dual-stack UDP socket, includes usable global IPv6 addresses in its endpoint advertisement, and falls back to IPv4 if the dual-stack bind fails. The default remains IPv4-only underlay when the variable is unset.

Run this during a maintenance window. Start two LAN SSH sessions. In the first, stop the Go service and check that its process and policy routing are gone. If either check fails, restore Go and investigate before starting Rust.

```sh
cd /tmp/tailnetd-test
/etc/init.d/tailscale stop
pidof tailscaled
ip -4 route show table 52
ip -4 rule show
ip -6 rule show
```

When the Go process and its rules are gone, run Rust in the foreground in the first session:

```sh
umask 077
TS_RS_EXPERIMENT=this_is_unstable_software TS_DEBUG_FIREWALL_MODE=nftables \
    TAILNETD_NO_MLOCK=1 TAILNETD_ENABLE_IPV6=1 TAILNETD_THREAD_NAME=tailscaled \
    TAILNETD_RUNTIME=current_thread TAILNETD_MAX_BLOCKING_THREADS=2 \
    TAILNETD_BLOCKING_KEEP_ALIVE_SECS=5 TAILNETD_THREAD_STACK_SIZE=524288 \
    TS_DISABLE_PORTMAPPER=1 \
  ./tailscaled --statedir "$PWD/state" --socket "$PWD/tailnetd.sock" \
  --tun tailscale0 --port 41642
```

In the second session, request browser login and set routing preferences:

```sh
cd /tmp/tailnetd-test
./tnet --socket "$PWD/tailnetd.sock" up --hostname=openwrt-router \
  --advertise-routes=192.168.10.0/24 --accept-routes=true \
  --accept-dns=false --advertise-exit-node=false --netfilter-mode=on
```

Complete the login URL and approve the new node's `192.168.10.0/24` advertisement in the tailnet admin console if required. Temporarily disable the old node's approval for that prefix if needed to make the test peer select Rust. Use the new tailnet IP to identify the Rust node if the control plane adds a suffix to its name.

As soon as the node connects, verify that the connected LAN prefix stays on `br-lan` in `main` and stays out of table 52. The pre-login table alone cannot validate this because the engine has yet to apply the network map.

The engine patches keep connected LAN routes out of table 52 and deliver approved native inbound subnet packets through the kernel TUN after the tailnet packet filter. Test both the router's tailnet IP and a LAN destination from a remote peer.

### LAN-client egress to the two remote subnets

The AX6 trial uses IPv4 masquerading only for LAN clients going to the two accepted remote subnets. This makes replies return to the AX6 tailnet IP. Both Go and Rust's own subnet SNAT rules mark packets arriving **from** `tailscale0` and do not cover this direction.

The temporary trial rule is in `ip nat POSTROUTING` and is identified by comment `ax6-trial-lan-snat`. For a persistent fw4 setup, put the following rule in a firewall-managed nftables include at `chain-pre` for `inet fw4 srcnat`. Keep the interface and both address scopes. Remove the trial rule by its handle after loading the equivalent fw4 include.

```nft
ip saddr 192.168.10.0/24 ip daddr { 192.168.31.0/24, 192.168.50.0/24 } oifname "tailscale0" counter masquerade
```

```sh
./tnet --socket "$PWD/tailnetd.sock" status
ip -4 addr show dev tailscale0
ip -4 route show table main dev br-lan
ip -4 route show table 52
ip -4 rule show
nft list table ip filter
nft list table ip nat
```

Check that both `192.168.31.0/24` and `192.168.50.0/24` use the Rust TUN. From a LAN client, reach a known host in each remote subnet. From a remote tailnet peer, reach a known LAN host behind the AX6. Check the daemon log for netfilter errors and record `VmRSS`, `RssAnon`, `RssFile`, `VmSize`, `VmData`, `VmSwap`, `VmLck` and `Threads` under authenticated idle and forwarding load. The router settings skip process-wide memory locking while preserving coredump and ptrace protections. They run Tokio in single-threaded `current_thread` mode (`TAILNETD_RUNTIME=current_thread`), cap blocking threads at 2 with a 5 s keep-alive and 512 KiB stacks (`TAILNETD_MAX_BLOCKING_THREADS=2`, `TAILNETD_BLOCKING_KEEP_ALIVE_SECS=5`, `TAILNETD_THREAD_STACK_SIZE=524288`), name all threads `tailscaled` for Honk's `pname(tailscaled)` rule, and disable gateway port-mapping probes (`TS_DISABLE_PORTMAPPER=1`).

To end the foreground trial, press Ctrl-C in the first session and wait for Rust to exit. For a detached trial, read `/tmp/tailnetd-test/tailnetd.pid`, verify that `/proc/<pid>/exe` points to `/tmp/tailnetd-test/tailnetd`, then send that PID SIGTERM and wait for it to exit. Restore the old node's route approval if changed and disable the Rust advertisement if ending the trial. Start Go and verify both remote routes and a remote-to-LAN connection again.

```sh
/etc/init.d/tailscale start
ip -4 route show table 52
```

## Persistent cutover after a successful trial

Check `df -k /overlay` before installation. Use the size output of the current build to budget for the daemon, state and filesystem headroom. Install the daemon only and use `tnet` from `/tmp/tailnetd-test`, restaging it from the Mac after reboot. Keep the Go binary, init script and state file available for rollback.

From the Mac, stage the init script with `scp -O -o BatchMode=yes openwrt/tailnetd.init 'root@<router-ip>:/tmp/tailnetd-test/tailnetd.init'`. Then on the router:

```sh
cd /tmp/tailnetd-test
umask 077
mkdir -p /etc/tailnetd/state
chmod 0700 /etc/tailnetd /etc/tailnetd/state
cp -f tailnetd /usr/sbin/tailnetd
cp -f tailnetd.init /etc/init.d/tailnetd
chmod 0755 /usr/sbin/tailnetd /etc/init.d/tailnetd
```

With the trial daemon stopped, reuse its authenticated identity by copying its state into the empty persistent state directory with `cp -pRf state/. /etc/tailnetd/state/`. Alternatively, enroll from fresh state with the same `tnet up` flags and the socket `/var/run/tailnetd/tailnetd.sock`. The service supplies `tailscale0`, UDP 41641, and nftables. The router already has IPv4 forwarding and a firewall zone for `tailscale0` with LAN forwarding in both directions.

```sh
/etc/init.d/tailscale stop
/etc/init.d/tailnetd start
./tnet --socket /var/run/tailnetd/tailnetd.sock status
logread -e tailnetd
```

Repeat both directions of the routing trial. After success, switch boot services with `/etc/init.d/tailscale disable` and `/etc/init.d/tailnetd enable`.

## Rollback

```sh
/etc/init.d/tailnetd stop
/etc/init.d/tailnetd disable
pidof tailnetd
```

Confirm Rust has exited, restore the Go node's route approval if changed, and disable the Rust route approval. If Rust left rules behind after an abnormal exit, inspect `ip rule show` and the nftables ruleset before proceeding. Then run:

```sh
/etc/init.d/tailscale enable
/etc/init.d/tailscale start
ip -4 route show table 52
```

## AX6 LuCI drop-in installation

The deployed service uses `/usr/sbin/tailscaled`, `/usr/sbin/tnet`, and the
`tailscale` wrapper. The service and its settings listener are
`openwrt/tailscale.init` and `openwrt/tailscale-settings.init`. The daemon
state lives in `/etc/tailnetd` and its socket is
`/var/run/tailscale/tailscaled.sock`.

LuCI's `tailscale.get_status` RPC calls `tailscale status --json`. It reads
`BackendState`, `TUN`, self addresses, and peer rows. The adapter keys peers
by their map key when Rust omits the Go-specific ID field. `get_settings`
reads live Rust preferences via `tailscale get all --json`. The subnet
picker still uses `ip -j route`. Save & Apply commits UCI and emits the
service reload event. The settings listener handles enabling a stopped
service so LuCI can bring it back. Login and logout remain explicit user
actions. This build does not offer Tailscale SSH, the Go web client, or a
peer-relay server through LuCI.

The init script and LuCI firewall action share `firewall_sync`. It uses
the named `tszone` on `tailscale0` and manages the three forwarding
sections from the UCI access list. `lan_ac_ts` enables IPv4 zone NAT for
LAN-to-tailnet traffic, scoped to the IPv4 subnet of the OpenWrt
network named `lan`. Set `tailscale.settings.lan_masq_src` to the LAN CIDR
when that network uses a different name. This Kwrt fw4 build renders IPv4 zone NAT as
`fullcone` when the global fullcone setting is enabled. Reloading fw4
recreates the rule. The original AX6 backup was local to that development trial; use your own device backup as described above. Keep it private.
