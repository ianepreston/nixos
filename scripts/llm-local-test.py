#!/usr/bin/env python3
"""Credential lifecycle and shared prune safety checks (no model downloads).

Run with Python's stdlib. Set LLAMA_PRUNE_TEST_COMMAND to the built Darwin
operator.prunePackage's bin/llama-cpp-prune to exercise its real GNU runtime.
"""

import importlib.util
import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location(
    "serve",
    os.environ.get("LLAMA_SERVE_SOURCE", ROOT / "modules/system/_llama-cpp/serve.py"),
)
serve = importlib.util.module_from_spec(spec)
spec.loader.exec_module(serve)


class CredentialTests(unittest.TestCase):
    def test_restart_preserves_private_key(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "state/api-key"
            first = serve.local_key(path)
            self.assertGreaterEqual(len(first), 32)
            self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            self.assertEqual(serve.local_key(path), first)

    def test_insecure_or_malformed_existing_key_fails_closed(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "api-key"
            path.write_text("short")
            path.chmod(0o600)
            with self.assertRaises(RuntimeError):
                serve.local_key(path)
            self.assertEqual(path.read_text(), "short")
            path.write_text("x" * 43)
            path.chmod(0o644)
            with self.assertRaises(RuntimeError):
                serve.local_key(path)

    def test_symlink_is_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "target"
            target.write_text("unchanged")
            path = Path(directory) / "api-key"
            path.symlink_to(target)
            with self.assertRaises(OSError):
                serve.local_key(path)
            self.assertEqual(target.read_text(), "unchanged")


@unittest.skipUnless(
    os.environ.get("LLAMA_PRUNE_TEST_COMMAND"), "GNU prune runtime required"
)
class PruneTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="llama models ")
        self.addCleanup(self.directory.cleanup)
        self.cache = Path(self.directory.name)
        self.names = ["owner/coder:UD-Q4_K_XL", "owner/text:MXFP4"]
        self.routable = list(self.names)
        # llama.cpp 1.1.0 lists a UD- quant's preset entry under the tag it
        # derives from the filename; the configured name is only its
        # --hf-repo (#1221). False moves the name to an unrelated field.
        self.hf_repo_in_args = True
        # Cache-source ids the router lists beside the configured entries,
        # and what a `?reload=1` rescan leaves (None: an old server that
        # ignores the parameter).
        self.cached = []
        self.cached_after_reload = None
        self.reloads = 0
        self.paths = []
        for repo, filename in [
            ("coder", "coder-UD-Q4_K_XL.gguf"),
            ("text", "text-MXFP4.gguf"),
            ("coder", "coder-Q8_0.gguf"),
            ("unused", "unused-Q4_K_M.gguf"),
        ]:
            root = self.cache / f"models--owner--{repo}"
            (root / "refs").mkdir(parents=True, exist_ok=True)
            (root / "refs/main").write_text("current")
            path = root / "snapshots/current" / filename
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("weights")
            self.paths.append(path)
        self.live = self.paths[0]
        self.env = self.cache / "key.env"
        self.env.write_text("LLAMA_API_KEY=" + "x" * 43 + "\n")
        self.env.chmod(0o600)
        owner = self

        class Router(BaseHTTPRequestHandler):
            def do_GET(self):
                if self.headers.get("Authorization") != "Bearer " + "x" * 43:
                    self.send_error(401)
                    return
                url = urlparse(self.path)
                if url.path in ("/v1/models", "/models"):
                    if parse_qs(url.query).get("reload"):
                        owner.reloads += 1
                        if owner.cached_after_reload is not None:
                            owner.cached = owner.cached_after_reload
                    body = {
                        "data": [owner.entry(n) for n in owner.routable]
                        + [owner.cache_entry(c) for c in owner.cached]
                    }
                elif parse_qs(url.query).get("model") == [owner.listed(owner.names[0])]:
                    body = {"model_path": str(owner.live)}
                else:
                    self.send_error(400)
                    return
                self.send_response(200)
                self.end_headers()
                self.wfile.write(json.dumps(body).encode())

            def log_message(self, *_args):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Router)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.addCleanup(self.close_server)

    @staticmethod
    def listed(name):
        return name.replace(":UD-", ":")

    def entry(self, name):
        args = ["llama-server", "--alias", self.listed(name)]
        flag = "--hf-repo" if self.hf_repo_in_args else "--hf-file"
        return {
            "id": self.listed(name),
            "aliases": [],
            "status": {"args": [*args, flag, name]},
        }

    @staticmethod
    def cache_entry(name):
        return {
            "id": name,
            "aliases": [],
            "source": "cache",
            "can_remove": True,
            "status": {"args": []},
        }

    def du(self):
        out = subprocess.check_output(["du", "-sb", str(self.cache)], text=True)
        return int(out.split()[0])

    @staticmethod
    def total(result):
        match = re.search(r"free[d]? \S+ \((\d+) bytes\)", result.stdout)
        if not match:
            raise AssertionError(result.stdout + result.stderr)
        return int(match.group(1))

    def hf_layout(self):
        """Replace the flat fixture with the real layout: bytes in blobs/,
        symlinks in snapshots/, a superseded revision sharing the current
        blob (the gpt-oss case in #1222), a superseded quant, a whole
        unconfigured repo, and a configured repo left as it is."""
        for d in self.cache.glob("models--*"):
            shutil.rmtree(d)

        def repo(name, blobs, snapshots):
            root = self.cache / f"models--owner--{name}"
            (root / "blobs").mkdir(parents=True)
            (root / "refs").mkdir()
            (root / "refs/main").write_text("current")
            for blob, size in blobs.items():
                (root / "blobs" / blob).write_bytes(b"w" * size)
            for rev, files in snapshots.items():
                (root / "snapshots" / rev).mkdir(parents=True)
                for filename, blob in files.items():
                    (root / "snapshots" / rev / filename).symlink_to(
                        f"../../blobs/{blob}"
                    )
            return root

        coder = repo(
            "coder",
            {"live": 30000, "q8": 50000},
            {
                "current": {
                    "coder-UD-Q4_K_XL.gguf": "live",
                    "coder-Q8_0.gguf": "q8",
                },
                "old": {"coder-UD-Q4_K_XL.gguf": "live"},
            },
        )
        repo("text", {"t": 10000}, {"current": {"text-MXFP4.gguf": "t"}})
        repo("unused", {"u": 70000}, {"current": {"unused-Q4_K_M.gguf": "u"}})
        self.live = coder / "snapshots/current/coder-UD-Q4_K_XL.gguf"
        return coder

    def close_server(self):
        self.server.shutdown()
        self.thread.join()
        self.server.server_close()

    def prune(self, apply=False):
        return subprocess.run(
            [
                os.environ["LLAMA_PRUNE_TEST_COMMAND"],
                str(self.cache),
                str(self.server.server_port),
                str(self.env),
                str(apply).lower(),
                *self.names,
            ],
            check=False,
            capture_output=True,
            text=True,
        )

    def test_dry_run_and_apply_keep_idle_configured_model(self):
        result = self.prune()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(all(p.exists() for p in self.paths))
        result = self.prune(apply=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(self.paths[0].exists())
        self.assertTrue(self.paths[1].exists())
        self.assertFalse(self.paths[2].exists())
        self.assertFalse(self.paths[3].exists())

    def test_missing_configured_model_refuses_deletion(self):
        self.routable.pop()
        self.assertNotEqual(self.prune(apply=True).returncode, 0)
        self.assertTrue(all(p.exists() for p in self.paths))

    def test_ud_name_listed_under_derived_tag_is_matched(self):
        result = self.prune()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(
            "owner/coder:UD-Q4_K_XL (listed as owner/coder:Q4_K_XL)", result.stdout
        )

    def test_name_outside_id_alias_or_hf_repo_refuses_deletion(self):
        # The pre-#1221 guard grepped the whole document for the quoted
        # name and passed on this.
        self.hf_repo_in_args = False
        result = self.prune(apply=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("'owner/coder:UD-Q4_K_XL' is not in", result.stdout)
        self.assertTrue(all(p.exists() for p in self.paths))

    def test_freed_total_is_what_the_cache_shrinks_by(self):
        coder = self.hf_layout()
        before = self.du()
        dry = self.prune()
        self.assertEqual(dry.returncode, 0, dry.stdout + dry.stderr)
        self.assertEqual(self.du(), before)
        # The dry run plans the GC: the superseded quant's blob is listed,
        # the blob the stale revision shares with the current one is not.
        self.assertIn("orphan blob models--owner--coder/blobs/q8", dry.stdout)
        self.assertNotIn("blobs/live", dry.stdout)

        applied = self.prune(apply=True)
        self.assertEqual(applied.returncode, 0, applied.stdout + applied.stderr)
        shrink = before - self.du()
        self.assertEqual(self.total(dry), shrink, dry.stdout)
        self.assertEqual(self.total(applied), shrink, applied.stdout)
        # About 50 kB of q8 plus 70 kB of the unused repo, never the
        # shared 30 kB blob (once per entry, as before #1222).
        self.assertLess(shrink, 130000)
        self.assertTrue((coder / "blobs/live").exists())
        self.assertTrue(self.live.exists())
        self.assertFalse((coder / "snapshots/old").exists())
        self.assertFalse((coder / "blobs/q8").exists())
        self.assertFalse((self.cache / "models--owner--unused").exists())

    def test_apply_reloads_the_router_listing(self):
        self.cached = ["owner/coder:Q8_0", "owner/unused:Q4_K_M"]
        self.cached_after_reload = []
        dry = self.prune()
        self.assertEqual(dry.returncode, 0, dry.stdout + dry.stderr)
        self.assertEqual(self.reloads, 0)
        result = self.prune(apply=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.reloads, 1)
        self.assertIn("router dropped owner/coder:Q8_0", result.stdout)
        self.assertIn("router dropped owner/unused:Q4_K_M", result.stdout)
        self.assertNotIn("still lists", result.stdout)

    def test_listing_the_reload_did_not_clear_gets_the_restart_note(self):
        # An unrelated cache entry whose files are still there is not stale.
        self.cached = ["owner/coder:Q8_0", "owner/text:MXFP4"]
        result = self.prune(apply=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.reloads, 1)
        self.assertIn("still lists pruned cache entries", result.stdout)
        note = result.stdout.split("still lists", 1)[1]
        self.assertIn("      owner/coder:Q8_0", note)
        self.assertNotIn("owner/text:MXFP4", note)

    def test_live_path_in_obsolete_snapshot_refuses_deletion(self):
        self.live = self.paths[0].parent.parent / "old/coder-UD-Q4_K_XL.gguf"
        self.live.parent.mkdir()
        self.live.write_text("live old weights")
        self.assertNotEqual(self.prune(apply=True).returncode, 0)
        self.assertTrue(self.live.exists())
        self.assertTrue(all(p.exists() for p in self.paths))


if __name__ == "__main__":
    unittest.main()
