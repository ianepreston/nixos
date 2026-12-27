#!/usr/bin/env python3
"""Check verified-email scopes in rendered OIDC blueprints.

Usage: oidc-email-verified-test.py KOMGA.yaml MANYFOLD.yaml SHELFMARK.yaml MINIFLUX.yaml
"""

from __future__ import annotations

import sys
from pathlib import Path

import yaml


class AuthentikLoader(yaml.SafeLoader):
    pass


def tagged(loader, tag_suffix, node):
    if isinstance(node, yaml.ScalarNode):
        value = loader.construct_scalar(node)
    elif isinstance(node, yaml.SequenceNode):
        value = loader.construct_sequence(node, deep=True)
    else:
        value = loader.construct_mapping(node, deep=True)
    return {f"!{tag_suffix}": value}


AuthentikLoader.add_multi_constructor("!", tagged)

EXPRESSION = (
    'return {\n    "email": request.user.email,\n    "email_verified": True,\n}\n'
)


def load(path: Path) -> dict:
    with path.open() as handle:
        return yaml.load(handle, Loader=AuthentikLoader)


def find(entries: list, model: str, entry_id: str | None = None) -> int:
    for i, entry in enumerate(entries):
        if entry.get("model") == model and (
            entry_id is None or entry.get("id") == entry_id
        ):
            return i
    raise AssertionError(f"{model} {entry_id or ''} not found")


def stock_mapping(scope: str) -> dict:
    return {
        "!Find": [
            "authentik_providers_oauth2.scopemapping",
            ["managed", f"goauthentik.io/providers/oauth2/scope-{scope}"],
        ]
    }


def check_verified(path: Path, display_name: str, has_extra_entries: bool) -> None:
    app = path.stem
    entries = load(path)["entries"]
    mapping_id = f"scope-{app}-email"
    mapping_index = find(entries, "authentik_providers_oauth2.scopemapping", mapping_id)
    provider_index = find(entries, "authentik_providers_oauth2.oauth2provider")
    assert mapping_index == provider_index - 1, (
        f"{path}: verified email mapping must sit immediately before the provider"
    )
    if has_extra_entries:
        extra_indices = [
            i
            for i, entry in enumerate(entries[:provider_index])
            if entry.get("model") != "authentik_providers_oauth2.scopemapping"
            or entry.get("id") != mapping_id
        ]
        assert extra_indices and max(extra_indices) < mapping_index, (
            f"{path}: verified email mapping must follow extra entries"
        )
    assert entries[mapping_index] == {
        "model": "authentik_providers_oauth2.scopemapping",
        "id": mapping_id,
        "identifiers": {"name": f"{display_name} email (verified)"},
        "attrs": {
            "scope_name": "email",
            "description": f"Email scope returning email_verified: true for {display_name}",
            "expression": EXPRESSION,
        },
    }, f"{path}: verified email mapping differs"
    provider = entries[provider_index]
    mappings = provider["attrs"]["property_mappings"]
    assert mappings[1] == {"!KeyOf": mapping_id}, (
        f"{path}: provider must reference {mapping_id} in place of the stock email scope"
    )


def check_default(path: Path) -> None:
    app = path.stem
    entries = load(path)["entries"]
    for entry in entries:
        assert entry.get("id") != f"scope-{app}-email", (
            f"{path}: unverified app must not get a verified email mapping"
        )
    provider = entries[find(entries, "authentik_providers_oauth2.oauth2provider")]
    assert provider["attrs"]["property_mappings"][1] == stock_mapping("email"), (
        f"{path}: provider must keep the stock email scope"
    )


def main() -> None:
    if len(sys.argv) != 5:
        raise SystemExit(__doc__)
    check_verified(Path(sys.argv[1]), "Komga", has_extra_entries=False)
    check_verified(Path(sys.argv[2]), "Manyfold", has_extra_entries=True)
    check_verified(Path(sys.argv[3]), "Shelfmark", has_extra_entries=True)
    check_default(Path(sys.argv[4]))


if __name__ == "__main__":
    main()
