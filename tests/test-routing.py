#!/usr/bin/env python3
"""Exercise the shell routing logic with a fake ip and nft; never touch host routes."""
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


SOURCE = (Path(__file__).resolve().parents[1] / "xray-geo.sh").read_text()


class RoutingTests(unittest.TestCase):
    def shell(self, scenario):
        routing = SOURCE.split("# BEGIN ROUTING\n", 1)[1].split("# END ROUTING", 1)[0]
        mock = r'''
lan_device=lab-lan
rule=
route=
owned_rule='90: from all fwmark 0x40000000/0x40000000 iif lab-lan lookup 190 proto 242'
owned_route='2 default dev lo proto 242 scope 254'
ip() {
    case "$*" in
        *'rule show pref 90') [ -z "$rule" ] || printf '%s\n' "$rule" ;;
        *'route show table 190')
            if [ -n "$route" ]; then
                printf '%s\n' "$route"
            else
                printf '%s\n' 'Error: ipv4: FIB table does not exist.' 'Dump terminated' >&2
                return 2
            fi ;;
        *'rule add '*)
            [ "${fail_rule:-0}" = 0 ] || return 21
            [ -z "$rule" ] || return 22
            rule=$owned_rule
            printf '%s\n' 'add rule' >&2 ;;
        *'route add '*|*'route replace '*)
            route=$owned_route
            printf '%s\n' 'add route' >&2 ;;
        *'rule del '*)
            rule=
            printf '%s\n' 'delete rule' >&2 ;;
        *'route del '*)
            route=
            printf '%s\n' 'delete route' >&2 ;;
        *) printf 'unexpected ip: %s\n' "$*" >&2; return 90 ;;
    esac
}
fail() { printf '%s\n' "$*" >&2; exit 1; }
'''
        return subprocess.run(
            ["sh", "-s"], input=mock + routing + "\n" + scenario,
            text=True, capture_output=True, check=False,
        )

    def test_repairs_route_only(self):
        result = self.shell('route=$owned_route\nroute_ensure && route_ensure\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "add rule\n")

    def test_repairs_rule_only(self):
        result = self.shell('rule=$owned_rule\nroute_ensure && route_ensure\n')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "add route\n")

    def test_repeated_start(self):
        result = self.shell("route_ensure && route_ensure")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "add route\nadd rule\n")

    def test_rejects_foreign_rule_and_route(self):
        for state in ("rule='90: from all lookup 200'", "route='default via 192.0.2.1'"):
            with self.subTest(state=state):
                result = self.shell(f"{state}\nroute_ensure")
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(
                    result.stderr, "xray-geo: policy priority 90 or routing table 190 already in use\n"
                )

    def test_preserves_partial_state_on_failed_rule_add(self):
        result = self.shell('route=$owned_route\nfail_rule=1\nroute_ensure')
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stderr, "")

    def test_rolls_back_route_created_during_failed_start(self):
        result = self.shell("fail_rule=1\nroute_ensure")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stderr, "add route\ndelete route\n")

    def test_removes_owned_route_and_preserves_foreign_rule(self):
        result = self.shell("""
route=$owned_route
rule='90: from all lookup 222'
route_remove_owned && route_remove_owned && [ "$rule" = '90: from all lookup 222' ]
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "delete route\n")

    def test_removes_detached_owned_rule(self):
        result = self.shell("""
rule='90: from all fwmark 0x40000000/0x40000000 iif lab-lan [detached] lookup 190 proto 242'
route_remove_owned && [ -z "$rule" ]
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "delete rule\n")

    def test_migrates_exact_legacy_pair(self):
        result = self.shell("""
rule='90: from all fwmark 0x40000000/0x40000000 iif lab-lan lookup 190'
route='2 default dev lo scope 254'
route_legacy_preflight && route_remove_legacy && route_ensure
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "delete route\ndelete rule\nadd route\nadd rule\n")

    def test_legacy_orphan_is_not_adopted_or_deleted(self):
        result = self.shell("""
route='2 default dev lo scope 254'
! route_legacy_preflight && route_remove_legacy && [ -n "$route" ]
""")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("delete", result.stderr)


class RuntimeTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.command = self.root / "xray-geo"
        source = SOURCE
        for name, file in {
            "STATE": "state", "COMMAND": "xray-geo", "ROUTE": "route-init",
            "ROUTE_PAUSED": "paused", "HOTPLUG": "hotplug",
            "FIREWALL": "firewall", "XRAY_UCI": "xray-uci", "XRAY_INIT": "xray-init",
        }.items():
            source = re.sub(rf"^{name}=.*$", f"{name}={self.root / file}", source, flags=re.M)
        source = source.replace("/var/lock", str(self.root)).replace("/usr/sbin/nft", "nft")
        source = source.replace("/etc/rc.common", str(self.root / "rc.common"))
        prefix, entry = source.split('\n[ "$#" -gt 0 ] || { usage; exit 1; }', 1)
        self.functions = prefix + r'''
id() { printf '0\n'; }
uci() { printf '%s\n' "$CONFIG"; }
read_listener() {
    listener_mode=transparent
    listener_address=127.0.0.1
    listener_port=12347
}
xray_listening() { [ -e "$FAKE/listener-$1" ]; }
ubus() { printf '%s\n' '{}'; }
jsonfilter() { cat | grep -q tproxy; }
fw4() {
    case "$1" in
        print) printf '%s\n' 'table inet fw4 {}' ;;
        reload) rm -f "$FAKE/gate"; printf '%s\n' reload >> "$FAKE/calls" ;;
        *) return 92 ;;
    esac
}
nft() {
    case "$*" in
        'list chains') printf '%s\n' 'table inet fw4 {' 'chain xray_geo_tproxy {' '}' '}' ;;
        *'list chain inet fw4 xray_geo_tproxy')
            if [ -e "$FAKE/gate" ]; then printf '%s\n' 'tproxy'; fi ;;
        'flush chain inet fw4 xray_geo_tproxy')
            rm -f "$FAKE/gate"
            printf '%s\n' close >> "$FAKE/calls" ;;
        '-j list table inet fw4') printf '%s\n' '{}' ;;
        '-c -f '*) [ -f "$3" ] ;;
        '-f -') cat >/dev/null; touch "$FAKE/gate"; printf '%s\n' open >> "$FAKE/calls" ;;
        *) return 90 ;;
    esac
}
ip() {
    case "$*" in
        *'rule show pref 90') if [ -f "$FAKE/rule" ]; then cat "$FAKE/rule"; fi ;;
        *'route show table 190') if [ -f "$FAKE/table" ]; then cat "$FAKE/table"; fi ;;
        *'rule add '*)
            [ ! -e "$FAKE/rule" ] || return 21
            printf '%s\n' '90: from all fwmark 0x40000000/0x40000000 iif lo lookup 190 proto 242' > "$FAKE/rule"
            printf '%s\n' add-rule >> "$FAKE/calls" ;;
        *'route add '*)
            [ ! -e "$FAKE/table" ] || return 22
            printf '%s\n' '2 default dev lo proto 242 scope 254' > "$FAKE/table"
            printf '%s\n' add-route >> "$FAKE/calls" ;;
        *'rule del '*) rm "$FAKE/rule"; printf '%s\n' delete-rule >> "$FAKE/calls" ;;
        *'route del '*) rm "$FAKE/table"; printf '%s\n' delete-route >> "$FAKE/calls" ;;
        *) return 91 ;;
    esac
}
'''
        self.command.write_text(self.functions + '\n[ "$#" -gt 0 ] || { usage; exit 1; }' + entry)
        self.command.chmod(0o755)
        (self.root / "state").mkdir()
        (self.root / "state/config.json").touch()
        (self.root / "state/mode").write_text("transparent\n")
        (self.root / "enabled").touch()
        (self.root / "listener-tcp").touch()
        (self.root / "listener-udp").touch()
        (self.root / "route-init").write_text("""#!/bin/sh
lan_device='lo'
# procd_set_param command /usr/bin/xray-geo route-watch
case "$1" in
    enabled|running) [ -e "$FAKE/$1" ] ;;
    disable) rm -f "$FAKE/enabled" ;;
    unwatch) rm -f "$FAKE/running" ;;
esac
""")
        (self.root / "route-init").chmod(0o755)
        (self.root / "xray-init").write_text('#!/bin/sh\n[ "$1" = disable ]\n')
        (self.root / "xray-init").chmod(0o755)
        (self.root / "rc.common").write_text("""extra_command() { :; }
. "$1"
case "$2" in
    enabled|running) [ -e "$FAKE/$2" ] ;;
    enable) touch "$FAKE/enabled" ;;
    disable) rm -f "$FAKE/enabled" ;;
    boot) touch "$FAKE/running" ;;
    start) : ;;
    unwatch) rm -f "$FAKE/running" ;;
esac
""")
        self.env = {**os.environ, "FAKE": str(self.root)}

    def run_command(self, command, *args, **kwargs):
        return subprocess.run(
            command + list(args), env=self.env, text=True, capture_output=True,
            check=False, **kwargs,
        )

    def route(self, command="route-event", *args):
        return self.run_command([str(self.command)], command, *args)

    def calls(self):
        calls = self.root / "calls"
        return calls.read_text().splitlines() if calls.exists() else []

    def render(self, function, setup=""):
        result = self.run_command(["sh"], input=f"{self.functions}\n{setup}\n{function}")
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_hotplug_and_repeated_boot_events(self):
        hotplug = self.render("render_route_hotplug").replace("/usr/bin/xray-geo", str(self.command))
        for action, interface in [("ifdown", "lan"), ("ifup", "wan"), ("ifup", "lan"), ("ifup", "lan")]:
            result = self.run_command(["sh"], input=f"ACTION={action} INTERFACE={interface}\n{hotplug}")
            self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.calls(), ["close", "add-route", "add-rule", "open"])

    def test_fw4_reload_reopens_gate_without_duplicating_routes(self):
        self.assertEqual(self.route().returncode, 0)
        (self.root / "gate").unlink()
        self.assertEqual(self.route().returncode, 0)
        self.assertEqual(self.calls(), ["close", "add-route", "add-rule", "open", "open"])

    def test_missing_lan_and_late_listener(self):
        service = self.root / "route-init"
        service.write_text(service.read_text().replace("lan_device='lo'", "lan_device='absent-test0'"))
        result = self.route()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("LAN device absent-test0 is unavailable", result.stderr)
        self.assertEqual(self.calls(), ["close"])
        service.write_text(service.read_text().replace("absent-test0", "lo"))
        (self.root / "listener-udp").unlink()
        result = self.route()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("waiting for the transparent Xray listener", result.stderr)
        self.assertNotIn("open", self.calls())
        (self.root / "listener-udp").touch()
        self.assertEqual(self.route().returncode, 0)
        self.assertEqual(self.calls().count("open"), 1)

    def test_proxy_disabled_paused_and_lock_contention_are_inert(self):
        mode = self.root / "state/mode"
        mode.write_text("proxy\n")
        self.assertEqual(self.route().returncode, 0)
        mode.write_text("transparent\n")
        (self.root / "enabled").unlink()
        self.assertEqual(self.route().returncode, 0)
        (self.root / "enabled").touch()
        (self.root / "paused").touch()
        self.assertEqual(self.route().returncode, 0)
        (self.root / "paused").unlink()
        lock = self.root / "xray-geo.lock"
        lock.mkdir()
        self.assertEqual(self.route().returncode, 0)
        self.assertEqual(self.calls(), [])
        lock.rmdir()
        self.assertEqual(self.route("route-start").returncode, 0)
        self.assertEqual(self.calls().count("open"), 1)

    def test_stop_and_restart_keep_guard_closed_until_explicit_start(self):
        self.assertEqual(self.route().returncode, 0)
        self.assertEqual(self.route("route-stop").returncode, 0)
        self.assertEqual(self.route().returncode, 0)
        self.assertFalse((self.root / "gate").exists())
        self.assertEqual(self.calls()[-3:], ["close", "delete-rule", "delete-route"])
        self.assertEqual(self.route("route-start").returncode, 0)
        self.assertTrue((self.root / "gate").exists())

    def test_disable_and_uninstall_remove_only_managed_runtime(self):
        for command in ["disable", "uninstall"]:
            with self.subTest(command=command):
                (self.root / "enabled").touch()
                (self.root / "running").touch()
                (self.root / "firewall").touch()
                (self.root / "hotplug").write_text("# Managed by xray-geo.\n")
                self.assertEqual(self.route().returncode, 0)
                result = self.route(command)
                self.assertEqual(result.returncode, 0, result.stderr)
                for file in ("enabled", "running", "firewall", "hotplug", "gate", "rule", "table"):
                    self.assertFalse((self.root / file).exists(), file)
                if command == "disable":
                    self.assertEqual(self.route().returncode, 0)
                    self.assertTrue((self.root / "state/config.json").exists())
        self.assertFalse(self.command.exists())

    def test_migrate_preserves_configuration_and_replaces_legacy_runtime(self):
        legacy = self.root / "route-init"
        legacy.write_text(
            "#!/bin/sh " + str(self.root / "rc.common") + "\n"
            "lan_device='lo'\nSTART=18\nroute_table=190\n"
        )
        config = self.root / "state/config.json"
        config.write_bytes(b"saved profile with its original bytes\n")
        rules = self.root / "state/rules.txt"
        rules.write_bytes(b"example.org\n")
        (self.root / "firewall").write_text("chain xray_geo_prerouting {}\n")
        (self.root / "rule").write_text(
            "90: from all fwmark 0x40000000/0x40000000 iif lo lookup 190\n"
        )
        (self.root / "table").write_text("2 default dev lo scope 254\n")
        result = self.route("migrate")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(config.read_bytes(), b"saved profile with its original bytes\n")
        self.assertEqual(rules.read_bytes(), b"example.org\n")
        self.assertIn("START=99", legacy.read_text())
        self.assertTrue((self.root / "hotplug").exists())
        self.assertTrue((self.root / "enabled").exists())
        self.assertTrue((self.root / "running").exists())
        self.assertIn("proto 242", (self.root / "rule").read_text())
        self.assertTrue((self.root / "gate").exists())

    def test_generated_scripts_and_persistent_guard(self):
        init = self.render("render_route_service", "lan_device=lab-lan")
        self.assertIn("lan_device='lab-lan'", init)
        self.assertIn("START=99\nSTOP=89", init)
        for script in [init, self.render("render_route_hotplug")]:
            result = self.run_command(["sh", "-n"], input=script)
            self.assertEqual(result.returncode, 0, result.stderr)
        transparent = self.render("render_firewall", "mode=transparent lan_device=lab-lan")
        self.assertIn('iifname != "lab-lan" return', transparent)
        self.assertIn("jump xray_geo_tproxy", transparent)
        self.assertIn("counter drop", transparent)
        self.assertNotIn("tproxy ip to", transparent)
        proxy = self.render("render_firewall", "mode=proxy lan_device=lab-lan address=192.0.2.1 port=1080")
        self.assertIn("xray_geo_socks_input", proxy)
        self.assertNotIn("xray_geo_tproxy", proxy)


if __name__ == "__main__":
    unittest.main()
