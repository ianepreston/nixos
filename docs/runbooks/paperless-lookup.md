# Paperless lookup for agent sessions

`paperless-lookup` is a read-only command that lets agent sessions on terra find
documents in Paperless-ngx and quote them as evidence (#1045). It searches by
keyword (`search`), pages OCR text (`get`), and asks Paperless's RAG chat
(`ask`) for an LLM-written answer grounded in retrieved documents. It is
installed by the `paperless-lookup` home-manager aspect
([`modules/programs/paperless-lookup.nix`](../../modules/programs/paperless-lookup.nix)),
and the script lives in
[`_paperless-lookup/paperless-lookup.py`](../../modules/programs/_paperless-lookup/paperless-lookup.py).
Originals stay in Paperless. A curated note links to a document by its URL.

It points at **amos1 (prod)** (#1225). The dev instance on hpp-1 keeps a reader
account and two test documents for exercising the tool; see
[Prod setup](#prod-setup) and [Verifying](#verifying).

## Using it

```sh
paperless-lookup search 'water heater warranty' --tag house --limit 3
paperless-lookup get 42 --max-chars 4000
paperless-lookup get 42 --start 4000 --max-chars 4000
paperless-lookup ask 'how long is the inverter covered if it fails?'
paperless-lookup ask 'what does the warranty exclude?' --doc 34
```

Output is one JSON object. Each search result carries `id`, `title`, `url` (the
web UI page), `original_url`, `created`, `correspondent`, `document_type`,
`tags`, `page_count` and an `excerpt` built from Paperless's full-text
highlights. Search defaults to 5 results, with a maximum of 25. A zero-result
search includes a `hint` suggesting `ask` for paraphrased questions. `get`
returns the same metadata plus notes and a slice of the OCR text: 2000
characters by default, at most 20000. Use `--start` to page through the text.
`content_chars` and `truncated` say how much text is left.

`ask` sends a one-shot question to Paperless's chat endpoint (`--doc ID`
restricts the answer to one document) and prints `question`, `document_id`,
`answer`, `references` and `note`. Each reference carries `id`, `title` and the
same `url` as `search` and `get`. References are the documents chat retrieved
as context, not necessarily those cited in the answer. If the response lacks a
usable metadata trailer, `references` is `[]` and a `warning` field says so.
An unknown `--doc` ID exits 5; an existing document this token cannot see
returns 403 and exits 3.

The answer is LLM-written and untrusted. Verify it with `get <id>` and quote the
OCR text, not the answer. A question with no matching document can still return
HTTP 200 prose, which passes through unchanged. `ask` needs Paperless's chat
backend on terra (Basalt); when that backend fails, Paperless's chat endpoint
usually still answers HTTP 200 with prose ending in
`Sorry, something went wrong while generating a response.` rather than a 503.
`ask` recognizes that text and also maps an HTTP 503 to exit 4. Chat waits on
an LLM completion, so `ask` uses a 180 s timeout while `search` and `get` keep
30 s.

The exit status separates zero matches from a failed lookup:

| Exit | Meaning |
| ---- | ------- |
| 0 | success, including zero matches (`"count": 0`) |
| 2 | usage error |
| 3 | authentication or permission failure, or a redirect (something other than the API answered); `ask --doc` on an existing-but-unshared document gives 403 |
| 4 | unreachable: DNS, connect, TLS, timeout, 5xx, or a failed chat backend (a chat 503 or its HTTP 200 error prose) |
| 5 | no such document: `get` gets 404, `ask --doc` gets HTTP 400 `Document not found` |
| 6 | URL or token file missing |

Failures print `{"error": …, "detail": …}` on stderr. `PAPERLESS_LOOKUP_URL` and
`PAPERLESS_LOOKUP_TOKEN_FILE` override the built-in instance and token path, so
you can point the tool at a different instance by hand.

OCR text has no page markers, and `page_count` is the only page fact the API
returns. Cite a page only after checking it in the original.

## Why a CLI and not an MCP server

A command on `PATH` reaches every harness the Omnigent host runs (Claude Code,
pi, opencode) through its shell tool. Nothing has to be registered with each
harness. The host's systemd unit already has `/etc/profiles/per-user/<user>/bin`
on its `PATH`. The packaged candidates compared in #1045 fit worse:

- [chrisguidry/paperless-mcp](https://github.com/chrisguidry/paperless-mcp)
  needs Python 3.15 and fastmcp ≥ 4.2. nixpkgs-unstable has fastmcp 3.4.7, so
  packaging it means overriding a dependency chain or adding a uv2nix input.
- [julianfbeck/paperless-cli](https://github.com/julianfbeck/paperless-cli)
  v0.1.0 discards Paperless's search highlights, so it returns no excerpts.
  It prints full text with no limit, and it ships upload, edit and delete
  commands.

The script's only non-GET request is the chat query (`POST
/api/documents/chat/`), whose path is hard-coded and reachable only from `ask`;
it reads and never writes. It never follows a redirect, so it cannot send the
token anywhere except the API. That keeps it read-only even if the token has
more permissions than it should. The token's own permissions are the second
layer of protection.

## The reader account

The token belongs to a dedicated Paperless user, `agent-reader`. It has no
usable password and these global permissions only:
`view_document`, `view_tag`, `view_correspondent`, `view_documenttype`,
`view_customfield` and `view_note`.

> [!IMPORTANT]
> Paperless shows a user the documents it owns, the documents shared with it,
> and **every document that has no owner**. A view-only account is therefore
> restricted only for documents that have an owner. To keep a document out of
> agents' reach, give it an owner and don't share it with `agent-reader`. To
> make an owned document visible, grant `agent-reader` view permission on it.

Create the account in a Django shell rather than the web UI. The UI can only
generate a token for the logged-in user, and this account can't log in.

Start the shell on the server:

```sh
ssh -t hpp-1 sudo paperless-manage shell
```

In the shell, create the account, grant the permissions and write the token to
a root-only file, so it never appears on screen:

```python
import os
from django.contrib.auth.models import User, Permission
from rest_framework.authtoken.models import Token
u, _ = User.objects.get_or_create(username="agent-reader")
u.set_unusable_password(); u.save()
u.user_permissions.set(Permission.objects.filter(content_type__app_label="documents", codename__in=["view_document", "view_tag", "view_correspondent", "view_documenttype", "view_customfield", "view_note"]))
fd = os.open("/root/paperless-agent-reader.token", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, Token.objects.get_or_create(user=u)[0].key.encode()); os.close(fd)
```

## Storing the token on terra

The token goes in terra's host sops file as `paperless-lookup/api_token`. The
home-manager half of `modules/system/sops.nix` decrypts it to
`~/.config/sops-nix/secrets/paperless-lookup-api-token`, and the tool reads that
file each time it runs. Print the token on the server, then paste it into the
editor:

```sh
ssh -t hpp-1 sudo cat /root/paperless-agent-reader.token
task secrets:edit:terra
```

Add it under a `paperless-lookup:` mapping as `api_token: <token>`. Then publish
and pin as described in [secrets.md](../agents/secrets.md), rebuild terra, and
delete the file on the server:

```sh
ssh -t hpp-1 sudo rm /root/paperless-agent-reader.token
```

## Prod setup

On amos1 every document is owned by one user, so nothing is visible to a
view-only account until it is shared. Two things make `agent-reader` see
everything:

- a one-time `assign_perm("view_document", reader, doc)` (from
  `guardian.shortcuts`) over all documents that existed at setup (21 on
  2026-12-12);
- a Paperless workflow, `share-with-agent-reader` (trigger *Document Added*,
  all sources; action *Assignment* with `agent-reader` under view users), which
  shares each new document as it is consumed.

The workflow lives in the Paperless database, not in this flake; restic covers
that database. It cannot filter by owner, so a document another user adds is
shared with the agent too. To keep a document out of reach, remove
`agent-reader`'s view permission on it, or disable the workflow.

On amos1 `paperless-manage shell` runs as the `paperless` user, so the
`/root/...` token path above is not writable there. Write the token under
`settings.DATA_DIR` (`/var/lib/paperless-ngx`) instead, read it with `sudo cat`,
and delete it after storing it. To re-provision, repeat the account steps, the
sharing loop and the workflow on amos1, then store the token on terra.

## Verifying

The dev instance has two disposable test documents, both tagged
`paperless-lookup-test` with document type `Lookup Test` and containing the
phrase `quokka marmalade invoice 7731`. `lookup-test-alpha` is shared with
`agent-reader`. `lookup-test-bravo` has an owner and is not shared.

```sh
paperless-lookup search 'quokka marmalade' --tag paperless-lookup-test --type 'Lookup Test'
paperless-lookup search 'zzqxjv nonexistent phrase'
paperless-lookup get 13
```

Expected results:

- The first search returns only alpha, with an excerpt containing the phrase.
- The second prints `"count": 0` and exits 0.
- `get 13` (bravo) exits 5.

A PATCH with the reader token is refused with 403.
