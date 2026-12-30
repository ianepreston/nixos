#!/usr/bin/env python3
"""Refuse to run the guest Omnigent host under the wrong account.

Runs as the ExecStartPre of the agent's omnigent-host user service. It reads
the login through Omnigent's own auth helpers so the token-file lock is
respected, checks GET /v1/me against the policy account, and on a mismatch
requests revocation of that login, clears it, and refuses to connect.
"""

from __future__ import annotations

import json
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any


def _fail(message: str) -> int:
    print(f"sandbox: {message}", file=sys.stderr)
    return 1


def _token_file() -> Path:
    from omnigent import cli_auth

    path_function = getattr(cli_auth, "_token_file_path", None)
    if callable(path_function):
        return Path(path_function())
    import os

    override = os.environ.get("OMNIGENT_DATA_DIR")
    root = Path(override).expanduser() if override else Path.home() / ".omnigent"
    return root / "auth_tokens.json"


def _stored_entry(server_url: str) -> dict[str, Any] | None:
    """Return this server's stored auth record as untrusted data."""
    try:
        data = json.loads(_token_file().read_text())
    except (OSError, json.JSONDecodeError):
        return None
    if not isinstance(data, dict):
        return None
    wanted = server_url.rstrip("/")
    for key, entry in data.items():
        if (
            isinstance(key, str)
            and key.rstrip("/") == wanted
            and isinstance(entry, dict)
        ):
            return entry
    return None


def _http_open(request: urllib.request.Request, timeout: float) -> Any:
    return urllib.request.urlopen(request, timeout=timeout)


def _request_revocation(server_url: str, entry: dict[str, Any]) -> bool:
    """Ask the policy server to revoke the stored login grant."""
    refresh = entry.get("refresh_token")
    token = entry.get("token")
    headers = {"Accept": "application/json"}
    if isinstance(refresh, str) and refresh:
        body = urllib.parse.urlencode({"refresh_token": refresh}).encode()
        headers["Content-Type"] = "application/x-www-form-urlencoded"
    elif isinstance(token, str) and token:
        body = b""
        headers["Authorization"] = f"Bearer {token}"
    else:
        return False
    request = urllib.request.Request(
        f"{server_url.rstrip('/')}/oauth/revoke",
        data=body,
        headers=headers,
        method="POST",
    )
    try:
        with _http_open(request, 10.0) as response:
            return 200 <= response.status < 300
    except Exception:  # noqa: BLE001 - any failure is reported as not revoked
        return False


def _verify(server_url: str, token: str) -> tuple[str | None, str | None]:
    request = urllib.request.Request(
        f"{server_url.rstrip('/')}/v1/me",
        headers={"Authorization": f"Bearer {token}", "Accept": "application/json"},
    )
    try:
        with _http_open(request, 10.0) as response:
            final_url = getattr(response, "geturl", lambda: server_url)()
            if (
                urllib.parse.urlsplit(final_url).hostname
                != urllib.parse.urlsplit(server_url).hostname
            ):
                return (
                    None,
                    "the server redirected to another host; Databricks-fronted servers are not supported",
                )
            if not 200 <= response.status < 300:
                return None, f"identity check returned HTTP {response.status}"
            payload = json.loads(response.read())
    except urllib.error.HTTPError as error:
        if error.code == 401:
            return (
                None,
                "the server rejected the stored login (HTTP 401); run sandbox exec -- omnigent login --server "
                + server_url,
            )
        return None, f"identity check returned HTTP {error.code}"
    except (urllib.error.URLError, OSError, json.JSONDecodeError) as error:
        reason = getattr(error, "reason", error)
        return None, f"cannot reach {server_url}/v1/me: {reason}"
    if not isinstance(payload, dict) or not isinstance(payload.get("user_id"), str):
        return None, "the server returned an unexpected /v1/me response"
    return payload["user_id"], None


def main(argv: list[str] | None = None) -> int:
    arguments = sys.argv[1:] if argv is None else argv
    if len(arguments) != 2:
        return _fail("usage: omnigent-identity-check SERVER_URL ACCOUNT")
    server_url, account = arguments
    try:
        from omnigent import cli_auth
    except Exception as error:  # noqa: BLE001 - missing/broken package is a failed check
        return _fail(f"cannot load Omnigent auth helpers: {error}")

    entry = _stored_entry(server_url)
    if entry is not None and entry.get("auth_type") == "databricks":
        return _fail(
            "this guest holds a Databricks login pointer; Databricks-fronted Omnigent servers are not supported"
        )

    token = None
    try:
        token = cli_auth.refresh_stored_token(server_url)
        if not token:
            token = cli_auth.load_token(server_url)
    except Exception as error:  # noqa: BLE001 - unreadable login must fail closed
        return _fail(f"cannot read the stored Omnigent login: {error}")
    if not token:
        # Fail closed: a running host re-reads the token file on every connect
        # attempt, so starting it unverified would let a later login under the
        # wrong account connect without this check. The unit restarts and
        # picks up the login once the user runs `omnigent login`.
        return _fail(
            "no valid Omnigent login is stored for "
            f"{server_url}; run sandbox exec -- omnigent login --server {server_url}"
        )

    user_id, error = _verify(server_url, token)
    if error is not None:
        return _fail(error)
    if user_id == account:
        return 0

    print(
        f"sandbox: Omnigent host is logged in as {user_id}, expected {account}; "
        "refusing to connect",
        file=sys.stderr,
    )
    stored = _stored_entry(server_url) or entry
    revoked = _request_revocation(server_url, stored)
    if not revoked:
        print(
            "sandbox: could not request revocation of that Omnigent login; clearing the local login anyway",
            file=sys.stderr,
        )
    try:
        cli_auth.clear_token(server_url)
    except Exception as error:  # noqa: BLE001 - report any clear failure
        return _fail(f"cannot clear the wrong-account Omnigent login: {error}")
    if revoked:
        print(
            "sandbox: requested revocation and cleared the Omnigent login",
            file=sys.stderr,
        )
    return 1


if __name__ == "__main__":
    sys.exit(main())
