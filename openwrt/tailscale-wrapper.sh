#!/bin/sh
exec /usr/sbin/tnet --socket /var/run/tailscale/tailscaled.sock "$@"
