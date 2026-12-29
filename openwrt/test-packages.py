#!/usr/bin/env python3
"""Exercise real OpenWrt 25.12 apk-tools with fixture binaries, no live router."""
import hashlib
import io
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
APK_HOST = Path(os.environ["APK_HOST"]).resolve()
APK = APK_HOST / "bin/apk"

def run(*args, **kwargs):
    result = subprocess.run([str(a) for a in args], text=True, capture_output=True, **kwargs)
    if result.returncode:
        raise RuntimeError(result.stdout + result.stderr)
    return result.stdout

def pack(tag, arch, bins, out, luci=True):
    run(HERE / "package-release.sh", tag, arch, bins, out,
        env=dict(os.environ, APK_HOST=str(APK_HOST), PACKAGE_LUCI=str(int(luci))))

class PackageTest(unittest.TestCase):
    def test_formats_and_native_install(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            bins = base / "bins"
            bins.mkdir()
            for name in ("tailnetd", "tnet"):
                p = bins / name
                p.write_text("#!/bin/sh\nexit 0\n")
                p.chmod(0o755)
            packages = base / "packages"
            for arch in ("aarch64_cortex-a53", "aarch64_generic", "x86_64"):
                pack("v0.72.0-openwrt.5", arch, bins, packages,
                     luci=arch == "aarch64_cortex-a53")
            self.assertEqual(len(list(packages.glob("*.apk"))), 4)
            self.assertEqual(len(list(packages.glob("*.ipk"))), 4)
            self.assertFalse(list(packages.glob("*.tar.gz")))
            run("sha256sum", "-c", "SHA256SUMS", cwd=packages)
            for apk in packages.glob("*.apk"):
                run(APK, "verify", "--allow-untrusted", apk)
                dump = run(APK, "adbdump", apk)
                self.assertIn("version: 0.72.0-r5", dump)
                self.assertIn("user: root", dump)
                self.assertIn("group: root", dump)
                self.assertNotIn("user: agent", dump)
                # Architecture values themselves may contain underscores.
                expected = next(a for a in ("aarch64_cortex-a53", "aarch64_generic", "x86_64", "noarch") if apk.stem.endswith("_" + a))
                self.assertIn("arch: " + expected, dump)
            core_ipk = packages / "tailscale-openwrt_0.72.0-openwrt.5_x86_64.ipk"
            with tarfile.open(core_ipk) as outer:
                data = outer.extractfile("./data.tar.gz").read()
                ctl = outer.extractfile("./control.tar.gz").read()
                with tarfile.open(fileobj=io.BytesIO(data)) as tar:
                    self.assertIn("./usr/sbin/tailscaled", tar.getnames())
                    self.assertIn(b"option enabled '0'", tar.extractfile("./etc/config/tailscale").read())
                with tarfile.open(fileobj=io.BytesIO(ctl)) as tar:
                    self.assertEqual(tar.extractfile("./conffiles").read().strip(), b"/etc/config/tailscale")

            # Offline synthetic dependency packages; exercise the real solver and
            # extraction in a throwaway root, not a chroot or live device.
            deps = []
            for name in ("libc", "ca-bundle", "kmod-tun", "firewall4",
                         "ip-full", "jsonfilter", "luci-base", "ucode"):
                path = base / (name + ".apk")
                run(APK, "mkpkg", "--info", "name:" + name, "--info", "version:1-r0",
                    "--info", "arch:noarch", "--output", path)
                deps.append(path)
            root = base / "root"
            root.mkdir()
            argv = [APK, "--root", root, "--arch", "x86_64", "--allow-untrusted",
                    "--network=no", "--root-tmpfs=no", "add", "--scripts=no"]
            core = packages / "tailscale-openwrt_0.72.0-openwrt.5_x86_64.apk"
            luci = packages / "luci-app-tailscale-openwrt_0.72.0-openwrt.5_noarch.apk"
            run(*argv, "--initdb", "--usermode", *deps, core, luci)
            cfg = root / "etc/config/tailscale"
            self.assertIn("option enabled '0'", cfg.read_text())
            self.assertTrue((root / "usr/sbin/tailscaled").exists())
            self.assertTrue((root / "www/luci-static/resources/view/tailscale.js").exists())
            meta = root / "lib/apk/packages"
            expected = hashlib.sha256(cfg.read_bytes()).hexdigest()
            self.assertEqual((meta / "tailscale-openwrt.conffiles_static").read_text().strip(),
                             "/etc/config/tailscale " + expected)
            cfg.write_text("custom configuration\n")
            identity = root / "etc/tailnetd/state"
            identity.parent.mkdir()
            identity.write_text("private test state")
            update = base / "update"
            pack("v0.72.0-openwrt.6", "x86_64", bins, update)
            run(*argv, update / "tailscale-openwrt_0.72.0-openwrt.6_x86_64.apk",
                update / "luci-app-tailscale-openwrt_0.72.0-openwrt.6_noarch.apk")
            self.assertEqual(cfg.read_text(), "custom configuration\n")
            self.assertEqual(identity.read_text(), "private test state")
            run(APK, "--root", root, "--arch", "x86_64", "--allow-untrusted",
                "--network=no", "del", "--scripts=no", "luci-app-tailscale-openwrt")
            self.assertFalse((root / "www/luci-static/resources/view/tailscale.js").exists())
            self.assertTrue((root / "usr/sbin/tailscaled").exists())

    def test_retired_installer_non_mutating(self):
        result = subprocess.run(["sh", HERE / "install.sh"], text=True, capture_output=True)
        self.assertEqual(result.returncode, 2)
        self.assertIn("IPK", result.stderr)
        self.assertIn("APK", result.stderr)

if __name__ == "__main__":
    unittest.main()
