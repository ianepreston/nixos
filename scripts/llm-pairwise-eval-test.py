#!/usr/bin/env python3
"""Unit tests for scripts/llm-pairwise-eval.py (#614).

Synthetic cases and a fake endpoint only: the real cases are private, and no
model is called. The fake answers with the model name, so a test can tell
which model wrote a response after the blinding.
"""

from __future__ import annotations

import argparse
import contextlib
import importlib.util
import io
import itertools
import json
import random
import tempfile
import textwrap
import unittest
from pathlib import Path
from unittest import mock

_spec = importlib.util.spec_from_file_location(
    "llm_pairwise_eval", Path(__file__).with_name("llm-pairwise-eval.py")
)
lpe = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(lpe)

RUBRIC = textwrap.dedent(
    """\
    version = 2
    [[check]]
    id = "faithful"
    question = "Which states only what the source says?"
    [[check]]
    id = "format"
    question = "Which follows the requested format?"
    """
)


def write_case(root: Path, category: str, case: str, alias: str = "text") -> None:
    d = root / "pairwise" / category / case
    d.mkdir(parents=True)
    (d / "request.json").write_text(
        json.dumps(
            {
                "model": "whatever",
                "stream": True,
                "messages": [{"role": "user", "content": f"prompt for {case}"}],
            }
        )
    )
    (d / "meta.toml").write_text(f'alias = "{alias}"\n')
    rubric = root / "pairwise" / category / "rubric.toml"
    if not rubric.exists():
        rubric.write_text(RUBRIC)


class FakeRouter:
    """/v1/models plus a chat endpoint that replies with the model's name."""

    def __init__(self, fail: str | None = None):
        self.calls: list[dict] = []
        self.fail = fail

    def __call__(self, url, key, body=None, timeout=900):
        if url.endswith("/v1/models"):
            return {
                "data": [
                    {"id": "big.gguf", "aliases": ["text"]},
                    {"id": "next.gguf", "aliases": ["text-next"]},
                    # llama.cpp 1.1.0 lists a UD- quant under its derived
                    # tag; the configured name is only in --hf-repo (#1221).
                    {
                        "id": "org/m-GGUF:Q4_K_XL",
                        "aliases": ["text-ud"],
                        "status": {"args": ["--hf-repo", "org/m-GGUF:UD-Q4_K_XL"]},
                    },
                ]
            }
        self.calls.append(body)
        if body["model"] == self.fail:
            raise lpe.urllib.error.URLError("refused")
        return {
            "choices": [
                {
                    "message": {"content": f"answer from {body['model']}"},
                    "finish_reason": "stop",
                }
            ],
            "usage": {"completion_tokens": 5},
        }


def run_ns(fixtures: Path, **kw) -> argparse.Namespace:
    base = {
        "fixtures": str(fixtures),
        "alias": "text",
        "model": "text-next",
        "incumbent": None,
        "category": None,
        "case": None,
        "endpoint": "http://x",
        "host": "terra",
    }
    return argparse.Namespace(**{**base, **kw})


class Base(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        lpe.RNG = random.Random(4)

    def tearDown(self):
        self.tmp.cleanup()

    def generate(self, router=None, **kw) -> Path:
        router = router or FakeRouter()
        with (
            mock.patch.object(lpe, "http_json", router),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            self.assertEqual(lpe.cmd_run(run_ns(self.root, **kw)), 0)
        (run_dir,) = (self.root / "results" / "pairwise").iterdir()
        return run_dir


class TestRubric(Base):
    def test_valid(self):
        path = self.root / "rubric.toml"
        path.write_text(RUBRIC)
        rubric = lpe.load_rubric(path)
        self.assertEqual(rubric["version"], 2)
        self.assertEqual([c["id"] for c in rubric["checks"]], ["faithful", "format"])
        self.assertEqual(len(rubric["sha256"]), 64)

    def test_rejects(self):
        path = self.root / "rubric.toml"
        for text in (
            'version = "1"\n[[check]]\nid = "a"\nquestion = "q"\n',
            "version = 1\n",
            (
                'version = 1\n[[check]]\nid = "a"\nquestion = "q"\n'
                '[[check]]\nid = "a"\nquestion = "r"\n'
            ),
            'version = 1\n[[check]]\nid = "Bad Id"\nquestion = "q"\n',
            'version = 1\n[[check]]\nid = "a"\n',
        ):
            path.write_text(text)
            with self.assertRaises(SystemExit, msg=text):
                lpe.load_rubric(path)

    def test_missing_rubric_fails_the_load(self):
        write_case(self.root, "summary", "one")
        (self.root / "pairwise" / "summary" / "rubric.toml").unlink()
        with self.assertRaises(SystemExit):
            lpe.load_cases(self.root / "pairwise", "text", [], [])


class TestLoadCases(Base):
    def test_alias_category_case_and_retired_filters(self):
        write_case(self.root, "summary", "one")
        write_case(self.root, "summary", "two")
        write_case(self.root, "chat", "lights")
        write_case(self.root, "chat", "photo", alias="vision")
        retired = self.root / "pairwise" / "chat" / "old"
        write_case(self.root, "chat", "old")
        (retired / "meta.toml").write_text('alias = "text"\nretired = 2026-01-01\n')
        root = self.root / "pairwise"
        ids = lambda cases: [c["id"] for c in cases]
        cases, rubrics = lpe.load_cases(root, "text", [], [])
        self.assertEqual(ids(cases), ["chat/lights", "summary/one", "summary/two"])
        self.assertEqual(set(rubrics), {"chat", "summary"})
        self.assertEqual(
            ids(lpe.load_cases(root, "text", ["summary"], [])[0]),
            ["summary/one", "summary/two"],
        )
        self.assertEqual(
            ids(lpe.load_cases(root, "text", [], ["summary/two"])[0]), ["summary/two"]
        )
        self.assertEqual(ids(lpe.load_cases(root, "vision", [], [])[0]), ["chat/photo"])


class TestPresentationOrder(unittest.TestCase):
    def test_each_case_twice_swapped_and_never_adjacent(self):
        for seed in range(50):
            lpe.RNG = random.Random(seed)
            ids = [f"c/{i}" for i in range(seed % 5 + 2)]
            order = lpe.presentation_order(ids)
            self.assertEqual(len(order), 2 * len(ids))
            self.assertEqual(len({p["id"] for p in order}), len(order))
            for cid in ids:
                first, second = [p for p in order if p["case"] == cid]
                self.assertEqual(first["left"], second["right"])
                self.assertEqual(first["right"], second["left"])
            for a, b in itertools.pairwise(order):
                self.assertNotEqual(a["case"], b["case"])

    def test_one_case(self):
        order = lpe.presentation_order(["c/only"])
        self.assertEqual([p["case"] for p in order], ["c/only", "c/only"])
        self.assertNotEqual(order[0]["left"], order[1]["left"])


class TestRun(Base):
    def setUp(self):
        super().setUp()
        write_case(self.root, "summary", "one")
        write_case(self.root, "chat", "lights")

    def test_blinded_run_dir(self):
        router = FakeRouter()
        run_dir = self.generate(router)
        run = json.loads((run_dir / "run.json").read_text())
        self.assertEqual(run["tier"], 3)
        self.assertEqual(
            run["models"], {"challenger": "text-next", "incumbent": "text"}
        )
        self.assertEqual(
            run["resolved"], {"challenger": "next.gguf", "incumbent": "big.gguf"}
        )
        self.assertEqual(run["rubrics"]["summary"]["version"], 2)
        self.assertNotIn("slots", json.dumps(run))
        mapping = json.loads((run_dir / "mapping.json").read_text())
        for cid, entry in mapping.items():
            self.assertEqual(
                sorted(entry["slots"].values()), ["challenger", "incumbent"]
            )
            for slot, role in entry["slots"].items():
                body = json.loads(lpe.response_path(run_dir, cid, slot).read_text())
                want = run["models"][role]
                self.assertEqual(
                    body["choices"][0]["message"]["content"], f"answer from {want}"
                )
        # The model under test, no streaming, no prompt cache.
        self.assertEqual(len(router.calls), 4)
        for body in router.calls:
            self.assertFalse(body["stream"])
            self.assertFalse(body["cache_prompt"])
        # One model at a time: no reload between every request.
        models = [b["model"] for b in router.calls]
        self.assertEqual(len(set(models[:2])), 1)
        self.assertEqual(len(set(models[2:])), 1)
        self.assertEqual(
            len(json.loads((run_dir / "presentations.json").read_text())), 4
        )

    def test_progress_never_names_a_slot(self):
        out = io.StringIO()
        with (
            mock.patch.object(lpe, "http_json", FakeRouter()),
            contextlib.redirect_stdout(out),
        ):
            lpe.cmd_run(run_ns(self.root))
        lines = [ln for ln in out.getvalue().splitlines() if ln.startswith(lpe.ROLES)]
        self.assertEqual(len(lines), 4)
        for line in lines:
            self.assertNotRegex(line, r"\br[12]\b")

    def test_error_is_saved_neutrally(self):
        run_dir = self.generate(FakeRouter(fail="text"))
        mapping = json.loads((run_dir / "mapping.json").read_text())
        for cid, entry in mapping.items():
            slot = next(s for s, r in entry["slots"].items() if r == "incumbent")
            body = json.loads(lpe.response_path(run_dir, cid, slot).read_text())
            self.assertEqual(
                lpe.render_response(body),
                "[no response: URLError: <urlopen error refused>]",
            )
            self.assertIsNotNone(entry["stats"][slot]["error"])

    def test_refuses_same_model_and_unroutable(self):
        err = io.StringIO()
        with (
            mock.patch.object(lpe, "http_json", FakeRouter()),
            contextlib.redirect_stderr(err),
        ):
            self.assertEqual(lpe.cmd_run(run_ns(self.root, model="big.gguf")), 1)
            self.assertEqual(lpe.cmd_run(run_ns(self.root, model="nope")), 1)
        self.assertFalse((self.root / "results").exists())

    def test_configured_ud_name_resolves_to_the_listed_id(self):
        run_dir = self.generate(incumbent="org/m-GGUF:UD-Q4_K_XL")
        run = json.loads((run_dir / "run.json").read_text())
        self.assertEqual(run["resolved"]["incumbent"], "org/m-GGUF:Q4_K_XL")

    def test_no_checkout_skips_and_no_cases_fails(self):
        err = io.StringIO()
        with contextlib.redirect_stderr(err):
            self.assertEqual(lpe.cmd_run(run_ns(self.root / "absent")), 0)
            self.assertEqual(lpe.cmd_run(run_ns(self.root, alias="code")), 1)


class TestRender(unittest.TestCase):
    def test_response_hides_reasoning_and_shows_tools(self):
        text = lpe.render_response(
            {
                "choices": [
                    {
                        "message": {
                            "content": "Done.",
                            "reasoning_content": "secret thoughts",
                            "tool_calls": [
                                {
                                    "function": {
                                        "name": "HassTurnOff",
                                        "arguments": '{"area":"kitchen"}',
                                    }
                                }
                            ],
                        },
                        "finish_reason": "length",
                    }
                ]
            }
        )
        self.assertIn("Done.", text)
        self.assertIn("HassTurnOff", text)
        self.assertIn('"area": "kitchen"', text)
        self.assertIn("cut off", text)
        self.assertNotIn("secret", text)

    def test_empty_reply(self):
        self.assertEqual(
            lpe.render_response({"choices": [{"message": {}}]}), "[empty reply]"
        )

    def test_request(self):
        text = lpe.render_request(
            {
                "messages": [
                    {"role": "system", "content": "be brief"},
                    {
                        "role": "user",
                        "content": [
                            {"type": "text", "text": "hi"},
                            {"type": "image_url"},
                        ],
                    },
                ],
                "tools": [{"function": {"name": "t", "description": "does t"}}],
                "response_format": {"type": "json_schema"},
            }
        )
        for want in (
            "--- system ---",
            "be brief",
            "hi",
            "[image_url]",
            "- t: does t",
            "json_schema",
        ):
            self.assertIn(want, text)


class Answers:
    """Scripted reviewer input; fails the test if the review asks for more."""

    def __init__(self, answers):
        self.answers = list(answers)

    def __call__(self, prompt=""):
        if not self.answers:
            raise AssertionError(f"unexpected prompt: {prompt}")
        return self.answers.pop(0)


def reviewed(run_dir: Path, fixtures: Path, decide) -> None:
    """Review every presentation; decide(slot_roles_left_right) -> 'a'|'b'|'t' per check."""
    mapping = json.loads((run_dir / "mapping.json").read_text())
    pres = json.loads((run_dir / "presentations.json").read_text())
    answers = []
    for p in pres:
        slots = mapping[p["case"]]["slots"]
        for check in ("faithful", "format"):
            answers.append(decide(p, check, slots[p["left"]], slots[p["right"]]))
        answers.append("")
    lpe.review(run_dir, fixtures, "tester", ask=Answers(answers), show=lambda *_: None)


def pick(role):
    return lambda p, check, left, right: "a" if left == role else "b"


class TestReview(Base):
    def setUp(self):
        super().setUp()
        write_case(self.root, "summary", "one")
        self.run_dir = self.generate()

    def test_records_resumes_and_redoes(self):
        quiet = lambda *_: None
        # First presentation: one check, a view-again, a bad key, then quit.
        lpe.review(
            self.run_dir,
            self.root,
            "tester",
            ask=Answers(["a", "v", "x", "q"]),
            show=quiet,
        )
        self.assertEqual(lpe.read_decisions(self.run_dir), {})
        # Answer, redo, answer again, save; then quit on the second.
        lpe.review(
            self.run_dir,
            self.root,
            "tester",
            ask=Answers(["a", "b", "r", "t", "tie", "", "q"]),
            show=quiet,
        )
        decided = lpe.read_decisions(self.run_dir)
        self.assertEqual(list(decided), ["p01"])
        self.assertEqual(
            decided["p01"]["verdicts"], {"faithful": "tie", "format": "tie"}
        )
        self.assertEqual(decided["p01"]["reviewer"], "tester")
        # Resume starts at p02.
        shown = []
        lpe.review(
            self.run_dir,
            self.root,
            "tester",
            ask=Answers(["b", "a", ""]),
            show=shown.append,
        )
        self.assertIn("p02 (2/2)", shown[0])
        # A redo supersedes.
        lpe.review(
            self.run_dir,
            self.root,
            "tester",
            ask=Answers(["a", "a", ""]),
            show=quiet,
            redo=["p01"],
        )
        self.assertEqual(
            lpe.read_decisions(self.run_dir)["p01"]["verdicts"],
            {"faithful": "A", "format": "A"},
        )

    def test_presentation_is_blind(self):
        shown = []
        lpe.review(
            self.run_dir, self.root, "tester", ask=Answers(["q"]), show=shown.append
        )
        self.assertIn("prompt for one", shown[0])
        self.assertIn("Response A", shown[0])
        for word in ("challenger", "incumbent", "next.gguf", "big.gguf", "r1", "r2"):
            self.assertNotIn(word, shown[0])

    def test_refuses_changed_rubric_or_request(self):
        rubric = self.root / "pairwise" / "summary" / "rubric.toml"
        rubric.write_text(RUBRIC.replace("version = 2", "version = 3"))
        with self.assertRaisesRegex(SystemExit, "rubric summary changed"):
            lpe.review(self.run_dir, self.root, "tester", ask=Answers([]))
        rubric.write_text(RUBRIC)
        (self.root / "pairwise" / "summary" / "one" / "request.json").write_text("{}")
        with self.assertRaisesRegex(SystemExit, "case summary/one changed"):
            lpe.review(self.run_dir, self.root, "tester", ask=Answers([]))

    def test_refuses_after_reveal(self):
        reviewed(self.run_dir, self.root, pick("challenger"))
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(
                lpe.cmd_report(argparse.Namespace(runs=[str(self.run_dir)])), 0
            )
        with self.assertRaisesRegex(SystemExit, "revealed"):
            lpe.review(self.run_dir, self.root, "tester", ask=Answers([]), redo=["p01"])


class TestReport(Base):
    def setUp(self):
        super().setUp()
        for case in ("one", "two", "three"):
            write_case(self.root, "summary", case)
        self.run_dir = self.generate()

    def report(self) -> tuple[int, str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            rc = lpe.cmd_report(argparse.Namespace(runs=[str(self.run_dir)]))
        return rc, out.getvalue(), err.getvalue()

    def test_hidden_until_complete(self):
        lpe.review(
            self.run_dir,
            self.root,
            "tester",
            ask=Answers(["a", "a", ""] + ["q"]),
            show=lambda *_: None,
        )
        rc, out, err = self.report()
        self.assertEqual(rc, 1)
        self.assertIn("5 presentation(s) still need a decision", err)
        self.assertNotIn("challenger", out)
        self.assertFalse((self.run_dir / "revealed.json").exists())

    def test_consistent_preference_wins(self):
        reviewed(self.run_dir, self.root, pick("challenger"))
        rc, out, _ = self.report()
        self.assertEqual(rc, 0)
        report = json.loads((self.run_dir / "report.json").read_text())
        self.assertEqual(report["totals"], {"challenger": 3, "incumbent": 0, "tie": 0})
        self.assertEqual(report["reviewers"], ["tester"])
        self.assertIn("Challenger wins 3 of 3 cases (100%)", out)
        self.assertIn("| summary/faithful | 3 | 0 | 0 | 0 |", out)
        self.assertTrue((self.run_dir / "revealed.json").exists())
        self.assertEqual((self.run_dir / "report.md").read_text() + "\n", out)

    def test_position_bias_becomes_split(self):
        # Always picks the left response: every check disagrees across the pair.
        reviewed(self.run_dir, self.root, lambda p, c, l, r: "a")
        _, out, _ = self.report()
        report = json.loads((self.run_dir / "report.json").read_text())
        self.assertEqual(report["totals"], {"challenger": 0, "incumbent": 0, "tie": 3})
        self.assertIn("| summary/faithful | 0 | 0 | 0 | 3 |", out)
        self.assertIn("| summary/one | 0 | 0 | 2 (2) | tie |", out)

    def test_ties_and_mixed_checks(self):
        def decide(p, check, left, right):
            if p["case"] == "summary/one":
                return "t"
            if p["case"] == "summary/two":
                # incumbent on faithful, challenger on format: a tied case
                want = "incumbent" if check == "faithful" else "challenger"
                return "a" if left == want else "b"
            return "a" if left == "incumbent" else "b"

        reviewed(self.run_dir, self.root, decide)
        _, out, _ = self.report()
        cases = json.loads((self.run_dir / "report.json").read_text())["cases"]
        self.assertEqual(
            cases["summary/one"]["checks"], {"faithful": "tie", "format": "tie"}
        )
        self.assertEqual(cases["summary/one"]["result"], "tie")
        self.assertEqual(cases["summary/two"]["result"], "tie")
        self.assertEqual(cases["summary/three"]["result"], "incumbent")
        self.assertIn(
            "Challenger wins 0 of 3 cases (0%); incumbent wins 1; 2 tied.", out
        )
        self.assertIn("| summary/format | 1 | 1 | 1 | 0 |", out)

    def test_public_output(self):
        reviewed(self.run_dir, self.root, pick("incumbent"))
        _, out, _ = self.report()
        self.assertNotIn("prompt for", out)
        self.assertNotIn("answer from", out)
        self.assertIn("challenger `text-next` (next.gguf)", out)


class TestCli(Base):
    def test_review_refuses_without_a_terminal(self):
        err = io.StringIO()
        with (
            mock.patch.object(lpe.sys.stdin, "isatty", return_value=False),
            contextlib.redirect_stderr(err),
        ):
            rc = lpe.main(["review", "--fixtures", str(self.root), str(self.root)])
        self.assertEqual(rc, 1)
        self.assertIn("won't read piped input", err.getvalue())


if __name__ == "__main__":
    unittest.main()
