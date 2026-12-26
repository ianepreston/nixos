"""Offline contract tests for paperless-lookup.py against a stub API.

    python paperless-lookup-test.py <path/to/paperless-lookup.py>

Covers the exit-code contract, the bounded excerpt, name resolution, the chat
answer/reference parser, the zero-result ask hint, and the transport
guarantees: the only non-GET request is POST to the hard-coded chat path, and
a redirect is refused without following it (so the token never reaches the
redirect target).
"""

import ast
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

    def reply(
        self, status, body=None, headers=None, content_type="application/json", raw=None
    ):
        self.send_response(status)
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.send_header("Content-Type", content_type)
        self.end_headers()
        if raw is not None:
            self.wfile.write(raw.encode())
        elif body is not None:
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

    def do_POST(self):
        url = urllib.parse.urlparse(self.path)
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length else b""
        try:
            body = json.loads(raw) if raw else {}
        except json.JSONDecodeError:
            body = {"_invalid": raw.decode("utf-8", errors="replace")}
        requests.append(("POST", url.path, body, self.headers.get("Authorization")))
        if url.path.startswith("/redirect"):
            return self.reply(302, headers={"Location": "/elsewhere/?secret=1"})
        if url.path.startswith("/elsewhere"):
            return self.reply(200, {"ok": True})
        if self.headers.get("Authorization") != f"Token {TOKEN}":
            return self.reply(401, {"detail": "Invalid token."})
        if url.path != "/api/documents/chat/":
            return self.reply(405)
        q = body.get("q")
        if q == "redirect":
            return self.reply(302, headers={"Location": "/elsewhere/?secret=1"})
        if q == "terra off":
            return self.reply(503, {"detail": "chat backend unavailable"})
        if q == "backend down":
            return self.reply(
                200,
                raw="Sorry, something went wrong while generating a response.",
                content_type="text/event-stream",
            )
        if q == "backend mid-answer":
            return self.reply(
                200,
                raw="The inverter is covered for "
                "Sorry, something went wrong while generating a response.",
                content_type="text/event-stream",
            )
        if q == "no answer":
            return self.reply(
                200,
                raw="Sorry, I couldn't find any content to answer your question.",
                content_type="text/event-stream",
            )
        if q == "forbidden":
            return self.reply(403, {"detail": "nope"})
        if q == "no trailer":
            return self.reply(
                200,
                raw="Plain answer without metadata.",
                content_type="text/event-stream",
            )
        if q == "bad trailer":
            return self.reply(
                200,
                raw="Broken __PAPERLESS_CHAT_METADATA__{not json",
                content_type="text/event-stream",
            )
        if q == "empty answer":
            return self.reply(
                200,
                raw='__PAPERLESS_CHAT_METADATA__{"references":[]}',
                content_type="text/event-stream",
            )
        doc_id = body.get("document_id")
        if doc_id == 999:
            return self.reply(400, raw="Document not found", content_type="text/plain")
        if doc_id == 998:
            return self.reply(403, {"detail": "not authorized"})
        if doc_id is not None:
            refs = [{"id": doc_id, "title": f"Document {doc_id}"}]
            answer = f"Answer from document {doc_id}."
        else:
            refs = [
                {"id": 7, "title": "Water heater warranty"},
                {"id": 34, "title": "Installation warranty"},
            ]
            answer = "The inverter has a 25-year warranty."
        payload = (
            answer + "__PAPERLESS_CHAT_METADATA__" + json.dumps({"references": refs})
        )
        return self.reply(200, raw=payload, content_type="text/event-stream")

    def other(self):
        requests.append((self.command, self.path, {}, None))
        self.reply(405)

    do_PUT = do_PATCH = do_DELETE = other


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

rc, out, err = run("ask", "how long is the inverter covered if it fails?")
check("ask exits 0", rc == 0, (rc, err))
check(
    "ask output shape",
    out
    and out.get("question") == "how long is the inverter covered if it fails?"
    and out.get("document_id") is None,
    out,
)
check(
    "ask answer text",
    out and out["answer"] == "The inverter has a 25-year warranty.",
    out,
)
check(
    "ask references with urls",
    out
    and out["references"]
    == [
        {
            "id": 7,
            "title": "Water heater warranty",
            "url": f"{BASE}/documents/7/details",
        },
        {
            "id": 34,
            "title": "Installation warranty",
            "url": f"{BASE}/documents/34/details",
        },
    ],
    out,
)
check(
    "ask note marks answer LLM-written and references retrieved",
    out and "LLM-written" in out["note"] and "not necessarily cited" in out["note"],
    out,
)
check("ask valid trailer has no warning", out and "warning" not in out, out)
chat_body = next(
    body
    for method, path, body, _ in reversed(requests)
    if method == "POST" and path == "/api/documents/chat/"
)
check(
    "ask sends q and null document_id",
    chat_body
    == {"q": "how long is the inverter covered if it fails?", "document_id": None},
    chat_body,
)

rc, out, err = run("ask", "what does the warranty exclude?", "--doc", "34")
check("ask --doc exits 0", rc == 0, (rc, err))
check("ask --doc echoes document_id", out and out["document_id"] == 34, out)
check(
    "ask --doc references only that document",
    out and [r["id"] for r in out["references"]] == [34],
    out,
)
chat_body = next(
    body
    for method, path, body, _ in reversed(requests)
    if method == "POST" and path == "/api/documents/chat/"
)
check(
    "ask --doc sends document_id",
    chat_body == {"q": "what does the warranty exclude?", "document_id": 34},
    chat_body,
)

rc, out, err = run("ask", "no trailer")
check(
    "ask missing trailer keeps answer and flags",
    rc == 0
    and out
    and out["answer"] == "Plain answer without metadata."
    and out["references"] == []
    and out.get("warning"),
    (rc, out, err),
)

rc, out, err = run("ask", "bad trailer")
check(
    "ask malformed trailer keeps text and flags",
    rc == 0
    and out
    and out["answer"] == "Broken"
    and out["references"] == []
    and out.get("warning"),
    (rc, out, err),
)

rc, out, err = run("ask", "empty answer")
check(
    "ask empty answer exits 0",
    rc == 0
    and out
    and out["answer"] == ""
    and out["references"] == []
    and "warning" not in out,
    (rc, out, err),
)

rc, out, err = run("ask", "terra off")
check(
    "chat 503 exits 4",
    rc == 4 and err.get("error") == "server" and err.get("status") == 503,
    (rc, err),
)

rc, out, err = run("ask", "backend down")
check(
    "chat backend apology exits 4",
    rc == 4
    and err.get("error") == "server"
    and "chat backend" in err.get("detail", ""),
    (rc, err),
)

rc, out, err = run("ask", "backend mid-answer")
check(
    "mid-answer backend apology exits 4",
    rc == 4
    and err.get("error") == "server"
    and "chat backend" in err.get("detail", ""),
    (rc, err),
)

rc, out, err = run("ask", "no answer")
check(
    "trailer-less no-answer prose passes through",
    rc == 0
    and out
    and out["answer"] == "Sorry, I couldn't find any content to answer your question."
    and out["references"] == []
    and out.get("warning"),
    (rc, out, err),
)

rc, out, err = run("ask", "what does the warranty exclude?", "--doc", "999")
check(
    "ask --doc unknown exits 5",
    rc == 5
    and err.get("error") == "not_found"
    and err.get("status") == 400
    and "Document not found" in err.get("detail", ""),
    (rc, err),
)

rc, out, err = run("ask", "what does the warranty exclude?", "--doc", "998")
check(
    "ask --doc unshared exits 3",
    rc == 3 and err.get("error") == "auth" and err.get("status") == 403,
    (rc, err),
)

rc, out, err = run("ask", "forbidden")
check(
    "chat 403 exits 3",
    rc == 3 and err.get("error") == "auth" and err.get("status") == 403,
    (rc, err),
)

rc, out, err = run("ask", "redirect")
check(
    "chat redirect exits 3",
    rc == 3 and err.get("error") == "redirected",
    (rc, err),
)
check(
    "chat redirect not followed",
    not any(p.startswith("/elsewhere") for _, p, _, _ in requests),
    requests,
)
check("chat redirect target query dropped", "secret" not in json.dumps(err), err)

rc, out, err = run("ask", "x", "--doc", "0")
check("ask --doc zero exits 2", rc == 2, (rc, out, err))
rc, out, err = run("ask", "")
check("ask empty question exits 2", rc == 2, (rc, out, err))
rc, out, err = run("ask", "x" * 4001)
check("ask overlong question exits 2", rc == 2, (rc, out, err))

rc, out, err = run("search", "nothing")
check(
    "zero-count search hints ask",
    rc == 0 and out and "hint" in out and "ask" in out["hint"],
    out,
)
rc, out, err = run("search", "warranty", "--tag", "nope")
check(
    "unknown-filter zero search also hints ask",
    rc == 0 and out and "hint" in out,
    out,
)
rc, out, err = run("search", "warranty")
check("nonzero search has no hint", rc == 0 and out and "hint" not in out, out)

help_proc = subprocess.run(
    [sys.executable, "-I", SCRIPT, "ask", "--help"],
    env={"PATH": os.environ.get("PATH", "")},
    check=False,
    capture_output=True,
    text=True,
    timeout=60,
)
help_text = help_proc.stdout + help_proc.stderr
check(
    "ask --help warns answer is LLM-written and untrusted",
    help_proc.returncode == 0
    and "LLM-written" in help_text
    and "untrusted" in help_text
    and "get <id>" in help_text,
    (help_proc.returncode, help_text),
)

non_get = [(m, p) for m, p, *_ in requests if m != "GET"]
check(
    "only non-GET is POST to the chat path",
    bool(non_get)
    and all(m == "POST" and p == "/api/documents/chat/" for m, p in non_get),
    requests,
)


def check_post_guard():
    with open(SCRIPT, encoding="utf-8") as f:
        source = f.read()
    tree = ast.parse(source)
    parents = {}
    for node in ast.walk(tree):
        for child in ast.iter_child_nodes(node):
            parents[child] = node

    def enclosing_func(node):
        node = parents.get(node)
        while node is not None and not isinstance(
            node, (ast.FunctionDef, ast.AsyncFunctionDef)
        ):
            node = parents.get(node)
        return node

    chat_path = None
    for node in tree.body:
        if isinstance(node, ast.Assign):
            for target in node.targets:
                if (
                    isinstance(target, ast.Name)
                    and target.id == "CHAT_PATH"
                    and isinstance(node.value, ast.Constant)
                ):
                    chat_path = node.value.value
    check(
        "CHAT_PATH is the chat endpoint",
        chat_path == "/api/documents/chat/",
        chat_path,
    )

    post_strings = [
        node.value
        for node in ast.walk(tree)
        if isinstance(node, ast.Constant) and node.value == "POST"
    ]
    check("only one POST method literal", len(post_strings) == 1, post_strings)

    request_calls = []
    for node in ast.walk(tree):
        if (
            isinstance(node, ast.Call)
            and ast.unparse(node.func) == "urllib.request.Request"
        ):
            method = None
            has_data = False
            for kwarg in node.keywords:
                if kwarg.arg == "method" and isinstance(kwarg.value, ast.Constant):
                    method = kwarg.value.value
                if kwarg.arg == "data":
                    has_data = True
            fn = enclosing_func(node)
            request_calls.append((method, has_data, fn.name if fn else None))
    non_get_requests = [call for call in request_calls if call[0] != "GET" or call[1]]
    check(
        "the only POST is inside Client.post_json",
        non_get_requests == [("POST", True, "post_json")],
        request_calls,
    )

    post_defs = [
        node
        for node in ast.walk(tree)
        if isinstance(node, ast.FunctionDef) and node.name == "post_json"
    ]
    check("one post_json definition", len(post_defs) == 1, len(post_defs))
    if post_defs:
        post_def = post_defs[0]
        arg_names = [a.arg for a in post_def.args.args]
        uses_chat_path = any(
            isinstance(n, ast.Name) and n.id == "CHAT_PATH" for n in ast.walk(post_def)
        )
        check(
            "post_json takes no path argument and uses CHAT_PATH",
            arg_names == ["self", "body"]
            and not post_def.args.vararg
            and not post_def.args.kwarg
            and uses_chat_path,
            arg_names,
        )

    post_calls = []
    for node in ast.walk(tree):
        if (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Attribute)
            and node.func.attr == "post_json"
        ):
            fn = enclosing_func(node)
            post_calls.append(fn.name if fn else None)
    check(
        "post_json is called only from cmd_ask",
        bool(post_calls) and set(post_calls) == {"cmd_ask"},
        post_calls,
    )

    check(
        "no direct urlopen call",
        not any(
            isinstance(node, ast.Call)
            and ast.unparse(node.func) == "urllib.request.urlopen"
            for node in ast.walk(tree)
        ),
        "urllib.request.urlopen",
    )


check_post_guard()

server.shutdown()
if failures:
    print("\n".join(failures), file=sys.stderr)
    sys.exit(1)
