#!/usr/bin/env python3
"""Exercise the shipped recovery/ownership functions and CLI against a disposable root.
See tests/README.md for OpenWrt userspace tests and hardware-only acceptance.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest

SRC = Path(__file__).resolve().parents[1]
SHELL = os.environ.get("TEST_SHELL", "sh")
SAMPLE = dict(format="xray-geo/config", version=2, enabled=True, mode="transparent",
              device="lab-lan", policy="fail-closed", address="127.0.0.1", port=12347,
              profile="vless://11111111-2222-4333-8444-555555555555@example.org:443?type=xhttp&security=tls\n",
              rules="example.org\n", legacy=None)

class Recovery(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        s = (SRC / "xray-geo.sh").read_text()
        # Paths are changed only in the disposable test copy, not by runtime env variables.
        for path in ["/etc/", "/usr/bin/", "/usr/sbin/", "/usr/share/", "/lib/upgrade/",
                     "/var/lock", "/var/run", "/sys/class/net", "/tmp/xray-geo."]:
            s = s.replace(path, str(self.root) + path)
        self.fns, self.entry = s.split('\n[ "$#" -gt 0 ] || { usage; exit 1; }', 1)
        self.fns += '\nid() { echo 0; }\n'
        self.state = self.root / "etc/xray-geo"
        self.state.mkdir(parents=True)
        for directory in ["usr/bin","usr/sbin","var/lock","var/run","sys/class/net/lab-lan","etc/rc.d",
                          "etc/nftables.d","etc/config","etc/init.d","etc/hotplug.d/iface","lib/upgrade/keep.d","tmp"]:
            (self.root/directory).mkdir(parents=True, exist_ok=True)
        self.archive = self.root / "portable.json"
        self.saved = self.state / "saved.json"

    def runsh(self, body, args=(), override="", cli=False):
        script = self.fns + "\n" + override + "\n" + (self.entry if cli else "") + "\n" + body
        return subprocess.run([SHELL, "-s", "--", *args], input=script, text=True, capture_output=True,
                              env={**os.environ, "TESTROOT": str(self.root)})

    def test_default_and_open_policy(self):
        body='mode=transparent; lan_device=lab-lan; failure_policy=fail-open; render_firewall'
        r=self.runsh(body); self.assertEqual(r.returncode,0,r.stderr)
        self.assertNotIn('meta l4proto { tcp, udp } counter drop',r.stdout)
        self.assertIn('xray_geo_forward_guard',r.stdout)
        r=self.runsh(body.replace('fail-open','fail-closed'))
        self.assertIn('meta l4proto { tcp, udp } counter drop',r.stdout)
        self.assertNotIn('tproxy ip to',r.stdout)

    def test_keeper_contains_itself_and_explicit_start_links(self):
        r=self.runsh("render_keep")
        self.assertEqual(r.returncode,0,r.stderr)
        for s in ["lib/upgrade/keep.d/xray-geo","etc/rc.d/S95xray-geo","etc/rc.d/K10xray-geo",
                  "etc/hotplug.d/iface/99-xray-geo","usr/bin/xray-geo","etc/xray-geo/"]:
            self.assertIn(s,r.stdout)
        self.assertNotIn("usr/bin/xray\n",r.stdout)
        self.assertEqual(len(r.stdout.splitlines()),len(set(r.stdout.splitlines())))

    def test_unknown_uci_is_not_stock(self):
        for text in ["config xray 'enabled'\n option enabled '0'\n",
                     "config xray 'enabled'\n option enabled '0'\nconfig xray 'config'\n option confdir '/etc/another'\n"]:
            (self.root/"etc/config/xray").write_text(text)
            r=self.runsh("classify_uci")
            self.assertEqual(r.stdout.strip(),"foreign",r.stderr)

    def test_bundle_rejects_bad_type_version_traversal_and_extra_keys(self):
        for chang in [dict(version=99),dict(device="../wan"),dict(enabled="true"),dict(policy="other"),
                      {"../../etc/passwd":"x"},dict(address="::1")]:
            self.archive.write_text(json.dumps({**SAMPLE,**chang}))
            r=self.runsh('bundle_tool check "$1"', [str(self.archive)])
            self.assertNotEqual(r.returncode,0)
            self.assertNotIn("11111111",r.stderr+r.stdout)

    def test_portable_backup_round_trip_is_private_and_never_extracts_paths(self):
        self.saved.write_text(json.dumps(SAMPLE))
        r=self.runsh('work="$TESTROOT/tmp"; portable_backup "$1"', [str(self.archive)])
        self.assertEqual(r.returncode,0,r.stderr)
        self.assertEqual(self.archive.stat().st_mode & 0o777,0o600)
        self.assertEqual(json.loads(self.archive.read_text()),SAMPLE)
        r=self.runsh('bundle_tool fields "$1"', [str(self.archive)])
        self.assertEqual(r.returncode,0,r.stderr)
        self.assertIn("lab-lan",r.stdout)
        self.assertNotIn("11111111",r.stdout)

if __name__=="__main__":
    unittest.main()
