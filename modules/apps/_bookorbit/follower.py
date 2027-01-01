"""Follow BookOrbit collections on Hardcover and file BookOrbit requests.

The operator follows series and authors by adding books to two BookOrbit
collections: ``Following`` for ebooks and ``Following (audio)`` for
audiobooks. Each followed book resolves to its Hardcover series, or to its
author when the book has no series. The daily pass lists the series' books or
the author's works, filters non-English editions, compilations, partial books
and canonical duplicates, holds announced or undated books in state, and files
a request once an eligible work is released and not already owned or requested.

State is keyed by Hardcover book ID and media kind. Once a request is filed
for a kind, that key is never filed again for that kind, whatever later
happens to the request in BookOrbit.
"""

from __future__ import annotations

import argparse
import contextlib
import fcntl
import json
import logging
import os
import re
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable, Iterator, Mapping, Sequence
from dataclasses import dataclass, field
from datetime import UTC, date, datetime
from decimal import Decimal, InvalidOperation
from email.utils import parsedate_to_datetime
from pathlib import Path
from typing import Any

logger = logging.getLogger("bookorbit-follower")

HARDCOVER_GRAPHQL_URL = "https://api.hardcover.app/v1/graphql"
HARDCOVER_PROVIDER_KEY = "hardcover"
HARDCOVER_PROVIDER_LABEL = "Hardcover"
EBOOK_COLLECTION = "Following"
AUDIO_COLLECTION = "Following (audio)"
MEDIA_KINDS = ("ebook", "audiobook")
COLLECTION_NAMES = {"ebook": EBOOK_COLLECTION, "audiobook": AUDIO_COLLECTION}
DEFAULT_STATE_FILE = Path("/var/lib/containers/bookorbit/follower/state.json")
HTTP_TIMEOUT = 30
AVAILABILITY_BATCH_SIZE = 50
PAGE_SIZE = 100
MAX_TITLE = 500
MAX_AUTHOR = 255
MAX_SERIES = 500
MAX_PROVIDER_ID = 255
# Hardcover allows 60 requests/minute with a burst of 10. Pace at slightly
# under 60/min; 429s also honour Retry-After below.
HARDCOVER_MIN_INTERVAL = 1.05
HARDCOVER_MAX_RETRIES = 3
HARDCOVER_RETRYABLE_STATUSES = frozenset({408, 429, 503})

EBOOK_REQUEST_FORMATS = frozenset(
    {
        "epub",
        "kepub",
        "mobi",
        "azw3",
        "azw",
        "fb2",
        "pdf",
        "djvu",
        "cbz",
        "cbr",
        "cb7",
        "cbx",
    }
)
AUDIO_REQUEST_FORMATS = frozenset({"m4b", "mp3", "m4a", "opus", "ogg", "flac"})
CONTENT_FILE_ROLES = frozenset({"content", "primary"})

ENGLISH_CODES = {"en", "eng", "english"}
COMPILATION_TITLE_RE = re.compile(
    r"\b(?:omnibus|box(?:ed)?\s+set|complete\s+series)\b", re.IGNORECASE
)
CREDENTIAL_BOOKORBIT = "bookorbit_api_key"
CREDENTIAL_HARDCOVER = "hardcover_api_token"


class FatalError(Exception):
    """A run-level failure that must fail the systemd unit."""


class TransportError(Exception):
    """A transport-level failure (network, timeout or invalid response)."""


class HardcoverQueryError(FatalError):
    """One Hardcover query failed (GraphQL error, timeout or exhausted retry)."""


class HttpError(Exception):
    """An HTTP response outside 2xx."""

    def __init__(
        self,
        status: int,
        url: str,
        detail: str = "",
        retry_after: float | None = None,
    ) -> None:
        self.status = status
        self.url = url
        self.detail = detail
        self.retry_after = retry_after
        label = url_label(url)
        message = f"HTTP {status} from {label}"
        if detail:
            message = f"{message}: {detail}"
        super().__init__(message)


class ResolutionError(Exception):
    """One followed book cannot be resolved to a Hardcover target."""


def url_label(url: str) -> str:
    parts = urllib.parse.urlsplit(url)
    return f"{parts.scheme}://{parts.netloc}{parts.path}"


def sanitize_detail(value: Any) -> str:
    text = " ".join(str(value or "").split())
    return text[:200]


def parse_retry_after(value: Any) -> float | None:
    if value is None:
        return None
    text = str(value).strip()
    if not text:
        return None
    try:
        seconds = float(text)
    except ValueError:
        seconds = None
    if seconds is not None:
        return max(0.0, seconds)
    try:
        parsed = parsedate_to_datetime(text)
    except (TypeError, ValueError):
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=UTC)
    return max(0.0, (parsed - datetime.now(UTC)).total_seconds())


class HttpTransport:
    def __init__(self, timeout: int = HTTP_TIMEOUT) -> None:
        self.timeout = timeout

    def request_json(
        self,
        method: str,
        url: str,
        headers: Mapping[str, str] | None = None,
        body: Any = None,
    ) -> Any:
        data = None
        if body is not None:
            data = json.dumps(body).encode("utf-8")
        request = urllib.request.Request(
            url,
            data=data,
            headers=dict(headers or {}),
            method=method,
        )
        try:
            with urllib.request.urlopen(request, timeout=self.timeout) as response:
                raw = response.read()
        except urllib.error.HTTPError as error:
            detail = ""
            try:
                error_body = error.read(4096)
                parsed = json.loads(error_body)
            except (OSError, ValueError, TypeError):
                parsed = None
            if isinstance(parsed, dict):
                detail = sanitize_detail(
                    parsed.get("message") or parsed.get("error") or ""
                )
            retry_after = None
            if error.headers is not None:
                for header in ("Retry-After", "RateLimit-Reset"):
                    retry_after = parse_retry_after(error.headers.get(header))
                    if retry_after is not None:
                        break
            raise HttpError(error.code, url, detail, retry_after) from None
        except (urllib.error.URLError, TimeoutError, OSError) as error:
            reason = getattr(error, "reason", error)
            raise TransportError(
                f"request to {url_label(url)} failed: {reason}"
            ) from None
        if not raw:
            return None
        try:
            return json.loads(raw)
        except ValueError as error:
            raise TransportError(
                f"invalid JSON from {url_label(url)}: {error}"
            ) from None


class BookOrbitClient:
    def __init__(
        self,
        base_url: str,
        api_key: str,
        transport: HttpTransport | None = None,
    ) -> None:
        self.base_url = base_url.rstrip("/")
        self.api_key = api_key
        self.transport = transport or HttpTransport()

    def _request(
        self,
        method: str,
        path: str,
        *,
        body: Any = None,
        params: Mapping[str, Any] | None = None,
    ) -> Any:
        url = f"{self.base_url}{path}"
        if params:
            url = f"{url}?{urllib.parse.urlencode(params)}"
        headers = {
            "X-Api-Key": self.api_key,
            "Accept": "application/json",
            "User-Agent": "bookorbit-follower",
        }
        if body is not None:
            headers["Content-Type"] = "application/json"
        try:
            return self.transport.request_json(method, url, headers, body)
        except HttpError as error:
            if error.status == 401:
                raise FatalError("BookOrbit rejected the API key (HTTP 401)") from None
            raise

    def _paginated_items(self, path: str) -> list[dict[str, Any]]:
        page = 0
        items: list[dict[str, Any]] = []
        while True:
            response = self._request(
                "GET", path, params={"page": page, "size": PAGE_SIZE}
            )
            if isinstance(response, list):
                return [item for item in response if isinstance(item, dict)]
            if not isinstance(response, dict):
                raise FatalError(f"unexpected response from {path}")
            page_items = response.get("items")
            if not isinstance(page_items, list):
                raise FatalError(f"response from {path} has no items list")
            items.extend(item for item in page_items if isinstance(item, dict))
            total = response.get("total")
            if not page_items:
                break
            if isinstance(total, int) and len(items) >= total:
                break
            if not isinstance(total, int) and len(page_items) < PAGE_SIZE:
                break
            page += 1
            if page > 10000:
                raise FatalError(f"pagination did not terminate for {path}")
        return items

    def list_collections(self) -> list[dict[str, Any]]:
        response = self._request("GET", "/api/v1/collections")
        if isinstance(response, dict) and isinstance(response.get("items"), list):
            response = response["items"]
        if not isinstance(response, list):
            raise FatalError("BookOrbit /api/v1/collections returned a non-list")
        return [item for item in response if isinstance(item, dict)]

    def list_collection_books(self, collection_id: int) -> list[dict[str, Any]]:
        return self._paginated_items(f"/api/v1/collections/{collection_id}/books")

    def list_series_books(self, series_id: int) -> list[dict[str, Any]]:
        return self._paginated_items(f"/api/v1/series/{series_id}/books")

    def check_availability(
        self, items: Sequence[Mapping[str, Any]]
    ) -> list[dict[str, Any]]:
        if len(items) > AVAILABILITY_BATCH_SIZE:
            raise ValueError(
                f"availability accepts at most {AVAILABILITY_BATCH_SIZE} items"
            )
        response = self._request(
            "POST",
            "/api/v1/book-requests/availability",
            body={"items": list(items)},
        )
        if isinstance(response, dict) and isinstance(response.get("items"), list):
            response = response["items"]
        if not isinstance(response, list) or len(response) != len(items):
            raise FatalError(
                "BookOrbit availability response did not match the request count"
            )
        return [item if isinstance(item, dict) else {} for item in response]

    def create_request(self, payload: Mapping[str, Any]) -> int | None:
        response = self._request("POST", "/api/v1/book-requests", body=dict(payload))
        request_id = None
        if isinstance(response, dict):
            request = response.get("request")
            if isinstance(request, dict):
                request_id = as_int(request.get("id"))
            if request_id is None:
                request_id = as_int(response.get("id"))
        return request_id


BOOK_FIELDS = """
  id
  slug
  title
  release_date
  release_year
  canonical_id
  is_partial_book
  compilation
  users_count
  cached_contributors
  contributions {
    contribution
    contributable_type
    author { id name }
  }
  featured_book_series {
    position
    compilation
    series { id slug name }
  }
  book_series {
    position
    featured
    compilation
    series { id slug name }
  }
  editions {
    id
    title
    release_date
    release_year
    isbn_10
    isbn_13
    language { code2 }
    reading_format_id
    edition_format
    audio_seconds
  }
"""

LOOKUP_BY_ID_QUERY = f"""
query LookupBookById($id: Int!) {{
  books(where: {{id: {{_eq: $id}}}}, limit: 1) {{
    {BOOK_FIELDS}
  }}
}}
"""

LOOKUP_BY_SLUG_QUERY = f"""
query LookupBookBySlug($slug: String!) {{
  books(where: {{slug: {{_eq: $slug}}}}, limit: 1) {{
    {BOOK_FIELDS}
  }}
}}
"""

LOOKUP_BY_ISBN_QUERY = f"""
query LookupBookByIsbn($isbn: String!) {{
  books(
    where: {{editions: {{isbn_13: {{_eq: $isbn}}}}}}
    order_by: {{users_count: desc}}
    limit: 1
  ) {{
    {BOOK_FIELDS}
  }}
}}
"""

SEARCH_BOOKS_QUERY = """
query SearchBooks($q: String!, $limit: Int!) {
  search(query: $q, query_type: "Book", per_page: $limit, page: 1) {
    results
  }
}
"""

SERIES_BOOKS_QUERY = f"""
query SeriesBooks($seriesId: Int!) {{
  book_series(
    where: {{
      series_id: {{_eq: $seriesId}}
      compilation: {{_eq: false}}
      position: {{_is_null: false}}
      book: {{
        canonical_id: {{_is_null: true}}
        is_partial_book: {{_eq: false}}
        compilation: {{_eq: false}}
      }}
    }}
    distinct_on: position
    order_by: [{{position: asc}}, {{book: {{users_count: desc}}}}]
  ) {{
    position
    compilation
    series {{ id slug name }}
    book {{
      {BOOK_FIELDS}
    }}
  }}
}}
"""

AUTHOR_BOOKS_QUERY = f"""
query AuthorBooks($authorId: Int!) {{
  books(
    where: {{
      canonical_id: {{_is_null: true}}
      is_partial_book: {{_eq: false}}
      compilation: {{_eq: false}}
      contributions: {{
        author_id: {{_eq: $authorId}}
        contributable_type: {{_eq: "Book"}}
      }}
    }}
  ) {{
    {BOOK_FIELDS}
  }}
}}
"""


class HardcoverClient:
    def __init__(
        self,
        api_token: str,
        transport: HttpTransport | None = None,
        url: str = HARDCOVER_GRAPHQL_URL,
        *,
        min_interval: float = HARDCOVER_MIN_INTERVAL,
        max_retries: int = HARDCOVER_MAX_RETRIES,
        sleep: Callable[[float], None] | None = None,
        monotonic: Callable[[], float] | None = None,
    ) -> None:
        self.api_token = api_token
        self.transport = transport or HttpTransport()
        self.url = url
        self.min_interval = max(0.0, min_interval)
        self.max_retries = max(0, max_retries)
        self.sleep = sleep or time.sleep
        self.monotonic = monotonic or time.monotonic
        self._next_request_at = 0.0

    def _throttle(self) -> None:
        now = self.monotonic()
        wait = self._next_request_at - now
        if wait > 0:
            self.sleep(wait)
        start = max(now, self._next_request_at)
        self._next_request_at = start + self.min_interval

    def query(self, query: str, variables: Mapping[str, Any] | None = None) -> Any:
        headers = {
            "Authorization": f"Bearer {self.api_token}",
            "Content-Type": "application/json",
            "User-Agent": "bookorbit-follower (ianepreston/nixos)",
        }
        body = {"query": query, "variables": dict(variables or {})}
        attempt = 0
        while True:
            self._throttle()
            try:
                response = self.transport.request_json("POST", self.url, headers, body)
            except HttpError as error:
                if error.status == 401:
                    raise FatalError(
                        "Hardcover rejected the API token (HTTP 401)"
                    ) from None
                if error.status in HARDCOVER_RETRYABLE_STATUSES:
                    if attempt >= self.max_retries:
                        raise HardcoverQueryError(
                            f"Hardcover request failed after retries: HTTP {error.status}"
                        ) from None
                    delay = (
                        error.retry_after
                        if error.retry_after is not None
                        else float(2**attempt)
                    )
                    logger.warning(
                        "Hardcover returned HTTP %s; retrying in %.1fs (attempt %d/%d)",
                        error.status,
                        delay,
                        attempt + 1,
                        self.max_retries,
                    )
                    self.sleep(delay)
                    attempt += 1
                    continue
                raise
            except TransportError as error:
                if attempt >= self.max_retries:
                    raise HardcoverQueryError(
                        f"Hardcover request failed after retries: {error}"
                    ) from None
                delay = float(2**attempt)
                logger.warning(
                    "Hardcover request failed (%s); retrying in %.1fs (attempt %d/%d)",
                    error,
                    delay,
                    attempt + 1,
                    self.max_retries,
                )
                self.sleep(delay)
                attempt += 1
                continue
            break
        if not isinstance(response, dict):
            raise HardcoverQueryError("Hardcover returned an unexpected response")
        errors = response.get("errors")
        if isinstance(errors, list) and errors:
            first = errors[0]
            message = first.get("message") if isinstance(first, dict) else first
            raise HardcoverQueryError(
                f"Hardcover GraphQL error: {sanitize_detail(message)}"
            )
        data = response.get("data")
        if not isinstance(data, dict):
            raise HardcoverQueryError("Hardcover response had no data")
        return data

    def lookup_by_id(self, book_id: int) -> dict[str, Any] | None:
        data = self.query(LOOKUP_BY_ID_QUERY, {"id": int(book_id)})
        return first_dict(data.get("books"))

    def lookup_by_slug(self, slug: str) -> dict[str, Any] | None:
        data = self.query(LOOKUP_BY_SLUG_QUERY, {"slug": slug})
        return first_dict(data.get("books"))

    def lookup_by_isbn(self, isbn13: str) -> dict[str, Any] | None:
        data = self.query(LOOKUP_BY_ISBN_QUERY, {"isbn": isbn13})
        return first_dict(data.get("books"))

    def search_books(self, query: str, limit: int = 5) -> list[dict[str, Any]]:
        data = self.query(SEARCH_BOOKS_QUERY, {"q": query, "limit": int(limit)})
        search = data.get("search")
        if not isinstance(search, dict):
            return []
        results = search.get("results")
        if isinstance(results, str):
            try:
                results = json.loads(results)
            except ValueError:
                return []
        if not isinstance(results, dict):
            return []
        hits = results.get("hits")
        if not isinstance(hits, list):
            return []
        documents: list[dict[str, Any]] = []
        for hit in hits:
            if not isinstance(hit, dict):
                continue
            document = hit.get("document")
            if isinstance(document, dict):
                documents.append(document)
        return documents

    def list_series_books(self, series_id: int) -> list[dict[str, Any]]:
        data = self.query(SERIES_BOOKS_QUERY, {"seriesId": int(series_id)})
        rows = data.get("book_series")
        if not isinstance(rows, list):
            return []
        return [row for row in rows if isinstance(row, dict)]

    def list_author_books(self, author_id: int) -> list[dict[str, Any]]:
        data = self.query(AUTHOR_BOOKS_QUERY, {"authorId": int(author_id)})
        rows = data.get("books")
        if not isinstance(rows, list):
            return []
        return [row for row in rows if isinstance(row, dict)]


def first_dict(value: Any) -> dict[str, Any] | None:
    if isinstance(value, list):
        for item in value:
            if isinstance(item, dict):
                return item
    return None


def as_int(value: Any) -> int | None:
    if isinstance(value, bool) or value is None:
        return None
    if isinstance(value, int):
        return value
    if isinstance(value, float) and value.is_integer():
        return int(value)
    if isinstance(value, str):
        text = value.strip()
        if re.fullmatch(r"-?\d+", text):
            return int(text)
    return None


def as_year(value: Any) -> int | None:
    year = as_int(value)
    if year is None or year < 1 or year > 9999:
        return None
    return year


def parse_full_date(value: Any) -> date | None:
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", text):
        return None
    try:
        return date.fromisoformat(text)
    except ValueError:
        return None


def parse_release(raw_date: Any, raw_year: Any) -> tuple[date | None, int | None, str]:
    full = parse_full_date(raw_date)
    if full is not None:
        return full, full.year, "full"
    year = as_year(raw_year)
    if year is None and isinstance(raw_date, str):
        match = re.match(r"^\s*(\d{4})", raw_date)
        if match:
            year = as_year(match.group(1))
    if year is not None:
        return None, year, "year_only"
    return None, None, "missing"


def normalize_isbn13(value: Any) -> str | None:
    if value is None:
        return None
    text = re.sub(r"[^0-9Xx]", "", str(value)).upper()
    if len(text) == 13 and text.isdigit():
        return text
    return None


def normalize_isbn10(value: Any) -> str | None:
    if value is None:
        return None
    text = re.sub(r"[^0-9Xx]", "", str(value)).upper()
    if len(text) == 10:
        return text
    return None


def truncate(value: Any, limit: int) -> str:
    return str(value or "")[:limit]


def norm_text(value: Any) -> str:
    return re.sub(r"\s+", " ", str(value or "")).strip().casefold()


def parse_json_field(value: Any) -> Any:
    if isinstance(value, str):
        try:
            return json.loads(value)
        except ValueError:
            return None
    return value


def utc_today() -> date:
    return datetime.now(UTC).date()


def credential(credentials_dir: Path, name: str) -> str:
    path = credentials_dir / name
    try:
        value = path.read_text(encoding="utf-8").strip()
    except OSError as error:
        raise FatalError(
            f"cannot read credential {name}: {error.strerror or error}"
        ) from None
    if not value:
        raise FatalError(f"credential {name} is empty")
    return value


def default_state() -> dict[str, Any]:
    return {
        "version": 1,
        "resolutions": {},
        "follows": {},
        "held": {},
        "filed": {},
    }


def load_state(path: Path) -> dict[str, Any]:
    if not path.exists():
        return default_state()
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
    except OSError as error:
        raise FatalError(f"cannot read state file {path}: {error}") from None
    except ValueError as error:
        raise FatalError(f"state file {path} is not valid JSON: {error}") from None
    if not isinstance(raw, dict):
        raise FatalError(f"state file {path} is not a JSON object")
    state = default_state()
    state.update(raw)
    for section in ("resolutions", "follows", "held", "filed"):
        value = state.get(section)
        if value is None:
            state[section] = {}
        elif not isinstance(value, dict):
            raise FatalError(f"state file {path} has a non-object {section} section")
    return state


def save_state(path: Path, state: Mapping[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    descriptor, temp_name = tempfile.mkstemp(
        dir=str(path.parent), prefix=".state.", suffix=".json"
    )
    temp_path = Path(temp_name)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            json.dump(state, handle, indent=2, sort_keys=True)
            handle.write("\n")
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temp_path, path)
    except (OSError, TypeError, ValueError):
        temp_path.unlink(missing_ok=True)
        raise


@contextlib.contextmanager
def state_lock(state_path: Path) -> Iterator[None]:
    lock_path = state_path.parent / "state.lock"
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with lock_path.open("a+", encoding="utf-8") as handle:
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(handle.fileno(), fcntl.LOCK_UN)


def book_orbit_authors(book: Mapping[str, Any]) -> list[str]:
    authors: list[str] = []
    raw = book.get("authors")
    if isinstance(raw, list):
        for author in raw:
            if isinstance(author, dict):
                name = str(author.get("name") or "").strip()
            else:
                name = str(author or "").strip()
            if name:
                authors.append(name)
    return authors


def book_orbit_hardcover_id(book: Mapping[str, Any]) -> str:
    for key in ("hardcoverId", "hardcover_id"):
        value = book.get(key)
        if value is not None and str(value).strip():
            return str(value).strip()
    provider_ids = book.get("providerIds")
    if isinstance(provider_ids, dict):
        value = provider_ids.get("hardcover")
        if value is not None and str(value).strip():
            return str(value).strip()
    return ""


def book_orbit_series_id(book: Mapping[str, Any]) -> int | None:
    for key in ("seriesId", "series_id"):
        value = as_int(book.get(key))
        if value is not None and value > 0:
            return value
    return None


def book_orbit_has_series(book: Mapping[str, Any]) -> bool:
    if book_orbit_series_id(book) is not None:
        return True
    for key in ("seriesName", "series_name"):
        value = book.get(key)
        if isinstance(value, str) and value.strip():
            return True
    return False


def book_orbit_series_name(book: Mapping[str, Any]) -> str:
    for key in ("seriesName", "series_name"):
        value = book.get(key)
        if isinstance(value, str) and value.strip():
            return value.strip()
    return ""


def follow_basis(book: Mapping[str, Any]) -> dict[str, Any]:
    return {
        "hardcover_id": book_orbit_hardcover_id(book),
        "isbn13": normalize_isbn13(book.get("isbn13")) or "",
        "title": str(book.get("title") or "").strip(),
        "authors": book_orbit_authors(book),
        "series_id": book_orbit_series_id(book),
        "series_name": book_orbit_series_name(book),
    }


def contributor_entries(book: Mapping[str, Any]) -> list[dict[str, Any]]:
    entries: list[dict[str, Any]] = []
    contributions = book.get("contributions")
    if isinstance(contributions, list):
        for contribution in contributions:
            if not isinstance(contribution, dict):
                continue
            role = contribution.get("contribution")
            if isinstance(role, str):
                role_ok = role.strip().lower() == "author"
            else:
                role_ok = role is None
            if not role_ok:
                continue
            author = contribution.get("author")
            if not isinstance(author, dict):
                continue
            author_id = as_int(author.get("id"))
            name = str(author.get("name") or "").strip()
            if name:
                entries.append({"id": author_id, "name": name})
    if entries:
        return entries
    cached = parse_json_field(book.get("cached_contributors"))
    if isinstance(cached, list):
        for contribution in cached:
            if not isinstance(contribution, dict):
                continue
            role = contribution.get("contribution")
            if isinstance(role, str):
                role_ok = role.strip().lower() == "author"
            else:
                role_ok = role is None
            if not role_ok:
                continue
            author = contribution.get("author")
            if not isinstance(author, dict):
                continue
            author_id = as_int(author.get("id"))
            name = str(author.get("name") or "").strip()
            if name:
                entries.append({"id": author_id, "name": name})
    return entries


def book_author_names(book: Mapping[str, Any]) -> list[str]:
    names: list[str] = []
    seen: set[str] = set()
    for entry in contributor_entries(book):
        name = str(entry.get("name") or "").strip()
        key = name.casefold()
        if name and key not in seen:
            seen.add(key)
            names.append(name)
    return names


def book_has_author(book: Mapping[str, Any], author_id: int, author_name: str) -> bool:
    entries = contributor_entries(book)
    ids = {entry.get("id") for entry in entries if entry.get("id") is not None}
    if ids:
        return author_id in ids
    target_name = norm_text(author_name)
    return any(norm_text(entry.get("name")) == target_name for entry in entries)


def book_series_membership(
    book: Mapping[str, Any],
) -> tuple[dict[str, Any] | None, Any, bool]:
    featured = book.get("featured_book_series")
    if isinstance(featured, dict):
        series = featured.get("series")
        if isinstance(series, dict) and as_int(series.get("id")) is not None:
            return series, featured.get("position"), bool(featured.get("compilation"))
    memberships = book.get("book_series")
    if isinstance(memberships, list):
        candidates = [
            membership
            for membership in memberships
            if isinstance(membership, dict)
            and isinstance(membership.get("series"), dict)
            and as_int(membership["series"].get("id")) is not None
        ]
        candidates.sort(
            key=lambda membership: (
                0 if membership.get("featured") else 1,
                1 if membership.get("compilation") else 0,
            )
        )
        if candidates:
            chosen = candidates[0]
            return (
                chosen["series"],
                chosen.get("position"),
                bool(chosen.get("compilation")),
            )
    return None, None, False


def edition_language_code(edition: Mapping[str, Any]) -> str | None:
    language = edition.get("language")
    if isinstance(language, dict):
        language = (
            language.get("code2") or language.get("code") or language.get("language")
        )
    if language is None:
        language = edition.get("language_code") or edition.get("languageCode")
    if not isinstance(language, str):
        return None
    code = language.strip().lower()
    return code or None


def edition_is_english_or_unknown(edition: Mapping[str, Any]) -> bool:
    code = edition_language_code(edition)
    if code is None:
        return True
    return code in ENGLISH_CODES or code.startswith("en-")


def edition_is_audio(edition: Mapping[str, Any]) -> bool:
    format_id = edition.get("reading_format_id", edition.get("readingFormatId"))
    if format_id == 2:
        return True
    audio_seconds = edition.get("audio_seconds", edition.get("audioSeconds"))
    if isinstance(audio_seconds, (int, float)) and audio_seconds > 0:
        return True
    edition_format = (
        str(edition.get("edition_format") or edition.get("editionFormat") or "")
        .strip()
        .lower()
    )
    return edition_format in {"audiobook", "audio"} or "audiobook" in edition_format


def ebook_edition_rank(edition: Mapping[str, Any]) -> int:
    format_id = edition.get("reading_format_id", edition.get("readingFormatId"))
    edition_format = (
        str(edition.get("edition_format") or edition.get("editionFormat") or "")
        .strip()
        .lower()
    )
    if (
        format_id == 4
        or "ebook" in edition_format
        or edition_format
        in {
            "kindle",
            "digital",
            "e-book",
        }
    ):
        return 0
    if format_id == 1 or any(
        word in edition_format
        for word in ("hardcover", "paperback", "physical", "mass market")
    ):
        return 1
    return 2


def edition_isbn13(edition: Mapping[str, Any] | None) -> str | None:
    if not isinstance(edition, Mapping):
        return None
    for key in ("isbn_13", "isbn13"):
        value = normalize_isbn13(edition.get(key))
        if value:
            return value
    return None


def edition_isbn10(edition: Mapping[str, Any] | None) -> str | None:
    if not isinstance(edition, Mapping):
        return None
    for key in ("isbn_10", "isbn10"):
        value = normalize_isbn10(edition.get(key))
        if value:
            return value
    return None


def edition_release(edition: Mapping[str, Any]) -> tuple[date | None, int | None, str]:
    return parse_release(
        edition.get("release_date", edition.get("releaseDate")),
        edition.get("release_year", edition.get("releaseYear")),
    )


def earliest_release(
    evidence: Sequence[tuple[date | None, int | None, str]],
) -> tuple[date | None, int | None, str]:
    full_dates = [
        release for release, _year, status in evidence if status == "full" and release
    ]
    year_only = [
        year for _release, year, status in evidence if status == "year_only" and year
    ]
    if full_dates:
        earliest_full = min(full_dates)
        if year_only and min(year_only) < earliest_full.year:
            return None, min(year_only), "year_only"
        return earliest_full, earliest_full.year, "full"
    if year_only:
        return None, min(year_only), "year_only"
    return None, None, "missing"


def published_by(
    evidence: Sequence[tuple[date | None, int | None, str]],
) -> date | None:
    """Earliest day by which the evidence proves publication.

    A bare year only proves publication by its last day.
    """
    days = [
        release if release is not None else date(year, 12, 31)
        for release, year, _status in evidence
        if release is not None or year is not None
    ]
    return min(days, default=None)


def select_edition(book: Mapping[str, Any], media_kind: str) -> dict[str, Any]:
    editions = [
        edition for edition in book.get("editions") or [] if isinstance(edition, dict)
    ]
    english = [
        edition for edition in editions if edition_is_english_or_unknown(edition)
    ]
    if editions and not english:
        return {"status": "non_english"}

    if media_kind == "audiobook":
        audio = [edition for edition in english if edition_is_audio(edition)]
        if not audio:
            return {"status": "no_audio_edition"}
        full, year, release_status = earliest_release(
            [edition_release(edition) for edition in audio]
        )
        isbn_source = min(
            audio,
            key=lambda edition: (
                0 if edition_isbn13(edition) else 1,
                0 if edition_release(edition)[0] is not None else 1,
            ),
        )
        isbn13 = edition_isbn13(isbn_source)
        isbn10 = edition_isbn10(isbn_source)
        if isbn13 is None:
            for candidate in audio:
                isbn13 = edition_isbn13(candidate)
                if isbn13:
                    break
        if isbn10 is None:
            for candidate in audio:
                isbn10 = edition_isbn10(candidate)
                if isbn10:
                    break
        if full is None:
            status = "year_only" if release_status == "year_only" else "missing"
            return {
                "status": status,
                "release_date": None,
                "year": year,
                "isbn13": isbn13,
                "isbn10": isbn10,
            }
        return {
            "status": "full",
            "release_date": full,
            "year": full.year,
            "isbn13": isbn13,
            "isbn10": isbn10,
        }

    non_audio = [edition for edition in english if not edition_is_audio(edition)]
    if editions and not non_audio:
        return {"status": "no_ebook_edition"}
    ebook_evidence = [
        edition_release(edition)
        for edition in non_audio
        if ebook_edition_rank(edition) == 0
    ]
    # Print and work dates can precede the ebook, so they only stand in for a
    # missing ebook date; otherwise they just show whether the work is backlist.
    other_evidence = [
        edition_release(edition)
        for edition in non_audio
        if ebook_edition_rank(edition) != 0
    ]
    other_evidence.append(
        parse_release(
            book.get("release_date", book.get("releaseDate")),
            book.get("release_year", book.get("releaseYear")),
        )
    )
    full, year, release_status = earliest_release(ebook_evidence)
    if release_status == "missing":
        full, year, release_status = earliest_release(other_evidence)
    isbn_source = min(
        non_audio,
        key=lambda edition: (
            ebook_edition_rank(edition),
            0 if edition_isbn13(edition) else 1,
            0 if edition_release(edition)[0] is not None else 1,
        ),
        default=None,
    )
    isbn13 = edition_isbn13(isbn_source)
    isbn10 = edition_isbn10(isbn_source)
    if isbn13 is None:
        for candidate in non_audio:
            isbn13 = edition_isbn13(candidate)
            if isbn13:
                break
    if isbn10 is None:
        for candidate in non_audio:
            isbn10 = edition_isbn10(candidate)
            if isbn10:
                break
    if full is None:
        status = "year_only" if release_status == "year_only" else "missing"
        return {
            "status": status,
            "release_date": None,
            "year": year,
            "isbn13": isbn13,
            "isbn10": isbn10,
        }
    return {
        "status": "full",
        "release_date": full,
        "year": full.year,
        "published_by": published_by(other_evidence),
        "isbn13": isbn13,
        "isbn10": isbn10,
    }


def parse_position(value: Any) -> tuple[int | Decimal | None, str]:
    if value is None:
        return None, "none"
    try:
        decimal = Decimal(str(value).strip())
    except (InvalidOperation, ValueError):
        return None, "invalid"
    if not decimal.is_finite():
        return None, "invalid"
    if decimal < 0:
        return None, "negative"
    if decimal == decimal.to_integral_value():
        return int(decimal), "ok"
    return decimal, "ok"


def json_series_position(value: Any) -> Any:
    """Return a JSON-serialisable series position, keeping fractions exact."""
    if isinstance(value, Decimal):
        if value == value.to_integral_value():
            return int(value)
        return format(value, "f")
    return value


def is_compilation_title(title: str) -> bool:
    return bool(COMPILATION_TITLE_RE.search(title or ""))


@dataclass
class FollowTarget:
    kind: str
    series_id: int | None = None
    series_slug: str = ""
    series_name: str = ""
    author_id: int | None = None
    author_name: str = ""
    hardcover_book_id: int | None = None
    hardcover_slug: str = ""

    def key(self) -> str:
        if self.kind == "series":
            return f"series:{self.series_id}"
        return f"author:{self.author_id}"

    def to_dict(self) -> dict[str, Any]:
        if self.kind == "series":
            return {
                "kind": "series",
                "series_id": self.series_id,
                "series_slug": self.series_slug,
                "series_name": self.series_name,
                "hardcover_book_id": self.hardcover_book_id,
                "hardcover_slug": self.hardcover_slug,
            }
        return {
            "kind": "author",
            "author_id": self.author_id,
            "author_name": self.author_name,
            "hardcover_book_id": self.hardcover_book_id,
            "hardcover_slug": self.hardcover_slug,
        }

    @classmethod
    def from_dict(cls, value: Mapping[str, Any]) -> FollowTarget | None:
        kind = value.get("kind")
        if kind == "series":
            series_id = as_int(value.get("series_id"))
            if series_id is None:
                return None
            return cls(
                kind="series",
                series_id=series_id,
                series_slug=str(value.get("series_slug") or ""),
                series_name=str(value.get("series_name") or ""),
                hardcover_book_id=as_int(value.get("hardcover_book_id")),
                hardcover_slug=str(value.get("hardcover_slug") or ""),
            )
        if kind == "author":
            author_id = as_int(value.get("author_id"))
            if author_id is None:
                return None
            return cls(
                kind="author",
                author_id=author_id,
                author_name=str(value.get("author_name") or ""),
                hardcover_book_id=as_int(value.get("hardcover_book_id")),
                hardcover_slug=str(value.get("hardcover_slug") or ""),
            )
        return None


@dataclass
class ActiveFollow:
    media_kind: str
    target: FollowTarget
    first_seen: date
    bookorbit_series_ids: list[int] = field(default_factory=list)

    @property
    def key(self) -> str:
        return f"{self.media_kind}:{self.target.key()}"


def fresh_target(
    book: Mapping[str, Any], hardcover_book: Mapping[str, Any]
) -> FollowTarget:
    hardcover_id = as_int(hardcover_book.get("id"))
    slug = str(hardcover_book.get("slug") or "")
    if book_orbit_has_series(book):
        series, _position, _compilation = book_series_membership(hardcover_book)
        if series is None:
            raise ResolutionError(
                f"followed book {book.get('title')!r} has no Hardcover series membership"
            )
        series_id = as_int(series.get("id"))
        if series_id is None:
            raise ResolutionError("Hardcover series has no numeric id")
        return FollowTarget(
            kind="series",
            series_id=series_id,
            series_slug=str(series.get("slug") or ""),
            series_name=str(series.get("name") or ""),
            hardcover_book_id=hardcover_id,
            hardcover_slug=slug,
        )
    entries = contributor_entries(hardcover_book)
    for entry in entries:
        author_id = as_int(entry.get("id"))
        name = str(entry.get("name") or "").strip()
        if author_id is not None and name:
            return FollowTarget(
                kind="author",
                author_id=author_id,
                author_name=name,
                hardcover_book_id=hardcover_id,
                hardcover_slug=slug,
            )
    raise ResolutionError(
        f"followed book {book.get('title')!r} has no Hardcover author contribution"
    )


def canonical_book(hardcover: Any, book: Mapping[str, Any]) -> Mapping[str, Any]:
    seen: set[int] = set()
    current = book
    while True:
        current_id = as_int(current.get("id"))
        canonical_id = as_int(current.get("canonical_id"))
        if canonical_id is None or canonical_id == current_id or canonical_id in seen:
            return current
        if current_id is not None:
            seen.add(current_id)
        replacement = hardcover.lookup_by_id(canonical_id)
        if not isinstance(replacement, dict):
            return current
        current = replacement


def search_document_authors(document: Mapping[str, Any]) -> list[str]:
    names: list[str] = []
    raw = document.get("author_names")
    if isinstance(raw, list):
        for name in raw:
            if isinstance(name, str) and name.strip():
                names.append(name.strip())
    if names:
        return names
    contributions = document.get("contributions")
    if isinstance(contributions, list):
        for contribution in contributions:
            if not isinstance(contribution, dict):
                continue
            role = contribution.get("contribution")
            if isinstance(role, str) and role.strip().lower() != "author":
                continue
            author = contribution.get("author")
            if isinstance(author, dict):
                name = str(author.get("name") or "").strip()
            else:
                name = str(contribution.get("author_name") or "").strip()
            if name:
                names.append(name)
    return names


def choose_search_document(
    documents: Sequence[Mapping[str, Any]], title: str, author: str
) -> dict[str, Any] | None:
    wanted_title = norm_text(title)
    wanted_author = norm_text(author)
    scored: list[tuple[int, int, int, Mapping[str, Any]]] = []
    for index, document in enumerate(documents):
        doc_title = norm_text(document.get("title"))
        if not doc_title:
            continue
        if doc_title == wanted_title:
            title_score = 0
        elif doc_title.startswith(wanted_title) or wanted_title.startswith(doc_title):
            title_score = 1
        elif wanted_title in doc_title:
            title_score = 2
        else:
            continue
        doc_authors = [norm_text(name) for name in search_document_authors(document)]
        if wanted_author:
            if doc_authors:
                if not any(
                    wanted_author == name
                    or wanted_author in name
                    or name in wanted_author
                    for name in doc_authors
                    if name
                ):
                    continue
                author_score = 0
            else:
                author_score = 1
        else:
            author_score = 0
        scored.append((author_score, title_score, index, document))
    if not scored:
        return None
    scored.sort(key=lambda item: (item[0], item[1], item[2]))
    return dict(scored[0][3])


def resolve_follow(book: Mapping[str, Any], hardcover: Any) -> FollowTarget:
    basis = follow_basis(book)
    hardcover_id = basis["hardcover_id"]
    if hardcover_id:
        found = None
        if hardcover_id.isdigit():
            found = hardcover.lookup_by_id(int(hardcover_id))
        else:
            found = hardcover.lookup_by_slug(hardcover_id)
        if isinstance(found, dict):
            return fresh_target(book, canonical_book(hardcover, found))

    isbn13 = basis["isbn13"]
    if isbn13:
        found = hardcover.lookup_by_isbn(isbn13)
        if isinstance(found, dict):
            return fresh_target(book, canonical_book(hardcover, found))

    title = basis["title"]
    if title:
        authors = basis["authors"]
        query = f"{title} {authors[0]}" if authors else title
        documents = hardcover.search_books(query)
        document = choose_search_document(
            documents, title, authors[0] if authors else ""
        )
        if document is not None:
            doc_id = as_int(document.get("id"))
            doc_slug = str(document.get("slug") or "").strip()
            found = None
            if doc_id is not None:
                found = hardcover.lookup_by_id(doc_id)
            if not isinstance(found, dict) and doc_slug:
                found = hardcover.lookup_by_slug(doc_slug)
            if isinstance(found, dict):
                return fresh_target(book, canonical_book(hardcover, found))

    raise ResolutionError(
        f"followed book id={book.get('id')} {book.get('title')!r} has no Hardcover match"
    )


def cached_target(entry: Any, basis: Mapping[str, Any]) -> FollowTarget | None:
    if not isinstance(entry, dict):
        return None
    if "basis" in entry:
        if entry.get("basis") != dict(basis):
            return None
        target = entry.get("target")
        if isinstance(target, dict):
            return FollowTarget.from_dict(target)
        return None
    if entry.get("kind") in {"series", "author"}:
        return FollowTarget.from_dict(entry)
    return None


def build_candidate(
    book: Mapping[str, Any],
    media_kind: str,
    follow: ActiveFollow,
    series_context: Mapping[str, Any] | None = None,
) -> tuple[dict[str, Any] | None, str | None]:
    book_id = as_int(book.get("id"))
    slug = str(book.get("slug") or "").strip()
    title = str(book.get("title") or "").strip()
    if book_id is None or not slug or not title:
        return None, "missing Hardcover identity"

    if book.get("compilation") is True:
        return None, "compilation"
    if book.get("is_partial_book") is True:
        return None, "partial book"
    if book.get("canonical_id") is not None:
        return None, "canonical duplicate"
    if is_compilation_title(title):
        return None, "compilation/omnibus title"

    series_name: str | None
    series_index: int | Decimal | None
    if series_context is not None:
        if series_context.get("compilation") is True:
            return None, "compilation"
        series_name = str(
            series_context.get("name") or follow.target.series_name or ""
        ).strip()
        position_raw = series_context.get("position")
        position, position_status = parse_position(position_raw)
        if position_status == "negative":
            return None, f"negative series position {position_raw!r}"
        if position_status != "ok":
            return None, f"missing or invalid series position {position_raw!r}"
        series_index = position
    else:
        series, position_raw, membership_compilation = book_series_membership(book)
        if series is not None:
            if membership_compilation:
                return None, "compilation"
            series_name = str(series.get("name") or "").strip() or None
            if position_raw is not None:
                position, position_status = parse_position(position_raw)
                if position_status == "negative":
                    return None, f"negative series position {position_raw!r}"
                if position_status == "invalid":
                    return None, f"invalid series position {position_raw!r}"
                series_index = position
            else:
                series_index = None
        else:
            series_name = None
            series_index = None

    if (
        follow.target.kind == "author"
        and follow.target.author_id is not None
        and not book_has_author(
            book, follow.target.author_id, follow.target.author_name
        )
    ):
        return None, "not authored by the followed author"

    edition = select_edition(book, media_kind)
    if edition.get("status") == "non_english":
        return None, "non-English editions"

    authors = book_author_names(book)
    release = edition.get("release_date")
    status = str(edition.get("status") or "missing")
    if status == "full":
        release_iso = release.isoformat() if isinstance(release, date) else None
        published_year = as_year(edition.get("year"))
        if release_iso is None:
            status = "missing"
    else:
        release_iso = None
        published_year = as_year(edition.get("year"))
    earlier_publication = edition.get("published_by")

    candidate = {
        "key": f"{book_id}:{media_kind}",
        "hardcover_book_id": book_id,
        "slug": slug,
        "media_kind": media_kind,
        "title": title,
        "authors": authors,
        "series_name": series_name,
        "series_index": series_index,
        "isbn13": edition.get("isbn13"),
        "isbn10": edition.get("isbn10"),
        "published_year": published_year,
        "release_date": release_iso,
        "date_status": status,
        "published_by": (
            earlier_publication.isoformat()
            if isinstance(earlier_publication, date)
            else None
        ),
        "follow_keys": {follow.key},
        # Each BookOrbit series numbers its books independently, so ownership
        # is only comparable against the position in that same series.
        "bookorbit_series_indexes": (
            {series_id: {series_index} for series_id in follow.bookorbit_series_ids}
            if follow.target.kind == "series" and series_index is not None
            else {}
        ),
        "users_count": as_int(book.get("users_count")) or 0,
    }
    return candidate, None


def dedupe_series_candidates(
    candidates: Sequence[dict[str, Any]],
) -> list[dict[str, Any]]:
    by_position: dict[int | Decimal, dict[str, Any]] = {}
    for candidate in candidates:
        position = candidate.get("series_index")
        if position is None:
            by_position[-1 - len(by_position)] = candidate
            continue
        existing = by_position.get(position)
        if existing is None:
            by_position[position] = candidate
            continue
        if candidate.get("users_count", 0) > existing.get("users_count", 0):
            logger.info(
                "Skipping duplicate series position %s: %r (book %s) loses to %r (book %s)",
                position,
                existing.get("title"),
                existing.get("hardcover_book_id"),
                candidate.get("title"),
                candidate.get("hardcover_book_id"),
            )
            by_position[position] = candidate
        else:
            logger.info(
                "Skipping duplicate series position %s: %r (book %s) loses to %r (book %s)",
                position,
                candidate.get("title"),
                candidate.get("hardcover_book_id"),
                existing.get("title"),
                existing.get("hardcover_book_id"),
            )
    return list(by_position.values())


def merge_candidate(
    candidates: dict[str, dict[str, Any]],
    candidate: dict[str, Any],
    follow: ActiveFollow,
) -> None:
    key = candidate["key"]
    existing = candidates.get(key)
    if existing is None:
        merged = dict(candidate)
        merged["follow_keys"] = set(candidate.get("follow_keys", set()))
        merged["bookorbit_series_indexes"] = {
            series_id: set(indexes)
            for series_id, indexes in candidate["bookorbit_series_indexes"].items()
        }
        candidates[key] = merged
        return
    existing["follow_keys"].update(candidate.get("follow_keys", set()))
    for series_id, indexes in candidate["bookorbit_series_indexes"].items():
        existing["bookorbit_series_indexes"].setdefault(series_id, set()).update(
            indexes
        )
    if follow.target.kind == "series":
        for field_name in (
            "series_name",
            "series_index",
            "isbn13",
            "isbn10",
            "published_year",
            "release_date",
            "published_by",
        ):
            if (
                existing.get(field_name) is None
                and candidate.get(field_name) is not None
            ):
                existing[field_name] = candidate[field_name]
                if field_name == "release_date":
                    existing["date_status"] = candidate.get("date_status", "full")


def held_entry(
    candidate: Mapping[str, Any],
    status: str,
    release_iso: str | None,
    today: date,
    existing: Mapping[str, Any] | None,
) -> dict[str, Any]:
    entry = {
        "hardcover_book_id": candidate.get("hardcover_book_id"),
        "slug": candidate.get("slug"),
        "media_kind": candidate.get("media_kind"),
        "title": candidate.get("title"),
        "authors": list(candidate.get("authors") or []),
        "series_name": candidate.get("series_name"),
        "series_index": json_series_position(candidate.get("series_index")),
        "isbn13": candidate.get("isbn13"),
        "isbn10": candidate.get("isbn10"),
        "published_year": candidate.get("published_year"),
        "release_date": release_iso,
        "date_status": status,
        "follow_keys": sorted(candidate.get("follow_keys") or []),
        "bookorbit_series_indexes": {
            str(series_id): [json_series_position(index) for index in sorted(indexes)]
            for series_id, indexes in sorted(
                candidate["bookorbit_series_indexes"].items()
            )
        },
        "held_since": (
            existing.get("held_since") if isinstance(existing, Mapping) else None
        )
        or today.isoformat(),
        "last_seen": today.isoformat(),
    }
    return entry


def availability_item(candidate: Mapping[str, Any]) -> dict[str, Any]:
    item: dict[str, Any] = {
        "title": truncate(candidate.get("title"), MAX_TITLE),
        "mediaKind": candidate.get("media_kind"),
        "providerKey": HARDCOVER_PROVIDER_KEY,
        "providerId": truncate(candidate.get("slug"), MAX_PROVIDER_ID),
    }
    authors = candidate.get("authors") or []
    if authors:
        item["author"] = truncate(authors[0], MAX_AUTHOR)
    isbn13 = candidate.get("isbn13")
    if isbn13:
        item["isbn13"] = truncate(isbn13, 20)
    return item


def create_payload(candidate: Mapping[str, Any]) -> dict[str, Any]:
    slug = truncate(candidate.get("slug"), MAX_PROVIDER_ID)
    isbn13 = candidate.get("isbn13")
    isbn10 = candidate.get("isbn10")
    payload: dict[str, Any] = {
        "title": truncate(candidate.get("title"), MAX_TITLE),
        "providerKey": HARDCOVER_PROVIDER_KEY,
        "providerId": slug,
        "mediaKind": candidate.get("media_kind"),
    }
    authors = [
        truncate(author, MAX_AUTHOR)
        for author in candidate.get("authors") or []
        if str(author).strip()
    ][:50]
    if authors:
        payload["authors"] = authors
    series_name = candidate.get("series_name")
    if series_name:
        payload["seriesName"] = truncate(series_name, MAX_SERIES)
    series_index = candidate.get("series_index")
    if series_index is not None:
        # BookOrbit's request DTO only accepts an integer seriesIndex. A
        # fractional position travels with seriesName alone rather than being
        # rounded to the wrong book number.
        position = Decimal(str(series_index).strip())
        if position.is_finite() and position == position.to_integral_value():
            payload["seriesIndex"] = int(position)
    if isbn13:
        payload["isbn13"] = truncate(isbn13, 20)
    published_year = as_year(candidate.get("published_year"))
    if published_year is not None:
        payload["publishedYear"] = published_year
    metadata_source: dict[str, Any] = {
        "providerKey": HARDCOVER_PROVIDER_KEY,
        "providerId": slug,
        "providerLabel": HARDCOVER_PROVIDER_LABEL,
    }
    if isbn10:
        metadata_source["isbn10"] = truncate(isbn10, 20)
    if isbn13:
        metadata_source["isbn13"] = truncate(isbn13, 20)
    payload["metadataSources"] = [metadata_source]
    return payload


def book_orbit_card_has_media(item: Mapping[str, Any], media_kind: str) -> bool:
    files = item.get("files")
    if not isinstance(files, list):
        return False
    allowed = (
        AUDIO_REQUEST_FORMATS if media_kind == "audiobook" else EBOOK_REQUEST_FORMATS
    )
    for file_ref in files:
        if not isinstance(file_ref, Mapping):
            continue
        role = str(file_ref.get("role") or "").strip().lower()
        file_format = str(file_ref.get("format") or "").strip().lower()
        if role in CONTENT_FILE_ROLES and file_format in allowed:
            return True
    return False


def series_positions(
    items: Sequence[Mapping[str, Any]], media_kind: str
) -> set[Decimal]:
    positions: set[Decimal] = set()
    for item in items:
        if not book_orbit_card_has_media(item, media_kind):
            continue
        raw = item.get("seriesIndex")
        if raw is None:
            memberships = item.get("seriesMemberships")
            if isinstance(memberships, list):
                for membership in memberships:
                    if (
                        isinstance(membership, dict)
                        and membership.get("seriesIndex") is not None
                    ):
                        raw = membership.get("seriesIndex")
                        break
        if raw is None:
            continue
        try:
            position = Decimal(str(raw).strip())
        except (InvalidOperation, ValueError):
            continue
        if position.is_finite():
            positions.add(position)
    return positions


class Follower:
    def __init__(
        self,
        bookorbit: Any,
        hardcover: Any,
        state_path: Path,
        *,
        today: date | None = None,
        dry_run: bool = False,
        fill_gaps: Sequence[str] = (),
    ) -> None:
        self.bookorbit = bookorbit
        self.hardcover = hardcover
        self.state_path = state_path
        self.today = today or utc_today()
        self.dry_run = dry_run
        self.fill_gaps = list(fill_gaps)

    def _find_collection_id(
        self, collections: Sequence[Mapping[str, Any]], name: str
    ) -> int:
        matches = [
            collection
            for collection in collections
            if collection.get("name") == name and collection.get("isOwner", True)
        ]
        if not matches:
            raise FatalError(f"required BookOrbit collection {name!r} not found")
        matches.sort(key=lambda collection: as_int(collection.get("id")) or 0)
        collection_id = as_int(matches[0].get("id"))
        if collection_id is None:
            raise FatalError(f"BookOrbit collection {name!r} has no id")
        return collection_id

    def _resolve_follows(
        self,
        kind_books: Mapping[str, Sequence[Mapping[str, Any]]],
        state: dict[str, Any],
    ) -> tuple[dict[str, ActiveFollow], dict[str, FollowTarget]]:
        previous_resolutions = state["resolutions"]
        resolved: dict[str, FollowTarget | None] = {}
        targets_by_kind: dict[str, dict[str, dict[str, Any]]] = {
            media_kind: {} for media_kind in MEDIA_KINDS
        }
        seen_books: set[str] = set()
        for media_kind in MEDIA_KINDS:
            for raw_book in kind_books.get(media_kind, []):
                if not isinstance(raw_book, Mapping):
                    continue
                book_id = as_int(raw_book.get("id"))
                if book_id is None:
                    logger.warning(
                        "Skipping a %s collection item without an id", media_kind
                    )
                    continue
                cache_key = str(book_id)
                basis = follow_basis(raw_book)
                if cache_key in resolved:
                    target = resolved[cache_key]
                else:
                    target = cached_target(previous_resolutions.get(cache_key), basis)
                    if target is not None:
                        logger.debug(
                            "Using cached Hardcover resolution for book %s: %s",
                            book_id,
                            target.key(),
                        )
                    else:
                        try:
                            target = resolve_follow(raw_book, self.hardcover)
                        except (ResolutionError, HardcoverQueryError) as error:
                            logger.warning(
                                "Skipping unresolved follow (book %s, %r): %s",
                                book_id,
                                raw_book.get("title"),
                                error,
                            )
                            target = None
                        if target is not None:
                            logger.info(
                                "Resolved %s book %s %r to Hardcover %s",
                                media_kind,
                                book_id,
                                raw_book.get("title"),
                                target.key(),
                            )
                            previous_resolutions[cache_key] = {
                                "basis": basis,
                                "target": target.to_dict(),
                            }
                    resolved[cache_key] = target
                if target is None:
                    continue
                seen_books.add(cache_key)
                target_key = target.key()
                slot = targets_by_kind[media_kind].setdefault(
                    target_key, {"target": target, "bookorbit_series_ids": set()}
                )
                bookorbit_series_id = book_orbit_series_id(raw_book)
                if bookorbit_series_id is not None:
                    slot["bookorbit_series_ids"].add(bookorbit_series_id)

        previous_follows = state["follows"]
        active: dict[str, ActiveFollow] = {}
        new_follows: dict[str, Any] = {}
        for media_kind in MEDIA_KINDS:
            for target_key, slot in sorted(targets_by_kind[media_kind].items()):
                follow_key = f"{media_kind}:{target_key}"
                previous = previous_follows.get(follow_key)
                first_seen: date | None = None
                if isinstance(previous, Mapping):
                    first_seen = parse_full_date(previous.get("first_seen"))
                if first_seen is None:
                    first_seen = self.today
                target = slot["target"]
                series_ids = sorted(slot["bookorbit_series_ids"])
                follow = ActiveFollow(
                    media_kind=media_kind,
                    target=target,
                    first_seen=first_seen,
                    bookorbit_series_ids=series_ids,
                )
                active[follow_key] = follow
                new_follows[follow_key] = {
                    "target_key": target_key,
                    "kind": target.kind,
                    "first_seen": first_seen.isoformat(),
                    "bookorbit_series_ids": series_ids,
                }
        state["follows"] = new_follows
        return active, resolved

    def _fill_gap_series_ids(self, active: Mapping[str, ActiveFollow]) -> set[int]:
        if not self.fill_gaps:
            return set()
        series_targets: list[FollowTarget] = []
        seen: set[int] = set()
        for follow in active.values():
            if (
                follow.target.kind == "series"
                and follow.target.series_id is not None
                and follow.target.series_id not in seen
            ):
                seen.add(follow.target.series_id)
                series_targets.append(follow.target)
        fill_ids: set[int] = set()
        for selector in self.fill_gaps:
            wanted = selector.strip().casefold()
            matches = [
                target
                for target in series_targets
                if wanted
                in {
                    str(target.series_id).casefold(),
                    target.series_slug.strip().casefold(),
                    target.series_name.strip().casefold(),
                }
            ]
            if not matches:
                raise FatalError(
                    f"--fill-gaps {selector!r} does not match a followed series"
                )
            for target in matches:
                if target.series_id is not None:
                    fill_ids.add(target.series_id)
        return fill_ids

    def _list_candidates(
        self, active: Mapping[str, ActiveFollow]
    ) -> dict[str, dict[str, Any]]:
        candidates: dict[str, dict[str, Any]] = {}
        series_cache: dict[int, list[dict[str, Any]]] = {}
        author_cache: dict[int, list[dict[str, Any]]] = {}
        ordered = sorted(
            active.values(),
            key=lambda follow: (
                0 if follow.target.kind == "series" else 1,
                follow.key,
            ),
        )
        for follow in ordered:
            if follow.target.kind == "series":
                assert follow.target.series_id is not None
                if follow.target.series_id not in series_cache:
                    series_cache[follow.target.series_id] = (
                        self.hardcover.list_series_books(follow.target.series_id)
                    )
                rows = series_cache[follow.target.series_id]
                parsed: list[dict[str, Any]] = []
                for row in rows:
                    if not isinstance(row, Mapping):
                        continue
                    if row.get("compilation") is True:
                        logger.info(
                            "Skipping compilation row in Hardcover series %s",
                            follow.target.series_id,
                        )
                        continue
                    book = row.get("book")
                    if not isinstance(book, Mapping):
                        continue
                    series = row.get("series")
                    series_name = (
                        series.get("name")
                        if isinstance(series, Mapping)
                        else follow.target.series_name
                    )
                    context = {
                        "name": series_name or follow.target.series_name,
                        "position": row.get("position"),
                        "compilation": row.get("compilation"),
                    }
                    candidate, reason = build_candidate(
                        book, follow.media_kind, follow, context
                    )
                    if candidate is None:
                        logger.info(
                            "Skipping %s book %r: %s",
                            follow.media_kind,
                            book.get("title"),
                            reason,
                        )
                        continue
                    parsed.append(candidate)
                for candidate in dedupe_series_candidates(parsed):
                    merge_candidate(candidates, candidate, follow)
            else:
                assert follow.target.author_id is not None
                if follow.target.author_id not in author_cache:
                    author_cache[follow.target.author_id] = (
                        self.hardcover.list_author_books(follow.target.author_id)
                    )
                books = author_cache[follow.target.author_id]
                for book in books:
                    if not isinstance(book, Mapping):
                        continue
                    candidate, reason = build_candidate(
                        book, follow.media_kind, follow, None
                    )
                    if candidate is None:
                        logger.info(
                            "Skipping %s author book %r: %s",
                            follow.media_kind,
                            book.get("title"),
                            reason,
                        )
                        continue
                    merge_candidate(candidates, candidate, follow)
        return candidates

    def _is_fill_gap(
        self,
        candidate: Mapping[str, Any],
        active: Mapping[str, ActiveFollow],
        fill_ids: set[int],
    ) -> bool:
        if not fill_ids:
            return False
        for follow_key in candidate.get("follow_keys") or []:
            follow = active.get(follow_key)
            if (
                follow is not None
                and follow.target.kind == "series"
                and follow.target.series_id in fill_ids
            ):
                return True
        return False

    def _is_new_release(
        self,
        candidate: Mapping[str, Any],
        active: Mapping[str, ActiveFollow],
        first_published: date,
        fill_ids: set[int],
    ) -> bool:
        if self._is_fill_gap(candidate, active, fill_ids):
            return True
        for follow_key in candidate.get("follow_keys") or []:
            follow = active.get(follow_key)
            if follow is not None and first_published >= follow.first_seen:
                return True
        return False

    def _evaluate_candidates(
        self,
        candidates: Mapping[str, dict[str, Any]],
        active: Mapping[str, ActiveFollow],
        state: dict[str, Any],
        fill_ids: set[int],
    ) -> dict[str, dict[str, Any]]:
        held = state["held"]
        filed = state["filed"]
        eligible: dict[str, dict[str, Any]] = {}
        for key, candidate in sorted(candidates.items()):
            if key in filed:
                logger.info(
                    "Skipping %s %r: already filed (state key %s)",
                    candidate.get("media_kind"),
                    candidate.get("title"),
                    key,
                )
                continue
            existing = held.get(key)
            if not isinstance(existing, Mapping):
                existing = None
            held_release = (
                parse_full_date(existing.get("release_date")) if existing else None
            )
            held_due = (
                held_release is not None
                and held_release <= self.today
                and any(
                    follow_key in active
                    for follow_key in candidate.get("follow_keys") or []
                )
            )
            if held_due:
                assert held_release is not None
                promoted = dict(candidate)
                promoted["release_date"] = held_release.isoformat()
                promoted["published_year"] = held_release.year
                eligible[key] = promoted
                if not self.dry_run:
                    held.pop(key, None)
                logger.info(
                    "Due held work %r (Hardcover %s) is released %s",
                    candidate.get("title"),
                    candidate.get("hardcover_book_id"),
                    held_release.isoformat(),
                )
                continue

            status = str(candidate.get("date_status") or "missing")
            release = parse_full_date(candidate.get("release_date"))
            if status == "full" and release is not None:
                first_published = min(
                    release, parse_full_date(candidate.get("published_by")) or release
                )
                if not self._is_new_release(
                    candidate, active, first_published, fill_ids
                ):
                    logger.info(
                        "Skipping older release %r (Hardcover %s, %s): before follow first-seen",
                        candidate.get("title"),
                        candidate.get("hardcover_book_id"),
                        first_published.isoformat(),
                    )
                    continue
                if release > self.today:
                    if not self.dry_run:
                        held[key] = held_entry(
                            candidate,
                            "future",
                            release.isoformat(),
                            self.today,
                            existing,
                        )
                    logger.info(
                        "Holding announced %s %r (Hardcover %s) for release %s",
                        candidate.get("media_kind"),
                        candidate.get("title"),
                        candidate.get("hardcover_book_id"),
                        release.isoformat(),
                    )
                    continue
                eligible[key] = candidate
                if not self.dry_run:
                    held.pop(key, None)
                continue

            if not self.dry_run:
                held[key] = held_entry(candidate, status, None, self.today, existing)
            logger.info(
                "Holding undated %s %r (Hardcover %s): %s",
                candidate.get("media_kind"),
                candidate.get("title"),
                candidate.get("hardcover_book_id"),
                status,
            )

        seen_keys = set(candidates)
        for key in sorted(held):
            if key in seen_keys or key in filed:
                continue
            entry = held.get(key)
            title = entry.get("title") if isinstance(entry, Mapping) else None
            if not self.dry_run:
                held.pop(key, None)
            logger.info(
                "Dropping held entry %s (%r): no longer an eligible candidate",
                key,
                title,
            )
        return eligible

    def _owned_series_position(
        self,
        candidate: Mapping[str, Any],
        items_cache: dict[int, list[dict[str, Any]]],
        position_cache: dict[tuple[int, str], set[Decimal]],
    ) -> tuple[int, int | Decimal] | None:
        """Return the (BookOrbit series ID, position) that is already owned."""
        media_kind = str(candidate.get("media_kind") or "ebook")
        for series_id, indexes in sorted(candidate["bookorbit_series_indexes"].items()):
            cache_key = (series_id, media_kind)
            if cache_key not in position_cache:
                if series_id not in items_cache:
                    items_cache[series_id] = self.bookorbit.list_series_books(series_id)
                position_cache[cache_key] = series_positions(
                    items_cache[series_id], media_kind
                )
            for index in sorted(indexes):
                if Decimal(index) in position_cache[cache_key]:
                    return series_id, index
        return None

    def _file_eligible(
        self,
        eligible: Mapping[str, dict[str, Any]],
        state: dict[str, Any],
    ) -> None:
        if not eligible:
            return
        held = state["held"]
        filed = state["filed"]
        ordered = sorted(eligible.items())
        blocked: set[str] = set()
        for offset in range(0, len(ordered), AVAILABILITY_BATCH_SIZE):
            batch = ordered[offset : offset + AVAILABILITY_BATCH_SIZE]
            items = [availability_item(candidate) for _, candidate in batch]
            results = self.bookorbit.check_availability(items)
            if len(results) != len(batch):
                raise FatalError(
                    "BookOrbit availability response did not match the request count"
                )
            for (key, candidate), result in zip(batch, results, strict=True):
                owned_book_id = result.get("ownedBookId")
                request_id = result.get("existingRequestId")
                if owned_book_id is not None or request_id is not None:
                    blocked.add(key)
                    if not self.dry_run:
                        held.pop(key, None)
                    if owned_book_id is not None:
                        logger.info(
                            "Skipping %r (Hardcover %s): already owned (book %s)",
                            candidate.get("title"),
                            candidate.get("hardcover_book_id"),
                            owned_book_id,
                        )
                    else:
                        logger.info(
                            "Skipping %r (Hardcover %s): already requested (request %s)",
                            candidate.get("title"),
                            candidate.get("hardcover_book_id"),
                            request_id,
                        )

        series_items_cache: dict[int, list[dict[str, Any]]] = {}
        position_cache: dict[tuple[int, str], set[Decimal]] = {}
        for key, candidate in ordered:
            if key in blocked:
                continue
            owned_position = self._owned_series_position(
                candidate, series_items_cache, position_cache
            )
            if owned_position is not None:
                series_id, position = owned_position
                blocked.add(key)
                if not self.dry_run:
                    held.pop(key, None)
                logger.info(
                    "Skipping %r (Hardcover %s): series position %s already in BookOrbit (series %s)",
                    candidate.get("title"),
                    candidate.get("hardcover_book_id"),
                    position,
                    series_id,
                )

        if self.dry_run:
            would_file = [
                (key, candidate)
                for key, candidate in ordered
                if key not in blocked and key not in filed
            ]
            for key, candidate in would_file:
                payload = create_payload(candidate)
                logger.info(
                    "dry-run: would file %s request for %r (Hardcover %s, %s): %s",
                    candidate.get("media_kind"),
                    candidate.get("title"),
                    candidate.get("hardcover_book_id"),
                    key,
                    json.dumps(payload, sort_keys=True),
                )
            logger.info(
                "dry-run complete: %d request(s) would be filed; state unchanged",
                len(would_file),
            )
            return

        for key, candidate in ordered:
            if key in blocked or key in filed:
                continue
            payload = create_payload(candidate)
            logger.info(
                "Filing %s request for %r (Hardcover %s, slug %s)",
                candidate.get("media_kind"),
                candidate.get("title"),
                candidate.get("hardcover_book_id"),
                candidate.get("slug"),
            )
            request_id = self.bookorbit.create_request(payload)
            filed[key] = {
                "hardcover_book_id": candidate.get("hardcover_book_id"),
                "media_kind": candidate.get("media_kind"),
                "title": candidate.get("title"),
                "provider_id": candidate.get("slug"),
                "request_id": request_id,
                "filed_at": self.today.isoformat(),
                "follow_keys": sorted(candidate.get("follow_keys") or []),
            }
            held.pop(key, None)
            save_state(self.state_path, state)
            logger.info(
                "Filed %s request %s for %r",
                candidate.get("media_kind"),
                request_id,
                candidate.get("title"),
            )

    def _run_pass(self) -> None:
        state = load_state(self.state_path)
        collections = self.bookorbit.list_collections()
        collection_ids: dict[str, int] = {}
        for media_kind in MEDIA_KINDS:
            collection_ids[media_kind] = self._find_collection_id(
                collections, COLLECTION_NAMES[media_kind]
            )
        kind_books: dict[str, list[dict[str, Any]]] = {}
        for media_kind in MEDIA_KINDS:
            kind_books[media_kind] = self.bookorbit.list_collection_books(
                collection_ids[media_kind]
            )

        active, _resolved = self._resolve_follows(kind_books, state)
        fill_ids = self._fill_gap_series_ids(active)
        if not self.dry_run:
            save_state(self.state_path, state)
        candidates = self._list_candidates(active)
        eligible = self._evaluate_candidates(candidates, active, state, fill_ids)
        if not self.dry_run:
            save_state(self.state_path, state)
        self._file_eligible(eligible, state)
        if not self.dry_run:
            save_state(self.state_path, state)

    def run(self) -> None:
        if self.dry_run:
            self._run_pass()
        else:
            with state_lock(self.state_path):
                self._run_pass()


def build_clients_from_env() -> tuple[BookOrbitClient, HardcoverClient, Path]:
    base_url = os.environ.get("BOOKORBIT_URL", "").strip()
    if not base_url:
        raise FatalError("BOOKORBIT_URL is not set")
    credentials_value = os.environ.get("CREDENTIALS_DIRECTORY", "").strip()
    if not credentials_value:
        raise FatalError("CREDENTIALS_DIRECTORY is not set")
    credentials_dir = Path(credentials_value)
    bookorbit_key = credential(credentials_dir, CREDENTIAL_BOOKORBIT)
    hardcover_token = credential(credentials_dir, CREDENTIAL_HARDCOVER)
    state_file = Path(os.environ.get("STATE_FILE", str(DEFAULT_STATE_FILE)))
    return (
        BookOrbitClient(base_url, bookorbit_key),
        HardcoverClient(hardcover_token),
        state_file,
    )


def parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Follow BookOrbit collections on Hardcover and file requests."
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Log what would be resolved, held or filed without writing state or creating requests.",
    )
    parser.add_argument(
        "--fill-gaps",
        action="append",
        default=[],
        metavar="SERIES",
        help="Fill older missing releases for a followed series (Hardcover id, slug or name). Repeatable.",
    )
    return parser.parse_args(argv)


def main(
    argv: Sequence[str] | None = None,
    *,
    bookorbit: Any | None = None,
    hardcover: Any | None = None,
    state_path: Path | None = None,
    today: date | None = None,
) -> int:
    args = parse_args(argv)
    if not logging.getLogger().handlers:
        logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    try:
        if bookorbit is None or hardcover is None or state_path is None:
            env_bookorbit, env_hardcover, env_state = build_clients_from_env()
            bookorbit = bookorbit or env_bookorbit
            hardcover = hardcover or env_hardcover
            state_path = state_path or env_state
        follower = Follower(
            bookorbit,
            hardcover,
            state_path,
            today=today,
            dry_run=bool(args.dry_run),
            fill_gaps=args.fill_gaps,
        )
        follower.run()
    except (FatalError, HttpError, TransportError) as error:
        logger.error("%s", error)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
