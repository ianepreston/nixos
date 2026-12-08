"""Offline contract tests for paperless-lookup.py against a stub API.

    python paperless-lookup-test.py <path/to/paperless-lookup.py>

Covers the exit-code contract, the bounded excerpt, name resolution, and the
two transport guarantees: only GET is ever sent, and a redirect is refused
without following it (so the token never reaches the redirect target).
"""

import http.server
import json
import os
import subprocess
import sys
import tempfile
import threading
import urllib.parse

SCRIPT = sys.argv[1]
TOKEN = "test-token"

DOC = {
    "id": 7,
    "title": "Water heater warranty",
    "created": "2026-01-02",
    "correspondent": 3,
    "document_type": 4,
    "tags": [5, 6],
    "page_count": 2,
    "original_file_name": "warranty.pdf",
    "archive_serial_number": None,
    "added": "2026-01-02T10:00:00Z",
    "notes": [{"created": "2026-01-03", "note": "kept in drawer"}],
    "content": "A" * 50 + "warranty term ten years" + "B" * 50,
}
HIT = {
    "score": 1.5,
    "highlights": 'the <span class="match">warranty</span> &amp; term',
    "note_highlights": "",
}

requests = []


class Stub(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, status, body=None, headers=None):
        self.send_response(status)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        if body is not None:
            self.wfile.write(json.dumps(body).encode())

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        q = dict(urllib.parse.parse_qsl(url.query))
        requests.append(("GET", url.path, q, self.headers.get("Authorization")))
        if url.path.startswith("/redirect"):
            return self.reply(302, headers={"Location": "/elsewhere/?secret=1"})
        if url.path.startswith("/elsewhere"):
            return self.reply(200, {"results": []})
        if self.headers.get("Authorization") != f"Token {TOKEN}":
            return self.reply(401, {"detail": "Invalid token."})
        if url.path.startswith("/boom"):
            return self.reply(500, {"detail": "kaput"})
        if url.path == "/api/documents/":
            if q.get("query") == "nothing":
                return self.reply(200, {"count": 0, "results": []})
            return self.reply(
                200, {"count": 1, "results": [{**DOC, "__search_hit__": HIT}]}
            )
        if url.path == "/api/documents/7/":
            return self.reply(200, DOC)
        if url.path == "/api/documents/8/":
            return self.reply(404, {"detail": "No Document matches the given query."})
        if url.path == "/api/tags/":
            if "name__iexact" in q:
                found = q["name__iexact"] == "house"
                return self.reply(
                    200, {"results": [{"id": 5, "name": "house"}] if found else []}
                )
            return self.reply(200, {"results": [{"id": 5, "name": "house"}]})
        if url.path == "/api/correspondents/":
            return self.reply(403, {"detail": "nope"})
        if url.path == "/api/document_types/":
            return self.reply(200, {"results": [{"id": 4, "name": "Warranty"}]})
        return self.reply(404, {"detail": "no route"})

    def other(self):
        requests.append((self.command, self.path, {}, None))
        self.reply(405)

    do_POST = do_PUT = do_PATCH = do_DELETE = other


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Stub)
threading.Thread(target=server.serve_forever, daemon=True).start()
BASE = f"http://127.0.0.1:{server.server_port}"

tmp = tempfile.mkdtemp()
token_file = os.path.join(tmp, "token")
with open(token_file, "w") as f:
    f.write(TOKEN + "\n")

failures = []


def run(*args, url=BASE, token=token_file):
    env = {"PATH": os.environ.get("PATH", ""), "PAPERLESS_LOOKUP_URL": url}
    if token is not None:
        env["PAPERLESS_LOOKUP_TOKEN_FILE"] = token
    p = subprocess.run(
        [sys.executable, "-I", SCRIPT, *args],
        env=env,
        check=False,
        capture_output=True,
        text=True,
        timeout=60,
    )
    out = json.loads(p.stdout) if p.stdout.strip() else None
    err = json.loads(p.stderr) if p.stderr.strip().startswith("{") else p.stderr
    return p.returncode, out, err


def check(name, cond, detail=""):
    print(("ok   " if cond else "FAIL ") + name)
    if not cond:
        failures.append(f"{name}: {detail}")


rc, out, err = run("search", "warranty", "--tag", "house")
r = out["results"][0] if out else {}
check("search exits 0", rc == 0, (rc, err))
check("search excerpt stripped", r.get("excerpt") == "the warranty & term", r)
check("search url", r.get("url") == f"{BASE}/documents/7/details", r)
check("tag resolved to name", r.get("tags") == ["house", 6], r)
check("type resolved to name", r.get("document_type") == "Warranty", r)
check("hidden correspondent stays an ID", r.get("correspondent") == 3, r)
check(
    "tag filter sent as ID",
    any(q.get("tags__id__all") == "5" for _, p, q, _ in requests),
    requests,
)

rc, out, err = run("search", "nothing")
check(
    "zero matches exits 0",
    rc == 0 and out["count"] == 0 and out["results"] == [],
    (rc, out),
)

rc, out, err = run("search", "warranty", "--tag", "nope")
check(
    "unknown tag is zero matches",
    rc == 0 and out["count"] == 0 and "note" in out,
    (rc, out),
)

rc, out, err = run("get", "7", "--start", "50", "--max-chars", "23")
check("get exits 0", rc == 0, (rc, err))
check("get excerpt bounded", out and out["excerpt"] == "warranty term ten years", out)
check(
    "get reports truncation",
    out and out["truncated"] and out["content_chars"] == 123,
    out,
)
check(
    "get notes",
    out and out["notes"] == [{"created": "2026-01-03", "note": "kept in drawer"}],
    out,
)

rc, out, err = run("get", "8")
check("not found exits 5", rc == 5 and err.get("error") == "not_found", (rc, err))

bad = os.path.join(tmp, "bad")
with open(bad, "w") as f:
    f.write("wrong")
rc, out, err = run("search", "x", token=bad)
check("bad token exits 3", rc == 3 and err.get("status") == 401, (rc, err))

requests.clear()
rc, out, err = run("search", "x", url=BASE + "/redirect")
check("redirect exits 3", rc == 3 and err.get("error") == "redirected", (rc, err))
check(
    "redirect not followed",
    not any(p.startswith("/elsewhere") for _, p, _, _ in requests),
    requests,
)
check("redirect target query dropped", "secret" not in json.dumps(err), err)

rc, out, err = run("search", "x", url=BASE + "/boom")
check("5xx exits 4", rc == 4 and err.get("status") == 500, (rc, err))

rc, out, err = run("search", "x", url="http://127.0.0.1:1")
check("unreachable exits 4", rc == 4 and err.get("error") == "unreachable", (rc, err))

rc, out, err = run("search", "x", token=os.path.join(tmp, "missing"))
check("missing token file exits 6", rc == 6, (rc, err))

rc, out, err = run("search", "x", url="")
check("missing URL exits 6", rc == 6, (rc, err))

rc, out, err = run("search", "x", "--limit", "26")
check("limit over max exits 2", rc == 2, rc)

check("only GET ever sent", all(m == "GET" for m, *_ in requests), requests)

server.shutdown()
if failures:
    print("\n".join(failures), file=sys.stderr)
    sys.exit(1)
