#!/usr/bin/env python3
"""Parse and render a coding-sandbox project policy.

This runs on the macOS or NixOS host.  It intentionally uses only the Python
standard library plus Git: a project-owned TOML file is data, never shell input.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import ipaddress
import json
import os
import re
import socket
import subprocess
import sys
import tomllib
from pathlib import Path, PurePosixPath
from typing import Any
from urllib.parse import urlsplit

PROTECTED_V4 = (
    ipaddress.ip_network("10.0.0.0/8"),
    ipaddress.ip_network("172.16.0.0/12"),
    ipaddress.ip_network("192.168.0.0/16"),
    ipaddress.ip_network("100.64.0.0/10"),  # CGNAT and Tailscale.
    ipaddress.ip_network("169.254.0.0/16"),
)
PROTECTED_V6 = (
    ipaddress.ip_network("fc00::/7"),  # Unique local addresses.
    ipaddress.ip_network("fe80::/10"),  # Link-local addresses.
)
GITHUB_BOOTSTRAP_DOMAINS = (
    "github.com",
    "api.github.com",
    "codeload.github.com",
)
BASE_RESTRICTED_DOMAINS = (
    "cache.nixos.org",
    "nix-community.cachix.org",
    "install.determinate.systems",
    *GITHUB_BOOTSTRAP_DOMAINS,
)
RESERVED_MOUNT_POINTS = (
    PurePosixPath("/sandbox-spec"),
    PurePosixPath("/mnt/sandbox-profile"),
)
DOMAIN_RE = re.compile(
    r"(?=.{1,253}\Z)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z0-9-]{2,63}\Z"
)
STARTUP_NAME_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*\Z")
ENVIRONMENT_NAME_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*\Z")
# GitHub's own owner and repository name rules: an owner is 1-39
# alphanumerics or single interior hyphens; a repository name is 1-100 of
# [A-Za-z0-9._-] and is never "." or "..".
GITHUB_OWNER_RE = re.compile(r"[A-Za-z0-9](?:-?[A-Za-z0-9])*\Z")
GITHUB_REPOSITORY_RE = re.compile(r"[A-Za-z0-9._-]{1,100}\Z")
# Credential grants cover clone/push/PR workflows. Review added permissions:
# each widens what a token copied out of the guest can do for its hour.
GITHUB_PERMISSIONS = ("contents", "pull_requests")
GITHUB_ACCESS = ("read", "write")
# A project's literal [environment] is sourced by every agent shell after the
# launcher exports the session credential, so these names would silently
# replace or redirect it.  Every GIT_CONFIG* name is reserved as well.
GITHUB_RESERVED_ENVIRONMENT = (
    "GH_ENTERPRISE_TOKEN",
    "GH_HOST",
    "GH_TOKEN",
    "GITHUB_ENTERPRISE_TOKEN",
    "GITHUB_TOKEN",
)


# The session prelude exports the staged SSH credential directory under this
# name; a project literal or a session secret of the same name would
# redirect every granted target's identity.
SSH_RESERVED_ENVIRONMENT = ("SANDBOX_SSH_DIR",)
# An Omnigent host reads its server from config, but its CLI and runner also
# honour these names; a project literal could redirect the host or a runner to
# a different server or token store.
OMNIGENT_RESERVED_ENVIRONMENT_PREFIX = "OMNIGENT_"
SSH_TARGET_RE = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\Z")
SSH_ACCOUNT_RE = re.compile(r"[a-z_][a-z0-9_-]{0,31}\Z")
SSH_HOST_KEY_RE = re.compile(r"ssh-ed25519 ([A-Za-z0-9+/]+={0,2})\Z")
SSH_UNIT_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9@:._-]*\.(?:service|timer)\Z")
SSH_CAPABILITIES = ("observe",)


def credential_reserved(name: str) -> bool:
    """Names a session secret may never set: the session credentials'."""
    return (
        name in GITHUB_RESERVED_ENVIRONMENT
        or name.startswith("GIT_CONFIG")
        or name in SSH_RESERVED_ENVIRONMENT
    )


class PolicyError(Exception):
    pass


def fail(message: str) -> None:
    raise PolicyError(message)


def protected_networks(version: int) -> tuple[ipaddress._BaseNetwork, ...]:
    return PROTECTED_V4 if version == 4 else PROTECTED_V6


def is_protected(address: ipaddress._BaseAddress) -> bool:
    return any(address in network for network in protected_networks(address.version))


def normalize_domain(value: Any, field: str) -> str:
    if not isinstance(value, str):
        fail(f"{field} entries must be strings")
    domain = value.lower().rstrip(".")
    if "*" in domain or not DOMAIN_RE.fullmatch(domain):
        fail(
            f"{field} entry {value!r} must be one exact DNS name (no wildcard or suffix)"
        )
    return domain


def normalize_server_url(value: Any) -> str:
    """Normalize an Omnigent server URL and reject anything but https."""
    if not isinstance(value, str) or not value:
        fail("omnigent.server_url must be a non-empty string")
    if any(character.isspace() or ord(character) < 0x20 for character in value):
        fail("omnigent.server_url must not contain whitespace or control characters")
    if "?" in value or "#" in value:
        fail("omnigent.server_url must not include a query or fragment")
    try:
        parts = urlsplit(value)
        port = parts.port
    except ValueError as error:
        fail(f"invalid omnigent.server_url {value!r}: {error}")
    if parts.scheme.lower() != "https":
        fail("omnigent.server_url must use https")
    if not parts.netloc or "@" in parts.netloc or parts.username or parts.password:
        fail("omnigent.server_url must not include userinfo")
    if not parts.hostname:
        fail("omnigent.server_url must include a host")
    host = parts.hostname.lower().rstrip(".")
    if not DOMAIN_RE.fullmatch(host):
        fail(f"omnigent.server_url host {parts.hostname!r} must be one exact DNS name")
    if port is not None and not 1 <= port <= 65535:
        fail("omnigent.server_url port must be in 1..65535")
    path = parts.path.rstrip("/")
    if path and any(character in path for character in "\\\"'<>`"):
        fail("omnigent.server_url path contains an unsupported character")
    netloc = host if port is None else f"{host}:{port}"
    return f"https://{netloc}{path}"


def normalize_account(value: Any) -> str:
    """An Omnigent account id is compared exactly with GET /v1/me user_id."""
    if not isinstance(value, str) or not value:
        fail("omnigent.account must be a non-empty string")
    if any(character.isspace() or ord(character) < 0x20 for character in value):
        fail("omnigent.account must not contain whitespace or control characters")
    return value


def string_array(network: dict[str, Any], key: str) -> list[str]:
    value = network.get(key, [])
    if not isinstance(value, list):
        fail(f"network.{key} must be an array")
    return value


def unique(items: list[str]) -> list[str]:
    return list(dict.fromkeys(items))


def resolve(domain: str) -> list[ipaddress._BaseAddress]:
    try:
        results = socket.getaddrinfo(domain, None, type=socket.SOCK_STREAM)
    except socket.gaierror as error:
        fail(f"cannot resolve {domain}: {error}")

    addresses: set[ipaddress._BaseAddress] = set()
    for result in results:
        addresses.add(ipaddress.ip_address(result[4][0]))
    if not addresses:
        fail(f"cannot resolve {domain}")
    return sorted(addresses, key=lambda address: (address.version, int(address)))


def find_config_path(project: Path) -> Path | None:
    """Find the visible project specification from the selected directory."""
    for candidate in (project, *project.parents):
        config_path = candidate / ".sandbox.toml"
        if config_path.is_file():
            return config_path
    return None


def mount_error(index: int, message: str) -> None:
    fail(f"mounts[{index}]: {message}")


def git_root(path: Path) -> Path | None:
    result = subprocess.run(
        ["git", "-C", str(path), "rev-parse", "--show-toplevel"],
        capture_output=True,
        check=False,
        text=True,
    )
    if result.returncode != 0:
        return None
    return Path(result.stdout.strip()).resolve()


def parse_mounts(value: Any, config_root: Path) -> list[dict[str, Any]]:
    if value is None:
        return []
    if not isinstance(value, list):
        fail("mounts must be an array of tables")

    mounts: list[dict[str, Any]] = []
    mount_points: list[PurePosixPath] = []
    for index, entry in enumerate(value):
        if not isinstance(entry, dict):
            mount_error(index, "must be a table")
        unknown = set(entry) - {"path", "mount_point", "access", "branch"}
        if unknown:
            mount_error(index, f"unknown key(s): {', '.join(sorted(unknown))}")

        path_value = entry.get("path")
        if not isinstance(path_value, str) or not path_value:
            mount_error(index, "path must be a non-empty string")
        source = Path(path_value)
        if not source.is_absolute():
            source = config_root / source
        try:
            source = source.resolve(strict=True)
        except OSError as error:
            mount_error(index, f"cannot resolve path {path_value!r}: {error}")
        if not source.is_dir():
            mount_error(index, f"path {path_value!r} must name a directory")

        mount_point = entry.get("mount_point")
        if not isinstance(mount_point, str) or not mount_point:
            mount_error(index, "mount_point must be a non-empty absolute guest path")
        guest_path = PurePosixPath(mount_point)
        if (
            not guest_path.is_absolute()
            or str(guest_path) != mount_point
            or mount_point == "/"
            or ".." in guest_path.parts
        ):
            mount_error(
                index,
                "mount_point must be a normalized absolute guest path other than /",
            )
        if any(
            existing == guest_path
            or existing in guest_path.parents
            or guest_path in existing.parents
            for existing in mount_points
        ):
            mount_error(index, f"mount_point {mount_point!r} overlaps another mount")
        if any(
            reserved == guest_path
            or reserved in guest_path.parents
            or guest_path in reserved.parents
            for reserved in RESERVED_MOUNT_POINTS
        ):
            mount_error(
                index, f"mount_point {mount_point!r} overlaps a launcher-reserved path"
            )
        mount_points.append(guest_path)

        repository_root = git_root(source)
        is_git = repository_root == source
        branch = entry.get("branch")
        if is_git:
            if not isinstance(branch, str) or not branch:
                mount_error(
                    index, "branch is required when path names a Git repository"
                )
            check_branch = subprocess.run(
                ["git", "check-ref-format", "--branch", branch],
                capture_output=True,
                check=False,
                text=True,
            )
            if check_branch.returncode != 0:
                mount_error(index, f"branch {branch!r} is not a valid Git branch name")
        elif branch is not None:
            mount_error(
                index, "branch is valid only when path names a Git repository root"
            )

        access = entry.get("access", "rw" if is_git else "ro")
        if access not in {"ro", "rw"}:
            mount_error(index, 'access must be "ro" or "rw"')
        mounts.append(
            {
                "source": str(source),
                "source_path": path_value,
                "mount_point": mount_point,
                "access": access,
                "access_source": "explicit" if "access" in entry else "default",
                "kind": "git" if is_git else "path",
                "branch": branch if is_git else None,
            }
        )
    return mounts


def file_digest(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return f"sha256:{digest.hexdigest()}"


def profile_path(
    value: Any, field: str, config_root: Path, mounts: list[dict[str, Any]]
) -> dict[str, str]:
    if not isinstance(value, str) or not value:
        fail(f"{field} must be a non-empty string")
    source = Path(value)
    if not source.is_absolute():
        source = config_root / source
    try:
        source = source.resolve(strict=True)
    except OSError as error:
        fail(f"{field} cannot resolve path {value!r}: {error}")
    if not source.is_file():
        fail(f"{field} path {value!r} must name a regular file")

    for mount in mounts:
        mount_source = Path(mount["source"])
        try:
            relative_source = source.relative_to(mount_source)
        except ValueError:
            continue
        return {
            "source": str(source),
            "guest_path": str(
                PurePosixPath(mount["mount_point"]) / relative_source.as_posix()
            ),
            "mount_point": mount["mount_point"],
            "mount_access": mount["access"],
            "digest": file_digest(source),
        }
    fail(f"{field} path {value!r} must be beneath a declared mount")


def load_catalog(path: str | None) -> dict[str, Any]:
    """Read the workstation's trusted bundle catalog (coding-sandbox.nix)."""
    if not path:
        return {"pins": None, "bundles": {}, "omnigent": None}
    try:
        with open(path, encoding="utf-8") as catalog_file:
            catalog = json.load(catalog_file)
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot read bundle catalog {path}: {error}")
    return {
        "pins": catalog.get("pins"),
        "bundles": catalog.get("bundles", {}),
        "omnigent": catalog.get("omnigent"),
    }


def parse_bundles(value: Any, catalog: dict[str, Any]) -> list[dict[str, Any]]:
    """Resolve project-selected names to the workstation's own bundles.

    A name is the whole interface: a path, URL, or package attribute is never
    accepted, so a project cannot turn its policy file into a package
    specification.
    """
    if not isinstance(value, list):
        fail("profile.bundles must be an array of bundle names")
    available = catalog["bundles"]
    resolved: list[dict[str, Any]] = []
    for index, name in enumerate(value):
        field = f"profile.bundles[{index}]"
        if not isinstance(name, str):
            fail(f"{field} must be a bundle name string")
        if name not in available:
            fail(
                f"{field} {name!r} is not a platform bundle"
                f" (available: {', '.join(sorted(available)) or 'none'})"
            )
        if any(entry["name"] == name for entry in resolved):
            fail(f"{field} {name!r} duplicates another bundle")
        resolved.append({"name": name, **available[name]})
    return resolved


def parse_profile(
    value: Any,
    config_root: Path,
    mounts: list[dict[str, Any]],
    catalog: dict[str, Any],
) -> dict[str, Any]:
    if value is None:
        return {"modules": [], "digest": file_digest_data([])}
    if not isinstance(value, dict):
        fail("profile must be a table")
    unknown = set(value) - {"modules", "bundles"}
    if unknown:
        fail(f"unknown profile key(s): {', '.join(sorted(unknown))}")
    modules = value.get("modules", [])
    if not isinstance(modules, list):
        fail("profile.modules must be an array")
    resolved_modules = [
        profile_path(module, f"profile.modules[{index}]", config_root, mounts)
        for index, module in enumerate(modules)
    ]
    profile: dict[str, Any] = {
        "modules": resolved_modules,
        "digest": file_digest_data(resolved_modules),
    }
    bundles = parse_bundles(value.get("bundles", []), catalog)
    # Omit empty optional fields to preserve recorded-policy compatibility.
    if bundles:
        profile["bundles"] = bundles
    return profile


def file_digest_data(value: Any) -> str:
    data = json.dumps(value, sort_keys=True, separators=(",", ":")).encode()
    return f"sha256:{hashlib.sha256(data).hexdigest()}"


def parse_startup(
    value: Any, config_root: Path, mounts: list[dict[str, Any]]
) -> list[dict[str, Any]]:
    if value is None:
        return []
    if not isinstance(value, list):
        fail("startup must be an array of tables")
    entries: list[dict[str, Any]] = []
    names: set[str] = set()
    for index, entry in enumerate(value):
        prefix = f"startup[{index}]"
        if not isinstance(entry, dict):
            fail(f"{prefix} must be a table")
        unknown = set(entry) - {"name", "path", "args"}
        if unknown:
            fail(f"{prefix} unknown key(s): {', '.join(sorted(unknown))}")
        name = entry.get("name")
        if not isinstance(name, str) or not STARTUP_NAME_RE.fullmatch(name):
            fail(
                f"{prefix}.name must contain only letters, digits, '.', '_' or '-', and cannot begin with punctuation"
            )
        if name in names:
            fail(f"{prefix}.name {name!r} duplicates another startup entry")
        names.add(name)
        args = entry.get("args", [])
        if not isinstance(args, list) or not all(
            isinstance(argument, str) for argument in args
        ):
            fail(f"{prefix}.args must be an array of strings")
        resolved = profile_path(
            entry.get("path"), f"{prefix}.path", config_root, mounts
        )
        entries.append({"name": name, "args": args, **resolved})
    return entries


def parse_environment(value: Any) -> dict[str, str]:
    """Parse literal environment values for the unprivileged guest account.

    These values are project policy, not references to the host environment:
    accepting interpolation here would create an implicit host-credential
    channel into an untrusted project.
    """
    if value is None:
        return {}
    if not isinstance(value, dict):
        fail("environment must be a table")

    environment: dict[str, str] = {}
    for name, entry in value.items():
        if not ENVIRONMENT_NAME_RE.fullmatch(name):
            fail(f"environment key {name!r} must be a POSIX environment-variable name")
        if not isinstance(entry, str):
            fail(f"environment.{name} must be a string")
        if "\0" in entry:
            fail(f"environment.{name} must not contain a NUL byte")
        environment[name] = entry
    return dict(sorted(environment.items()))


def parse_github(value: Any) -> dict[str, Any] | None:
    """Parse the visible, non-secret description of a GitHub credential grant.

    The grant names what the host launcher may request for each agent
    session.  The App credentials and every minted token stay on the host.
    """
    if value is None:
        return None
    if not isinstance(value, dict):
        fail("github must be a table")
    unknown = set(value) - {"repository", "permissions"}
    if unknown:
        fail(f"unknown github key(s): {', '.join(sorted(unknown))}")

    repository = value.get("repository")
    if not isinstance(repository, str):
        fail('github.repository must be a string of the form "owner/name"')
    owner, separator, name = repository.partition("/")
    if (
        not separator
        or len(owner) > 39
        or not GITHUB_OWNER_RE.fullmatch(owner)
        or not GITHUB_REPOSITORY_RE.fullmatch(name)
        or name in {".", ".."}
    ):
        fail(
            f'github.repository {repository!r} must name exactly one "owner/name" repository'
        )

    permissions = value.get("permissions")
    if not isinstance(permissions, dict) or not permissions:
        fail("github.permissions must be a non-empty table")
    unknown = set(permissions) - set(GITHUB_PERMISSIONS)
    if unknown:
        fail(
            f"unsupported github permission(s): {', '.join(sorted(unknown))}"
            f" (supported: {', '.join(GITHUB_PERMISSIONS)})"
        )
    for permission, access in permissions.items():
        if access not in GITHUB_ACCESS:
            fail(f'github.permissions.{permission} must be "read" or "write"')
    return {
        "repository": repository,
        "permissions": dict(sorted(permissions.items())),
    }


def parse_omnigent(
    value: Any,
    profile: dict[str, Any],
    catalog: dict[str, Any],
) -> dict[str, Any] | None:
    """Parse the in-guest Omnigent host declaration.

    The host advertises exactly the selected `agent-*` bundles, and the package
    comes from this workstation's catalog, never from the project file.
    """
    if value is None:
        return None
    if not isinstance(value, dict):
        fail("omnigent must be a table")
    unknown = set(value) - {"server_url", "account"}
    if unknown:
        fail(f"unknown omnigent key(s): {', '.join(sorted(unknown))}")
    if "server_url" not in value:
        fail("omnigent.server_url is required")
    server_url = normalize_server_url(value.get("server_url"))
    if "account" not in value:
        fail("omnigent.account is required")
    account = normalize_account(value.get("account"))
    bundles = profile.get("bundles", [])
    agent_bundles = [
        bundle for bundle in bundles if bundle["name"].startswith("agent-")
    ]
    if not agent_bundles:
        fail("omnigent requires at least one agent-* bundle in profile.bundles")
    harnesses: list[str] = []
    for bundle in agent_bundles:
        harness = bundle["name"][len("agent-") :]
        if not harness:
            fail(f"bundle {bundle['name']!r} does not name a harness")
        harnesses.append(harness)
    metadata = catalog.get("omnigent")
    if metadata is None:
        fail("this host's catalog does not offer an Omnigent host")
    if not isinstance(metadata, dict):
        fail("omnigent catalog entry must be an object")
    fetch_domains = metadata.get("fetch_domains", [])
    if not isinstance(fetch_domains, list) or not all(
        isinstance(domain, str) for domain in fetch_domains
    ):
        fail("omnigent catalog fetch_domains must be an array of domain strings")
    packages = metadata.get("packages", [])
    if not isinstance(packages, list):
        fail("omnigent catalog packages must be an array")
    return {
        "server_url": server_url,
        "account": account,
        "harnesses": harnesses,
        "fetch_domains": [
            normalize_domain(domain, "omnigent catalog fetch_domains")
            for domain in fetch_domains
        ],
        "packages": packages,
    }


def load_secret_catalog(path: str | None) -> dict[str, Any]:
    """Read the workstation's named session secrets (coding-sandbox.nix).

    Only the non-secret description is used here; each entry's `file` is
    the host path the launcher reads at session time.
    """
    if not path:
        return {}
    try:
        with open(path, encoding="utf-8") as catalog_file:
            catalog = json.load(catalog_file)
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot read secret catalog {path}: {error}")
    if not isinstance(catalog, dict):
        fail(f"secret catalog {path} must be an object")
    return catalog


def parse_secrets(value: Any, catalog: dict[str, Any]) -> list[dict[str, Any]] | None:
    """Resolve project-selected names to the workstation's own secrets.

    As with bundles, a name is the whole interface: the worktree can only
    choose among secrets this host already offers, never name a source.
    """
    if value is None:
        return None
    if not isinstance(value, dict):
        fail("secrets must be a table")
    unknown = set(value) - {"grants"}
    if unknown:
        fail(f"unknown secrets key(s): {', '.join(sorted(unknown))}")
    grants = value.get("grants", [])
    if not isinstance(grants, list):
        fail("secrets.grants must be an array of secret names")
    resolved: list[dict[str, Any]] = []
    for index, name in enumerate(grants):
        field = f"secrets.grants[{index}]"
        if not isinstance(name, str):
            fail(f"{field} must be a secret name string")
        if name not in catalog:
            fail(
                f"{field} {name!r} is not a session secret on this host"
                f" (available: {', '.join(sorted(catalog)) or 'none'})"
            )
        if any(entry["name"] == name for entry in resolved):
            fail(f"{field} {name!r} duplicates another secret")
        entry = catalog[name]
        env = entry.get("env")
        if not isinstance(env, str) or not ENVIRONMENT_NAME_RE.fullmatch(env):
            fail(f"secret catalog entry {name!r} has an invalid env name")
        if credential_reserved(env):
            fail(f"secret catalog entry {name!r} may not set {env}")
        clash = next((other for other in resolved if other["env"] == env), None)
        if clash:
            fail(f"{field} {name!r} and {clash['name']!r} both set {env}")
        resolved.append(
            {
                "name": name,
                "description": entry.get("description", ""),
                "env": env,
                "domains": [
                    normalize_domain(domain, f"secret catalog entry {name!r} domains")
                    for domain in entry.get("domains", [])
                ],
            }
        )
    # An empty table grants nothing; record it as undeclared.
    return resolved or None


def load_ssh_catalog(path: str | None) -> dict[str, Any]:
    """Read the workstation's SSH observation targets (coding-sandbox.nix).

    Each entry is a target host's published manifest
    (modules/system/sandbox-observe.nix): public facts only.
    """
    if not path:
        return {}
    try:
        with open(path, encoding="utf-8") as catalog_file:
            catalog = json.load(catalog_file)
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot read SSH target catalog {path}: {error}")
    if not isinstance(catalog, dict):
        fail(f"SSH target catalog {path} must be an object")
    return catalog


def host_key_fingerprint(host_key: str) -> str:
    """OpenSSH's SHA256 fingerprint of a public key line."""
    blob = base64.b64decode(host_key.split()[1], validate=True)
    digest = base64.b64encode(hashlib.sha256(blob).digest()).decode().rstrip("=")
    return f"SHA256:{digest}"


def ssh_target(name: str, entry: Any) -> dict[str, Any]:
    """Validate one trusted catalog entry before it reaches the template."""

    def bad(detail: str) -> None:
        fail(f"SSH target catalog entry {name!r} {detail}")

    if not isinstance(entry, dict):
        bad("must be an object")
    if entry.get("name") != name or not SSH_TARGET_RE.fullmatch(name):
        bad("has an invalid name")
    try:
        address = ipaddress.ip_address(entry.get("address"))
    except ValueError:
        bad("has no literal IP address")
    if not is_protected(address):
        bad(f"address {address} is not in a protected range")
    port = entry.get("port")
    if type(port) is not int or not 1 <= port <= 65535:
        bad("has an invalid port")
    host_key = entry.get("host_key")
    if not isinstance(host_key, str) or not SSH_HOST_KEY_RE.fullmatch(host_key):
        bad("needs an Ed25519 host key without a comment")
    for field in ("account", "principal"):
        value = entry.get(field)
        if not isinstance(value, str) or not (
            SSH_ACCOUNT_RE if field == "account" else SSH_TARGET_RE
        ).fullmatch(value):
            bad(f"has an invalid {field}")
    if entry.get("capability") not in SSH_CAPABILITIES:
        bad("has an unsupported capability")
    units = entry.get("units", [])
    if not isinstance(units, list) or not all(
        isinstance(unit, str) and SSH_UNIT_RE.fullmatch(unit) for unit in units
    ):
        bad("has an invalid unit list")
    return {
        "name": name,
        "host": str(entry.get("host", "")),
        "address": str(address),
        "port": port,
        "host_key": host_key,
        "host_key_fingerprint": host_key_fingerprint(host_key),
        "account": entry["account"],
        "principal": entry["principal"],
        "capability": entry["capability"],
        "units": units,
    }


def parse_ssh(value: Any, catalog: dict[str, Any]) -> list[dict[str, Any]] | None:
    """Resolve project-selected SSH grants to this workstation's targets.

    A name is the whole interface: the worktree can never supply a host,
    address, port, account, principal, host key or command set.
    """
    if value is None:
        return None
    if not isinstance(value, dict):
        fail("ssh must be a table")
    unknown = set(value) - {"grants"}
    if unknown:
        fail(f"unknown ssh key(s): {', '.join(sorted(unknown))}")
    grants = value.get("grants", [])
    if not isinstance(grants, list):
        fail("ssh.grants must be an array of target names")
    resolved: list[dict[str, Any]] = []
    for index, name in enumerate(grants):
        field = f"ssh.grants[{index}]"
        if not isinstance(name, str):
            fail(f"{field} must be a target name string")
        if name not in catalog:
            fail(
                f"{field} {name!r} is not an SSH target on this host"
                f" (available: {', '.join(sorted(catalog)) or 'none'})"
            )
        if any(entry["name"] == name for entry in resolved):
            fail(f"{field} {name!r} duplicates another SSH grant")
        resolved.append(ssh_target(name, catalog[name]))
    # An empty table grants nothing; record it as undeclared.
    return resolved or None


def parse_callbacks(value: Any) -> dict[str, list[list[int]]]:
    if value is None:
        return {"port_ranges": []}
    if not isinstance(value, dict):
        fail("callbacks must be a table")
    unknown = set(value) - {"port_ranges"}
    if unknown:
        fail(f"unknown callbacks key(s): {', '.join(sorted(unknown))}")

    ranges = value.get("port_ranges", [])
    if not isinstance(ranges, list):
        fail("callbacks.port_ranges must be an array of [first, last] ranges")

    normalized: list[list[int]] = []
    for index, entry in enumerate(ranges):
        field = f"callbacks.port_ranges[{index}]"
        if not isinstance(entry, list) or len(entry) != 2:
            fail(f"{field} must be a two-integer [first, last] range")
        first, last = entry
        # bool is an int subclass, so require the exact TOML integer type.
        if type(first) is not int or type(last) is not int:
            fail(f"{field} must contain integers, not booleans or strings")
        if not 1024 <= first <= 65535 or not 1024 <= last <= 65535:
            fail(f"{field} ports must be in 1024..65535")
        if first > last:
            fail(f"{field} must not be reversed")
        normalized.append([first, last])

    normalized.sort()
    for previous, current in zip(normalized, normalized[1:]):  # noqa: RUF007 - preserve existing adjacent-pair traversal
        if current[0] <= previous[1]:
            fail(
                "callbacks.port_ranges must not contain duplicate or overlapping ranges"
            )
    return {"port_ranges": normalized}


def parse_config(
    project: Path,
    catalog: dict[str, Any],
    secret_catalog: dict[str, Any],
    ssh_catalog: dict[str, Any] | None = None,
) -> dict[str, Any]:
    config_path = find_config_path(project)
    if config_path is None:
        return {
            "version": 1,
            "network": {},
            "callbacks": {"port_ranges": []},
            "environment": {},
            "storage": {"nix_store": "instance"},
            "mounts": [],
            "profile": {
                "modules": [],
                "digest": file_digest_data({"modules": [], "startup": []}),
            },
            "startup": [],
            "github": None,
            "secrets": None,
            "ssh": None,
            "omnigent": None,
            "config_path": None,
            "config_root": project,
        }
    try:
        with config_path.open("rb") as config_file:
            config = tomllib.load(config_file)
    except (OSError, tomllib.TOMLDecodeError) as error:
        fail(f"cannot read {config_path}: {error}")
    if not isinstance(config, dict):
        fail(".sandbox.toml must contain a table")
    unknown = set(config) - {
        "version",
        "network",
        "callbacks",
        "environment",
        "storage",
        "mounts",
        "profile",
        "startup",
        "github",
        "secrets",
        "ssh",
        "omnigent",
    }
    if unknown:
        fail(f"unknown top-level key(s): {', '.join(sorted(unknown))}")
    if config.get("version", 1) != 1:
        fail("version must be 1")
    network = config.get("network", {})
    if not isinstance(network, dict):
        fail("network must be a table")
    unknown = set(network) - {
        "mode",
        "internal_domains",
        "internal_cidrs",
        "public_domains",
        "drop_github_after_provision",
    }
    if unknown:
        fail(f"unknown network key(s): {', '.join(sorted(unknown))}")
    callbacks = parse_callbacks(config.get("callbacks"))
    environment = parse_environment(config.get("environment"))
    github = parse_github(config.get("github"))
    if github is not None:
        reserved = [name for name in environment if credential_reserved(name)]
        if reserved:
            fail(
                "environment must not set "
                + ", ".join(reserved)
                + " when [github] grants a session credential"
            )
    secrets = parse_secrets(config.get("secrets"), secret_catalog)
    # [environment] is sourced in every agent shell, so a literal of the same
    # name would silently replace the granted secret.
    reserved = [
        name
        for name in environment
        if any(secret["env"] == name for secret in secrets or [])
    ]
    if reserved:
        fail(
            "environment must not set "
            + ", ".join(reserved)
            + " when [secrets] grants it as a session secret"
        )
    ssh = parse_ssh(config.get("ssh"), ssh_catalog or {})
    if ssh is not None:
        reserved = [name for name in environment if name in SSH_RESERVED_ENVIRONMENT]
        if reserved:
            fail(
                "environment must not set "
                + ", ".join(reserved)
                + " when [ssh] grants a session credential"
            )
    storage = config.get("storage", {})
    if not isinstance(storage, dict):
        fail("storage must be a table")
    unknown = set(storage) - {"nix_store"}
    if unknown:
        fail(f"unknown storage key(s): {', '.join(sorted(unknown))}")
    nix_store = storage.get("nix_store", "instance")
    if nix_store not in {"instance", "persistent"}:
        fail('storage.nix_store must be "instance" or "persistent"')
    mounts = parse_mounts(config.get("mounts"), config_path.parent)
    profile = parse_profile(config.get("profile"), config_path.parent, mounts, catalog)
    startup = parse_startup(config.get("startup"), config_path.parent, mounts)
    omnigent = parse_omnigent(config.get("omnigent"), profile, catalog)
    if omnigent is not None:
        reserved = sorted(
            name
            for name in environment
            if name.startswith(OMNIGENT_RESERVED_ENVIRONMENT_PREFIX)
        )
        if reserved:
            fail(
                "environment must not set "
                + ", ".join(reserved)
                + " when [omnigent] is declared"
            )
    digest_input: dict[str, Any] = {"modules": profile["modules"], "startup": startup}
    if "bundles" in profile:
        # Name and source digest only: store paths follow the workstation's
        # lock and are verified in the guest rather than compared.
        digest_input["bundles"] = [
            {"name": bundle["name"], "digest": bundle["digest"]}
            for bundle in profile["bundles"]
        ]
    if omnigent is not None:
        digest_input["omnigent"] = {
            "server_url": omnigent["server_url"],
            "account": omnigent["account"],
            "harnesses": omnigent["harnesses"],
        }
    profile["digest"] = file_digest_data(digest_input)
    return {
        "version": 1,
        "network": network,
        "callbacks": callbacks,
        "environment": environment,
        "storage": {"nix_store": nix_store},
        "mounts": mounts,
        "profile": profile,
        "startup": startup,
        "github": github,
        "secrets": secrets,
        "ssh": ssh,
        "omnigent": omnigent,
        "config_path": config_path,
        "config_root": config_path.parent,
    }


def secret_domain_coverage(
    domain: str,
    mode: str,
    internal_domains: list[str],
    internal_cidrs: list[str],
    public_domains: list[str],
) -> str:
    """Whether the network policy lets the guest reach a secret's domain.

    Reported, never enforced: a secret grants no network reach of its own.
    """
    if mode == "open":
        return "open network"
    if domain in internal_domains:
        return "granted"
    if mode == "restricted" and domain in public_domains:
        return "granted by public_domains"
    try:
        addresses = resolve(domain)
    except PolicyError:
        return "NOT GRANTED (unresolvable here)"
    if mode == "public" and not any(is_protected(address) for address in addresses):
        return "public internet"
    networks = [ipaddress.ip_network(cidr) for cidr in internal_cidrs]
    if all(
        any(
            address.version == network.version and address in network
            for network in networks
        )
        for address in addresses
    ):
        return "granted by internal_cidrs"
    return "NOT GRANTED"


def render_policy(
    project: Path,
    override_mode: str | None,
    catalog: dict[str, Any] | None = None,
    secret_catalog: dict[str, Any] | None = None,
    coverage: bool = False,
    ssh_catalog: dict[str, Any] | None = None,
) -> dict[str, Any]:
    catalog = catalog or {"pins": None, "bundles": {}}
    config = parse_config(project, catalog, secret_catalog or {}, ssh_catalog or {})
    network = config["network"]
    requested_mode = network.get("mode", "public")
    if requested_mode not in {"public", "restricted", "open"}:
        fail("network.mode must be public, restricted, or open")
    mode = override_mode or requested_mode
    if "drop_github_after_provision" in network:
        if not isinstance(network["drop_github_after_provision"], bool):
            fail("network.drop_github_after_provision must be a boolean")
        if mode != "restricted":
            fail(
                "network.drop_github_after_provision is valid only when the effective network mode is restricted"
            )
        if network["drop_github_after_provision"] and config["github"] is not None:
            fail(
                "network.drop_github_after_provision = true cannot be combined with a [github] grant"
            )

    internal_domains = unique(
        [
            normalize_domain(value, "network.internal_domains")
            for value in string_array(network, "internal_domains")
        ]
    )
    public_domains = unique(
        [
            normalize_domain(value, "network.public_domains")
            for value in string_array(network, "public_domains")
        ]
    )
    if public_domains and mode != "restricted":
        fail(
            "network.public_domains is valid only when the effective network mode is restricted"
        )
    if mode == "restricted":
        # A bundle or package the guest must build names the hosts its
        # fetches use. Restricted mode never widens on its own, so the project
        # declares them, and the plan fails before VM creation rather than
        # mid-build.
        allowed = {*BASE_RESTRICTED_DOMAINS, *public_domains}
        for bundle in config["profile"].get("bundles", []):
            missing = [
                domain
                for domain in bundle.get("fetch_domains", [])
                if domain not in allowed
            ]
            if missing:
                fail(
                    f"bundle {bundle['name']} builds in the guest and needs "
                    + ", ".join(missing)
                    + " in network.public_domains for restricted mode"
                )
        omnigent = config.get("omnigent")
        if omnigent is not None:
            server_host = urlsplit(omnigent["server_url"]).hostname
            if (
                server_host not in public_domains
                and server_host not in internal_domains
            ):
                fail(
                    f"omnigent server host {server_host} must be in "
                    "network.public_domains or network.internal_domains for restricted mode"
                )
            missing = [
                domain
                for domain in omnigent.get("fetch_domains", [])
                if domain not in allowed
            ]
            if missing:
                fail(
                    "omnigent-host builds in the guest and needs "
                    + ", ".join(missing)
                    + " in network.public_domains for restricted mode"
                )

    grants_v4: set[str] = set()
    grants_v6: set[str] = set()
    resolved_internal_domains: list[dict[str, Any]] = []
    for domain in internal_domains:
        addresses = resolve(domain)
        public_addresses = [
            str(address) for address in addresses if not is_protected(address)
        ]
        if public_addresses:
            fail(
                f"network.internal_domains entry {domain} resolved to public address(es): "
                + ", ".join(public_addresses)
                + "; use network.public_domains only in restricted mode"
            )
        for address in addresses:
            (grants_v4 if address.version == 4 else grants_v6).add(str(address))
        resolved_internal_domains.append(
            {"name": domain, "addresses": [str(address) for address in addresses]}
        )

    normalized_cidrs: list[str] = []
    for value in string_array(network, "internal_cidrs"):
        if not isinstance(value, str):
            fail("network.internal_cidrs entries must be strings")
        try:
            cidr = ipaddress.ip_network(value, strict=True)
        except ValueError as error:
            fail(f"invalid network.internal_cidrs entry {value!r}: {error}")
        if not any(
            cidr.subnet_of(protected) for protected in protected_networks(cidr.version)
        ):
            fail(
                f"network.internal_cidrs entry {cidr} is not wholly within a protected range"
            )
        normalized_cidrs.append(str(cidr))
        (grants_v4 if cidr.version == 4 else grants_v6).add(str(cidr))

    strict_domains: list[dict[str, Any]] = []
    if mode == "restricted":
        for domain in unique(
            [*BASE_RESTRICTED_DOMAINS, *public_domains, *internal_domains]
        ):
            addresses = resolve(domain)
            if domain not in internal_domains and any(
                is_protected(address) for address in addresses
            ):
                fail(
                    f"restricted public domain {domain} resolved to a protected address"
                )
            strict_domains.append(
                {"name": domain, "addresses": [str(address) for address in addresses]}
            )

    strict_v4 = sorted(
        {
            address
            for domain in strict_domains
            for address in domain["addresses"]
            if ipaddress.ip_address(address).version == 4
        },
        key=lambda address: int(ipaddress.ip_address(address)),
    )
    strict_v6 = sorted(
        {
            address
            for domain in strict_domains
            for address in domain["addresses"]
            if ipaddress.ip_address(address).version == 6
        },
        key=lambda address: int(ipaddress.ip_address(address)),
    )

    policy = {
        "version": 1,
        "mode": mode,
        "mode_source": "command line"
        if override_mode
        else (".sandbox.toml" if "mode" in network else "default"),
        "config_path": str(config["config_path"]) if config["config_path"] else None,
        "config_root": str(config["config_root"]),
        "mounts": config["mounts"],
        "callbacks": config["callbacks"],
        "storage": config["storage"],
        "environment": config["environment"],
        "profile": config["profile"],
        "startup": config["startup"],
        "protected_v4": [str(network) for network in PROTECTED_V4],
        "protected_v6": [str(network) for network in PROTECTED_V6],
        "internal_domains": resolved_internal_domains,
        "internal_cidrs": unique(normalized_cidrs),
        "grants_v4": sorted(
            grants_v4,
            key=lambda address: (
                ipaddress.ip_network(address, strict=False).prefixlen,
                int(ipaddress.ip_network(address, strict=False).network_address),
            ),
        ),
        "grants_v6": sorted(
            grants_v6,
            key=lambda address: (
                ipaddress.ip_network(address, strict=False).prefixlen,
                int(ipaddress.ip_network(address, strict=False).network_address),
            ),
        ),
        "strict_domains": strict_domains,
        "strict_v4": strict_v4,
        "strict_v6": strict_v6,
    }
    # An omitted key keeps existing recorded policies compatible. The choice
    # is policy; the post-provision DNS snapshot is derived, like strict_*.
    if "drop_github_after_provision" in network:
        policy["drop_github_after_provision"] = network["drop_github_after_provision"]
    if network.get("drop_github_after_provision", False):
        runtime_domains = [
            entry
            for entry in strict_domains
            if entry["name"] not in GITHUB_BOOTSTRAP_DOMAINS
        ]
        runtime_addresses = {
            address for entry in runtime_domains for address in entry["addresses"]
        }
        policy["post_provision"] = {
            "strict_domains": runtime_domains,
            "strict_v4": [
                address for address in strict_v4 if address in runtime_addresses
            ],
            "strict_v6": [
                address for address in strict_v6 if address in runtime_addresses
            ],
        }
    # Omit undeclared grants to preserve credential-free recorded policies.
    if config["github"] is not None:
        policy["github"] = config["github"]
    coverage_public_domains = [
        domain
        for domain in public_domains
        if not network.get("drop_github_after_provision", False)
        or domain not in GITHUB_BOOTSTRAP_DOMAINS
    ]
    # Likewise only when declared. Only each name and env are policy; the
    # catalog's description and domains, and the coverage computed from them,
    # are display-only and excluded from the compared contract. Coverage
    # costs DNS lookups, so it is computed only when asked for (plan/start).
    if config["secrets"] is not None:
        policy["secrets"] = [
            {
                **secret,
                **(
                    {
                        "coverage": {
                            domain: secret_domain_coverage(
                                domain,
                                mode,
                                internal_domains,
                                normalized_cidrs,
                                coverage_public_domains,
                            )
                            for domain in secret["domains"]
                        }
                    }
                    if coverage
                    else {}
                ),
            }
            for secret in config["secrets"]
        ]
    # Likewise only when declared. Each grant derives its own exact network
    # exception: one address and one TCP port, never a CIDR, so selecting a
    # target opens nothing else on that host or its network. The published
    # unit list is display-only: the target enforces it, so a unit added or
    # withheld there needs no VM recreation.
    if config["ssh"] is not None:
        policy["ssh"] = config["ssh"]
        policy["ssh_endpoints_v4"] = [
            f"{grant['address']} . {grant['port']}"
            for grant in config["ssh"]
            if ipaddress.ip_address(grant["address"]).version == 4
        ]
        policy["ssh_endpoints_v6"] = [
            f"{grant['address']} . {grant['port']}"
            for grant in config["ssh"]
            if ipaddress.ip_address(grant["address"]).version == 6
        ]
    # Likewise only when declared. The table is policy; the catalog's package
    # path and fetch hosts, and the reach computed from them, are display-only
    # and excluded from the compared contract.
    if config["omnigent"] is not None:
        omnigent = config["omnigent"]
        omnigent_output: dict[str, Any] = {
            "server_url": omnigent["server_url"],
            "account": omnigent["account"],
            "harnesses": omnigent["harnesses"],
            "fetch_domains": omnigent["fetch_domains"],
            "packages": omnigent["packages"],
        }
        if coverage:
            omnigent_output["coverage"] = secret_domain_coverage(
                urlsplit(omnigent["server_url"]).hostname,
                mode,
                internal_domains,
                normalized_cidrs,
                coverage_public_domains,
            )
        policy["omnigent"] = omnigent_output
    # The guest flake's locked revisions, recorded for display. Like the
    # strict-domain addresses, they are excluded from the compared contract.
    if catalog["pins"] is not None:
        policy["guest_pins"] = catalog["pins"]
    return policy


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=Path)
    parser.add_argument("--network", choices=("public", "restricted", "open"))
    parser.add_argument(
        "--coverage",
        action="store_true",
        help="report whether the network policy reaches each secret's domains",
    )
    arguments = parser.parse_args()
    try:
        policy = render_policy(
            arguments.project.resolve(),
            arguments.network,
            load_catalog(os.environ.get("SANDBOX_BUNDLE_CATALOG")),
            load_secret_catalog(os.environ.get("SANDBOX_SECRET_CATALOG")),
            arguments.coverage,
            load_ssh_catalog(os.environ.get("SANDBOX_SSH_CATALOG")),
        )
    except PolicyError as error:
        print(f"sandbox policy: {error}", file=sys.stderr)
        raise SystemExit(1) from error
    print(json.dumps(policy, sort_keys=True, separators=(",", ":")))


if __name__ == "__main__":
    main()
