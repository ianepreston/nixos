#!/usr/bin/env python3
"""Disposable-fixture tests for scripts/option-refs.py.

    option-refs-test.py [SCRIPT]

Every case writes a throwaway tree (not a Git checkout, so the filesystem walk
is used) holding a small generated-style option reference. No network,
credentials or hosts.
"""

import importlib.util
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(
    sys.argv.pop(1) if len(sys.argv) > 1 else Path(__file__).with_name("option-refs.py")
)
SPEC = importlib.util.spec_from_file_location("optionrefs", SCRIPT)
assert SPEC and SPEC.loader
optionrefs = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(optionrefs)

REFERENCE = """\
# Public `my*` option reference

## Routing

### `myCaddy.apps`

### `myCaddy.apps.<name>.port`

### `myCaddy.apps.<name>.routeConfig`

## Inference

### `myInference.published`

### `myInference.published.evalTargets`

### `myInference.published.operator.baseUrl`

### `myVibes.agentPackages`

### `myValheim.availablePlugins`

## Stale paths the real reference has dropped

### `myAppState.<name>.stateDir`

### `myLlamaCpp.models`
"""


class OptionRefsTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.write("docs/reference/options.md", REFERENCE)
        self.write(
            "modules/flake/host-inventory.nix", "{ options.myHostInventory = { }; }\n"
        )

    def write(self, rel, text):
        p = self.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(text)

    def problems(self):
        return optionrefs.check(self.root)

    def test_documented_paths_groups_and_placeholders_pass(self):
        self.write(
            "docs/a.md",
            "Set `myCaddy.apps.<app>.routeConfig` or `myCaddy.apps.grafana.port`;\n"
            "the group is `myCaddy` and `myInference.published.operator`.\n"
            "```sh\n"
            "nix eval .#nixosConfigurations.hpp-1.config.myInference.published.evalTargets\n"
            "```\n",
        )
        self.assertEqual(self.problems(), [])

    def test_value_attribute_of_a_leaf_option_passes(self):
        # attrsOf package / attrset values: the keys are data, not options.
        self.write(
            "docs/runbooks/x.md",
            "`myValheim.availablePlugins.<plugin>.src` and "
            "`myVibes.agentPackages.opencode`\n",
        )
        self.assertEqual(self.problems(), [])

    def test_quoted_segment_with_dots_is_one_segment(self):
        self.write("docs/a.md", 'see myCaddy.apps."app.example".port\n')
        self.assertEqual(self.problems(), [])

    def test_out_of_coverage_surface_named_in_nix_is_skipped(self):
        self.write(
            "taskfiles/ssh.yaml",
            "cmds: [nix eval .#myHostInventory.externalSshTargets]\n",
        )
        self.assertEqual(self.problems(), [])

    def test_renamed_option_fails(self):
        self.write(
            "skills/x/SKILL.md",
            "line one\nRead `config.myInference.published.operator.port`.\n",
        )
        self.assertEqual(
            self.problems(),
            [
                (
                    "skills/x/SKILL.md:2: myInference.published.operator.port: "
                    "not an option in docs/reference/options.md; name the current "
                    "option (regenerate the reference with `task docs:options` if "
                    "a declaration changed)"
                )
            ],
        )

    def test_removed_submodule_field_fails(self):
        self.write("docs/a.md", "`myCaddy.apps.<name>.upstream`\n")
        self.assertEqual(len(self.problems()), 1)
        self.assertIn("myCaddy.apps.<name>.upstream", self.problems()[0])

    def test_paths_the_reference_dropped_fail(self):
        self.write(
            "docs/runbooks/local-llm.md",
            "Set `myLlamaCpp.piProvider` and `myAppState.<name>.backupPath`.\n",
        )
        self.assertEqual(len(self.problems()), 2)

    def test_unknown_child_of_group_fails(self):
        self.write("docs/a.md", "`myInference.operator`\n")
        self.assertEqual(len(self.problems()), 1)

    def test_retired_surface_fails_in_taskfile(self):
        self.write(
            "Taskfile.yaml",
            "tasks:\n  x:\n    cmds: [nix eval .#c.config.myRetired.models]\n",
        )
        self.assertEqual(
            self.problems(),
            [
                (
                    "Taskfile.yaml:3: myRetired.models: `myRetired` is neither in "
                    "docs/reference/options.md nor named by any tracked .nix file; "
                    "name the surface that replaced it"
                )
            ],
        )

    def test_reviewed_exception_passes(self):
        self.write(".github/ISSUE_TEMPLATE/enhancement.md", "e.g. `myThing.enable`\n")
        self.assertEqual(self.problems(), [])
        reason = optionrefs.EXCEPTIONS.pop("myThing")
        self.addCleanup(optionrefs.EXCEPTIONS.__setitem__, "myThing", reason)
        self.assertEqual(len(self.problems()), 1)

    def test_reference_itself_and_unscanned_files_are_ignored(self):
        self.write("docs/reference/x.nix", "myGone.enable\n")
        self.write("scripts/x.py", "# myGone.enable\n")
        self.write("taskfiles/sub/deep.yaml", "myGone.enable\n")
        self.assertEqual(self.problems(), [])

    def test_lowercase_and_embedded_words_are_not_references(self):
        self.write("docs/a.md", "myself, dummyCaddy.x, modules/system/mycaddy.nix\n")
        self.assertEqual(self.problems(), [])

    def test_main_exit_status(self):
        self.assertEqual(optionrefs.main(["option-refs.py", str(self.root)]), 0)
        self.write("docs/a.md", "`myCaddy.nope`\n")
        self.assertEqual(optionrefs.main(["option-refs.py", str(self.root)]), 1)


if __name__ == "__main__":
    unittest.main()
