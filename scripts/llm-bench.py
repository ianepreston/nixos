#!/usr/bin/env python3
"""Throughput, memory and GPU-coexistence bench for one local inference server (#853).

Engine-neutral: it talks to any OpenAI-compatible server that returns
llama.cpp's `timings` (llama-server, its router, Strata), so the incumbent and
a challenger are measured with the same prompt, the same generation length and
the same memory accounting. It runs on the host that serves the model, because
it reads /proc and nvidia-smi for the server's process tree.

Every prompt is synthetic filler, so the output is safe to paste into a public
issue.

Subcommands:
  speed   prefill and decode tok/s on a fixed-size prompt (default 16,701
          tokens), then the server's VRAM and RAM split
  load    seconds from the server process starting to /health answering 200
          (single-model servers; the router's /health is up before any model)
  vram    Strata's POST /v1/vram: decode at full cache, shrunk to leave
          --reserve-mib free, and grown back; optionally a shrink sent while a
          request is decoding, to see whether it is refused cleanly
  watch   system memory pressure over a window (a game session with and
          without the server resident): MemAvailable low, swap, PSI, OOM kills
"""

from __future__ import annotations

import argparse
import json
import os
import re
import statistics
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path

PROC = Path("/proc")
FILLER_LINE = "Archive entry {n:05d}: routine maintenance log, nothing to report.\n"
ASK = "Summarise the log above in one long paragraph."
CALIBRATION_LINES = 200
STATUS_FIELDS = ("VmRSS", "RssAnon", "RssFile", "RssShmem", "VmLck", "VmPin", "VmSwap")


# --------------------------------------------------------------------------
# HTTP
# --------------------------------------------------------------------------


def bearer(key: str) -> str:
    """The `Authorization` value for a server's API key.

    A key that is not one token of printable ASCII (a CR left by a CRLF
    file, a space, a control character) is refused without being echoed:
    http.client rejects such a header with the whole value in its error,
    which a traceback would print. llm_router.bearer applies the same rule
    for the eval harnesses; this script stands alone.
    """
    if not re.fullmatch(r"[\x21-\x7e]+", key):
        raise SystemExit(
            "the API key is not one token of printable ASCII; not sending it"
        )
    return f"Bearer {key}"


def http_json(
    url: str, key: str | None, body: dict | None = None, timeout: float = 900
) -> tuple[int, dict]:
    """(status, JSON body). HTTP errors return their status, not an exception."""
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method="POST" if data else "GET")
    req.add_header("Content-Type", "application/json")
    if key:
        req.add_header("Authorization", bearer(key))
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, json.loads(resp.read() or b"{}")
    except urllib.error.HTTPError as exc:
        with exc:
            raw = exc.read()
        try:
            parsed = json.loads(raw)
        except ValueError:
            # Server error text, never prompt content; keep it short.
            parsed = {"error": raw.decode(errors="replace")[:200]}
        return exc.code, parsed if isinstance(parsed, dict) else {"error": parsed}


# --------------------------------------------------------------------------
# Prompt sizing
# --------------------------------------------------------------------------


def prompt_text(lines: int, nonce: str) -> str:
    """Filler lines behind a per-request nonce.

    The nonce comes first so no two requests share a prefix: a prefix-cache
    hit would report a near-zero prefill instead of the real one, and not
    every engine honours llama-server's `cache_prompt: false`.
    """
    body = "".join(FILLER_LINE.format(n=i) for i in range(lines))
    return f"Request {nonce}.\n{body}\n{ASK}"


def lines_for(target: int, base_tokens: int, calib_tokens: int) -> int:
    per_line = (calib_tokens - base_tokens) / CALIBRATION_LINES
    if per_line <= 0:
        raise ValueError("calibration measured no tokens per filler line")
    return max(round((target - base_tokens) / per_line), 0)


# Keep reasoning out of the timed decode: `enable_thinking` quiets Qwen3,
# `reasoning_effort` gpt-oss, and each template ignores the other's key.
# Qwen4's template rejects the pair instead (enable_thinking=false conflicts
# with any effort but "off"), so a run that hits that drops the effort and
# keeps the reduced kwargs for every later request (#1197).
THINKING_OFF = {"enable_thinking": False, "reasoning_effort": "low"}


def thinking_conflict(status: int, resp: dict) -> bool:
    """A chat template refused the thinking kwargs as a combination."""
    text = json.dumps(resp)
    return status != 200 and "enable_thinking" in text and "reasoning_effort" in text


def chat_body(
    model: str, lines: int, nonce: str, gen: int, thinking: dict | None = None
) -> dict:
    return {
        "model": model,
        "messages": [{"role": "user", "content": prompt_text(lines, nonce)}],
        "max_tokens": gen,
        "temperature": 0,
        "stream": False,
        "cache_prompt": False,
        # Decode the full budget so every trial times the same token count.
        "ignore_eos": True,
        "chat_template_kwargs": dict(THINKING_OFF if thinking is None else thinking),
    }


class Bench:
    def __init__(self, endpoint: str, key: str | None, model: str, timeout: float):
        self.endpoint = endpoint.rstrip("/")
        self.key = key
        self.model = model
        self.timeout = timeout
        self.counter = 0
        self.thinking = dict(THINKING_OFF)

    def nonce(self) -> str:
        self.counter += 1
        return f"{os.getpid()}-{time.time_ns()}-{self.counter}"

    def complete(self, lines: int, gen: int) -> tuple[int, dict, float]:
        while True:
            body = chat_body(self.model, lines, self.nonce(), gen, self.thinking)
            started = time.monotonic()
            status, resp = http_json(
                f"{self.endpoint}/v1/chat/completions", self.key, body, self.timeout
            )
            elapsed = round(time.monotonic() - started, 2)
            if "reasoning_effort" in self.thinking and thinking_conflict(status, resp):
                del self.thinking["reasoning_effort"]
                continue
            return status, resp, elapsed

    def calibrate(self, target: int) -> int:
        counts = []
        for lines in (0, CALIBRATION_LINES):
            status, resp, _ = self.complete(lines, 1)
            tokens = (resp.get("usage") or {}).get("prompt_tokens")
            if status != 200 or not tokens:
                raise RuntimeError(f"calibration request failed: HTTP {status} {resp}")
            counts.append(tokens)
        return lines_for(target, counts[0], counts[1])


def trial_record(status: int, resp: dict, wall: float) -> dict:
    """One request's numbers. Missing timings stay None; nothing is inferred."""
    timings = resp.get("timings") or {}
    usage = resp.get("usage") or {}
    record = {
        "status": status,
        "wall_s": wall,
        "prompt_tokens": usage.get("prompt_tokens"),
        "completion_tokens": usage.get("completion_tokens"),
        "prompt_n": timings.get("prompt_n"),
        "prompt_tok_s": timings.get("prompt_per_second"),
        "predicted_n": timings.get("predicted_n"),
        "gen_tok_s": timings.get("predicted_per_second"),
    }
    if status != 200:
        record["error"] = str(resp.get("error", resp))[:200]
    return record


def median_of(trials: list[dict], field: str) -> float | None:
    values = [t[field] for t in trials if t.get(field) is not None]
    return round(statistics.median(values), 1) if values else None


def run_speed(bench: Bench, lines: int, gen: int, trials: int, warmup: int) -> dict:
    for _ in range(warmup):
        bench.complete(lines, gen)
    records = [trial_record(*bench.complete(lines, gen)) for _ in range(trials)]
    ok = [r for r in records if r["status"] == 200]
    return {
        "trials": records,
        "failed": len(records) - len(ok),
        "prompt_tok_s": median_of(ok, "prompt_tok_s"),
        "gen_tok_s": median_of(ok, "gen_tok_s"),
        "prompt_tokens": median_of(ok, "prompt_tokens"),
        "predicted_n": median_of(ok, "predicted_n"),
    }


# --------------------------------------------------------------------------
# Process and GPU accounting
# --------------------------------------------------------------------------


def find_pid(pattern: str, me: int | None = None) -> int:
    """The oldest process whose command line matches pattern.

    The bench's own ancestors are skipped: the shell and `task` that launched
    it carry the pattern in their command lines, and would otherwise be the
    oldest match.
    """
    rx = re.compile(pattern)
    skip = ancestors(os.getpid() if me is None else me)
    matches = []
    for entry in PROC.iterdir():
        if not entry.name.isdigit() or int(entry.name) in skip:
            continue
        try:
            cmdline = (entry / "cmdline").read_bytes().replace(b"\0", b" ").decode()
        except OSError:
            continue
        if rx.search(cmdline):
            matches.append(int(entry.name))
    if not matches:
        raise LookupError(f"no process matches {pattern!r}")
    return min(matches, key=start_ticks)


def ancestors(pid: int) -> set[int]:
    """pid and every parent above it."""
    chain = set()
    while pid > 0 and pid not in chain:
        chain.add(pid)
        try:
            pid = int(stat_fields(pid)[1])
        except (OSError, ValueError, IndexError):
            break
    return chain


def stat_fields(pid: int) -> list[str]:
    raw = (PROC / str(pid) / "stat").read_text()
    # comm is parenthesised and may contain spaces; fields resume after ')'.
    return raw[raw.rindex(")") + 2 :].split()


def start_ticks(pid: int) -> int:
    return int(stat_fields(pid)[19])


def process_tree(root: int) -> list[int]:
    """root and all its descendants: Strata's server spawns its engine."""
    children: dict[int, list[int]] = {}
    for entry in PROC.iterdir():
        if not entry.name.isdigit():
            continue
        try:
            ppid = int(stat_fields(int(entry.name))[1])
        except (OSError, ValueError, IndexError):
            continue
        children.setdefault(ppid, []).append(int(entry.name))
    tree, todo = [], [root]
    while todo:
        pid = todo.pop()
        tree.append(pid)
        todo.extend(children.get(pid, []))
    return sorted(tree)


def status_kib(pid: int) -> dict[str, int]:
    values = {}
    for line in (PROC / str(pid) / "status").read_text().splitlines():
        key, _, rest = line.partition(":")
        if key in STATUS_FIELDS:
            values[key] = int(rest.split()[0])
    return values


def memory_of(root: int) -> dict:
    """RSS split for the process tree, in MiB.

    RssFile is page cache from mmap'd weights, which the kernel can reclaim.
    RssAnon can only go to swap. CUDA's pinned host buffers (cudaHostAlloc)
    are a shared /dev/zero mapping, so they land in RssShmem rather than
    VmPin, and they can't be reclaimed at all: that is what a game can't take
    back. VmPin and VmLck are kept for engines that pin another way.
    """
    totals = dict.fromkeys(STATUS_FIELDS, 0)
    pids = []
    for pid in process_tree(root):
        try:
            values = status_kib(pid)
        except OSError:
            continue
        pids.append(pid)
        for key, kib in values.items():
            totals[key] += kib
    return {"pids": pids, **{f"{k}_mib": round(v / 1024) for k, v in totals.items()}}


def nvidia_smi(args: list[str]) -> str:
    return subprocess.check_output(["nvidia-smi", *args], text=True, timeout=30)


def gpu_of(pids: list[int], smi=nvidia_smi) -> dict:
    """MiB the given pids hold on the GPU, plus the card's used/total."""
    apps = smi(
        ["--query-compute-apps=pid,used_memory", "--format=csv,noheader,nounits"]
    )
    held = 0
    for line in apps.splitlines():
        cols = [c.strip() for c in line.split(",")]
        if len(cols) >= 2 and cols[0].isdigit() and int(cols[0]) in pids:
            held += int(cols[1]) if cols[1].isdigit() else 0
    card = smi(
        ["--query-gpu=memory.used,memory.total", "--format=csv,noheader,nounits"]
    )
    used, total = (int(c.strip()) for c in card.splitlines()[0].split(","))
    return {"server_mib": held, "card_used_mib": used, "card_total_mib": total}


def resources(pid: int | None, smi=nvidia_smi) -> dict:
    if pid is None:
        return {}
    mem = memory_of(pid)
    try:
        gpu = gpu_of(mem["pids"], smi)
    except (OSError, subprocess.SubprocessError, ValueError) as exc:
        gpu = {"error": f"{type(exc).__name__}: {exc}"}
    mi = meminfo()
    system = {
        "available_mib": mi["MemAvailable"] // 1024,
        "shmem_mib": mi.get("Shmem", 0) // 1024,
        "swap_used_mib": (mi["SwapTotal"] - mi["SwapFree"]) // 1024,
    }
    return {"memory": mem, "gpu": gpu, "system": system}


# --------------------------------------------------------------------------
# System memory pressure
# --------------------------------------------------------------------------


def meminfo() -> dict[str, int]:
    values = {}
    for line in (PROC / "meminfo").read_text().splitlines():
        key, _, rest = line.partition(":")
        values[key] = int(rest.split()[0])
    return values


def psi_memory_total() -> dict[str, int]:
    """Cumulative µs stalled on memory: some (any task) and full (all)."""
    totals = {}
    for line in (PROC / "pressure" / "memory").read_text().splitlines():
        kind, *fields = line.split()
        totals[kind] = int(dict(f.split("=") for f in fields)["total"])
    return totals


def oom_kills() -> int:
    for line in (PROC / "vmstat").read_text().splitlines():
        key, _, value = line.partition(" ")
        if key == "oom_kill":
            return int(value)
    return 0


def pressure_sample() -> dict:
    mi = meminfo()
    return {
        "available_mib": mi["MemAvailable"] // 1024,
        "swap_used_mib": (mi["SwapTotal"] - mi["SwapFree"]) // 1024,
        "mlocked_mib": mi.get("Mlocked", 0) // 1024,
        "psi": psi_memory_total(),
        "oom_kill": oom_kills(),
    }


def summarise_pressure(samples: list[dict], elapsed: float) -> dict:
    first, last = samples[0], samples[-1]
    return {
        "elapsed_s": round(elapsed),
        "samples": len(samples),
        "available_min_mib": min(s["available_mib"] for s in samples),
        "swap_used_max_mib": max(s["swap_used_mib"] for s in samples),
        # peak over the starting point: swap the game forces out and then frees
        # still counts, where an end-minus-start delta would net it to zero.
        "swap_rise_mib": max(s["swap_used_mib"] for s in samples)
        - first["swap_used_mib"],
        "mlocked_max_mib": max(s["mlocked_mib"] for s in samples),
        "psi_some_s": round((last["psi"]["some"] - first["psi"]["some"]) / 1e6, 2),
        "psi_full_s": round(
            (last["psi"].get("full", 0) - first["psi"].get("full", 0)) / 1e6, 2
        ),
        "oom_kills": last["oom_kill"] - first["oom_kill"],
    }


# --------------------------------------------------------------------------
# Subcommands
# --------------------------------------------------------------------------


def server_pid(ns: argparse.Namespace) -> int | None:
    if ns.pid:
        return ns.pid
    if ns.process:
        return find_pid(ns.process)
    return None


def make_bench(ns: argparse.Namespace) -> Bench:
    return Bench(ns.endpoint, os.environ.get(ns.key_env) or None, ns.model, ns.timeout)


def cmd_speed(ns: argparse.Namespace) -> dict:
    bench = make_bench(ns)
    lines = bench.calibrate(ns.prompt_tokens)
    result = run_speed(bench, lines, ns.gen, ns.trials, ns.warmup)
    return {
        "prompt_target": ns.prompt_tokens,
        "gen": ns.gen,
        "chat_template_kwargs": bench.thinking,
        **result,
        **resources(server_pid(ns)),
    }


def cmd_load(ns: argparse.Namespace) -> dict:
    pid = server_pid(ns)
    if pid is None:
        raise SystemExit(
            "load needs --pid or --process to know when the server started"
        )
    hz = os.sysconf("SC_CLK_TCK")
    started = start_ticks(pid) / hz
    deadline = time.monotonic() + ns.timeout
    while True:
        try:
            status, _ = http_json(f"{ns.endpoint.rstrip('/')}/health", None, timeout=10)
        except (urllib.error.URLError, OSError):
            status = "unreachable"  # still starting: nothing listening yet
        uptime = float((PROC / "uptime").read_text().split()[0])
        if status == 200:
            return {"load_s": round(uptime - started, 1), **resources(pid)}
        if time.monotonic() > deadline:
            return {
                "load_s": None,
                "error": f"/health still {status}",
                **resources(pid),
            }
        time.sleep(1)


def post_vram(bench: Bench, reserve: int | None) -> dict:
    started = time.monotonic()
    status, resp = http_json(
        f"{bench.endpoint}/v1/vram", bench.key, {"reserve_mib": reserve}, 120
    )
    keep = ("status", "reserve_mib", "expert_cache_mib", "expert_cache_full_mib",
            "vram_free_mib", "error")  # fmt: skip
    return {
        "http": status,
        "call_ms": round((time.monotonic() - started) * 1000),
        **{k: resp[k] for k in keep if k in resp},
        # Upstream's automation rule: only 200 + "ok" ran, and only if the
        # free VRAM it reports actually reached the reserve.
        "ran": status == 200
        and resp.get("status") == "ok"
        and (reserve is None or (resp.get("vram_free_mib") or 0) >= reserve),
    }


def cmd_vram(ns: argparse.Namespace) -> dict:
    bench = make_bench(ns)
    pid = server_pid(ns)
    lines = bench.calibrate(ns.prompt_tokens)

    def state(label: str, call: dict | None) -> dict:
        speed = run_speed(bench, lines, ns.gen, ns.trials, 0)
        return {"state": label, "call": call, **speed, **resources(pid)}

    states = [state("full", None)]
    for reserve in ns.reserve_mib:
        states.append(state(f"reserve {reserve}", post_vram(bench, reserve)))
    states.append(state("restored", post_vram(bench, None)))
    result = {"states": states}

    if ns.during_decode:
        box: dict = {}

        def decode() -> None:
            box["request"] = trial_record(*bench.complete(lines, ns.during_decode_gen))

        worker = threading.Thread(target=decode)
        worker.start()
        time.sleep(ns.during_decode_delay)
        call = post_vram(bench, ns.reserve_mib[0])
        worker.join()
        restore = post_vram(bench, None)
        result["during_decode"] = {"call": call, "request": box.get("request"),
                                   "restore": restore}  # fmt: skip
    return result


def cmd_watch(ns: argparse.Namespace) -> dict:
    samples = [pressure_sample()]
    started = time.monotonic()
    print(
        f"watching memory pressure for {ns.duration}s; Ctrl-C ends early",
        file=sys.stderr,
    )
    try:
        while time.monotonic() - started < ns.duration:
            time.sleep(ns.interval)
            samples.append(pressure_sample())
    except KeyboardInterrupt:
        samples.append(pressure_sample())
    return {
        **summarise_pressure(samples, time.monotonic() - started),
        **resources(server_pid(ns)),
    }


# --------------------------------------------------------------------------
# Rendering
# --------------------------------------------------------------------------


def fmt(value: object, digits: int = 1) -> str:
    if value is None:
        return "—"
    if isinstance(value, float):
        return f"{value:.{digits}f}"
    return str(value)


def resource_cells(result: dict) -> list[str]:
    mem = result.get("memory") or {}
    gpu = result.get("gpu") or {}
    return [
        fmt(gpu.get("server_mib")),
        fmt(mem.get("RssAnon_mib")),
        fmt(mem.get("RssFile_mib")),
        fmt(mem.get("RssShmem_mib")),
        fmt((mem.get("VmPin_mib") or 0) + (mem.get("VmLck_mib") or 0) if mem else None),
        fmt((result.get("system") or {}).get("available_mib")),
    ]


RES_HEAD = (
    "VRAM MiB | anon MiB | file MiB | shmem (CUDA pinned) MiB | pin+lock MiB "
    "| system MemAvailable MiB"
)


def render(kind: str, label: str, result: dict) -> str:
    if kind == "speed":
        head = f"| run | prompt tok | prefill tok/s | gen tok/s | failed | {RES_HEAD} |"
        row = [label, fmt(result["prompt_tokens"], 0), fmt(result["prompt_tok_s"]),
               fmt(result["gen_tok_s"]), str(result["failed"]), *resource_cells(result)]  # fmt: skip
        rows = [row]
    elif kind == "load":
        head = f"| run | load s | {RES_HEAD} |"
        rows = [[label, fmt(result["load_s"]), *resource_cells(result)]]
    elif kind == "vram":
        head = f"| state | call | call ms | free MiB | gen tok/s | prefill tok/s | {RES_HEAD} |"
        rows = []
        for s in result["states"]:
            call = s["call"] or {}
            rows.append([
                s["state"],
                "—" if not call else ("ran" if call["ran"] else f"HTTP {call['http']}"),
                fmt(call.get("call_ms")), fmt(call.get("vram_free_mib")),
                fmt(s["gen_tok_s"]), fmt(s["prompt_tok_s"]), *resource_cells(s),
            ])  # fmt: skip
        out = table(head, rows)
        if "during_decode" in result:
            d = result["during_decode"]
            req = d["request"] or {}
            out += (
                f"\nshrink sent mid-decode: HTTP {d['call']['http']} "
                f"status={d['call'].get('status', '—')} ran={d['call']['ran']}; "
                f"the decoding request finished HTTP {req.get('status', '—')} "
                f"at {fmt(req.get('gen_tok_s'))} tok/s; "
                f"restore ran={d['restore']['ran']}\n"
            )
        return out
    else:
        head = ("| run | minutes | MemAvailable low MiB | swap max MiB | swap rise MiB "
                f"| PSI some s | PSI full s | OOM kills | {RES_HEAD} |")  # fmt: skip
        rows = [[label, fmt(result["elapsed_s"] / 60), fmt(result["available_min_mib"]),
                 fmt(result["swap_used_max_mib"]), fmt(result["swap_rise_mib"]),
                 fmt(result["psi_some_s"], 2), fmt(result["psi_full_s"], 2),
                 fmt(result["oom_kills"]), *resource_cells(result)]]  # fmt: skip
    return table(head, rows)


def table(head: str, rows: list[list[str]]) -> str:
    sep = "|" + "|".join(" --- " for _ in range(head.count("|") - 1)) + "|"
    return "\n".join([head, sep, *("| " + " | ".join(r) + " |" for r in rows)]) + "\n"


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)

    def common(p: argparse.ArgumentParser, http: bool = True) -> None:
        p.add_argument("--label", default="", help="row label (e.g. 'strata Q2_0')")
        p.add_argument("--json", help="also write the result as JSON here")
        p.add_argument("--pid", type=int, help="server pid; its children count too")
        p.add_argument(
            "--process", help="regex on the server's command line, instead of --pid"
        )
        if http:
            p.add_argument("--endpoint", required=True, help="server base URL, no /v1")
            p.add_argument("--model", default="", help="model name to request")
            p.add_argument("--key-env", default="LLAMA_API_KEY",
                           help="env var holding the bearer key, if the server wants one")  # fmt: skip
            p.add_argument(
                "--timeout", type=float, default=900, help="seconds per request"
            )

    sp = sub.add_parser("speed")
    common(sp)
    sp.add_argument("--prompt-tokens", type=int, default=16701)
    sp.add_argument("--gen", type=int, default=128)
    sp.add_argument("--trials", type=int, default=3)
    sp.add_argument("--warmup", type=int, default=1)

    lp = sub.add_parser("load")
    common(lp)

    vp = sub.add_parser("vram")
    common(vp)
    vp.add_argument("--reserve-mib", type=int, nargs="+", default=[6144])
    vp.add_argument("--prompt-tokens", type=int, default=2048)
    vp.add_argument("--gen", type=int, default=128)
    vp.add_argument("--trials", type=int, default=2)
    vp.add_argument("--during-decode", action="store_true",
                    help="also send the first reserve while a request is decoding")  # fmt: skip
    vp.add_argument("--during-decode-gen", type=int, default=1024)
    vp.add_argument("--during-decode-delay", type=float, default=3.0)

    wp = sub.add_parser("watch")
    common(wp, http=False)
    wp.add_argument("--duration", type=float, default=1200, help="seconds")
    wp.add_argument("--interval", type=float, default=5, help="seconds between samples")

    ns = parser.parse_args(argv)
    if ns.pid and ns.process:
        parser.error("give --pid or --process, not both")
    handler = {
        "speed": cmd_speed,
        "load": cmd_load,
        "vram": cmd_vram,
        "watch": cmd_watch,
    }
    result = {"kind": ns.cmd, "label": ns.label, **handler[ns.cmd](ns)}
    if ns.json:
        Path(ns.json).write_text(json.dumps(result, indent=2) + "\n")
    print(render(ns.cmd, ns.label or ns.cmd, result))
    return 1 if failures(result) else 0


def failures(result: dict) -> int:
    """Failed requests, VRAM calls that didn't run, or a load that never came up."""
    count = result.get("failed", 0)
    for state in result.get("states", []):
        count += state["failed"] + (
            0 if not state["call"] or state["call"]["ran"] else 1
        )
    if result.get("kind") == "load" and result.get("load_s") is None:
        count += 1
    return count


if __name__ == "__main__":
    sys.exit(main())
