#!/usr/bin/env python3
"""Fixture tests for compare-blueprints.py."""

from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("compare-blueprints.py")


class CompareBlueprintsTest(unittest.TestCase):
    def run_dirs(self, base, candidate):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            base_dir = root / "base"
            candidate_dir = root / "candidate"
            for directory, files in (
                (base_dir, base),
                (candidate_dir, candidate),
            ):
                directory.mkdir()
                for name, content in files.items():
                    path = directory / name
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_text(content, encoding="utf-8")
            return subprocess.run(
                [sys.executable, str(SCRIPT), str(base_dir), str(candidate_dir)],
                check=False,
                capture_output=True,
                text=True,
            )

    def assert_same(self, base, candidate, count=1):
        result = self.run_dirs(base, candidate)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"compared {count} files", result.stdout)
        return result

    def assert_different(self, base, candidate):
        result = self.run_dirs(base, candidate)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("DIFF ", result.stdout)
        return result

    def test_identical_files_and_subdirectories_are_same(self):
        files = {
            "top.yaml": "a: 1\n",
            "default/nested.yaml": "b: [one, two]\n",
        }
        result = self.assert_same(files, files, count=2)
        self.assertIn("SAME    top.yaml", result.stdout)
        self.assertIn("SAME    default/nested.yaml", result.stdout)

    def test_mapping_key_order_differs(self):
        self.assert_different({"a.yaml": "a: 1\nb: 2\n"}, {"a.yaml": "b: 2\na: 1\n"})

    def test_duplicate_key_differs(self):
        result = self.assert_different({"a.yaml": "a: 1\na: 2\n"}, {"a.yaml": "a: 2\n"})
        self.assertIn("DIFF    a.yaml at $.a", result.stdout)

    def test_added_mapping_key_reports_its_path(self):
        result = self.assert_different(
            {"a.yaml": "a: 1\n"},
            {"a.yaml": "a: 1\nb: 2\n"},
        )
        self.assertIn("DIFF    a.yaml at $.b", result.stdout)

    def test_subdirectory_change_differs(self):
        result = self.assert_different(
            {"system/nested.yaml": "a: 1\n"},
            {"system/nested.yaml": "a: 2\n"},
        )
        self.assertIn("DIFF    system/nested.yaml at $", result.stdout)

    def test_custom_tag_payload_differs(self):
        self.assert_different(
            {"a.yaml": "key: !Env OLD_VAR\n"},
            {"a.yaml": "key: !Env NEW_VAR\n"},
        )

    def test_scalar_type_differs(self):
        self.assert_different({"a.yaml": "a: 1\n"}, {"a.yaml": 'a: "1"\n'})

    def test_list_order_differs(self):
        self.assert_different(
            {"a.yaml": "items: [one, two]\n"},
            {"a.yaml": "items: [two, one]\n"},
        )

    def test_added_file_differs(self):
        result = self.run_dirs(
            {"a.yaml": "a: 1\n"},
            {"a.yaml": "a: 1\n", "b.yaml": "b: 2\n"},
        )
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("ADDED   b.yaml", result.stdout)

    def test_removed_file_differs(self):
        result = self.run_dirs(
            {"a.yaml": "a: 1\n", "b.yaml": "b: 2\n"},
            {"a.yaml": "a: 1\n"},
        )
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("REMOVED b.yaml", result.stdout)

    def test_comment_only_change_is_same(self):
        self.assert_same(
            {"a.yaml": "# old comment\na: 1\n"},
            {"a.yaml": "a: 1\n# new comment\n"},
        )

    def test_quoting_only_change_is_same(self):
        self.assert_same(
            {"a.yaml": "a: 'one'\nb: two\n"},
            {"a.yaml": 'a: "one"\nb: "two"\n'},
        )

    def test_dot_prefixed_paths_are_skipped(self):
        result = self.assert_same(
            {"a.yaml": "a: 1\n", ".hidden/secret.yaml": "a: 1\n"},
            {"a.yaml": "a: 1\n", ".hidden/secret.yaml": "a: 2\n"},
        )
        self.assertNotIn(".hidden", result.stdout)

    def test_both_directories_empty_fails(self):
        result = self.run_dirs({}, {})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no YAML files in base directory", result.stderr)

    def test_one_side_empty_fails(self):
        result = self.run_dirs({"a.yaml": "a: 1\n"}, {})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no YAML files in candidate directory", result.stderr)

    def test_both_directories_missing_fail(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            result = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT),
                    str(root / "base"),
                    str(root / "candidate"),
                ],
                check=False,
                capture_output=True,
                text=True,
            )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("base directory missing", result.stderr)

    def test_either_directory_missing_fails(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            present = root / "present"
            present.mkdir()
            (present / "a.yaml").write_text("a: 1\n", encoding="utf-8")
            for base, candidate, label in (
                (root / "missing", present, "base"),
                (present, root / "missing", "candidate"),
            ):
                with self.subTest(label=label):
                    result = subprocess.run(
                        [sys.executable, str(SCRIPT), str(base), str(candidate)],
                        check=False,
                        capture_output=True,
                        text=True,
                    )
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(f"{label} directory missing", result.stderr)

    def test_difference_never_prints_values(self):
        result = self.assert_different(
            {"users.yaml": "secret: old-secret-value\nuser: !Env OLD_ENV_VAR\n"},
            {"users.yaml": "secret: new-secret-value\nuser: !Env NEW_ENV_VAR\n"},
        )
        output = result.stdout + result.stderr
        self.assertIn("DIFF    users.yaml at $.secret", result.stdout)
        for value in (
            "old-secret-value",
            "new-secret-value",
            "OLD_ENV_VAR",
            "NEW_ENV_VAR",
        ):
            self.assertNotIn(value, output)

    def test_unparsable_file_fails_without_printing_values(self):
        result = self.assert_different(
            {"a.yaml": "secret: old-secret-value\n"},
            {"a.yaml": "secret: [unterminated-secret-value\n"},
        )
        output = result.stdout + result.stderr
        self.assertIn("cannot parse candidate a.yaml", result.stderr)
        self.assertNotIn("unterminated-secret-value", output)


if __name__ == "__main__":
    unittest.main()
