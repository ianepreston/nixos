#!/usr/bin/env python3
"""Tests for scripts/options-reference.py (#1026).

    options-reference-test.py [PATH/TO/options-reference.py]

Synthetic option lists only; no Nix evaluation, network or hosts.
"""

import importlib.util
import io
import json
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

SCRIPT = Path(
    sys.argv.pop(1)
    if len(sys.argv) > 1
    else Path(__file__).with_name("options-reference.py")
)
SPEC = importlib.util.spec_from_file_location("optref", SCRIPT)
assert SPEC and SPEC.loader
optref = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(optref)


def opt(name="myThing.enable", **kw):
    base = {
        "name": name,
        "type": "boolean",
        "description": "Turn the thing on.",
        "default": {"_type": "literalExpression", "text": "false"},
        "example": None,
        "declarations": ["modules/system/thing.nix"],
        "readOnly": False,
    }
    base.update(kw)
    return base


def lit(text):
    return {"_type": "literalExpression", "text": text}


def doc(*options, domains=("fleet.example",)):
    return {
        "fixture": "fixture-host",
        "groups": [
            {
                "title": "Things & stuff",
                "roots": ["myThing"],
                "intro": "Intro.",
                "options": list(options),
            }
        ],
        "forbiddenDomains": list(domains),
    }


def run(d):
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
        json.dump(d, f)
    out, err = io.StringIO(), io.StringIO()
    with redirect_stdout(out), redirect_stderr(err):
        rc = optref.main(["options-reference.py", f.name])
    Path(f.name).unlink()
    return rc, out.getvalue(), err.getvalue()


class RenderTest(unittest.TestCase):
    def test_option_fields(self):
        rc, out, _ = run(doc(opt()))
        self.assertEqual(rc, 0)
        self.assertIn("### `myThing.enable`\n\nTurn the thing on.", out)
        self.assertIn("- **Type:** `boolean`", out)
        self.assertIn("- **Default:** `false`", out)
        self.assertIn(
            "[`modules/system/thing.nix`](../../modules/system/thing.nix)", out
        )
        self.assertIn("- [Things & stuff](#things--stuff): `myThing`", out)

    def test_description_change_changes_output(self):
        _, a, _ = run(doc(opt()))
        _, b, _ = run(doc(opt(description="Turn the thing off.")))
        self.assertNotEqual(a, b)
        self.assertIn("Turn the thing off.", b)

    def test_groups_from_several_fixtures_render_in_order(self):
        d = doc(opt())
        d["groups"].append(
            {
                "title": "Home things (home-manager)",
                "roots": ["myHome"],
                "intro": "Home-manager options.",
                "options": [opt("myHome.enable")],
            }
        )
        rc, out, _ = run(d)
        self.assertEqual(rc, 0)
        self.assertIn("- [Home things (home-manager)](#home-things-home-manager)", out)
        self.assertLess(out.index("## Things & stuff"), out.index("## Home things"))
        self.assertIn("### `myHome.enable`", out)
        self.assertIn("stub of that\ncontext", out)

    def test_deterministic(self):
        self.assertEqual(run(doc(opt()))[1], run(doc(opt()))[1])

    def test_required_and_unrenderable_defaults(self):
        _, out, _ = run(
            doc(
                opt(default=None),
                opt("myThing.port", default={"_type": "unrenderable"}),
            )
        )
        self.assertIn("- **Default:** none (required)", out)
        self.assertIn("_computed from other options; see the declaration_", out)

    def test_placeholders_escaped_outside_code(self):
        _, out, _ = run(
            doc(opt(description="Defaults to <name>.<domain>, see `a <b>`."))
        )
        self.assertIn("Defaults to &lt;name&gt;.&lt;domain&gt;, see `a <b>`.", out)

    def test_code_span_wrapping_a_line_keeps_brackets(self):
        _, out, _ = run(
            doc(
                opt(
                    description=(
                        "Defaults to <name>, see `remote_ip\n<remoteIps...>` "
                        "and `log_skip @<tag>Probe`."
                    )
                )
            )
        )
        self.assertIn(
            "Defaults to &lt;name&gt;, see `remote_ip\n<remoteIps...>` "
            "and `log_skip @<tag>Probe`.",
            out,
        )

    def test_roles_and_missing_description(self):
        _, out, _ = run(
            doc(
                opt(description="Like {option}`services.x.enable`."),
                opt("myThing.b", description=None),
            )
        )
        self.assertIn("Like `services.x.enable`.", out)
        self.assertIn("_No description._", out)

    def test_multiline_literal_is_fenced(self):
        _, out, _ = run(
            doc(opt(default={"_type": "literalExpression", "text": "{\n  a = 1;\n}"}))
        )
        self.assertIn("- **Default:**\n\n  ```nix\n  {\n    a = 1;\n  }\n  ```", out)

    def test_backticks_in_inline_literal(self):
        self.assertEqual(optref.code("a`b"), "``a`b``")
        self.assertEqual(optref.code("`x`"), "`` `x` ``")

    def assert_refused(self, value, stage="input", **opt_kw):
        rc, out, err = run(doc(opt(**opt_kw) if opt_kw else opt(example=lit(value))))
        self.assertEqual(rc, 1, value)
        self.assertEqual(out, "")
        self.assertIn(f"options-reference: {stage} contains", err)
        self.assertIn("myThing.enable", err)
        self.assertNotIn(value, err)

    def test_fleet_domain_name_fails_without_printing_it(self):
        self.assert_refused('"workstation.fleet.example"')
        self.assert_refused('"FLEET.example"')

    def test_email_fails(self):
        self.assert_refused('"someone@mail.example.org"')

    def test_tailnet_name_fails(self):
        self.assert_refused('"box.tail1234.ts.net"')

    def test_private_addresses_fail(self):
        for ip in ("10.1.2.3", "172.20.0.1", "192.168.1.50", "100.101.102.103"):
            self.assert_refused(f'"{ip}"')

    def test_store_path_fails(self):
        rc, _, err = run(doc(opt(declarations=["/nix/store/abc-source/modules/x.nix"])))
        self.assertEqual(rc, 1)
        self.assertIn("myThing.enable", err)

    def test_email_in_input_only_fails(self):
        # Not rendered anywhere, but still in the store artifact.
        d = doc(opt())
        d["groups"][0]["options"][0]["unused"] = "someone@mail.example.org"
        rc, _, err = run(d)
        self.assertEqual(rc, 1)
        self.assertIn("input contains email address", err)

    def test_placeholders_pass(self):
        for value in (
            '"workstation.example.internal"',
            '"192.0.2.10"',
            '"127.0.0.1"',
            '"@env@"',
            '"‹name›.fixture.example"',
            '"110.1.2.3.4"',
        ):
            rc, _, err = run(doc(opt(example=lit(value))))
            self.assertEqual(rc, 0, (value, err))

    def test_domain_list_itself_is_not_a_leak(self):
        self.assertEqual(run(doc(opt(), domains=("fleet.example",)))[0], 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
