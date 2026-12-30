#!/usr/bin/env python3
"""Replay the Claude dashboard instant queries with terra's exporter stopped.

Starts node_exporter with the module's flags and VictoriaMetrics at a 1s
scrape, runs the real status-line wrapper to publish metrics, checks the panel
queries, stops the exporter, and verifies the panels keep the last values while
data age keeps growing.
"""

import json
import os
import socket
import subprocess
import tempfile
import time
import urllib.parse
import urllib.request
from pathlib import Path

DASHBOARD = Path(os.environ["DASHBOARD_JSON"])
STATUSLINE = os.environ["STATUSLINE_BIN"]
NODE_EXPORTER = os.environ["NODE_EXPORTER_BIN"]
VICTORIA_METRICS = os.environ["VICTORIA_METRICS_BIN"]
JOB = "claude-usage"


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def wait_for(description, predicate, timeout=30.0):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        try:
            last = predicate()
        except (OSError, ValueError, KeyError) as exc:
            # Readiness polling can race service startup.
            last = exc
        else:
            if last:
                return last
        time.sleep(0.25)
    raise AssertionError(f"timed out waiting for {description}: {last!r}")


class Process:
    def __init__(self, root, name, argv):
        self.log_path = root / f"{name}.log"
        self.log = self.log_path.open("w")
        self.proc = subprocess.Popen(argv, stdout=self.log, stderr=subprocess.STDOUT)

    def stop(self):
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait()
        self.log.close()

    def log_text(self):
        return self.log_path.read_text()


class VictoriaMetrics(Process):
    def __init__(self, root, exporter_port):
        self.port = free_port()
        config = root / "promscrape.yaml"
        config.write_text(
            "global:\n"
            "  scrape_interval: 1s\n"
            "scrape_configs:\n"
            f"  - job_name: {JOB}\n"
            "    static_configs:\n"
            f"      - targets: ['127.0.0.1:{exporter_port}']\n"
        )
        super().__init__(
            root,
            "victoriametrics",
            [
                VICTORIA_METRICS,
                "-search.disableCache",
                "-search.latencyOffset=0s",
                "-inmemoryDataFlushInterval=1s",
                f"-storageDataPath={root / 'data'}",
                f"-httpListenAddr=127.0.0.1:{self.port}",
                f"-promscrape.config={config}",
            ],
        )

    def query(self, expr):
        url = f"http://127.0.0.1:{self.port}/api/v1/query?" + urllib.parse.urlencode(
            {"query": expr}
        )
        with urllib.request.urlopen(url, timeout=5) as response:
            body = json.load(response)
        if body.get("status") != "success":
            raise AssertionError(f"query failed for {expr!r}: {body}")
        return body["data"]["result"]

    def wait_ready(self):
        wait_for("VictoriaMetrics", lambda: self.query("1") != [])


def by_window(result):
    return {s["metric"]["window"]: float(s["value"][1]) for s in result}


def main():
    panels = {p["id"]: p for p in json.loads(DASHBOARD.read_text())["panels"]}
    gauge_expr = panels[17]["targets"][0]["expr"]
    resets_expr = panels[18]["targets"][0]["expr"]
    age_expr = panels[19]["targets"][0]["expr"]

    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp)
        textfile_dir = root / "textfile"
        textfile_dir.mkdir()
        exporter_port = free_port()
        exporter = Process(
            root,
            "node_exporter",
            [
                NODE_EXPORTER,
                "--collector.disable-defaults",
                "--collector.textfile",
                f"--collector.textfile.directory={textfile_dir}",
                f"--web.listen-address=127.0.0.1:{exporter_port}",
            ],
        )
        vm = VictoriaMetrics(root, exporter_port)
        try:
            now = int(time.time())
            payload = {
                "model": {"display_name": "Opus"},
                "workspace": {"current_dir": str(root)},
                "cost": {"total_cost_usd": 1.5},
                "context_window": {
                    "used_percentage": 12.7,
                    "context_window_size": 200000,
                    "current_usage": {"input_tokens": 1000},
                },
                "rate_limits": {
                    "five_hour": {
                        "used_percentage": 42.5,
                        "resets_at": now + 3600,
                    },
                    "seven_day": {
                        "used_percentage": 17,
                        "resets_at": now + 7 * 86400,
                    },
                },
            }
            env = os.environ.copy()
            env["CLAUDE_USAGE_DIR"] = str(textfile_dir)
            subprocess.run(
                [STATUSLINE],
                input=json.dumps(payload),
                text=True,
                capture_output=True,
                check=True,
                env=env,
                timeout=30,
            )

            vm.wait_ready()
            wait_for(
                "scraped usage",
                lambda: (
                    by_window(vm.query(gauge_expr))
                    == {"five_hour": 42.5, "seven_day": 17.0}
                ),
            )
            initial_resets = by_window(vm.query(resets_expr))
            assert set(initial_resets) == {"five_hour", "seven_day"}, initial_resets
            assert all(v > 0 for v in initial_resets.values()), initial_resets
            initial_age = vm.query(age_expr)
            assert len(initial_age) == 1, initial_age
            assert 0 <= float(initial_age[0]["value"][1]) < 60, initial_age

            exporter.stop()
            wait_for(
                "failed scrape",
                lambda: [
                    s
                    for s in vm.query(f'up{{job="{JOB}"}}')
                    if float(s["value"][1]) == 0
                ],
            )
            wait_for(
                "stale plain series",
                lambda: vm.query("claude_usage_updated_timestamp_seconds") == [],
                timeout=30,
            )
            assert by_window(vm.query(gauge_expr)) == {
                "five_hour": 42.5,
                "seven_day": 17.0,
            }, vm.log_text()
            after_resets = by_window(vm.query(resets_expr))
            assert set(after_resets) == {"five_hour", "seven_day"}, after_resets
            assert all(v > 0 for v in after_resets.values()), after_resets
            age_one = vm.query(age_expr)
            assert len(age_one) == 1, age_one
            first_age = float(age_one[0]["value"][1])
            time.sleep(2)
            age_two = vm.query(age_expr)
            assert len(age_two) == 1, age_two
            second_age = float(age_two[0]["value"][1])
            assert second_age >= first_age + 1.5, (first_age, second_age)
        finally:
            exporter.stop()
            vm.stop()


if __name__ == "__main__":
    main()
