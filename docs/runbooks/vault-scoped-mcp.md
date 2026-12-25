# Vault-scoped MCP servers for coding agents

`myAgentMcp` lets agent sessions started in the second-brain Obsidian vault reach
read-only MCP servers without adding them to every session on the machine. One
typed declaration in home-manager renders project-scoped configs for pi, Claude
Code and opencode into the vault. The option and renderer live in
[`modules/programs/agent-mcp.nix`](../../modules/programs/agent-mcp.nix); the
generated Nix option reference is [`docs/reference/options.md`](../reference/options.md).

The first service is Wealthfolio (`myAgentMcp.servers.wealthfolio` on terra,
wired in [`modules/hosts/terra.nix`](../../modules/hosts/terra.nix)). Its
server side is enabled in [`modules/apps/wealthfolio.nix`](../../modules/apps/wealthfolio.nix).

## Where the files go

Activation writes real files into the vault with `install -D -m 0644` from
generated store content. They are never store symlinks: Obsidian Sync never
carries symlinks, and a store symlink is read-only for clients. Activation
overwrites them on every switch, so do not hand-edit them; declare changes in
Nix instead.

| Path | Client | Obsidian Sync |
| ---- | ------ | ------------- |
| `<vault>/.pi/mcp.json` | pi project config | Root dot-folder `.pi` is excluded, so local to the machine. |
| `<vault>/.mcp.json` | Claude Code project `.mcp.json` | A root dot-file, not a dot-folder; it contains only the URL and a `$HOME/.local/bin` helper command, never a secret or machine-specific absolute path, so it stays harmless if Sync carries it. |
| `<vault>/.opencode/opencode.json` | opencode project config | Lives in the root dot-folder `.opencode`, which Sync excludes, so it is local to the machine and does not appear in the Obsidian UI. opencode reads `opencode.json` from each `.opencode` directory and merges it over the global config. |

The per-server helper `~/.local/bin/agent-mcp-<server>-auth` is outside the
vault. It reads the decrypted token file at connection time and prints either
`Bearer <token>` (`header`, for pi) or `{"Authorization":"Bearer <token>"}`
(`json`, for Claude Code's `headersHelper`). No token value is written into the
store, the vault, or the JSON configs.

Global agent configs are untouched: `~/.pi/agent/mcp.json` still contains only
the keyless Exa and Parallel search servers declared by `myPi.mcpServers` in
[`modules/programs/vibes.nix`](../../modules/programs/vibes.nix), and
`~/.config/opencode/opencode.json` gains no vault server.

## Credentials are runtime references

`myAgentMcp.servers.<name>.auth.bearerTokenFile` is an absolute path to a
runtime file holding the token, normally a sops-nix decrypted secret declared
in the same host's home-manager configuration. Never put a credential value in
a vault file, a Nix string, or the store. For Wealthfolio below,
`wealthfolio-mcp/api_token` must be added to terra's nix-secrets file,
published, and pinned in this flake before this change merges (see the
[merge precondition](#wealthfolio)): a missing declared key fails the whole
terra secret manifest, not just this client's connection.

Each client gets a different reference to that file:

- **pi:** `headers.Authorization = "!$HOME/.local/bin/agent-mcp-<name>-auth header"`.
  pi runs a `!command` value per resolution and uses its stdout.
- **opencode:** `headers.Authorization = "Bearer {file:<tokenPath>}"`. opencode
  substitutes file contents when it loads the config.
- **Claude Code:** `headersHelper = "$HOME/.local/bin/agent-mcp-<name>-auth json"`.
  Claude Code runs the helper when connecting and merges the JSON headers.

The helper strips surrounding newlines and JSON-escapes the header value with
`jq`. If the runtime token file is missing or unreadable, the helper exits
nonzero and the client connection fails rather than sending an empty
credential.

Two different failures look different and must not be confused:

- **The key is absent from the sops file/manifest.** A declared `sops.secrets`
  key must exist in the host's sops file (`nix-secrets`, here terra's
  `sops/terra.yaml`). sops-nix stops on the first missing key before it stages
  or swaps any secret, so the whole terra home-manager secret manifest fails:
  every secret in that generation is not installed (`ssh/ed25519`,
  `ssh/ed25519_sk_1`, `ssh/ed25519_sk_2`, `llama-cpp/api_key`,
  `opencode-go/api_key`, `paperless-lookup/api_token`, and `coding-sandbox/*`
  included). The home-manager activation and switch fail, and after a reboot or
  full logout the previous generation is gone and those secret links dangle.
  `validateSopsFiles = false` in `modules/system/sops.nix` hides the missing
  key at evaluation and build time, so `task check` still passes. Terra
  auto-upgrades nightly from `main`, so merging the declaration before the key
  exists can break terra on its next automatic switch.
- **The token is present but invalid, expired, or revoked (401).** sops-nix
  installs all secrets normally and the helper prints `Authorization: Bearer
  <token>`; Wealthfolio rejects the PAT with 401 and the MCP client reports an
  authentication/connection failure. Fix by minting a read-only PAT and
  updating `wealthfolio-mcp/api_token`; this is not a sops manifest failure.

## Adding a server

Enable `agent-mcp` on the host's home-manager shared modules (terra already
does), declare the secret once, and contribute a server:

```nix
sops.secrets."example-mcp/api_token".path = "${config.xdg.configHome}/sops-nix/secrets/example-mcp-api-token";

myAgentMcp.servers.example = {
  url = "https://example.ipreston.net/mcp";
  description = "What this server offers, in one line for pi.";
  auth.bearerTokenFile = config.sops.secrets."example-mcp/api_token".path;
  # Optional pi exposure; omit to leave pi's default codemode.
  pi.exposure = "direct";
};
```

The server name must match `[A-Za-z0-9_-]+`. Omit `auth` for a keyless server.
`vaultPath` defaults to `~/src/second-brain`; the option reference has the
field schema. After changing the option schema run `task docs:options` and
commit the regenerated reference.

Read-only servers belong here only when the upstream enforces read-only access
itself (a read-scoped token, a view-only account, or a read-only endpoint).
`myAgentMcp` does not filter MCP tools by name across clients, and opencode's
MCP `execute` path can bypass per-tool denies (#515), so scope at the service
token.

## Threat model and scoping

The vault is personal data, and these tools expose financial, health or
house-control data. Registering them globally would make them reachable from
every session on every host, including sessions reading untrusted web content
or unrelated repositories, and would bloat the tool schemas loaded by every
session. Project configs scope them to sessions whose working directory is the
vault, because pi, Claude Code and opencode load project config from the cwd.

That scope is a blast-radius limit, not a sandbox against a prompt-injected
agent once a vault session is running: an agent allowed to call a read tool can
still be induced to read and exfiltrate what that tool returns, and queries are
an outbound channel. Keep shell and edit permission prompts on, give each
service its own least-privilege read-only token, and never copy these entries
into the global pi/opencode/Claude configs.

## Wealthfolio

> [!IMPORTANT]
> **Merge precondition:** this change must not merge to `main` until
> `wealthfolio-mcp/api_token` has been added to terra's nix-secrets file,
> published and merged to `nix-secrets` `main`, and that published commit is
> pinned in this flake (`docs/agents/secrets.md`, "Workflow for a change that
> needs new or updated secrets": merge the secrets branch first, then pin it,
> then open/merge the NixOS PR). If the key is absent from the locked sops file,
> sops-nix fails terra's entire secret manifest rather than just the MCP
> connection, and terra's nightly `autoUpgrade` from `main` can pick up the
> declaration before the key exists and leave terra's home-manager secrets and
> activation broken.

Wealthfolio 3.13.1 ships an Agent Access MCP server at `/mcp` with scoped
Personal Access Tokens (PATs). It is off by default (`WF_MCP_ENABLED=false`) and
the server rejects `/mcp` without a valid PAT even behind a proxy.

[`modules/apps/wealthfolio.nix`](../../modules/apps/wealthfolio.nix) enables it:

- `WF_MCP_ENABLED=true` and `WF_MCP_ALLOWED_HOSTS=wealthfolio.<domain>`, so
  `/mcp` is mounted and rejects other Host headers.
- The Caddy forward-auth route adds `bypassAuthPaths = [ "/mcp*" ]` because
  MCP clients authenticate with a PAT, not an Authentik browser session. The
  server still fails closed with 401 without a valid PAT.
- The route sets `flushInterval = "-1"` because `/mcp` streams SSE responses.

The terra entry defaults to the production instance at
`https://wealthfolio.<amos1 domain>/mcp`. For a dev-instance check, point
`myAgentMcp.servers.wealthfolio.url` in `modules/hosts/terra.nix` at the hpp-1
host instead.

### Mint a read-only token

This needs the Wealthfolio server deployed with MCP enabled and a human in a
browser. Deploy the server-side Wealthfolio change first; do not switch terra
to the home-manager declaration until the token is stored, published and pinned
as below.

1. Open Wealthfolio as the operator, go to **Settings → AI Agent Access**, and
   create a personal access token (it is shown once).
2. Grant only the read scopes: `accounts:read`, `holdings:read`,
   `performance:read`, `activities:read`, `financial-planning:read`,
   `health:read`, `classification:read`, `spending:read`. Do not grant
   `activities:draft`, `activities:write`, `classification:suggest`,
   `classification:write`, `market-data:write`, `spending:write`,
   `budget:write`, `accounts:write` or `holdings:write`.

The server enforces the token's scopes per MCP tool, so a read-only token
cannot call write, draft, commit or import tools. Name the token for its use
(for example `agent-vault-readonly`) so it can be revoked independently.

Before this NixOS change merges, store the token on terra in the
`wealthfolio-mcp/api_token` key of terra's nix-secrets file, which decrypts to
`~/.config/sops-nix/secrets/wealthfolio-mcp-api-token`:

```sh
task secrets:edit:terra
```

Add it under a `wealthfolio-mcp:` mapping as `api_token: <token>`. Commit and
publish the `nix-secrets` branch (`task secrets:publish`), merge that secrets
branch into `nix-secrets` `main` first, then pin that published commit in this
flake (`task secrets:pin-main EXPECT=<commit>`) and confirm the pin is in
`flake.lock` before merging this NixOS change. This flake declares the secret
but does not create or publish the key.

A missing key is not merely a failed MCP connection: sops-nix aborts the whole
terra secret manifest on the first absent key, so all terra home-manager
secrets fail and the activation/switch fails (and terra's nightly auto-upgrade
can trigger this from `main`). An invalid or revoked token is different: the
secret manifest succeeds, the clients connect, and Wealthfolio returns 401.

To rotate, mint a new read-only token in Wealthfolio, replace
`wealthfolio-mcp/api_token`, publish the nix-secrets change, rebuild terra, then
remove the old token in Wealthfolio's AI Agent Access settings. To revoke
without a new token, delete the token in Wealthfolio.

## Verifying

Verification sequence:

1. Deploy the `modules/apps/wealthfolio.nix` change to the Wealthfolio server
   so `/mcp` is mounted.
2. Mint the read-only token, add `wealthfolio-mcp/api_token` to terra's
   nix-secrets file, publish and merge it to `nix-secrets` `main`, and pin that
   commit in this flake (the merge precondition above). Confirm the locked
   nix-secrets revision contains the key before touching terra.
3. Only then switch terra (or let its nightly auto-upgrade apply the change) so
   sops-nix stages every secret, including the new token.
4. Run the checks below:

```sh
# Real files, not symlinks, in the vault
ls -l ~/src/second-brain/.pi/mcp.json ~/src/second-brain/.mcp.json ~/src/second-brain/.opencode/opencode.json
jq . ~/src/second-brain/.pi/mcp.json

# Global pi config still has only Exa and Parallel
jq '.mcpServers | keys' ~/.pi/agent/mcp.json

# No token value in the rendered vault files or helper
grep -R -F "$(cat ~/.config/sops-nix/secrets/wealthfolio-mcp-api-token)" \
  ~/src/second-brain/.pi/mcp.json ~/src/second-brain/.mcp.json \
  ~/src/second-brain/.opencode/opencode.json ~/.local/bin/agent-mcp-*-auth && echo LEAK || true

# /mcp without a PAT is 401 from Wealthfolio, not an Authentik redirect
curl -si https://wealthfolio.amos.ipreston.net/mcp | head -n 5
```

Interactive checks:

- From the vault directory, run `pi mcp list` (approve the project trust if pi
  asks), start `claude` and check `/mcp`, and start `opencode` and inspect its
  MCP list. Each should show the `wealthfolio` server and its read tools.
- From a directory outside the vault, the same client should not load it.
- With the read-only PAT, a write tool should be absent or rejected as
  insufficient scope; try a write call only through a disposable test instance
  if needed.

If the client reports an authentication failure, distinguish the two cases
above: a sops/activation failure (or a missing
`~/.config/sops-nix/secrets/wealthfolio-mcp-api-token` before switch) means the
key is absent from the locked sops file/manifest, not a bad PAT; a 401 from
Wealthfolio with the secret file present means the token is invalid, expired,
or revoked.

The load-bearing unknown is a live Omnigent pi session on terra started with
the vault as cwd: verify it actually loads `<vault>/.pi/mcp.json` and exposes
the tools, since Omnigent's pi harness and trust state are external to this
flake (#1420). Also verify pi project trust and Claude Code's one-time
project `.mcp.json` approval are granted for the vault on terra.

## Removing a server

Delete its `myAgentMcp.servers.<name>` entry and rebuild; the next activation
rewrites the three files without it. If the last server is removed, activation
does not delete old vault files, so delete the generated `.pi/mcp.json`,
`.mcp.json` and `.opencode/opencode.json` files by hand (or leave the option
enabled with no servers only after cleanup). Revoke its token at the service
and remove the sops secret once nothing references it.
