#!/usr/bin/env python3
"""Exercise the Task-shell guard with isolated YAML and shell fixtures."""

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

SCRIPT = Path(
    sys.argv.pop(1)
    if len(sys.argv) > 1
    else Path(__file__).with_name("task-shell-lint.py")
).resolve()
SPEC = importlib.util.spec_from_file_location("task_shell_lint", SCRIPT)
assert SPEC and SPEC.loader
lint = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(lint)

# Each named pattern has a divergent case and a nearby bash-compatible case.
CASES = (
    ("backslash in assignment", r"x=a\ b", 'x="a b"'),
    (
        "backslash in parameter replacement",
        r'''printf '%s' "${x//a/\'}"''',
        r'''printf '%s' "${x//\//_}"''',
    ),
    ("printf -v", "printf -v var '%s' value", "var=$(printf '%s' value)"),
    (
        "anchored parameter replacement",
        'printf "%s" "${x/#pat/rep}"',
        'printf "%s" "${x//pat/rep}"',
    ),
    ("shopt -s extglob", "shopt -s extglob", "shopt -s globstar"),
    ("extglob pattern", "case $x in +(a)) : ;; esac", "case $x in a*) : ;; esac"),
    (
        "case ;& fallthrough",
        "case $x in a) echo a ;& b) echo b ;; esac",
        "case $x in a) echo a ;; b) echo b ;; esac",
    ),
    ("printf %q", "printf '%q' \"$x\"", 'printf "%s" "${x@Q}"'),
    ("read -d/-t/-n", "read -r -d '' value", "read -r -p 'prompt: ' value"),
    ("trap INT/TERM/ERR", "trap 'cleanup' INT TERM", "trap 'cleanup' EXIT"),
    ("wait -n", "wait -n", 'wait "$pid"'),
    ("PIPESTATUS/SECONDS", 'echo "${PIPESTATUS[0]}"', 'echo "${BASH_REMATCH[1]}"'),
    ("exec {fd} redirection", 'exec {fd}>"$file"', 'exec 3>"$file"'),
    ("coproc", "coproc producer", "producer &"),
    ("printf %*", "printf '%*s' 3 value", "printf '%3s' value"),
    ("set -E", "set -eEuo pipefail", "set -euo pipefail"),
    ("disown/ulimit/caller/compgen", "ulimit -n", "getopts x opt"),
)


class PatternTest(unittest.TestCase):
    def constructs(self, text):
        return [pattern.construct for _, pattern in lint.findings(text)]

    def test_each_pattern_has_positive_and_negative_cases(self):
        self.assertEqual(
            {name for name, _, _ in CASES},
            {pattern.construct for pattern in lint.PATTERNS},
        )
        for construct, positive, negative in CASES:
            with self.subTest(construct=construct, polarity="positive"):
                self.assertIn(construct, self.constructs(positive))
            with self.subTest(construct=construct, polarity="negative"):
                self.assertEqual(self.constructs(negative), [])

    def test_assignment_spellings_and_declarations(self):
        for assignment in (r"x='a'\''b'", r"x=a\ b", r"x=\$HOME"):
            for prefix in ("", "export ", "local ", "local other=ok "):
                with self.subTest(prefix=prefix, assignment=assignment):
                    self.assertIn(
                        "backslash in assignment", self.constructs(prefix + assignment)
                    )

    def test_other_literal_forms_in_table(self):
        variants = {
            "anchored parameter replacement": ['echo "${x/%pat/rep}"'],
            "extglob pattern": ["case $x in +(a)) echo a ;; esac"],
            "shopt -s extglob": ["shopt -s nullglob extglob"],
            "printf %q": ["printf %q x", 'printf "%10q" x', "printf '%s %q' a b"],
            "printf %*": ["printf '%s %*s' a 2 b"],
            "read -d/-t/-n": ["read -t 1 x", "read -n1 x", "read -p 'prompt' -rt 1 x"],
            "trap INT/TERM/ERR": ["trap 'cleanup' ERR", "trap cleanup SIGTERM"],
            "PIPESTATUS/SECONDS": [
                'echo "$SECONDS"',
                "echo ${SECONDS}",
                "(( SECONDS > 1 ))",
            ],
            "exec {fd} redirection": ["exec {input}<file"],
            "disown/ulimit/caller/compgen": ["disown", "caller", "compgen -A variable"],
        }
        for construct, snippets in variants.items():
            for snippet in snippets:
                with self.subTest(construct=construct, snippet=snippet):
                    self.assertIn(construct, self.constructs(snippet))

    def test_literal_data_and_comments_are_not_commands(self):
        for _, positive, _ in CASES:
            with self.subTest(snippet=positive):
                self.assertEqual(self.constructs("# " + positive), [])
                quoted = "'" + positive.replace("'", "'\"'\"'") + "'"
                self.assertEqual(self.constructs("echo " + quoted), [])
        for snippet in (
            "echo coproc",
            "echo shopt -s extglob",
            "echo SECONDS PIPESTATUS",
            "echo ulimit",
            "echo read -d value",
            r"echo x=a\ b",
            "printf '%s' '%q'",
            "printf 'literal' '%q'",
            "printf 'literal' '%*s'",
            "printf '%%q %%*s'",
            "printf '%s %%q' a",
            "printf '%%*s %s' a",
            "printf\n'%q'",
            "read value\nprintf -n",
            'printf "%s" ";&"',
            "read -p 'use -n here' value",
            r"printf '%s' 'a'\''b'",
            "ssh host 'printf -v x \"%q\" value'",
            r'echo "\$SECONDS"',
        ):
            with self.subTest(snippet=snippet):
                self.assertEqual(self.constructs(snippet), [])

    def test_command_substitutions_and_control_prefixes(self):
        for snippet in (
            "value=$(printf '%q' x)",
            "echo \"$(printf '%q' x)\"",
            "if printf '%q' x; then :; fi",
            "A=value printf '%q' x",
            "command printf '%q' x",
            "true && printf '%q' x",
            "printf \\\n'%q' x",
            "value=`printf '%q' x`",
            "echo \"`printf '%q' x`\"",
        ):
            with self.subTest(snippet=snippet):
                self.assertIn("printf %q", self.constructs(snippet))
        self.assertIn("read -d/-t/-n", self.constructs("while read -t 1 x; do :; done"))

    def test_quoted_heredocs_are_opaque_and_lint_resumes(self):
        for delimiter in ("'EOF'", '"EOF"', r"\EOF"):
            text = (
                f"bash -s <<{delimiter}\n"
                + "\n".join(positive for _, positive, _ in CASES)
                + "\n' unmatched quote belongs to the receiving shell\nEOF\nprintf '%q' x\n"
            )
            with self.subTest(delimiter=delimiter):
                self.assertEqual(self.constructs(text), ["printf %q"])

    def test_multiple_and_tab_stripped_heredocs(self):
        self.assertEqual(
            self.constructs(
                "cat <<'A' <<-\"B\"\nprintf '%q' x\nA\n\tset -E\n\tB\nwait -n\n"
            ),
            ["wait -n"],
        )

    def test_heredoc_text_in_quotes_or_comments_does_not_hide_code(self):
        self.assertEqual(
            self.constructs("cat <<'${SECONDS}'\nset -E\n${SECONDS}\n"), []
        )
        for opener in ("# <<'EOF'", "echo \"<<'EOF'\""):
            with self.subTest(opener=opener):
                self.assertEqual(
                    self.constructs(opener + "\nprintf '%q' x\n"), ["printf %q"]
                )

    def test_unquoted_heredoc_expansions_are_checked(self):
        self.assertIn(
            "anchored parameter replacement",
            self.constructs("cat <<EOF\n${x/#a/b}\nEOF\n"),
        )
        self.assertEqual(
            self.constructs(
                "cat <<EOF\n' literal quote\nprintf '%q' x\nEOF\nwait -n\n"
            ),
            ["wait -n"],
        )
        self.assertIn(
            "printf %q", self.constructs("cat <<EOF\n$(printf '%q' x)\nEOF\n")
        )


class ExtractionTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.write("Taskfile.yaml", "version: '3'\ntasks: {}\n")

    def write(self, path, text):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)

    def test_every_requested_shell_field(self):
        bad = "printf '%q' x"
        task = {
            "cmd": bad,
            "cmds": [bad, {"cmd": bad}, {"task": "other", "vars": {"text": bad}}],
            "status": [bad],
            "preconditions": [{"sh": bad, "msg": bad}],
            "vars": {"DYNAMIC": {"sh": bad}, "LITERAL": bad},
            "desc": bad,
        }
        document = {
            "version": "3",
            "vars": {"GLOBAL": {"sh": bad}, "LITERAL": bad},
            "tasks": {"sample": task},
        }
        for path in ("Taskfile.yaml", "taskfiles/sample.yaml"):
            with self.subTest(path=path):
                self.write(path, yaml.safe_dump(document))
                problems = lint.check(self.root)
                self.assertEqual(len(problems), 7, problems)
                self.assertEqual(sum(":<file-vars>:" in p for p in problems), 1)
                self.assertTrue(
                    all(p.startswith(f"{path}:") for p in problems), problems
                )
                self.write(path, "tasks: {}\n")

    def assert_printf_v(self, document, task="sample", line=None):
        self.write("Taskfile.yaml", document)
        problems = lint.check(self.root)
        self.assertEqual(len(problems), 1, problems)
        self.assertTrue(problems[0].startswith(f"Taskfile.yaml:{task}:"), problems)
        self.assertIn("printf -v: use var=$(printf …)", problems[0])
        if line is not None:
            self.assertTrue(
                problems[0].startswith(f"Taskfile.yaml:{task}:{line}:"), problems
            )

    def test_deferred_shell_string(self):
        self.assert_printf_v(
            "tasks:\n  sample:\n    cmds:\n      - defer: printf -v var x\n",
            line=4,
        )

    def test_deferred_cmd_mapping(self):
        self.assert_printf_v(
            "tasks:\n  sample:\n    cmds:\n      - defer: {cmd: printf -v var x}\n",
            line=4,
        )

    def test_deferred_task_reference_has_no_shell_body(self):
        self.write(
            "Taskfile.yaml",
            "tasks:\n  sample:\n    cmds:\n      - defer: {task: cleanup}\n",
        )
        self.assertEqual(lint.check(self.root), [])

    def test_plain_string_precondition(self):
        self.assert_printf_v(
            "tasks:\n  sample:\n    preconditions:\n      - printf -v var x\n",
            line=4,
        )

    def test_shorthand_string_task(self):
        self.assert_printf_v("tasks:\n  sample: printf -v var x\n", line=2)

    def test_shorthand_command_list_task(self):
        self.assert_printf_v("tasks:\n  sample: [echo ok, printf -v var x]\n", line=2)

    def test_root_environment_shell_value(self):
        self.assert_printf_v(
            "env:\n  DYNAMIC:\n    sh: printf -v var x\n"
            "  LITERAL: printf -v var x\ntasks: {}\n",
            task="<file-env>",
            line=3,
        )

    def test_task_environment_shell_value(self):
        self.assert_printf_v(
            "tasks:\n  sample:\n    env:\n      DYNAMIC:\n        sh: printf -v var x\n"
            "      LITERAL: printf -v var x\n",
            line=5,
        )

    def test_yaml_merge_task(self):
        self.assert_printf_v(
            "template: &template\n  cmd: printf -v var x\n"
            "tasks:\n  sample:\n    <<: *template\n",
            line=2,
        )

    def test_yaml_merge_sequence_and_explicit_override(self):
        template = (
            "first: &first\n  cmd: printf -v var x\n"
            "second: &second\n  cmd: echo ok\n"
            "tasks:\n  sample:\n    <<: [*first, *second]\n"
        )
        self.assert_printf_v(template, line=2)
        self.write("Taskfile.yaml", template + "    cmd: echo override\n")
        self.assertEqual(lint.check(self.root), [])

    def test_unsupported_shell_body_shapes_fail_visibly(self):
        for task in (
            {"cmds": [42]},
            {"cmds": [True]},
            {"cmds": [None]},
            {"cmds": [["echo", "ok"]]},
            {"cmds": [{"unknown": "echo ok"}]},
            {"cmds": [{"cmd": ["echo", "ok"]}]},
            {"cmds": [{"defer": 42}]},
            {"cmds": [{"defer": {"cmd": 42}}]},
            {"cmd": 42},
            {"cmds": "echo ok"},
            {"preconditions": [42]},
            {"preconditions": [{"msg": "missing shell"}]},
            {"preconditions": [{"sh": False}]},
            {"status": [False]},
            {"vars": {"DYNAMIC": {"sh": 42}}},
            {"env": {"DYNAMIC": {"sh": 42}}},
            42,
            [42],
        ):
            with self.subTest(task=task):
                self.write("Taskfile.yaml", yaml.safe_dump({"tasks": {"sample": task}}))
                result = self.run_guard()
                self.assertEqual(result.returncode, 1, result)
                self.assertIn("Taskfile.yaml:sample:", result.stderr)
                self.assertIn("expected ", result.stderr)
                self.assertNotIn("Traceback", result.stderr)

    def test_invalid_yaml_merge_fails_visibly(self):
        self.write("Taskfile.yaml", "tasks:\n  sample:\n    <<: invalid\n")
        result = self.run_guard()
        self.assertEqual(result.returncode, 1, result)
        self.assertIn("expected a mapping", result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_line_numbers_for_plain_quoted_literal_and_folded_yaml(self):
        fixtures = (
            ("    cmd: printf '%q' x\n", 3),
            ("    cmd: \"printf '%q' x\"\n", 3),
            ("    cmd: 'printf ''%q'' x'\n", 3),
            ("    cmd: |\n      echo ok\n      printf '%q' x\n", 5),
            ("    cmd: >-\n      printf\n      '%q' x\n", 4),
            ("    cmd: >-\n      echo ok;\n      printf '%q' x\n", 5),
        )
        for body, line in fixtures:
            with self.subTest(body=body):
                self.write("Taskfile.yaml", "tasks:\n  sample:\n" + body)
                problems = lint.check(self.root)
                self.assertEqual(len(problems), 1, problems)
                self.assertTrue(
                    problems[0].startswith(f"Taskfile.yaml:sample:{line}:"), problems
                )
                self.assertIn("printf %q: use ${x@Q}", problems[0])

    def run_guard(self):
        return subprocess.run(
            [sys.executable, SCRIPT, self.root],
            capture_output=True,
            text=True,
            check=False,
            timeout=10,
        )

    def test_cli_exit_status_and_replacement(self):
        result = self.run_guard()
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "", ""))
        self.write(
            "taskfiles/bad.yaml", "tasks:\n  sample:\n    cmd: printf -v var x\n"
        )
        result = self.run_guard()
        self.assertEqual(result.returncode, 1, result)
        self.assertIn(
            "taskfiles/bad.yaml:sample:3: printf -v: use var=$(printf …)", result.stderr
        )

    def test_missing_file_and_invalid_yaml_fail_visibly(self):
        for contents in (None, "tasks: [\n"):
            with self.subTest(contents=contents):
                if contents is None:
                    (self.root / "Taskfile.yaml").unlink()
                else:
                    self.write("Taskfile.yaml", contents)
                result = self.run_guard()
                self.assertEqual(result.returncode, 1, result)
                self.assertIn("Taskfile.yaml:<file>:1:", result.stderr)
                self.assertNotIn("Traceback", result.stderr)


if __name__ == "__main__":
    unittest.main(verbosity=2)
