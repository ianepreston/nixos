# Coding sandboxes

The `work` Darwin host and the `terra` and `luna` NixOS workstations provide
`sandbox`, a Lima launcher for a disposable Ubuntu VM with an explicit,
project-owned mount and profile specification. It is part of the broader
[coding-sandbox issue](https://github.com/ianepreston/nixos/issues/539).

| Host | VM backend | Guest | Host directory sharing |
| --- | --- | --- | --- |
| Apple Silicon macOS (`work`) | Apple Virtualization.framework (VZ) | `aarch64` Ubuntu, Rosetta for amd64 binaries | virtiofs |
| NixOS workstation (`terra`, `luna`) | QEMU with KVM | Ubuntu on the host's own CPU (`x86_64`) | 9p |

The backend is fixed when the Home Manager configuration is built, so one
`.sandbox.toml` works unchanged on either kind of host. Everything else below
(mounts, network modes, profiles, caches, callbacks, and lifecycle) behaves the
same on both.

## Install and define a project

Apply the host's configuration to put `sandbox` on `PATH`:

```sh
task build_darwin:work   # macOS
task rebuild             # on a NixOS workstation
```

On Linux, `sandbox doctor` also checks that `/dev/kvm` is read-writable by
your user. NixOS's default udev rule makes it world read-writable; without KVM
QEMU would fall back to software emulation, which is too slow to build a guest
profile.

`sandbox` is a normal Home Manager package, rather than a per-repository
install. The visible `.sandbox.toml` at a project's root declares every host
path exposed to the guest. The launcher searches upward from the selected
directory to find it.

```sh
cd /path/to/project
cat >.sandbox.toml <<'EOF'
version = 1

[[mounts]]
# The launcher creates this branch's temporary Git worktree itself.
path = "."
branch = "sandbox/example"
mount_point = "/workspace"

[[mounts]]
# A non-Git directory is mounted directly and defaults to read-only.
path = "../reference-data"
mount_point = "/reference-data"

[network]
mode = "public"
EOF

sandbox doctor
sandbox plan
sandbox validate
sandbox start
# Type: START PUBLIC
```

`doctor`, `plan`, and `validate` are deliberate gates: use them to inspect the
host prerequisites, mount boundary, network policy, and exact rendered
Lima template before creating the VM. `sandbox template` prints that YAML when
more detail is useful.

The guest is an Ubuntu VM on the host's CPU architecture. It has only the declared mounts, a fixed store-built Home Manager base profile,
and a read-only copy of the active specification at
`/sandbox-spec/.sandbox.toml`. The remainder of the host home directory, host
credentials, and SSH agent are absent. The base profile supplies Nix, Bash,
direnv/nix-direnv, curl, gh, git, and jq, and nothing else: no Databricks CLI,
uv, Node, coding agent, local-model configuration, or model credential. Tools
come from three places, each with a different owner:

| Layer | Owner | Selected by | Use for |
| --- | --- | --- | --- |
| Base profile | this flake | always present | the minimal shell above |
| [Platform bundles](#platform-bundles) | this flake | `[profile].bundles` names | reusable clients and tools: Databricks CLI, uv, Node, agents, Unity Gateway |
| [Project profile](#per-worktree-profile-and-startup) | the project | `[profile].modules`, `[[startup]]` paths | a project-specific Home Manager adjustment |

A project's own dependencies still belong in its `nix develop` devShell, which
the guest realizes natively.

The guest flake's `nixpkgs`, `nixpkgs-unstable`, Home Manager, and Omnigent
inputs are this flake's own locked revisions (with their NAR hashes), so a
workstation revision identifies the guest's bytes. `sandbox plan` prints them
as `Guest pins`. Home Manager itself runs from that pinned input; nothing
resolves a moving release branch at first boot.

A project may intentionally expose no host paths at all. Omit `[[mounts]]`
from the visible specification; the agent then starts in its private
`/home/agent` directory, with only the read-only specification mounted:

```toml
version = 1

[network]
mode = "public"
```

This is useful for an agent whose entire working state should remain in the
disposable guest. `sandbox plan` prints `/home/agent` as its working directory.
Projects with no `.sandbox.toml` keep the secondary-Git-worktree `/workspace`
behaviour.

### Guest privilege boundary

The launcher uses Lima's `lima` account only as a privileged transport and
bootstrap account. System provisioning installs the firewall, proxy, Nix, and
the fixed profile before any project command runs. `sandbox shell` and
`sandbox exec` then switch to an `agent` account with no sudo or administrative
group membership. This prevents agent code from replacing the guest firewall,
changing routes, or changing proxy configuration.

The agent can still use `nix develop`, `nix profile`, project-local language
environments, and writable declared mounts. It cannot install system packages
with `apt`; add a trusted bootstrap package or use a user/project-level tool
instead. This is a guest privilege boundary, not a defence against a guest
kernel or Nix-daemon vulnerability.

### Mount declarations

Each `[[mounts]]` entry has a source `path` and an absolute guest
`mount_point`. A source path may be absolute or relative to the directory
containing `.sandbox.toml`; it must name an existing directory. Guest mount
points are normalized absolute paths, cannot be `/`, and cannot overlap.

When `path` names a Git repository root, `branch` is required. The launcher
creates (or reuses) a linked worktree under its own temporary directory and
mounts that worktree — never the configured checkout itself. An existing local
branch is used; a missing branch is created from the configured repository's
current `HEAD`. Git mounts default to `access = "rw"`:

```toml
[[mounts]]
path = "/Users/me/src/api"
branch = "sandbox/api-change"
mount_point = "/workspace"
# access = "rw" # the Git default
```

For a non-Git directory, the configured path itself is mounted and defaults to
`access = "ro"`. Set `access = "rw"` only when the guest must modify it:

```toml
[[mounts]]
path = "../fixtures"
mount_point = "/fixtures"
# access = "ro" # the non-Git default
```

`sandbox plan` prints the source, Git branch (where applicable), actual guest
mount point, and effective access for review. Generated Git worktrees remain
after `sandbox destroy`: this deliberately protects uncommitted guest work.
Once clean or committed, remove one using the path printed by `sandbox plan`:

```sh
git -C /path/to/repository worktree remove /private/tmp/coding-sandbox-worktrees/...
```

On macOS these worktrees live under `$TMPDIR`. On Linux they live under
`${XDG_STATE_HOME:-~/.local/state}/coding-sandbox/` instead, because NixOS ages
out `/tmp` entries untouched for 10 days and other distributions mount it as
tmpfs. Either would silently discard uncommitted guest work.

The configuration is deliberately not hidden. It remains visible in a source
mount when that source contains it, and is always mounted read-only at
`/sandbox-spec/.sandbox.toml`. Treat it as reviewable project policy; changing
it requires destroying and recreating the affected VM.

### Platform bundles

A bundle is a named, store-pinned tool set that this flake owns. A project
selects bundles by exact name; it never names a path, URL, or package
attribute:

```toml
[profile]
bundles = ["databricks-cli", "uv", "agent-pi", "unity-gateway"]
```

| Bundle | Provides | Does not provide |
| --- | --- | --- |
| `databricks-cli` | `databricks` | a profile, workspace, or token |
| `uv` | `uv`, `uvx` | a project environment or dependencies |
| `nodejs` | `node`, `npm`, `npx` | npm-installed global tools |
| `agent-pi` | `pi` | a provider, model, or credential |
| `agent-claude-code` | `claude` | a login, API key, or permission bypass |
| `agent-opencode` | `opencode` | a provider, model, or credential |
| `unity-gateway` | `ug`, `ucode` | a workspace, OAuth state, or token |

Bundles contain executables only. `ug` launches whichever agent bundles are
also selected; it finds them on `PATH`. Databricks U2M login stays a human step
inside the guest: declare the CLI's callback range (see
[Browser OAuth callbacks](#browser-oauth-callbacks)) and choose the workspace
explicitly.

Definitions live in `modules/programs/_coding-sandbox/bundles/<name>.nix`;
each returns a description, its commands, and its packages from the guest's
`pkgs` (stable) or `pkgsUnstable` set (`_coding-sandbox/guest-pkgs.nix`, which
also owns the guest's short unfree allowlist). The fast-moving clients use
unstable, as on the workstations. The exception is OpenCode: Hydra doesn't
cache unstable's build, and building it from source runs out of memory in a
default guest, so `agent-opencode` uses stable until the cache serves it. The
work Mac's guest still builds whatever cache.nixos.org lacks, so the pin stays
even though a NixOS host now seeds its guests (below).
Unfree bundles (`databricks-cli`, `agent-claude-code`) and `unity-gateway` are
never in cache.nixos.org.

**On a NixOS workstation (QEMU), the host seeds the selected bundles.** Before
a new VM's first boot, `sandbox start` builds the guest flake's
`sandboxBundles.<name>` outputs on the host. The host's own substituters serve
them: hpp-1 first (CI builds every bundle there as
`legacyPackages.x86_64-linux.coding-sandbox-guest-packages`), then
cache.nixos.org. The host builds locally whatever neither has. It checks that
the catalog's exact store paths are now valid, then exports their closures with
`nix copy --to file://…` into `${XDG_STATE_HOME:-~/.local/state}/coding-sandbox/<instance>.seed`.
The template mounts that directory read-only at `/mnt/sandbox-seed`. Before
the Home Manager switch, the guest's root copies it to a private local
directory and imports it from there with `nix copy --no-check-sigs --from
file://…`. Nix creates subdirectories in a `file://` cache even to read it, so
it can't read the mount in place. The switch then finds the bundle paths valid. Locally built
paths are unsigned. The host is the guest's trust root anyway, since it
supplies the profile flake. The guest gets no network grant to hpp-1 and no
key for it: the seed is a host directory like the profile mount, not guest
egress. The launcher clears the export once `limactl start` returns. It keeps
the empty directory because Lima mounts it on every boot, and removes it with
the VM. If the host can't build or export a bundle, it says so, and the guest
substitutes or builds it as before. If the guest import fails, it records that
in the guest's `/home/agent/.local/state/coding-sandbox/seed.log` and the switch
builds instead.

On the work Mac (VZ) the host can't build Linux paths, so each new VM builds
the uncached bundles itself. They are small builds. `sandbox plan` shows which
path applies on its `Guest packages:` line.

`databricks-cli` is upstream's statically linked release binary rather than
nixpkgs' source build: as an unfree package that build would run in the guest
and fetch its Go modules from `proxy.golang.org`, which the work Mac's network
policy blocks for its guests too.

A bundle that builds in the guest declares the hosts its build fetches from,
and the plan shows them. They stay declared on a NixOS host too, where the
guest builds only when seeding fails. In `restricted` mode the plan refuses
until the project lists each one in `network.public_domains`:
`release-assets.githubusercontent.com` for `databricks-cli` (its download
starts at `github.com`, already a bootstrap domain, which redirects there), and
`downloads.claude.ai` for `agent-claude-code`. The other bundles need nothing
beyond the fixed bootstrap domains. A tool missing from nixpkgs, or one whose
nixpkgs build can't run in a guest, is packaged in its bundle from a fixed tag
or release and its hash. Unity Gateway and the Databricks CLI are packaged like
this and tracked by Renovate; CI regenerates their hashes (the Databricks
CLI's through `regen-hash:` markers, see
[fetch hashes](runbooks/fetch-hashes.md)). Adding a bundle means adding one
file; the catalog is the directory listing.

`sandbox plan` shows each selected bundle with its source digest, commands,
and exact package versions and store paths. After Home Manager activation the
guest checks that every one of those store paths is in the agent's profile,
and fails provisioning if not. Two kinds of change behave differently:

- **Editing a bundle's definition** changes its source digest, so it is a
  policy change. An existing VM refuses to start or run until it is destroyed
  and recreated.
- **A `flake.lock` bump** changes the pins and store paths but not the policy.
  An existing VM keeps the tools it was built with, and `sandbox plan` for it
  shows what it recorded. Destroy and recreate it to pick up the new pins.
  The launcher roots each VM's guest-profile store path (the
  `<instance>.guest-profile` link beside its recorded policy), so garbage
  collection can't remove a path an existing VM still mounts. `destroy` and
  `delete` remove the root. When `[omnigent]` is declared, the NixOS seed also
  exports the pinned `omnigent-host` package's base closure (the shared output
  built by CI as part of `coding-sandbox-guest-packages`); the guest still
  builds the small PATH wrapper around the selected agent bundles.

`modules/programs/_coding-sandbox/fixtures/bundles/.sandbox.toml` is a
credential-free fixture that selects every bundle and mounts nothing.

### Per-worktree profile and startup

`[profile].modules` accepts ordinary, portable Home Manager module files.
`[[startup]]` entries are ordered Bash scripts, each with a stable name and
optional string arguments. Every selected file must resolve beneath an existing
declared mount; a module that merely registers itself through flake-parts, or
expects the workstation flake's `inputs`, is not a portable module. This keeps
the guest from evaluating the host configuration or gaining its credentials.

```toml
[[mounts]]
path = "."
branch = "sandbox/unity-gateway"
mount_point = "/workspace"

[profile]
modules = ["sandbox/wcb-home.nix"]

[[startup]]
name = "unity-gateway"
path = "sandbox/install-unity-gateway.sh"
args = []
```

The plan prints each guest path, host source, mount access, individual source
digest, and combined profile digest. At first creation, the launcher generates
a private guest flake which combines the fixed base profile with precisely
those module paths, verifies every selected digest, and runs `home-manager
switch` as `agent`. It then verifies and invokes startup scripts in their
declared order as `agent`, using `bash <path> [args...]`. No selected code gets
sudo, the Lima transport identity, forwarded SSH state, or a broader mount.

Home Manager needs impure evaluation solely to import the reviewed absolute
guest mount paths; it never evaluates the workstation flake. A profile module
can add user packages such as `uv`, but its Linux closure is built inside the
guest—there is no Darwin or NixOS rebuild. In `restricted` mode, declare every
additional public hostname required by a module or startup script.

### Guest environment

Projects can declare literal environment variables for the unprivileged guest
account. They appear in `sandbox plan`, become part of the policy digest, and
are available to interactive shells, `sandbox exec`, and startup scripts:

```toml
[environment]
# Use an approved internal package mirror rather than bypassing host DNS policy.
UV_INDEX_URL = "https://pypi-proxy.cloud.databricks.com/simple"
BROWSER = "none"
```

This is not a host-environment bridge: values are literal strings, not
references such as `$HOST_TOKEN`, and must not contain secrets. The launcher
sets them only after it has dropped to the `agent` account; they never affect
Lima or privileged guest provisioning. Changing the table requires destroying
and recreating the VM. In `restricted` mode, separately list an index hostname
in `network.public_domains` (or `network.internal_domains` when it is a
protected endpoint). The launcher also includes `~/.local/bin` in the agent's
PATH, so `uv tool install` entrypoints work immediately without running
`uv tool update-shell`.

`sandbox exec` runs its command with the same environment as `sandbox
shell`'s login shell, even though it isn't one. It sources the guest's
`/etc/profile` first, which puts Nix and the agent profile on PATH: the base
tools and every selected bundle's commands. Then it applies the project
environment above. So `sandbox exec -- pi --version` or `sandbox exec -- nix
develop` works directly, and `git` is the profile's pinned build, not
Ubuntu's. This is launcher-side, so an existing VM picks it up without being
recreated.

Activation output is recorded in
`~/.local/state/coding-sandbox/home-manager.log`; each startup entry gets
`startup-<name>.log` there, and `profile.json` records the sources/digests used
for the VM. If activation or any startup entry fails, `sandbox start` fails
too, and prints the failed entry's log tail (or the end of
`home-manager.log`). Lima alone would still report the VM ready. An unchanged
VM does not rerun setup after stop/start. Any change
to a selected module, startup script, source location, or profile declaration
changes the effective policy: inspect `sandbox plan`, then destroy and recreate
the VM before it can run.

### GitHub session credential

A project may grant each agent session a short-lived GitHub credential for one
repository. The grant is visible, non-secret policy:

```toml
[github]
repository = "ianepreston/nixos"

[github.permissions]
contents = "write"      # clone, fetch, push
pull_requests = "write" # gh pr create / edit
```

Version one accepts only `contents` and `pull_requests`, each `"read"` or
`"write"`. Other permissions (issues, Actions, administration, …) are rejected,
and adding one is separate work.

Immediately before each `sandbox shell` or `sandbox exec`, the host launcher
signs a GitHub App JWT with the App private key, finds the App's installation
for the declared repository, and requests an installation token restricted to
that one repository and the declared permissions. If GitHub returns a token
for anything broader, the launcher refuses to use it. The token is handed only
to the new `agent` process:

- `GH_TOKEN` for `gh` (installed in the base profile).
- An HTTPS Git credential helper for `https://github.com`, supplied through
  `GIT_CONFIG_*` environment variables, so no guest config file names the
  token.

The token crosses into the guest over stdin into a private tmpfs file, which
the session deletes before running anything else. The launcher deletes it
again afterwards in case the session never started. The App key, JWT,
installation ID, and token never appear in `.sandbox.toml`, `plan`,
`validate`, `template`, the recorded policy, guest profile state, a log, or a
process argument on the host or in the guest. While a grant is declared,
`[environment]` may not set `GH_TOKEN`, `GITHUB_TOKEN`, `GH_HOST`, or any
`GIT_CONFIG*` name.

`sandbox start` provisions the normal credential-free VM; nothing during
provisioning or startup scripts has a token. Because a grant can push code,
its start confirmation is distinct: `START PUBLIC WITH GITHUB`,
`START RESTRICTED WITH GITHUB`, or `OPEN NETWORK WITH GITHUB`. Changing the
grant changes the effective policy, so destroy and recreate the VM.

GitHub expires every installation token after one hour, and the guest cannot
mint or renew one. When GitHub calls start failing, leave and re-enter through
`sandbox shell` or `sandbox exec`; worktree changes survive. `stop` and
`destroy` prevent further tokens. A token that guest code has already copied
elsewhere stays usable until its hour runs out, so treat a grant as giving the
guest that much reach.

Restricted mode allows `github.com`, `api.github.com`, and `codeload.github.com`
after provisioning unless `network.drop_github_after_provision = true` is set.
The policy rejects combining that setting with a `[github]` grant. A grant adds
no network exception.

#### Host credentials and revocation

The GitHub App's ID and private key come from the private `nix-secrets` input
(`sops/coding-sandbox.yaml`, keys `github_app.app_id` and
`github_app.private_key`). Home Manager sops-nix decrypts them on hosts that
have a sops age identity, currently `terra` and `luna`. The `work` Mac has
none yet, so its launcher reports `[github]` as unavailable and `sandbox
shell`/`exec` refuse a policy that declares one. `sandbox doctor` and
`sandbox plan` show whether this host can mint tokens.

Register the App with only the Contents and Pull requests repository
permissions, no webhook, installable only on the owner's account. Install it
only on the repositories sandboxes should be able to request. The App's own
permissions and installation scope cap any grant, whatever `.sandbox.toml`
says.

To revoke access:

1. Remove the `[github]` table (or the repository from the App installation).
   No further tokens can be minted for it.
2. For immediate containment, suspend or uninstall the App installation in
   GitHub's settings. That invalidates every outstanding token.
3. Otherwise, any already-issued token expires within one hour.

Rotating the private key means generating a new key on the App's settings
page, replacing `github_app.private_key` in `nix-secrets`, and deleting the
old key in GitHub.

### Session secrets

A project may grant named secrets that this workstation holds, such as an
API key for an internal service. The grant is visible, non-secret policy:

```toml
[secrets]
grants = ["llm"]

[network]
# Example: amos1's own route, while amos1 is the workstation gateway.
internal_domains = ["llm.amos.ipreston.net"]
```

The names come from a catalog in `modules/programs/coding-sandbox.nix`
(`sessionSecrets`), which is the only place a secret's source is declared.
A worktree selects names; it can never name a sops key, path, or host
variable. Each catalog entry sets one environment variable:

| Name | Variable | For |
| --- | --- | --- |
| `llm` | `LLAMA_API_KEY` | every route of the [workstation LLM gateway](../modules/system/_inference/README.md#the-workstation-gateway), one per inference backend |
| `opencode` | `OPENCODE_API_KEY` | `opencode.ai`: the OpenCode Go subscription, through pi's and OpenCode's built-in `opencode-go` provider |

`sandbox plan` lists each grant with its variable and its domains, and
reports whether the project's network policy reaches each domain (`granted`,
`granted by internal_cidrs`, `granted by public_domains`, `public internet`,
`open network`, or `NOT GRANTED`). A secret grants no network reach of its
own: without a network policy that reaches its domains, the guest holds a key
for a service it cannot contact. Values never appear in `plan`, the recorded
policy, a log, or a process argument.

Delivery follows the [GitHub session credential](#github-session-credential):
immediately before each `sandbox shell` or `sandbox exec`, the launcher reads
each value from its sops-nix path and passes it over stdin into a private
tmpfs file, which the session reads into its environment and deletes before
running anything else. Nothing during `sandbox start`, provisioning, or
`[[startup]]` has a secret. `[environment]` may not set a granted variable,
and no catalog entry may set the GitHub credential's names. The start
confirmation gains `WITH SECRETS` (or `AND SECRETS` after `WITH GITHUB`), and
changing the grants means destroying and recreating the VM.

The threat model differs from GitHub's. These secrets are long-lived keys,
and guest code can read and copy them. The boundary is what the agent can
reach and what the key itself permits, so give sandboxes their own key
wherever the service supports one. To revoke a secret, rotate the value its catalog entry names in
`nix-secrets` and redeploy the hosts that read it. Each new session reads the
new value; no VM needs recreating.

`llm` is such a key: `llm/sandbox_api_key` in `sops/llm.yaml`. amos1's
llama-server accepts it beside the fleet's primary key
(`modules/system/_llama-cpp/nixos.nix`). terra's Basalt takes one key, so the
servers' `llm-terra` Caddy route checks this one and forwards the primary key
(`modules/apps/llm-gateway.nix`). It lives in `llm.yaml` because the serving
hosts must read it, and `coding-sandbox.yaml` deliberately excludes servers.
Rotating it touches only amos1's llama-server and the servers' Caddy; the
fleet's own clients keep the primary key.

`opencode` is `opencode-go/api_key` in `sops/coding-sandbox.yaml`, the
sandboxes' own OpenCode console key beside the workstations' one in
`sops/llm.yaml`, so revoking it in the console cuts off only sandboxes. Both
guest agents read `OPENCODE_API_KEY` natively, so the agent bundles stay free
of provider config. `opencode.ai` is a public domain: `public` and `open` modes reach it,
and a `restricted` project needs it in `public_domains`. The same variable
also authenticates OpenCode Zen (pay-per-use, provider `opencode`), so the
guest agents may list Zen models too.

Secrets come from sops-nix, so the same hosts that can mint GitHub tokens
provision them (`terra` and `luna`). On the `work` Mac every entry reports
`NOT READY`, and `sandbox shell`/`exec` refuse a policy that grants one.
Adding an entry means a new `sessionSecrets` attribute (with its `sopsFile`
and `key`) plus that value in `nix-secrets` **before** the change reaches a
host. Use `sops/coding-sandbox.yaml` unless a server must read the value too,
and then the narrowest file the servers can read: sops-nix
installs a user's secrets all or nothing, so a missing key would also break
that host's other user secrets.

### Omnigent host

A project may run an [Omnigent](https://github.com/omnigent-ai/omnigent) host
inside the guest so the server's web or desktop UI drives agents under the
VM's mount, network, and unprivileged-account boundary. Declare the server and
the sandbox-only account the guest must log in as:

```toml
[profile]
bundles = ["agent-claude-code", "agent-pi"] # these become the host's harnesses

[omnigent]
server_url = "https://omnigent.example.com"
account = "sandbox@example.com"   # compare with GET /v1/me user_id
```

The schema is deliberately small:

- `server_url` must be `https` with no userinfo, query, or fragment; a path is
  allowed for servers mounted under a prefix. The hostname is normalized like
  a network grant.
- `account` is required and compared exactly with the server's
  `/v1/me` `user_id`. In OIDC mode that is normally the account's email
  address; the docs use an `example.com` address as an example.
- No `harnesses` key: every selected `agent-*` bundle becomes a harness on the
  host, and `[omnigent]` without an `agent-*` bundle is a validation error.
- Unknown keys are rejected. The table is part of the recorded policy and of
  the selected-profile digest, so changing it requires destroying and
  recreating the VM.
- `[environment]` may not set any `OMNIGENT_*` name while `[omnigent]` is
  declared, so a project cannot redirect the host to another server or token
  store behind the plan's back.
- Databricks-fronted servers are not supported: `omnigent login` detects one
  and fails because the packaged host has no `databricks` extra, and a stored
  Databricks pointer is rejected rather than treated as an Omnigent login.
  Self-hosted servers only.

The network policy is never widened by `[omnigent]`. In `public` mode a
public server needs nothing; an internal server needs an `internal_domains` or
`internal_cidrs` grant, and an unreachable server shows `NOT GRANTED` in the
plan and makes `sandbox start` refuse. In `restricted` mode the server's
hostname must be listed in `public_domains` or `internal_domains`, and the
pinned `omnigent-host` package's build fetch hosts (currently
`registry.npmjs.org` and `files.pythonhosted.org`) must be in `public_domains`
when the guest may build it.
`open` mode is the explicit wide-open escape hatch. `omnigent-host` is in the
guest flake from the same pinned input as `nixpkgs` and Home Manager; its base
output is seeded on NixOS like the bundles, and on macOS the guest builds it.

`sandbox plan` reports the server and its reach state, the account, the
harnesses derived from the bundles, the package and its fetch hosts, the login
command, and the fact that the login grant is revoked on destroy. Provisioning
imports Omnigent's Home Manager module only when `[omnigent]` is declared, with
all of Omnigent's own `harnesses.*` toggles off and the selected `agent-*`
bundle packages in `extraPackages`. The host is a `systemd --user` service of
`agent`. The unit is deliberately not enabled in `default.target`: linger is
enabled on first boot only after the Home Manager switch and all startup
scripts succeed, and on every boot a final provisioning step starts the unit
only after persistent `/nix` mounts are in place, the firewall/proxy is loaded
and, in restricted mode with `drop_github_after_provision = true`, the
post-provision GitHub drop has completed. The unit loads the project's literal
`[environment]` (and the guest-local proxy in restricted mode) with systemd
unit quoting/escaping, and lists those names plus the proxy names in
`OMNIGENT_RUNNER_ENV_PASSTHROUGH`, so Omnigent-launched sessions see the same
environment as `sandbox shell`/`exec`.

Log in interactively inside the guest after it starts:

```sh
sandbox start
# Approve the browser login in a private window signed in as the sandbox
# account, then:
sandbox exec -- omnigent login --server https://omnigent.example.com
```

The login token lives only in the disposable guest home. Omnigent's host unit
checks it in `ExecStartPre` before every start: it uses Omnigent's own
`refresh_stored_token` so the token-file lock is respected, calls `GET /v1/me`
with the stored token, and compares `user_id` with `[omnigent].account`. With
no stored token, or an expired token that cannot be refreshed, it fails closed
so the host process never starts unverified; the unit retries every 10s and
starts after a successful login. On an account mismatch it refuses to connect,
requests revocation of that login grant from the recorded server, clears the
stored login (so guest code cannot keep a main-account token), and exits
non-zero. The start confirmation says this explicitly. The reason is that the
browser is already signed in to the operator's main account: approve the login
from a private window signed in as the sandbox account.

The unit needs `OMNIGENT_HOST_ID` and `OMNIGENT_HOST_NAME`. The launcher keeps
a stable `{host_id, server_url, account}` record per instance under
`${XDG_STATE_HOME:-~/.local/state}/coding-sandbox/<instance>.omnigent.json`,
keeps it through `destroy`, and passes the host ID and instance name to the
guest. Recreating the VM with the same server and account reuses its host
entry; changing the server or account mints a new UUID, because the server
refuses a host ID claimed by another account (HTTP 409). Upstream has no way
to deregister an external host, so a host ID that changes leaves an old entry
in the server's host picker.

**Credentials in Omnigent sessions.** Omnigent-launched sessions do **not**
receive `[github]`, `[secrets]`, or `[ssh]` grants: those are staged only for
`sandbox shell` and `sandbox exec` (`session_prelude`). Agents started from
Omnigent rely on each harness's own login inside the VM; there are no host
credentials or model API keys passed to them.

**Revocation and limits.** `sandbox destroy` (and `delete` when it has a
readable policy record) stops the guest host, reads the guest's stored login
over Lima's privileged transport, treats it as untrusted data, and sends only
its refresh token (or access token) to the recorded policy's `server_url`
`/oauth/revoke` over curl's stdin config, never as an argument or log. It then
deletes the VM. A stopped VM is not booted: `destroy`/`delete` delete it and
warn that the login was not revoked. On success the launcher prints
`requested revocation of the Omnigent login for <account> at <server>` and
notes that already-issued access tokens can last until they expire; it does
not claim the response proves a grant existed, because the guest can write
the token file and `/oauth/revoke` is idempotent. On failure it names the
host for manual revocation in the server's settings and ends with `deleted,
but the Omnigent login was NOT revoked`. A VM that was never logged in is a
no-op. Upstream keeps a login grant for up to 30 days; revocation only checks
tokens carrying `grant_id`, so the first login JWT and already-minted runner
JWTs can remain valid until they expire.

**Identity and sharing.** A host holds its owner's full authority and every
runner receives an owner-wide token; upstream has no host-scoped token for an
external machine. Keep the dedicated sandbox account and never log in with the
operator's main account. To review work, sign in to the server as the sandbox
account (a private browser window) and share each session with the main
account at edit level; shared sessions appear in the main account's session
list and can be driven from there. Automatic sharing, a second server
hostname, and a sandbox-only server are out of scope.

### SSH observation grants

A project may let its agent sessions inspect a server read-only: the status
and a bounded slice of the journal for the units that server publishes, and
nothing else. The grant is visible, non-secret policy that names a target:

```toml
[ssh]
grants = ["amos1-observe"]
```

A target is a host's own published declaration, never something the worktree
supplies. A host publishes `<host>-observe` by setting `sandboxObserveHostKey`
in its `hostSpecs/<host>.nix`, which imports nothing new: the `server` profile
already includes `modules/system/sandbox-observe.nix`. Only `amos1-observe`
exists today. The NixOS workstation launcher reads each target's manifest
(`mySandboxObserve.manifest`) from that host's configuration, so a worktree
can choose among targets but can never replace a target's address, port,
account, principal, host key or command set. `sandbox plan` shows every one
of those facts:

```text
  SSH observation (read-only; a fresh certificate for each shell/exec session):
    amos1-observe:
      endpoint: 192.168.10.11 port 22 (host amos1)
      host key: SHA256:yAzC2hXR8/8R372cf4ikGnhLvdGBuaUVRD/GafLHYT0 (pinned; strict checking)
      account: sandbox-observe, certificate principal: amos1-observe
      commands: observe units | status <unit> | logs <unit> [--since <N>s|m|h] [--lines <N>]
      published units: nixos-upgrade.service, llama-cpp.service
      network: exactly 192.168.10.11 TCP port 22
    certificate: one hour (5 minutes back for clock skew), random serial, no pty or forwarding
```

Selecting a target adds exactly one network exception: that address on that
TCP port (an nftables `address . port` set ahead of the protected-range
drop). It is not an `internal_cidrs` grant, so nothing else on the host or
its network becomes reachable. The address is a literal from the host's
`serverLanIp`, so there is no DNS answer to drift. Provisioning writes a
root-owned `/etc/ssh/ssh_config.d/50-coding-sandbox.conf` with a `Host
<target>` block, and pins the target's host key in
`/etc/ssh/coding-sandbox-known-hosts` with strict checking. Nothing is
learned on first use, and nothing comes from a scan. Neither file is secret.

#### Session certificates

Immediately before each `sandbox shell` or `sandbox exec`, the launcher
generates a fresh Ed25519 key for each granted target. It signs the key with
the sandbox SSH user CA:

- principal: that target's name only (one certificate per target, so an
  `amos1-observe` certificate is never valid on another host);
- validity: one hour in total, starting five minutes back for clock skew;
- serial: random, recorded by the target with every request;
- permissions: none (`-O clear`), so no pty, forwarding or user rc.

The key and certificate cross into the guest over stdin, like the
[GitHub token](#github-session-credential). They land in a session-private
tmpfs directory, which the session exports as `SANDBOX_SSH_DIR`. They live
there rather than in the environment because `ssh` reads them for the whole
session. The launcher deletes the directory, and its own copy, when the
session ends. Nothing during `sandbox start`, provisioning or `[[startup]]`
has a certificate. `[environment]` and session secrets may not set
`SANDBOX_SSH_DIR`. The start confirmation gains `WITH SSH` (or `AND SSH` after
another credential). Changing a grant, or a target's address, port, host key,
account or principal, changes the effective policy, so the VM must be
destroyed and recreated. A target publishing or withholding a unit is
enforced on the target and needs no recreation.

Inside the session:

```sh
ssh amos1-observe units
ssh amos1-observe status llama-cpp.service
ssh amos1-observe logs llama-cpp.service --since 2h --lines 300
```

The guest cannot mint or renew a certificate. When it expires, leave and
re-enter through `sandbox shell` or `sandbox exec`. A copied key is useless on
any other host, for any other account, and after its hour runs out.

The CA's private half is `ssh_user_ca.private_key` in `nix-secrets`
`sops/coding-sandbox.yaml`, so like the GitHub App only `terra` and `luna`
can issue certificates. The work Mac's launcher has no targets at all
(`[ssh]` names nothing there). Its public half,
`modules/system/_sandbox-observe/user-ca.pub`, is trusted only on hosts that
publish a target.

#### On the target

`modules/system/sandbox-observe.nix` adds, only on a host that publishes a
target:

- a locked, non-wheel `sandbox-observe` system account, with no home and no
  journal, container or Nix access;
- an sshd `Match User sandbox-observe` block. It is the only place the CA is
  trusted (`TrustedUserCAKeys`), it accepts only the target's principal
  (`AuthorizedPrincipalsFile`) and no authorized keys, and it forces the
  broker client as both `ForceCommand` and login shell. `DisableForwarding`,
  `PermitTTY no`, `PermitTunnel no` and `PermitUserRC no` close every other
  channel, so shells, `scp`/`sftp`, and `-L`/`-R`/`-D`/`-W` forwards are
  refused. The administrator account and its keys are untouched;
- the broker (`_sandbox-observe/broker.py`). The client relays the requested
  command line to a socket-activated `sandbox-observe@` instance. That
  instance is a hardened `DynamicUser` service, and the only place with
  journal read access. It parses a fixed grammar (`units`, `status <unit>`,
  `logs <unit> [--since <N>s|m|h] [--lines <N>]`, with an optional leading
  `observe`). It refuses any other verb, any character outside
  `[A-Za-z0-9@:._-]`, `--follow`, more than 24 hours or more than 1000 lines,
  and any unit not on the allowlist. `status` is a fixed `systemctl show`
  property list with no command lines or environment, and `logs` is
  `journalctl --unit=<exact unit>`.

Every request, allowed or denied, writes one audit record with the target,
certificate serial and key ID, verb, unit and result, never the output:

```sh
journalctl -t sandbox-observe --since today
```

sshd's own journal also logs each accepted or refused certificate with its
serial.

#### Publishing a unit's logs

The broker's allowlist is `myObservability.sandboxInspectableUnits`: exact
unit names, each contributed by the module that owns the unit. Adding one is
that owner's decision that the unit's journal is fit for an untrusted sandbox
to read. Don't add a unit whose log carries credentials, client IP addresses,
request URLs or user content: Caddy's access log, for example, stays withheld.
It is deliberately not `monitoredSystemdUnits` (collector regular
expressions), so a new service is never exposed by default. Today
`auto-rebuild.nix` publishes `nixos-upgrade.service`, and llama-cpp publishes
`llama-cpp.service`.

#### Rotation and revocation

- **Contain one target now:** remove its `sandboxObserveHostKey` (or lock the
  account) and deploy that host. Every issued certificate also expires
  within an hour.
- **Stop one project:** remove its `[ssh]` table and destroy the VM, which
  removes its route and staged identity.
- **Host key rotated:** update `sandboxObserveHostKey` from the host's
  `/etc/ssh/ssh_host_ed25519_key.pub` and rebuild the workstations. Existing
  VMs then refuse to run until they are recreated with the new pin.
- **CA suspected compromised:** generate a new CA keypair, replace
  `ssh_user_ca.private_key` in `nix-secrets` and `user-ca.pub` here, and
  deploy the target hosts and the workstations. Deleting one session key is
  not enough.

Failed authentication from a sandbox counts against its workstation's
address in OpenSSH's per-source penalties (`PerSourcePenalties`), since the
VM's traffic leaves through the workstation. A guest that repeatedly fails
can therefore delay the operator's own new SSH connections to that target
for a short while; open multiplexed masters are unaffected.

### Seeing what changed

The guest can write to its worktree, so it can edit `.sandbox.toml` to ask
for more: a secret, a network grant, a mount. It cannot get any of it that
way. A VM keeps the policy recorded on the host when it was created
(`~/.local/state/coding-sandbox/<instance>.policy.json`, never mounted in the
guest), and every `shell`/`exec` refuses when the current specification
differs, listing each change:

```text
sandbox: effective policy changed for coding-sandbox-project-0123456789ab:
  + secrets[llm].name: llm
  + secrets[llm].env: LLAMA_API_KEY
  + internal_cidrs: 10.1.2.3/32
  ~ environment.BROWSER: none -> w3m
sandbox: inspect sandbox plan, then destroy and recreate the VM
```

Only a host-side `sandbox destroy` and `sandbox start`, with its typed
confirmation, adopts the change. `destroy` keeps the destroyed VM's policy
beside it, and the next `start` prints the same list above its confirmation,
so an edit nobody remembers making is visible at the moment it would take
effect.

### Nix cache lifecycle

The default keeps `/nix` on the VM's primary disk. It is warm across
`sandbox stop` / `sandbox start`, but `sandbox destroy` removes it along with
all other guest state. This is the ordinary disposable-sandbox path.

For a worktree whose profile takes substantial time to realize, opt in to a
dedicated persistent cache disk:

```toml
[storage]
# Default is "instance". "persistent" keeps Nix's store and database after
# sandbox destroy; the agent home, guest OS, and project state remain volatile.
nix_store = "persistent"
```

The launcher creates one sparse 50 GiB Lima disk for the project and network
mode. It is never shared with another sandbox, so public and restricted
instances can run at the same time and untrusted worktrees cannot share a
writable Nix store. The plan names the disk before creation.

The first VM initializes the disk from its newly installed Nix store. Later
VMs still install their own daemon and build users on the disposable OS disk,
then bind the persistent store, database, profile roots, and GC roots into
place. Consequently no guest configuration, credentials, or agent state is
carried across recreation—only Nix cache data and profile references.

Inspect or deliberately remove the disk with:

```sh
sandbox cache status
sandbox destroy
sandbox cache purge
# Type: purge cache s<instance-id-prefix>
```

`cache purge` refuses while the instance exists, even when stopped. It is the
only command that deletes a persistent cache disk; `destroy` deliberately
leaves it intact for the next VM. When that VM is running, `destroy` first
flushes and shuts it down normally before deleting it, so an ext4 cache disk
does not survive a forced VM termination with an incomplete Nix-store write.

## Network modes

The default `public` mode is the normal safe path:

```sh
sandbox start
sandbox shell
```

Public internet is available without maintaining a registry-by-registry
allowlist. Its security boundary is lateral movement: nftables denies RFC1918
IPv4, CGNAT/Tailscale, IPv4 link-local, IPv6 unique-local, IPv6 site-local, and
IPv6 link-local destinations unless the selected project explicitly grants
them. The policy is IP based, so DNS rebinding or a client connecting directly
by IP cannot bypass it. Site-local `fec0::/10` is listed because QEMU's
user-mode network uses `fec0::/64`, and its `fec0::2` gateway reaches the host
machine's own loopback, exactly as `192.168.5.2` does over IPv4.

The only automatic private-network exception is narrowly infrastructure-only:
DHCP plus DNS on TCP/UDP port 53 to Lima's NAT resolver(s). The guest permits
exactly the IPv4 resolvers DHCP gave its default-route link, and refuses to
provision if one is reached through a router. Under VZ the resolver is the
gateway itself; QEMU's user-mode network answers DNS on a separate address
beside the gateway (192.168.5.3 next to 192.168.5.2). It is not a general
permit for the gateway or its subnet. `sandbox plan` prints this
boundary and every resolved grant before a VM is created.

### Per-project network grants

Put network policy in the same visible `.sandbox.toml` as the mount declarations:

```toml
version = 1

[network]
# public is the default; restricted and open are described below.
mode = "public"

# Exact FQDNs only: no wildcards and no suffix matching.
internal_domains = ["dev.example.internal"]

# Each CIDR must be wholly inside a protected range.
internal_cidrs = ["100.64.12.34/32", "fd00:1234::42/128"]
```

An internal domain must resolve to protected addresses at launch. The launcher
prints the resulting literal addresses and renders them into nftables; changed
DNS or changed policy requires destroying and recreating the VM. This makes the
grant inspectable and fail-closed. A public application's name merely sharing a
suffix with an internal domain is not blocked or granted by that suffix: only
the exact names above matter.

No grants means no internal reachability. The file is project-controlled data,
so inspect the effective plan and start warning before confirming a VM:

```sh
sandbox plan
sandbox validate
sandbox start
# Type: START PUBLIC
```

### Hardened public allowlisting

`restricted` is an optional stricter mode for work that can operate through a
small public-domain allowlist. It keeps the lateral IP boundary and adds a
guest-local Squid proxy; direct public egress stays denied.

```toml
[network]
mode = "restricted"
public_domains = ["registry.npmjs.org"]
internal_domains = ["dev.example.internal"]
```

The fixed bootstrap domains for Nix, Determinate Nix, and GitHub are available
during provisioning. `public_domains` contains exact public FQDNs and is valid
only in this mode. Internal endpoints are never implicit baseline grants.

Set `drop_github_after_provision = true` in `[network]` to deny `github.com`,
`api.github.com`, and `codeload.github.com` after the first Home Manager switch
and startup scripts complete, before any `sandbox shell` or `sandbox exec`.
The launcher removes these names from Squid's allowlist and pinned hosts,
narrows the nftables IPv4 and IPv6 address sets, and reloads both configurations.
It closes existing proxy connections, and refuses shell/exec until narrowing
succeeds. This applies even if `public_domains` includes a GitHub bootstrap
name. `cache.nixos.org` and the other non-GitHub baseline domains stay allowed.
Only those three bootstrap names are dropped; explicitly listed
`githubusercontent.com` hosts such as `raw.githubusercontent.com` in
`public_domains` stay allowed. The policy rejects combining this key set to
`true` with a `[github]` grant.
The key accepts only a boolean and is valid only in effective `restricted`
mode, including when set to `false`. Its default is `false`.
`sandbox plan` shows the setting and both phases' domains; changing the key
changes the recorded policy and requires destroying and recreating the VM.

At VM creation, the launcher resolves each allowed name, prints the literal
addresses in the plan, and pins Squid to those exact answers. nftables permits
the proxy to connect only to that same finite set. This prevents a separate
CDN/DNS answer from silently widening the allowlist; destroy and recreate the
VM when an allowed service changes addresses.

```sh
sandbox start --network restricted
# Type: START RESTRICTED
sandbox exec --network restricted -- curl -I https://cache.nixos.org/
sandbox exec --network restricted -- bash -lc \
  'if curl --noproxy "*" --connect-timeout 5 -I https://example.com; then exit 1; else echo blocked; fi'
```

`open` is separate and deliberately not a convenience escape hatch. It removes
both the public allowlist and the lateral boundary, so it can reach LAN,
tailnet, host-side, and other internal targets reachable from the host. Use it
only for explicit troubleshooting:

```sh
sandbox plan --network open
sandbox validate --network open
sandbox start --network open
# Type: OPEN NETWORK

sandbox exec --network open -- curl --noproxy '*' -I https://example.com
```

Open mode installs neither Squid nor nftables. It is a separate VM instance,
not a policy change to a public or restricted VM, and its confirmation
deliberately spells out the wider exposure.

### Network acceptance checks

After starting a sandbox, prove the policy rather than trusting the template:

```sh
# Public egress works in the default mode.
sandbox exec -- curl --connect-timeout 10 -I https://example.com/

# An ungranted protected address is blocked, even without DNS.
sandbox exec -- bash -lc \
  'if curl --noproxy "*" --connect-timeout 5 -I http://100.64.0.1; then exit 1; else echo blocked; fi'

# For a project with an explicit grant, substitute the granted hostname.
sandbox exec -- curl --connect-timeout 10 -I http://dev.example.internal/
```

The agent account cannot inspect or replace firewall rules with `sudo`; prove
that with `sandbox exec -- sudo -n nft list ruleset` (it must fail). The host
operator may inspect the VM's rendered rules through Lima's privileged
transport account when diagnosing a policy: `limactl shell INSTANCE sudo nft
list ruleset`, where `INSTANCE` comes from `sandbox plan`. The sandbox has no
host credentials or forwarded SSH agent. The only credentials it can hold are
a declared [GitHub session token](#github-session-credential), declared
[session secrets](#session-secrets), declared
[SSH observation certificates](#ssh-observation-grants), and an
[Omnigent host login](#omnigent-host) in the guest home when `[omnigent]` is
declared; there is no SSH forwarding or guest web UI (the Omnigent UI is the
remote server, not a published guest port).

### Browser OAuth callbacks

An OAuth CLI running in the guest can receive a browser callback through a
small, project-declared TCP allowlist. This is host-loopback ingress, separate
from the guest's `[network]` egress policy. For example, the Databricks CLI
starts at port 8020 and can fall back through 8040:

```toml
[callbacks]
port_ranges = [[8020, 8040]]
```

After adding, removing, or changing callback ranges, inspect the changed
policy and destroy/recreate the sandbox; an existing VM keeps the policy it was
created with:

```sh
sandbox plan
sandbox destroy
sandbox start
```

For each declared range, Lima dynamically forwards guest TCP listeners to the
same port range on `127.0.0.1` only. A redirect to
`http://localhost:8020/...` in the host browser therefore reaches the guest's
`localhost:8020` listener. No listener or host-port reservation exists merely
because the range is declared: Lima creates the host listener when a guest
program starts listening, and removes it when that guest listener closes.

If another host process already owns a declared port when the guest CLI opens
its listener, Lima cannot forward that callback. Stop the conflicting process
or use another port already declared by the CLI's callback range; the launcher
does not silently remap a redirect port. `sandbox plan` and `sandbox validate`
show the effective ranges and this dynamic conflict model before a VM is
created.

This is intentionally not general service publishing: only declared TCP
ranges map 1:1, UDP is unavailable, and undeclared guest listeners remain
denied by the all-port Lima rule. The host binding is never `0.0.0.0`, so the
callback is not reachable from the LAN, tailnet, or another host.

## Multiple VMs and cleanup

An instance is keyed by the project specification path and its network mode.
You can run many sandboxes at once: the same project has separate restricted
and open instances, and every other project has its own VM. Instance names
include a readable project label plus a short collision-resistant suffix.

```sh
sandbox list
sandbox status                         # current project, public mode
sandbox status --network open          # current project, open mode
sandbox stop                           # retain this VM and its guest Nix cache
sandbox destroy                        # remove this project's public VM
sandbox destroy --network open         # remove this project's open VM
sandbox cache status                    # inspect an opted-in persistent cache disk
```

If the original worktree is gone, list the VMs and explicitly delete the
orphan by its printed instance name:

```sh
sandbox list
sandbox delete coding-sandbox-project-example-0123456789ab
# Type: delete coding-sandbox-project-example-0123456789ab
```

`destroy` and `delete` delete only the VM disk/state after confirmation; they
never delete or alter a declared host path or generated Git worktree. `--yes`
is available for scripted, deliberate cleanup.

Stopping a VM preserves its complete guest disk, including `/nix`, by default.
That gives each work item a warm, isolated Nix cache on the next start.
Destroying an `instance` cache removes it; destroying a `persistent` cache
leaves its dedicated Lima disk for the next VM. Do not mount a shared writable
`/nix` store from the host or another sandbox: Nix's store database and locks are
not a safe multi-guest cache, exposing it would give untrusted guest code a
host filesystem boundary to attack, and a Darwin host store is not a substitute
for Linux guest outputs. A future shared-cache design should instead use a
dedicated, content-addressed binary-cache service with a narrow interface. The
NixOS bundle seed ([Platform bundles](#platform-bundles)) is a narrow case of
that: a one-shot, read-only binary-cache export of the selected bundles'
closures, imported once by the guest's root.

## Scripted use

`start`, `destroy` and `delete` take `--yes`, and `exec` is
non-interactive, so a program can own a VM's whole lifecycle. The
confirmation `--yes` skips is still printed, along with the plan, so log
the output.

The tier-2 agentic coding eval (`task llm:agent-eval`, #1190) is the
in-repo consumer. `scripts/llm-agent-eval.py` writes a `.sandbox.toml`
into each run's cache directory, with one read-write non-Git mount, the
run's agent bundle (`agent-pi`, or `agent-opencode` for `AGENT=opencode`), the
`llm` session secret, and a `restricted` network with
`drop_github_after_provision = true` whose only internal domain is the router's
caddy route. It starts the VM
with `--yes`, runs every cell through `sandbox exec`, and destroys the VM
when the run ends, on error or interrupt included. Two things it relies
on hold for any scripted caller:

- Killing a `sandbox exec` process on the host ends only the local
  `limactl`/ssh client. The guest command keeps running, so a deadline
  has to be applied inside the guest, and a host-side give-up needs a
  separate `exec` to clean up.
- `exec` returns the guest command's exit status and passes stdin and
  stdout through, so a caller can feed a script to `bash -s` rather than
  leave it in a mount the guest can write.

## Current limits

- Hosts are Apple Silicon macOS (VZ) and Linux with KVM (QEMU). The guest is
  always the host's CPU architecture; there is no cross-architecture guest.
- `.sandbox.toml` covers mount/network policy plus platform bundles, portable
  Home Manager modules, agent-only startup scripts, one-repository GitHub
  session grants, named session secrets, read-only SSH observation grants, and
  an Omnigent host for a self-hosted server. Other SSH access (shells,
  deploys, restarts, file transfer), a `sandbox agent` launcher, Databricks
  fronted servers, and UI settings remain out of scope.
- GitHub grants support only `contents` and `pull_requests`, and only on hosts
  that provision the App credentials (`terra` and `luna`, not yet `work`).
  Session secrets and SSH observation grants have the same host limit.
  Omnigent sessions receive none of those grants.
- No deploy key, long-lived token, host SSH forwarding, guest web UI, or
  general service publishing is available. Lima guest port forwarding is
  denied by default except for explicitly declared loopback-only TCP browser
  callbacks.
- Public mode is the default for ordinary registries and external gateways;
  `restricted` mode requires declaring each additional public hostname.
