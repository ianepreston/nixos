"""Offline unit tests for the BookOrbit follower."""

from __future__ import annotations

import copy
import fcntl
import json
import tempfile
import unittest
from datetime import date
from pathlib import Path
from typing import Any

import follower


def make_edition(
    *,
    edition_id: int = 1,
    release_date: str | None = "2026-12-28",
    release_year: int | None = 2026,
    language: str | None = "en",
    isbn13: str | None = "9780000000001",
    isbn10: str | None = None,
    audio: bool = False,
    format_id: int | None = None,
    edition_format: str | None = None,
) -> dict[str, Any]:
    edition: dict[str, Any] = {
        "id": edition_id,
        "title": "Edition",
        "release_date": release_date,
        "release_year": release_year,
        "isbn_13": isbn13,
        "isbn_10": isbn10,
        "reading_format_id": (2 if audio else (4 if format_id is None else format_id)),
        "audio_seconds": 3600 if audio else None,
        "edition_format": (
            "audiobook"
            if audio
            else (edition_format if edition_format is not None else "ebook")
        ),
    }
    if language is not None:
        edition["language"] = {"code2": language}
    return edition


def make_book(
    book_id: int,
    slug: str,
    title: str = "Book",
    *,
    series_id: int | None = 500,
    series_slug: str = "saga",
    series_name: str = "Saga",
    series_position: Any = 1,
    authors: tuple[tuple[int, str], ...] = ((7, "Author One"),),
    editions: list[dict[str, Any]] | None = None,
    compilation: bool = False,
    partial: bool = False,
    canonical_id: int | None = None,
    users_count: int = 10,
    book_release_date: str | None = None,
    book_release_year: int | None = None,
    featured: bool = True,
) -> dict[str, Any]:
    series = (
        {"id": series_id, "slug": series_slug, "name": series_name}
        if series_id is not None
        else None
    )
    contributions = [
        {
            "contribution": "Author",
            "contributable_type": "Book",
            "author": {"id": author_id, "name": name},
        }
        for author_id, name in authors
    ]
    featured_series = (
        {"position": series_position, "compilation": False, "series": series}
        if series is not None and featured
        else None
    )
    memberships = (
        [
            {
                "position": series_position,
                "featured": featured,
                "compilation": False,
                "series": series,
            }
        ]
        if series is not None
        else []
    )
    return {
        "id": book_id,
        "slug": slug,
        "title": title,
        "release_date": book_release_date,
        "release_year": book_release_year,
        "canonical_id": canonical_id,
        "is_partial_book": partial,
        "compilation": compilation,
        "users_count": users_count,
        "cached_contributors": [],
        "contributions": contributions,
        "featured_book_series": featured_series,
        "book_series": memberships,
        "editions": editions if editions is not None else [make_edition()],
    }


def make_series_row(
    book: dict[str, Any],
    position: Any,
    *,
    series_id: int = 500,
    series_slug: str = "saga",
    series_name: str = "Saga",
    compilation: bool = False,
) -> dict[str, Any]:
    return {
        "position": position,
        "compilation": compilation,
        "series": {
            "id": series_id,
            "slug": series_slug,
            "name": series_name,
        },
        "book": book,
    }


def make_follow_book(
    book_id: int,
    *,
    title: str = "Followed Book",
    hardcover_id: str | None = "saga-follow",
    isbn13: str | None = None,
    series_id: int | None = 10,
    series_name: str | None = "Saga",
    authors: tuple[str, ...] = ("Author One",),
) -> dict[str, Any]:
    return {
        "id": book_id,
        "title": title,
        "authors": list(authors),
        "hardcoverId": hardcover_id,
        "isbn13": isbn13,
        "seriesId": series_id,
        "seriesName": series_name,
    }


def make_series_card(
    series_index: Any,
    *,
    media_kind: str = "ebook",
    role: str = "primary",
) -> dict[str, Any]:
    file_format = "m4b" if media_kind == "audiobook" else "epub"
    return {
        "seriesIndex": str(series_index),
        "files": [
            {
                "id": 1,
                "format": file_format,
                "role": role,
                "sizeBytes": 1,
            }
        ],
    }


def follow_hardcover_book(
    *, book_id: int = 9001, slug: str = "saga-follow"
) -> dict[str, Any]:
    return make_book(
        book_id,
        slug,
        "Followed Hardcover Book",
        series_id=500,
        series_slug="saga",
        series_name="Saga",
        editions=[make_edition()],
    )


class FakeBookOrbit:
    def __init__(
        self,
        *,
        collections: list[dict[str, Any]] | None = None,
        collection_books: dict[int, list[dict[str, Any]]] | None = None,
        availability: Any = None,
        series_books: dict[int, list[dict[str, Any]]] | None = None,
    ) -> None:
        self.collections = (
            collections
            if collections is not None
            else [
                {"id": 1, "name": "Following", "isOwner": True},
                {"id": 2, "name": "Following (audio)", "isOwner": True},
            ]
        )
        self.collection_books = collection_books or {}
        self.availability = availability or {}
        self.series_books = series_books or {}
        self.availability_calls: list[list[dict[str, Any]]] = []
        self.series_calls: list[int] = []
        self.create_calls: list[dict[str, Any]] = []
        self._next_id = 100

    def list_collections(self) -> list[dict[str, Any]]:
        return copy.deepcopy(self.collections)

    def list_collection_books(self, collection_id: int) -> list[dict[str, Any]]:
        return copy.deepcopy(self.collection_books.get(collection_id, []))

    def list_series_books(self, series_id: int) -> list[dict[str, Any]]:
        self.series_calls.append(series_id)
        return copy.deepcopy(self.series_books.get(series_id, []))

    def _availability_for(self, item: dict[str, Any]) -> dict[str, Any]:
        default = {
            "ownedBookId": None,
            "existingRequestId": None,
            "existingRequestStatus": None,
            "alreadySubscribed": False,
        }
        if callable(self.availability):
            return self.availability(item)
        value = self.availability.get(item.get("providerId"))
        if isinstance(value, dict):
            media_kind = item.get("mediaKind")
            if media_kind in value and isinstance(value[media_kind], dict):
                return value[media_kind]
            if any(key in value for key in ("ebook", "audiobook")):
                return default
            return value
        return default

    def check_availability(self, items: list[dict[str, Any]]) -> list[dict[str, Any]]:
        self.availability_calls.append(copy.deepcopy(items))
        return [copy.deepcopy(self._availability_for(item)) for item in items]

    def create_request(self, payload: dict[str, Any]) -> int:
        self.create_calls.append(copy.deepcopy(payload))
        request_id = self._next_id
        self._next_id += 1
        return request_id


class FakeHardcover:
    def __init__(
        self,
        *,
        by_id: dict[int, dict[str, Any]] | None = None,
        by_slug: dict[str, dict[str, Any]] | None = None,
        by_isbn: dict[str, dict[str, Any]] | None = None,
        search: dict[str, list[dict[str, Any]]] | None = None,
        series: dict[int, list[dict[str, Any]]] | None = None,
        authors: dict[int, list[dict[str, Any]]] | None = None,
        search_error: Exception | None = None,
        series_error: Exception | None = None,
    ) -> None:
        self.by_id = by_id or {}
        self.by_slug = by_slug or {}
        self.by_isbn = by_isbn or {}
        self.search = search or {}
        self.series = series or {}
        self.authors = authors or {}
        self.search_error = search_error
        self.series_error = series_error
        self.calls: list[tuple[str, Any]] = []

    def lookup_by_id(self, book_id: int) -> dict[str, Any] | None:
        self.calls.append(("id", book_id))
        value = self.by_id.get(book_id)
        return copy.deepcopy(value) if isinstance(value, dict) else None

    def lookup_by_slug(self, slug: str) -> dict[str, Any] | None:
        self.calls.append(("slug", slug))
        value = self.by_slug.get(slug)
        return copy.deepcopy(value) if isinstance(value, dict) else None

    def lookup_by_isbn(self, isbn13: str) -> dict[str, Any] | None:
        self.calls.append(("isbn", isbn13))
        value = self.by_isbn.get(isbn13)
        return copy.deepcopy(value) if isinstance(value, dict) else None

    def search_books(self, query: str, limit: int = 5) -> list[dict[str, Any]]:
        self.calls.append(("search", query))
        if self.search_error is not None:
            raise self.search_error
        return copy.deepcopy(self.search.get(query, []))

    def list_series_books(self, series_id: int) -> list[dict[str, Any]]:
        self.calls.append(("series", series_id))
        if self.series_error is not None:
            raise self.series_error
        return copy.deepcopy(self.series.get(series_id, []))

    def list_author_books(self, author_id: int) -> list[dict[str, Any]]:
        self.calls.append(("author", author_id))
        return copy.deepcopy(self.authors.get(author_id, []))


class FakeTransport:
    def __init__(self, handler: Any) -> None:
        self.handler = handler
        self.calls: list[dict[str, Any]] = []

    def request_json(
        self,
        method: str,
        url: str,
        headers: dict[str, str] | None = None,
        body: Any = None,
    ) -> Any:
        self.calls.append(
            {
                "method": method,
                "url": url,
                "headers": dict(headers or {}),
                "body": body,
            }
        )
        return self.handler(method, url, headers or {}, body)


class FollowerTestCase(unittest.TestCase):
    def setUp(self) -> None:
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.tempdir = Path(temp.name)
        self.state_path = self.tempdir / "state.json"
        self.today = date(2026, 12, 28)

    def run_follower(
        self,
        bookorbit: Any,
        hardcover: Any,
        *,
        today: date | None = None,
        dry_run: bool = False,
        fill_gaps: list[str] | None = None,
    ) -> None:
        follower.Follower(
            bookorbit,
            hardcover,
            self.state_path,
            today=today or self.today,
            dry_run=dry_run,
            fill_gaps=fill_gaps or [],
        ).run()

    def read_state(self) -> dict[str, Any]:
        return json.loads(self.state_path.read_text(encoding="utf-8"))

    def write_state(self, state: dict[str, Any]) -> None:
        self.state_path.write_text(json.dumps(state), encoding="utf-8")

    def standard_series_setup(
        self,
        rows: list[dict[str, Any]],
        *,
        ebook_books: list[dict[str, Any]] | None = None,
        audio_books: list[dict[str, Any]] | None = None,
        availability: Any = None,
        series_books: dict[int, list[dict[str, Any]]] | None = None,
    ) -> tuple[FakeBookOrbit, FakeHardcover]:
        follow = follow_hardcover_book()
        hardcover = FakeHardcover(
            by_slug={"saga-follow": follow},
            series={500: rows},
        )
        bookorbit = FakeBookOrbit(
            collection_books={
                1: (ebook_books if ebook_books is not None else [make_follow_book(1)]),
                2: audio_books or [],
            },
            availability=availability,
            series_books=series_books,
        )
        return bookorbit, hardcover


class FilterTests(FollowerTestCase):
    def test_filters_compilation_partial_canonical_and_language(self) -> None:
        good = make_book(
            101,
            "good",
            "Good Book",
            editions=[make_edition(isbn13="9780000000001")],
        )
        rows = [
            make_series_row(good, 1),
            make_series_row(make_book(102, "comp", "Compiled", compilation=True), 2),
            make_series_row(make_book(103, "omnibus", "Saga Omnibus"), 3),
            make_series_row(make_book(104, "partial", "Partial Book", partial=True), 4),
            make_series_row(
                make_book(105, "dupe", "Canonical Dupe", canonical_id=99), 5
            ),
            make_series_row(
                make_book(
                    106,
                    "frac",
                    "Fractional",
                    editions=[make_edition(isbn13="9780000000003")],
                ),
                "2.5",
            ),
            make_series_row(
                make_book(
                    107,
                    "french",
                    "French Book",
                    editions=[make_edition(language="fr", isbn13="9780000000002")],
                ),
                6,
            ),
            make_series_row(
                make_book(108, "rowcomp", "Row Compilation"), 7, compilation=True
            ),
            make_series_row(make_book(109, "negative", "Negative Position"), -1),
            make_series_row(
                make_book(110, "unparseable", "Unparseable Position"), "abc"
            ),
        ]
        bookorbit, hardcover = self.standard_series_setup(rows)
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls],
            ["Good Book", "Fractional"],
        )
        by_title = {call["title"]: call for call in bookorbit.create_calls}
        self.assertEqual(by_title["Good Book"]["seriesIndex"], 1)
        self.assertEqual(by_title["Fractional"]["seriesName"], "Saga")
        self.assertNotIn("seriesIndex", by_title["Fractional"])
        output = "\n".join(logs.output)
        self.assertIn("compilation", output)
        self.assertIn("partial book", output)
        self.assertIn("canonical duplicate", output)
        self.assertIn("non-English editions", output)
        self.assertIn("negative series position", output)
        self.assertIn("missing or invalid series position", output)
        self.assertNotIn("fractional series position", output)

    def test_duplicate_position_keeps_most_popular_book(self) -> None:
        low = make_book(
            201, "low", "Low Popularity", users_count=5, editions=[make_edition()]
        )
        high = make_book(
            202, "high", "High Popularity", users_count=50, editions=[make_edition()]
        )
        rows = [make_series_row(low, 1), make_series_row(high, 1)]
        bookorbit, hardcover = self.standard_series_setup(rows)
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls],
            ["High Popularity"],
        )
        self.assertIn("duplicate series position", "\n".join(logs.output))

    def test_duplicate_fractional_position_keeps_most_popular_book(self) -> None:
        low = make_book(
            211,
            "low-frac",
            "Low Fractional",
            users_count=5,
            editions=[make_edition(isbn13="9780000000211")],
        )
        high = make_book(
            212,
            "high-frac",
            "High Fractional",
            users_count=50,
            editions=[make_edition(isbn13="9780000000212")],
        )
        rows = [make_series_row(low, "2.5"), make_series_row(high, "2.5")]
        bookorbit, hardcover = self.standard_series_setup(rows)
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls],
            ["High Fractional"],
        )
        self.assertNotIn("seriesIndex", bookorbit.create_calls[0])
        self.assertIn("duplicate series position 2.5", "\n".join(logs.output))


class DateAndStateTests(FollowerTestCase):
    def test_missing_and_year_only_dates_are_held_never_filed(self) -> None:
        missing = make_book(
            301,
            "missing",
            "Missing Date",
            editions=[
                make_edition(
                    release_date=None, release_year=None, isbn13="9780000000001"
                )
            ],
            book_release_date=None,
            book_release_year=None,
        )
        year_only = make_book(
            302,
            "year",
            "Year Only",
            editions=[
                make_edition(
                    release_date=None, release_year=2026, isbn13="9780000000002"
                )
            ],
            book_release_date=None,
            book_release_year=2026,
        )
        rows = [make_series_row(missing, 1), make_series_row(year_only, 2)]
        bookorbit, hardcover = self.standard_series_setup(rows)
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover)
        self.assertEqual(bookorbit.create_calls, [])
        state = self.read_state()
        self.assertEqual(state["held"]["301:ebook"]["date_status"], "missing")
        self.assertIsNone(state["held"]["301:ebook"]["release_date"])
        self.assertEqual(state["held"]["302:ebook"]["date_status"], "year_only")
        self.assertIsNone(state["held"]["302:ebook"]["release_date"])
        self.assertIn("Holding undated", "\n".join(logs.output))

    def test_held_fractional_entry_is_json_serialisable_and_integer_state_loads(
        self,
    ) -> None:
        fractional = make_book(
            2051,
            "fractional-held",
            "Fractional Held",
            editions=[
                make_edition(
                    release_date="2027-03-01",
                    release_year=2027,
                    isbn13="9780000002051",
                )
            ],
        )
        whole = make_book(
            2052,
            "whole-held",
            "Whole Held",
            editions=[
                make_edition(
                    release_date="2027-03-01",
                    release_year=2027,
                    isbn13="9780000002052",
                )
            ],
        )
        rows = [
            make_series_row(fractional, "2.5"),
            make_series_row(whole, 2),
        ]
        self.write_state(
            {
                "version": 1,
                "held": {
                    "2052:ebook": {
                        "hardcover_book_id": 2052,
                        "media_kind": "ebook",
                        "title": "Whole Held",
                        "series_index": 2,
                        "bookorbit_series_indexes": {"10": [2]},
                        "release_date": "2027-03-01",
                        "date_status": "future",
                        "follow_keys": ["ebook:series:500"],
                        "held_since": "2026-12-01",
                    }
                },
            }
        )
        bookorbit, hardcover = self.standard_series_setup(rows)
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(bookorbit.create_calls, [])
        state = self.read_state()
        held = state["held"]
        self.assertEqual(held["2051:ebook"]["series_index"], "2.5")
        self.assertEqual(
            held["2051:ebook"]["bookorbit_series_indexes"], {"10": ["2.5"]}
        )
        self.assertEqual(held["2052:ebook"]["series_index"], 2)
        self.assertEqual(held["2052:ebook"]["bookorbit_series_indexes"], {"10": [2]})
        self.assertEqual(held["2052:ebook"]["held_since"], "2026-12-01")

    def test_future_date_held_then_filed_on_release(self) -> None:
        future_book = make_book(
            401,
            "future",
            "Future Book",
            editions=[
                make_edition(
                    release_date="2027-01-10",
                    release_year=2027,
                    isbn13="9780000000001",
                )
            ],
        )
        rows = [make_series_row(future_book, 1)]
        bookorbit, hardcover = self.standard_series_setup(rows)
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(bookorbit.create_calls, [])
        state = self.read_state()
        self.assertEqual(state["held"]["401:ebook"]["date_status"], "future")
        self.assertEqual(state["held"]["401:ebook"]["release_date"], "2027-01-10")

        self.run_follower(bookorbit, hardcover, today=date(2027, 1, 10))
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls], ["Future Book"]
        )
        state = self.read_state()
        self.assertIn("401:ebook", state["filed"])
        self.assertNotIn("401:ebook", state["held"])

    def test_held_date_edited_to_yesterday_is_filed(self) -> None:
        future_book = make_book(
            451,
            "future-edit",
            "Future Edit",
            editions=[
                make_edition(
                    release_date="2027-03-01",
                    release_year=2027,
                    isbn13="9780000000001",
                )
            ],
        )
        rows = [make_series_row(future_book, 1)]
        bookorbit, hardcover = self.standard_series_setup(rows)
        self.run_follower(bookorbit, hardcover)
        state = self.read_state()
        state["held"]["451:ebook"]["release_date"] = "2026-12-27"
        self.write_state(state)

        self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls], ["Future Edit"]
        )
        state = self.read_state()
        self.assertIn("451:ebook", state["filed"])
        self.assertNotIn("451:ebook", state["held"])

    def test_new_release_vs_older_gap_and_fill_gaps(self) -> None:
        new_book = make_book(
            501,
            "new",
            "New Release",
            editions=[
                make_edition(
                    release_date="2026-07-01",
                    release_year=2026,
                    isbn13="9780000000001",
                )
            ],
        )
        old_book = make_book(
            502,
            "old",
            "Older Gap",
            editions=[
                make_edition(
                    release_date="2026-01-01",
                    release_year=2026,
                    isbn13="9780000000002",
                )
            ],
        )
        rows = [make_series_row(new_book, 2), make_series_row(old_book, 1)]
        self.write_state(
            {
                "version": 1,
                "follows": {
                    "ebook:series:500": {
                        "target_key": "series:500",
                        "kind": "series",
                        "first_seen": "2026-06-01",
                        "bookorbit_series_ids": [10],
                    }
                },
            }
        )
        bookorbit, hardcover = self.standard_series_setup(rows)
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls], ["New Release"]
        )
        self.assertIn("before follow first-seen", "\n".join(logs.output))

        self.run_follower(bookorbit, hardcover, fill_gaps=["500"])
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls],
            ["New Release", "Older Gap"],
        )
        state = self.read_state()
        self.assertIn("501:ebook", state["filed"])
        self.assertIn("502:ebook", state["filed"])

    def test_invalid_fill_gaps_selector_fails(self) -> None:
        rows = [
            make_series_row(make_book(521, "only", "Only Book"), 1),
        ]
        bookorbit, hardcover = self.standard_series_setup(rows)
        with self.assertRaises(follower.FatalError):
            self.run_follower(bookorbit, hardcover, fill_gaps=["not-followed"])

    def test_filed_state_is_authoritative(self) -> None:
        book = make_book(601, "filed", "Already Filed")
        rows = [make_series_row(book, 1)]
        self.write_state(
            {
                "version": 1,
                "filed": {
                    "601:ebook": {
                        "hardcover_book_id": 601,
                        "media_kind": "ebook",
                        "title": "Already Filed",
                    }
                },
            }
        )
        bookorbit, hardcover = self.standard_series_setup(rows)
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover)
        self.assertEqual(bookorbit.create_calls, [])
        self.assertEqual(bookorbit.availability_calls, [])
        self.assertIn("already filed", "\n".join(logs.output))

    def test_empty_and_unknown_state_sections_are_tolerated(self) -> None:
        self.write_state(
            {
                "filed": {"999:ebook": {"hardcover_book_id": 999}},
                "custom_future_section": {"keep": True},
            }
        )
        book = make_book(651, "tol", "Tolerant State")
        rows = [make_series_row(book, 1)]
        bookorbit, hardcover = self.standard_series_setup(rows)
        self.run_follower(bookorbit, hardcover)
        state = self.read_state()
        self.assertEqual(state["version"], 1)
        self.assertEqual(state["custom_future_section"], {"keep": True})
        self.assertIn("999:ebook", state["filed"])
        self.assertIn("651:ebook", state["filed"])

    def test_corrupt_state_fails_instead_of_refiling(self) -> None:
        self.state_path.write_text("{not-json", encoding="utf-8")
        bookorbit, hardcover = self.standard_series_setup(
            [make_series_row(make_book(661, "bad-state", "Book"), 1)]
        )
        with self.assertLogs("bookorbit-follower", level="ERROR"):
            rc = follower.main(
                [],
                bookorbit=bookorbit,
                hardcover=hardcover,
                state_path=self.state_path,
                today=self.today,
            )
        self.assertEqual(rc, 1)
        self.assertEqual(bookorbit.create_calls, [])


class MediaKindTests(FollowerTestCase):
    def test_same_book_in_both_lists_files_independent_requests(self) -> None:
        dual = make_book(
            701,
            "dual",
            "Dual Book",
            editions=[
                make_edition(
                    edition_id=1,
                    release_date="2026-12-28",
                    release_year=2026,
                    isbn13="9780000000011",
                    audio=False,
                    format_id=4,
                    edition_format="ebook",
                ),
                make_edition(
                    edition_id=2,
                    release_date="2026-12-28",
                    release_year=2026,
                    isbn13="9780000000028",
                    audio=True,
                ),
            ],
        )
        follow = follow_hardcover_book()
        hardcover = FakeHardcover(
            by_slug={"saga-follow": follow},
            series={500: [make_series_row(dual, 1)]},
        )
        card = make_follow_book(10, title="Dual Book")
        bookorbit = FakeBookOrbit(collection_books={1: [card], 2: [card]})
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(len(bookorbit.create_calls), 2)
        by_kind = {call["mediaKind"]: call for call in bookorbit.create_calls}
        self.assertEqual(set(by_kind), {"ebook", "audiobook"})
        self.assertEqual(by_kind["ebook"]["isbn13"], "9780000000011")
        self.assertEqual(by_kind["audiobook"]["isbn13"], "9780000000028")
        state = self.read_state()
        self.assertIn("701:ebook", state["filed"])
        self.assertIn("701:audiobook", state["filed"])
        self.assertEqual(
            {c["mediaKind"] for c in bookorbit.create_calls},
            {"ebook", "audiobook"},
        )
        self.assertEqual(hardcover.calls.count(("series", 500)), 1)

    def test_audiobook_uses_audio_edition_date_and_holds_when_missing(self) -> None:
        audio_good = make_book(
            801,
            "audio-good",
            "Audio Good",
            editions=[
                make_edition(
                    release_date="2027-06-01",
                    release_year=2027,
                    isbn13="9780000000011",
                    audio=False,
                ),
                make_edition(
                    edition_id=2,
                    release_date="2026-12-01",
                    release_year=2026,
                    isbn13="9780000000028",
                    audio=True,
                ),
            ],
        )
        audio_missing_date = make_book(
            802,
            "audio-missing",
            "Audio Missing Date",
            editions=[
                make_edition(
                    edition_id=2,
                    release_date=None,
                    release_year=None,
                    isbn13="9780000000035",
                    audio=True,
                )
            ],
            book_release_date=None,
            book_release_year=None,
        )
        audio_none = make_book(
            803,
            "audio-none",
            "No Audio Edition",
            editions=[
                make_edition(
                    edition_id=1,
                    release_date="2026-12-28",
                    release_year=2026,
                    isbn13="9780000000042",
                    audio=False,
                )
            ],
        )
        rows = [
            make_series_row(audio_good, 1),
            make_series_row(audio_missing_date, 2),
            make_series_row(audio_none, 3),
        ]
        self.write_state(
            {
                "version": 1,
                "follows": {
                    "audiobook:series:500": {
                        "target_key": "series:500",
                        "kind": "series",
                        "first_seen": "2026-01-01",
                        "bookorbit_series_ids": [10],
                    }
                },
            }
        )
        bookorbit, hardcover = self.standard_series_setup(
            rows,
            ebook_books=[],
            audio_books=[make_follow_book(20, title="Audio Follow")],
        )
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls], ["Audio Good"]
        )
        payload = bookorbit.create_calls[0]
        self.assertEqual(payload["mediaKind"], "audiobook")
        self.assertEqual(payload["isbn13"], "9780000000028")
        self.assertEqual(payload["publishedYear"], 2026)
        state = self.read_state()
        self.assertEqual(state["held"]["802:audiobook"]["date_status"], "missing")
        self.assertEqual(
            state["held"]["803:audiobook"]["date_status"], "no_audio_edition"
        )


class OwnershipTests(FollowerTestCase):
    def test_availability_and_series_position_ownership(self) -> None:
        books = [
            make_book(901, "one", "Owned Book"),
            make_book(902, "two", "Requested Book"),
            make_book(903, "three", "Series Owned"),
            make_book(904, "four", "Should File"),
        ]
        rows = [make_series_row(book, index) for index, book in enumerate(books, 1)]
        availability = {
            "one": {"ownedBookId": 55, "existingRequestId": None},
            "two": {"ownedBookId": None, "existingRequestId": 66},
            "three": {"ownedBookId": None, "existingRequestId": None},
            "four": {"ownedBookId": None, "existingRequestId": None},
        }
        series_books = {
            10: [
                make_series_card(3, media_kind="ebook"),
                make_series_card("1.0", media_kind="audiobook"),
            ]
        }
        bookorbit, hardcover = self.standard_series_setup(
            rows, availability=availability, series_books=series_books
        )
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls],
            ["Should File"],
        )
        self.assertEqual(len(bookorbit.availability_calls), 1)
        self.assertEqual(len(bookorbit.availability_calls[0]), 4)
        self.assertIn(10, bookorbit.series_calls)
        output = "\n".join(logs.output)
        self.assertIn("already owned", output)
        self.assertIn("already requested", output)
        self.assertIn("series position 3 already in BookOrbit", output)

    def test_owned_fractional_position_blocks_request(self) -> None:
        fractional = make_book(921, "frac-owned", "Fractional Owned")
        rows = [make_series_row(fractional, "2.5")]
        bookorbit, hardcover = self.standard_series_setup(
            rows,
            series_books={10: [make_series_card("2.5", media_kind="ebook")]},
        )
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover)
        self.assertEqual(bookorbit.create_calls, [])
        self.assertIn(
            "series position 2.5 already in BookOrbit",
            "\n".join(logs.output),
        )

    def test_fractional_position_does_not_match_owned_integer_position(self) -> None:
        fractional = make_book(922, "frac-unowned", "Fractional Unowned")
        rows = [make_series_row(fractional, "2.5")]
        bookorbit, hardcover = self.standard_series_setup(
            rows,
            series_books={10: [make_series_card(2, media_kind="ebook")]},
        )
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls],
            ["Fractional Unowned"],
        )
        self.assertNotIn("seriesIndex", bookorbit.create_calls[0])

    def test_integer_position_does_not_match_owned_fractional_position(self) -> None:
        whole = make_book(923, "whole-unowned", "Whole Unowned")
        rows = [make_series_row(whole, 2)]
        bookorbit, hardcover = self.standard_series_setup(
            rows,
            series_books={10: [make_series_card("2.5", media_kind="ebook")]},
        )
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls],
            ["Whole Unowned"],
        )
        self.assertEqual(bookorbit.create_calls[0]["seriesIndex"], 2)

    def test_availability_batches_at_fifty_items(self) -> None:
        rows = [
            make_series_row(
                make_book(
                    1000 + position,
                    f"batch-{position}",
                    f"Batch {position}",
                    editions=[
                        make_edition(
                            release_date="2026-12-28",
                            release_year=2026,
                            isbn13=f"978{position:010d}",
                        )
                    ],
                ),
                position,
            )
            for position in range(1, 56)
        ]
        bookorbit, hardcover = self.standard_series_setup(rows)
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [len(batch) for batch in bookorbit.availability_calls], [50, 5]
        )
        self.assertEqual(len(bookorbit.create_calls), 55)


class PayloadTests(FollowerTestCase):
    def test_fractional_series_position_omits_series_index(self) -> None:
        book = make_book(
            1111,
            "fractional-slug",
            "Fractional Book",
            series_position="2.5",
            editions=[make_edition(isbn13="9780000001111")],
        )
        rows = [make_series_row(book, "2.5")]
        bookorbit, hardcover = self.standard_series_setup(rows)
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(len(bookorbit.create_calls), 1)
        payload = bookorbit.create_calls[0]
        self.assertEqual(payload["seriesName"], "Saga")
        self.assertNotIn("seriesIndex", payload)

    def test_filing_payload_uses_exact_dto_fields_and_slug(self) -> None:
        book = make_book(
            1101,
            "payload-slug",
            "Payload Book",
            authors=((7, "Author One"), (8, "Author Two")),
            editions=[
                make_edition(
                    edition_id=1,
                    release_date="2026-12-20",
                    release_year=2026,
                    language="fr",
                    isbn13="9789999999999",
                ),
                make_edition(
                    edition_id=2,
                    release_date="2026-12-28",
                    release_year=2026,
                    language="en",
                    isbn13="9781234567897",
                    isbn10="123456789X",
                    format_id=4,
                    edition_format="ebook",
                ),
            ],
        )
        rows = [make_series_row(book, 2)]
        bookorbit, hardcover = self.standard_series_setup(rows)
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(len(bookorbit.create_calls), 1)
        payload = bookorbit.create_calls[0]
        self.assertEqual(
            payload,
            {
                "title": "Payload Book",
                "authors": ["Author One", "Author Two"],
                "seriesName": "Saga",
                "seriesIndex": 2,
                "isbn13": "9781234567897",
                "publishedYear": 2026,
                "providerKey": "hardcover",
                "providerId": "payload-slug",
                "metadataSources": [
                    {
                        "providerKey": "hardcover",
                        "providerId": "payload-slug",
                        "providerLabel": "Hardcover",
                        "isbn10": "123456789X",
                        "isbn13": "9781234567897",
                    }
                ],
                "mediaKind": "ebook",
            },
        )
        self.assertIsInstance(payload["seriesIndex"], int)
        self.assertNotEqual(payload["providerId"], "1101")


class ResolutionTests(FollowerTestCase):
    def test_resolve_numeric_hardcover_id_and_cache_across_runs(self) -> None:
        follow_hc = follow_hardcover_book(book_id=1201, slug="numeric-follow")
        rows = [make_series_row(make_book(1202, "candidate", "Candidate"), 1)]
        hardcover = FakeHardcover(
            by_id={1201: follow_hc},
            series={500: rows},
        )
        card = make_follow_book(1201, hardcover_id="1201")
        bookorbit = FakeBookOrbit(collection_books={1: [card], 2: []})
        self.run_follower(bookorbit, hardcover)
        self.assertIn(("id", 1201), hardcover.calls)
        self.assertNotIn(("slug", "1201"), hardcover.calls)
        state = self.read_state()
        self.assertEqual(state["resolutions"]["1201"]["target"]["kind"], "series")

        cached_hardcover = FakeHardcover(series={500: rows})
        cached_bookorbit = FakeBookOrbit(collection_books={1: [card], 2: []})
        self.run_follower(cached_bookorbit, cached_hardcover)
        self.assertEqual(cached_hardcover.calls, [("series", 500)])

    def test_resolve_by_isbn_then_title_author(self) -> None:
        follow_hc = follow_hardcover_book(book_id=1301, slug="isbn-follow")
        rows = [make_series_row(make_book(1302, "isbn-candidate", "Candidate"), 1)]
        search_hc = follow_hardcover_book(book_id=1303, slug="search-follow")
        hardcover = FakeHardcover(
            by_isbn={"9780000000999": follow_hc},
            search={
                "Search Title Author One": [
                    {
                        "id": "1303",
                        "slug": "search-hit",
                        "title": "Search Title",
                        "author_names": ["Author One"],
                    }
                ]
            },
            by_id={1303: search_hc},
            series={500: rows},
        )
        cards = [
            make_follow_book(
                1301,
                title="ISBN Follow",
                hardcover_id=None,
                isbn13="978-0-00-000099-9",
            ),
            make_follow_book(
                1302,
                title="Search Title",
                hardcover_id=None,
                isbn13=None,
            ),
        ]
        bookorbit = FakeBookOrbit(collection_books={1: cards, 2: []})
        self.run_follower(bookorbit, hardcover)
        self.assertIn(("isbn", "9780000000999"), hardcover.calls)
        self.assertIn(("search", "Search Title Author One"), hardcover.calls)
        state = self.read_state()
        self.assertEqual(state["resolutions"]["1301"]["target"]["kind"], "series")
        self.assertEqual(state["resolutions"]["1302"]["target"]["kind"], "series")

    def test_author_follow_files_fractional_series_position_without_index(
        self,
    ) -> None:
        author_book = make_book(
            1421,
            "author-follow-frac",
            "Author Follow Fractional",
            series_id=None,
            authors=((77, "Real Author"),),
            featured=False,
        )
        author_work = make_book(
            1422,
            "author-work-frac",
            "Fractional Novella",
            series_id=500,
            series_slug="saga",
            series_name="Saga",
            series_position="2.5",
            authors=((77, "Real Author"),),
            editions=[make_edition(isbn13="9780000001422", release_date="2026-12-28")],
        )
        hardcover = FakeHardcover(
            by_slug={"author-follow-frac": author_book},
            authors={77: [author_work]},
        )
        card = make_follow_book(
            1421,
            title="Author Follow Fractional",
            hardcover_id="author-follow-frac",
            series_id=None,
            series_name=None,
            authors=("Real Author",),
        )
        bookorbit = FakeBookOrbit(collection_books={1: [card], 2: []})
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls],
            ["Fractional Novella"],
        )
        payload = bookorbit.create_calls[0]
        self.assertEqual(payload["seriesName"], "Saga")
        self.assertNotIn("seriesIndex", payload)

    def test_author_follow_and_single_unresolvable_follow_continues(self) -> None:
        author_book = make_book(
            1401,
            "author-follow",
            "Author Followed Book",
            series_id=None,
            authors=((77, "Real Author"),),
            featured=False,
        )
        author_work = make_book(
            1402,
            "author-work",
            "New Author Work",
            series_id=None,
            authors=((77, "Real Author"),),
            featured=False,
            editions=[make_edition(isbn13="9780000000777", release_date="2026-12-28")],
        )
        hardcover = FakeHardcover(
            by_slug={
                "author-follow": author_book,
                "does-not-exist": None,
            },
            series={},
            authors={77: [author_work]},
        )
        good_card = make_follow_book(
            1401,
            title="Author Followed Book",
            hardcover_id="author-follow",
            series_id=None,
            series_name=None,
            authors=("Real Author",),
        )
        bad_card = make_follow_book(
            1402,
            title="Unresolvable Follow",
            hardcover_id="does-not-exist",
            series_id=None,
            series_name=None,
            authors=("Nobody",),
        )
        bookorbit = FakeBookOrbit(collection_books={1: [good_card, bad_card], 2: []})
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover)
        self.assertIn("unresolved follow", "\n".join(logs.output))
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls],
            ["New Author Work"],
        )
        payload = bookorbit.create_calls[0]
        self.assertEqual(payload["authors"], ["Real Author"])
        self.assertEqual(payload["providerId"], "author-work")
        self.assertNotIn("seriesName", payload)
        state = self.read_state()
        self.assertEqual(state["resolutions"]["1401"]["target"]["kind"], "author")
        self.assertNotIn("1402", state["resolutions"])


class DryRunAndFailureTests(FollowerTestCase):
    def test_dry_run_writes_nothing_and_posts_nothing_to_bookorbit(self) -> None:
        rows = [make_series_row(make_book(1501, "dry", "Dry Run Book"), 1)]
        hardcover = FakeHardcover(
            by_slug={"saga-follow": follow_hardcover_book()},
            series={500: rows},
        )

        def handler(
            method: str,
            url: str,
            headers: dict[str, str],
            body: Any,
        ) -> Any:
            if method == "GET" and url.endswith("/api/v1/collections"):
                return [
                    {"id": 1, "name": "Following", "isOwner": True},
                    {"id": 2, "name": "Following (audio)", "isOwner": True},
                ]
            if method == "GET" and "/api/v1/collections/1/books" in url:
                return {
                    "items": [make_follow_book(1)],
                    "total": 1,
                    "page": 0,
                    "size": 100,
                }
            if method == "GET" and "/api/v1/collections/2/books" in url:
                return {"items": [], "total": 0, "page": 0, "size": 100}
            if method == "GET" and "/api/v1/series/10/books" in url:
                return {"items": [], "total": 0, "page": 0, "size": 100}
            if method == "POST" and url.split("?")[0].endswith(
                "/api/v1/book-requests/availability"
            ):
                items = body["items"]
                return [
                    {
                        "ownedBookId": None,
                        "existingRequestId": None,
                        "existingRequestStatus": None,
                        "alreadySubscribed": False,
                    }
                    for _ in items
                ]
            raise AssertionError(f"unexpected request {method} {url}")

        transport = FakeTransport(handler)
        bookorbit = follower.BookOrbitClient(
            "http://127.0.0.1:3017", "secret-key", transport
        )
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            rc = follower.main(
                ["--dry-run"],
                bookorbit=bookorbit,
                hardcover=hardcover,
                state_path=self.state_path,
                today=self.today,
            )
        self.assertEqual(rc, 0)
        self.assertFalse(self.state_path.exists())
        self.assertFalse((self.tempdir / "state.lock").exists())
        availability_calls = [
            call
            for call in transport.calls
            if call["method"] == "POST"
            and call["url"].split("?")[0].endswith("/api/v1/book-requests/availability")
        ]
        create_calls = [
            call
            for call in transport.calls
            if call["method"] == "POST"
            and call["url"].split("?")[0].endswith("/api/v1/book-requests")
        ]
        self.assertEqual(len(availability_calls), 1)
        self.assertEqual(create_calls, [])
        self.assertIn("dry-run: would file", "\n".join(logs.output))

    def test_bookorbit_401_fails_unit_without_leaking_key(self) -> None:
        def handler(
            method: str,
            url: str,
            headers: dict[str, str],
            body: Any,
        ) -> Any:
            raise follower.HttpError(401, url)

        transport = FakeTransport(handler)
        bookorbit = follower.BookOrbitClient(
            "http://127.0.0.1:3017", "secret-bok-key", transport
        )
        hardcover = FakeHardcover()
        with self.assertLogs("bookorbit-follower", level="ERROR") as logs:
            rc = follower.main(
                [],
                bookorbit=bookorbit,
                hardcover=hardcover,
                state_path=self.state_path,
                today=self.today,
            )
        self.assertEqual(rc, 1)
        output = "\n".join(logs.output)
        self.assertIn("BookOrbit rejected the API key", output)
        self.assertNotIn("secret-bok-key", output)

    def test_hardcover_401_fails_unit_without_leaking_token(self) -> None:
        def handler(
            method: str,
            url: str,
            headers: dict[str, str],
            body: Any,
        ) -> Any:
            raise follower.HttpError(401, url)

        transport = FakeTransport(handler)
        hardcover = follower.HardcoverClient("secret-hardcover-token", transport)
        bookorbit = FakeBookOrbit(collection_books={1: [make_follow_book(1)], 2: []})
        with self.assertLogs("bookorbit-follower", level="ERROR") as logs:
            rc = follower.main(
                [],
                bookorbit=bookorbit,
                hardcover=hardcover,
                state_path=self.state_path,
                today=self.today,
            )
        self.assertEqual(rc, 1)
        output = "\n".join(logs.output)
        self.assertIn("Hardcover rejected the API token", output)
        self.assertNotIn("secret-hardcover-token", output)

    def test_missing_required_collection_fails_unit(self) -> None:
        bookorbit = FakeBookOrbit(
            collections=[{"id": 1, "name": "Following", "isOwner": True}]
        )
        hardcover = FakeHardcover()
        with self.assertLogs("bookorbit-follower", level="ERROR") as logs:
            rc = follower.main(
                [],
                bookorbit=bookorbit,
                hardcover=hardcover,
                state_path=self.state_path,
                today=self.today,
            )
        self.assertEqual(rc, 1)
        self.assertIn("Following (audio)", "\n".join(logs.output))
        self.assertFalse(self.state_path.exists())


class FixCycleTests(FollowerTestCase):
    def test_owned_ebook_does_not_hide_audiobook(self) -> None:
        book = make_book(
            1601,
            "audio-candidate",
            "Audio Candidate",
            editions=[
                make_edition(
                    audio=True,
                    isbn13="9780000001601",
                    release_date="2026-12-28",
                )
            ],
        )
        bookorbit, hardcover = self.standard_series_setup(
            [make_series_row(book, 1)],
            ebook_books=[],
            audio_books=[make_follow_book(20, title="Audio Follow")],
            series_books={10: [make_series_card(1, media_kind="ebook")]},
        )
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls],
            ["Audio Candidate"],
        )
        self.assertEqual(bookorbit.create_calls[0]["mediaKind"], "audiobook")

    def test_owned_audiobook_does_not_hide_ebook(self) -> None:
        book = make_book(
            1602,
            "ebook-candidate",
            "Ebook Candidate",
            editions=[
                make_edition(
                    audio=False,
                    isbn13="9780000001602",
                    release_date="2026-12-28",
                )
            ],
        )
        bookorbit, hardcover = self.standard_series_setup(
            [make_series_row(book, 1)],
            series_books={10: [make_series_card(1, media_kind="audiobook")]},
        )
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls],
            ["Ebook Candidate"],
        )
        self.assertEqual(bookorbit.create_calls[0]["mediaKind"], "ebook")

    def test_ebook_backlist_reissues_are_skipped_in_both_orderings(self) -> None:
        older = make_edition(
            edition_id=1,
            release_date="2010-05-01",
            release_year=2010,
            isbn13="9780000001901",
        )
        reissue = make_edition(
            edition_id=2,
            release_date="2026-12-28",
            release_year=2026,
            isbn13="9780000001902",
            format_id=4,
        )
        print_edition = make_edition(
            edition_id=3,
            release_date="1995-05-01",
            release_year=1995,
            isbn13="9780000001903",
            format_id=1,
            edition_format="hardcover",
        )
        new_ebook = make_edition(
            edition_id=4,
            release_date="2026-12-28",
            release_year=2026,
            isbn13="9780000001904",
            format_id=4,
        )
        reissue_b = make_edition(
            edition_id=5,
            release_date="2026-12-28",
            release_year=2026,
            isbn13="9780000001905",
            format_id=4,
        )
        older_b = make_edition(
            edition_id=6,
            release_date="2010-05-01",
            release_year=2010,
            isbn13="9780000001906",
        )
        rows = [
            make_series_row(
                make_book(
                    1901,
                    "reissue-a",
                    "Reissue A",
                    editions=[older, reissue],
                ),
                1,
            ),
            make_series_row(
                make_book(
                    1902,
                    "reissue-b",
                    "Reissue B",
                    editions=[reissue_b, older_b],
                ),
                2,
            ),
            make_series_row(
                make_book(
                    1903,
                    "old-work",
                    "Old Work",
                    editions=[new_ebook],
                    book_release_date="1995-05-01",
                    book_release_year=1995,
                ),
                3,
            ),
            make_series_row(
                make_book(
                    1904,
                    "print-reissue",
                    "Print Reissue",
                    editions=[print_edition, new_ebook],
                ),
                4,
            ),
        ]
        bookorbit, hardcover = self.standard_series_setup(rows)
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover)
        self.assertEqual(bookorbit.create_calls, [])
        self.assertEqual("\n".join(logs.output).count("before follow first-seen"), 4)

    def test_print_out_now_ebook_later_is_held_until_ebook_date(self) -> None:
        print_edition = make_edition(
            edition_id=1,
            release_date="2026-12-28",
            isbn13="9780000002001",
            format_id=1,
            edition_format="hardcover",
        )
        ebook = make_edition(
            edition_id=2,
            release_date="2027-03-01",
            release_year=2027,
            isbn13="9780000002002",
        )
        rows = [
            make_series_row(
                make_book(
                    2001, "print-first", "Print First", editions=[print_edition, ebook]
                ),
                1,
            ),
            make_series_row(
                make_book(
                    2002,
                    "ebook-listed",
                    "Ebook Listed",
                    editions=[ebook, print_edition],
                ),
                2,
            ),
        ]
        bookorbit, hardcover = self.standard_series_setup(rows)
        self.run_follower(bookorbit, hardcover)
        self.run_follower(bookorbit, hardcover, today=date(2027, 2, 28))
        self.assertEqual(bookorbit.create_calls, [])
        state = self.read_state()
        for key in ("2001:ebook", "2002:ebook"):
            self.assertEqual(state["held"][key]["date_status"], "future")
            self.assertEqual(state["held"][key]["release_date"], "2027-03-01")

        self.run_follower(bookorbit, hardcover, today=date(2027, 3, 1))
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls],
            ["Print First", "Ebook Listed"],
        )
        self.assertEqual(bookorbit.create_calls[0]["publishedYear"], 2027)

    def test_work_date_now_ebook_later_is_held_until_ebook_date(self) -> None:
        book = make_book(
            2011,
            "work-first",
            "Work First",
            editions=[
                make_edition(
                    release_date="2027-03-01",
                    release_year=2027,
                    isbn13="9780000002011",
                )
            ],
            book_release_date="2026-12-28",
            book_release_year=2026,
        )
        bookorbit, hardcover = self.standard_series_setup([make_series_row(book, 1)])
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(bookorbit.create_calls, [])
        held = self.read_state()["held"]["2011:ebook"]
        self.assertEqual(held["date_status"], "future")
        self.assertEqual(held["release_date"], "2027-03-01")

        self.run_follower(bookorbit, hardcover, today=date(2027, 3, 1))
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls], ["Work First"]
        )

    def test_undated_ebook_falls_back_to_print_then_work_date(self) -> None:
        undated_ebook = make_edition(
            edition_id=1,
            release_date=None,
            release_year=None,
            isbn13="9780000002021",
        )
        print_edition = make_edition(
            edition_id=2,
            release_date="2026-12-28",
            isbn13="9780000002022",
            format_id=1,
            edition_format="paperback",
        )
        rows = [
            make_series_row(
                make_book(
                    2021,
                    "print-date",
                    "Print Date",
                    editions=[undated_ebook, print_edition],
                ),
                1,
            ),
            make_series_row(
                make_book(
                    2022,
                    "work-date",
                    "Work Date",
                    editions=[undated_ebook],
                    book_release_date="2026-12-28",
                ),
                2,
            ),
        ]
        bookorbit, hardcover = self.standard_series_setup(rows)
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls],
            ["Print Date", "Work Date"],
        )

    def test_year_only_work_date_is_backlist_only_for_earlier_years(self) -> None:
        rows = [
            make_series_row(
                make_book(2031, "old-year", "Old Year", book_release_year=2010), 1
            ),
            make_series_row(
                make_book(2032, "same-year", "Same Year", book_release_year=2026), 2
            ),
        ]
        bookorbit, hardcover = self.standard_series_setup(rows)
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls], ["Same Year"]
        )
        self.assertIn("Skipping older release 'Old Year'", "\n".join(logs.output))

    def two_series_setup(
        self,
        *,
        sub_series_id: int,
        universe_id: int,
        series_books: dict[int, list[dict[str, Any]]],
    ) -> tuple[FakeBookOrbit, FakeHardcover]:
        """Follow a sub-series (#3) and its universe (#14) sharing one new book."""
        shared = make_book(2101, "shared", "Shared Book")
        universe = {"series_id": 600, "series_slug": "verse", "series_name": "Verse"}
        hardcover = FakeHardcover(
            by_slug={
                "sub-follow": make_book(9101, "sub-follow", "Sub Follow"),
                "verse-follow": make_book(
                    9102, "verse-follow", "Verse Follow", **universe
                ),
            },
            series={
                500: [make_series_row(shared, 3)],
                600: [make_series_row(shared, 14, **universe)],
            },
        )
        bookorbit = FakeBookOrbit(
            collection_books={
                1: [
                    make_follow_book(
                        1, hardcover_id="sub-follow", series_id=sub_series_id
                    ),
                    make_follow_book(
                        2,
                        hardcover_id="verse-follow",
                        series_id=universe_id,
                        series_name="Verse",
                    ),
                ]
            },
            series_books=series_books,
        )
        return bookorbit, hardcover

    def test_two_followed_series_compare_only_their_own_position(self) -> None:
        for sub_series_id, universe_id in ((10, 20), (20, 10)):
            with self.subTest(sub=sub_series_id, universe=universe_id):
                self.state_path.unlink(missing_ok=True)
                bookorbit, hardcover = self.two_series_setup(
                    sub_series_id=sub_series_id,
                    universe_id=universe_id,
                    series_books={
                        sub_series_id: [make_series_card(14)],
                        universe_id: [make_series_card(3)],
                    },
                )
                self.run_follower(bookorbit, hardcover)
                self.assertEqual(
                    [call["title"] for call in bookorbit.create_calls],
                    ["Shared Book"],
                )
                self.assertEqual(
                    set(bookorbit.series_calls), {sub_series_id, universe_id}
                )

    def test_two_followed_series_skip_when_either_owns_the_book(self) -> None:
        for sub_series_id, universe_id in ((10, 20), (20, 10)):
            for owner_id, position in ((sub_series_id, 3), (universe_id, 14)):
                with self.subTest(sub=sub_series_id, owner=owner_id):
                    self.state_path.unlink(missing_ok=True)
                    bookorbit, hardcover = self.two_series_setup(
                        sub_series_id=sub_series_id,
                        universe_id=universe_id,
                        series_books={owner_id: [make_series_card(position)]},
                    )
                    with self.assertLogs("bookorbit-follower", level="INFO") as logs:
                        self.run_follower(bookorbit, hardcover)
                    self.assertEqual(bookorbit.create_calls, [])
                    self.assertIn(
                        f"series position {position} already in BookOrbit "
                        f"(series {owner_id})",
                        "\n".join(logs.output),
                    )

    def test_held_entry_keeps_position_per_bookorbit_series(self) -> None:
        bookorbit, hardcover = self.two_series_setup(
            sub_series_id=20, universe_id=10, series_books={}
        )
        for rows in hardcover.series.values():
            rows[0]["book"]["editions"] = [
                make_edition(release_date="2027-03-01", release_year=2027)
            ]
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            self.read_state()["held"]["2101:ebook"]["bookorbit_series_indexes"],
            {"10": [14], "20": [3]},
        )

    def test_ebook_from_audio_only_work_is_held(self) -> None:
        book = make_book(
            1951,
            "audio-only-work",
            "Audio Only Work",
            editions=[
                make_edition(
                    audio=True,
                    isbn13="9780000001951",
                    release_date="2026-12-28",
                )
            ],
        )
        bookorbit, hardcover = self.standard_series_setup([make_series_row(book, 1)])
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover)
        self.assertEqual(bookorbit.create_calls, [])
        state = self.read_state()
        self.assertEqual(state["held"]["1951:ebook"]["date_status"], "no_ebook_edition")
        self.assertIn("no_ebook_edition", "\n".join(logs.output))

    def test_audiobook_uses_earliest_audio_edition_in_both_orderings(
        self,
    ) -> None:
        old_a = make_edition(
            edition_id=1,
            audio=True,
            release_date="2012-05-01",
            release_year=2012,
            isbn13="9780000001961",
        )
        new_a = make_edition(
            edition_id=2,
            audio=True,
            release_date="2026-12-28",
            release_year=2026,
            isbn13="9780000001962",
        )
        old_b = make_edition(
            edition_id=3,
            audio=True,
            release_date="2012-05-01",
            release_year=2012,
            isbn13="9780000001963",
        )
        new_b = make_edition(
            edition_id=4,
            audio=True,
            release_date="2026-12-28",
            release_year=2026,
            isbn13="9780000001964",
        )
        rows = [
            make_series_row(
                make_book(
                    1961,
                    "audio-old-a",
                    "Audio Old A",
                    editions=[old_a, new_a],
                ),
                1,
            ),
            make_series_row(
                make_book(
                    1962,
                    "audio-old-b",
                    "Audio Old B",
                    editions=[new_b, old_b],
                ),
                2,
            ),
        ]
        bookorbit, hardcover = self.standard_series_setup(
            rows,
            ebook_books=[],
            audio_books=[make_follow_book(20, title="Audio Follow")],
        )
        self.run_follower(bookorbit, hardcover)
        self.assertEqual(bookorbit.create_calls, [])

    def test_held_entries_rejected_this_pass_are_dropped_not_filed(self) -> None:
        compilation = make_book(1801, "held-comp", "Held Compilation", compilation=True)
        negative = make_book(1802, "held-neg", "Held Negative")
        french = make_book(
            1803,
            "held-fr",
            "Held French",
            editions=[make_edition(language="fr", isbn13="9780000001803")],
        )
        valid = make_book(
            1805,
            "held-valid",
            "Held Valid",
            editions=[
                make_edition(
                    release_date="2027-03-01",
                    release_year=2027,
                    isbn13="9780000001805",
                )
            ],
        )
        rows = [
            make_series_row(compilation, 1),
            make_series_row(negative, -1.5),
            make_series_row(french, 2),
            make_series_row(valid, 3),
        ]
        held = {}
        for key, title in (
            ("1801:ebook", "Held Compilation"),
            ("1802:ebook", "Held Negative"),
            ("1803:ebook", "Held French"),
            ("1804:ebook", "No Longer Listed"),
            ("1805:ebook", "Held Valid"),
        ):
            held[key] = {
                "hardcover_book_id": int(key.split(":")[0]),
                "media_kind": "ebook",
                "title": title,
                "release_date": "2026-12-27",
                "date_status": "future",
                "follow_keys": ["ebook:series:500"],
            }
        self.write_state({"version": 1, "held": held})
        bookorbit, hardcover = self.standard_series_setup(rows)
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls], ["Held Valid"]
        )
        state = self.read_state()
        self.assertEqual(state["held"], {})
        output = "\n".join(logs.output)
        self.assertIn("Dropping held entry 1801:ebook", output)
        self.assertIn("Dropping held entry 1804:ebook", output)

    def test_dry_run_skips_owned_and_position_owned_books(self) -> None:
        books = [
            make_book(1701, "dry-owned", "Dry Owned"),
            make_book(1702, "dry-position", "Dry Position"),
            make_book(1703, "dry-file", "Dry File"),
        ]
        rows = [make_series_row(book, index) for index, book in enumerate(books, 1)]
        availability = {
            "dry-owned": {"ownedBookId": 55, "existingRequestId": None},
            "dry-position": {
                "ownedBookId": None,
                "existingRequestId": None,
            },
            "dry-file": {"ownedBookId": None, "existingRequestId": None},
        }
        bookorbit, hardcover = self.standard_series_setup(
            rows,
            availability=availability,
            series_books={10: [make_series_card(2, media_kind="ebook")]},
        )
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover, dry_run=True)
        self.assertEqual(bookorbit.create_calls, [])
        self.assertEqual(len(bookorbit.availability_calls), 1)
        self.assertEqual(len(bookorbit.availability_calls[0]), 3)
        self.assertFalse(self.state_path.exists())
        self.assertFalse((self.tempdir / "state.lock").exists())
        output = "\n".join(logs.output)
        self.assertIn("dry-run: would file", output)
        self.assertIn("Dry File", output)
        self.assertIn("already owned", output)
        self.assertIn("series position 2 already in BookOrbit", output)
        self.assertNotIn("would file ebook request for 'Dry Owned'", output)
        self.assertNotIn("would file ebook request for 'Dry Position'", output)

    def test_follow_basis_tracks_series_add_and_remove(self) -> None:
        card = make_follow_book(
            1501,
            title="Series Change",
            hardcover_id="series-change",
            series_id=None,
            series_name=None,
            authors=("Real Author",),
        )
        author_hc = make_book(
            1501,
            "series-change",
            "Series Change",
            series_id=None,
            authors=((7, "Real Author"),),
            featured=False,
        )
        series_hc = make_book(
            1501,
            "series-change",
            "Series Change",
            series_id=500,
            series_slug="saga",
            series_name="Saga",
            authors=((7, "Real Author"),),
        )
        card_with_series = make_follow_book(
            1501,
            title="Series Change",
            hardcover_id="series-change",
            series_id=10,
            series_name="Saga",
            authors=("Real Author",),
        )

        first_hc = FakeHardcover(by_slug={"series-change": author_hc})
        first_bo = FakeBookOrbit(collection_books={1: [card], 2: []})
        self.run_follower(first_bo, first_hc)
        state = self.read_state()
        self.assertIn("ebook:author:7", state["follows"])
        self.assertEqual(state["resolutions"]["1501"]["target"]["kind"], "author")

        second_hc = FakeHardcover(
            by_slug={"series-change": series_hc}, series={500: []}
        )
        second_bo = FakeBookOrbit(collection_books={1: [card_with_series], 2: []})
        self.run_follower(second_bo, second_hc)
        state = self.read_state()
        self.assertIn("ebook:series:500", state["follows"])
        self.assertNotIn("ebook:author:7", state["follows"])
        self.assertEqual(state["resolutions"]["1501"]["target"]["kind"], "series")

        third_hc = FakeHardcover(by_slug={"series-change": author_hc})
        third_bo = FakeBookOrbit(collection_books={1: [card], 2: []})
        self.run_follower(third_bo, third_hc)
        state = self.read_state()
        self.assertIn("ebook:author:7", state["follows"])
        self.assertNotIn("ebook:series:500", state["follows"])
        self.assertEqual(state["resolutions"]["1501"]["target"]["kind"], "author")

    def test_search_timeout_is_one_unresolved_follow_and_continues(self) -> None:
        good_hc = follow_hardcover_book()
        rows = [make_series_row(make_book(1551, "good-candidate", "Good Candidate"), 1)]
        hardcover = FakeHardcover(
            by_slug={"saga-follow": good_hc},
            series={500: rows},
            search_error=follower.HardcoverQueryError(
                "Hardcover GraphQL error: search timed out"
            ),
        )
        good_card = make_follow_book(1550)
        bad_card = make_follow_book(
            1552,
            title="Timeout Search",
            hardcover_id=None,
            isbn13=None,
            series_id=None,
            series_name=None,
        )
        bookorbit = FakeBookOrbit(collection_books={1: [good_card, bad_card], 2: []})
        with self.assertLogs("bookorbit-follower", level="INFO") as logs:
            self.run_follower(bookorbit, hardcover)
        self.assertEqual(
            [call["title"] for call in bookorbit.create_calls],
            ["Good Candidate"],
        )
        output = "\n".join(logs.output)
        self.assertIn("unresolved follow", output)
        self.assertIn("search timed out", output)

    def test_resolution_progress_saved_before_listing_failure(self) -> None:
        bookorbit = FakeBookOrbit(collection_books={1: [make_follow_book(1)], 2: []})
        hardcover = FakeHardcover(
            by_slug={"saga-follow": follow_hardcover_book()},
            series_error=follower.HardcoverQueryError("listing failed"),
        )
        with self.assertRaises(follower.FatalError):
            self.run_follower(bookorbit, hardcover)
        self.assertTrue(self.state_path.exists())
        state = self.read_state()
        self.assertEqual(state["resolutions"]["1"]["target"]["kind"], "series")
        self.assertEqual(
            state["follows"]["ebook:series:500"]["first_seen"],
            self.today.isoformat(),
        )

    def test_dry_run_listing_failure_writes_no_state(self) -> None:
        bookorbit = FakeBookOrbit(collection_books={1: [make_follow_book(1)], 2: []})
        hardcover = FakeHardcover(
            by_slug={"saga-follow": follow_hardcover_book()},
            series_error=follower.HardcoverQueryError("listing failed"),
        )
        with self.assertRaises(follower.FatalError):
            self.run_follower(bookorbit, hardcover, dry_run=True)
        self.assertFalse(self.state_path.exists())
        self.assertFalse((self.tempdir / "state.lock").exists())

    def test_hardcover_client_paces_requests(self) -> None:
        now = [0.0]
        sleeps: list[float] = []

        def clock() -> float:
            return now[0]

        def fake_sleep(seconds: float) -> None:
            sleeps.append(seconds)
            now[0] += seconds

        def handler(
            method: str,
            url: str,
            headers: dict[str, str],
            body: Any,
        ) -> Any:
            return {"data": {"books": []}}

        client = follower.HardcoverClient(
            "token",
            FakeTransport(handler),
            min_interval=1.0,
            sleep=fake_sleep,
            monotonic=clock,
        )
        client.lookup_by_id(1)
        client.lookup_by_id(2)
        client.lookup_by_id(3)
        self.assertEqual(sleeps, [1.0, 1.0])

    def test_hardcover_client_retries_retry_after_and_bounds_retries(
        self,
    ) -> None:
        sleeps: list[float] = []
        calls = {"count": 0}

        def retry_after_handler(
            method: str,
            url: str,
            headers: dict[str, str],
            body: Any,
        ) -> Any:
            calls["count"] += 1
            if calls["count"] == 1:
                raise follower.HttpError(429, url, "rate limited", retry_after=2.5)
            return {"data": {"books": []}}

        client = follower.HardcoverClient(
            "token",
            FakeTransport(retry_after_handler),
            min_interval=1.0,
            sleep=sleeps.append,
            monotonic=lambda: 0.0,
        )
        client.lookup_by_id(1)
        self.assertEqual(calls["count"], 2)
        self.assertIn(2.5, sleeps)

        fail_calls = {"count": 0}

        def always_503(
            method: str,
            url: str,
            headers: dict[str, str],
            body: Any,
        ) -> Any:
            fail_calls["count"] += 1
            raise follower.HttpError(503, url, "unavailable")

        failing_client = follower.HardcoverClient(
            "token",
            FakeTransport(always_503),
            min_interval=0.0,
            max_retries=2,
            sleep=lambda _seconds: None,
            monotonic=lambda: 0.0,
        )
        with self.assertRaises(follower.HardcoverQueryError):
            failing_client.lookup_by_id(1)
        self.assertEqual(fail_calls["count"], 3)

    def test_hardcover_graphql_error_is_query_error(self) -> None:
        def handler(
            method: str,
            url: str,
            headers: dict[str, str],
            body: Any,
        ) -> Any:
            return {"errors": [{"message": "search exceeded timeout"}]}

        client = follower.HardcoverClient(
            "token",
            FakeTransport(handler),
            min_interval=0.0,
            sleep=lambda _seconds: None,
            monotonic=lambda: 0.0,
        )
        with self.assertRaises(follower.HardcoverQueryError):
            client.search_books("title")

    def test_state_lock_is_exclusive(self) -> None:
        lock_path = self.tempdir / "state.lock"
        with (
            follower.state_lock(self.state_path),
            lock_path.open("a+", encoding="utf-8") as other,
            self.assertRaises(BlockingIOError),
        ):
            fcntl.flock(other.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        with lock_path.open("a+", encoding="utf-8") as other:
            fcntl.flock(other.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(other.fileno(), fcntl.LOCK_UN)


if __name__ == "__main__":
    unittest.main()
