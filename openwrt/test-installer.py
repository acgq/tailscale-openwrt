#!/usr/bin/env python3
"""Exercise the public entry point with isolated filesystem and command fixtures."""
import hashlib
import os
from pathlib import Path
import subprocess
import tarfile
import tempfile
import unittest

SOURCE = Path(__file__).with_name("install.sh").read_text()
FILES = "usr/sbin/tailscaled usr/sbin/tnet usr/sbin/tailscale etc/init.d/tailscale etc/init.d/tailscale-settings etc/config/tailscale usr/share/rpcd/ucode/tailscale.uc www/luci-static/resources/view/tailscale.js".split()

class InstallerTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.env = dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", VERSION="v1-test",
                        HOME=str(self.root), FIXTURE=str(self.root))
        for directory in ["tmp", "overlay/upper", "etc/config", "dev/net"]:
            (self.root / directory).mkdir(parents=True)
        self.put("etc/openwrt_release", "DISTRIB_ID=OpenWrt")
        self.put("etc/config/firewall", "original firewall")
        self.put("dev/net/tun", "")  # test substitute for the real device check
        for name, body in {
            "id": "echo 0",
            "uname": "echo ${MACHINE:-aarch64}",
            "fw4": "exit 0", "ip": "exit 0", "nft": "exit 0", "uci": "exit 0",
            "jsonfilter": "cat", "pidof": "exit 1", "tailscale": "echo Running",
            "opkg": '''case "$1" in
list-installed) [ "${MANAGED:-}" = "$2" ] && printf '%s - 1\n' "$2";;
print-architecture) echo 'arch aarch64_cortex-a53 10';;
search) exit 1;;
esac''',
            "apk": "exit 1",
            "df": "printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\\nmock 100000 1 99999 1%% /\\n'",
            "curl": '''for last do :; done
while [ "$1" != "-o" ]; do shift; done
cp "$FIXTURE/${last##*/}" "$2"''',
        }.items():
            self.put(f"bin/{name}", "#!/bin/sh\n" + body + "\n", True)
        service = '''#!/bin/sh
echo "$(basename "$0") $1" >> "$FIXTURE/service.log"
case "$1" in enabled|running) exit 1;; *) exit 0;; esac
'''
        build = self.root / "payload"
        for path in FILES:
            dest = build / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(service if path.startswith("etc/init.d/") else "new file")
            dest.chmod(0o755 if path.startswith(("usr/sbin/", "etc/init.d/")) else 0o644)
        self.asset = self.root / "tailscale-openwrt-1-test-linux-aarch64_cortex-a53.tar.gz"
        with tarfile.open(self.asset, "w:gz") as tar:
            for path in FILES:
                tar.add(build / path, arcname=path)
        self.put("SHA256SUMS", f"{hashlib.sha256(self.asset.read_bytes()).hexdigest()}  {self.asset.name}\n")
        # Rewrite only absolute router paths in a private copy. Everything else,
        # including the installer control flow, real tar/cp/sha256sum, is unchanged.
        script = SOURCE.replace("-c /dev/net/tun", "-f /dev/net/tun")
        import re
        script = re.sub(r'(?<![\w/])/(?:etc/|dev/|usr/|www/|overlay|tmp|\$path|\$config|\$\{path%/\*\})',
                        lambda m: str(self.root) + m.group(), script)
        script = script.replace("overlay=/\n", f"overlay={self.root}\n")
        script = script.replace(" -C / -T ", f" -C {self.root} -T ")
        self.put("installer.sh", script, True)

    def put(self, path, data, executable=False):
        p = self.root / path
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(data)
        if executable:
            p.chmod(0o755)
    def run_install(self, **settings):
        return subprocess.run(["sh", str(self.root / "installer.sh")],
                              text=True, capture_output=True,
                              env=dict(self.env, **settings))
    def test_fresh_install_is_inert(self):
        r = self.run_install()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("aarch64_cortex-a53", r.stdout)
        self.assertIn("option enabled '0'", (self.root / "etc/config/tailscale").read_text())
        log = (self.root / "service.log").read_text()
        self.assertNotIn(" start", log)
        self.assertNotIn(" enable", log)
        backup, = (self.root / "tmp").glob("tailscale-backup-*")
        self.assertIn("usr/sbin/tailscaled", (backup / "ABSENT").read_text())
        self.assertIn("etc/config/firewall", (backup / "PRESENT").read_text())
    def test_managed_install_rejected(self):
        r = self.run_install(MANAGED="tailscale")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("package manager", r.stderr)
        self.assertFalse((self.root / "usr/sbin/tailscaled").exists())
    def test_unsupported_architecture(self):
        r = self.run_install(MACHINE="mips")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("Unsupported CPU architecture", r.stderr)
        self.assertFalse((self.root / "service.log").exists())
    def test_x86_64(self):
        name = self.asset.name.replace("aarch64_cortex-a53", "x86_64")
        self.asset.rename(self.root / name)
        self.put("SHA256SUMS", f"{hashlib.sha256((self.root / name).read_bytes()).hexdigest()}  {name}\n")
        r = self.run_install(MACHINE="x86_64")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("(x86_64)", r.stdout)
    def test_generic_fallback(self):
        name = self.asset.name.replace("aarch64_cortex-a53", "aarch64_generic")
        self.asset.rename(self.root / name)
        self.put("SHA256SUMS", f"{hashlib.sha256((self.root / name).read_bytes()).hexdigest()}  {name}\n")
        r = self.run_install()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("(aarch64_generic)", r.stdout)
    def test_bad_checksum_rejected(self):
        self.put("SHA256SUMS", "0" * 64 + "  " + self.asset.name + "\n")
        r = self.run_install()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("SHA-256 verification failed", r.stderr)
        self.assertFalse((self.root / "service.log").exists())
    def test_upgrade_preserves_config_state_and_disabled_service(self):
        # Old disabled service responds successfully to stop.
        self.put("etc/init.d/tailscale", "#!/bin/sh\n[ \"$1\" = stop ]\n", True)
        self.put("etc/config/tailscale", "custom configuration")
        self.put("etc/tailscale/tailscaled.state", "Go identity")
        self.put("etc/tailnetd/key", "Rust identity")
        r = self.run_install()
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertEqual((self.root / "etc/config/tailscale").read_text(), "custom configuration")
        self.assertEqual((self.root / "etc/tailnetd/key").read_text(), "Rust identity")
        backup, = (self.root / "tmp").glob("tailscale-backup-*")
        with tarfile.open(backup / "files.tar") as tar:
            self.assertEqual(tar.extractfile("etc/tailscale/tailscaled.state").read(), b"Go identity")
        self.assertNotIn(" start", (self.root / "service.log").read_text())

if __name__ == "__main__":
    unittest.main()
