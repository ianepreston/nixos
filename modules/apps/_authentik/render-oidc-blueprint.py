#!/usr/bin/env python3
"""Render one app's OIDC provider/application/policy blueprint from JSON.

Usage: render-oidc-blueprint.py SPEC.json OUT.yaml [EXTRA-ENTRIES.yaml...]

The JSON spec is produced from the typed `myAuthentik.oidcApps.<name>`
options in modules/apps/authentik.nix. Extra entry files are raw YAML
sequences (custom scope mappings, `state: absent` migration records) prepended
before the generated provider/application/policy entries in order, so `!KeyOf`
references and delete-before-create ordering stay within one blueprint file.
An app with `emailVerified` gets its generated `scope-<name>-email` mapping
after the extra entries and immediately before the provider.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path


def scalar(value: str) -> str:
    """A quoted YAML scalar that cannot change type in YAML 1.1.

    Always use a JSON double-quoted string: plain scalars for keywords,
    numerics or trailing colons would parse as bool/int/null or fail. Keep
    non-BMP characters literal because json.dumps would emit surrogate pairs
    that PyYAML decodes wrongly.
    """
    return json.dumps(value, ensure_ascii=False)


def render(spec: dict, extras: list[str]) -> str:
    name = spec["name"]
    slug = spec["slug"]
    env_prefix = name.upper().replace("-", "_")

    out = [
        "---",
        "version: 1",
        "metadata:",
        f"  name: {scalar(name)}",
        "entries:",
    ]

    for extra in extras:
        text = Path(extra).read_text()
        if text and not text.endswith("\n"):
            text += "\n"
        for line in text.splitlines():
            out.append(f"  {line}" if line.strip() else "")

    if spec["emailVerified"]:
        out.extend(
            [
                "  - model: authentik_providers_oauth2.scopemapping",
                f"    id: scope-{name}-email",
                "    identifiers:",
                f"      name: {scalar(spec['displayName'] + ' email (verified)')}",
                "    attrs:",
                "      scope_name: email",
                f"      description: {scalar('Email scope returning email_verified: true for ' + spec['displayName'])}",
                "      expression: |",
                "        return {",
                '            "email": request.user.email,',
                '            "email_verified": True,',
                "        }",
            ]
        )

    out.extend(
        [
            "  - model: authentik_providers_oauth2.oauth2provider",
            f"    id: prov-{name}",
            "    identifiers:",
            f"      name: {scalar(slug)}",
            "    attrs:",
            f"      client_type: {scalar(spec['clientType'])}",
            f"      client_id: !Env {env_prefix}_OIDC_CLIENT_ID",
        ]
    )
    if not spec["publicClient"]:
        out.append(f"      client_secret: !Env {env_prefix}_OIDC_CLIENT_SECRET")
    out.extend(
        [
            "      authentication_flow: !Find [authentik_flows.flow, [slug, default-authentication-flow]]",
            "      authorization_flow: !Find [authentik_flows.flow, [slug, default-provider-authorization-implicit-consent]]",
            "      invalidation_flow: !Find [authentik_flows.flow, [slug, default-provider-invalidation-flow]]",
            "      property_mappings:",
        ]
    )
    for mapping in spec["propertyMappings"]:
        if mapping["managed"] is not None:
            if mapping["managed"] == "email" and spec["emailVerified"]:
                out.append(f"        - !KeyOf scope-{name}-email")
            else:
                scope = f"goauthentik.io/providers/oauth2/scope-{mapping['managed']}"
                out.append(
                    f"        - !Find [authentik_providers_oauth2.scopemapping, [managed, {json.dumps(scope)}]]"
                )
        else:
            out.append(f"        - !KeyOf {scalar(mapping['keyOf'])}")
    out.extend(
        [
            "      signing_key: !Find [authentik_crypto.certificatekeypair, [name, authentik Self-signed Certificate]]",
        ]
    )
    out.append("      grant_types:")
    for grant in spec["grantTypes"]:
        out.append(f"        - {scalar(grant)}")
    out.append("      redirect_uris:")
    for uri in spec["redirectUris"]:
        out.append(f"        - matching_mode: {scalar(uri['matchingMode'])}")
        out.append(f"          url: {scalar(uri['url'])}")
    out.extend(
        [
            "      access_code_validity: minutes=1",
            "      access_token_validity: minutes=10",
            "      refresh_token_validity: days=30",
            "      sub_mode: hashed_user_id",
            # The published `issuerUrl` assumes `per_provider`.
            "      issuer_mode: per_provider",
        ]
    )

    out.extend(
        [
            "  - model: authentik_core.application",
            f"    id: app-{name}",
            "    identifiers:",
            f"      slug: {scalar(slug)}",
            "    attrs:",
            f"      name: {scalar(spec['displayName'])}",
            f"      provider: !KeyOf prov-{name}",
            f"      group: {scalar(spec['authentikGroup'])}",
        ]
    )
    if spec["openInNewTab"]:
        out.append("      open_in_new_tab: true")
    out.extend(
        [
            f"      meta_launch_url: {scalar(spec['launchUrl'])}",
        ]
    )
    if spec["metaIcon"] is not None:
        out.append(f"      meta_icon: {scalar(spec['metaIcon'])}")
    out.extend(
        [
            "      policy_engine_mode: all",
            "  - model: authentik_policies.policybinding",
            "    identifiers:",
            f"      target: !KeyOf app-{name}",
            "      order: 0",
            "    attrs:",
            f"      group: !Find [authentik_core.group, [name, {scalar(spec['authentikGroup'])}]]",
            "      enabled: true",
        ]
    )
    return "\n".join(out) + "\n"


def main() -> None:
    if len(sys.argv) < 3:
        raise SystemExit(__doc__)
    spec = json.loads(Path(sys.argv[1]).read_text())
    output = Path(sys.argv[2])
    output.write_text(render(spec, sys.argv[3:]))


if __name__ == "__main__":
    main()
