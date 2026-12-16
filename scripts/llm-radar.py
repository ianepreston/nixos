#!/usr/bin/env python3
"""Collect, size and draft review-only local-LLM candidate issues.

This is intentionally stdlib-only. Network sources are leads, not authority:
only a primary Hugging Face config and an exact GGUF artifact can reach a draft.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import html.parser
import http.client
import io
import json
import math
import re
import subprocess
import urllib.parse
import urllib.request
from collections.abc import Callable
from datetime import UTC, datetime
from pathlib import Path
from typing import Any

# The SWE-bench leaderboard includes per-instance data and is already several
# MiB; cap all source and evidence responses while allowing it room to grow.
MAX_RESPONSE_BYTES = 16 * 1024 * 1024

SOURCES = {
    "livebench": "https://raw.githubusercontent.com/LiveBench/livebench.github.io/main/src/App.js",
    "aider-polyglot": "https://aider.chat/docs/leaderboards/",
    "swe-bench-verified": "https://raw.githubusercontent.com/SWE-bench/swe-bench.github.io/master/data/leaderboards.json",
    "bfcl": "https://gorilla.cs.berkeley.edu/leaderboard.html",
    "ocrbench-v2": "https://huggingface.co/spaces/ling99/OCRBench-v2-leaderboard/raw/main/OCRBench_en.csv",
    "olmocr-bench": "https://raw.githubusercontent.com/allenai/olmocr/main/README.md",
    # Open-vocabulary release lead source (#1198): trending repos collapsed
    # to their original model, unscored.
    "hf-releases": "https://huggingface.co/api/models",
}
# The tracked shortlist policy (#779): per-source thresholds and caps, the
# review-size envelope, cited family sizes and per-alias incumbent comparators.
POLICY = json.loads(Path(__file__).with_name("llm-radar-policy.json").read_text())
SOURCE_POLICIES = POLICY["sources"]
OPEN_WEIGHT_TOKENS = tuple(POLICY["openWeightTokens"])
# Explicit headroom for compute/graph buffers in every residency estimate.
COMPUTE_RESERVE_BYTES = 1024**3
# Config `model_type`s whose KV cache is plain (grouped-query) attention, so
# 2 x layers x kv_heads x head_dim x bytes is the right per-token cost. Any
# other type is unfamiliar and goes to manual review rather than being sized.
STANDARD_KV_MODEL_TYPES = frozenset(
    {
        "granite",
        "llama",
        "ministral",
        "ministral3",
        "mistral",
        "olmo2",
        "phi3",
        "qwen2",
        "qwen3",
        "qwen3_vl_text",
    }
)
# Sub-configs that hold the language model's dimensions in multimodal repos.
TEXT_SUBCONFIGS = ("text_config", "llm_config", "language_config")
CACHE_BYTES = {
    "f32": 4,
    "f16": 2,
    "bf16": 2,
    "q8_0": 1,
    "q5_0": 0.625,
    "q5_1": 0.625,
    "q4_0": 0.5,
    "q4_1": 0.5,
    "iq4_nl": 0.5,
}


class TableText(html.parser.HTMLParser):
    """Small, dependency-free table reader for leaderboard pages."""

    def __init__(self) -> None:
        super().__init__()
        self.rows: list[list[str]] = []
        self.row: list[str] | None = None
        self.cell: list[str] | None = None

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag == "tr":
            self.row = []
        elif tag in {"td", "th"} and self.row is not None:
            self.cell = []

    def handle_data(self, data: str) -> None:
        if self.cell is not None:
            self.cell.append(data)

    def handle_endtag(self, tag: str) -> None:
        if tag in {"td", "th"} and self.cell is not None and self.row is not None:
            self.row.append(" ".join("".join(self.cell).split()))
            self.cell = None
        elif tag == "tr" and self.row:
            self.rows.append(self.row)
            self.row = None


def fetch(url: str) -> Any:
    request = urllib.request.Request(url, headers={"User-Agent": "nixos-llm-radar/1"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            body = response.read(MAX_RESPONSE_BYTES + 1)
            if len(body) > MAX_RESPONSE_BYTES:
                raise OSError(f"response exceeds {MAX_RESPONSE_BYTES}-byte limit")
            return (
                json.loads(body)
                if "json" in response.headers.get("Content-Type", "")
                else body.decode()
            )
    except (OSError, http.client.HTTPException) as exc:
        raise OSError(f"{url}: {exc}") from exc


def fetch_json(url: str) -> Any:
    value = fetch(url)
    return json.loads(value) if isinstance(value, str) else value


def canonical_family(name: str) -> str:
    """Collapse provider/template variants without guessing an HF repository."""
    name = name.lower()
    name = re.sub(
        r"\((?:fc(?: thinking)?|prompt|chat|reasoner|diff|thinking|no think|api)\)",
        "",
        name,
    )
    name = re.sub(r"\b(chat|reasoner|diff|no think|thinking|api)\b", "", name)
    return " ".join(re.findall(r"[a-z0-9]+", name))


def likely_open_weight(name: str) -> bool:
    lowered = name.lower()
    return "+" not in name and any(token in lowered for token in OPEN_WEIGHT_TOKENS)


def percent(value: str) -> float | None:
    match = re.fullmatch(r"\s*(\d+(?:\.\d+)?)%\s*", value)
    return float(match.group(1)) if match else None


def number(value: Any) -> float | None:
    try:
        score = float(value)
    except (TypeError, ValueError):
        return None
    return score if math.isfinite(score) and 0 <= score <= 100 else None


def lead(
    source: str, url: str, name: str, label: str, score: float, **evidence: Any
) -> dict[str, Any]:
    return {
        "source": source,
        "sourceUrl": url,
        "family": name,
        "canonicalFamily": canonical_family(name),
        "role": SOURCE_POLICIES[source]["role"],
        "publishedScores": {label: score},
        **evidence,
    }


def csv_rows(data: Any, required: set[str]) -> list[dict[str, str]]:
    if not isinstance(data, str):
        raise ValueError("expected CSV text")  # noqa: TRY004 - preserve the existing ValueError contract
    reader = csv.DictReader(io.StringIO(data))
    if not reader.fieldnames or not required.issubset(reader.fieldnames):
        raise ValueError(f"CSV missing columns: {', '.join(sorted(required))}")
    return list(reader)


def livebench_leads(data: Any, categories: Any, url: str) -> list[dict[str, Any]]:
    if (
        not isinstance(categories, dict)
        or not categories
        or not all(
            isinstance(cols, list) and cols and all(isinstance(c, str) for c in cols)
            for cols in categories.values()
        )
    ):
        raise ValueError("invalid LiveBench category definitions")
    columns = {c for cols in categories.values() for c in cols}
    rows = csv_rows(data, {"model"} | columns)
    leads = []
    for row in rows:
        averages = []
        for cols in categories.values():
            values = [v for c in cols if (v := number(row.get(c))) is not None]
            if not values:
                break
            averages.append(sum(values) / len(values))
        if row.get("model") and len(averages) == len(categories):
            # The website averages category means, not the individual tasks.
            score = round(sum(averages) / len(averages), 2)
            leads.append(
                lead("livebench", url, row["model"], "LiveBench global average", score)
            )
    if not leads:
        raise ValueError("no model has a scored value in every LiveBench category")
    return leads


def swe_leads(data: Any, url: str) -> list[dict[str, Any]]:
    if not isinstance(data, dict) or not isinstance(data.get("leaderboards"), list):
        raise ValueError("missing leaderboards array")  # noqa: TRY004 - preserve the existing ValueError contract
    boards = [
        b
        for b in data["leaderboards"]
        if isinstance(b, dict) and b.get("name") == "Verified"
    ]
    if len(boards) != 1 or not isinstance(boards[0].get("results"), list):
        raise ValueError("missing unique Verified results")
    leads = []
    valid = 0
    for row in boards[0]["results"]:
        if not isinstance(row, dict) or not isinstance(row.get("model_display"), str):
            continue
        score = number(row.get("resolved"))
        if score is None or not isinstance(row.get("os_model"), bool):
            continue
        valid += 1
        tags = row.get("tags", [])
        model_tags = (
            [t[7:] for t in tags if isinstance(t, str) and t.startswith("Model: ")]
            if isinstance(tags, list)
            else []
        )
        if not row["os_model"] or len(model_tags) > 1:
            continue
        name = (
            model_tags[0].rstrip("/").rsplit("/", 1)[-1]
            if model_tags
            else row["model_display"]
        )
        if name and "+" not in name:
            leads.append(
                lead(
                    "swe-bench-verified",
                    url,
                    name,
                    "SWE-bench Verified resolved",
                    score,
                    agent=row.get("agent"),
                    submission=row.get("name"),
                )
            )
    if not valid:
        raise ValueError(
            "no Verified rows with model, resolved score and open-model flag"
        )
    return leads


def bfcl_leads(data: Any, url: str) -> list[dict[str, Any]]:
    rows = csv_rows(data, {"Model", "Overall Acc"})
    leads = []
    for row in rows:
        score = percent(row.get("Overall Acc", ""))
        if row.get("Model") and score is not None and number(score) is not None:
            leads.append(
                lead("bfcl", url, row["Model"], "BFCL v4 overall accuracy", score)
            )
    if not leads:
        raise ValueError("no BFCL rows with model and overall accuracy")
    return leads


def ocrbench_leads(data: Any, url: str) -> list[dict[str, Any]]:
    rows = csv_rows(data, {"Model", "Open Source", "Average Score"})
    leads = []
    valid = 0
    for row in rows:
        score = number(row.get("Average Score"))
        if (
            row.get("Model")
            and score is not None
            and row.get("Open Source") in {"Yes", "No"}
        ):
            valid += 1
            if row["Open Source"] == "Yes":
                leads.append(
                    lead(
                        "ocrbench-v2",
                        url,
                        row["Model"],
                        "OCRBench v2 English average",
                        score,
                    )
                )
    if not valid:
        raise ValueError(
            "no OCRBench English rows with model, score and open-source flag"
        )
    return leads


def olmocr_leads(data: Any, url: str) -> list[dict[str, Any]]:
    if (
        not isinstance(data, str)
        or "### Benchmark" not in data
        or "### Installation" not in data
    ):
        raise ValueError("olmOCR benchmark section missing")
    section = data.split("### Benchmark", 1)[1].split("### Installation", 1)[0]
    parser = TableText()
    parser.feed(section)
    headers = [
        row
        for row in parser.rows
        if len(row) == 10 and row[0] == "" and row[-1] == "Overall"
    ]
    if len(headers) != 1:
        raise ValueError("olmOCR benchmark table headers changed")
    leads = []
    for row in parser.rows:
        if len(row) != 10 or not row[0]:
            continue
        match = re.fullmatch(r"(\d+(?:\.\d+)?)±(?:\d+(?:\.\d+)?|\?)", row[-1])
        score = number(match.group(1)) if match else None
        if score is not None and not re.search(r"\bAPI\b", row[0], re.IGNORECASE):
            leads.append(
                lead(
                    "olmocr-bench",
                    url,
                    row[0].rstrip("*"),
                    "olmOCR-Bench overall",
                    score,
                )
            )
    if not leads:
        raise ValueError("no olmOCR overall scored rows")
    return leads


def base_models(tags: Any, relation: str) -> list[str]:
    """Parent repos an HF repo declares with `base_model:<relation>:<repo>`."""
    prefix = f"base_model:{relation}:"
    return [
        t[len(prefix) :]
        for t in (tags if isinstance(tags, list) else [])
        if isinstance(t, str) and t.startswith(prefix)
    ]


def repo_author(repo: str) -> str:
    return repo.split("/", 1)[0].lower()


def repo_filed(repo: str, issues: list[dict[str, Any]]) -> dict[str, Any] | None:
    """The first ledger issue whose body names `repo` as a whole repository id.

    HF ids are case-insensitive; `Qwen/Qwen3.8-27B` must not match inside
    `Qwen/Qwen3.8-27B-FP8` or `unsloth/Qwen3.8-27B-GGUF`.
    """
    pattern = re.compile(rf"(?<![\w.-]){re.escape(repo)}(?![\w.-])", re.IGNORECASE)
    return next((i for i in issues if pattern.search(i.get("body") or "")), None)


def hf_root(
    row: dict[str, Any], info: Callable[[str], dict[str, Any]], hops: int
) -> tuple[str, list[str]]:
    """Follow `base_model:quantized:` up to `hops` parents; return root and path.

    The listing row carries its own tags, so its first hop costs no request.
    A self-referencing or ambiguous (several parents) tag ends the walk there.
    """
    repo, tags, path = row["id"], row.get("tags"), [row["id"]]
    for _ in range(hops):
        parents = base_models(tags, "quantized")
        if len(parents) != 1 or parents[0] in path:
            break
        repo = parents[0]
        path.append(repo)
        tags = info(repo).get("tags")
    return repo, path


def hf_derivative(
    repo: str, info: Callable[[str], dict[str, Any]], hops: int
) -> str | None:
    """Why `repo` is someone else's derivative, or None for an original.

    A finetune whose base has the same HF author is the vendor's own
    post-training: it stays original, and its base is checked in turn. This
    is a lineage rule, not a list of organisations.
    """
    for _ in range(hops):
        tags = info(repo).get("tags")
        bases = [
            (relation, base)
            for relation in ("finetune", "merge", "adapter")
            for base in base_models(tags, relation)
        ]
        if not bases:
            return None
        relation, base = bases[0]
        if relation != "finetune" or len(bases) > 1:
            return f"{relation} of {base}"
        if repo_author(base) != repo_author(repo):
            return f"finetune of {base} by another author"
        repo = base
    return None


def hf_release_leads(
    listings: list[list[dict[str, Any]]],
    info: Callable[[str], dict[str, Any]],
    issues: list[dict[str, Any]],
    now: datetime,
) -> list[dict[str, Any]]:
    """Collapse trending HF repos to original releases; mark each root's fate.

    Every root gets one lead. Excluded roots (`unresolved`, `derivative`,
    `not-chat`, `stale`, `already-filed`) carry their status here, so the
    source cap in `review_leads` only counts releases still in contention.
    """
    policy = SOURCE_POLICIES["hf-releases"]
    hops = policy["maxLineageHops"]
    rows: dict[str, dict[str, Any]] = {}
    for listing in listings:
        if not isinstance(listing, list):
            raise ValueError("HF model listing is not a JSON array")  # noqa: TRY004 - the adapter contract raises ValueError
        for row in listing:
            if isinstance(row, dict) and isinstance(row.get("id"), str):
                score = row.get("trendingScore")
                if (
                    isinstance(score, bool)
                    or not isinstance(score, int | float)
                    or not math.isfinite(score)
                ):
                    score = 0
                row = row | {"trendingScore": score}
                kept = rows.get(row["id"])
                if kept is None or row["trendingScore"] > kept["trendingScore"]:
                    rows[row["id"]] = row
    if not rows:
        raise ValueError("no trending HF model rows")
    roots: dict[str, dict[str, Any]] = {}
    for row in sorted(rows.values(), key=lambda r: -r["trendingScore"]):
        try:
            root, _ = hf_root(row, info, hops)
            error = None
        except OSError as exc:
            root, error = row["id"], str(exc)
        entry = roots.setdefault(
            root, {"trendingScore": row["trendingScore"], "listed": [], "error": None}
        )
        entry["listed"].append(row["id"])
        entry["error"] = entry["error"] or error
    return [
        hf_root_lead(root, entry, rank, info, issues, now)
        for rank, (root, entry) in enumerate(roots.items(), start=1)
    ]


def hf_root_lead(
    root: str,
    entry: dict[str, Any],
    rank: int,
    info: Callable[[str], dict[str, Any]],
    issues: list[dict[str, Any]],
    now: datetime,
) -> dict[str, Any]:
    """One collapsed root as a lead, or as an excluded lead with its reason."""
    policy = SOURCE_POLICIES["hf-releases"]
    name = root.rsplit("/", 1)[-1]
    lead = {
        "source": "hf-releases",
        "sourceUrl": f"https://huggingface.co/{root}",
        "family": name,
        # A vendor's own -GGUF repo and its safetensors repo are one model.
        "canonicalFamily": canonical_family(
            re.sub(r"-gguf$", "", name, flags=re.IGNORECASE)
        ),
        "primaryRepo": root,
        "publishedScores": {},
        "trendingRank": rank,
        "trendingScore": entry["trendingScore"],
        "listedRepos": entry["listed"],
    }

    def excluded(reason: str, detail: str, **extra: Any) -> dict[str, Any]:
        return lead | extra | {"status": "excluded", "reason": reason, "detail": detail}

    if entry["error"]:
        return excluded("unresolved", entry["error"])
    try:
        facts = info(root)
        derivative = hf_derivative(root, info, policy["maxLineageHops"])
    except OSError as exc:
        return excluded("unresolved", str(exc))
    if facts.get("private") or facts.get("disabled"):
        return excluded("unresolved", "repository is private or disabled")
    if derivative:
        return excluded("derivative", derivative)
    pipeline = facts.get("pipeline_tag")
    roles = policy["pipelineRoles"].get(pipeline)
    if roles is None:
        return excluded("not-chat", f"pipeline tag {pipeline!r}")
    try:
        created = datetime.fromisoformat(facts["createdAt"])
    except (KeyError, TypeError, ValueError):
        return excluded("unresolved", "repository has no valid createdAt")
    if created.tzinfo is None:
        created = created.replace(tzinfo=UTC)
    lead |= {
        "roles": roles,
        "role": "+".join(roles),
        "modalities": ["text", "image"] if "vision" in roles else ["text"],
        "pipelineTag": pipeline,
        "createdAt": facts["createdAt"],
        "hfParams": hf_params(facts),
    }
    age = (now - created).days
    if age > policy["maxAgeDays"]:
        return excluded(
            "stale", f"created {age} days ago > {policy['maxAgeDays']}-day window"
        )
    filed = repo_filed(root, issues)
    if filed is not None:
        return excluded(
            "already-filed",
            f"#{filed.get('number')} names {root}",
            filedIssue=filed.get("url") or filed.get("number"),
        )
    return lead


def hf_params(facts: dict[str, Any]) -> dict[str, Any] | None:
    """HF's own parameter count: safetensors first, a GGUF-only repo's header second."""
    for field in ("safetensors", "gguf"):
        total = (facts.get(field) or {}).get("total")
        if isinstance(total, int) and not isinstance(total, bool) and total > 0:
            return {"total": total, "field": f"{field}.total"}
    return None


def hf_listing_urls(url: str) -> list[str]:
    policy = SOURCE_POLICIES["hf-releases"]
    common = {
        "sort": "trendingScore",
        "direction": "-1",
        "limit": policy["listingLimit"],
    }
    queries = [{"filter": "gguf"}] + [
        {"pipeline_tag": tag} for tag in policy["pipelineRoles"]
    ]
    return [f"{url}?{urllib.parse.urlencode(q | common)}" for q in queries]


def hf_source_leads(
    url: str, ledger: Callable[[], list[dict[str, Any]]]
) -> list[dict[str, Any]]:
    cache: dict[str, dict[str, Any]] = {}

    def info(repo: str) -> dict[str, Any]:
        if repo not in cache:
            value = fetch_json(f"{url}/{urllib.parse.quote(repo, safe='/')}")
            if not isinstance(value, dict):
                raise OSError(f"{repo}: HF model info is not a JSON object")
            cache[repo] = value
        return cache[repo]

    listings = [fetch_json(u) for u in hf_listing_urls(url)]
    return hf_release_leads(listings, info, ledger(), datetime.now(UTC))


def source_leads(
    name: str,
    url: str,
    ledger: Callable[[], list[dict[str, Any]]] = list,
) -> list[dict[str, Any]]:
    if name == "hf-releases":
        return hf_source_leads(url, ledger)
    data = fetch(url)
    if name == "livebench":
        if not isinstance(data, str):
            raise ValueError("LiveBench site configuration is not text")
        match = re.search(r"useState\(['\"](\d{4}-\d{2}-\d{2})['\"]\)", data)
        if not match:
            raise ValueError("LiveBench default release date missing")
        date = match.group(1).replace("-", "_")
        base = "https://raw.githubusercontent.com/LiveBench/livebench.github.io/main/public"
        scores_url = f"{base}/table_{date}.csv"
        return livebench_leads(
            fetch(scores_url), fetch_json(f"{base}/categories_{date}.json"), scores_url
        )
    if name == "swe-bench-verified":
        return swe_leads(json.loads(data) if isinstance(data, str) else data, url)
    if name == "bfcl":
        if not isinstance(data, str) or not re.search(
            r"Berkeley Function Calling Leaderboard \(BFCL\) V4\b", data
        ):
            raise ValueError("BFCL v4 leaderboard identity missing or changed")
        scores_url = "https://gorilla.cs.berkeley.edu/data_overall.csv"
        return bfcl_leads(fetch(scores_url), scores_url)
    if name == "ocrbench-v2":
        return ocrbench_leads(data, url)
    if name == "olmocr-bench":
        return olmocr_leads(data, url)
    if name == "aider-polyglot":
        if not isinstance(data, str):
            raise ValueError("Aider page is not HTML")
        parser = TableText()
        parser.feed(data)
        if not any(
            len(row) >= 3 and row[1:3] == ["Model", "Percent correct"]
            for row in parser.rows
        ):
            raise ValueError("Aider model and percent-correct headers missing")
        leads = aider_leads(parser.rows, name, url)
        if not leads:
            raise ValueError("no Aider rows with model and percent-correct score")
        return leads
    raise ValueError("no adapter for source")


def aider_leads(rows: list[list[str]], source: str, url: str) -> list[dict[str, Any]]:
    """Aider's model and score are its second and third table columns."""
    leads = []
    for row in rows:
        if len(row) < 3 or row[1] == "Model":
            continue
        score = percent(row[2])
        if score is None or number(score) is None or not row[1]:
            continue
        leads.append(
            {
                "source": source,
                "sourceUrl": url,
                "family": row[1],
                # Keep Aider's pre-existing family keys and shortlist dedupe.
                "canonicalFamily": canonical_family(re.sub(r"\([^)]*\)", "", row[1])),
                "role": SOURCE_POLICIES[source]["role"],
                "publishedScores": {"Aider Polyglot": score},
                "evidence": row,
            }
        )
    return leads


def lead_score(lead: dict[str, Any]) -> float:
    return next(iter(lead["publishedScores"].values()))


def is_scored(source: str) -> bool:
    return SOURCE_POLICIES[source].get("scored", True)


def lead_rank(lead: dict[str, Any]) -> float:
    """Higher is better: the published score, or trending order if unscored."""
    return lead_score(lead) if is_scored(lead["source"]) else -lead["trendingRank"]


def lead_roles(lead: dict[str, Any]) -> list[str]:
    """A leaderboard's one role, or an HF release's pipeline-derived roles."""
    return lead.get("roles") or [SOURCE_POLICIES[lead["source"]]["role"]]


def source_roles(policy: dict[str, Any]) -> set[str]:
    if "role" in policy:
        return {policy["role"]}
    return {r for roles in policy["pipelineRoles"].values() for r in roles}


def open_weight(lead: dict[str, Any]) -> bool:
    """An HF release lead is a public repo by construction; names are guessed."""
    return not is_scored(lead["source"]) or likely_open_weight(lead["family"])


def family_policy(canonical: str) -> dict[str, Any] | None:
    """The cited policy entry for a family, matched against its whole key."""
    return next(
        (f for f in POLICY["families"] if re.fullmatch(f["match"], canonical)), None
    )


def name_size(name: str) -> float | None:
    """Total parameters (billions) stated by a leaderboard name, if any.

    `A3B`/`A22B` tokens are active parameters and `128E` an expert count; a
    lone `17B` beside an expert count is the active size, so the total is
    unknown rather than guessed.
    """
    tokens = re.split(r"[^a-z0-9.]+", name.lower())
    totals = [float(t[:-1]) for t in tokens if re.fullmatch(r"\d+(?:\.\d+)?b", t)]
    if (
        not totals
        or any(re.fullmatch(r"\d+e", t) for t in tokens)
        and not any(re.fullmatch(r"a\d+(?:\.\d+)?b?", t) for t in tokens)
    ):
        return None
    return max(totals)


def lead_size(lead: dict[str, Any]) -> dict[str, Any]:
    """HF's own count when the lead names a repo, else policy, else the name."""
    params = lead.get("hfParams")
    if params is not None:
        return {
            "totalParamsB": round(params["total"] / 1e9, 1),
            "basis": "hf",
            "openWeights": True,
            "evidence": f"{params['field']} of {lead['primaryRepo']}",
        }
    entry = family_policy(lead["canonicalFamily"])
    if entry is not None:
        return {
            "totalParamsB": entry.get("totalParamsB"),
            "basis": "policy",
            "openWeights": entry.get("openWeights", True),
            "evidence": entry["evidence"],
        }
    total = name_size(lead["family"])
    return {
        "totalParamsB": total,
        "basis": "name" if total is not None else "unknown",
        "openWeights": True,
    }


def comparator(
    host: str,
    alias: str,
    target: dict[str, Any],
    source: str,
    source_leads: list[dict[str, Any]],
) -> dict[str, Any]:
    """The incumbent's comparable score on `source`, or a recorded absence.

    A stale or unfetched comparator falls back to the source's score floor,
    which can only retain more leads, never fewer.
    """
    entry = POLICY["comparators"].get(host, {}).get(alias)
    if entry is None:
        return {"score": None, "note": "no comparator policy recorded for this alias"}
    if entry["incumbent"] != target["incumbent"]:
        return {
            "score": None,
            "note": f"comparator policy names incumbent {entry['incumbent']}; "
            f"the alias now serves {target['incumbent']}",
        }
    rule = entry["sources"].get(source)
    if rule is None:
        return {"score": None, "note": "no comparator policy recorded for this source"}
    if "absent" in rule:
        return {"score": None, "note": rule["absent"]}
    scores = [
        lead_score(lead)
        for lead in source_leads
        if lead["canonicalFamily"] in rule["rows"]
    ]
    if not scores:
        return {
            "score": None,
            "rows": rule["rows"],
            "note": "declared incumbent rows are missing from this fetch",
        }
    return {"score": max(scores), "rows": rule["rows"], "note": rule["note"]}


def review_alias(
    lead: dict[str, Any],
    size: dict[str, Any],
    host: str,
    alias: str,
    contract: dict[str, Any],
    source_leads: list[dict[str, Any]],
) -> dict[str, Any]:
    policy = SOURCE_POLICIES[lead["source"]]
    target = contract["targets"][alias]
    comp = comparator(host, alias, target, lead["source"], source_leads)
    envelope = round(
        contract["residentBudgetMiB"]
        / 1024
        * POLICY["reviewEnvelope"]["paramsBPerBudgetGiB"],
        1,
    )
    if not is_scored(lead["source"]):
        # No published score, so no comparator or threshold: only the envelope.
        verdict = {
            "host": host,
            "alias": alias,
            "incumbent": target["incumbent"],
            "comparator": comp,
            "threshold": None,
            "thresholdBasis": "unscored source",
            "envelopeParamsB": envelope,
        }
        total = size["totalParamsB"]
        if total is not None and total > envelope:
            return verdict | {
                "verdict": "outside-envelope",
                "detail": f"{total}B total parameters > {envelope}B review envelope",
            }
        return verdict | {"verdict": "eligible", "detail": "unscored release lead"}
    if comp["score"] is None:
        threshold, basis = policy["scoreFloor"], "source score floor"
    else:
        threshold = round(comp["score"] + policy["minImprovement"], 2)
        basis = f"incumbent {comp['score']} + {policy['minImprovement']}"
    verdict = {
        "host": host,
        "alias": alias,
        "incumbent": target["incumbent"],
        "comparator": comp,
        "threshold": threshold,
        "thresholdBasis": basis,
        "envelopeParamsB": envelope,
    }
    score = lead_score(lead)
    if comp["score"] is not None and lead["canonicalFamily"] in comp.get("rows", []):
        return verdict | {
            "verdict": "incumbent-suppressed",
            "detail": "the incumbent's own row",
        }
    if score < threshold:
        reason = (
            "incumbent-suppressed" if comp["score"] is not None else "below-threshold"
        )
        return verdict | {
            "verdict": reason,
            "detail": f"{score} < {threshold} ({basis})",
        }
    total = size["totalParamsB"]
    if total is not None and total > envelope:
        return verdict | {
            "verdict": "outside-envelope",
            "detail": f"{total}B total parameters > {envelope}B review envelope",
        }
    return verdict | {
        "verdict": "eligible",
        "detail": f"{score} >= {threshold} ({basis})",
    }


def review_leads(
    leads: list[dict[str, Any]], contracts: dict[str, dict[str, Any]]
) -> list[dict[str, Any]]:
    """Give every lead a status and a reason; shortlist a capped set per source.

    A lead is shortlisted when, for at least one alias of its role on some
    host, it clears that alias's incumbent comparator (or the source floor
    where none exists) and is not known to be larger than the host's review
    envelope. Unknown size is retained, never treated as too large.

    An unscored source (`hf-releases`) has no comparator or threshold: its
    leads rank by trending order and only the envelope and cap apply. Leads
    its adapter already excluded (lineage, staleness, ledger) pass through.
    """
    by_source: dict[str, list[dict[str, Any]]] = {}
    reviewed = []
    for lead in leads:
        if "status" in lead:
            reviewed.append(lead)
            continue
        by_source.setdefault(lead["source"], []).append(lead)
    for source, source_leads in by_source.items():
        # Open-weight filtering precedes variant dedupe, so a composite or
        # closed row can never stand in for an open row of the same family.
        best: dict[str, dict[str, Any]] = {}
        for lead in source_leads:
            if not open_weight(lead):
                continue
            current = best.get(lead["canonicalFamily"])
            if current is None or lead_rank(lead) > lead_rank(current):
                best[lead["canonicalFamily"]] = lead
        eligible = []
        for lead in source_leads:
            roles = lead_roles(lead)
            if not open_weight(lead):
                reviewed.append(
                    lead
                    | {
                        "status": "excluded",
                        "reason": "not-open-weight",
                        "detail": "name matches no open-weight family token",
                    }
                )
                continue
            kept = best[lead["canonicalFamily"]]
            if lead is not kept:
                reviewed.append(
                    lead
                    | {
                        "status": "excluded",
                        "reason": "variant",
                        "detail": (
                            f"lower-scoring variant of {kept['family']}"
                            if is_scored(source)
                            else f"lower-trending variant of {kept['primaryRepo']}"
                        ),
                    }
                )
                continue
            size = lead_size(lead)
            if not size["openWeights"]:
                reviewed.append(
                    lead
                    | {
                        "status": "excluded",
                        "reason": "no-public-weights",
                        "detail": size["evidence"],
                        "size": size,
                    }
                )
                continue
            aliases = [
                review_alias(lead, size, host, alias, contract, source_leads)
                for host, contract in sorted(contracts.items())
                for alias, target in sorted(contract["targets"].items())
                if target["role"] in roles
            ]
            entry = lead | {"size": size, "aliases": aliases}
            challenges = [
                f"{a['host']}/{a['alias']}"
                for a in aliases
                if a["verdict"] == "eligible"
            ]
            if challenges:
                eligible.append(entry | {"challenges": challenges})
                continue
            reasons = sorted({a["verdict"] for a in aliases})
            reviewed.append(
                entry
                | {
                    "status": "excluded",
                    "reason": "+".join(reasons) if reasons else "no-alias",
                    "detail": "; ".join(
                        f"{a['host']}/{a['alias']}: {a['detail']}" for a in aliases
                    )
                    or f"no fleet alias has role {'/'.join(roles)}",
                }
            )
        eligible.sort(key=lead_rank, reverse=True)
        limit = SOURCE_POLICIES[source]["limit"]
        for rank, entry in enumerate(eligible, start=1):
            if rank > limit:
                reviewed.append(
                    entry
                    | {
                        "status": "excluded",
                        "reason": "over-cap",
                        "detail": f"rank {rank} exceeds the source cap of {limit}",
                    }
                )
                continue
            note = (
                "parameter count not established; confirm the primary repository "
                "before resolving an artifact"
                if entry["size"]["basis"] == "unknown"
                else f"challenges {', '.join(entry['challenges'])}"
            )
            if not is_scored(source):
                note = f"unscored release lead; {note}"
            reviewed.append(
                entry | {"status": "shortlisted", "sourceRank": rank, "reason": note}
            )
    return reviewed


def load_contracts(target_paths: list[Path]) -> dict[str, dict[str, Any]]:
    """Each file is one host's `myInference.published.evalTargets`, named <host>.json."""
    return {path.stem: json.loads(path.read_text()) for path in target_paths}


def collect(
    contracts: dict[str, dict[str, Any]],
    ledger: Callable[[], list[dict[str, Any]]] = list,
) -> list[dict[str, Any]]:
    """Collect adapter-specific leads and review every one against the fleet.

    `ledger` returns the `llm-candidate` issues. Only `hf-releases` reads it
    (to mark `already-filed` before its cap), so a ledger failure makes that
    one source unavailable rather than failing the whole collection.
    """
    report = []
    raw_leads = []
    for name, url in SOURCES.items():
        try:
            adapter_leads = source_leads(name, url, ledger)
        except (ValueError, TypeError, KeyError, csv.Error) as exc:
            report.append(
                {
                    "source": name,
                    "url": url,
                    "status": "unsupported",
                    "detail": str(exc),
                }
            )
            continue
        except OSError as exc:
            report.append(
                {
                    "source": name,
                    "url": url,
                    "status": "unavailable",
                    "detail": str(exc),
                }
            )
            continue
        reviewed = review_leads(adapter_leads, contracts)
        raw_leads.extend(reviewed)
        if not any(lead["status"] == "shortlisted" for lead in reviewed):
            report.append(
                {
                    "source": name,
                    "url": url,
                    "status": "no-shortlist",
                    "detail": "source parsed but no row passed the open-weight, "
                    "comparator/threshold and review-size filters"
                    if is_scored(name)
                    else "source parsed but no release passed the lineage, "
                    "chat, staleness, ledger and review-size filters",
                }
            )
    return report + raw_leads


def text_config(config: dict[str, Any]) -> dict[str, Any]:
    """The language model's view of a config: a multimodal repo nests it."""
    for key in TEXT_SUBCONFIGS:
        if isinstance(config.get(key), dict):
            return config | config[key]
    return config


def positive_int(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool) and value > 0


def bytes_per_token(
    config: dict[str, Any], key_type: str, value_type: str
) -> float | None:
    config = text_config(config)
    layers = config.get("num_hidden_layers") or config.get("n_layer")
    kv_heads = config.get("num_key_value_heads") or config.get("n_head_kv")
    head_dim = config.get("head_dim") or config.get("hidden_size", 0) // config.get(
        "num_attention_heads", 1
    )
    if not all(
        isinstance(value, int) and value > 0 for value in (layers, kv_heads, head_dim)
    ):
        return None
    return (
        layers * kv_heads * head_dim * (CACHE_BYTES[key_type] + CACHE_BYTES[value_type])
    )


def is_moe(config: dict[str, Any]) -> bool:
    """Any positive expert count (num_experts, num_local_experts, n_routed_experts, ...)."""
    config = text_config(config)
    return any("expert" in key and positive_int(v) for key, v in config.items())


def attention_needs_review(config: dict[str, Any]) -> str | None:
    """Why standard full-attention KV arithmetic does not apply, if it doesn't.

    Qwen2/3 configs carry `sliding_window: null` and `max_window_layers` with
    `use_sliding_window: false`; that is plain attention, not SWA.
    """
    config = text_config(config)
    layer_types = set(config.get("layer_types") or [])
    if "sliding_attention" in layer_types or (
        positive_int(config.get("sliding_window"))
        and config.get("use_sliding_window") is not False
    ):
        return "sliding-window attention needs a measured residency; full-attention KV arithmetic is invalid"
    if layer_types - {"full_attention"} or any(
        key.startswith(("linear_", "mamba", "ssm")) or key == "full_attention_interval"
        for key in config
    ):
        return "hybrid linear/recurrent attention layers need a measured residency; full-attention KV arithmetic is invalid"
    if "kv_lora_rank" in config:
        return "latent (MLA) attention caches a compressed KV; full-attention KV arithmetic is invalid"
    if config.get("model_type") not in STANDARD_KV_MODEL_TYPES:
        return f"unfamiliar architecture {config.get('model_type')!r}; standard KV arithmetic is not established for it"
    return None


def target_fingerprint(target: dict[str, Any]) -> str:
    canonical = json.dumps(target, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(canonical.encode()).hexdigest()[:16]


def assess(
    candidate: dict[str, Any],
    host: str,
    alias: str,
    target: dict[str, Any],
    budget_mib: int,
) -> dict[str, Any]:
    """Classify a fully evidenced candidate; unknown architectures fail open.

    Only two things reject: dense weights that cannot be resident on their
    own, and a standard-attention estimate over budget. MoE, SWA, hybrid,
    latent and unfamiliar attention all stay in manual review.
    """
    config = candidate["config"]
    budget_bytes = budget_mib * 1024**2
    bpt = bytes_per_token(config, target["cacheTypeK"], target["cacheTypeV"])
    result = {
        "host": host,
        "alias": alias,
        "fingerprint": target_fingerprint({"budgetMiB": budget_mib, **target}),
        "bytesPerToken": bpt,
        "weightMiB": round(candidate["weightBytes"] / 1024 / 1024, 1),
        "contextTokens": target["contextTokens"],
    }
    if is_moe(config):
        return result | {
            "disposition": "manual-review",
            "reason": "mixture-of-experts residency depends on an explicit offload plan",
        }
    if candidate["weightBytes"] + COMPUTE_RESERVE_BYTES > budget_bytes:
        # No attention design shrinks resident weights, and only an MoE's
        # experts have an offload path in this fleet's contract.
        return result | {
            "disposition": "reject",
            "reason": "dense weights plus the 1-GiB compute reserve exceed the resident budget before any KV cache",
        }
    review = attention_needs_review(config)
    if review:
        return result | {"disposition": "manual-review", "reason": review}
    if bpt is None:
        return result | {
            "disposition": "manual-review",
            "reason": "config lacks standard KV dimensions",
        }
    # This is a shortlist calculation, not a statement a model will load.
    estimate = (
        candidate["weightBytes"] + bpt * target["contextTokens"] + COMPUTE_RESERVE_BYTES
    )
    result["estimatedResidentMiB"] = round(estimate / 1024 / 1024, 1)
    if estimate > budget_bytes:
        return result | {
            "disposition": "reject",
            "reason": "standard estimate exceeds resident budget",
        }
    return result | {
        "disposition": "draft",
        "reason": "standard estimate is within resident budget",
    }


def issue_marker(candidate: dict[str, Any], result: dict[str, Any]) -> str:
    identity = f"{candidate['family']}|{candidate['revision']}|{candidate['artifact']}|{result['host']}|{result['alias']}"
    return f"<!-- llm-radar identity={identity} fingerprint={result['fingerprint']} -->"


def is_duplicate(marker: str, issues: list[dict[str, Any]]) -> bool:
    return any(marker in issue.get("body", "") for issue in issues)


def render_draft(candidate: dict[str, Any], result: dict[str, Any]) -> dict[str, str]:
    marker = issue_marker(candidate, result)
    title = (
        f"llm: evaluate {candidate['family']} for {result['host']} {result['alias']}"
    )
    body = "\n".join(
        [
            marker,
            "## Candidate evidence",
            f"- Primary config: {candidate['configUrl']}",
            f"- Exact GGUF artifact: `{candidate['artifact']}` ({result['weightMiB']} MiB)",
            f"- Source: {candidate['sourceUrl']}",
            f"- Published scores: {json.dumps(candidate['publishedScores'], sort_keys=True)}",
            "",
            "## Fleet target",
            f"- `{result['host']}` alias `{result['alias']}` challenges `{candidate['incumbent']}` at {result['contextTokens']} tokens.",
            f"- K/V cache: `{candidate['cacheTypeK']}` / `{candidate['cacheTypeV']}`; resident budget: {candidate['budgetMiB']} MiB.",
            f"- Disposition: **{result['disposition']}** — {result['reason']}.",
            "",
            "## Next step",
            "Human review decides whether to download and run the tiered evals; this issue changes no model configuration.",
        ]
    )
    return {"title": title, "body": body}


def github_issues(repo: str) -> list[dict[str, Any]]:
    command = [
        "gh",
        "issue",
        "list",
        "--repo",
        repo,
        "--state",
        "all",
        "--label",
        "llm-candidate",
        "--limit",
        "1000",
        "--json",
        "number,title,url,body,labels",
    ]
    completed = subprocess.run(command, check=True, capture_output=True, text=True)
    return json.loads(completed.stdout)


def ledger_loader(repo: str, path: Path | None) -> Callable[[], list[dict[str, Any]]]:
    """A once-only issue-ledger read; any failure surfaces as OSError."""
    cache: list[list[dict[str, Any]]] = []

    def load() -> list[dict[str, Any]]:
        if not cache:
            try:
                issues = (
                    json.loads(path.read_text())
                    if path is not None
                    else github_issues(repo)
                )
            except (subprocess.CalledProcessError, ValueError) as exc:
                raise OSError(f"llm-candidate ledger: {exc}") from exc
            if not isinstance(issues, list):
                raise OSError("llm-candidate ledger is not a JSON array")
            cache.append(issues)
        return cache[0]

    return load


def materialize_evidence(candidate: dict[str, Any]) -> dict[str, Any]:
    """Fetch the authoritative config and declared GGUF shard sizes from HF."""
    required = {
        "primaryRepo",
        "artifactRepo",
        "artifactFiles",
        "sourceUrl",
        "publishedScores",
        "family",
        "revision",
        "roles",
    }
    if not required <= candidate.keys():
        missing = ", ".join(sorted(required - candidate.keys()))
        raise ValueError(f"missing candidate evidence declaration: {missing}")
    if not set(candidate["roles"]) <= {"generalist", "coding", "vision"}:
        raise ValueError("roles may contain only generalist, coding, or vision")
    config_url = (
        f"https://huggingface.co/{candidate['primaryRepo']}/raw/main/config.json"
    )
    config = fetch_json(config_url)
    if not isinstance(config, dict):
        raise ValueError("primary config is not JSON")  # noqa: TRY004 - preserve the existing ValueError contract
    tree_url = (
        f"https://huggingface.co/api/models/{candidate['artifactRepo']}"
        "/tree/main?recursive=true&expand=true"
    )
    tree = fetch_json(tree_url)
    if not isinstance(tree, list):
        raise ValueError("artifact repository tree is not JSON")  # noqa: TRY004 - preserve the existing ValueError contract
    files = {
        entry.get("path"): entry.get("size")
        for entry in tree
        if entry.get("type") == "file" and isinstance(entry.get("path"), str)
    }
    requested = candidate["artifactFiles"]
    if not requested or any(not name.lower().endswith(".gguf") for name in requested):
        raise ValueError("artifactFiles must name one GGUF or every GGUF shard")
    missing = [name for name in requested if not isinstance(files.get(name), int)]
    if missing:
        raise ValueError(
            f"exact GGUF artifact/shard set is absent or size-less: {', '.join(missing)}"
        )
    return candidate | {
        "config": config,
        "configUrl": config_url,
        "artifact": ", ".join(requested),
        "weightBytes": sum(files[name] for name in requested),
    }


def radar(
    target_paths: list[Path],
    candidates_path: Path,
    repo: str,
    offline: bool,
    ledger: Path | None = None,
) -> dict[str, Any]:
    candidates = json.loads(candidates_path.read_text())
    if ledger is not None:
        # A saved issue list (gh issue list --json body) stands in for GitHub,
        # so a replay can be checked without publishing anything.
        issues = json.loads(ledger.read_text())
    else:
        issues = [] if offline else github_issues(repo)
    output: dict[str, Any] = {
        "pending": [],
        "drafts": [],
        "rejected": [],
        "excluded": [],
        "duplicates": [],
    }
    evidenced_candidates = []
    for candidate in candidates:
        status = candidate.get("status")
        if status == "excluded":
            output["excluded"].append(
                {
                    "source": candidate["source"],
                    "candidate": candidate["family"],
                    "reason": candidate["reason"],
                    "detail": candidate["detail"],
                }
            )
            continue
        if status and status != "shortlisted":
            # Source health: unavailable, unsupported or no-shortlist.
            output["excluded"].append(
                {
                    "source": candidate.get("source", "unknown"),
                    "reason": status,
                    "detail": candidate.get("detail", ""),
                    "url": candidate.get("url", ""),
                }
            )
            continue
        try:
            evidenced = materialize_evidence(candidate)
        except (ValueError, OSError) as exc:
            pending = {
                "candidate": candidate.get("family", "unknown"),
                "reason": str(exc),
            }
            if status == "shortlisted":
                pending |= {
                    "source": candidate["source"],
                    "shortlistReason": candidate["reason"],
                }
            output["pending"].append(pending)
            continue
        # The same lead from two sources, or listed twice, is assessed once.
        identity = (evidenced["family"], evidenced["revision"], evidenced["artifact"])
        if any(
            (c["family"], c["revision"], c["artifact"]) == identity
            for c in evidenced_candidates
        ):
            output["duplicates"].append({"candidate": evidenced["family"]})
            continue
        evidenced_candidates.append(evidenced)
    for host, contract in load_contracts(target_paths).items():
        for candidate in evidenced_candidates:
            for alias, target in contract["targets"].items():
                if target["role"] not in candidate["roles"]:
                    continue
                if not set(target["modalities"]).issubset(
                    set(candidate.get("modalities", ["text"]))
                ):
                    continue
                result = assess(
                    candidate, host, alias, target, contract["residentBudgetMiB"]
                )
                result["candidate"] = candidate["family"]
                if result["disposition"] == "reject":
                    output["rejected"].append(result)
                    continue
                enriched = candidate | {
                    "incumbent": target["incumbent"],
                    "cacheTypeK": target["cacheTypeK"],
                    "cacheTypeV": target["cacheTypeV"],
                    "budgetMiB": contract["residentBudgetMiB"],
                }
                marker = issue_marker(candidate, result)
                if is_duplicate(marker, issues):
                    output["duplicates"].append(
                        {"candidate": candidate["family"], "host": host, "alias": alias}
                    )
                    continue
                output["drafts"].append(
                    render_draft(enriched, result) | {"result": result}
                )
    return output


def main() -> None:
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="command", required=True)
    collect_parser = subparsers.add_parser("collect")
    collect_parser.add_argument("--target", action="append", required=True, type=Path)
    collect_parser.add_argument("--repo", default="ianepreston/nixos")
    collect_parser.add_argument("--ledger", type=Path)
    radar_parser = subparsers.add_parser("radar")
    radar_parser.add_argument("--target", action="append", required=True, type=Path)
    radar_parser.add_argument("--candidates", required=True, type=Path)
    radar_parser.add_argument("--repo", default="ianepreston/nixos")
    radar_parser.add_argument("--offline", action="store_true")
    radar_parser.add_argument("--ledger", type=Path)
    args = parser.parse_args()
    output = (
        collect(load_contracts(args.target), ledger_loader(args.repo, args.ledger))
        if args.command == "collect"
        else radar(args.target, args.candidates, args.repo, args.offline, args.ledger)
    )
    print(json.dumps(output, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
