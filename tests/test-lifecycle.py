#!/usr/bin/env python3
"""CLI integration with real shell, ucode, UCI, jsonfilter, disposable path mappings.
No writes outside the temporary directory and no real network/service commands.
"""
import json
import hashlib
import os
from pathlib import Path
import shutil
import subprocess as sp
import tempfile
import unittest

REPO=Path(__file__).resolve().parents[1]
SHELL=os.environ.get("TEST_SHELL","sh")
PROFILE="vless://11111111-2222-4333-8444-555555555555@example.org:443?type=xhttp&security=tls&sni=example.org\n"
NETBIRD="105: from all lookup main suppress_prefixlength 0\n110: not from all fwmark 0x1bd00 lookup netbird\n"
PACKAGES="ip-full kmod-nft-tproxy nftables-json firewall4 ucode-mod-fs v2ray-geoip v2ray-geosite xray-core"

class Lifecycle(unittest.TestCase):
    def setUp(self):
        tmp=tempfile.TemporaryDirectory(); self.addCleanup(tmp.cleanup); self.r=Path(tmp.name)
        self.paths=["etc/xray-geo","etc/init.d","etc/rc.d","etc/config","etc/nftables.d",
                    "etc/hotplug.d/iface","lib/upgrade/keep.d","usr/bin","usr/sbin","usr/share/xray",
                    "var/lock","var/run","sys/class/net/lab-lan","bin","fake","tmp","etc/xray"]
        for p in self.paths: (self.r/p).mkdir(parents=True,exist_ok=True)
        self.env={**os.environ,"PATH":str(self.r/"bin")+":"+os.environ["PATH"],"XRAY_TEST_ROOT":str(self.r)}
        self.s=self.r/"etc/xray-geo"; self.f=self.r/"fake"; self.c=self.r/"usr/bin/xray-geo"; self.src=self.r/"candidate"
        script=(REPO/"xray-geo.sh").read_text()
        for p in ["/etc/","/usr/bin/","/usr/sbin/","/usr/share/","/lib/upgrade/","/var/lock","/var/run","/sys/class/net","/tmp/xray-geo."]:
            script=script.replace(p,str(self.r)+p)
        script=script.replace('\n[ "$#" -gt 0 ] || { usage; exit 1; }',
            '\nid() { echo 0; }\nxray_listening() { managed_xray_pid >/dev/null && [ -s "$XRAY_TEST_ROOT/fake/$1" ]; }\n[ "$#" -gt 0 ] || { usage; exit 1; }')
        self.src.write_text(script); self.src.chmod(0o755)
        double=REPO/"tests/openwrt-double.py"
        for n in ["apk","fw4","ip","ubus","xray","sysupgrade","logger","manager-control","xray-init"]:
            (self.r/"bin"/n).symlink_to(double)
        (self.r/"usr/sbin/nft").symlink_to(double)
        self.script("bin/uci",'exec "$OPENWRT_UCI" -c "$XRAY_TEST_ROOT/etc/config" -P "$XRAY_TEST_ROOT/tmp/uci" "$@"')
        self.script("etc/init.d/xray",'exec xray-init "$@"')
        self.script("etc/rc.common",'exec manager-control "$@"')
        self.script("bin/sleep","exit 0")
        for db in ["geoip","geosite"]: (self.r/("usr/share/xray/"+db+".dat")).write_text("data")
        conf=self.r/"etc/config/xray"
        conf.write_text("config xray 'enabled'\n option enabled '0'\nconfig xray 'config'\n"+
            f" option confdir '{self.r}/etc/xray'\n list conffiles '{self.r}/etc/xray/config.json'\n"+
            f" option datadir '{self.r}/usr/share/xray'\n option dialer ''\n option format 'json'\n")
        self.baseuci=conf.read_bytes(); (self.f/"packages").write_text(PACKAGES); (self.f/"netbird").write_text(NETBIRD)
        self.rules=self.r/"custom-rules"; self.rules.write_text("# unmodified user input\nexample.org\ngeoip:de\n")
        self.archive=self.r/"export.json"
    def script(self,p,text):
        p=self.r/p; p.write_text("#!/bin/sh\n"+text+"\n"); p.chmod(0o755)
    def cli(self,*args,ok=True,src=None,stdin=None):
        out=sp.run([SHELL,str(src or self.c),*map(str,args)],input=stdin,env=self.env,text=True,capture_output=True,timeout=35)
        if ok: self.assertEqual(out.returncode,0,out.stdout+out.stderr)
        else: self.assertNotEqual(out.returncode,0,out.stdout+out.stderr)
        return out
    def install(self):
        self.cli("install",src=self.src); self.assertTrue(self.c.is_symlink())
    def apply(self,*extra):
        self.cli("apply","--lan-device","lab-lan","--profile","-","--rules",self.rules,*extra,stdin=PROFILE)
    def saved(self): return json.loads((self.s/"saved.json").read_text())
    def calls(self):
        p=self.f/"calls"; return p.read_text().splitlines() if p.exists() else []
    def test_apply_and_repair_idempotent(self):
        self.install(); self.apply()
        self.assertEqual(self.saved()["profile"],PROFILE)
        self.assertEqual(self.saved()["rules"],self.rules.read_text())
        self.assertEqual((self.s/"saved.json").stat().st_mode & 0o777,0o600)
        self.assertTrue((self.f/"gate").exists())
        self.cli("doctor"); old=self.calls()
        self.cli("apply"); self.cli("repair"); self.cli("repair")
        self.assertEqual(self.calls(),old)
        self.assertEqual((self.f/"netbird").read_text(),NETBIRD)
    def test_missing_components_and_two_boots(self):
        self.install(); self.apply(); before=self.saved()
        for p in ["etc/init.d/xray-geo","etc/init.d/xray-geo-route","etc/hotplug.d/iface/99-xray-geo",
                  "etc/rc.d/S95xray-geo","lib/upgrade/keep.d/xray-geo","usr/bin/xray-geo","etc/xray-geo/config.json"]:
            (self.r/p).unlink()
        for i in range(2):
            for p in ["route","rule","gate","xrunning","tcp","udp","manager"]: (self.f/p).unlink(missing_ok=True)
            self.cli("hotplug",src=self.s/"manager.sh")
            self.assertTrue((self.f/"gate").exists()); self.assertTrue(self.c.is_symlink())
            self.cli("doctor"); self.assertEqual(self.saved(),before)
    def test_crash_and_firewall_reloads(self):
        self.install(); self.apply()
        (self.f/"gate").unlink(); self.cli("tick"); self.assertTrue((self.f/"gate").exists())
        (self.f/"udp").unlink(); (self.f/"badstart").write_text("yes")
        self.cli("tick",ok=False); self.assertFalse((self.f/"gate").exists())
        self.assertIn("counter drop",(self.r/"etc/nftables.d/95-xray-geo.nft").read_text())
        (self.f/"badstart").unlink(); self.cli("tick")
        self.assertTrue((self.f/"gate").exists()); self.assertTrue((self.f/"udp").exists())
    def test_disabled_restore_and_uninstall(self):
        self.install(); self.apply(); self.cli("disable")
        self.assertEqual(self.saved()["enabled"],False); self.cli("backup",self.archive)
        self.assertEqual(self.archive.stat().st_mode & 0o777,0o600); archived=json.loads(self.archive.read_text())
        self.assertNotIn("packages",archived); self.assertNotIn("uci",archived)
        for act in ["tick","hotplug","repair"]: self.cli(act)
        self.assertFalse((self.f/"gate").exists()); self.assertFalse((self.f/"rule").exists())
        self.assertFalse((self.r/"etc/rc.d/S95xray-geo").exists())
        (self.r/"etc/hotplug.d/iface/99-xray-geo").unlink()
        self.cli("uninstall"); self.assertTrue((self.s/"saved.json").exists()); self.assertFalse(self.c.exists())
        self.assertEqual((self.r/"etc/config/xray").read_bytes(),self.baseuci)
        self.install(); self.cli("restore",self.archive); self.assertFalse(self.saved()["enabled"])
        self.assertEqual(self.saved()["profile"],PROFILE); self.cli("uninstall","--purge"); self.assertFalse((self.s/"saved.json").exists())
    def test_mode_switch_and_open(self):
        self.install(); self.apply("--failure-policy","fail-open")
        self.assertNotIn("meta l4proto { tcp, udp } counter drop",(self.r/"etc/nftables.d/95-xray-geo.nft").read_text())
        self.cli("apply","--mode","proxy","--socks-port","19080"); self.cli("doctor")
        self.assertEqual(self.saved()["port"],19080); self.assertFalse((self.f/"rule").exists())
        self.cli("apply","--mode","transparent"); self.assertTrue((self.f/"gate").exists())
        self.assertEqual(self.saved()["policy"],"fail-open")
    def test_missing_packages_offline_and_attended_image(self):
        self.install(); self.apply()
        (self.f/"packages").write_text(PACKAGES.replace("kmod-nft-tproxy",""))
        (self.f/"offline").write_text("yes"); before=self.calls()
        (self.f/"gate").unlink()
        self.cli("tick",ok=False); self.assertNotIn("apk update",self.calls()[len(before):])
        self.assertFalse((self.f/"gate").exists())
        self.assertIn("dependency missing",self.cli("doctor",ok=False).stdout)
        self.cli("repair",ok=False); self.assertIn("apk update",self.calls())
        (self.f/"offline").unlink(); self.cli("repair"); self.assertTrue((self.f/"gate").exists())
        (self.r/"etc/init.d/xray").unlink(); self.cli("repair"); self.cli("doctor")
    def test_foreign_components_no_overwrite(self):
        self.install(); self.apply()
        uci=self.r/"etc/config/xray"; uci.write_text(uci.read_text()+" option confdir '/etc/foreign'\n"); before=uci.read_bytes()
        for act in [["apply"],["repair"],["disable"],["uninstall"],["doctor"],["repair","--dry-run"]]:
            result=self.cli(*act,ok=False)
            self.assertNotIn("11111111",result.stderr+result.stdout)
            self.assertEqual(uci.read_bytes(),before)
    def test_conflicting_kernel_ownership(self):
        self.install(); self.apply(); (self.f/"route").write_text("default via 198.51.100.1\n")
        self.cli("repair",ok=False)
        self.assertEqual((self.f/"route").read_text(),"default via 198.51.100.1\n")
        self.assertEqual((self.f/"netbird").read_text(),NETBIRD)
        (self.f/"foreign-fw").write_text("yes"); before=self.calls(); self.cli("uninstall",ok=False)
        self.assertEqual(self.calls(),before)
    def test_readonly_and_malformed_archive(self):
        self.install(); self.apply(); before=self.calls(); b=(self.s/"saved.json").read_bytes(); lock=self.r/"var/lock/xray-geo-v2.lock"
        stamp=lock.stat().st_mtime_ns
        for act in [["doctor"],["repair","--dry-run"]]:
            out=self.cli(*act); self.assertNotIn("11111111",out.stdout+out.stderr)
        self.assertEqual(lock.stat().st_mtime_ns,stamp); self.assertEqual(self.calls(),before)
        self.archive.write_text('{"format":"xray-geo/config","../../bogus":"hi"}')
        self.cli("restore",self.archive,ok=False)
        self.archive.unlink(); self.archive.symlink_to(self.s/"saved.json")
        self.cli("restore",self.archive,ok=False); self.cli("backup",self.archive,ok=False)
        self.assertEqual((self.s/"saved.json").read_bytes(),b)

    def test_interrupted_and_failed_manager_updates(self):
        self.install(); self.apply(); original=(self.s/"manager.sh").read_bytes()
        candidate=self.r/"v151"; candidate.write_bytes(original.replace(b'VERSION=1.5.0',b'VERSION=1.5.1'))
        self.cli("install",src=candidate); self.assertIn("1.5.1",self.cli("--version").stdout)
        clean=(self.s/"manager.sh").read_bytes(); snapshot=(self.s/"saved.json").read_bytes()
        broken=self.r/"v152"
        # Test-only failure at post-install verification while prior package/guard stays healthy.
        broken.write_bytes(clean.replace(b'VERSION=1.5.1',b'VERSION=1.5.2').replace(b'verify_keep() {',b'verify_keep() { return 1;'))
        self.cli("install",src=broken,ok=False)
        self.assertEqual((self.s/"manager.sh").read_bytes(),clean); self.assertEqual((self.s/"saved.json").read_bytes(),snapshot)
        self.assertFalse((self.s/".update").exists()); self.cli("hotplug")
        killed=self.r/"kill-install"; killed.write_bytes(clean.replace(b'VERSION=1.5.1',b'VERSION=1.5.3').replace(
            b'elif [ -s "$SAVED" ] || [ -s "$CONFIG" ]; then',b'elif kill -KILL $$; then'))
        self.cli("install",src=killed,ok=False); self.assertTrue((self.s/".update").is_dir())
        self.cli("hotplug"); self.assertFalse((self.s/".update").exists())
        self.assertEqual((self.s/"manager.sh").read_bytes(),clean); self.cli("tick")
    def test_real_legacy_template_orphan_and_ambiguous_intent(self):
        self.install(); self.apply()
        active=(self.s/"config.json").read_bytes(); (self.s/"saved.json").unlink()
        fw=self.r/"etc/nftables.d/95-xray-geo.nft"
        fw.write_text((REPO/"tests/fixtures/1.3-transparent.nft").read_text())
        self.cli("disable","--lan-device","lab-lan")
        self.assertEqual(self.saved()["enabled"],False); self.assertEqual(self.saved()["legacy"].encode(),active)
        (self.s/"saved.json").unlink()
        result=self.cli("repair","--lan-device","lab-lan",ok=False)
        self.assertIn("ambiguous",result.stderr); self.assertFalse((self.f/"xrunning").exists())
        # Alone a file or a basename is never ownership evidence. With an exact
        # static 1.x rule AND managed UCI, remove direct TPROXY but do not guess lost data.
        (self.s/"config.json").unlink(); fw.write_text((REPO/"tests/fixtures/1.3-transparent.nft").read_text())
        (self.f/"firewall").write_text(fw.read_text())
        self.cli("repair",ok=False)
        self.assertNotIn("tproxy ip to",fw.read_text()); self.assertIn("counter drop",fw.read_text())
        self.assertFalse((self.s/"saved.json").exists())
    def test_netbird_injected_guard_migrates_without_touching_netbird(self):
        self.install(); self.apply()
        fw=self.r/"etc/nftables.d/95-xray-geo.nft"
        original=json.loads((REPO/"tests/fixtures/netbird-forward.json").read_text())
        netbird=(self.f/"netbird").read_bytes()
        for legacy in (False,True):
            import copy
            table=copy.deepcopy(original)
            for obj in table["nftables"]:
                item=obj.get("chain") or obj["rule"]
                if not legacy and item.get("handle") not in (306,307): item["comment"]="xray-geo:v2"
            table=json.loads(json.dumps(table).replace("br-lan","lab-lan"))
            old=(REPO/"tests/fixtures/1.4-transparent.nft").read_text() if legacy else fw.read_text().replace("xray_geo_safe_","xray_geo_").replace("hook postrouting","hook forward")
            fw.write_text(old); (self.f/"firewall").write_text(old)
            (self.f/"table-override").write_text(json.dumps(table))
            self.cli("doctor",ok=False)
            self.cli("repair")
            self.assertIn("hook postrouting priority filter - 1", fw.read_text())
            self.assertEqual((self.f/"netbird").read_bytes(),netbird)
            self.assertTrue((self.f/"gate").exists())
            (self.f/"netbird-inject").write_text("yes")
            self.cli("doctor")
        self.cli("disable")
        self.assertFalse((self.f/"gate").exists())
        self.assertEqual((self.f/"netbird").read_bytes(),netbird)

    def test_old_gate_closed_before_failed_firewall_reload(self):
        self.install(); self.apply()
        fw=self.r/"etc/nftables.d/95-xray-geo.nft";old=(REPO/"tests/fixtures/1.4-transparent.nft").read_text()
        fw.write_text(old);(self.f/"firewall").write_text(old)
        actual=json.loads((REPO/"tests/fixtures/netbird-forward.json").read_text())
        (self.f/"table-override").write_text(json.dumps(actual).replace("br-lan","lab-lan"))
        (self.f/"invalid-fw").write_text("yes")
        self.cli("repair",ok=False)
        after=json.loads((self.f/"table-override").read_text())["nftables"]
        handles=[x["rule"]["handle"] for x in after if "rule" in x]
        self.assertNotIn(297,handles,"old interception remained open after failed fw4")
        self.assertIn(306,handles); self.assertIn(307,handles); self.assertIn(233,handles)
        (self.f/"invalid-fw").unlink()
        self.cli("repair"); self.cli("doctor")

    def test_interrupted_legacy_install_journal_recovers_without_stat(self):
        self.install(); self.apply()
        self.script("bin/stat",'echo "unexpected stat" >&2; exit 127')
        cfg=(self.s/"config.json").read_bytes()
        fw=self.r/"etc/nftables.d/95-xray-geo.nft"
        old=(REPO/"tests/fixtures/1.4-transparent.nft").read_text()
        fw.write_text(old); (self.f/"firewall").write_text(old)
        actual=json.loads((REPO/"tests/fixtures/netbird-forward.json").read_text())
        (self.f/"table-override").write_text(json.dumps(actual).replace("br-lan","lab-lan"))
        # Simulate the reported cut: durable candidate journal + new disk
        # include, but the live rules/old chain declarations are unchanged.
        killed=self.r/"kill-legacy-install";source=self.src.read_text()
        anchor='        atomic_file "$work/guard" "$FIREWALL" 644 || return 1'
        self.assertIn(anchor,source)
        killed.write_text(source.replace(anchor,anchor+"\n        kill -KILL $$"))
        self.cli("install",src=killed,ok=False)
        self.assertEqual((self.s/".update/11.file").read_text(),old)
        self.assertIn("xray_geo_safe_forward_guard",fw.read_text())
        self.cli("install",src=self.src)
        self.assertFalse((self.s/".update").exists())
        self.assertEqual((self.s/"config.json").read_bytes(),cfg)
        self.assertTrue((self.f/"gate").exists())
        self.cli("doctor")
        self.cli("disable")
        self.cli("uninstall")
        self.assertFalse((self.f/"gate").exists())
        self.assertEqual((self.f/"netbird").read_text(),NETBIRD)

    def test_active_v14_migration_effective_rules_survive_subsequent_apply(self):
        self.install(); self.apply(); active=(self.s/"config.json").read_bytes()
        (self.s/"saved.json").unlink(); (self.s/"rules.txt").write_text("")
        fw=self.r/"etc/nftables.d/95-xray-geo.nft"
        fw.write_text((REPO/"tests/fixtures/1.4-transparent.nft").read_text()); (self.f/"firewall").write_text(fw.read_text())
        self.cli("migrate"); self.assertEqual((self.s/"config.json").read_bytes(),active)
        self.assertEqual(self.saved()["legacy"].encode(),active); self.assertIsNone(self.saved()["profile"])
        self.assertIn("domain:example.org",(self.s/"rules.txt").read_text())
        self.cli("apply"); self.assertEqual(json.loads((self.s/"config.json").read_text()),json.loads(active))
    def test_reload_wrong_policy_and_missing_include_on_disable(self):
        self.install(); self.apply()
        live=self.f/"firewall"; live.write_text(live.read_text().replace("counter drop comment","counter return comment"))
        self.cli("tick"); self.assertIn("counter drop comment",live.read_text())
        self.cli("apply","--mode","proxy")
        (self.r/"etc/nftables.d/95-xray-geo.nft").unlink(); self.cli("disable")
        self.assertEqual(live.read_text(),"")
    def test_partial_routes_paused_and_concurrent_events(self):
        import fcntl
        self.install(); self.apply()
        for name in ["rule","route"]:
            (self.f/name).unlink(); self.cli("route-event"); self.assertTrue((self.f/name).exists())
        self.cli("route-stop"); self.cli("tick"); self.assertFalse((self.f/"gate").exists())
        with (self.r/"var/lock/xray-geo-v2.lock").open("a") as lock:
            fcntl.flock(lock,fcntl.LOCK_EX); self.cli("route-event"); self.cli("repair",ok=False)
        self.cli("route-start"); self.assertTrue((self.f/"gate").exists())
    def test_xray_package_update_and_explicit_restore_enabled(self):
        self.install(); self.apply(); self.cli("xray-update"); self.assertIn("apk upgrade xray-core",self.calls())
        self.cli("backup",self.archive); self.cli("disable"); self.cli("restore",self.archive)
        self.assertTrue(self.saved()["enabled"]); self.cli("doctor")
    def test_dirty_init_not_executed_and_foreign_disk_nft_preserved(self):
        self.install(); self.apply()
        rt=self.r/"etc/init.d/xray-geo-route"; original=rt.read_bytes()
        rt.write_bytes(original+b'\ntouch "$XRAY_TEST_ROOT/executed"\n')
        self.cli("uninstall",ok=False); self.assertFalse((self.r/"executed").exists())
        rt.write_bytes(original)
        fw=self.r/"etc/nftables.d/95-xray-geo.nft"; dirty=fw.read_bytes()+b"\nchain user_chain { }\n"; fw.write_bytes(dirty)
        self.cli("repair",ok=False); self.assertEqual(fw.read_bytes(),dirty)


    def test_foreign_uci_and_stopped_core_close_only_proven_gate(self):
        self.install(); self.apply()
        conf=self.r/"etc/config/xray"; conf.write_text(conf.read_text()+" option confdir '/etc/foreign'\n")
        old=conf.read_bytes(); (self.f/"xrunning").unlink()
        self.cli("tick",ok=False); self.assertFalse((self.f/"gate").exists())
        self.assertEqual(conf.read_bytes(),old); self.assertIn("counter drop",(self.f/"firewall").read_text())

    def killing_copy(self, phase):
        src=self.s/"manager.sh"; target=self.r/("interrupt-"+phase); text=src.read_text()
        if phase=="intent":
            anchor='    atomic_file "$1" "$SAVED" 600'
        elif phase=="config":
            anchor='    atomic_file "$work/config.json" "$CONFIG" 600 && set_uci 1 && disable_native_boot || return 1'
        else: raise ValueError(phase)
        self.assertEqual(text.count(anchor),1)
        target.write_text(text.replace(anchor,anchor+'\n    kill -KILL $$'))
        target.chmod(0o755); return target
    def test_interrupted_same_mode_apply_and_restore_generation(self):
        self.install(); self.apply()
        for op,phase in [("apply","intent"),("restore","intent"),("apply","config"),("restore","config")]:
            with self.subTest(op=op,phase=phase):
                old=(self.f/"loaded-config").read_text(); old_restarts=self.calls().count("xray restart")
                rule=f"{op}-{phase}.example.org\n"
                profile=PROFILE.replace("@example.org",f"@{op}-{phase}.example.org")
                if op=="apply":
                    self.rules.write_text(rule)
                    self.cli("apply","--rules",self.rules,"--profile","-",src=self.killing_copy(phase),stdin=profile,ok=False)
                else:
                    portable=self.saved(); portable.update(rules=rule,profile=profile)
                    self.archive.write_text(json.dumps(portable))
                    self.cli("restore",self.archive,src=self.killing_copy(phase),ok=False)
                self.assertEqual(self.saved()["profile"],profile)
                self.assertEqual((self.f/"loaded-config").read_text(),old)
                self.cli("tick")
                rendered=(self.s/"config.json").read_bytes()
                self.assertIn(rule.strip(),rendered.decode())
                self.assertEqual((self.s/"rules.txt").read_text(),rule)
                self.assertEqual((self.f/"loaded-config").read_text(),hashlib.sha256(rendered).hexdigest())
                self.assertGreater(self.calls().count("xray restart"),old_restarts)
                calls=self.calls(); self.cli("tick"); self.assertEqual(self.calls(),calls)
    def test_disabled_intent_interruption_converges_on_monitor_tick(self):
        self.install(); self.apply()
        self.cli("disable",src=self.killing_copy("intent"),ok=False)
        self.assertFalse(self.saved()["enabled"])
        self.assertTrue((self.f/"gate").exists()); self.assertTrue((self.f/"xrunning").exists())
        self.cli("tick"); self.cli("tick")
        for p in ["gate","xrunning","route","rule","manager"]:
            self.assertFalse((self.f/p).exists(),p)
        self.assertFalse((self.r/"etc/rc.d/S95xray-geo").is_symlink())
        self.assertFalse((self.r/"etc/nftables.d/95-xray-geo.nft").exists())

if __name__=="__main__": unittest.main()
