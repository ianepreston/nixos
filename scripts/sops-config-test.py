#!/usr/bin/env python3
"""Regression cases for the .sops.yaml generator (scripts/sops-config.py)."""

import contextlib
import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path

SPEC = importlib.util.spec_from_file_location(
    "sops_config", Path(__file__).with_name("sops-config.py")
)
assert SPEC and SPEC.loader
gen = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(gen)

USERS = [("yk1", "age1op1"), ("yk2", "age1op2")]
HOSTS = {"a": "age1a", "b": "age1b"}
CONSUMERS = {
    "a": {"common.yaml", "a.yaml", "pair.yaml"},
    "b": {"common.yaml", "b.yaml", "pair.yaml"},
    "tests-server": {"common.yaml", "a.yaml"},
}
REGISTRY = """\
keys:
  users:
    - &yk1 age1op1
    - &yk2 age1op2
  hosts:
    - &a age1a
    - &b age1b
    - &tests-vm age1vm
    - &gone age1gone
creation_rules:
  - path_regex: whatever
"""


class BuildTest(unittest.TestCase):
    def test_rules_follow_consumers_with_operators_first(self):
        registry, rules, _ = gen.build(CONSUMERS, ["solo.yaml"], USERS, HOSTS)
        self.assertEqual({"a": "age1a", "b": "age1b"}, registry)
        self.assertEqual(
            {
                "a.yaml": ["yk1", "yk2", "a"],
                "b.yaml": ["yk1", "yk2", "b"],
                "common.yaml": ["yk1", "yk2", "a", "b"],
                "pair.yaml": ["yk1", "yk2", "a", "b"],
                # No consumer: operators only (penguin.yaml today).
                "solo.yaml": ["yk1", "yk2"],
            },
            rules,
        )

    def test_vm_is_never_committed_without_a_grant(self):
        registry, rules, _ = gen.build(
            CONSUMERS, [], USERS, HOSTS | {"tests-vm": "age1vm"}
        )
        self.assertNotIn("tests-vm", registry)
        self.assertTrue(all("tests-vm" not in r for r in rules.values()))

    def test_vm_grant_covers_exactly_what_the_vm_host_reads(self):
        registry, rules, _ = gen.build(
            CONSUMERS, [], USERS, HOSTS, "tests-server", "age1vm"
        )
        self.assertEqual("age1vm", registry["tests-vm"])
        granted = sorted(f for f, r in rules.items() if "tests-vm" in r)
        self.assertEqual(["a.yaml", "common.yaml"], granted)

    def test_vm_grant_rejects_a_real_host_and_needs_a_key(self):
        with self.assertRaisesRegex(gen.PolicyError, "--grant-vm takes"):
            gen.build(CONSUMERS, [], USERS, HOSTS, "a", "age1vm")
        with self.assertRaisesRegex(gen.PolicyError, "needs --vm-key"):
            gen.build(CONSUMERS, [], USERS, HOSTS, "tests-server")

    def test_a_reader_without_an_anchor_fails(self):
        with self.assertRaisesRegex(gen.PolicyError, "no keys.hosts anchor for b"):
            gen.build(CONSUMERS, [], USERS, {"a": "age1a"})

    def test_a_stale_anchor_is_dropped_with_a_note(self):
        registry, _, notes = gen.build(
            CONSUMERS, [], USERS, HOSTS | {"gone": "age1gone"}
        )
        self.assertNotIn("gone", registry)
        self.assertEqual(1, len(notes))
        self.assertIn("&gone", notes[0])

    def test_a_path_like_file_name_is_refused(self):
        with self.assertRaisesRegex(gen.PolicyError, "plain"):
            gen.build({"a": {"../x.yaml"}}, [], USERS, HOSTS)

    def test_rendered_rule_is_anchored_at_a_path_boundary(self):
        _, rules, _ = gen.build({"a": {"a.yaml"}}, [], USERS, {"a": "age1a"})
        text = gen.render(USERS, {"a": "age1a"}, rules)
        self.assertIn("  - path_regex: '(^|/)a\\.yaml$'\n", text)
        # The registry round-trips through the parser the next run uses.
        self.assertEqual((USERS, {"a": "age1a"}), gen.parse_registry(text))


class MainTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        (self.dir / "sops").mkdir()
        (self.dir / ".sops.yaml").write_text(REGISTRY)
        consumers = {h: sorted(fs) for h, fs in CONSUMERS.items()}
        self.consumers = self.dir / "consumers.json"
        self.consumers.write_text(json.dumps(consumers))

    def tearDown(self):
        self.tmp.cleanup()

    def envelope(self, name, *recipients):
        age = "".join(f"    - recipient: {r}\n      enc: x\n" for r in recipients)
        (self.dir / "sops" / name).write_text(f"k: ENC[x]\nsops:\n  age:\n{age}")

    def run_main(self, *args):
        out, err = io.StringIO(), io.StringIO()
        argv = [
            "--consumers",
            str(self.consumers),
            "--secrets-dir",
            str(self.dir),
            *args,
        ]
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = gen.main(argv)
        return rc, out.getvalue(), err.getvalue()

    def test_check_fails_on_a_hand_edited_file(self):
        rc, out, _ = self.run_main()
        self.assertEqual(1, rc)
        self.assertIn(".sops.yaml differs from the generated policy", out)

    def test_write_lists_envelopes_to_rekey_then_check_passes_once_rekeyed(self):
        self.envelope("common.yaml", "age1op1", "age1op2", "age1a", "age1b", "age1vm")
        self.envelope("a.yaml", "age1op1", "age1op2", "age1a")
        rc, out, _ = self.run_main("--write")
        self.assertEqual(0, rc)
        # common.yaml still carries the VM; a.yaml is already on policy.
        self.assertEqual("sops/common.yaml\n", out)
        rc, out, _ = self.run_main()
        self.assertEqual(1, rc)
        self.assertIn("sops/common.yaml is not wrapped", out)
        self.envelope("common.yaml", "age1op1", "age1op2", "age1a", "age1b")
        rc, out, _ = self.run_main()
        self.assertEqual(0, rc, out)

    def test_set_host_replaces_a_key_and_rekeys_its_files(self):
        self.run_main("--write")
        self.envelope("a.yaml", "age1op1", "age1op2", "age1a")
        rc, out, _ = self.run_main("--write", "--set-host", "a=age1new")
        self.assertEqual(0, rc)
        self.assertEqual("sops/a.yaml\n", out)
        self.assertIn("&a age1new", (self.dir / ".sops.yaml").read_text())

    def test_set_host_refuses_unknown_and_vm_names(self):
        for value in ("nope=age1x", "tests-server=age1x", "tests-vm=age1x", "a=notage"):
            rc, _, err = self.run_main("--write", "--set-host", value)
            self.assertEqual(1, rc, value)
            self.assertIn("[!]", err)
        self.assertEqual(REGISTRY, (self.dir / ".sops.yaml").read_text())

    def test_grant_then_plain_regenerate_restores_the_committed_text(self):
        self.run_main("--write")
        committed = (self.dir / ".sops.yaml").read_text()
        self.run_main("--write", "--grant-vm", "tests-server", "--vm-key", "age1vm")
        self.assertIn("*tests-vm", (self.dir / ".sops.yaml").read_text())
        self.run_main("--write")
        self.assertEqual(committed, (self.dir / ".sops.yaml").read_text())

    def test_check_mode_refuses_mutating_flags(self):
        rc, _, err = self.run_main("--set-host", "a=age1x")
        self.assertEqual(1, rc)
        self.assertIn("need --write", err)


if __name__ == "__main__":
    unittest.main()
