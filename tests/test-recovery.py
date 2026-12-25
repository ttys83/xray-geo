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
        self.assertIn('xray_geo_safe_forward_guard',r.stdout)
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

    def test_netbird_live_legacy_and_v2_migration(self):
        fixture=json.loads((SRC/"tests/fixtures/netbird-forward.json").read_text())
        table=self.root/"table.json"
        nft=self.root/"usr/sbin/nft"
        nft.write_text('#!/bin/sh\ncat "$TESTROOT/table.json"\n'); nft.chmod(0o755)
        firewall=self.root/"etc/nftables.d/95-xray-geo.nft"
        firewall.write_text((SRC/"tests/fixtures/1.4-transparent.nft").read_text().replace("lab-lan","br-lan"))
        # Exact OpenWrt 1.1.6 JSON captured from a router; do not strip the handles or counters.
        marker="xray-geo:v2"
        cases=[]
        cases.append(("legacy migration", fixture, True))
        import copy
        marked=copy.deepcopy(fixture)
        for obj in marked["nftables"]:
            item=obj.get("chain") or obj["rule"]
            if item.get("handle") not in (306,307): item["comment"]=marker
        # The 1.5.0 formerly used a marked forward base chain with the same injected rules.
        cases.append(("marked migration",marked,True))
        x=copy.deepcopy(marked)
        for obj in x["nftables"]:
            if "chain" in obj: obj["chain"].pop("comment",None)
        cases.append(("legacy object marked current rules",x,True))
        for expr, label in [
            ([{"accept":None}],"unconditional accept"),
            ([{"match":{"op":"==","left":{"meta":{"key":"iifname"}},"right":"eth0"}},{"counter":{"packets":1,"bytes":42}},{"accept":None}],"other interface"),
            ([{"match":{"op":"==","left":{"meta":{"key":"oifname"}},"right":"wt0"}},{"counter":{"packets":1,"bytes":42}},{"accept":None}],"broad outbound"),
            ([{"match":{"op":"==","left":{"meta":{"key":"iifname"}},"right":"wt0"}},{"counter":{"packets":1,"bytes":42}},{"drop":None}],"foreign drop")]:
            x=copy.deepcopy(marked)
            for obj in x["nftables"]:
                if obj.get("rule",{}).get("handle")==306: obj["rule"]["expr"]=expr
            cases.append((label,x,False))
        x=copy.deepcopy(marked)
        for obj in x["nftables"]:
            if obj.get("chain",{}).get("name")=="xray_geo_forward_guard": obj["chain"]["hook"]="postrouting"
        cases.append(("unexpected accept in new hook",x,False))
        x=copy.deepcopy(marked)
        x["nftables"].append(copy.deepcopy(next(o for o in x["nftables"] if o.get("rule",{}).get("handle")==306)))
        cases.append(("duplicate accept",x,False))
        for label, data, ok in cases:
            with self.subTest(label=label):
                table.write_text(json.dumps(data))
                result=self.runsh("live_checks",override="known_firewall() { return 0; }\nclassify_uci() { echo managed; }")
                self.assertEqual(result.returncode==0,ok,result.stderr)

    def test_netbird_safe_guard_hooks(self):
        self.assertIn("hook postrouting priority filter - 1", self.runsh("mode=transparent; lan_device=br-lan; render_firewall").stdout)
        self.assertIn("hook prerouting priority filter - 1", self.runsh("mode=proxy; lan_device=br-lan; address=192.0.2.1; port=1080; render_firewall").stdout)

    def test_netbird_old_proxy_and_ready_hook(self):
        nft=self.root/"usr/sbin/nft"; table=self.root/"table.json"
        nft.write_text('#!/bin/sh\ncat "$TESTROOT/table.json"\n'); nft.chmod(0o755)
        fw=self.root/"etc/nftables.d/95-xray-geo.nft"
        r=self.runsh("mode=proxy; lan_device=br-lan; address=192.0.2.1; port=1080; render_firewall")
        fw.write_text(r.stdout.replace("xray_geo_safe_","xray_geo_").replace("hook prerouting","hook input"))
        name="xray_geo_socks_input"
        mark="xray-geo:v2"
        chain={"family":"inet","table":"fw4","name":name,"handle":11,"type":"filter","hook":"input","prio":-1,"policy":"accept","comment":mark}
        injected={"chain":name,"handle":12,"expr":[{"match":{"op":"==","left":{"meta":{"key":"iifname"}},"right":"wt0"}},{"counter":{"packets":1,"bytes":42}},{"accept":None}]}
        guard={"chain":name,"handle":13,"comment":mark,"expr":[{"match":{"op":"!=","left":{"meta":{"key":"iifname"}},"right":"br-lan"}},{"match":{"op":"==","left":{"payload":{"protocol":"ip","field":"daddr"}},"right":"192.0.2.1"}},{"match":{"op":"==","left":{"payload":{"protocol":"tcp","field":"dport"}},"right":1080}},{"counter":{"packets":0,"bytes":0}},{"drop":None}]}
        table.write_text(json.dumps({"nftables":[{"chain":chain},{"rule":injected},{"rule":guard}]}))
        for cmd, expected in [("known_firewall",True),("live_checks",True),("guard_hook_current xray_geo_socks_input prerouting",False)]:
            p=self.runsh(cmd); self.assertEqual(p.returncode==0,expected,p.stderr)
        chain["hook"]="prerouting"
        table.write_text(json.dumps({"nftables":[{"chain":chain},{"rule":injected},{"rule":guard}]}))
        self.assertNotEqual(self.runsh("live_checks").returncode,0)
        self.assertNotEqual(self.runsh("guard_hook_current xray_geo_socks_input prerouting").returncode,0)
        table.write_text(json.dumps({"nftables":[{"chain":chain},{"rule":guard}]}))
        self.assertEqual(self.runsh("guard_hook_current xray_geo_socks_input prerouting").returncode,0)

    def test_original_manager_hash_is_recognized(self):
        f=self.root/"old"; f.write_text("test digest double")
        r=self.runsh('known_cli "$TESTROOT/old"',override="digest() { echo 79ddaa7e4b30d3fcb8207f9a87a4693f314d5a139fa5db643891bea9142fed0f; }")
        self.assertEqual(r.returncode,0,r.stderr)

    def test_openwrt_mode_without_stat_applet(self):
        src=self.state/"source"; dst=self.state/"dest"
        src.write_text("test data"); dst.write_text("test data"); dst.chmod(0o644)
        r=self.runsh('file_mode "$TESTROOT/etc/xray-geo/dest"',override="stat() { return 127; }")
        self.assertEqual(r.returncode,0,r.stderr); self.assertEqual(r.stdout.strip(),"644")
        r=self.runsh('atomic_file "$TESTROOT/etc/xray-geo/source" "$TESTROOT/etc/xray-geo/dest" 600',override="stat() { return 127; }")
        self.assertEqual(r.returncode,0,r.stderr); self.assertEqual(dst.stat().st_mode & 0o777,0o600)

    def test_failed_install_journal_proves_old_live_include(self):
        table=self.root/"table.json"
        table.write_text((SRC/"tests/fixtures/netbird-forward.json").read_text())
        nft=self.root/"usr/sbin/nft"
        nft.write_text('#!/bin/sh\ncat "$TESTROOT/table.json"\n'); nft.chmod(0o755)
        fw=self.root/"etc/nftables.d/95-xray-geo.nft"
        fw.write_text(self.runsh("mode=transparent; lan_device=br-lan; render_firewall").stdout)
        tx=self.state/".update";tx.mkdir()
        (tx/"format").write_text("xray-geo-update-v2\n")
        (tx/"11.file").write_text((SRC/"tests/fixtures/1.4-transparent.nft").read_text().replace("lab-lan","br-lan"))
        (tx/"candidate.sha256").write_text("f"*64+"\n")
        r=self.runsh("live_checks",override="classify_uci() { echo managed; }")
        self.assertEqual(r.returncode,0,r.stderr)

    def test_json_guard_ready_exact_not_numeric_text(self):
        import copy
        data=json.loads((SRC/"tests/fixtures/netbird-forward.json").read_text())
        rows=[]
        for item in data["nftables"]:
            item=copy.deepcopy(item); row=item.get("chain") or item["rule"]
            if row.get("handle") in (306,307,297): continue
            row["comment"]="xray-geo:v2"
            if row.get("name")=="xray_geo_forward_guard": row["hook"]="postrouting"
            rows.append(json.loads(json.dumps(item).replace("xray_geo_","xray_geo_safe_")))
        # Actual fw4 does not delete old chain objects or update their comments.
        for item in data["nftables"]:
            if "chain" in item: rows.append(copy.deepcopy(item))
            elif item.get("rule",{}).get("handle") in (306,307): rows.append(copy.deepcopy(item))
        nft=self.root/"usr/sbin/nft"; table=self.root/"table.json"
        nft.write_text('#!/bin/sh\ncase "$*" in *"-j list table"*) cat "$TESTROOT/table.json";; *) echo "numeric text irrelevant";; esac\n'); nft.chmod(0o755)
        table.write_text(json.dumps({"nftables":rows}))
        cmd="mode=transparent; lan_device=br-lan; failure_policy=fail-closed; guard_present"
        r=self.runsh(cmd); self.assertEqual(r.returncode,0,r.stderr)
        for item in rows:
            if item.get("rule",{}).get("handle")==233: item["rule"]["expr"][-1]={"return":None}
        table.write_text(json.dumps({"nftables":rows}))
        r=self.runsh(cmd); self.assertNotEqual(r.returncode,0)

    def test_legacy_gate_handle_only_no_foreign_chain_removal(self):
        data=json.loads((SRC/"tests/fixtures/netbird-forward.json").read_text())
        table=self.root/"table.json"; nft=self.root/"usr/sbin/nft"
        nft.write_text('#!/bin/sh\ncase "$*" in *"-j list table"*) cat "$TESTROOT/table.json";; *) echo "$*" >>"$TESTROOT/transaction";; esac\n'); nft.chmod(0o755)
        fw=self.root/"etc/nftables.d/95-xray-geo.nft";fw.write_text((SRC/"tests/fixtures/1.4-transparent.nft").read_text().replace("lab-lan","br-lan"))
        table.write_text(json.dumps(data))
        r=self.runsh("close_legacy_gate",override="classify_uci() { echo managed; }")
        self.assertEqual(r.returncode,0,r.stderr)
        self.assertEqual((self.root/"transaction").read_text().strip(),"delete rule inet fw4 xray_geo_tproxy handle 297")
        (self.root/"transaction").unlink()
        data["nftables"].append({"rule":{"chain":"some_foreign_chain","expr":[{"jump":{"target":"xray_geo_forward_guard"}}]}})
        table.write_text(json.dumps(data))
        r=self.runsh("close_legacy_gate",override="classify_uci() { echo managed; }")
        self.assertNotEqual(r.returncode,0);self.assertFalse((self.root/"transaction").exists())

if __name__=="__main__":
    unittest.main()
