#!/usr/bin/env python3
"""Offline tests for scripts/llm-bench.py (#853): a fake OpenAI-compatible
server with llama.cpp timings and Strata's /v1/vram, and a fake /proc."""

from __future__ import annotations

import http.server
import importlib.util
import json
import tempfile
import threading
import time
import unittest
from pathlib import Path

_spec = importlib.util.spec_from_file_location(
    "llm_bench", Path(__file__).with_name("llm-bench.py")
)
llm_bench = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(llm_bench)


class Fake:
    """State shared with the handler: what was asked, what to answer."""

    def __init__(self) -> None:
        self.bodies: list[dict] = []
        self.vram_calls: list[dict] = []
        self.decoding = threading.Event()
        self.decode_delay = 0.0
        self.free_mib = 2000
        self.health = 200
        self.vram_reply: dict | None = None
        # Qwen4's template (#1197): enable_thinking=false plus an effort fails.
        self.rejects_thinking_pair = False


class Handler(http.server.BaseHTTPRequestHandler):
    fake: Fake

    def log_message(self, *args) -> None:
        pass

    def reply(self, status: int, body: dict) -> None:
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self) -> None:
        if self.path == "/health":
            self.reply(self.fake.health, {})
        else:
            self.reply(404, {"error": "no"})

    def do_POST(self) -> None:
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/v1/chat/completions":
            self.fake.bodies.append(body)
            kwargs = body.get("chat_template_kwargs") or {}
            if self.fake.rejects_thinking_pair and "reasoning_effort" in kwargs:
                self.reply(500, {"error": {"code": 500, "message": (
                    "Jinja Exception: Conflicting thinking settings: "
                    "enable_thinking=false with reasoning_effort=low.")}})  # fmt: skip
                return
            # ~10 tokens per filler line plus a fixed 50 for the frame.
            prompt = 50 + body["messages"][0]["content"].count("Archive entry") * 10
            if self.fake.decode_delay:
                self.fake.decoding.set()
                time.sleep(self.fake.decode_delay)
                self.fake.decoding.clear()
            gen_rate = (
                60.0 if self.fake.free_mib < 6000 else 30.0
            )  # shrunk cache: slower
            self.reply(200, {
                "choices": [{"message": {"content": "x"}}],
                "usage": {"prompt_tokens": prompt, "completion_tokens": body["max_tokens"]},
                "timings": {"prompt_n": prompt, "prompt_per_second": 1000.0,
                            "predicted_n": body["max_tokens"],
                            "predicted_per_second": gen_rate},
            })  # fmt: skip
        elif self.path == "/v1/vram":
            self.fake.vram_calls.append(body)
            if self.fake.vram_reply is not None:
                self.reply(200, self.fake.vram_reply)
                return
            if self.fake.decoding.is_set():
                self.reply(409, {"error": "batch slots are decoding"})
                return
            reserve = body["reserve_mib"]
            self.fake.free_mib = 2000 if reserve is None else reserve + 100
            self.reply(200, {"status": "ok", "reserve_mib": reserve,
                             "vram_free_mib": self.fake.free_mib})  # fmt: skip
        else:
            self.reply(404, {"error": "no"})


class ServerCase(unittest.TestCase):
    def setUp(self) -> None:
        self.fake = Fake()
        handler = type("H", (Handler,), {"fake": self.fake})
        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.endpoint = f"http://127.0.0.1:{self.server.server_port}"

    def tearDown(self) -> None:
        self.server.shutdown()
        self.server.server_close()

    def run_cli(self, *args: str) -> tuple[int, dict]:
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "r.json"
            code = llm_bench.main(
                [*args, "--endpoint", self.endpoint, "--json", str(out)]
            )
            return code, json.loads(out.read_text())


class SpeedTest(ServerCase):
    def test_calibrates_to_target_and_reports_medians(self) -> None:
        code, result = self.run_cli("speed", "--prompt-tokens", "5050", "--trials", "3")
        self.assertEqual(code, 0)
        # 50 + 10/line: 5050 tokens is 500 lines.
        self.assertEqual(result["prompt_tokens"], 5050)
        self.assertEqual(result["prompt_tok_s"], 1000.0)
        self.assertEqual(result["gen_tok_s"], 60.0)
        self.assertEqual(len(result["trials"]), 3)
        # 2 calibration + 1 warmup + 3 trials.
        self.assertEqual(len(self.fake.bodies), 6)

    def test_every_request_has_a_unique_prefix(self) -> None:
        self.run_cli("speed", "--prompt-tokens", "1050", "--trials", "2")
        firsts = [b["messages"][0]["content"].splitlines()[0] for b in self.fake.bodies]
        self.assertEqual(len(firsts), len(set(firsts)))
        for body in self.fake.bodies:
            self.assertFalse(body["cache_prompt"])
            self.assertTrue(body["ignore_eos"])

    def test_sends_both_thinking_kwargs_by_default(self) -> None:
        code, result = self.run_cli("speed", "--prompt-tokens", "1050", "--trials", "1")
        self.assertEqual(code, 0)
        self.assertEqual(result["chat_template_kwargs"], llm_bench.THINKING_OFF)
        for body in self.fake.bodies:
            self.assertEqual(body["chat_template_kwargs"], llm_bench.THINKING_OFF)

    def test_rejected_thinking_pair_drops_the_effort_for_the_whole_run(self) -> None:
        self.fake.rejects_thinking_pair = True
        code, result = self.run_cli("speed", "--prompt-tokens", "1050", "--trials", "2")
        self.assertEqual(code, 0)
        self.assertEqual(result["chat_template_kwargs"], {"enable_thinking": False})
        self.assertEqual(result["prompt_tok_s"], 1000.0)
        # One refused calibration request, then 2 calibration + 1 warmup +
        # 2 trials, all without the effort.
        kwargs = [b["chat_template_kwargs"] for b in self.fake.bodies]
        self.assertEqual(kwargs[0], llm_bench.THINKING_OFF)
        self.assertEqual(kwargs[1:], [{"enable_thinking": False}] * 5)

    def test_missing_timings_stay_unknown(self) -> None:
        record = llm_bench.trial_record(200, {"usage": {"prompt_tokens": 9}}, 1.0)
        self.assertIsNone(record["prompt_tok_s"])
        self.assertIsNone(record["gen_tok_s"])
        self.assertIsNone(llm_bench.median_of([record], "gen_tok_s"))

    def test_http_error_counts_as_failed(self) -> None:
        record = llm_bench.trial_record(500, {"error": "boom"}, 1.0)
        self.assertEqual(record["error"], "boom")
        self.assertEqual(llm_bench.failures({"failed": 1}), 1)


class VramTest(ServerCase):
    def test_shrink_and_restore_states(self) -> None:
        code, result = self.run_cli(
            "vram", "--reserve-mib", "6144", "--prompt-tokens", "550"
        )
        self.assertEqual(code, 0)
        states = {s["state"]: s for s in result["states"]}
        self.assertEqual(list(states), ["full", "reserve 6144", "restored"])
        self.assertEqual(states["full"]["gen_tok_s"], 60.0)
        self.assertTrue(states["reserve 6144"]["call"]["ran"])
        self.assertEqual(states["reserve 6144"]["gen_tok_s"], 30.0)
        self.assertEqual(
            self.fake.vram_calls, [{"reserve_mib": 6144}, {"reserve_mib": None}]
        )

    def test_short_shrink_does_not_count_as_ran(self) -> None:
        bench = llm_bench.Bench(self.endpoint, None, "", 30)
        self.assertTrue(llm_bench.post_vram(bench, 6144)["ran"])
        # "ok", but less free than asked: upstream says don't trust it.
        self.fake.vram_reply = {"status": "ok", "vram_free_mib": 100}
        self.assertFalse(llm_bench.post_vram(bench, 6144)["ran"])
        self.fake.vram_reply = {"status": "not loaded", "reserve_mib": 6144}
        self.assertFalse(llm_bench.post_vram(bench, 6144)["ran"])

    def test_shrink_during_decode_is_recorded_not_fatal(self) -> None:
        bench_args = ("vram", "--prompt-tokens", "550", "--trials", "1", "--during-decode",
                      "--during-decode-delay", "0.3")  # fmt: skip
        # Slow decoding down once the shrink/restore states are done, so the
        # mid-decode shrink lands while the request is still decoding.
        orig_post = llm_bench.post_vram
        calls = []

        def post(bench, reserve):
            calls.append(reserve)
            if len(calls) == 2:
                self.fake.decode_delay = 1.0
            return orig_post(bench, reserve)

        llm_bench.post_vram = post
        try:
            code, result = self.run_cli(*bench_args)
        finally:
            llm_bench.post_vram = orig_post
        self.assertEqual(code, 0)
        during = result["during_decode"]
        self.assertEqual(during["call"]["http"], 409)
        self.assertFalse(during["call"]["ran"])
        self.assertEqual(during["request"]["status"], 200)
        self.assertTrue(during["restore"]["ran"])


class LoadTest(ServerCase):
    def test_load_seconds_from_process_start(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            proc = Path(tmp)
            hz = llm_bench.os.sysconf("SC_CLK_TCK")
            (proc / "uptime").write_text("1000.00 5.00\n")
            make_proc(proc, 42, ppid=1, start=int(910 * hz), status=STATUS)
            with patched_proc(proc):
                code, result = self.run_cli("load", "--pid", "42")
        self.assertEqual(code, 0)
        self.assertEqual(result["load_s"], 90.0)
        self.assertEqual(result["system"]["shmem_mib"], 19456)
        self.assertEqual(result["system"]["available_mib"], 8192)

    def test_load_timeout_fails(self) -> None:
        self.fake.health = 503
        with tempfile.TemporaryDirectory() as tmp:
            proc = Path(tmp)
            (proc / "uptime").write_text("1000.00 5.00\n")
            make_proc(proc, 42, ppid=1, start=100, status=STATUS)
            with patched_proc(proc):
                code, result = self.run_cli("load", "--pid", "42", "--timeout", "0")
        self.assertEqual(code, 1)
        self.assertIsNone(result["load_s"])


STATUS = """Name:\tpython3
VmLck:\t    2048 kB
VmPin:\t 4194304 kB
VmRSS:\t 8388608 kB
RssAnon:\t 6291456 kB
RssFile:\t 2097152 kB
RssShmem:\t 1048576 kB
VmSwap:\t       0 kB
"""


def make_proc(
    root: Path, pid: int, ppid: int, start: int, status: str, cmd: str = "x"
) -> None:
    if not (root / "meminfo").exists():
        (root / "meminfo").write_text(
            "MemAvailable: 8388608 kB\nShmem: 19922944 kB\nSwapTotal: 0 kB\nSwapFree: 0 kB\n"
        )
    d = root / str(pid)
    d.mkdir()
    # Field 2 (comm) has a space and a paren, as real comms can.
    fields = ["S", str(ppid)] + ["0"] * 17 + [str(start)]
    (d / "stat").write_text(f"{pid} (eng ine)) " + " ".join(fields) + "\n")
    (d / "status").write_text(status)
    (d / "cmdline").write_bytes(cmd.replace(" ", "\0").encode())


class patched_proc:
    def __init__(self, root: Path) -> None:
        self.root = root

    def __enter__(self) -> None:
        self.orig = llm_bench.PROC
        llm_bench.PROC = self.root

    def __exit__(self, *exc) -> None:
        llm_bench.PROC = self.orig


class ProcTest(unittest.TestCase):
    def test_tree_memory_and_gpu(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            proc = Path(tmp)
            make_proc(
                proc, 10, ppid=1, start=5, status=STATUS, cmd="python serve/server.py"
            )
            make_proc(proc, 11, ppid=10, start=6, status=STATUS, cmd="strata-engine")
            make_proc(proc, 99, ppid=1, start=7, status=STATUS, cmd="firefox")
            with patched_proc(proc):
                self.assertEqual(llm_bench.process_tree(10), [10, 11])
                self.assertEqual(llm_bench.find_pid(r"serve/server\.py", me=99), 10)
                mem = llm_bench.memory_of(10)

                def smi(args):
                    if args[0].startswith("--query-compute-apps"):
                        return "11, 9000\n99, 300\n"
                    return "10500, 16303\n"

                gpu = llm_bench.gpu_of(mem["pids"], smi)
        self.assertEqual(mem["VmPin_mib"], 8192)
        self.assertEqual(mem["RssFile_mib"], 4096)
        self.assertEqual(mem["VmLck_mib"], 4)
        self.assertEqual(mem["RssShmem_mib"], 2048)
        self.assertEqual(gpu, {"server_mib": 9000, "card_used_mib": 10500,
                               "card_total_mib": 16303})  # fmt: skip

    def test_find_pid_skips_the_benchs_own_launchers(self) -> None:
        # The launching shell (older, pid 5) carries the regex text in its
        # command line; it must not be picked over the server (pid 20).
        with tempfile.TemporaryDirectory() as tmp:
            proc = Path(tmp)
            make_proc(
                proc,
                5,
                ppid=1,
                start=1,
                status=STATUS,
                cmd="zsh -c task bench strata-q36",
            )
            make_proc(
                proc,
                6,
                ppid=5,
                start=2,
                status=STATUS,
                cmd="python3 llm-bench.py strata-q36",
            )
            make_proc(
                proc,
                20,
                ppid=1,
                start=3,
                status=STATUS,
                cmd="python server.py strata-q36",
            )
            with patched_proc(proc):
                self.assertEqual(llm_bench.find_pid("strata-q36", me=6), 20)

    def test_find_pid_without_match(self) -> None:
        with (
            tempfile.TemporaryDirectory() as tmp,
            patched_proc(Path(tmp)),
            self.assertRaises(LookupError),
        ):
            llm_bench.find_pid("nothing")


class PressureTest(unittest.TestCase):
    def sample(self, avail: int, swap: int, some: int, full: int, oom: int) -> dict:
        return {"available_mib": avail, "swap_used_mib": swap, "mlocked_mib": 4,
                "psi": {"some": some, "full": full}, "oom_kill": oom}  # fmt: skip

    def test_summary_is_deltas_and_extremes(self) -> None:
        samples = [
            self.sample(20000, 100, 1_000_000, 500_000, 3),
            self.sample(1500, 4100, 4_500_000, 2_000_000, 3),
            self.sample(9000, 3000, 6_000_000, 2_500_000, 4),
        ]
        s = llm_bench.summarise_pressure(samples, 600.4)
        self.assertEqual(s["available_min_mib"], 1500)
        self.assertEqual(s["swap_used_max_mib"], 4100)
        self.assertEqual(s["swap_rise_mib"], 4000)
        self.assertEqual(s["psi_some_s"], 5.0)
        self.assertEqual(s["psi_full_s"], 2.0)
        self.assertEqual(s["oom_kills"], 1)

    def test_reads_real_shaped_proc_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            proc = Path(tmp)
            (proc / "pressure").mkdir()
            (proc / "meminfo").write_text(
                "MemTotal: 32000000 kB\nMemAvailable: 2048000 kB\nMlocked: 1024 kB\n"
                "SwapTotal: 8388608 kB\nSwapFree: 7340032 kB\n"
            )
            (proc / "pressure" / "memory").write_text(
                "some avg10=0.00 avg60=0.00 avg300=0.00 total=1234\n"
                "full avg10=0.00 avg60=0.00 avg300=0.00 total=567\n"
            )
            (proc / "vmstat").write_text("nr_free_pages 1\noom_kill 2\n")
            with patched_proc(proc):
                s = llm_bench.pressure_sample()
        self.assertEqual(s, {"available_mib": 2000, "swap_used_mib": 1024, "mlocked_mib": 1,
                             "psi": {"some": 1234, "full": 567}, "oom_kill": 2})  # fmt: skip


class RenderTest(unittest.TestCase):
    def test_tables_render_for_each_kind(self) -> None:
        speed = {"prompt_tokens": 16701.0, "prompt_tok_s": 1034.0, "gen_tok_s": 30.0,
                 "failed": 0}  # fmt: skip
        out = llm_bench.render("speed", "code", speed)
        self.assertIn("| code | 16701 | 1034.0 | 30.0 | 0 | — |", out)
        self.assertEqual(
            out.splitlines()[1].count("---"), out.splitlines()[0].count("|") - 1
        )
        load = llm_bench.render("load", "strata", {"load_s": 92.5})
        self.assertIn("92.5", load)
        watch = llm_bench.render(
            "watch",
            "game",
            {
                "elapsed_s": 600,
                "available_min_mib": 1500,
                "swap_used_max_mib": 0,
                "swap_rise_mib": 0,
                "psi_some_s": 0.0,
                "psi_full_s": 0.0,
                "oom_kills": 0,
            },
        )
        self.assertIn("| game | 10.0 | 1500 |", watch)


class BearerKey(unittest.TestCase):
    """A malformed key is refused before http.client can echo it."""

    SECRET = "k" * 43
    BAD = (
        SECRET + "\r",
        SECRET + "\n",
        "\r",
        " " + SECRET,
        SECRET + " x",
        SECRET + "\u00e9",
    )

    def test_printable_key_is_sent(self):
        self.assertEqual(llm_bench.bearer(self.SECRET), "Bearer " + self.SECRET)

    def test_malformed_key_refused_without_echo(self):
        for key in self.BAD:
            with self.subTest(key=repr(key)):
                with self.assertRaises(SystemExit) as caught:
                    llm_bench.bearer(key)
                self.assertNotIn(self.SECRET, str(caught.exception.code))

    def test_http_json_refuses_before_connecting(self):
        # Port 9 (discard) is never contacted: the key is checked first.
        with self.assertRaises(SystemExit) as caught:
            llm_bench.http_json("http://127.0.0.1:9/v1/models", self.SECRET + "\r")
        self.assertNotIn(self.SECRET, str(caught.exception.code))


if __name__ == "__main__":
    unittest.main(verbosity=2)
