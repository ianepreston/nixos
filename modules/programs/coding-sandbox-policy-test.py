#!/usr/bin/env python3
"""Small dependency-free regression suite for coding-sandbox-policy.py."""

from __future__ import annotations

import base64
import contextlib
import importlib.util
import io
import ipaddress
import json
import os
import re
import subprocess
import sys
import tempfile
import time
import types
import unittest
import urllib.error
from pathlib import Path

POLICY_PATH = Path(sys.argv.pop(1)).resolve()
SANDBOX_PATH = Path(sys.argv.pop(1)).resolve()
IDENTITY_PATH = Path(sys.argv.pop(1)).resolve() if len(sys.argv) > 1 else None
SPEC = importlib.util.spec_from_file_location("coding_sandbox_policy", POLICY_PATH)
assert SPEC and SPEC.loader
POLICY = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = POLICY
SPEC.loader.exec_module(POLICY)

# What coding-sandbox.nix exports for each host platform.
VZ_BACKEND = {
    "SANDBOX_VM_TYPE": "vz",
    "SANDBOX_VM_ARCH": "aarch64",
    "SANDBOX_VM_MOUNT_TYPE": "virtiofs",
    "SANDBOX_VM_DESCRIPTION": "Apple Virtualization (VZ)",
}
QEMU_BACKEND = {
    "SANDBOX_VM_TYPE": "qemu",
    "SANDBOX_VM_ARCH": "x86_64",
    "SANDBOX_VM_MOUNT_TYPE": "9p",
    "SANDBOX_VM_DESCRIPTION": "QEMU/KVM",
}


def bundle_catalog(uv_digest: str = "a", uv_path: str = "uv-0.13.7") -> dict:
    """The shape coding-sandbox.nix renders into SANDBOX_BUNDLE_CATALOG."""
    return {
        "pins": {
            "nixpkgs": {"rev": "b349185bb79c7cf7ad8e", "narHash": "sha256-x"},
            "nixpkgs-unstable": {"rev": "d5cc6833999746cffdfe", "narHash": "sha256-y"},
            "home-manager": {"rev": "6eb2d33d1d0c95a37ef6", "narHash": "sha256-z"},
            "omnigent": {
                "rev": "b3c24cabc17865ee8a0efab0704fae33603f5b44",
                "narHash": "sha256-w",
            },
        },
        "omnigent": {
            "description": "Omnigent host; runs agent sessions for the server from inside the guest",
            "fetch_domains": ["registry.npmjs.org", "files.pythonhosted.org"],
            "packages": [
                {
                    "name": "omnigent-host",
                    "version": "0.27.0",
                    "path": "/nix/store/omnigent-host-0.27.0",
                }
            ],
        },
        "bundles": {
            "uv": {
                "description": "uv Python tool manager",
                "commands": ["uv", "uvx"],
                "digest": f"sha256:{uv_digest}",
                "packages": [
                    {"name": "uv", "version": "0.13.7", "path": f"/nix/store/{uv_path}"}
                ],
            },
            "agent-pi": {
                "description": "Pi coding-agent client only",
                "commands": ["pi"],
                "digest": "sha256:b",
                "packages": [
                    {
                        "name": "pi-coding-agent",
                        "version": "1.5.2",
                        "path": "/nix/store/pi-coding-agent-1.5.2",
                    }
                ],
            },
            "agent-claude-code": {
                "description": "Claude Code client only",
                "commands": ["claude"],
                "digest": "sha256:c",
                "packages": [
                    {
                        "name": "claude-code",
                        "version": "2.1.358",
                        "path": "/nix/store/claude-code-2.1.358",
                    }
                ],
            },
        },
    }


class PolicyTest(unittest.TestCase):
    def config(self, text: str) -> Path:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        (root / ".sandbox.toml").write_text(text)
        return root

    def test_defaults_to_public_without_grants(self) -> None:
        root = self.config("")
        policy = POLICY.render_policy(root, None)
        self.assertEqual(policy["mode"], "public")
        self.assertEqual(policy["grants_v4"], [])
        self.assertEqual(policy["grants_v6"], [])
        self.assertEqual(policy["callbacks"]["port_ranges"], [])
        self.assertEqual(policy["environment"], {})
        self.assertEqual(policy["storage"]["nix_store"], "instance")
        self.assertIn("100.64.0.0/10", policy["protected_v4"])
        self.assertIn("fe80::/10", policy["protected_v6"])

    def test_visible_spec_can_deliberately_have_no_host_mounts(self) -> None:
        root = self.config('version = 1\n\n[network]\nmode = "public"\n')
        policy = POLICY.render_policy(root, None)
        self.assertEqual(policy["mounts"], [])
        self.assertEqual(policy["config_path"], str(root / ".sandbox.toml"))

    def test_exact_internal_domain_becomes_literal_grant(self) -> None:
        root = self.config('[network]\ninternal_domains = ["dev.example.internal"]\n')
        original_resolve = POLICY.resolve
        self.addCleanup(setattr, POLICY, "resolve", original_resolve)
        POLICY.resolve = lambda domain: [ipaddress.ip_address("100.64.12.34")]
        policy = POLICY.render_policy(root, None)
        self.assertEqual(
            policy["internal_domains"],
            [{"name": "dev.example.internal", "addresses": ["100.64.12.34"]}],
        )
        self.assertEqual(policy["grants_v4"], ["100.64.12.34"])

    def test_rejects_broad_or_public_grants_and_wildcards(self) -> None:
        for text in (
            '[network]\ninternal_cidrs = ["8.8.8.0/24"]\n',
            '[network]\ninternal_domains = ["*.example.internal"]\n',
            '[network]\nunknown = ["no"]\n',
        ):
            with self.subTest(text=text), self.assertRaises(POLICY.PolicyError):
                POLICY.render_policy(self.config(text), None)

    def test_restricted_public_domains_are_mode_gated(self) -> None:
        root = self.config('[network]\npublic_domains = ["registry.npmjs.org"]\n')
        with self.assertRaises(POLICY.PolicyError):
            POLICY.render_policy(root, None)

        original_resolve = POLICY.resolve
        self.addCleanup(setattr, POLICY, "resolve", original_resolve)
        POLICY.resolve = lambda domain: [ipaddress.ip_address("203.0.113.10")]
        policy = POLICY.render_policy(root, "restricted")
        self.assertIn(
            "registry.npmjs.org", [entry["name"] for entry in policy["strict_domains"]]
        )

    def test_nix_store_lifecycle_is_explicit_and_strict(self) -> None:
        root = self.config('[storage]\nnix_store = "persistent"\n')
        self.assertEqual(
            POLICY.render_policy(root, None)["storage"]["nix_store"], "persistent"
        )
        for text in (
            '[storage]\nnix_store = "shared"\n',
            "[storage]\nunknown = true\n",
            'storage = "persistent"\n',
        ):
            with self.subTest(text=text), self.assertRaises(POLICY.PolicyError):
                POLICY.render_policy(self.config(text), None)

    def test_drop_github_is_boolean_and_restricted_only(self) -> None:
        original_resolve = POLICY.resolve
        self.addCleanup(setattr, POLICY, "resolve", original_resolve)
        POLICY.resolve = lambda domain: [ipaddress.ip_address("203.0.113.10")]
        for value in ('"true"', "1", "0", "[]", "{}"):
            with (
                self.subTest(value=value),
                self.assertRaisesRegex(POLICY.PolicyError, "must be a boolean"),
            ):
                POLICY.render_policy(
                    self.config(
                        '[network]\nmode = "restricted"\n'
                        f"drop_github_after_provision = {value}\n"
                    ),
                    None,
                )
        for value in ("true", "false"):
            for mode in ("public", "open"):
                with (
                    self.subTest(value=value, mode=mode),
                    self.assertRaisesRegex(
                        POLICY.PolicyError, "effective network mode is restricted"
                    ),
                ):
                    POLICY.render_policy(
                        self.config(
                            f'[network]\nmode = "{mode}"\n'
                            f"drop_github_after_provision = {value}\n"
                        ),
                        None,
                    )
            root = self.config(f"[network]\ndrop_github_after_provision = {value}\n")
            self.assertEqual(
                POLICY.render_policy(root, "restricted")["drop_github_after_provision"],
                value == "true",
            )
            root = self.config(
                '[network]\nmode = "restricted"\n'
                f"drop_github_after_provision = {value}\n"
            )
            for override in ("public", "open"):
                with (
                    self.subTest(value=value, override=override),
                    self.assertRaises(POLICY.PolicyError),
                ):
                    POLICY.render_policy(root, override)

    def test_drop_github_rejects_github_session_grants(self) -> None:
        original_resolve = POLICY.resolve
        self.addCleanup(setattr, POLICY, "resolve", original_resolve)
        POLICY.resolve = lambda domain: [ipaddress.ip_address("203.0.113.10")]
        grant = '[github]\nrepository = "o/r"\npermissions = { contents = "read" }\n'
        for mode, override in (("restricted", None), ("public", "restricted")):
            for setting in ("", "drop_github_after_provision = false\n"):
                with self.subTest(mode=mode, override=override, setting=setting):
                    root = self.config(
                        f'{grant}\n[network]\nmode = "{mode}"\n{setting}'
                    )
                    self.assertEqual(
                        POLICY.render_policy(root, override)["github"]["repository"],
                        "o/r",
                    )
            with (
                self.subTest(mode=mode, override=override),
                self.assertRaisesRegex(
                    POLICY.PolicyError,
                    r"network\.drop_github_after_provision = true cannot be combined with a \[github\] grant",
                ),
            ):
                POLICY.render_policy(
                    self.config(
                        f'{grant}\n[network]\nmode = "{mode}"\n'
                        "drop_github_after_provision = true\n"
                        'public_domains = ["github.com", "api.github.com", "codeload.github.com"]\n'
                    ),
                    override,
                )

    def test_drop_github_secret_coverage_reports_runtime_reach(self) -> None:
        original_resolve = POLICY.resolve
        self.addCleanup(setattr, POLICY, "resolve", original_resolve)
        POLICY.resolve = lambda domain: [ipaddress.ip_address("203.0.113.10")]
        domains = [*POLICY.GITHUB_BOOTSTRAP_DOMAINS, "raw.githubusercontent.com"]
        catalog = {
            "example": {"env": "EXAMPLE_TOKEN", "domains": domains},
        }
        for drop in (True, False):
            with self.subTest(drop=drop):
                root = self.config(
                    '[secrets]\ngrants = ["example"]\n\n'
                    '[network]\nmode = "restricted"\n'
                    f"drop_github_after_provision = {str(drop).lower()}\n"
                    f"public_domains = {json.dumps(domains)}\n"
                )
                coverage = POLICY.render_policy(
                    root, None, secret_catalog=catalog, coverage=True
                )["secrets"][0]["coverage"]
                for domain in POLICY.GITHUB_BOOTSTRAP_DOMAINS:
                    self.assertEqual(
                        coverage[domain],
                        "NOT GRANTED" if drop else "granted by public_domains",
                    )
                self.assertEqual(
                    coverage["raw.githubusercontent.com"], "granted by public_domains"
                )

    def github_drop_policy(self) -> tuple[Path, dict]:
        root = self.config(
            '[network]\nmode = "restricted"\ndrop_github_after_provision = true\n'
            'public_domains = ["github.com", "registry.npmjs.org", "raw.githubusercontent.com"]\n'
        )
        original_resolve = POLICY.resolve
        self.addCleanup(setattr, POLICY, "resolve", original_resolve)
        names = [
            *POLICY.BASE_RESTRICTED_DOMAINS,
            "registry.npmjs.org",
            "raw.githubusercontent.com",
        ]
        POLICY.resolve = lambda domain: [
            ipaddress.ip_address(f"203.0.113.{names.index(domain) + 1}"),
            ipaddress.ip_address(f"2001:db8::{names.index(domain) + 1}"),
        ]
        return root, POLICY.render_policy(root, None)

    def test_drop_github_preserves_bootstrap_and_cache_policy(self) -> None:
        root, policy = self.github_drop_policy()
        boot = {entry["name"] for entry in policy["strict_domains"]}
        runtime = policy["post_provision"]
        names = {entry["name"] for entry in runtime["strict_domains"]}
        self.assertTrue(set(POLICY.GITHUB_BOOTSTRAP_DOMAINS) <= boot)
        self.assertEqual(names, boot - set(POLICY.GITHUB_BOOTSTRAP_DOMAINS))
        self.assertIn("cache.nixos.org", names)
        self.assertIn("registry.npmjs.org", names)
        self.assertIn("raw.githubusercontent.com", names)
        for version in (4, 6):
            self.assertEqual(len(runtime[f"strict_v{version}"]), len(names))
            self.assertTrue(
                set(runtime[f"strict_v{version}"]) < set(policy[f"strict_v{version}"])
            )
        # Shared addresses stay if a retained domain also needs them.
        POLICY.resolve = lambda domain: [ipaddress.ip_address("203.0.113.10")]
        shared = POLICY.render_policy(root, None)
        self.assertEqual(shared["strict_v4"], shared["post_provision"]["strict_v4"])
        (root / ".sandbox.toml").write_text('[network]\nmode = "restricted"\n')
        omitted = POLICY.render_policy(root, None)
        self.assertNotIn("drop_github_after_provision", omitted)
        self.assertNotIn("post_provision", omitted)
        (root / ".sandbox.toml").write_text(
            '[network]\nmode = "restricted"\ndrop_github_after_provision = false\n'
        )
        disabled = POLICY.render_policy(root, None)
        self.assertFalse(disabled["drop_github_after_provision"])
        self.assertNotIn("post_provision", disabled)

    def github_drop_launcher(
        self, root: Path, policy: dict, step: str, backend: dict | None = None
    ) -> subprocess.CompletedProcess[str]:
        policy_file = root / "rendered-policy.json"
        policy_file.write_text(json.dumps(policy))
        harness = (
            f"source <(sed '$d' \"{SANDBOX_PATH}\")\n"
            'load_policy() { policy_json=$(cat "$TEST_POLICY"); network_mode=restricted; }\n'
            f'parse_target "{root}"\n{step}\n'
        )
        return subprocess.run(
            ["bash", "-c", harness],
            capture_output=True,
            text=True,
            check=False,
            env={
                **os.environ,
                "HOME": str(root),
                "XDG_STATE_HOME": str(root / "state"),
                "SANDBOX_GUEST_PROFILE": "/nix/store/fixed-sandbox-profile",
                "TEST_POLICY": str(policy_file),
                **(backend or QEMU_BACKEND),
            },
        )

    def test_drop_github_is_in_plan_digest_and_recorded_policy(self) -> None:
        root, policy = self.github_drop_policy()
        plan = self.github_drop_launcher(root, policy, "show_plan")
        self.assertEqual(plan.returncode, 0, plan.stderr)
        self.assertIn("network.drop_github_after_provision = true", plan.stdout)
        self.assertIn("narrow Squid and nftables before shell/exec", plan.stdout)
        runtime_plan = plan.stdout.split("Restricted domains after provisioning:", 1)[1]
        self.assertIn("cache.nixos.org", runtime_plan)
        self.assertIn("raw.githubusercontent.com", runtime_plan)
        self.assertNotIn("github.com", runtime_plan)

        contract_step = 'jq -cS "$policy_contract" <<<"$policy_json"'
        enabled = self.github_drop_launcher(root, policy, contract_step)
        self.assertEqual(enabled.returncode, 0, enabled.stderr)
        contract = json.loads(enabled.stdout)
        self.assertTrue(contract["drop_github_after_provision"])
        self.assertNotIn("post_provision", contract)
        recorded = self.github_drop_launcher(root, policy, "record_policy")
        self.assertEqual(recorded.returncode, 0, recorded.stderr)
        moved = json.loads(json.dumps(policy))
        for observed in (moved, moved["post_provision"]):
            observed["strict_domains"][0]["addresses"] = ["203.0.113.99"]
            observed["strict_v4"] = ["203.0.113.99"]
        matched = self.github_drop_launcher(root, moved, "policy_matches_instance")
        self.assertEqual(matched.returncode, 0, matched.stderr)
        for value in (False, None):
            changed = dict(policy)
            if value is None:
                changed.pop("drop_github_after_provision")
            else:
                changed["drop_github_after_provision"] = value
            with self.subTest(value=value):
                disabled = self.github_drop_launcher(root, changed, contract_step)
                self.assertEqual(disabled.returncode, 0, disabled.stderr)
                self.assertNotEqual(
                    POLICY.file_digest_data(contract),
                    POLICY.file_digest_data(json.loads(disabled.stdout)),
                )
                refused = self.github_drop_launcher(
                    root, changed, "policy_matches_instance"
                )
                self.assertNotEqual(refused.returncode, 0)
                self.assertIn("drop_github_after_provision", refused.stderr)
                self.assertIn("destroy and recreate", refused.stderr)

    def test_drop_github_gates_start_shell_and_exec_on_completion(self) -> None:
        root, policy = self.github_drop_policy()
        # The fake guest answers profile-ready, but independently controls
        # the root-owned network marker. The persistent legacy marker exists
        # in every state, as it could during boot. No agent command may
        # precede this boot's /run marker.
        for action in ("start", "shell", "exec"):
            for state in ("pending", "unreachable", "ready"):
                with self.subTest(action=action, state=state):
                    step = (
                        "check_host() { :; }; show_plan() { :; }; confirm_start() { :; }\n"
                        "limactl() {\n"
                        '  case "$1" in\n'
                        '    list) echo "$instance";;\n'
                        "    start) :;;\n"
                        "    shell)\n"
                        '      if [[ "$*" == *"sudo test -e"* ]]; then\n'
                        '        [[ "${@: -1}" == /run/coding-sandbox-github-dropped ]] || return 0\n'
                        f"        [[ {state!r} != unreachable ]] || return 255\n"
                        f"        [[ {state!r} == ready ]]\n"
                        '      elif [[ "$*" == *"sudo sh -c"* ]]; then echo ready\n'
                        "      else echo AGENT_COMMAND; fi;;\n"
                        "  esac\n"
                        "}\n"
                        "record_policy\n"
                        "command=(true)\n"
                        + (
                            "start"
                            if action == "start"
                            else f"instance_action {action}"
                        )
                    )
                    result = self.github_drop_launcher(root, policy, step)
                    if state == "ready":
                        self.assertEqual(result.returncode, 0, result.stderr)
                        if action != "start":
                            self.assertIn("AGENT_COMMAND", result.stdout)
                    else:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn(
                            "post-provision GitHub network restriction", result.stderr
                        )
                        self.assertNotIn("AGENT_COMMAND", result.stdout)

    def test_drop_github_template_narrows_both_sinks_after_profile(self) -> None:
        root, policy = self.github_drop_policy()
        for backend in (VZ_BACKEND, QEMU_BACKEND):
            with self.subTest(backend=backend["SANDBOX_VM_TYPE"]):
                result = self.github_drop_launcher(
                    root, policy, "show_template", backend
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                template = result.stdout
                self.assertLess(
                    template.index('nix run "$profile#home-manager"'),
                    template.index("systemctl stop squid"),
                )
                provision = template.rsplit("- mode: system\n  script: |\n", 1)[1]
                script = "\n".join(line[4:] for line in provision.splitlines()) + "\n"
                self.assertNotIn("github.com", script)
                self.assertIn("cache.nixos.org", script)
                self.assertIn("registry.npmjs.org", script)
                self.assertIn("raw.githubusercontent.com", script)
                self.assertIn("nft -f /etc/nftables.conf", script)
                self.assertLess(
                    script.index("systemctl stop squid"), script.index("nft -f")
                )
                self.assertLess(
                    script.index("nft -f"), script.index("systemctl start squid")
                )
                self.assertLess(
                    script.index("systemctl start squid"),
                    script.index("touch /run/coding-sandbox-github-dropped"),
                )
        # Execute that rendered step in a redirected filesystem with fake
        # services, checking actual file contents and failure propagation.
        guest = root / "guest"
        (guest / "etc/squid").mkdir(parents=True)
        (guest / "etc/coding-sandbox").mkdir()
        (guest / "run").mkdir()
        state_dir = guest / "home/agent/.local/state/coding-sandbox"
        state_dir.mkdir(parents=True)
        (state_dir / "profile-ready").touch()
        nft_config = guest / "etc/nftables.conf"
        initial_nft = "\n".join(
            re.search(
                r"    cat >/etc/nftables.conf <<NFT\n(.*?)    NFT", template, re.DOTALL
            )
            .group(1)
            .splitlines()
        )
        initial_nft = "\n".join(line[4:] for line in initial_nft.splitlines()) + "\n"
        redirected = (
            script.replace("/etc/", f"{guest}/etc/")
            .replace("/home/agent/", f"{guest}/home/agent/")
            .replace("/run/", f"{guest}/run/")
        )
        marker = guest / "run/coding-sandbox-github-dropped"
        for fail in ("none", "parse", "nft", "start"):
            for ipv6 in ("", "inet6 2001:db8::10/64 scope global"):
                with self.subTest(fail=fail, ipv6=bool(ipv6)):
                    marker.touch()  # A prior success cannot mask a new failure.
                    nft_config.write_text(initial_nft)
                    harness = (
                        'ip() { printf "%s" "$TEST_IPV6"; }\n'
                        'systemctl() { [[ "$*" != "start squid" || "$TEST_FAIL" != start ]]; }\n'
                        'squid() { [[ "$TEST_FAIL" != parse ]]; }\n'
                        'nft() { [[ "$TEST_FAIL" != nft ]]; }\n' + redirected
                    )
                    applied = subprocess.run(
                        ["bash", "-c", harness],
                        capture_output=True,
                        text=True,
                        check=False,
                        env={**os.environ, "TEST_FAIL": fail, "TEST_IPV6": ipv6},
                    )
                    self.assertEqual(
                        applied.returncode == 0, fail == "none", applied.stderr
                    )
                    self.assertEqual(marker.exists(), fail == "none")
                    domains = (
                        (guest / "etc/squid/coding-sandbox.domains")
                        .read_text()
                        .splitlines()
                    )
                    self.assertEqual(
                        domains,
                        [
                            entry["name"]
                            for entry in policy["post_provision"]["strict_domains"]
                        ],
                    )
                    hosts = (guest / "etc/squid/coding-sandbox.hosts").read_text()
                    self.assertNotIn("github.com", hosts)
                    self.assertEqual("2001:db8::" in hosts, bool(ipv6))
                    for version in (4, 6):
                        block = re.search(
                            rf"  set strict_v{version} {{\n(.*?)\n  }}",
                            nft_config.read_text(),
                            re.DOTALL,
                        ).group(1)
                        self.assertIn(
                            "elements = { "
                            + ", ".join(policy["post_provision"][f"strict_v{version}"])
                            + " }",
                            block,
                        )
        disabled = dict(policy, drop_github_after_provision=False)
        result = self.github_drop_launcher(root, disabled, "show_template")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("systemctl stop squid", result.stdout)

    def test_callback_ranges_are_strict_and_normalized(self) -> None:
        root = self.config("[callbacks]\nport_ranges = [[8080, 8080], [8020, 8040]]\n")
        self.assertEqual(
            POLICY.render_policy(root, None)["callbacks"]["port_ranges"],
            [[8020, 8040], [8080, 8080]],
        )

        for text in (
            "[callbacks]\nport_ranges = true\n",
            "[callbacks]\nport_ranges = [[8020]]\n",
            "[callbacks]\nport_ranges = [[true, 8040]]\n",
            '[callbacks]\nport_ranges = [["8020", 8040]]\n',
            "[callbacks]\nport_ranges = [[1023, 8040]]\n",
            "[callbacks]\nport_ranges = [[8040, 8020]]\n",
            "[callbacks]\nport_ranges = [[8020, 8040], [8040, 8050]]\n",
            "[callbacks]\nport_ranges = [[8020, 8040], [8020, 8040]]\n",
            "[callbacks]\nunknown = []\n",
        ):
            with self.subTest(text=text), self.assertRaises(POLICY.PolicyError):
                POLICY.render_policy(self.config(text), None)

    def test_environment_is_literal_and_validated(self) -> None:
        policy = POLICY.render_policy(
            self.config(
                "[environment]\n"
                'UV_INDEX_URL = "https://pypi-proxy.cloud.databricks.com/simple"\n'
                'BROWSER = "none"\n'
            ),
            None,
        )
        self.assertEqual(
            policy["environment"],
            {
                "BROWSER": "none",
                "UV_INDEX_URL": "https://pypi-proxy.cloud.databricks.com/simple",
            },
        )
        for text in (
            'environment = "no"\n',
            '[environment]\nBAD-NAME = "no"\n',
            "[environment]\nVALUE = true\n",
        ):
            with self.subTest(text=text), self.assertRaises(POLICY.PolicyError):
                POLICY.render_policy(self.config(text), None)

    def test_non_git_mount_defaults_read_only_and_resolves_from_spec(self) -> None:
        root = self.config("")
        source = root / "shared"
        source.mkdir()
        (root / ".sandbox.toml").write_text(
            '[[mounts]]\npath = "shared"\nmount_point = "/workspace"\n'
        )
        mount = POLICY.render_policy(root, None)["mounts"][0]
        self.assertEqual(mount["source"], str(source.resolve()))
        self.assertEqual(mount["kind"], "path")
        self.assertEqual(mount["access"], "ro")
        self.assertIsNone(mount["branch"])

    def test_git_mount_requires_branch_and_defaults_read_write(self) -> None:
        root = self.config("")
        subprocess.run(["git", "init", "-q", str(root)], check=True)
        (root / "tracked").write_text("x")
        subprocess.run(["git", "-C", str(root), "add", "tracked"], check=True)
        subprocess.run(
            [
                "git",
                "-C",
                str(root),
                "-c",
                "core.hooksPath=/dev/null",
                "-c",
                "user.name=test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "-qm",
                "initial",
            ],
            check=True,
        )

        (root / ".sandbox.toml").write_text(
            "[[mounts]]\n"
            'path = "."\n'
            'mount_point = "/workspace"\n'
            'branch = "sandbox/test"\n'
        )
        mount = POLICY.render_policy(root, None)["mounts"][0]
        self.assertEqual(mount["kind"], "git")
        self.assertEqual(mount["access"], "rw")
        self.assertEqual(mount["branch"], "sandbox/test")

        (root / ".sandbox.toml").write_text(
            '[[mounts]]\npath = "."\nmount_point = "/workspace"\n'
        )
        with self.assertRaises(POLICY.PolicyError):
            POLICY.render_policy(root, None)

    def test_mounts_reject_unsafe_shape(self) -> None:
        root = self.config("")
        source = root / "shared"
        source.mkdir()
        for text in (
            '[[mounts]]\npath = "shared"\nmount_point = "workspace"\n',
            '[[mounts]]\npath = "shared"\nmount_point = "/workspace"\nbranch = "main"\n',
            '[[mounts]]\npath = "shared"\nmount_point = "/workspace"\naccess = "write"\n',
            '[[mounts]]\npath = "shared"\nmount_point = "/sandbox-spec/data"\n',
        ):
            with self.subTest(text=text):
                (root / ".sandbox.toml").write_text(text)
                with self.assertRaises(POLICY.PolicyError):
                    POLICY.render_policy(root, None)

    def test_profile_files_must_be_under_mounts_and_are_digested(self) -> None:
        root = self.config("")
        source = root / "sandbox"
        source.mkdir()
        module = source / "profile.nix"
        startup = source / "bootstrap.sh"
        module.write_text("{ pkgs, ... }: { home.packages = [ pkgs.hello ]; }\n")
        startup.write_text("#!/usr/bin/env bash\nprintf ready\\n\n")
        (root / ".sandbox.toml").write_text(
            '[[mounts]]\npath = "sandbox"\nmount_point = "/sandbox"\n\n'
            '[profile]\nmodules = ["sandbox/profile.nix"]\n\n'
            '[[startup]]\nname = "bootstrap"\npath = "sandbox/bootstrap.sh"\nargs = ["--quiet"]\n'
        )

        policy = POLICY.render_policy(root, None)
        self.assertEqual(
            policy["profile"]["modules"][0]["guest_path"], "/sandbox/profile.nix"
        )
        self.assertEqual(policy["startup"][0]["guest_path"], "/sandbox/bootstrap.sh")
        self.assertEqual(policy["startup"][0]["args"], ["--quiet"])
        self.assertTrue(policy["profile"]["digest"].startswith("sha256:"))
        original_digest = policy["profile"]["digest"]
        startup.write_text("#!/usr/bin/env bash\nprintf changed\\n\n")
        self.assertNotEqual(
            POLICY.render_policy(root, None)["profile"]["digest"], original_digest
        )

        (root / ".sandbox.toml").write_text(
            '[profile]\nmodules = ["sandbox/profile.nix"]\n'
        )
        with self.assertRaises(POLICY.PolicyError):
            POLICY.render_policy(root, None)

    def test_profile_and_startup_schema_rejects_unsafe_entries(self) -> None:
        root = self.config("")
        source = root / "sandbox"
        source.mkdir()
        (source / "profile.nix").write_text("{ ... }: { }\n")
        (source / "bootstrap.sh").write_text("true\n")
        mount = '[[mounts]]\npath = "sandbox"\nmount_point = "/sandbox"\n\n'
        for text in (
            mount + "[profile]\nunknown = []\n",
            mount + '[profile]\nmodules = "sandbox/profile.nix"\n',
            mount + '[[startup]]\nname = "bad name"\npath = "sandbox/bootstrap.sh"\n',
            mount
            + '[[startup]]\nname = "same"\npath = "sandbox/bootstrap.sh"\n\n'
            + '[[startup]]\nname = "same"\npath = "sandbox/bootstrap.sh"\n',
            mount
            + '[[startup]]\nname = "bootstrap"\npath = "sandbox/bootstrap.sh"\nargs = [1]\n',
        ):
            with self.subTest(text=text):
                (root / ".sandbox.toml").write_text(text)
                with self.assertRaises(POLICY.PolicyError):
                    POLICY.render_policy(root, None)

    def test_bundles_resolve_only_from_the_platform_catalog(self) -> None:
        catalog = bundle_catalog()
        root = self.config('[profile]\nbundles = ["agent-pi", "uv"]\n')
        policy = POLICY.render_policy(root, None, catalog)
        self.assertEqual(
            [bundle["name"] for bundle in policy["profile"]["bundles"]],
            ["agent-pi", "uv"],
        )
        self.assertEqual(policy["profile"]["bundles"][1]["commands"], ["uv", "uvx"])
        self.assertEqual(policy["guest_pins"], catalog["pins"])

        for value in (
            '"unknown"',
            '"uv", "uv"',
            '"./bundles/uv.nix"',
            '"/nix/store/uv-0.13.7"',
            '"https://example.com/uv.nix"',
            '"pkgs.uv"',
            '"github:astral-sh/uv"',
            "1",
        ):
            with self.subTest(value=value), self.assertRaises(POLICY.PolicyError):
                POLICY.render_policy(
                    self.config(f"[profile]\nbundles = [{value}]\n"), None, catalog
                )
        with self.assertRaises(POLICY.PolicyError):
            POLICY.render_policy(
                self.config('[profile]\nbundles = "uv"\n'), None, catalog
            )
        # Without a catalog (an older launcher), no name is accepted.
        with self.assertRaises(POLICY.PolicyError):
            POLICY.render_policy(root, None)

    def test_restricted_mode_requires_declared_bundle_fetch_domains(self) -> None:
        catalog = bundle_catalog()
        catalog["bundles"]["uv"]["fetch_domains"] = ["proxy.golang.org"]
        original_resolve = POLICY.resolve
        self.addCleanup(setattr, POLICY, "resolve", original_resolve)
        POLICY.resolve = lambda domain: [ipaddress.ip_address("203.0.113.10")]

        root = self.config('[profile]\nbundles = ["uv"]\n')
        POLICY.render_policy(root, None, catalog)  # public: nothing to declare
        with self.assertRaisesRegex(POLICY.PolicyError, "proxy.golang.org"):
            POLICY.render_policy(root, "restricted", catalog)

        root = self.config(
            '[network]\npublic_domains = ["proxy.golang.org"]\n\n'
            '[profile]\nbundles = ["uv"]\n'
        )
        policy = POLICY.render_policy(root, "restricted", catalog)
        self.assertIn(
            "proxy.golang.org", [entry["name"] for entry in policy["strict_domains"]]
        )

    def test_bundle_source_digest_is_policy_but_store_paths_are_not(self) -> None:
        root = self.config('[profile]\nbundles = ["uv"]\n')
        digest = POLICY.render_policy(root, None, bundle_catalog())["profile"]["digest"]
        self.assertEqual(
            POLICY.render_policy(root, None, bundle_catalog(uv_path="uv-0.14.0"))[
                "profile"
            ]["digest"],
            digest,
        )
        self.assertNotEqual(
            POLICY.render_policy(root, None, bundle_catalog(uv_digest="changed"))[
                "profile"
            ]["digest"],
            digest,
        )

    def test_no_bundle_profiles_keep_their_recorded_shape(self) -> None:
        root = self.config('[network]\nmode = "public"\n')
        without = POLICY.render_policy(root, None)
        with_catalog = POLICY.render_policy(root, None, bundle_catalog())
        self.assertNotIn("bundles", with_catalog["profile"])
        self.assertEqual(with_catalog["profile"], without["profile"])
        self.assertEqual(
            {key: value for key, value in with_catalog.items() if key != "guest_pins"},
            without,
        )

    def test_existing_vm_rejects_changed_bundle_source_only(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name)
        project = base / "project"
        project.mkdir()
        (project / ".sandbox.toml").write_text('[profile]\nbundles = ["uv"]\n')
        catalog = base / "catalog.json"
        environment = {
            **os.environ,
            "HOME": str(base),
            "XDG_STATE_HOME": str(base / "state"),
            "SANDBOX_GUEST_PROFILE": "/nix/store/fixed-sandbox-profile",
            "SANDBOX_POLICY_HELPER": str(POLICY_PATH),
            "SANDBOX_BUNDLE_CATALOG": str(catalog),
            **QEMU_BACKEND,
        }

        def run(step: str) -> subprocess.CompletedProcess[str]:
            harness = (
                f"source <(sed '$d' \"{SANDBOX_PATH}\")\n"
                f'parse_target "{project}"\n{step}\n'
            )
            return subprocess.run(
                ["bash", "-c", harness],
                check=False,
                capture_output=True,
                env=environment,
                text=True,
            )

        catalog.write_text(json.dumps(bundle_catalog()))
        recorded = run("record_policy")
        self.assertEqual(recorded.returncode, 0, recorded.stderr)

        # A flake.lock bump moves pins and store paths: the VM keeps its own.
        moved = bundle_catalog(uv_path="uv-0.14.0")
        moved["pins"]["nixpkgs"]["rev"] = "0123456789abcdef0123"
        catalog.write_text(json.dumps(moved))
        result = run(
            'policy_matches_instance; jq -r ".profile.bundles[0].packages[0].path" <<<"$policy_json"'
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), "/nix/store/uv-0.13.7")

        # A changed bundle definition is a policy change.
        catalog.write_text(json.dumps(bundle_catalog(uv_digest="changed")))
        result = run("policy_matches_instance")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("effective policy changed", result.stderr)

    def test_start_fails_when_guest_provisioning_did_not_finish(self) -> None:
        root = self.config("")
        environment = {
            **os.environ,
            "HOME": str(root),
            "SANDBOX_GUEST_PROFILE": "/nix/store/fixed-sandbox-profile",
            "SANDBOX_POLICY_HELPER": str(POLICY_PATH),
            **QEMU_BACKEND,
        }

        def check(guest_state: str) -> subprocess.CompletedProcess[str]:
            # limactl stand-in: answers the readiness probe, `sudo cat` and
            # `sudo tail` from the named guest state.
            harness = (
                f"source <(sed '$d' \"{SANDBOX_PATH}\")\n"
                f'parse_target "{root}"\n'
                "limactl() {\n"
                f"  [[ {guest_state!r} != unreachable ]] || return 255\n"
                "  shift 4; shift  # shell --workdir DIR INSTANCE sudo\n"
                '  case "$1 $2" in\n'
                f'    "sh -c") [[ {guest_state!r} == ready ]] && echo ready || echo pending ;;\n'
                f'    "cat "*) [[ {guest_state!r} == startup ]] && echo bootstrap || return 1 ;;\n'
                '    "tail -n") echo "log tail for ${@: -1}" ;;\n'
                "  esac\n"
                "}\n"
                "check_provisioned\n"
            )
            return subprocess.run(
                ["bash", "-c", harness],
                check=False,
                capture_output=True,
                env=environment,
                text=True,
            )

        self.assertEqual(check("ready").returncode, 0)
        failed = check("activation")
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn("activation did not complete", failed.stderr)
        self.assertIn("home-manager.log", failed.stderr)
        self.assertIn("did not finish provisioning", failed.stderr)
        failed = check("startup")
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn("startup entry bootstrap failed", failed.stderr)
        self.assertIn("startup-bootstrap.log", failed.stderr)
        # A transport failure is not reported as a broken guest.
        failed = check("unreachable")
        self.assertNotEqual(failed.returncode, 0)
        self.assertIn("cannot inspect", failed.stderr)
        self.assertNotIn("destroy and recreate", failed.stderr)

    def test_template_composes_and_verifies_selected_profile_sources(self) -> None:
        root = self.config("")
        source = root / "sandbox"
        source.mkdir()
        (source / "profile.nix").write_text(
            "{ pkgs, ... }: { home.packages = [ pkgs.hello ]; }\n"
        )
        (source / "bootstrap.sh").write_text("#!/usr/bin/env bash\nprintf ready\\n")
        (root / ".sandbox.toml").write_text(
            '[[mounts]]\npath = "sandbox"\nmount_point = "/sandbox"\n\n'
            '[environment]\nUV_INDEX_URL = "https://pypi-proxy.cloud.databricks.com/simple"\n\n'
            '[storage]\nnix_store = "persistent"\n\n'
            '[profile]\nmodules = ["sandbox/profile.nix"]\n\n'
            '[[startup]]\nname = "bootstrap"\npath = "sandbox/bootstrap.sh"\nargs = ["--quiet"]\n'
        )
        environment = {
            **os.environ,
            "HOME": str(root),
            "SANDBOX_GUEST_PROFILE": "/nix/store/fixed-sandbox-profile",
            "SANDBOX_POLICY_HELPER": str(POLICY_PATH),
            **VZ_BACKEND,
        }
        template = subprocess.run(
            ["bash", str(SANDBOX_PATH), "template", str(root)],
            check=True,
            capture_output=True,
            env=environment,
            text=True,
        ).stdout
        plan = subprocess.run(
            ["bash", str(SANDBOX_PATH), "plan", str(root)],
            check=True,
            capture_output=True,
            env=environment,
            text=True,
        ).stdout
        self.assertIn('(builtins.toPath "/sandbox/profile.nix")', template)
        self.assertIn('verify_source "$startup_path" "$startup_digest"', template)
        self.assertIn("startup-$startup_name.log", template)
        self.assertIn("switch --impure --flake", template)
        self.assertIn('PATH="$agent_profile_path"', template)
        self.assertIn("additionalDisks:", template)
        self.assertIn("format: true", template)
        self.assertIn("persistent_nix_root=/mnt/lima-s", template)
        self.assertIn('mount --bind "$persistent_nix_root/store" /nix/store', template)
        self.assertIn(
            "apt-get install -y ca-certificates curl git jq nftables unzip", template
        )
        # Tools come only from pinned bundles: no latest-at-boot installer.
        self.assertNotIn("databricks/setup-cli", template)
        self.assertNotIn("astral.sh/uv/install.sh", template)
        self.assertNotIn("github:nix-community/home-manager", template)
        self.assertIn('nix run "$profile#home-manager" -- switch', template)
        self.assertIn("sandbox-bundles.json", template)
        self.assertIn(
            "export UV_INDEX_URL='https://pypi-proxy.cloud.databricks.com/simple'",
            template,
        )
        self.assertIn('export PATH="$HOME/.local/bin:$PATH"', template)
        self.assertLess(
            template.index("ct state established,related accept"),
            template.index("ip daddr @protected_v4 drop"),
        )
        self.assertIn("Selected profile: sha256:", plan)
        self.assertIn("bundles: none", plan)
        self.assertIn("Guest pins:   not recorded", plan)
        self.assertIn("startup: bootstrap: /sandbox/bootstrap.sh", plan)
        self.assertIn("Nix store:    persistent Lima disk", plan)
        self.assertIn(
            'UV_INDEX_URL="https://pypi-proxy.cloud.databricks.com/simple"', plan
        )

    def test_plan_and_template_show_and_verify_selected_bundles(self) -> None:
        root = self.config('[profile]\nbundles = ["uv", "agent-pi"]\n')
        catalog = root / "catalog.json"
        catalog.write_text(json.dumps(bundle_catalog()))
        environment = {
            **os.environ,
            "HOME": str(root),
            "SANDBOX_GUEST_PROFILE": "/nix/store/fixed-sandbox-profile",
            "SANDBOX_POLICY_HELPER": str(POLICY_PATH),
            "SANDBOX_BUNDLE_CATALOG": str(catalog),
            **QEMU_BACKEND,
        }

        def launcher(command: str) -> str:
            return subprocess.run(
                ["bash", str(SANDBOX_PATH), command, str(root)],
                check=True,
                capture_output=True,
                env=environment,
                text=True,
            ).stdout

        plan = launcher("plan")
        self.assertIn(
            "Guest pins:   home-manager 6eb2d33d1d0c, nixpkgs b349185bb79c,"
            " nixpkgs-unstable d5cc68339997, omnigent b3c24cabc178",
            plan,
        )
        self.assertIn("    bundle: uv [sha256:a]\n", plan)
        self.assertIn("      commands: uv, uvx\n", plan)
        self.assertIn("      uv 0.13.7 /nix/store/uv-0.13.7\n", plan)
        self.assertIn(
            "      pi-coding-agent 1.5.2 /nix/store/pi-coding-agent-1.5.2\n", plan
        )
        self.assertLess(plan.index("bundle: uv"), plan.index("bundle: agent-pi"))

        template = launcher("template")
        self.assertIn('"/nix/store/uv-0.13.7"', template)
        self.assertIn("bundle store path missing from the agent profile", template)
        self.assertIn(".local/state/nix/profiles/home-manager", template)

        # A NixOS (qemu) host seeds the selected bundles from its own store
        # through a read-only mount, imported before the profile switch.
        self.assertIn(
            "  Guest packages: bundles pre-seeded from this host's store", plan
        )
        self.assertIn("-> /mnt/sandbox-seed [ro]", plan)
        seed_dir = str(root / ".local/state/coding-sandbox")
        self.assertRegex(
            template,
            rf'- location: "{re.escape(seed_dir)}/coding-sandbox-[^"]+\.seed"\n'
            r"  mountPoint: /mnt/sandbox-seed\n  writable: false\n",
        )
        self.assertLess(
            template.index("cp -a /mnt/sandbox-seed/."),
            template.index('nix run "$profile#home-manager"'),
        )

        # A macOS (VZ) host cannot build Linux paths: no seed is rendered.
        environment.update(VZ_BACKEND)
        vz_plan = launcher("plan")
        vz_template = launcher("template")
        self.assertIn(
            "  Guest packages: bundles substituted or built in the guest", vz_plan
        )
        self.assertNotIn("sandbox-seed", vz_plan + vz_template)

    def test_template_allows_only_declared_loopback_callback_ranges(self) -> None:
        root = self.config("")
        environment = {
            **os.environ,
            "HOME": str(root),
            "SANDBOX_GUEST_PROFILE": "/nix/store/fixed-sandbox-profile",
            "SANDBOX_POLICY_HELPER": str(POLICY_PATH),
            **VZ_BACKEND,
        }

        template_without_callbacks = subprocess.run(
            ["bash", str(SANDBOX_PATH), "template", str(root)],
            check=True,
            capture_output=True,
            env=environment,
            text=True,
        ).stdout
        self.assertIn("guestPortRange: [1, 65535]", template_without_callbacks)
        self.assertIn("proto: any\n  ignore: true", template_without_callbacks)
        self.assertNotIn('hostIP: "127.0.0.1"', template_without_callbacks)

        (root / ".sandbox.toml").write_text(
            "[callbacks]\nport_ranges = [[8080, 8080], [8020, 8040]]\n"
        )
        template_with_callbacks = subprocess.run(
            ["bash", str(SANDBOX_PATH), "template", str(root)],
            check=True,
            capture_output=True,
            env=environment,
            text=True,
        ).stdout
        deny_index = template_with_callbacks.index("guestPortRange: [1, 65535]")
        first_callback_index = template_with_callbacks.index(
            "guestPortRange: [8020, 8040]"
        )
        second_callback_index = template_with_callbacks.index(
            "guestPortRange: [8080, 8080]"
        )
        self.assertLess(first_callback_index, second_callback_index)
        self.assertLess(second_callback_index, deny_index)
        self.assertEqual(template_with_callbacks.count('hostIP: "127.0.0.1"'), 2)
        self.assertIn(
            "guestPortRange: [8020, 8040]\n"
            '  hostIP: "127.0.0.1"\n'
            "  hostPortRange: [8020, 8040]\n"
            "  proto: tcp",
            template_with_callbacks,
        )
        self.assertIn(
            "Browser callbacks: dynamic TCP forwarding on host loopback only",
            subprocess.run(
                ["bash", str(SANDBOX_PATH), "plan", str(root)],
                check=True,
                capture_output=True,
                env=environment,
                text=True,
            ).stdout,
        )

    def test_template_follows_the_build_time_vm_backend(self) -> None:
        root = self.config("")
        rendered = {}
        for backend in (VZ_BACKEND, QEMU_BACKEND):
            environment = {
                **os.environ,
                "HOME": str(root),
                "XDG_STATE_HOME": str(root / "state"),
                "SANDBOX_GUEST_PROFILE": "/nix/store/fixed-sandbox-profile",
                "SANDBOX_POLICY_HELPER": str(POLICY_PATH),
                **backend,
            }
            rendered[backend["SANDBOX_VM_TYPE"]] = tuple(
                subprocess.run(
                    ["bash", str(SANDBOX_PATH), command, str(root)],
                    check=True,
                    capture_output=True,
                    env=environment,
                    text=True,
                ).stdout
                for command in ("template", "plan")
            )

        vz_template, vz_plan = rendered["vz"]
        qemu_template, qemu_plan = rendered["qemu"]
        self.assertIn("vmType: vz\narch: aarch64\nmountType: virtiofs\n", vz_template)
        self.assertIn("rosetta:", vz_template)
        self.assertIn("Ubuntu aarch64 under Apple Virtualization (VZ)", vz_plan)
        self.assertIn("vmType: qemu\narch: x86_64\nmountType: 9p\n", qemu_template)
        self.assertNotIn("rosetta", qemu_template)
        self.assertNotIn("vmOpts:", qemu_template)
        self.assertIn("Ubuntu x86_64 under QEMU/KVM", qemu_plan)
        # 9p checks access against the host uid, so the agent takes it and the
        # privileged transport account moves aside; VZ keeps Lima's defaults.
        self.assertIn("  uid: 64000\n", qemu_template)
        self.assertIn(f"--shell /bin/bash --uid {os.getuid()} agent", qemu_template)
        self.assertNotIn("uid: 64000", vz_template)
        self.assertIn("--shell /bin/bash  agent", vz_template)
        self.assertNotIn("agent_uid_flag", vz_template + qemu_template)
        # Open mode renders its own provision script; it must map the uid too.
        qemu_open = subprocess.run(
            ["bash", str(SANDBOX_PATH), "template", "--network", "open", str(root)],
            check=True,
            capture_output=True,
            env=environment,
            text=True,
        ).stdout
        self.assertIn(f"--shell /bin/bash --uid {os.getuid()} agent", qemu_open)
        self.assertIn("fec0::/10 (site-local)", qemu_plan)
        for template in (vz_template, qemu_template):
            # DNS goes only to the resolver(s) discovered on the default-route
            # link, never to the gateway by assumption.
            self.assertIn("ip daddr { $resolver_set } udp dport 53 accept", template)
            self.assertIn("ip daddr { $resolver_set } tcp dport 53 accept", template)
            self.assertNotIn("ip daddr $gateway", template)
            # QEMU's site-local fec0::2 gateway reaches the host's loopback.
            self.assertIn("elements = { fc00::/7, fec0::/10, fe80::/10 }", template)

    def test_failed_worktree_creation_stops_the_launcher(self) -> None:
        # Two network modes of one project are separate instances wanting the
        # same branch; Git refuses the second worktree. That failure happens
        # inside a command substitution and must stop the launcher rather
        # than render an empty directory as the /workspace mount.
        root = self.config("")
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
        subprocess.run([*git, "init", "-q", str(root)], check=True)
        subprocess.run(
            [*git, "-C", str(root), "commit", "-q", "--allow-empty", "-m", "init"],
            check=True,
        )
        (root / ".sandbox.toml").write_text(
            '[[mounts]]\npath = "."\nbranch = "sandbox/shared"\nmount_point = "/workspace"\n'
        )
        environment = {
            **os.environ,
            "HOME": str(root),
            "XDG_STATE_HOME": str(root / "state"),
            "SANDBOX_GUEST_PROFILE": "/nix/store/fixed-sandbox-profile",
            "SANDBOX_POLICY_HELPER": str(POLICY_PATH),
            **QEMU_BACKEND,
        }

        def template(mode: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                ["bash", str(SANDBOX_PATH), "template", "--network", mode, str(root)],
                check=False,
                capture_output=True,
                env=environment,
                text=True,
            )

        first = template("public")
        self.assertEqual(first.returncode, 0, first.stderr)
        second = template("open")
        self.assertNotEqual(second.returncode, 0)
        self.assertIn("sandbox/shared", second.stderr)
        self.assertNotIn("mountPoint: /workspace", second.stdout)

    def test_github_grant_is_strict_normalized_and_optional(self) -> None:
        self.assertNotIn("github", POLICY.render_policy(self.config(""), None))
        root = self.config(
            '[github]\nrepository = "ianepreston/nixos"\n\n'
            '[github.permissions]\npull_requests = "write"\ncontents = "read"\n'
        )
        self.assertEqual(
            POLICY.render_policy(root, None)["github"],
            {
                "repository": "ianepreston/nixos",
                "permissions": {"contents": "read", "pull_requests": "write"},
            },
        )
        for text in (
            'github = "ianepreston/nixos"\n',
            '[github]\nrepository = "ianepreston/nixos"\n',
            '[github]\nrepository = "ianepreston/nixos"\npermissions = {}\n',
            '[github]\nrepository = "ianepreston"\npermissions = { contents = "read" }\n',
            '[github]\nrepository = "a/b/c"\npermissions = { contents = "read" }\n',
            '[github]\nrepository = "-bad/repo"\npermissions = { contents = "read" }\n',
            '[github]\nrepository = "'
            + "-".join("abcdefghijklmnopqrstu")
            + '/r"\npermissions = { contents = "read" }\n',
            '[github]\nrepository = "owner/.."\npermissions = { contents = "read" }\n',
            '[github]\nrepository = "o/r"\npermissions = { issues = "write" }\n',
            '[github]\nrepository = "o/r"\npermissions = { administration = "read" }\n',
            '[github]\nrepository = "o/r"\npermissions = { contents = "admin" }\n',
            '[github]\nrepository = "o/r"\ntoken = "x"\npermissions = { contents = "read" }\n',
        ):
            with self.subTest(text=text), self.assertRaises(POLICY.PolicyError):
                POLICY.render_policy(self.config(text), None)

    def test_github_grant_reserves_credential_environment_names(self) -> None:
        grant = '[github]\nrepository = "o/r"\npermissions = { contents = "read" }\n'
        for name in ("GH_TOKEN", "GITHUB_TOKEN", "GH_HOST", "GIT_CONFIG_COUNT"):
            with self.subTest(name=name), self.assertRaises(POLICY.PolicyError):
                POLICY.render_policy(
                    self.config(f'{grant}\n[environment]\n{name} = "x"\n'), None
                )
        # Without a grant the names stay ordinary literal environment.
        self.assertEqual(
            POLICY.render_policy(
                self.config('[environment]\nGH_HOST = "github.com"\n'), None
            )["environment"],
            {"GH_HOST": "github.com"},
        )

    def test_github_session_token_reaches_only_the_new_agent_process(self) -> None:
        sentinel = "ghs_SENTINELtoken0123456789"
        installation = "918273645"
        bash = subprocess.run(
            ["sh", "-c", "command -v bash"], capture_output=True, text=True, check=True
        ).stdout.strip()

        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name)
        bin_dir, logs, shm, agent_home, project = (
            base / "bin",
            base / "logs",
            base / "shm",
            base / "agent",
            base / "project",
        )
        for directory in (bin_dir, logs, shm, agent_home, project):
            directory.mkdir()
        (agent_home / ".config/coding-sandbox").mkdir(parents=True)
        (agent_home / ".config/coding-sandbox/environment.sh").write_text("")
        key, app_id = base / "app.pem", base / "app-id"
        subprocess.run(
            ["openssl", "genrsa", "-out", str(key), "2048"],
            check=True,
            capture_output=True,
        )
        app_id.write_text("123456\n")

        # limactl stand-in: runs the guest command locally with /dev/shm and
        # /home/agent mapped into the test directory, and logs every argv.
        (bin_dir / "limactl").write_text(
            f"""#!{bash}
set -euo pipefail
printf '%s\\n' "$*" >>"$FAKE_LOGS/argv"
case "$1" in
  list) printf '%s\\n' "$FAKE_INSTANCE" ;;
  shell)
    shift 3
    while [[ "$1" != -- ]]; do shift; done
    shift
    args=()
    for arg in "$@"; do
      case "$arg" in
        /dev/shm) arg=$FAKE_SHM ;;
        /dev/shm/*) arg="$FAKE_SHM/${{arg#/dev/shm/}}" ;;
        /home/agent) arg=$FAKE_AGENT_HOME ;;
        /etc/profile) arg=${{FAKE_PROFILE:-/dev/null}} ;;
      esac
      args+=("$arg")
    done
    HOME=$FAKE_AGENT_HOME "${{args[@]}}" | sed "s#$FAKE_SHM#/dev/shm#g"
    exit "${{PIPESTATUS[0]}}"
    ;;
  *) exit 1 ;;
esac
"""
        )
        # curl stand-in: answers from its stdin config, and logs argv/config.
        (bin_dir / "curl").write_text(
            f"""#!{bash}
set -euo pipefail
printf '%s\\n' "$*" >>"$FAKE_LOGS/argv"
config=$(cat)
printf '%s\\n' "$config" >>"$FAKE_LOGS/curl-config"
case "$config" in
  *'/repos/ianepreston/nixos/installation"'*) printf '{{"id":{installation}}}' ;;
  *'/app/installations/{installation}/access_tokens"'*) cat "$FAKE_TOKEN_RESPONSE" ;;
  *) printf '{{"message":"Not Found"}}'; exit 22 ;;
esac
"""
        )
        for tool in ("limactl", "curl"):
            (bin_dir / tool).chmod(0o755)

        (project / ".sandbox.toml").write_text(
            '[github]\nrepository = "ianepreston/nixos"\n\n'
            '[github.permissions]\ncontents = "write"\npull_requests = "write"\n'
        )

        def token_response(permissions: dict[str, str]) -> Path:
            path = base / "token.json"
            path.write_text(
                json.dumps(
                    {
                        "token": sentinel,
                        "expires_at": "2026-11-16T13:00:00Z",
                        "permissions": {"metadata": "read", **permissions},
                        "repositories": [{"full_name": "ianepreston/nixos"}],
                    }
                )
            )
            return path

        environment = {
            **os.environ,
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "HOME": str(base),
            "XDG_STATE_HOME": str(base / "state"),
            "SANDBOX_GUEST_PROFILE": "/nix/store/fixed-sandbox-profile",
            "SANDBOX_POLICY_HELPER": str(POLICY_PATH),
            "SANDBOX_GITHUB_APP_ID_FILE": str(app_id),
            "SANDBOX_GITHUB_APP_KEY_FILE": str(key),
            "FAKE_LOGS": str(logs),
            "FAKE_SHM": str(shm),
            "FAKE_AGENT_HOME": str(agent_home),
            "GIT_TERMINAL_PROMPT": "0",
            "GIT_ASKPASS": "false",
            "SSH_ASKPASS": "false",
            **QEMU_BACKEND,
        }
        # Run the real launcher functions with only the host-platform probe
        # stubbed, recording the policy as `sandbox start` would.
        harness = (
            f"source <(sed '$d' \"{SANDBOX_PATH}\")\n"
            "host_platform_check() { :; }\n"
            'parse_target "$2"; export FAKE_INSTANCE="$instance"; record_policy\n'
            'main "$@"\n'
        )
        guest_command = [
            "bash",
            "-c",
            (
                'printf "token=%s\\n" "${GH_TOKEN-unset}"; '
                'printf "protocol=https\\nhost=github.com\\n\\n" | git credential fill; '
                "exit 7"
            ),
        ]

        def launch(*arguments: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                [bash, "-c", harness, "sandbox-test", *arguments],
                check=False,
                capture_output=True,
                env=environment,
                text=True,
            )

        environment["FAKE_TOKEN_RESPONSE"] = str(
            token_response({"contents": "write", "pull_requests": "write"})
        )
        result = launch("exec", str(project), "--", *guest_command)
        self.assertEqual(result.returncode, 7, result.stderr + result.stdout)
        self.assertIn(f"token={sentinel}\n", result.stdout)
        self.assertIn(f"password={sentinel}\n", result.stdout)
        self.assertIn("username=x-access-token\n", result.stdout)
        self.assertEqual(list(shm.iterdir()), [], "staged credential was not removed")

        # The App JWT is RS256-signed by the host key, for this App, and
        # short-lived; it travelled only inside curl's stdin config.
        config = (logs / "curl-config").read_text()
        jwt = re.search(r"Authorization: Bearer ([^\"]+)", config).group(1)
        header, payload, signature = jwt.split(".")
        claims = json.loads(base64.urlsafe_b64decode(payload + "=="))
        self.assertEqual(claims["iss"], 123456)
        self.assertLessEqual(claims["exp"] - claims["iat"], 600)
        public_key, signed, signature_file = (
            base / "app.pub",
            base / "signed",
            base / "sig",
        )
        subprocess.run(
            ["openssl", "rsa", "-in", str(key), "-pubout", "-out", str(public_key)],
            check=True,
            capture_output=True,
        )
        signed.write_text(f"{header}.{payload}")
        signature_file.write_bytes(base64.urlsafe_b64decode(signature + "=="))
        subprocess.run(
            [
                "openssl",
                "dgst",
                "-sha256",
                "-verify",
                str(public_key),
                "-signature",
                str(signature_file),
                str(signed),
            ],
            check=True,
            capture_output=True,
        )
        self.assertIn(
            '"repositories":["nixos"]', config.replace('\\"', '"').replace(" ", "")
        )

        # No secret in any process argument, the policy record, or output.
        argv = (logs / "argv").read_text()
        for secret in (sentinel, jwt, installation):
            self.assertNotIn(secret, argv)
            self.assertNotIn(secret, result.stderr)
        for record in (base / "state/coding-sandbox").iterdir():
            self.assertNotIn(sentinel, record.read_text())
        for subcommand in ("plan", "template"):
            output = subprocess.run(
                ["bash", str(SANDBOX_PATH), subcommand, str(project)],
                capture_output=True,
                env=environment,
                text=True,
                check=True,
            ).stdout
            self.assertNotIn(sentinel, output)
            self.assertNotIn(str(key), output)
        plan = subprocess.run(
            ["bash", str(SANDBOX_PATH), "plan", str(project)],
            capture_output=True,
            env=environment,
            text=True,
            check=True,
        ).stdout
        self.assertIn("repository: ianepreston/nixos", plan)
        self.assertIn("permissions: contents:write, pull_requests:write", plan)
        self.assertIn("expiry: one hour; guest renewal unavailable", plan)
        self.assertNotIn("NOT READY", plan)

        # A token broader than the reviewed grant is refused before any
        # guest session starts.
        (logs / "argv").write_text("")
        environment["FAKE_TOKEN_RESPONSE"] = str(
            token_response(
                {"contents": "write", "pull_requests": "write", "issues": "write"}
            )
        )
        refused = launch("exec", str(project), "--", "true")
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("does not match the declared grant", refused.stderr)
        self.assertNotIn("sandbox-agent-exec", (logs / "argv").read_text())

        # A credential-free sandbox never contacts GitHub or stages anything.
        (logs / "argv").write_text("")
        (logs / "curl-config").unlink()
        (project / ".sandbox.toml").write_text("")
        free = launch("exec", str(project), "--", *guest_command)
        self.assertEqual(free.returncode, 7, free.stderr)
        self.assertIn("token=unset\n", free.stdout)
        argv = (logs / "argv").read_text()
        self.assertFalse((logs / "curl-config").exists())
        self.assertNotIn("sandbox-session-stage", argv)

        # Without provisioned App credentials, a grant fails closed.
        (project / ".sandbox.toml").write_text(
            '[github]\nrepository = "ianepreston/nixos"\n'
            'permissions = { contents = "read" }\n'
        )
        del environment["SANDBOX_GITHUB_APP_KEY_FILE"]
        missing = launch("exec", str(project), "--", "true")
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn("does not provision GitHub App credentials", missing.stderr)

    def secret_catalog(self, file: str | None = None) -> dict:
        """The shape coding-sandbox.nix renders into SANDBOX_SECRET_CATALOG."""
        return {
            "llm": {
                "description": "LLM gateway API key",
                "env": "LLAMA_API_KEY",
                "domains": ["llm.example.internal", "llm-two.example.internal"],
                "file": file,
            },
            "other": {
                "description": "another service",
                "env": "OTHER_API_KEY",
                "domains": [],
                "file": None,
            },
        }

    def test_secret_grants_resolve_only_from_the_host_catalog(self) -> None:
        catalog = self.secret_catalog()
        original_resolve = POLICY.resolve
        self.addCleanup(setattr, POLICY, "resolve", original_resolve)
        POLICY.resolve = lambda domain: [ipaddress.ip_address("100.64.12.34")]

        root = self.config(
            '[secrets]\ngrants = ["llm"]\n\n'
            '[network]\ninternal_domains = ["llm.example.internal"]\n'
        )
        self.assertNotIn(
            "coverage", POLICY.render_policy(root, None, None, catalog)["secrets"][0]
        )
        policy = POLICY.render_policy(root, None, None, catalog, coverage=True)
        (secret,) = policy["secrets"]
        self.assertEqual(secret["name"], "llm")
        self.assertEqual(secret["env"], "LLAMA_API_KEY")
        self.assertNotIn("file", secret)
        self.assertEqual(
            secret["coverage"],
            {
                "llm.example.internal": "granted",
                "llm-two.example.internal": "NOT GRANTED",
            },
        )
        # A CIDR covering every resolved address also counts; open mode
        # reaches everything.
        root = self.config(
            '[secrets]\ngrants = ["llm"]\n\n[network]\ninternal_cidrs = ["100.64.12.0/24"]\n'
        )
        coverage = POLICY.render_policy(root, None, None, catalog, coverage=True)[
            "secrets"
        ][0]["coverage"]
        self.assertEqual(set(coverage.values()), {"granted by internal_cidrs"})
        coverage = POLICY.render_policy(root, "open", None, catalog, coverage=True)[
            "secrets"
        ][0]["coverage"]
        self.assertEqual(set(coverage.values()), {"open network"})

        # A domain that resolves publicly is reachable in public mode, and
        # in restricted mode through public_domains.
        POLICY.resolve = lambda domain: [ipaddress.ip_address("203.0.113.10")]
        public_catalog = self.secret_catalog()
        public_catalog["llm"]["domains"] = ["api.example.com"]
        root = self.config('[secrets]\ngrants = ["llm"]\n')
        self.assertEqual(
            POLICY.render_policy(root, None, None, public_catalog, coverage=True)[
                "secrets"
            ][0]["coverage"],
            {"api.example.com": "public internet"},
        )
        root = self.config(
            '[secrets]\ngrants = ["llm"]\n\n'
            '[network]\npublic_domains = ["api.example.com"]\n'
        )
        self.assertEqual(
            POLICY.render_policy(
                root, "restricted", None, public_catalog, coverage=True
            )["secrets"][0]["coverage"],
            {"api.example.com": "granted by public_domains"},
        )

        # Absent or empty means undeclared: the recorded shape is unchanged.
        for text in ("", "[secrets]\n", "[secrets]\ngrants = []\n"):
            with self.subTest(text=text):
                policy = POLICY.render_policy(self.config(text), None, None, catalog)
                self.assertNotIn("secrets", policy)

        for text, message in (
            ('[secrets]\ngrants = ["missing"]\n', "not a session secret"),
            ('[secrets]\ngrants = ["llm", "llm"]\n', "duplicates"),
            ("[secrets]\ngrants = [1]\n", "secret name string"),
            ('[secrets]\ngrants = ["/run/secret"]\n', "not a session secret"),
            ('[secrets]\ngrants = "llm"\n', "array of secret names"),
            ('[secrets]\nsource = "x"\n', "unknown secrets key"),
            (
                '[secrets]\ngrants = ["llm"]\n\n[environment]\nLLAMA_API_KEY = "x"\n',
                "environment must not set LLAMA_API_KEY",
            ),
        ):
            with (
                self.subTest(text=text),
                self.assertRaisesRegex(POLICY.PolicyError, message),
            ):
                POLICY.render_policy(self.config(text), None, None, catalog)

        # A catalog entry can never claim the GitHub credential, and two
        # grants can never set the same variable.
        for name, env, message in (
            ("llm", "GH_TOKEN", "may not set GH_TOKEN"),
            ("llm", "GIT_CONFIG_COUNT", "may not set GIT_CONFIG_COUNT"),
            ("other", "LLAMA_API_KEY", "both set LLAMA_API_KEY"),
        ):
            bad = self.secret_catalog()
            bad[name]["env"] = env
            with (
                self.subTest(env=env),
                self.assertRaisesRegex(POLICY.PolicyError, message),
            ):
                POLICY.render_policy(
                    self.config('[secrets]\ngrants = ["llm", "other"]\n'),
                    None,
                    None,
                    bad,
                )

    def test_session_secrets_reach_only_the_new_agent_process(self) -> None:
        sentinel = "sk-SENTINELsecret0123456789"
        bash = subprocess.run(
            ["sh", "-c", "command -v bash"], capture_output=True, text=True, check=True
        ).stdout.strip()
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name)
        bin_dir, logs, shm, agent_home, project = (
            base / "bin",
            base / "logs",
            base / "shm",
            base / "agent",
            base / "project",
        )
        for directory in (bin_dir, logs, shm, agent_home, project):
            directory.mkdir()
        (agent_home / ".config/coding-sandbox").mkdir(parents=True)
        # exec reads the guest's /etc/profile (Nix and the agent profile's
        # PATH), then the project environment, as a login shell does.
        (agent_home / ".config/coding-sandbox/environment.sh").write_text(
            'export PATH="/project-env/bin:$PATH"\n'
        )
        login_profile = base / "profile"
        login_profile.write_text(
            'export PATH="/agent-profile/bin:$PATH" PROFILE_MARK=loaded\n'
        )
        secret_file = base / "llm-secret"
        secret_file.write_text(sentinel)
        catalog = base / "secrets.json"
        catalog.write_text(json.dumps(self.secret_catalog(str(secret_file))))

        # The same limactl stand-in as the GitHub test: the guest command
        # runs locally with /dev/shm and /home/agent mapped into the test
        # directory, and every argv is logged.
        (bin_dir / "limactl").write_text(
            f"""#!{bash}
set -euo pipefail
printf '%s\\n' "$*" >>"$FAKE_LOGS/argv"
case "$1" in
  list) printf '%s\\n' "${{FAKE_INSTANCE-}}" ;;
  shell)
    shift 3
    while [[ "$1" != -- ]]; do shift; done
    shift
    args=()
    for arg in "$@"; do
      case "$arg" in
        /dev/shm) arg=$FAKE_SHM ;;
        /dev/shm/*) arg="$FAKE_SHM/${{arg#/dev/shm/}}" ;;
        /home/agent) arg=$FAKE_AGENT_HOME ;;
        /etc/profile) arg=${{FAKE_PROFILE:-/dev/null}} ;;
      esac
      args+=("$arg")
    done
    HOME=$FAKE_AGENT_HOME "${{args[@]}}" | sed "s#$FAKE_SHM#/dev/shm#g"
    exit "${{PIPESTATUS[0]}}"
    ;;
  *) exit 1 ;;
esac
"""
        )
        (bin_dir / "limactl").chmod(0o755)
        (project / ".sandbox.toml").write_text('[secrets]\ngrants = ["llm"]\n')
        environment = {
            **os.environ,
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "HOME": str(base),
            "XDG_STATE_HOME": str(base / "state"),
            "SANDBOX_GUEST_PROFILE": "/nix/store/fixed-sandbox-profile",
            "SANDBOX_POLICY_HELPER": str(POLICY_PATH),
            "SANDBOX_SECRET_CATALOG": str(catalog),
            "FAKE_LOGS": str(logs),
            "FAKE_SHM": str(shm),
            "FAKE_AGENT_HOME": str(agent_home),
            "FAKE_PROFILE": str(login_profile),
            **QEMU_BACKEND,
        }
        harness = (
            f"source <(sed '$d' \"{SANDBOX_PATH}\")\n"
            "host_platform_check() { :; }\n"
            'parse_target "$2"; export FAKE_INSTANCE="$instance"; record_policy\n'
            'main "$@"\n'
        )
        guest_command = [
            "bash",
            "-c",
            (
                'printf "key=%s\\n" "${LLAMA_API_KEY-unset}"; '
                'printf "gh=%s\\n" "${GH_TOKEN-unset}"; '
                'printf "helper=%s\\n" "${GIT_CONFIG_COUNT-unset}"; '
                'printf "profile=%s\\n" "${PROFILE_MARK-unset}"; '
                'printf "path=%s\\n" "$PATH"; exit 7'
            ),
        ]

        def launch(*arguments: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                [bash, "-c", harness, "sandbox-test", *arguments],
                check=False,
                capture_output=True,
                env=environment,
                text=True,
            )

        result = launch("exec", str(project), "--", *guest_command)
        self.assertEqual(result.returncode, 7, result.stderr + result.stdout)
        self.assertIn(f"key={sentinel}\n", result.stdout)
        # No GitHub grant: no token and no credential helper.
        self.assertIn("gh=unset\n", result.stdout)
        self.assertIn("helper=unset\n", result.stdout)
        self.assertIn("profile=loaded\n", result.stdout)
        self.assertIn("path=/project-env/bin:/agent-profile/bin:", result.stdout)
        self.assertIn("session secrets: llm (LLAMA_API_KEY)", result.stderr)
        self.assertEqual(list(shm.iterdir()), [], "staged secret was not removed")

        # Never in an argument, the policy record, or output.
        self.assertNotIn(sentinel, (logs / "argv").read_text())
        self.assertNotIn(sentinel, result.stderr)
        for record in (base / "state/coding-sandbox").iterdir():
            self.assertNotIn(sentinel, record.read_text())
            self.assertNotIn(str(secret_file), record.read_text())
        plan = subprocess.run(
            ["bash", str(SANDBOX_PATH), "plan", str(project)],
            capture_output=True,
            env=environment,
            text=True,
            check=True,
        ).stdout
        self.assertNotIn(sentinel, plan)
        self.assertIn("llm: LLAMA_API_KEY - LLM gateway API key", plan)
        self.assertIn("llm.example.internal (NOT GRANTED", plan)
        self.assertNotIn("NOT READY", plan)

        # A secret this host does not provision fails closed before any
        # guest session or staging.
        (logs / "argv").write_text("")
        catalog.write_text(json.dumps(self.secret_catalog(None)))
        missing = launch("exec", str(project), "--", "true")
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn(
            "session secret llm: this host does not provision it", missing.stderr
        )
        argv = (logs / "argv").read_text()
        self.assertNotIn("sandbox-session-stage", argv)
        self.assertNotIn("sandbox-agent-exec", argv)
        plan = subprocess.run(
            ["bash", str(SANDBOX_PATH), "plan", str(project)],
            capture_output=True,
            env=environment,
            text=True,
            check=True,
        ).stdout
        self.assertIn("host: NOT READY: this host does not provision it", plan)

    # --- [ssh] observation grants (#782) ----------------------------------

    SSH_HOST_KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIJqNe/BopHpxw5OpeODXy0j8kvZ62yWTyY2wWrP4ZdF"

    def ssh_catalog(self, **overrides: object) -> dict:
        """The shape coding-sandbox.nix renders into SANDBOX_SSH_CATALOG."""
        entry = {
            "name": "amos1-observe",
            "host": "amos1",
            "address": "192.168.10.11",
            "port": 22,
            "host_key": self.SSH_HOST_KEY,
            "account": "sandbox-observe",
            "principal": "amos1-observe",
            "capability": "observe",
            "units": ["nixos-upgrade.service", "llama-cpp.service"],
        }
        entry.update(overrides)
        return {"amos1-observe": entry}

    def test_ssh_grants_resolve_only_from_the_host_catalog(self) -> None:
        catalog = self.ssh_catalog()
        root = self.config('[ssh]\ngrants = ["amos1-observe"]\n')
        policy = POLICY.render_policy(root, None, None, None, False, catalog)
        (grant,) = policy["ssh"]
        self.assertEqual(grant["address"], "192.168.10.11")
        self.assertEqual(grant["account"], "sandbox-observe")
        self.assertEqual(grant["principal"], "amos1-observe")
        self.assertEqual(
            grant["host_key_fingerprint"],
            subprocess.run(
                ["ssh-keygen", "-lf", "-"],
                input=self.SSH_HOST_KEY + "\n",
                capture_output=True,
                text=True,
                check=True,
            ).stdout.split()[1],
        )
        # One exact address and port; no CIDR or general address grant.
        self.assertEqual(policy["ssh_endpoints_v4"], ["192.168.10.11 . 22"])
        self.assertEqual(policy["ssh_endpoints_v6"], [])
        self.assertEqual(policy["grants_v4"], [])
        self.assertEqual(policy["internal_cidrs"], [])

        for text in ("", "[ssh]\n", "[ssh]\ngrants = []\n"):
            with self.subTest(text=text):
                policy = POLICY.render_policy(
                    self.config(text), None, None, None, False, catalog
                )
                self.assertNotIn("ssh", policy)
                self.assertNotIn("ssh_endpoints_v4", policy)

        for text, message in (
            ('[ssh]\ngrants = ["hpp-1-observe"]\n', "not an SSH target"),
            ('[ssh]\ngrants = ["amos1-observe", "amos1-observe"]\n', "duplicates"),
            ("[ssh]\ngrants = [1]\n", "target name string"),
            ('[ssh]\ngrants = "amos1-observe"\n', "array of target names"),
            ('[ssh]\nhost = "192.168.10.11"\n', "unknown ssh key"),
            ('[ssh]\ngrants = ["amos1-observe"]\nuser = "root"\n', "unknown ssh key"),
            (
                '[ssh]\ngrants = ["amos1-observe"]\n\n[environment]\nSANDBOX_SSH_DIR = "/tmp/x"\n',
                "environment must not set SANDBOX_SSH_DIR",
            ),
        ):
            with (
                self.subTest(text=text),
                self.assertRaisesRegex(POLICY.PolicyError, message),
            ):
                POLICY.render_policy(
                    self.config(text), None, None, None, False, catalog
                )
        # Without the catalog (the work Mac) no name resolves.
        with self.assertRaisesRegex(POLICY.PolicyError, "available: none"):
            POLICY.render_policy(root, None)

        # A session secret may never claim the SSH directory variable either.
        bad_secrets = self.secret_catalog()
        bad_secrets["llm"]["env"] = "SANDBOX_SSH_DIR"
        with self.assertRaisesRegex(POLICY.PolicyError, "may not set SANDBOX_SSH_DIR"):
            POLICY.render_policy(
                self.config('[secrets]\ngrants = ["llm"]\n'), None, None, bad_secrets
            )

        for overrides, message in (
            ({"address": "203.0.113.5"}, "not in a protected range"),
            ({"address": "amos1.example"}, "literal IP"),
            ({"port": "22"}, "invalid port"),
            ({"port": 0}, "invalid port"),
            ({"host_key": self.SSH_HOST_KEY + " root@amos1"}, "Ed25519 host key"),
            ({"host_key": "ssh-rsa AAAAB3"}, "Ed25519 host key"),
            ({"account": "root; id"}, "invalid account"),
            ({"principal": "Amos1"}, "invalid principal"),
            ({"capability": "admin"}, "unsupported capability"),
            ({"units": ["llama-cpp*"]}, "invalid unit list"),
            ({"name": "other"}, "invalid name"),
        ):
            with (
                self.subTest(overrides=overrides),
                self.assertRaisesRegex(POLICY.PolicyError, message),
            ):
                POLICY.render_policy(
                    root, None, None, None, False, self.ssh_catalog(**overrides)
                )

    def ssh_environment(self, base: Path, catalog: dict, **extra: str) -> dict:
        catalog_file = base / "ssh-targets.json"
        catalog_file.write_text(json.dumps(catalog))
        return {
            **os.environ,
            "HOME": str(base),
            "XDG_STATE_HOME": str(base / "state"),
            "XDG_RUNTIME_DIR": str(base / "runtime"),
            "SANDBOX_GUEST_PROFILE": "/nix/store/fixed-sandbox-profile",
            "SANDBOX_POLICY_HELPER": str(POLICY_PATH),
            "SANDBOX_SSH_CATALOG": str(catalog_file),
            **QEMU_BACKEND,
            **extra,
        }

    def test_ssh_grant_template_renders_exact_endpoint_and_pinned_client(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name)
        project = base / "project"
        project.mkdir()
        environment = self.ssh_environment(base, self.ssh_catalog())

        def render(command: str, *extra: str) -> str:
            return subprocess.run(
                ["bash", str(SANDBOX_PATH), command, *extra, str(project)],
                check=True,
                capture_output=True,
                env=environment,
                text=True,
            ).stdout

        (project / ".sandbox.toml").write_text("")
        plain = render("template")
        self.assertNotIn("192.168.10.11", plain)
        self.assertNotIn("50-coding-sandbox.conf", plain)
        self.assertIn("SSH observation: none", render("plan"))

        (project / ".sandbox.toml").write_text('[ssh]\ngrants = ["amos1-observe"]\n')
        template = render("template")
        self.assertIn(
            "type ipv4_addr . inet_service\n        elements = { 192.168.10.11 . 22 }",
            template,
        )
        self.assertIn("ip daddr . tcp dport @ssh_v4 accept", template)
        # The exact-endpoint accept precedes the protected drop.
        self.assertLess(
            template.index("ip daddr . tcp dport @ssh_v4 accept"),
            template.index("ip daddr @protected_v4 drop"),
        )
        self.assertIn(
            "    Host amos1-observe\n      HostName 192.168.10.11\n", template
        )
        self.assertIn("      IdentityFile ${SANDBOX_SSH_DIR}/amos1-observe\n", template)
        self.assertIn("      StrictHostKeyChecking yes\n", template)
        self.assertIn("      GlobalKnownHostsFile /dev/null\n", template)
        self.assertIn(f"    amos1-observe {self.SSH_HOST_KEY}\n", template)
        open_template = render("template", "--network", "open")
        self.assertIn("Host amos1-observe", open_template)

        plan = render("plan")
        self.assertIn("amos1-observe:", plan)
        self.assertIn("endpoint: 192.168.10.11 port 22 (host amos1)", plan)
        self.assertIn("host key: SHA256:", plan)
        self.assertIn(
            "account: sandbox-observe, certificate principal: amos1-observe", plan
        )
        self.assertIn("published units: nixos-upgrade.service, llama-cpp.service", plan)
        self.assertIn("SSH: 192.168.10.11 TCP port 22 only (amos1-observe)", plan)
        self.assertIn("certificate: one hour", plan)
        self.assertIn(
            "host: NOT READY: this host does not provision the sandbox SSH user CA",
            plan,
        )

    def test_ssh_session_certificate_is_scoped_short_and_removed(self) -> None:
        bash = subprocess.run(
            ["sh", "-c", "command -v bash"], capture_output=True, text=True, check=True
        ).stdout.strip()
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name)
        bin_dir, logs, shm, agent_home, project, runtime = (
            base / "bin",
            base / "logs",
            base / "shm",
            base / "agent",
            base / "project",
            base / "runtime",
        )
        for directory in (bin_dir, logs, shm, agent_home, project, runtime):
            directory.mkdir()
        (agent_home / ".config/coding-sandbox").mkdir(parents=True)
        (agent_home / ".config/coding-sandbox/environment.sh").write_text("")
        ca = base / "ca"
        subprocess.run(
            ["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", "", "-f", str(ca)],
            check=True,
        )
        # The same limactl stand-in as the secrets test.
        (bin_dir / "limactl").write_text(
            f"""#!{bash}
set -euo pipefail
printf '%s\\n' "$*" >>"$FAKE_LOGS/argv"
case "$1" in
  list) printf '%s\\n' "${{FAKE_INSTANCE-}}" ;;
  shell)
    shift 3
    while [[ "$1" != -- ]]; do shift; done
    shift
    args=()
    for arg in "$@"; do
      case "$arg" in
        /dev/shm) arg=$FAKE_SHM ;;
        /dev/shm/*) arg="$FAKE_SHM/${{arg#/dev/shm/}}" ;;
        /home/agent) arg=$FAKE_AGENT_HOME ;;
        /etc/profile) arg=/dev/null ;;
      esac
      args+=("$arg")
    done
    HOME=$FAKE_AGENT_HOME "${{args[@]}}" | sed "s#$FAKE_SHM#/dev/shm#g"
    exit "${{PIPESTATUS[0]}}"
    ;;
  *) exit 1 ;;
esac
"""
        )
        (bin_dir / "limactl").chmod(0o755)
        (project / ".sandbox.toml").write_text('[ssh]\ngrants = ["amos1-observe"]\n')
        environment = self.ssh_environment(
            base,
            self.ssh_catalog(),
            PATH=f"{bin_dir}:{os.environ['PATH']}",
            SANDBOX_SSH_CA_KEY_FILE=str(ca),
            FAKE_LOGS=str(logs),
            FAKE_SHM=str(shm),
            FAKE_AGENT_HOME=str(agent_home),
        )
        harness = (
            f"source <(sed '$d' \"{SANDBOX_PATH}\")\n"
            "host_platform_check() { :; }\n"
            'parse_target "$2"; export FAKE_INSTANCE="$instance"; record_policy\n'
            'main "$@"\n'
        )
        # The "guest" checks what it was handed, as ssh would read it.
        guest_command = [
            "bash",
            "-c",
            (
                'dir="${SANDBOX_SSH_DIR/#\\/dev\\/shm/$FAKE_SHM}"; '
                'printf "dir=%s\\n" "$SANDBOX_SSH_DIR"; '
                'stat -c "mode=%a" "$dir/amos1-observe"; '
                'ssh-keygen -y -f "$dir/amos1-observe" >/dev/null && echo key-ok; '
                'ssh-keygen -L -f "$dir/amos1-observe-cert.pub"; exit 5'
            ),
        ]
        result = subprocess.run(
            [
                bash,
                "-c",
                harness,
                "sandbox-test",
                "exec",
                str(project),
                "--",
                *guest_command,
            ],
            check=False,
            capture_output=True,
            env=environment,
            text=True,
        )
        self.assertEqual(result.returncode, 5, result.stderr + result.stdout)
        self.assertRegex(
            result.stdout, r"dir=/dev/shm/coding-sandbox-session\.[A-Za-z0-9]{8}\.ssh\n"
        )
        self.assertIn("mode=600\n", result.stdout)
        self.assertIn("key-ok\n", result.stdout)
        certificate = result.stdout
        self.assertIn(
            "Type: ssh-ed25519-cert-v01@openssh.com user certificate", certificate
        )
        self.assertRegex(
            certificate,
            r"Key ID: \"coding-sandbox:coding-sandbox-project-[0-9a-f]{12}:amos1-observe\"",
        )
        self.assertRegex(certificate, r"Principals: \n\s+amos1-observe\n\s+Critical")
        self.assertRegex(certificate, r"Extensions: \(none\)")
        valid = re.search(r"Valid: from (\S+) to (\S+)", certificate)
        assert valid
        from datetime import datetime

        start, end = (datetime.fromisoformat(value) for value in valid.groups())
        self.assertEqual((end - start).total_seconds(), 3600)
        serial = re.search(r"Serial: (\d+)", certificate)
        assert serial
        self.assertIn(f"serial {serial[1]}", result.stderr)
        self.assertIn("SSH certificate for amos1-observe", result.stderr)

        # The session directory, the host-side issue directory, and every
        # key are gone afterwards; no key material reached an argument or
        # the recorded policy.
        self.assertEqual(
            list(shm.iterdir()), [], "staged SSH credential was not removed"
        )
        self.assertEqual(
            list(runtime.iterdir()), [], "host-side SSH key was not removed"
        )
        argv = (logs / "argv").read_text()
        self.assertNotIn("PRIVATE KEY", argv)
        self.assertNotIn("cert-v01", argv)
        for record in (base / "state/coding-sandbox").iterdir():
            text = record.read_text()
            self.assertNotIn("PRIVATE KEY", text)
            self.assertNotIn(str(ca), text)

        # Without a provisioned signer the session refuses before staging.
        environment["SANDBOX_SSH_CA_KEY_FILE"] = ""
        refused = subprocess.run(
            [bash, "-c", harness, "sandbox-test", "exec", str(project), "--", "true"],
            check=False,
            capture_output=True,
            env=environment,
            text=True,
        )
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("does not provision the sandbox SSH user CA", refused.stderr)
        self.assertEqual(list(shm.iterdir()), [])

    def test_ssh_target_contract_changes_require_recreation(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name)
        project = base / "project"
        project.mkdir()
        (project / ".sandbox.toml").write_text('[ssh]\ngrants = ["amos1-observe"]\n')
        environment = self.ssh_environment(base, self.ssh_catalog())
        catalog_file = Path(environment["SANDBOX_SSH_CATALOG"])

        def run(step: str) -> subprocess.CompletedProcess[str]:
            harness = (
                f"source <(sed '$d' \"{SANDBOX_PATH}\")\n"
                f'parse_target "{project}"\n{step}\n'
            )
            return subprocess.run(
                ["bash", "-c", harness],
                check=False,
                capture_output=True,
                env=environment,
                text=True,
            )

        self.assertEqual(run("record_policy").returncode, 0)
        # The target publishing or withholding a unit is enforced there.
        catalog_file.write_text(
            json.dumps(self.ssh_catalog(units=["llama-cpp.service"]))
        )
        self.assertEqual(run("policy_matches_instance").returncode, 0)
        for overrides, line in (
            (
                {
                    "host_key": "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPN8rQy4QyY5J8FdOLsv31mJ2dVsmPfmHowAgGf/IJjN"
                },
                "  ~ ssh[amos1-observe].host_key: ",
            ),
            (
                {"address": "192.168.10.12"},
                "  ~ ssh[amos1-observe].address: 192.168.10.11 -> 192.168.10.12",
            ),
            ({"port": 2222}, "  ~ ssh[amos1-observe].port: 22 -> 2222"),
        ):
            with self.subTest(overrides=overrides):
                catalog_file.write_text(json.dumps(self.ssh_catalog(**overrides)))
                refused = run("policy_matches_instance")
                self.assertNotEqual(refused.returncode, 0)
                self.assertIn(line, refused.stderr)
        catalog_file.write_text(json.dumps(self.ssh_catalog()))
        (project / ".sandbox.toml").write_text("")
        removed = run("policy_matches_instance")
        self.assertNotEqual(removed.returncode, 0)
        self.assertIn("  - ssh[amos1-observe].name: amos1-observe", removed.stderr)

    def test_policy_changes_are_listed_on_refusal_and_next_start(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name)
        project = base / "project"
        project.mkdir()
        catalog = base / "secrets.json"
        catalog.write_text(json.dumps(self.secret_catalog()))
        spec = project / ".sandbox.toml"
        spec.write_text('[environment]\nBROWSER = "none"\n')
        environment = {
            **os.environ,
            "HOME": str(base),
            "XDG_STATE_HOME": str(base / "state"),
            "SANDBOX_GUEST_PROFILE": "/nix/store/fixed-sandbox-profile",
            "SANDBOX_POLICY_HELPER": str(POLICY_PATH),
            "SANDBOX_SECRET_CATALOG": str(catalog),
            **QEMU_BACKEND,
        }

        def run(step: str) -> subprocess.CompletedProcess[str]:
            harness = (
                f"source <(sed '$d' \"{SANDBOX_PATH}\")\n"
                f'parse_target "{project}"\n{step}\n'
            )
            return subprocess.run(
                ["bash", "-c", harness],
                check=False,
                capture_output=True,
                env=environment,
                text=True,
            )

        self.assertEqual(run("record_policy").returncode, 0)
        # An edit the guest could make through its writable worktree.
        spec.write_text(
            '[environment]\nBROWSER = "w3m"\n\n[secrets]\ngrants = ["llm"]\n\n'
            '[network]\ninternal_cidrs = ["10.1.2.3/32"]\n'
        )
        refused = run("policy_matches_instance")
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("effective policy changed", refused.stderr)
        self.assertIn("  + secrets[llm].name: llm\n", refused.stderr)
        self.assertIn("  + secrets[llm].env: LLAMA_API_KEY\n", refused.stderr)
        # Catalog-owned text is not the project's policy.
        self.assertNotIn("description", refused.stderr)
        self.assertNotIn("domains", refused.stderr)
        self.assertIn("  + internal_cidrs: 10.1.2.3/32\n", refused.stderr)
        self.assertIn("  ~ environment.BROWSER: none -> w3m\n", refused.stderr)
        # Render-time observations are not policy changes.
        self.assertNotIn("coverage", refused.stderr)

        # After destroy, the next start's confirmation shows the same lines
        # against the destroyed VM's policy; a fresh record clears it.
        shown = run(
            'mv "$policy_record" "$previous_policy_record"; show_previous_policy_changes'
        )
        self.assertEqual(shown.returncode, 0, shown.stderr)
        self.assertIn("Policy changes since the previous VM", shown.stdout)
        self.assertIn("  + secrets[llm].name: llm\n", shown.stdout)
        cleared = run(
            'record_policy; test ! -e "$previous_policy_record"; show_previous_policy_changes'
        )
        self.assertEqual(cleared.returncode, 0, cleared.stderr)
        self.assertEqual(cleared.stdout, "")

        # Rewording or extending the host catalog is not a project change.
        changed = self.secret_catalog()
        changed["llm"]["description"] = "reworded"
        changed["llm"]["domains"].append("llm-three.example.internal")
        catalog.write_text(json.dumps(changed))
        self.assertEqual(run("policy_matches_instance").returncode, 0)

        # A pure reorder is still refused, and says what moved.
        spec.write_text(
            '[environment]\nBROWSER = "w3m"\n\n[secrets]\ngrants = ["llm"]\n\n'
            '[network]\ninternal_cidrs = ["10.1.2.3/32", "10.9.9.9/32"]\n'
        )
        self.assertEqual(run("record_policy").returncode, 0)
        spec.write_text(
            '[environment]\nBROWSER = "w3m"\n\n[secrets]\ngrants = ["llm"]\n\n'
            '[network]\ninternal_cidrs = ["10.9.9.9/32", "10.1.2.3/32"]\n'
        )
        reordered = run("policy_matches_instance")
        self.assertNotEqual(reordered.returncode, 0)
        self.assertIn("  ~ internal_cidrs: ", reordered.stderr)

    def test_launcher_requires_the_wrapper_backend(self) -> None:
        root = self.config("")
        environment = {
            key: value
            for key, value in os.environ.items()
            if not key.startswith("SANDBOX_VM_")
        }
        environment.update(
            HOME=str(root),
            SANDBOX_GUEST_PROFILE="/nix/store/fixed-sandbox-profile",
            SANDBOX_POLICY_HELPER=str(POLICY_PATH),
        )
        result = subprocess.run(
            ["bash", str(SANDBOX_PATH), "plan", str(root)],
            check=False,
            capture_output=True,
            env=environment,
            text=True,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SANDBOX_VM_TYPE", result.stderr)

    # --- [omnigent] host ---------------------------------------------------

    OMNIGENT_SERVER = "https://omnigent.example.com"
    OMNIGENT_ACCOUNT = "sandbox@example.com"

    def omnigent_config(self, extra: str = "", bundles: str = '["agent-pi"]') -> str:
        return (
            f"[profile]\nbundles = {bundles}\n\n"
            f'[omnigent]\nserver_url = "{self.OMNIGENT_SERVER}"\n'
            f'account = "{self.OMNIGENT_ACCOUNT}"\n{extra}'
        )

    def resolve_to(self, mapping: dict[str, str] | list[str]):
        original = POLICY.resolve
        self.addCleanup(setattr, POLICY, "resolve", original)

        def fake(domain: str):
            value = (
                mapping.get(domain, "203.0.113.10")
                if isinstance(mapping, dict)
                else mapping
            )
            values = value if isinstance(value, list) else [value]
            return [ipaddress.ip_address(item) for item in values]

        POLICY.resolve = fake

    def omnigent_policy(
        self,
        extra: str = "",
        *,
        mode: str | None = None,
        bundles: str = '["agent-pi"]',
        catalog: dict | None = None,
        coverage: bool = True,
        resolve: dict[str, str] | str = "203.0.113.10",
    ) -> tuple[Path, dict]:
        self.resolve_to(resolve)
        root = self.config(self.omnigent_config(extra, bundles))
        policy = POLICY.render_policy(
            root,
            mode,
            catalog or bundle_catalog(),
            coverage=coverage,
        )
        return root, policy

    def run_launcher_policy(
        self,
        root: Path,
        policy: dict,
        step: str,
        *,
        stdin: str | None = None,
        backend: dict | None = None,
        extra_env: dict[str, str] | None = None,
    ) -> subprocess.CompletedProcess[str]:
        policy_file = root / "rendered-policy.json"
        policy_file.write_text(json.dumps(policy))
        harness = (
            f"source <(sed '$d' \"{SANDBOX_PATH}\")\n"
            'load_policy() { policy_json=$(cat "$TEST_POLICY"); network_mode=$(jq -r \'.mode\' <<<"$policy_json"); }\n'
            f'parse_target "{root}"\n{step}\n'
        )
        environment = {
            **os.environ,
            "HOME": str(root),
            "XDG_STATE_HOME": str(root / "state"),
            "SANDBOX_GUEST_PROFILE": "/nix/store/fixed-sandbox-profile",
            "TEST_POLICY": str(policy_file),
            **(backend or QEMU_BACKEND),
            **(extra_env or {}),
        }
        return subprocess.run(
            ["bash", "-c", harness],
            input=stdin,
            capture_output=True,
            check=False,
            env=environment,
            text=True,
        )

    def test_omnigent_schema_digest_and_environment_reservation(self) -> None:
        catalog = bundle_catalog()
        self.resolve_to("203.0.113.10")
        root = self.config(
            '[profile]\nbundles = ["agent-claude-code", "agent-pi"]\n\n'
            '[omnigent]\nserver_url = "https://Omnigent.Example.COM/prefix/"\n'
            'account = "sandbox@example.com"\n'
        )
        policy = POLICY.render_policy(root, None, catalog)
        self.assertEqual(
            policy["omnigent"],
            {
                "server_url": "https://omnigent.example.com/prefix",
                "account": "sandbox@example.com",
                "harnesses": ["claude-code", "pi"],
                "fetch_domains": ["registry.npmjs.org", "files.pythonhosted.org"],
                "packages": catalog["omnigent"]["packages"],
            },
        )
        self.assertNotIn("coverage", policy["omnigent"])
        covered = POLICY.render_policy(root, None, catalog, coverage=True)
        self.assertEqual(covered["omnigent"]["coverage"], "public internet")
        digest = policy["profile"]["digest"]
        self.assertIn("omnigent", json.dumps(policy, sort_keys=True))
        changed_digest_config = self.config(
            '[profile]\nbundles = ["agent-claude-code", "agent-pi"]\n\n'
            '[omnigent]\nserver_url = "https://other.example.com"\n'
            'account = "sandbox@example.com"\n'
        )
        self.assertNotEqual(
            POLICY.render_policy(changed_digest_config, None, catalog)["profile"][
                "digest"
            ],
            digest,
        )
        self.assertEqual(
            POLICY.render_policy(root, None, catalog)["profile"]["digest"], digest
        )
        # Absent [omnigent] keeps the recorded policy shape unchanged.
        self.assertNotIn(
            "omnigent", POLICY.render_policy(self.config(""), None, catalog)
        )
        # OMNIGENT_* literals are ordinary environment only without [omnigent].
        self.assertEqual(
            POLICY.render_policy(
                self.config('[environment]\nOMNIGENT_DATA_DIR = "/tmp/x"\n'),
                None,
                catalog,
            )["environment"],
            {"OMNIGENT_DATA_DIR": "/tmp/x"},
        )
        for text, message in (
            (
                self.omnigent_config().replace(
                    '[profile]\nbundles = ["agent-pi"]\n\n', ""
                ),
                "requires at least one agent-\\* bundle",
            ),
            (
                self.omnigent_config(bundles='["uv"]'),
                "requires at least one agent-\\* bundle",
            ),
            (
                '[profile]\nbundles = ["agent-pi"]\n\n[omnigent]\naccount = "x"\n',
                "server_url is required",
            ),
            (
                '[profile]\nbundles = ["agent-pi"]\n\n[omnigent]\nserver_url = "https://x.example.com"\n',
                "account is required",
            ),
            (
                self.omnigent_config().replace(
                    "https://omnigent.example.com", "http://omnigent.example.com"
                ),
                "must use https",
            ),
            (
                self.omnigent_config().replace(
                    "https://omnigent.example.com",
                    "https://user:pass@omnigent.example.com",
                ),
                "must not include userinfo",
            ),
            (
                self.omnigent_config().replace(
                    "https://omnigent.example.com",
                    "https://omnigent.example.com/path?x=1",
                ),
                "query or fragment",
            ),
            (
                self.omnigent_config().replace(
                    "https://omnigent.example.com", "https://omnigent.example.com#frag"
                ),
                "query or fragment",
            ),
            (
                self.omnigent_config().replace(
                    "https://omnigent.example.com", "https://omnigent.example.com extra"
                ),
                "whitespace",
            ),
            (
                self.omnigent_config().replace(
                    'account = "sandbox@example.com"', 'account = "two words"'
                ),
                "whitespace",
            ),
            (
                self.omnigent_config().replace(
                    'account = "sandbox@example.com"', 'account = ""'
                ),
                "non-empty string",
            ),
            (
                self.omnigent_config(extra='harnesses = ["pi"]\n'),
                "unknown omnigent key",
            ),
            (
                self.omnigent_config(
                    extra='[environment]\nOMNIGENT_DATA_DIR = "/tmp/x"\n'
                ),
                "must not set OMNIGENT_DATA_DIR",
            ),
        ):
            with (
                self.subTest(text=text),
                self.assertRaisesRegex(POLICY.PolicyError, message),
            ):
                POLICY.render_policy(self.config(text), None, catalog)
        no_catalog = bundle_catalog()
        no_catalog.pop("omnigent")
        with self.assertRaisesRegex(
            POLICY.PolicyError, "does not offer an Omnigent host"
        ):
            POLICY.render_policy(root, None, no_catalog)

    def test_omnigent_reach_in_all_modes_and_restricted_fetch_hosts(self) -> None:
        catalog = bundle_catalog()
        # Public mode: public server, internal grant, CIDR grant, missing grant, open.
        self.resolve_to(
            {
                "omnigent.example.com": "203.0.113.10",
                "omnigent.internal.example": "100.64.0.5",
            }
        )
        root = self.config(self.omnigent_config())
        self.assertEqual(
            POLICY.render_policy(root, None, catalog, coverage=True)["omnigent"][
                "coverage"
            ],
            "public internet",
        )
        internal_text = self.omnigent_config().replace(
            "https://omnigent.example.com", "https://omnigent.internal.example"
        )
        internal_root = self.config(
            internal_text
            + '\n[network]\ninternal_domains = ["omnigent.internal.example"]\n'
        )
        self.assertEqual(
            POLICY.render_policy(internal_root, None, catalog, coverage=True)[
                "omnigent"
            ]["coverage"],
            "granted",
        )
        missing = self.config(internal_text)
        self.assertEqual(
            POLICY.render_policy(missing, None, catalog, coverage=True)["omnigent"][
                "coverage"
            ],
            "NOT GRANTED",
        )
        cidr = self.config(
            internal_text + '\n[network]\ninternal_cidrs = ["100.64.0.0/24"]\n'
        )
        self.assertEqual(
            POLICY.render_policy(cidr, None, catalog, coverage=True)["omnigent"][
                "coverage"
            ],
            "granted by internal_cidrs",
        )
        self.assertEqual(
            POLICY.render_policy(missing, "open", catalog, coverage=True)["omnigent"][
                "coverage"
            ],
            "open network",
        )
        # [omnigent] never adds network reach of its own.
        public_policy = POLICY.render_policy(root, None, catalog, coverage=True)
        self.assertEqual(public_policy["grants_v4"], [])
        self.assertEqual(public_policy["internal_cidrs"], [])

        # Restricted mode requires both the server host and the host package's
        # fetch hosts to be declared.
        restricted_text = self.omnigent_config() + '\n[network]\nmode = "restricted"\n'
        restricted_root = self.config(restricted_text)
        with self.assertRaisesRegex(
            POLICY.PolicyError,
            "omnigent server host omnigent.example.com must be in",
        ):
            POLICY.render_policy(restricted_root, None, catalog, coverage=True)
        restricted_root = self.config(
            restricted_text + 'public_domains = ["omnigent.example.com"]\n'
        )
        with self.assertRaisesRegex(POLICY.PolicyError, "files.pythonhosted.org"):
            POLICY.render_policy(restricted_root, None, catalog, coverage=True)
        restricted_root = self.config(
            restricted_text
            + 'public_domains = ["omnigent.example.com", "registry.npmjs.org"]\n'
        )
        with self.assertRaisesRegex(POLICY.PolicyError, "files.pythonhosted.org"):
            POLICY.render_policy(restricted_root, None, catalog, coverage=True)
        restricted_root = self.config(
            restricted_text
            + 'public_domains = ["omnigent.example.com", "registry.npmjs.org", "files.pythonhosted.org"]\n'
        )
        restricted = POLICY.render_policy(restricted_root, None, catalog, coverage=True)
        self.assertEqual(
            restricted["omnigent"]["coverage"], "granted by public_domains"
        )
        internal_restricted = self.config(
            internal_text
            + '\n[network]\nmode = "restricted"\n'
            + 'internal_domains = ["omnigent.internal.example"]\n'
            + 'public_domains = ["registry.npmjs.org", "files.pythonhosted.org"]\n'
        )
        internal_policy = POLICY.render_policy(
            internal_restricted, None, catalog, coverage=True
        )
        self.assertEqual(internal_policy["omnigent"]["coverage"], "granted")

    def test_omnigent_plan_confirmation_and_start_refusal(self) -> None:
        root, policy = self.omnigent_policy()
        plan = self.run_launcher_policy(root, policy, "show_plan")
        self.assertEqual(plan.returncode, 0, plan.stderr)
        for expected in (
            "  Omnigent host:\n",
            "    server: https://omnigent.example.com (public internet)\n",
            "    account: sandbox@example.com (sandbox-only identity; never the operator's main account)\n",
            "    harnesses: pi (from the selected agent bundles)\n",
            "    runs as: agent, user service started after profile activation and startup scripts\n",
            "    login: interactive, inside the guest: sandbox exec -- omnigent login --server https://omnigent.example.com\n",
            "    sessions: Omnigent-launched agents get none of [github], [secrets], or [ssh]; log in each harness inside the VM\n",
            "    destroy: revokes this guest's login grant before deleting the disk\n",
            "the Omnigent host login, held in\nthe guest home for the VM's lifetime",
        ):
            self.assertIn(expected, plan.stdout)
        no_omnigent_root = self.config("")
        no_omnigent = POLICY.render_policy(no_omnigent_root, None, bundle_catalog())
        absent = self.run_launcher_policy(no_omnigent_root, no_omnigent, "show_plan")
        self.assertEqual(absent.returncode, 0, absent.stderr)
        self.assertIn("  Omnigent host: none\n", absent.stdout)

        # Confirmation phrases follow the WITH/AND pattern, with Omnigent last.
        for changes, mode, expected in (
            ({}, "public", "START PUBLIC WITH OMNIGENT"),
            (
                {"github": {"repository": "o/r", "permissions": {"contents": "read"}}},
                "public",
                "START PUBLIC WITH GITHUB AND OMNIGENT",
            ),
            (
                {
                    "github": {
                        "repository": "o/r",
                        "permissions": {"contents": "read"},
                    },
                    "secrets": [
                        {
                            "name": "llm",
                            "env": "LLAMA_API_KEY",
                            "description": "x",
                            "domains": [],
                            "coverage": {},
                        }
                    ],
                },
                "restricted",
                "START RESTRICTED WITH GITHUB AND SECRETS AND OMNIGENT",
            ),
            ({}, "open", "OPEN NETWORK WITH OMNIGENT"),
        ):
            with self.subTest(mode=mode, expected=expected):
                configured = json.loads(json.dumps(policy))
                configured["mode"] = mode
                for key, value in changes.items():
                    configured[key] = value
                result = self.run_launcher_policy(
                    root,
                    configured,
                    "assume_yes=false; confirm_start",
                    stdin=expected + "\n",
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(f"Type {expected} to create this VM:", result.stdout)
                self.assertIn(
                    "Omnigent host: after you log in, this VM runs agent sessions for",
                    result.stdout,
                )
                self.assertIn(f"as {self.OMNIGENT_ACCOUNT}.", result.stdout)
                self.assertIn(
                    "Log in only as a sandbox-only account. Never use your main account.",
                    result.stdout,
                )
                self.assertIn(
                    f"Approve the login from a private window signed in as {self.OMNIGENT_ACCOUNT}.",
                    result.stdout,
                )

        # A public server that is not reachable is shown as NOT GRANTED, and
        # start refuses rather than asking for confirmation.
        unreachable = json.loads(json.dumps(policy))
        unreachable["omnigent"]["coverage"] = "NOT GRANTED"
        refused = self.run_launcher_policy(
            root,
            unreachable,
            "check_host() { :; }; limactl() { return 0; }; start",
        )
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn(
            "server: https://omnigent.example.com (NOT GRANTED)", refused.stdout
        )
        self.assertIn("is not reachable under network mode public", refused.stderr)
        self.assertNotIn("Type START", refused.stdout)

    def test_omnigent_identity_record_reuse_and_reset(self) -> None:
        root = self.config(self.omnigent_config())
        self.resolve_to("203.0.113.10")
        policy = POLICY.render_policy(root, None, bundle_catalog(), coverage=True)
        step = "ensure_omnigent_identity; printf '%s' \"$omnigent_host_id\""
        first = self.run_launcher_policy(root, policy, step)
        self.assertEqual(first.returncode, 0, first.stderr)
        host_id = first.stdout.strip()
        self.assertRegex(host_id, r"^[0-9a-f]{32}$")
        record_file = next((root / "state/coding-sandbox").glob("*.omnigent.json"))
        self.assertEqual(
            json.loads(record_file.read_text()),
            {
                "host_id": host_id,
                "server_url": self.OMNIGENT_SERVER,
                "account": self.OMNIGENT_ACCOUNT,
            },
        )
        second = self.run_launcher_policy(root, policy, step)
        self.assertEqual(second.stdout.strip(), host_id)

        changed_account = json.loads(json.dumps(policy))
        changed_account["omnigent"]["account"] = "other@example.com"
        third = self.run_launcher_policy(root, changed_account, step)
        self.assertEqual(third.returncode, 0, third.stderr)
        self.assertNotEqual(third.stdout.strip(), host_id)
        self.assertRegex(third.stdout.strip(), r"^[0-9a-f]{32}$")
        self.assertEqual(
            json.loads(record_file.read_text())["account"], "other@example.com"
        )

        changed_server = json.loads(json.dumps(changed_account))
        changed_server["omnigent"]["server_url"] = "https://other.example.com"
        fourth = self.run_launcher_policy(root, changed_server, step)
        self.assertEqual(fourth.returncode, 0, fourth.stderr)
        self.assertNotEqual(fourth.stdout.strip(), third.stdout.strip())
        self.assertEqual(
            json.loads(record_file.read_text())["server_url"],
            "https://other.example.com",
        )
        # A destroyed VM's identity record survives.
        record_file.rename(root / "state/coding-sandbox/kept.omnigent.json")
        record_file.write_text("{bad json")
        malformed = self.run_launcher_policy(root, policy, step)
        self.assertEqual(malformed.returncode, 0, malformed.stderr)
        self.assertRegex(malformed.stdout.strip(), r"^[0-9a-f]{32}$")

    def test_omnigent_module_data_linger_and_seed_outputs(self) -> None:
        # Build a valid restricted policy: the server and package fetch host
        # are declared public domains.
        self.resolve_to(
            {
                "registry.npmjs.org": "203.0.113.20",
                "omnigent.example.com": "203.0.113.10",
            }
        )
        restricted_root = self.config(
            self.omnigent_config('\n[environment]\nBROWSER = "none"\n')
            + '\n[network]\nmode = "restricted"\n'
            + "drop_github_after_provision = true\n"
            + 'public_domains = ["omnigent.example.com", "registry.npmjs.org", "files.pythonhosted.org"]\n'
        )
        policy = POLICY.render_policy(
            restricted_root, None, bundle_catalog(), coverage=True
        )
        template = self.run_launcher_policy(restricted_root, policy, "show_template")
        self.assertEqual(template.returncode, 0, template.stderr)
        rendered = template.stdout
        self.assertIn("sandbox-omnigent.json", rendered)
        match = re.search(
            r"cat >\"\$agent_home/\.local/share/coding-sandbox/profile/sandbox-omnigent\.json\" <<'SANDBOX_OMNIGENT'\n    ([^\n]*)\n    SANDBOX_OMNIGENT",
            rendered,
        )
        self.assertIsNotNone(match)
        module_data = json.loads(match.group(1))
        self.assertEqual(module_data["server_url"], self.OMNIGENT_SERVER)
        self.assertEqual(module_data["account"], self.OMNIGENT_ACCOUNT)
        self.assertEqual(module_data["harnesses"], ["pi"])
        self.assertRegex(module_data["host_id"], r"^[0-9a-f]{32}$")
        self.assertRegex(module_data["host_name"], r"^coding-sandbox-")
        self.assertEqual(module_data["environment"]["BROWSER"], "none")
        self.assertEqual(
            module_data["environment"]["HTTP_PROXY"], "http://127.0.0.1:3128"
        )
        self.assertEqual(module_data["environment"]["NO_PROXY"], "127.0.0.1,localhost")
        self.assertIn("BROWSER", module_data["runner_env_passthrough"])
        self.assertIn("HTTP_PROXY", module_data["runner_env_passthrough"])
        self.assertIn("https_proxy", module_data["runner_env_passthrough"])
        linger = rendered.index("loginctl enable-linger agent")
        self.assertLess(
            rendered.index('nix run "$profile#home-manager" -- switch'), linger
        )
        self.assertLess(rendered.index("startup-$startup_name.log"), linger)
        self.assertLess(rendered.index('touch "$marker"'), linger)
        self.assertLess(
            rendered.index("touch /run/coding-sandbox-github-dropped"), linger
        )
        self.assertIn("systemctl --user start omnigent-host.service", rendered)

        # No [omnigent]: no linger, and module data is null.
        plain_root = self.config("")
        plain_policy = POLICY.render_policy(plain_root, None, bundle_catalog())
        plain = self.run_launcher_policy(plain_root, plain_policy, "show_template")
        self.assertEqual(plain.returncode, 0, plain.stderr)
        self.assertNotIn("loginctl enable-linger agent", plain.stdout)
        plain_match = re.search(
            r"cat >\"\$agent_home/\.local/share/coding-sandbox/profile/sandbox-omnigent\.json\" <<'SANDBOX_OMNIGENT'\n    ([^\n]*)\n    SANDBOX_OMNIGENT",
            plain.stdout,
        )
        self.assertIsNotNone(plain_match)
        self.assertEqual(plain_match.group(1).strip(), "null")

        # QEMU seeding builds the static Omnigent host output and exports its
        # catalog path along the selected bundle paths.
        log = restricted_root / "seed.log"
        seed_step = (
            'nix() { printf "nix:%s\\n" "$*" >>"$TEST_SEED_LOG"; return 0; }\n'
            'nix-store() { printf "nix-store:%s\\n" "$*" >>"$TEST_SEED_LOG"; return 0; }\n'
            "seed_guest_packages"
        )
        seeded = self.run_launcher_policy(
            restricted_root, policy, seed_step, extra_env={"TEST_SEED_LOG": str(log)}
        )
        self.assertEqual(seeded.returncode, 0, seeded.stderr)
        log_text = log.read_text()
        self.assertIn(
            "path:/nix/store/fixed-sandbox-profile#sandboxBundles.agent-pi", log_text
        )
        self.assertIn(
            "path:/nix/store/fixed-sandbox-profile#sandboxOmnigentHost", log_text
        )
        self.assertIn("/nix/store/omnigent-host-0.27.0", log_text)

    def test_omnigent_contract_diff_keeps_display_only_coverage_out(self) -> None:
        root, policy = self.omnigent_policy()
        step = 'record_policy; jq -cS "$policy_contract" <<<"$policy_json"'
        recorded = self.run_launcher_policy(root, policy, step)
        self.assertEqual(recorded.returncode, 0, recorded.stderr)
        contract = json.loads(recorded.stdout)
        self.assertEqual(
            contract["omnigent"],
            {
                "server_url": self.OMNIGENT_SERVER,
                "account": self.OMNIGENT_ACCOUNT,
                "harnesses": ["pi"],
            },
        )
        # Coverage and catalog package/fetch metadata are display-only.
        moved = json.loads(json.dumps(policy))
        moved["omnigent"]["coverage"] = "NOT GRANTED"
        moved["omnigent"]["packages"][0]["path"] = "/nix/store/other"
        moved["omnigent"]["fetch_domains"] = ["example.invalid"]
        matched = self.run_launcher_policy(root, moved, "policy_matches_instance")
        self.assertEqual(matched.returncode, 0, matched.stderr)
        # A changed server or account is a policy change.
        for field, value in (
            ("server_url", "https://other.example.com"),
            ("account", "other@example.com"),
        ):
            with self.subTest(field=field):
                changed = json.loads(json.dumps(policy))
                changed["omnigent"][field] = value
                refused = self.run_launcher_policy(
                    root, changed, "policy_matches_instance"
                )
                self.assertNotEqual(refused.returncode, 0)
                self.assertIn(f"~ omnigent.{field}:", refused.stderr)

    def omnigent_destroy_harness(
        self,
        root: Path,
        policy: dict,
        step: str,
        *,
        status: str = "Running",
        token_content: str | None = None,
        token_present: bool = True,
        stop_ok: bool = True,
        probe_fail: bool = False,
        cat_fail: bool = False,
        curl_fail: bool = False,
        extra_env: dict[str, str] | None = None,
    ) -> tuple[subprocess.CompletedProcess[str], Path]:
        logs = root / "logs"
        logs.mkdir(exist_ok=True)
        token_file = root / "tokens.json"
        if token_content is not None:
            token_file.write_text(token_content)
        elif token_present:
            token_file.write_text("{}")
        shell_step = f"""
export TEST_LOG="{logs}"
export TEST_TOKEN_FILE="{token_file}"
export FAKE_STATUS="{status}"
export FAKE_TOKEN_PRESENT="{str(token_present).lower()}"
export FAKE_STOP_OK="{str(stop_ok).lower()}"
export FAKE_PROBE_FAIL="{str(probe_fail).lower()}"
export FAKE_CAT_FAIL="{str(cat_fail).lower()}"
export FAKE_CURL_FAIL="{str(curl_fail).lower()}"
check_host() {{ :; }}
limactl() {{
  printf 'limactl %s\\n' "$*" >>"$TEST_LOG/argv"
  case "$1" in
    list)
      case "$*" in
        *'{{{{.Name}}}}'*) printf '%s\\n' "$instance" ;;
        *'{{{{.Status}}}}'*) printf '%s\\n' "$FAKE_STATUS" ;;
        *) printf '%s\\n' "$instance $FAKE_STATUS" ;;
      esac
      ;;
    shell)
      local joined="$*"
      case "$joined" in
        *'test -e'*)
          [[ "$FAKE_PROBE_FAIL" == true ]] && return 255
          if [[ "$FAKE_TOKEN_PRESENT" == true ]]; then echo present; else echo absent; fi
          ;;
        *'cat /home/agent/.omnigent/auth_tokens.json'*)
          [[ "$FAKE_CAT_FAIL" == true ]] && return 1
          cat "$TEST_TOKEN_FILE"
          ;;
        *'systemctl --user stop omnigent-host.service'*)
          [[ "$FAKE_STOP_OK" == true ]] || return 1
          ;;
        *) : ;;
      esac
      ;;
    *) : ;;
  esac
}}
curl() {{
  printf 'curl %s\\n' "$*" >>"$TEST_LOG/argv"
  cat >"$TEST_LOG/curl-config"
  [[ "$FAKE_CURL_FAIL" == true ]] && return 22
  printf '%s' '{{"revoked":true}}'
}}
{step}
"""
        result = self.run_launcher_policy(root, policy, shell_step, extra_env=extra_env)
        return result, logs

    def test_omnigent_destroy_revokes_running_and_reports_other_states(self) -> None:
        root, policy = self.omnigent_policy()
        refresh = "omni_REFRESH_TOKEN_SENTINEL_0123456789"
        access = "acc_SENTINELtoken0123456789"
        token_json = json.dumps(
            {
                self.OMNIGENT_SERVER: {
                    "token": access,
                    "refresh_token": refresh,
                    "user_id": self.OMNIGENT_ACCOUNT,
                    "expires_at": time.time() + 3600,
                }
            }
        )
        running, logs = self.omnigent_destroy_harness(
            root,
            policy,
            "record_policy; assume_yes=true; destroy",
            token_content=token_json,
        )
        self.assertEqual(running.returncode, 0, running.stderr + running.stdout)
        self.assertIn(
            f"requested revocation of the Omnigent login for {self.OMNIGENT_ACCOUNT} at {self.OMNIGENT_SERVER}",
            running.stdout,
        )
        self.assertIn(
            "already-issued access tokens can last until they expire", running.stdout
        )
        self.assertNotIn("WARNING", running.stderr)
        argv = (logs / "argv").read_text()
        config = (logs / "curl-config").read_text()
        self.assertIn("refresh_token=", config)
        self.assertIn(refresh, config)
        self.assertNotIn(refresh, argv)
        self.assertNotIn(access, argv)
        self.assertNotIn(refresh, running.stdout + running.stderr)
        self.assertNotIn(access, running.stdout + running.stderr)
        self.assertLess(
            argv.index("systemctl --user stop omnigent-host.service"),
            argv.index("cat /home/agent/.omnigent/auth_tokens.json"),
        )
        self.assertLess(
            argv.index("cat /home/agent/.omnigent/auth_tokens.json"),
            argv.index("limactl delete --force"),
        )

        # Without a refresh token, the access token is presented as a bearer.
        access_only_json = json.dumps(
            {self.OMNIGENT_SERVER: {"token": access, "expires_at": time.time() + 3600}}
        )
        access_root = self.config(self.omnigent_config())
        access_policy = json.loads(json.dumps(policy))
        access_result, access_logs = self.omnigent_destroy_harness(
            access_root,
            access_policy,
            "record_policy; assume_yes=true; destroy",
            token_content=access_only_json,
        )
        self.assertEqual(access_result.returncode, 0, access_result.stderr)
        self.assertIn(
            f"Authorization: Bearer {access}",
            (access_logs / "curl-config").read_text(),
        )
        self.assertNotIn(access, (access_logs / "argv").read_text())

        # Stopped VM: do not boot or read it; warn and mark the teardown.
        stopped_root = self.config(self.omnigent_config())
        stopped, stopped_logs = self.omnigent_destroy_harness(
            stopped_root,
            policy,
            "record_policy; assume_yes=true; destroy",
            status="Stopped",
            token_content=token_json,
        )
        self.assertEqual(stopped.returncode, 0, stopped.stderr)
        self.assertIn("WARNING: could not revoke the Omnigent login", stopped.stderr)
        self.assertIn("the VM is stopped", stopped.stderr)
        self.assertIn(
            f"Revoke host {stopped.stdout.split('Instance:')[-1].split()[0]}",
            stopped.stderr,
        )
        self.assertIn("deleted, but the Omnigent login was NOT revoked", stopped.stdout)
        self.assertNotIn("curl ", (stopped_logs / "argv").read_text())
        self.assertNotIn("shell", (stopped_logs / "argv").read_text())

        # Never logged in: the step is a no-op and the teardown is clean.
        never_root = self.config(self.omnigent_config())
        never, never_logs = self.omnigent_destroy_harness(
            never_root,
            policy,
            "record_policy; assume_yes=true; destroy",
            token_present=False,
        )
        self.assertEqual(never.returncode, 0, never.stderr)
        self.assertNotIn("WARNING", never.stderr)
        self.assertIn("deleted. Declared host paths", never.stdout)
        self.assertNotIn("curl ", (never_logs / "argv").read_text())

        # Malformed token file: warning, no request, teardown reports NOT revoked.
        bad_root = self.config(self.omnigent_config())
        malformed, malformed_logs = self.omnigent_destroy_harness(
            bad_root,
            policy,
            "record_policy; assume_yes=true; destroy",
            token_content="{not json",
        )
        self.assertEqual(malformed.returncode, 0, malformed.stderr)
        self.assertIn("the stored login file is malformed", malformed.stderr)
        self.assertIn(
            "deleted, but the Omnigent login was NOT revoked", malformed.stdout
        )
        self.assertNotIn("curl ", (malformed_logs / "argv").read_text())

        # A non-object value under the server's key is malformed too and must
        # not abort the teardown before deletion.
        for bad_entry in ("abc", [1], 5):
            with self.subTest(entry=bad_entry):
                bad_entry_root = self.config(self.omnigent_config())
                malformed_entry, malformed_entry_logs = self.omnigent_destroy_harness(
                    bad_entry_root,
                    policy,
                    "record_policy; assume_yes=true; destroy",
                    token_content=json.dumps({self.OMNIGENT_SERVER: bad_entry}),
                )
                self.assertEqual(
                    malformed_entry.returncode,
                    0,
                    malformed_entry.stderr,
                )
                self.assertIn(
                    "the stored login file is malformed", malformed_entry.stderr
                )
                self.assertIn(
                    "deleted, but the Omnigent login was NOT revoked",
                    malformed_entry.stdout,
                )
                self.assertIn(
                    "limactl delete --force",
                    (malformed_entry_logs / "argv").read_text(),
                )
                self.assertNotIn("curl ", (malformed_entry_logs / "argv").read_text())

        # Unreachable guest and a failed revoke request both keep deletion but
        # never claim a clean teardown.
        for extra, reason in (
            ({"probe_fail": True}, "cannot inspect the guest login"),
            ({"curl_fail": True}, "revoke request to the server failed"),
            ({"stop_ok": False}, "could not stop the guest Omnigent host"),
        ):
            with self.subTest(reason=reason):
                case_root = self.config(self.omnigent_config())
                failed, failed_logs = self.omnigent_destroy_harness(
                    case_root,
                    policy,
                    "record_policy; assume_yes=true; destroy",
                    token_content=token_json,
                    **extra,
                )
                self.assertEqual(failed.returncode, 0, failed.stderr)
                self.assertIn(reason, failed.stderr)
                self.assertIn(
                    "deleted, but the Omnigent login was NOT revoked", failed.stdout
                )
                self.assertIn(
                    "limactl delete --force", (failed_logs / "argv").read_text()
                )

    def test_omnigent_delete_uses_recorded_policy_and_warns_without_one(self) -> None:
        policy_root, policy = self.omnigent_policy()
        refresh = "omni_REFRESH_TOKEN_SENTINEL_0123456789"
        token_json = json.dumps(
            {
                self.OMNIGENT_SERVER: {
                    "token": "access-token",
                    "refresh_token": refresh,
                    "expires_at": time.time() + 3600,
                    "user_id": self.OMNIGENT_ACCOUNT,
                }
            }
        )
        result, logs = self.omnigent_destroy_harness(
            policy_root,
            policy,
            'record_policy; delete_instance --yes "$instance"',
            token_content=token_json,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("requested revocation of the Omnigent login", result.stdout)
        self.assertIn("deleted. No declared host path was changed.", result.stdout)
        self.assertIn("limactl delete --force", (logs / "argv").read_text())
        self.assertNotIn(refresh, (logs / "argv").read_text())

        # Stopped orphan: warning and NOT revoked note.
        stopped_root, _ = self.omnigent_policy()
        stopped, _ = self.omnigent_destroy_harness(
            stopped_root,
            policy,
            'record_policy; delete_instance --yes "$instance"',
            status="Stopped",
            token_content=token_json,
        )
        self.assertEqual(stopped.returncode, 0, stopped.stderr)
        self.assertIn("the VM is stopped", stopped.stderr)
        self.assertIn("deleted, but the Omnigent login was NOT revoked", stopped.stdout)

        # No readable policy record: delete still happens and says NOT revoked.
        missing_root, _ = self.omnigent_policy()
        missing, missing_logs = self.omnigent_destroy_harness(
            missing_root,
            policy,
            'delete_instance --yes "$instance"',
            token_content=token_json,
        )
        self.assertEqual(missing.returncode, 0, missing.stderr)
        self.assertIn("no readable policy record", missing.stderr)
        self.assertIn("deleted, but the Omnigent login was NOT revoked", missing.stdout)
        self.assertIn("limactl delete --force", (missing_logs / "argv").read_text())
        self.assertNotIn("curl ", (missing_logs / "argv").read_text())

        # A recorded policy without [omnigent] needs no revocation.
        plain_root = self.config("")
        plain_policy = POLICY.render_policy(plain_root, None, bundle_catalog())
        plain, plain_logs = self.omnigent_destroy_harness(
            plain_root,
            plain_policy,
            'record_policy; delete_instance --yes "$instance"',
            token_present=False,
        )
        self.assertEqual(plain.returncode, 0, plain.stderr)
        self.assertNotIn("WARNING", plain.stderr)
        self.assertIn("deleted. No declared host path was changed.", plain.stdout)
        self.assertNotIn("shell", (plain_logs / "argv").read_text())

    def test_omnigent_identity_check_refuses_and_clears_wrong_account(self) -> None:
        if IDENTITY_PATH is None:
            self.skipTest("identity check script path not provided")
        spec = importlib.util.spec_from_file_location(
            "omnigent_identity_check", IDENTITY_PATH
        )
        assert spec and spec.loader
        identity = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(identity)

        base = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: None)
        token_file = base / "auth_tokens.json"
        fake = types.ModuleType("omnigent.cli_auth")
        fake._token_file_path = lambda: token_file

        def load_entry():
            try:
                data = json.loads(token_file.read_text())
            except (OSError, json.JSONDecodeError):
                return {}
            return data if isinstance(data, dict) else {}

        def token(server, **kwargs):
            entry = load_entry().get(server.rstrip("/"), {})
            value = entry.get("token") if isinstance(entry, dict) else None
            if isinstance(value, str) and entry.get("expires_at", 0) > time.time():
                return value
            return None

        def refresh(server, **kwargs):
            return token(server)

        def clear(server):
            data = load_entry()
            data.pop(server.rstrip("/"), None)
            token_file.parent.mkdir(parents=True, exist_ok=True)
            token_file.write_text(json.dumps(data))

        fake.load_token = token
        fake.refresh_stored_token = refresh
        fake.clear_token = clear
        omnigent_module = types.ModuleType("omnigent")
        omnigent_module.cli_auth = fake
        saved = (sys.modules.get("omnigent"), sys.modules.get("omnigent.cli_auth"))
        sys.modules["omnigent"] = omnigent_module
        sys.modules["omnigent.cli_auth"] = fake
        self.addCleanup(
            lambda: (
                sys.modules.__setitem__("omnigent", saved[0])
                if saved[0] is not None
                else sys.modules.pop("omnigent", None),
                sys.modules.__setitem__("omnigent.cli_auth", saved[1])
                if saved[1] is not None
                else sys.modules.pop("omnigent.cli_auth", None),
            )
        )
        server = self.OMNIGENT_SERVER
        sentinel = "wh-ACCESS-SENTINEL-0123456789"
        refresh_sentinel = "wh-REFRESH-SENTINEL-0123456789"

        class Response:
            def __init__(self, status: int, payload: object, url: str) -> None:
                self.status = status
                self._payload = payload
                self._url = url

            def __enter__(self):
                return self

            def __exit__(self, *_args):
                return False

            def geturl(self):
                return self._url

            def read(self):
                return json.dumps(self._payload).encode()

        request_log: list[tuple[str, str, dict[str, str], bytes]] = []
        state = {"user_id": "main@example.com", "status": 200}

        def http_open(request, timeout):
            body = request.data or b""
            headers = {k.lower(): v for k, v in request.header_items()}
            request_log.append((request.get_method(), request.full_url, headers, body))
            if request.full_url.endswith("/v1/me"):
                if state["status"] == 401:
                    raise urllib.error.HTTPError(
                        request.full_url, 401, "Unauthorized", {}, None
                    )
                return Response(
                    state["status"],
                    {"user_id": state["user_id"], "is_admin": False},
                    request.full_url,
                )
            if request.full_url.endswith("/oauth/revoke"):
                return Response(200, {"revoked": True}, request.full_url)
            raise AssertionError(request.full_url)

        original_open = identity._http_open
        self.addCleanup(setattr, identity, "_http_open", original_open)
        identity._http_open = http_open

        # No stored login: fail closed so the host cannot start unverified and
        # later consume a wrong-account login; no server request.
        capture = io.StringIO()
        with contextlib.redirect_stderr(capture):
            self.assertEqual(identity.main([server, self.OMNIGENT_ACCOUNT]), 1)
        self.assertIn("no valid Omnigent login is stored", capture.getvalue())
        self.assertEqual(request_log, [])

        # A stored entry with no usable token (expired, no refresh) also fails
        # closed without starting the host or calling /v1/me.
        token_file.write_text(
            json.dumps(
                {
                    server: {
                        "token": sentinel,
                        "expires_at": time.time() - 10,
                    }
                }
            )
        )
        capture = io.StringIO()
        with contextlib.redirect_stderr(capture):
            self.assertEqual(identity.main([server, self.OMNIGENT_ACCOUNT]), 1)
        self.assertIn("no valid Omnigent login is stored", capture.getvalue())
        self.assertEqual(request_log, [])

        # Matching account: connects and leaves the login intact.
        token_file.write_text(
            json.dumps(
                {
                    server: {
                        "token": sentinel,
                        "refresh_token": refresh_sentinel,
                        "expires_at": time.time() + 3600,
                    }
                }
            )
        )
        state["user_id"] = self.OMNIGENT_ACCOUNT
        capture = io.StringIO()
        with contextlib.redirect_stderr(capture):
            self.assertEqual(identity.main([server, self.OMNIGENT_ACCOUNT]), 0)
        self.assertNotIn(sentinel, capture.getvalue())
        self.assertEqual(request_log[0][2]["authorization"], f"Bearer {sentinel}")

        # Wrong account: refuse, request revocation of the stored grant, clear
        # the local login, and never print the token.
        request_log.clear()
        state["user_id"] = "main@example.com"
        capture = io.StringIO()
        with contextlib.redirect_stderr(capture):
            result = identity.main([server, self.OMNIGENT_ACCOUNT])
        self.assertEqual(result, 1)
        output = capture.getvalue()
        self.assertIn("logged in as main@example.com, expected", output)
        self.assertIn("refusing to connect", output)
        self.assertNotIn(sentinel, output)
        self.assertNotIn(refresh_sentinel, output)
        self.assertEqual([entry[0] for entry in request_log], ["GET", "POST"])
        self.assertEqual(
            request_log[1][2]["content-type"], "application/x-www-form-urlencoded"
        )
        self.assertIn(
            f"refresh_token={refresh_sentinel}",
            request_log[1][3].decode(),
        )
        self.assertNotIn(server, json.loads(token_file.read_text()))

        # A rejected token is refused without clearing it.
        token_file.write_text(
            json.dumps({server: {"token": sentinel, "expires_at": time.time() + 3600}})
        )
        request_log.clear()
        state["status"] = 401
        capture = io.StringIO()
        with contextlib.redirect_stderr(capture):
            result = identity.main([server, self.OMNIGENT_ACCOUNT])
        self.assertEqual(result, 1)
        self.assertIn("HTTP 401", capture.getvalue())
        self.assertIn(server, json.loads(token_file.read_text()))
        self.assertEqual([entry[0] for entry in request_log], ["GET"])

        # A Databricks pointer is refused before any request.
        token_file.write_text(
            json.dumps(
                {server: {"auth_type": "databricks", "workspace_host": "https://x"}}
            )
        )
        request_log.clear()
        capture = io.StringIO()
        with contextlib.redirect_stderr(capture):
            result = identity.main([server, self.OMNIGENT_ACCOUNT])
        self.assertEqual(result, 1)
        self.assertIn(
            "Databricks-fronted Omnigent servers are not supported", capture.getvalue()
        )
        self.assertEqual(request_log, [])


if __name__ == "__main__":
    unittest.main()
