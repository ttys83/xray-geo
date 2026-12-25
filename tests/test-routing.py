#!/usr/bin/env python3
"""Exercise the shell routing logic with a fake ip and nft; never touch host routes."""
from pathlib import Path
import subprocess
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


# Integration cases formerly based on the 1.4 init implementation now exercise
# the actual 1.5 CLI, manager and persistent state in test-lifecycle.py.
if __name__ == "__main__":
    unittest.main()
