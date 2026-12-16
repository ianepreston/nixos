"""Match a name against a llama-server router's /v1/models listing (#1221).

Shared by llm-eval.py, llm-agent-eval.py and llm-pairwise-eval.py; the
prune guard in llm-prune-models.sh applies the same rule in jq. They also
build the router's `Authorization` header with `bearer`.

A name matches an entry by its `id`, one of its `aliases`, or the
`--hf-repo` it was configured with. The last one is the configured
`myLlamaCpp.models` name, and it is not always the `id`: llama.cpp 1.1.0
renames a preset entry to the tag it derives from the GGUF filename, which
drops unsloth's `UD-` prefix (`…:UD-IQ3_XXS` is listed as `…:IQ3_XXS`). The
configured name survives only as the `--hf-repo` value in `status.args`.
Callers keep addressing the router by the entry's `id`, which is what it
serves under.
"""

from __future__ import annotations

import re

HF_REPO_FLAGS = ("--hf-repo", "-hf", "-hfr")


def hf_repo(entry: dict) -> str | None:
    """The `--hf-repo` value a router child was started with, if any."""
    args = (entry.get("status") or {}).get("args") or []
    for i, arg in enumerate(args):
        if arg in HF_REPO_FLAGS and i + 1 < len(args):
            return args[i + 1]
        if arg.startswith("--hf-repo="):
            return arg.split("=", 1)[1]
    return None


def find_entry(listing: dict, model: str) -> dict | None:
    """The /v1/models entry `model` names, by id, alias or `--hf-repo`.

    An id or alias match wins over an `--hf-repo` one, so a cache-scanned
    entry can't shadow the entry a name is published under.
    """
    entries = listing.get("data") or []
    for entry in entries:
        if model == entry.get("id") or model in (entry.get("aliases") or []):
            return entry
    for entry in entries:
        if model == hf_repo(entry):
            return entry
    return None


def bearer(key: str) -> str:
    """The `Authorization` value for the router's API key.

    A key that is not one token of printable ASCII (a CR left by a CRLF
    file, a space, a control character) is refused without being echoed:
    http.client rejects such a header with the whole value in its error,
    which a traceback would print.
    """
    if not re.fullmatch(r"[\x21-\x7e]+", key):
        raise SystemExit(
            "the API key is not one token of printable ASCII; not sending it"
        )
    return f"Bearer {key}"
