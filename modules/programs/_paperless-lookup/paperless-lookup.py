"""Read-only Paperless-ngx document lookup for agent sessions (#1045).

    paperless-lookup search TEXT [--tag NAME] [--type NAME] [--limit N]
    paperless-lookup get ID [--start N] [--max-chars N]

Prints one JSON object on stdout. Search returns a few hits with a
highlighted OCR excerpt each; get returns one document's metadata and a
bounded slice of its OCR text. Both carry the document's stable ID and the
web URL to cite.

Read-only by construction: the only request this script can make is a GET.
The token's Paperless permissions are the second layer, not the first.

Configuration comes from the environment (the Nix wrapper sets defaults):
PAPERLESS_LOOKUP_URL is the instance base URL, PAPERLESS_LOOKUP_TOKEN_FILE a
file holding the API token. The token is never taken from argv or the
environment, so it stays out of process listings and shell history.

Exit codes keep "nothing matched" apart from "could not ask":

    0  success, including zero matches (`"count": 0`, empty `results`)
    2  usage error
    3  authentication or permission failure (401/403, or a redirect,
       which means something other than the API answered)
    4  unreachable: DNS, connect, TLS, timeout, or a 5xx
    5  document not found, or not visible to this token (Paperless answers
       404 for both)
    6  local configuration missing or unreadable

Failures print a JSON object with an `error` field on stderr.
"""

import argparse
import html
import json
import os
import re
import sys
import urllib.error
import urllib.parse
import urllib.request
from typing import ClassVar

TIMEOUT_S = 30
SEARCH_LIMIT_DEFAULT = 5
SEARCH_LIMIT_MAX = 25
EXCERPT_CHARS_DEFAULT = 2000
EXCERPT_CHARS_MAX = 20000

EXIT_AUTH = 3
EXIT_UNREACHABLE = 4
EXIT_NOT_FOUND = 5
EXIT_CONFIG = 6

LIST_FIELDS = (
    "id,title,created,correspondent,document_type,tags,page_count,original_file_name"
)


class LookupError_(Exception):
    def __init__(self, code, kind, detail, status=None):
        super().__init__(detail)
        self.code = code
        self.kind = kind
        self.detail = detail
        self.status = status


class NoRedirect(urllib.request.HTTPRedirectHandler):
    # A redirect means a login page or proxy answered instead of the API.
    # Following it would also carry the token to wherever it points.
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def fail(err):
    out = {"error": err.kind, "detail": err.detail}
    if err.status is not None:
        out["status"] = err.status
    print(json.dumps(out), file=sys.stderr)
    sys.exit(err.code)


def load_config():
    base = os.environ.get("PAPERLESS_LOOKUP_URL", "").rstrip("/")
    token_file = os.environ.get("PAPERLESS_LOOKUP_TOKEN_FILE", "")
    if not base.startswith(("https://", "http://")):
        raise LookupError_(
            EXIT_CONFIG, "config", "PAPERLESS_LOOKUP_URL is unset or not a URL"
        )
    if not token_file:
        raise LookupError_(
            EXIT_CONFIG, "config", "PAPERLESS_LOOKUP_TOKEN_FILE is unset"
        )
    try:
        with open(token_file, encoding="utf-8") as f:
            token = f.read().strip()
    except OSError as e:
        raise LookupError_(
            EXIT_CONFIG, "config", f"cannot read token file: {e.strerror}"
        ) from None
    if not token:
        raise LookupError_(EXIT_CONFIG, "config", "token file is empty")
    return base, token


class Client:
    def __init__(self, base, token):
        self.base = base
        self.token = token
        self.opener = urllib.request.build_opener(NoRedirect)

    def get(self, path, params=None):
        url = f"{self.base}{path}"
        if params:
            url += "?" + urllib.parse.urlencode(params)
        req = urllib.request.Request(url, method="GET")
        req.add_unredirected_header("Authorization", f"Token {self.token}")
        req.add_header("Accept", "application/json")
        try:
            with self.opener.open(req, timeout=TIMEOUT_S) as resp:
                return json.load(resp)
        except urllib.error.HTTPError as e:
            raise http_error(e) from None
        except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
            reason = getattr(e, "reason", e)
            raise LookupError_(
                EXIT_UNREACHABLE, "unreachable", f"{self.base}: {reason}"
            ) from None
        except json.JSONDecodeError:
            raise LookupError_(
                EXIT_UNREACHABLE, "bad_response", f"{url}: response is not JSON"
            ) from None


def http_error(e):
    status = e.code
    try:
        body = json.loads(e.read() or b"{}")
        detail = body.get("detail") if isinstance(body, dict) else None
    except (json.JSONDecodeError, OSError):
        detail = None
    if 300 <= status < 400:
        # Drop the query string: it carries the search text.
        where = e.headers.get("Location", "?").split("?", 1)[0]
        return LookupError_(
            EXIT_AUTH, "redirected", f"redirected to {where}; not the API", status
        )
    if status in (401, 403):
        return LookupError_(EXIT_AUTH, "auth", detail or "not authorized", status)
    if status == 404:
        return LookupError_(
            EXIT_NOT_FOUND,
            "not_found",
            detail or "not found, or not visible to this token",
            status,
        )
    if status >= 500:
        return LookupError_(
            EXIT_UNREACHABLE, "server", detail or "server error", status
        )
    return LookupError_(EXIT_UNREACHABLE, "http", detail or f"HTTP {status}", status)


def strip_highlight(text):
    # Search highlights are HTML: <span class="match"> around hits.
    if not text:
        return ""
    text = re.sub(r"<[^>]+>", "", text)
    return re.sub(r"\s+", " ", html.unescape(text)).strip()


class Names:
    """Resolve tag, correspondent and type IDs to names, best effort.

    A token can see a document without seeing the objects it points at;
    those stay as IDs rather than failing the lookup.
    """

    ENDPOINTS: ClassVar[dict[str, str]] = {
        "tags": "/api/tags/",
        "correspondents": "/api/correspondents/",
        "document_types": "/api/document_types/",
    }

    def __init__(self, client):
        self.client = client
        self.cache = {k: {} for k in self.ENDPOINTS}

    def load(self, kind, ids):
        want = sorted({i for i in ids if i is not None} - set(self.cache[kind]))
        if not want:
            return
        try:
            page = self.client.get(
                self.ENDPOINTS[kind],
                {"id__in": ",".join(map(str, want)), "page_size": len(want)},
            )
        except LookupError_ as e:
            if e.code in (EXIT_AUTH, EXIT_NOT_FOUND):
                return
            raise
        for obj in page.get("results", []):
            self.cache[kind][obj["id"]] = obj.get("name")

    def name(self, kind, obj_id):
        if obj_id is None:
            return None
        return self.cache[kind].get(obj_id, obj_id)


def resolve_filter(client, kind, name):
    """Map a tag or type name to its ID; None if this token cannot see it."""
    page = client.get(Names.ENDPOINTS[kind], {"name__iexact": name})
    results = page.get("results", [])
    return results[0]["id"] if results else None


def urls(base, doc_id):
    return {
        "url": f"{base}/documents/{doc_id}/details",
        "original_url": f"{base}/api/documents/{doc_id}/download/?original=true",
    }


def summary(base, names, doc):
    return {
        "id": doc["id"],
        "title": doc.get("title"),
        **urls(base, doc["id"]),
        "created": doc.get("created"),
        "correspondent": names.name("correspondents", doc.get("correspondent")),
        "document_type": names.name("document_types", doc.get("document_type")),
        "tags": [names.name("tags", t) for t in doc.get("tags") or []],
        "page_count": doc.get("page_count"),
        "original_file_name": doc.get("original_file_name"),
    }


def preload(names, docs):
    names.load("tags", [t for d in docs for t in d.get("tags") or []])
    names.load("correspondents", [d.get("correspondent") for d in docs])
    names.load("document_types", [d.get("document_type") for d in docs])


def cmd_search(client, args):
    params = {
        "query": args.text,
        "page_size": args.limit,
        "fields": LIST_FIELDS + ",__search_hit__",
    }
    out = {"query": args.text, "filters": {}}
    for kind, value, param in (
        ("tags", args.tag, "tags__id__all"),
        ("document_types", args.type, "document_type__id"),
    ):
        if value is None:
            continue
        obj_id = resolve_filter(client, kind, value)
        out["filters"][kind] = value
        if obj_id is None:
            # An unknown filter value matches nothing; say why.
            out.update(count=0, results=[], note=f"no {kind} named {value!r}")
            return out
        params[param] = obj_id

    page = client.get("/api/documents/", params)
    docs = page.get("results", [])
    names = Names(client)
    preload(names, docs)
    results = []
    for doc in docs:
        hit = doc.get("__search_hit__") or {}
        results.append(
            {
                **summary(client.base, names, doc),
                "excerpt": strip_highlight(hit.get("highlights")),
                "note_excerpt": strip_highlight(hit.get("note_highlights")) or None,
                "score": hit.get("score"),
            }
        )
    out.update(count=page.get("count", len(results)), results=results)
    return out


def cmd_get(client, args):
    doc = client.get(f"/api/documents/{args.id}/")
    names = Names(client)
    preload(names, [doc])
    content = doc.get("content") or ""
    start = min(args.start, len(content))
    end = min(start + args.max_chars, len(content))
    notes = [
        {"created": n.get("created"), "note": n.get("note")}
        for n in doc.get("notes") or []
    ]
    return {
        **summary(client.base, names, doc),
        "archive_serial_number": doc.get("archive_serial_number"),
        "added": doc.get("added"),
        "notes": notes,
        "content_chars": len(content),
        "excerpt_start": start,
        "excerpt_end": end,
        "truncated": start > 0 or end < len(content),
        "excerpt": content[start:end],
    }


def bounded(lo, hi):
    def parse(value):
        n = int(value)
        if not lo <= n <= hi:
            raise argparse.ArgumentTypeError(f"must be between {lo} and {hi}")
        return n

    return parse


def parser():
    p = argparse.ArgumentParser(
        prog="paperless-lookup",
        description="Read-only Paperless-ngx document lookup. Prints JSON.",
    )
    sub = p.add_subparsers(dest="command", required=True)

    s = sub.add_parser("search", help="full-text search with excerpts")
    s.add_argument("text", help="search text (Paperless full-text syntax)")
    s.add_argument("--tag", help="only documents carrying this tag (by name)")
    s.add_argument("--type", help="only documents of this document type (by name)")
    s.add_argument(
        "--limit",
        type=bounded(1, SEARCH_LIMIT_MAX),
        default=SEARCH_LIMIT_DEFAULT,
        help=f"results to return (default {SEARCH_LIMIT_DEFAULT}, max {SEARCH_LIMIT_MAX})",
    )

    g = sub.add_parser("get", help="one document's metadata and an OCR excerpt")
    g.add_argument("id", type=bounded(1, 2**31 - 1), help="document ID")
    g.add_argument(
        "--start", type=bounded(0, 2**31 - 1), default=0, help="excerpt offset (chars)"
    )
    g.add_argument(
        "--max-chars",
        type=bounded(1, EXCERPT_CHARS_MAX),
        default=EXCERPT_CHARS_DEFAULT,
        help=f"excerpt length (default {EXCERPT_CHARS_DEFAULT}, max {EXCERPT_CHARS_MAX})",
    )
    return p


def main():
    args = parser().parse_args()
    try:
        client = Client(*load_config())
        result = (
            cmd_search(client, args)
            if args.command == "search"
            else cmd_get(client, args)
        )
    except LookupError_ as e:
        fail(e)
    json.dump(result, sys.stdout, indent=2, ensure_ascii=False)
    sys.stdout.write("\n")


if __name__ == "__main__":
    main()
