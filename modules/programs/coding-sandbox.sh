# shellcheck shell=bash
# This file is embedded in the store-managed `sandbox` wrapper by
# coding-sandbox.nix. Keep it POSIX-ish Bash: it runs on the macOS or NixOS
# host before the VM exists, not in the Linux guest.
set -euo pipefail
# Command substitutions must inherit errexit: launcher helpers such as
# prepare_git_worktree run inside $(...). A failed git worktree add must
# stop the launcher before it can mount an empty directory at /workspace.
shopt -s inherit_errexit

# coding-sandbox.nix fixes the VM backend for the host platform at build time:
# vz/aarch64/virtiofs on Apple Silicon, qemu/<host cpu>/9p on Linux.
: "${SANDBOX_VM_TYPE:?set by the coding-sandbox wrapper}"
: "${SANDBOX_VM_ARCH:?set by the coding-sandbox wrapper}"
: "${SANDBOX_VM_MOUNT_TYPE:?set by the coding-sandbox wrapper}"
: "${SANDBOX_VM_DESCRIPTION:?set by the coding-sandbox wrapper}"

die() {
  printf 'sandbox: %s\n' "$*" >&2
  exit 1
}

note() {
  printf 'sandbox: %s\n' "$*"
}

usage() {
  cat <<'EOF'
Usage:
  sandbox doctor
  sandbox list
  sandbox cache status [--network public|restricted|open] [PROJECT]
  sandbox cache purge [--network public|restricted|open] [--yes] [PROJECT]
  sandbox plan [--network public|restricted|open] [PROJECT]
  sandbox template [--network public|restricted|open] [PROJECT]
  sandbox validate [--network public|restricted|open] [PROJECT]
  sandbox start [--network public|restricted|open] [--yes] [PROJECT]
  sandbox shell [--network public|restricted|open] [PROJECT]
  sandbox exec [--network public|restricted|open] [PROJECT] -- COMMAND [ARG...]
  sandbox status [--network public|restricted|open] [PROJECT]
  sandbox stop [--network public|restricted|open] [PROJECT]
  sandbox destroy [--network public|restricted|open] [--yes] [PROJECT]
  sandbox delete [--yes] INSTANCE

The default project is the current directory. The launcher searches upward for
its visible .sandbox.toml project specification.

Network modes:
  public      Default. Public internet is available, but an IP-layer policy
              denies LAN, tailnet, host-side, and other protected destinations
              unless .sandbox.toml grants an exact domain or internal CIDR.
  restricted  Hardened mode. Only exact configured public domains and explicit
              internal grants are reachable through a local proxy.
  open        No guest egress firewall or proxy. It removes the lateral
              boundary too; use only for deliberate troubleshooting.

Only paths declared in .sandbox.toml are mounted. Git repository paths are
checked out into launcher-owned temporary worktrees; direct paths are mounted
read-only unless their declaration explicitly requests read-write. The fixed,
store-built guest profile and the project specification are separately mounted
read-only. [profile].bundles selects named, store-pinned platform tool bundles
from this workstation's catalog (see `sandbox plan` for each one's contents).
[profile].modules and [[startup]] sources must be files under one of those
declared mounts; they are activated and run as the unprivileged `agent`
account. The Lima transport account retains passwordless sudo only to bootstrap
the guest and switch to that account. SSH keys, credential agents, and the
rest of HOME are never forwarded or mounted.

A [github] table grants one repository and a small permission set. Each shell
or exec session then receives a fresh one-hour GitHub App token as GH_TOKEN
plus an HTTPS Git credential helper; the guest can never mint or renew one.

A [secrets] table grants named secrets from this workstation's catalog (see
`sandbox plan`). Each shell or exec session receives them as environment
variables; nothing during provisioning or startup scripts has them. A secret
grants no network reach: its service still needs a network grant.

An [ssh] table grants named read-only observation targets from this
workstation's catalog (see `sandbox plan`). Each shell or exec session then
receives a fresh one-hour SSH certificate per target, and the VM gets an exact
address-and-port network exception for each; `ssh <target> units` lists what
the target publishes. The guest can never mint or renew a certificate.

The default storage.nix_store = "instance" keeps /nix only for the lifetime of
one VM. storage.nix_store = "persistent" keeps a separate 50 GiB Lima disk
for this project and network mode; inspect it with `sandbox cache status` and
delete it deliberately with `sandbox cache purge` after destroying the VM.
EOF
}

json_string() {
  jq -cn --arg value "$1" '$value'
}

# --- GitHub session credential ([github]) ---------------------------------
#
# The host mints a GitHub App installation token immediately before each
# `shell`/`exec` and hands it only to that new agent process. The App key,
# JWT, installation ID and token never appear in a process argument on the
# host or in the guest: curl takes its whole request (URL included, because
# the URL names the installation) as a config file on stdin, and the token
# crosses into the guest over stdin. coding-sandbox.nix sets the two
# credential paths on hosts that provision them through sops-nix.

github_grant_declared() {
  jq -e '.github != null' <<<"$policy_json" >/dev/null
}

# "contents:write, pull_requests:write" — shared by plan and confirmation so
# both always describe the same grant.
github_grant_permissions() {
  jq -r '.github.permissions | to_entries | map("\(.key):\(.value)") | join(", ")' <<<"$policy_json"
}

github_credentials_status() {
  if [[ -z "${SANDBOX_GITHUB_APP_ID_FILE:-}" || -z "${SANDBOX_GITHUB_APP_KEY_FILE:-}" ]]; then
    printf 'this host does not provision GitHub App credentials'
    return 1
  fi
  if [[ ! -r "$SANDBOX_GITHUB_APP_ID_FILE" || ! -r "$SANDBOX_GITHUB_APP_KEY_FILE" ]]; then
    printf 'GitHub App credentials are not readable at %s and %s; apply the Home Manager configuration' \
      "$SANDBOX_GITHUB_APP_ID_FILE" "$SANDBOX_GITHUB_APP_KEY_FILE"
    return 1
  fi
  printf 'GitHub App credentials are provisioned'
}

base64url() {
  openssl base64 -A | tr '+/' '-_' | tr -d '='
}

# A ten-minute App JWT (GitHub's maximum), backdated a minute for clock skew.
github_app_jwt() {
  local app_id now header payload signature
  app_id=$(tr -d '[:space:]' <"$SANDBOX_GITHUB_APP_ID_FILE")
  [[ "$app_id" =~ ^[0-9]+$ ]] || die "GitHub App ID in $SANDBOX_GITHUB_APP_ID_FILE is not numeric"
  now=$(date +%s)
  header=$(printf '%s' '{"alg":"RS256","typ":"JWT"}' | base64url)
  payload=$(jq -cn --argjson iss "$app_id" --argjson now "$now" \
    '{ iat: ($now - 60), exp: ($now + 540), iss: $iss }' | base64url)
  signature=$(printf '%s.%s' "$header" "$payload" |
    openssl dgst -sha256 -binary -sign "$SANDBOX_GITHUB_APP_KEY_FILE" | base64url) ||
    die "cannot sign a GitHub App JWT with $SANDBOX_GITHUB_APP_KEY_FILE"
  printf '%s.%s.%s' "$header" "$payload" "$signature"
}

# github_api LABEL METHOD PATH BEARER [JSON-BODY]; prints the response body.
# Only printf (a builtin) touches PATH and BEARER: both reach curl inside its
# stdin config, never in an argument list. LABEL is the non-secret wording
# for an error, because PATH may name the installation.
github_api() {
  local label="$1" method="$2" path="$3" bearer="$4" body="${5:-}" response
  if ! response=$(
    {
      printf 'url = "https://api.github.com%s"\n' "$path"
      printf 'request = "%s"\n' "$method"
      printf 'header = "Authorization: Bearer %s"\n' "$bearer"
      printf '%s\n' \
        'header = "Accept: application/vnd.github+json"' \
        'header = "X-GitHub-Api-Version: 2022-11-28"' \
        'user-agent = "coding-sandbox"' \
        'silent' 'show-error' 'fail-with-body'
      if [[ -n "$body" ]]; then
        body="${body//\\/\\\\}"
        printf 'header = "Content-Type: application/json"\n'
        printf 'data = "%s"\n' "${body//\"/\\\"}"
      fi
    } | curl --config -
  ); then
    die "GitHub API: cannot $label: $(jq -r '.message? // empty' <<<"$response" 2>/dev/null || true)"
  fi
  printf '%s' "$response"
}

# Sets github_token and github_token_expiry.
mint_github_token() {
  local status repository owner name jwt installation request response
  status=$(github_credentials_status) || die "$status, but $(jq -r '.config_path' <<<"$policy_json") declares [github]"
  repository=$(jq -r '.github.repository' <<<"$policy_json")
  owner="${repository%%/*}"
  name="${repository#*/}"
  jwt=$(github_app_jwt)
  # github_api reports its own failure; only a malformed answer needs a
  # second message here.
  response=$(github_api "find the App installation for $repository" \
    GET "/repos/$owner/$name/installation" "$jwt")
  installation=$(jq -er '.id' <<<"$response") ||
    die "GitHub returned no installation ID for $repository"
  request=$(jq -c --arg name "$name" '{ repositories: [$name], permissions: .github.permissions }' \
    <<<"$policy_json")
  response=$(github_api "mint a token for $repository" \
    POST "/app/installations/$installation/access_tokens" "$jwt" "$request")
  unset jwt installation
  # GitHub always adds metadata:read. Refuse anything else it did not echo
  # back exactly: a token must never carry more than the reviewed grant.
  jq -e --arg repository "$repository" --argjson policy "$policy_json" '
    (.repositories | map(.full_name | ascii_downcase)) == [$repository | ascii_downcase]
    and (.permissions | del(.metadata)) == $policy.github.permissions
    and ((.permissions.metadata // "read") == "read")
    and (.token | type == "string" and length > 0)
  ' <<<"$response" >/dev/null || die "GitHub returned a token that does not match the declared grant; refusing to use it"
  github_token=$(jq -r '.token' <<<"$response")
  github_token_expiry=$(jq -r '.expires_at' <<<"$response")
}

# --- Session secrets ([secrets]) --------------------------------------------
#
# Named, host-held secrets from coding-sandbox.nix's catalog. The policy
# carries only names, env names and domains; each value is read from its
# sops-nix path at session time and crosses into the guest the same way the
# GitHub token does.

secrets_declared() {
  jq -e '(.secrets // []) | length > 0' <<<"$policy_json" >/dev/null
}

# The host path of one catalog entry, or nothing when this host does not
# provision it.
session_secret_file() {
  [[ -n "${SANDBOX_SECRET_CATALOG:-}" ]] || return 0
  jq -r --arg name "$1" '.[$name].file // empty' "$SANDBOX_SECRET_CATALOG"
}

# Prints why a granted secret is unusable here, returning non-zero; silent
# when it is ready.
session_secret_status() {
  local file
  file=$(session_secret_file "$1")
  if [[ -z "$file" ]]; then
    printf 'this host does not provision it'
    return 1
  fi
  if [[ ! -r "$file" ]]; then
    printf 'not readable at %s; apply the Home Manager configuration' "$file"
    return 1
  fi
}

check_session_secrets() {
  local name status
  while IFS= read -r name; do
    status=$(session_secret_status "$name") ||
      die "session secret $name: $status, but $(jq -r '.config_path' <<<"$policy_json") grants it"
  done < <(jq -r '.secrets // [] | .[].name' <<<"$policy_json")
}

# "llm (LLAMA_API_KEY), ..." — shared by the confirmation and the refusal.
session_secret_summary() {
  jq -r '.secrets // [] | map("\(.name) (\(.env))") | join(", ")' <<<"$policy_json"
}

# --- Omnigent host ([omnigent]) ---------------------------------------------
#
# The guest runs Omnigent's host as a user service of `agent`; its login is
# interactive and lives only in the guest home. The workstation keeps a stable
# host ID per instance so a recreated VM reuses its server host entry.

omnigent_declared() {
  jq -e '.omnigent != null' <<<"$policy_json" >/dev/null
}

# The host identity record is created and re-read before rendering the guest
# template. It is deliberately kept through destroy/delete: a recreated VM
# with the same server and account reuses its host entry, while a changed
# server or account gets a fresh UUID (the server refuses a host ID claimed
# by another account with HTTP 409).
ensure_omnigent_identity() {
  omnigent_host_id=''
  omnigent_declared || return 0
  local server account existing_host_id='' existing_server='' existing_account='' temporary
  server=$(jq -r '.omnigent.server_url' <<<"$policy_json")
  account=$(jq -r '.omnigent.account' <<<"$policy_json")
  if [[ -r "$omnigent_identity_record" ]] &&
    jq -e 'type == "object"' "$omnigent_identity_record" >/dev/null 2>&1; then
    existing_host_id=$(jq -r '.host_id // empty' "$omnigent_identity_record" 2>/dev/null || true)
    existing_server=$(jq -r '.server_url // empty' "$omnigent_identity_record" 2>/dev/null || true)
    existing_account=$(jq -r '.account // empty' "$omnigent_identity_record" 2>/dev/null || true)
  fi
  if [[ "$existing_host_id" =~ ^[0-9a-f]{32}$ &&
    "$existing_server" == "$server" && "$existing_account" == "$account" ]]; then
    omnigent_host_id="$existing_host_id"
    return 0
  fi
  omnigent_host_id=$(python3 -c 'import uuid; print(uuid.uuid4().hex)')
  mkdir -p "$state_root"
  temporary=$(mktemp "$state_root/.omnigent.XXXXXX")
  jq -n --arg host_id "$omnigent_host_id" --arg server_url "$server" --arg account "$account" \
    '{host_id: $host_id, server_url: $server_url, account: $account}' >"$temporary"
  mv "$temporary" "$omnigent_identity_record"
}

# The JSON module data written beside sandbox-bundles.json in the guest
# profile. It is non-secret policy plus the host identity and the unit's
# effective environment (project literals, with the guest-local proxy in
# restricted mode).
omnigent_module_data_json() {
  if ! omnigent_declared; then
    printf 'null'
    return 0
  fi
  local proxy_environment='{}'
  if [[ "$network_mode" == restricted ]]; then
    proxy_environment='{
      "HTTP_PROXY": "http://127.0.0.1:3128",
      "HTTPS_PROXY": "http://127.0.0.1:3128",
      "ALL_PROXY": "http://127.0.0.1:3128",
      "NO_PROXY": "127.0.0.1,localhost",
      "http_proxy": "http://127.0.0.1:3128",
      "https_proxy": "http://127.0.0.1:3128"
    }'
  fi
  jq -cn --argjson policy "$policy_json" --arg host_id "$omnigent_host_id" \
    --arg host_name "$instance" --argjson proxy "$proxy_environment" '
    ($proxy + $policy.environment) as $environment
    | {
        server_url: $policy.omnigent.server_url,
        account: $policy.omnigent.account,
        harnesses: $policy.omnigent.harnesses,
        host_id: $host_id,
        host_name: $host_name,
        environment: $environment,
        runner_env_passthrough: (
          (($environment | keys) + [
            "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
            "http_proxy", "https_proxy", "all_proxy", "no_proxy"
          ]) | unique
        )
      }'
}

omnigent_server_url() {
  jq -r '.omnigent.server_url' <<<"$policy_json"
}

omnigent_account() {
  jq -r '.omnigent.account' <<<"$policy_json"
}

omnigent_harnesses_summary() {
  jq -r '.omnigent.harnesses | join(", ")' <<<"$policy_json"
}

require_omnigent_reachable() {
  omnigent_declared || return 0
  local coverage
  coverage=$(jq -r '.omnigent.coverage // empty' <<<"$policy_json")
  if [[ -n "$coverage" && "$coverage" == "NOT GRANTED"* ]]; then
    die "Omnigent server $(omnigent_server_url) is not reachable under network mode $network_mode ($coverage); grant its host in .sandbox.toml"
  fi
}

# Prints the account/server for a revocation warning, or the host name alone
# when a delete has no readable policy record to name them.
omnigent_revoke_warning() {
  local target_instance="$1" account="$2" server="$3" reason="$4"
  revocation_failed=true
  printf 'WARNING: could not revoke the Omnigent login for %s at\n%s: %s.\nThe grant stays valid for up to 30 days. Revoke host %s by hand in\nthat server'\''s settings.\n' \
    "$account" "$server" "$reason" "$target_instance" >&2
}

# Requests revocation of a guest's stored Omnigent login grant. The token
# file comes from the guest over Lima's privileged transport and is untrusted
# data: only the recorded policy's server_url is contacted, only a token safe
# for curl's config syntax is used, and the token travels through curl's stdin
# config, never an argument or log. Sets revocation_failed for the caller.
revoke_omnigent_login() {
  local target_instance="$1" policy="$2" status="$3"
  local server account token_json entry credential_kind credential reason response stop_ok='' inspect=''
  revocation_failed=false
  jq -e '.omnigent != null' <<<"$policy" >/dev/null 2>&1 || return 0
  server=$(jq -r '.omnigent.server_url' <<<"$policy")
  account=$(jq -r '.omnigent.account' <<<"$policy")
  if [[ "$status" != Running ]]; then
    omnigent_revoke_warning "$target_instance" "$account" "$server" \
      "the VM is stopped, so its login could not be read"
    return 0
  fi
  # Stop the guest host first so it cannot rotate the stored token while it is
  # read. A stopped/inactive unit is fine; a failure with a token present is
  # reported below rather than silently attempting a race.
  # shellcheck disable=SC2016
  if limactl shell --workdir "$transport_workdir" "$target_instance" \
    sudo sh -c 'uid=$(id -u agent) && runuser -u agent -- env XDG_RUNTIME_DIR=/run/user/$uid DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$uid/bus systemctl --user stop omnigent-host.service' \
    >/dev/null 2>&1; then
    stop_ok=true
  fi
  if ! inspect=$(limactl shell --workdir "$transport_workdir" "$target_instance" \
    sudo sh -c 'if test -e /home/agent/.omnigent/auth_tokens.json; then echo present; else echo absent; fi' \
    2>/dev/null); then
    omnigent_revoke_warning "$target_instance" "$account" "$server" \
      "cannot inspect the guest login"
    return 0
  fi
  if [[ "$inspect" == absent ]]; then
    return 0
  fi
  if [[ "$stop_ok" != true ]]; then
    omnigent_revoke_warning "$target_instance" "$account" "$server" \
      "could not stop the guest Omnigent host"
    return 0
  fi
  if ! token_json=$(limactl shell --workdir "$transport_workdir" "$target_instance" \
    sudo cat /home/agent/.omnigent/auth_tokens.json 2>/dev/null); then
    omnigent_revoke_warning "$target_instance" "$account" "$server" \
      "cannot read the guest login"
    return 0
  fi
  if ! entry=$(jq -ce --arg server "${server%/}" '
      if type != "object" then error("not an object") else . end
      | with_entries(.key |= sub("/+$"; ""))
      | .[$server] // "absent"
      | if . == "absent" then .
        elif type != "object" then error("entry is not an object")
        else . end
    ' <<<"$token_json" 2>/dev/null); then
    omnigent_revoke_warning "$target_instance" "$account" "$server" \
      "the stored login file is malformed"
    return 0
  fi
  if [[ "$entry" == '"absent"' ]]; then
    return 0
  fi
  if jq -e '.auth_type == "databricks"' <<<"$entry" >/dev/null 2>&1; then
    omnigent_revoke_warning "$target_instance" "$account" "$server" \
      "the guest holds a Databricks login pointer, which cannot be revoked here"
    return 0
  fi
  if ! credential_kind=$(jq -er '
      if type != "object" then error("not an object")
      elif (.refresh_token | type == "string" and length > 0) then "refresh"
      elif (.token | type == "string" and length > 0) then "access"
      else "none" end
    ' <<<"$entry" 2>/dev/null); then
    omnigent_revoke_warning "$target_instance" "$account" "$server" \
      "the stored login file is malformed"
    return 0
  fi
  if [[ "$credential_kind" == none ]]; then
    omnigent_revoke_warning "$target_instance" "$account" "$server" \
      "the stored login file has no revocable token"
    return 0
  fi
  if ! credential=$(jq -er --arg kind "$credential_kind" \
    'if type != "object" then error("not an object")
       elif $kind == "refresh" then .refresh_token
       else .token end' <<<"$entry" 2>/dev/null); then
    omnigent_revoke_warning "$target_instance" "$account" "$server" \
      "the stored login file is malformed"
    return 0
  fi
  if [[ ! "$credential" =~ ^[A-Za-z0-9._~+/=-]+$ ]]; then
    omnigent_revoke_warning "$target_instance" "$account" "$server" \
      "the stored login token is malformed"
    return 0
  fi
  if [[ "$credential_kind" == refresh ]]; then
    if ! response=$(
      {
        printf 'url = "%s/oauth/revoke"\n' "$server"
        printf '%s\n' \
          'request = "POST"' \
          'header = "Content-Type: application/x-www-form-urlencoded"' \
          'header = "Accept: application/json"' \
          "data-urlencode = \"refresh_token=$credential\"" \
          'silent' 'show-error' 'fail-with-body'
      } | curl --config -
    ); then
      reason="the revoke request to the server failed"
    elif ! jq -e '.revoked == true' <<<"$response" >/dev/null 2>&1; then
      reason="the server did not accept the revoke request"
    fi
  else
    if ! response=$(
      {
        printf 'url = "%s/oauth/revoke"\n' "$server"
        printf '%s\n' \
          'request = "POST"' \
          'header = "Accept: application/json"' \
          "header = \"Authorization: Bearer $credential\"" \
          'silent' 'show-error' 'fail-with-body'
      } | curl --config -
    ); then
      reason="the revoke request to the server failed"
    elif ! jq -e '.revoked == true' <<<"$response" >/dev/null 2>&1; then
      reason="the server did not accept the revoke request"
    fi
  fi
  if [[ -n "${reason:-}" ]]; then
    omnigent_revoke_warning "$target_instance" "$account" "$server" "$reason"
    return 0
  fi
  note "requested revocation of the Omnigent login for $account at $server"
  note 'already-issued access tokens can last until they expire'
}

# --- SSH observation certificates ([ssh]) ------------------------------------
#
# Named read-only targets from coding-sandbox.nix's catalog, each a target
# host's published manifest (modules/system/sandbox-observe.nix). Before each
# shell/exec the launcher generates a fresh Ed25519 key per granted target
# and signs it with the sandbox user CA: that target's principal only, one
# hour, a random serial, and no permissions (no pty, forwarding or user rc).
# The key and certificate cross into the guest the way the other session
# credentials do; the CA never leaves this host.

ssh_grants_declared() {
  jq -e '(.ssh // []) | length > 0' <<<"$policy_json" >/dev/null
}

ssh_catalog_names() {
  if [[ -n "${SANDBOX_SSH_CATALOG:-}" ]]; then
    jq -r 'keys | join(", ") | if . == "" then "none" else . end' "$SANDBOX_SSH_CATALOG"
  else
    printf 'none'
  fi
}

# Prints why this host cannot sign certificates, returning non-zero; prints
# a short description when it can.
ssh_signer_status() {
  if [[ -z "${SANDBOX_SSH_CA_KEY_FILE:-}" ]]; then
    printf 'this host does not provision the sandbox SSH user CA (NixOS workstations with sops only)'
    return 1
  fi
  if [[ ! -r "$SANDBOX_SSH_CA_KEY_FILE" ]]; then
    printf 'SSH user CA not readable at %s; apply the Home Manager configuration' "$SANDBOX_SSH_CA_KEY_FILE"
    return 1
  fi
  printf 'sandbox SSH user CA is provisioned'
}

# "amos1-observe, ..." — shared by the confirmation and session notices.
ssh_grant_summary() {
  jq -r '.ssh // [] | map(.name) | join(", ")' <<<"$policy_json"
}

# Sets ssh_issue_dir to a private host directory holding, per granted target,
# <target> (private key) and <target>-cert.pub, and ssh_issued to one
# "target serial validity" line each.
issue_ssh_certificates() {
  local status name principal serial validity
  status=$(ssh_signer_status) || die "$status, but $(jq -r '.config_path' <<<"$policy_json") declares [ssh]"
  ssh_issue_dir=$(mktemp -d "${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/coding-sandbox-ssh.XXXXXXXX")
  chmod 0700 "$ssh_issue_dir"
  ssh_issued=''
  while IFS=$'\t' read -r name principal; do
    serial=$(($(od -An -N8 -tu8 /dev/urandom | tr -d ' ') & 0x7fffffffffffffff))
    ssh-keygen -q -t ed25519 -N '' -C '' -f "$ssh_issue_dir/$name" </dev/null ||
      die "cannot generate an SSH key for $name"
    # -V spans one hour in total, starting 5 minutes back for clock skew.
    ssh-keygen -q -s "$SANDBOX_SSH_CA_KEY_FILE" -I "coding-sandbox:$instance:$name" \
      -n "$principal" -V -5m:+55m -z "$serial" -O clear "$ssh_issue_dir/$name.pub" </dev/null ||
      die "cannot sign an SSH certificate for $name"
    validity=$(ssh-keygen -L -f "$ssh_issue_dir/$name-cert.pub" | sed -n 's/^[[:space:]]*Valid: //p')
    ssh_issued+="sandbox: SSH certificate for $name: serial $serial, valid $validity"$'\n'
  done < <(jq -r '.ssh // [] | .[] | [.name, .principal] | @tsv' <<<"$policy_json")
}

remove_ssh_issue_dir() {
  [[ -n "${ssh_issue_dir:-}" ]] || return 0
  rm -rf -- "$ssh_issue_dir"
}

# The NUL-delimited NAME, VALUE stream the guest stages. Values pass only
# through builtins (printf, $(<file)), never a process argument. An
# `ssh/<file>` name is an SSH credential file rather than an environment
# variable.
session_credentials_stream() {
  local name env file
  if [[ -n "${github_token:-}" ]]; then
    printf '%s\0%s\0' GH_TOKEN "$github_token"
  fi
  while IFS=$'\t' read -r name env; do
    file=$(session_secret_file "$name")
    printf '%s\0%s\0' "$env" "$(<"$file")"
  done < <(jq -r '.secrets // [] | .[] | [.name, .env] | @tsv' <<<"$policy_json")
  if [[ -n "${ssh_issue_dir:-}" ]]; then
    while IFS= read -r name; do
      # $(<file) drops the trailing newline that OpenSSH needs at the end
      # of a private key, so add it back.
      printf '%s\0%s\n\0' "ssh/$name" "$(<"$ssh_issue_dir/$name")"
      printf '%s\0%s\n\0' "ssh/$name-cert.pub" "$(<"$ssh_issue_dir/$name-cert.pub")"
    done < <(jq -r '.ssh // [] | .[].name' <<<"$policy_json")
  fi
}

# Writes each credential as one file named for its environment variable in a
# fresh 0700 tmpfs directory owned by agent, over stdin, and sets
# session_stage to its path. The session deletes it before running anything
# else; the launcher deletes it again afterwards in case the session never
# started. SSH key and certificate files go to the sibling "$stage.ssh"
# instead, which outlives the prelude because ssh reads them for the whole
# session; the launcher deletes it when the session ends.
stage_session_credentials() {
  # The command below is evaluated by the guest shell, not this launcher.
  # shellcheck disable=SC2016
  session_stage=$(session_credentials_stream | limactl shell --workdir "$transport_workdir" "$instance" \
    sudo -H -u agent -- bash -c '
      umask 077
      stage=$(mktemp -d "$1/coding-sandbox-session.XXXXXXXX")
      while IFS= read -r -d "" name && IFS= read -r -d "" value; do
        if [[ "$name" =~ ^ssh/([a-z0-9][a-z0-9-]*(-cert\.pub)?)$ ]]; then
          [[ -d "$stage.ssh" ]] || mkdir -m 0700 -- "$stage.ssh" || { rm -rf -- "$stage"; exit 1; }
          printf "%s" "$value" >"$stage.ssh/${BASH_REMATCH[1]}"
          continue
        fi
        [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { rm -rf -- "$stage" "$stage.ssh"; exit 1; }
        printf "%s" "$value" >"$stage/$name"
      done
      printf "%s\n" "$stage"' \
    sandbox-session-stage /dev/shm) || die 'could not stage the session credentials in the guest'
  unset github_token
  remove_ssh_issue_dir
  [[ "$session_stage" =~ ^/dev/shm/coding-sandbox-session\.[A-Za-z0-9]{8}$ ]] ||
    die 'could not stage the session credentials in the guest'
}

remove_session_stage() {
  remove_ssh_issue_dir
  [[ -n "${session_stage:-}" ]] || return 0
  limactl shell --workdir "$transport_workdir" "$instance" sudo -H -u agent -- \
    rm -rf -- "$session_stage" "$session_stage.ssh" >/dev/null 2>&1 || true
}

# Guest-side prelude shared by shell and exec. "$2" is the staged credential
# directory, or empty for a credential-free sandbox. Each credential lives
# only in this process's environment from here on; git reads the GitHub
# token through an environment-only credential helper, so no guest config
# file names it.
# shellcheck disable=SC2016
session_prelude='
if [[ -n "$2" ]]; then
  # The guest ssh_config (/etc/ssh/ssh_config.d/50-coding-sandbox.conf)
  # names the key and certificate of each target beneath this directory.
  if [[ -d "$2.ssh" ]]; then
    export SANDBOX_SSH_DIR="$2.ssh"
  fi
  github_credential=false
  [[ -f "$2/GH_TOKEN" ]] && github_credential=true
  for credential in "$2"/*; do
    [[ -f "$credential" ]] || continue
    export "${credential##*/}=$(<"$credential")"
  done
  rm -rf -- "$2"
  if "$github_credential"; then
    export GIT_CONFIG_COUNT=2
    export GIT_CONFIG_KEY_0=credential.https://github.com.helper GIT_CONFIG_VALUE_0=
    export GIT_CONFIG_KEY_1=credential.https://github.com.helper
    export GIT_CONFIG_VALUE_1="!f() { test \"\$1\" = get || return 0; echo username=x-access-token; echo \"password=\$GH_TOKEN\"; }; f"
  fi
  unset credential github_credential
fi
'

parse_target() {
  network_mode_override=''
  assume_yes=false
  target=
  command=()
  parsing_command=false

  while (($#)); do
    if "$parsing_command"; then
      command+=("$1")
      shift
      continue
    fi

    case "$1" in
      --network)
        (($# >= 2)) || die '--network needs public, restricted, or open'
        network_mode_override="$2"
        shift 2
        ;;
      --yes)
        assume_yes=true
        shift
        ;;
      --)
        parsing_command=true
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      -*)
        die "unknown option: $1"
        ;;
      *)
        [[ -z "$target" ]] || die "only one project can be selected (got $1)"
        target="$1"
        shift
        ;;
    esac
  done

  case "$network_mode_override" in
    '' | public | restricted | open) ;;
    *) die "unknown network mode '$network_mode_override' (choose public, restricted, or open)" ;;
  esac

  target="${target:-$PWD}"
  project=$(cd "$target" && pwd -P) || die "cannot access project $target"
  load_policy
  project=$(jq -r '.config_root' <<<"$policy_json")
  if [[ $(jq -r '.config_path == null' <<<"$policy_json") == true ]]; then
    # Compatibility for projects without a spec: retain the original safe
    # secondary-worktree behaviour until they add an explicit mount table.
    worktree=$(git -C "$project" rev-parse --show-toplevel 2>/dev/null) ||
      die "$project has no .sandbox.toml; select a Git worktree or add a project specification"
    primary_worktree=$(git -C "$worktree" worktree list --porcelain | awk '$1 == "worktree" { print $2; exit }')
    [[ "$worktree" != "$primary_worktree" ]] || die \
      "$worktree is the primary checkout; add .sandbox.toml with [[mounts]] to use it directly"
    policy_json=$(jq --arg source "$worktree" \
      '.mounts = [{ source: $source, source_path: $source, mount_point: "/workspace", access: "rw", access_source: "legacy", kind: "path", branch: null }]' \
      <<<"$policy_json")
  fi
  # A visible policy may deliberately declare no host mounts.  In that case
  # the agent starts in its private guest home; the read-only policy copy is
  # still available at /sandbox-spec/.sandbox.toml.  Legacy projects without
  # a spec retain the compatibility worktree synthesized above.
  guest_workdir=/home/agent
  if jq -e '.mounts | any(.mount_point == "/workspace")' <<<"$policy_json" >/dev/null; then
    guest_workdir=/workspace
  fi
  # Lima performs --workdir before sudo switches from its transport account to
  # agent. Always hand off from lima's own home and change directory only
  # after the privilege drop: agent's home is deliberately 0700, and under
  # QEMU a 9p mount is checked against host modes, where the moved transport
  # account (uid 64000) is "other" and may not enter a private host directory.
  transport_workdir=/home/lima
  instance_id=$(printf '%s' "$project:$network_mode" | sha256sum | cut -c1-12)
  # Lima's per-instance Unix sockets live beneath its state directory. Keep
  # the readable part short enough for macOS's 104-byte socket-path limit;
  # the hash still makes the full instance identity collision-resistant.
  project_label=$(basename "$project" | tr '[:upper:]' '[:lower:]' | tr -cs '[:alnum:]' '-' | sed 's/^-*//; s/-*$//' | cut -c1-16)
  project_label="${project_label:-project}"
  instance="coding-sandbox-$project_label-$instance_id"
  nix_store_mode=$(jq -r '.storage.nix_store' <<<"$policy_json")
  # Lima labels ext4 volumes "lima-$name" and ext4 labels are at most 16
  # bytes. Keep the opaque disk name to 11 bytes while retaining 40 bits of
  # the per-project/per-network instance identity.
  nix_store_disk="s${instance_id:0:10}"
  state_root="${XDG_STATE_HOME:-$HOME/.local/state}/coding-sandbox"
  policy_record="$state_root/$instance.policy.json"
  previous_policy_record="$state_root/$instance.policy.previous.json"
  omnigent_identity_record="$state_root/$instance.omnigent.json"
  guest_profile_root="$state_root/$instance.guest-profile"
  guest_seed_dir="$state_root/$instance.seed"
  if [[ "$SANDBOX_VM_TYPE" == vz ]]; then
    temporary_root="${TMPDIR:-/tmp}"
    temporary_root="${temporary_root%/}"
  else
    # Linux distributions age out /tmp (NixOS's tmpfiles rule removes entries
    # untouched for 10 days) and may mount it as tmpfs. Generated worktrees
    # carry uncommitted guest work, so keep them in per-user state instead.
    temporary_root="$state_root"
  fi
  mount_root="$temporary_root/coding-sandbox-worktrees/$instance"
  spec_mount_root="$temporary_root/coding-sandbox-specs/$instance"
}

load_policy() {
  local -a args=("$project")
  if [[ -n "$network_mode_override" ]]; then
    args+=(--network "$network_mode_override")
  fi
  # Secret domain coverage costs DNS lookups and is only ever displayed, so
  # only the commands that show a plan ask for it.
  if [[ "${policy_coverage:-false}" == true ]]; then
    args+=(--coverage)
  fi
  policy_json=$(python3 "$SANDBOX_POLICY_HELPER" "${args[@]}") ||
    die 'sandbox policy helper failed; see the error above'
  network_mode=$(jq -r '.mode' <<<"$policy_json")
}

# Print one line describing whether this host can run the built-in VM backend,
# returning non-zero when it cannot. `uname -m` says arm64 on macOS and
# aarch64 on Linux; Lima (and the wrapper) say aarch64 for both.
host_platform_check() {
  local os cpu
  os=$(uname -s)
  cpu=$(uname -m)
  [[ "$cpu" == arm64 ]] && cpu=aarch64
  case "$SANDBOX_VM_TYPE" in
    vz)
      if [[ "$os" == Darwin && "$cpu" == "$SANDBOX_VM_ARCH" ]]; then
        printf 'PASS  Apple Silicon macOS: %s %s\n' "$(sw_vers -productVersion)" "$cpu"
        return 0
      fi
      printf 'FAIL  This launcher was built for Apple Silicon macOS (found %s %s)\n' "$os" "$cpu"
      ;;
    qemu)
      if [[ "$os" != Linux || "$cpu" != "$SANDBOX_VM_ARCH" ]]; then
        printf 'FAIL  This launcher was built for %s Linux (found %s %s)\n' "$SANDBOX_VM_ARCH" "$os" "$cpu"
      elif [[ ! -r /dev/kvm || ! -w /dev/kvm ]]; then
        # Without KVM, QEMU falls back to software emulation: technically a
        # VM, but far too slow for a Nix-built guest profile.
        printf 'FAIL  /dev/kvm is missing or not read-writable by %s; enable KVM\n' "$(id -un)"
      else
        printf 'PASS  %s Linux with KVM\n' "$cpu"
        return 0
      fi
      ;;
    *)
      printf 'FAIL  Unknown VM type %s\n' "$SANDBOX_VM_TYPE"
      ;;
  esac
  return 1
}

check_host() {
  local result
  result=$(host_platform_check) || die "${result#FAIL  }"
  command -v limactl >/dev/null || die 'Lima is not installed; apply the Home Manager configuration, then run sandbox doctor again'
}

doctor() {
  local failures=0 result

  printf 'Coding sandbox doctor\n\n'
  result=$(host_platform_check) || failures=1
  printf '  %s\n' "$result"

  if command -v limactl >/dev/null; then
    printf '  PASS  Lima: %s\n' "$(limactl --version)"
  else
    printf '  FAIL  Lima is not on PATH. Apply the Home Manager configuration that installs it.\n'
    failures=1
  fi

  if [[ -r /dev/null && -w "$HOME" ]]; then
    printf '  PASS  Home directory is usable for Lima state.\n'
  else
    printf '  FAIL  Home directory is not usable for Lima state.\n'
    failures=1
  fi

  # Optional: only a policy with [github] needs App credentials.
  if result=$(github_credentials_status); then
    printf '  PASS  %s.\n' "$result"
  else
    printf '  INFO  [github] grants unavailable: %s.\n' "$result"
  fi
  # Optional too: each catalog secret a [secrets] table may grant.
  local name
  while IFS= read -r name; do
    if result=$(session_secret_status "$name"); then
      printf '  PASS  Session secret %s is provisioned.\n' "$name"
    else
      printf '  INFO  Session secret %s unavailable: %s.\n' "$name" "$result"
    fi
  done < <(if [[ -n "${SANDBOX_SECRET_CATALOG:-}" ]]; then jq -r 'keys[]' "$SANDBOX_SECRET_CATALOG"; fi)
  # Optional as well: only a policy with [ssh] needs the certificate signer.
  if result=$(ssh_signer_status); then
    printf '  PASS  SSH observation targets: %s.\n' "$(ssh_catalog_names)"
  else
    printf '  INFO  [ssh] grants unavailable: %s.\n' "$result"
  fi

  printf '\n'
  if ((failures)); then
    cat <<'EOF'
Not ready. Fix the failed checks, then run `sandbox doctor` again.
EOF
    return 1
  fi

  cat <<'EOF'
Ready. Next safe gate: `sandbox plan /path/to/project`.
EOF
}
list_instances() {
  check_host
  local instances
  instances=$(limactl list --format '{{.Name}} {{.Status}}' 2>/dev/null | awk '$1 ~ /^coding-sandbox-/')

  if [[ -z "$instances" ]]; then
    note 'no sandbox VMs exist'
    return
  fi

  printf 'Sandbox instances\n\n'
  printf '%-56s %s\n' INSTANCE STATUS
  printf '%s\n' "$instances"
  cat <<'EOF'

Use `sandbox destroy [PROJECT]` while the project still exists, or
`sandbox delete INSTANCE` to remove a listed orphan. Both ask for confirmation.
EOF
}

guest_pins_summary() {
  jq -r '
    if .guest_pins == null then "not recorded"
    else .guest_pins | to_entries | map("\(.key) \(.value.rev[0:12])") | join(", ")
    end
  ' <<<"$policy_json"
}

show_plan() {
  cat <<EOF
Coding sandbox plan

  Instance:     $instance
  VM:           Ubuntu $SANDBOX_VM_ARCH under $SANDBOX_VM_DESCRIPTION
  Project:      $project
  Spec:         $(jq -r '.config_path // "none (legacy secondary-worktree mode)"' <<<"$policy_json")
  Base profile: fixed store-built profile (read-only)
  Guest pins:   $(guest_pins_summary)
  Guest commands: unprivileged agent account (no sudo)
  Guest working directory: $guest_workdir
  SSH agent:    not forwarded
  Network:      $network_mode ($(jq -r '.mode_source' <<<"$policy_json"))
EOF

  show_github_grant
  show_session_secrets
  show_omnigent_host
  show_ssh_grants
  show_callbacks

  case "$nix_store_mode" in
    instance)
      printf '%s\n' '  Nix store:    instance-local (warm across stop/start; deleted with the VM)'
      ;;
    persistent)
      printf '%s\n' "  Nix store:    persistent Lima disk $nix_store_disk (50 GiB sparse)"
      printf '%s\n' '                survives VM deletion; no cache is shared with another sandbox'
      ;;
  esac

  if guest_seed_planned; then
    printf '%s\n' '  Guest packages: bundles pre-seeded from this host'"'"'s store when the VM is created'
    printf '%s\n' '                built in the guest instead if this host cannot build or export them'
  elif [[ $(jq '.profile.bundles // [] | length' <<<"$policy_json") -gt 0 ]]; then
    printf '%s\n' '  Guest packages: bundles substituted or built in the guest'
  else
    printf '%s\n' '  Guest packages: no bundles selected'
  fi

  printf '\n  Declared mounts:\n'
  jq -r --arg mount_root "$mount_root" '
    .mounts | to_entries[] |
    if .value.kind == "git" then
      "    \(.value.source_path) (Git branch \(.value.branch)) -> \($mount_root)/mount-\(.key) -> \(.value.mount_point) [\(.value.access)]"
    else
      "    \(.value.source_path) (direct path) -> \(.value.mount_point) [\(.value.access)]"
    end
  ' <<<"$policy_json"
  if [[ -n $(jq -r '.config_path // empty' <<<"$policy_json") ]]; then
    printf '%s\n' '    project specification -> /sandbox-spec/.sandbox.toml [ro]'
  fi
  if guest_seed_planned; then
    printf '%s\n' "    guest package seed: $guest_seed_dir -> /mnt/sandbox-seed [ro]"
  fi

  printf '\n  Selected profile: sha256:%s\n' "$(jq -r '.profile.digest | sub("sha256:"; "")' <<<"$policy_json")"
  if [[ $(jq '.profile.bundles // [] | length' <<<"$policy_json") -eq 0 ]]; then
    printf '%s\n' '    bundles: none'
  else
    local guest_build='builds in the guest'
    if guest_seed_planned; then
      guest_build='builds in the guest only if seeding fails'
    fi
    jq -r --arg guest_build "$guest_build" '.profile.bundles[] |
      "    bundle: \(.name) [\(.digest)]\n      \(.description)\n      commands: \(.commands | join(", "))",
      (select((.fetch_domains // []) | length > 0) | "      \($guest_build); fetches from: \(.fetch_domains | join(", "))"),
      (.packages[] | "      \(.name) \(.version) \(.path)")' <<<"$policy_json"
  fi
  if [[ $(jq '.profile.modules | length' <<<"$policy_json") -eq 0 ]]; then
    printf '%s\n' '    modules: none'
  else
    jq -r '.profile.modules[] | "    module: \(.guest_path) <- \(.source) [\(.mount_access), \(.digest)]"' \
      <<<"$policy_json"
  fi

  if [[ $(jq '.environment | length' <<<"$policy_json") -eq 0 ]]; then
    printf '%s\n' '  Guest environment: none declared'
  else
    printf '%s\n' '  Guest environment (literal values, agent only):'
    jq -r '.environment | to_entries[] | "    \(.key)=\(.value | @json)"' <<<"$policy_json"
  fi
  if [[ $(jq '.startup | length' <<<"$policy_json") -eq 0 ]]; then
    printf '%s\n' '    startup: none'
  else
    jq -r '.startup[] | "    startup: \(.name): \(.guest_path) <- \(.source) args=\(.args | @json) [\(.mount_access), \(.digest)]"' \
      <<<"$policy_json"
  fi

  case "$network_mode" in
    public)
      printf '%s\n' '  Public internet: allowed directly'
      printf '%s\n' '  Lateral boundary: IP-layer deny with only the grants below'
      ;;
    restricted)
      printf '%s\n' '  Public internet: exact-domain allowlist through a local proxy only'
      printf '%s\n' '  Lateral boundary: IP-layer deny with only the grants below'
      ;;
    open)
      printf '%s\n' '  Egress:       WIDE OPEN — no guest firewall or proxy is installed'
      printf '%s\n' '  Lateral boundary: DISABLED; configured grants do not constrain this mode'
      ;;
  esac

  if [[ "$network_mode" != open ]]; then
    cat <<'EOF'

  Protected destinations denied unless explicitly granted:
    IPv4: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16,
          100.64.0.0/10 (CGNAT/Tailscale), 169.254.0.0/16
    IPv6: fc00::/7 (unique local), fec0::/10 (site-local), fe80::/10 (link-local)

  Internal grants:
EOF
    if [[ $(jq '.internal_domains | length' <<<"$policy_json") -eq 0 ]]; then
      printf '%s\n' '    domains: none'
    else
      jq -r '.internal_domains[] | "    domain: \(.name) -> \(.addresses | join(", "))"' <<<"$policy_json"
    fi
    if [[ $(jq '.internal_cidrs | length' <<<"$policy_json") -eq 0 ]]; then
      printf '%s\n' '    CIDRs: none'
    else
      jq -r '.internal_cidrs[] | "    CIDR: \(.)"' <<<"$policy_json"
    fi
    if ssh_grants_declared; then
      jq -r '.ssh[] | "    SSH: \(.address) TCP port \(.port) only (\(.name))"' <<<"$policy_json"
    fi
    cat <<'EOF'

  Lima infrastructure: DHCP only; DNS only to the discovered NAT resolver(s) on
  TCP/UDP port 53. No general gateway or private-subnet exception exists.
EOF
  fi

  if [[ "$network_mode" == restricted ]]; then
    if [[ $(jq -r '.drop_github_after_provision // false' <<<"$policy_json") == true ]]; then
      printf '\n  GitHub after provisioning: denied (network.drop_github_after_provision = true)\n'
      printf '  Post-provision step: narrow Squid and nftables before shell/exec; keep cache.nixos.org\n'
      printf '  Restricted domains during provisioning:\n'
      jq -r '.strict_domains[] | "    \(.name) -> \(.addresses | join(", "))"' <<<"$policy_json"
      printf '  Restricted domains after provisioning:\n'
      jq -r '.post_provision.strict_domains[] | "    \(.name) -> \(.addresses | join(", "))"' <<<"$policy_json"
    else
      printf '\n  GitHub after provisioning: allowed (network.drop_github_after_provision = false)\n'
      printf '  Restricted public domains:\n'
      jq -r '.strict_domains[] | "    \(.name) -> \(.addresses | join(", "))"' <<<"$policy_json"
    fi
  fi

  if omnigent_declared; then
    if github_grant_declared || secrets_declared || ssh_grants_declared; then
      cat <<'EOF'

No SSH agent, host credential file, or directory outside the declared mounts is
available in the VM. The only credentials are the session grants above, held
by each shell/exec process (SSH certificates in a session-private tmpfs
directory, deleted when the session ends), and the Omnigent host login, held
in the guest home for the VM's lifetime (not per session). Git mount worktrees
are retained under the launcher-owned directory above after VM deletion so
uncommitted guest work is never discarded.
EOF
    else
      cat <<'EOF'

No host credentials, SSH agent, or directories outside the declared mounts are
available in the VM. The only credential is the Omnigent host login, held in
the guest home for the VM's lifetime. Git mount worktrees are retained under
the launcher-owned directory above after VM deletion so uncommitted guest work
is never discarded.
EOF
    fi
  elif github_grant_declared || secrets_declared || ssh_grants_declared; then
    cat <<'EOF'

No SSH agent, host credential file, or directory outside the declared mounts is
available in the VM. The only credentials are the session grants above, held
by each shell/exec process (SSH certificates in a session-private tmpfs
directory, deleted when the session ends). Git mount worktrees are
retained under the launcher-owned directory above after VM deletion so
uncommitted guest work is never discarded.
EOF
  else
    cat <<'EOF'

No host credentials, SSH agent, or directories outside the declared mounts are
available in the VM. Git mount worktrees are retained under the launcher-owned
directory above after VM deletion so uncommitted guest work is never discarded.
EOF
  fi
}

show_github_grant() {
  if ! github_grant_declared; then
    printf '%s\n' '  GitHub credential: none'
    return
  fi
  local status
  printf '%s\n' '  GitHub credential:'
  printf '    repository: %s\n' "$(jq -r '.github.repository' <<<"$policy_json")"
  printf '    permissions: %s\n' "$(github_grant_permissions)"
  printf '%s\n' \
    '    delivery: fresh GitHub App token for each shell/exec session' \
    '    expiry: one hour; guest renewal unavailable'
  status=$(github_credentials_status) || printf '    host: NOT READY: %s\n' "$status"
}

show_session_secrets() {
  if ! secrets_declared; then
    printf '%s\n' '  Session secrets: none'
    return
  fi
  local name status
  printf '%s\n' '  Session secrets (host-held; exported to each shell/exec session):'
  while IFS= read -r name; do
    jq -r --arg name "$name" '.secrets[] | select(.name == $name) | . as $secret |
      "    \(.name): \(.env) - \(.description)",
      (select(.domains | length > 0) |
        "      for: \(.domains | map(. as $domain | $secret.coverage[$domain] // null
          | if . then "\($domain) (\(.))" else $domain end) | join(", "))")
    ' <<<"$policy_json"
    status=$(session_secret_status "$name") || printf '      host: NOT READY: %s\n' "$status"
  done < <(jq -r '.secrets[].name' <<<"$policy_json")
}

show_omnigent_host() {
  if ! omnigent_declared; then
    printf '%s\n' '  Omnigent host: none'
    return
  fi
  local server coverage package guest_build
  server=$(omnigent_server_url)
  coverage=$(jq -r '.omnigent.coverage // empty' <<<"$policy_json")
  printf '%s\n' '  Omnigent host:'
  if [[ -n "$coverage" ]]; then
    printf '    server: %s (%s)\n' "$server" "$coverage"
  else
    printf '    server: %s\n' "$server"
  fi
  printf '    account: %s (sandbox-only identity; never the operator'"'"'s main account)\n' \
    "$(omnigent_account)"
  printf '    harnesses: %s (from the selected agent bundles)\n' \
    "$(omnigent_harnesses_summary)"
  if jq -e '(.omnigent.packages // []) | length > 0' <<<"$policy_json" >/dev/null; then
    package=$(jq -r '.omnigent.packages[0] | "package: \(.name) \(.version) \(.path)"' <<<"$policy_json")
    printf '    %s\n' "$package"
  fi
  if jq -e '(.omnigent.fetch_domains // []) | length > 0' <<<"$policy_json" >/dev/null; then
    guest_build='builds in the guest'
    if guest_seed_planned; then
      guest_build='builds in the guest only if seeding fails'
    fi
    jq -r --arg guest_build "$guest_build" \
      '.omnigent.fetch_domains | "    \($guest_build); fetches from: \(join(", "))"' \
      <<<"$policy_json"
  fi
  printf '%s\n' \
    '    runs as: agent, user service started after profile activation and startup scripts' \
    "    login: interactive, inside the guest: sandbox exec -- omnigent login --server $server" \
    '    sessions: Omnigent-launched agents get none of [github], [secrets], or [ssh]; log in each harness inside the VM' \
    '    destroy: revokes this guest'"'"'s login grant before deleting the disk'
}

show_ssh_grants() {
  if ! ssh_grants_declared; then
    printf '%s\n' '  SSH observation: none'
    return
  fi
  local status
  printf '%s\n' '  SSH observation (read-only; a fresh certificate for each shell/exec session):'
  jq -r '.ssh[] |
    "    \(.name):",
    "      endpoint: \(.address) port \(.port)\(if .host != "" then " (host \(.host))" else "" end)",
    "      host key: \(.host_key_fingerprint) (pinned; strict checking)",
    "      account: \(.account), certificate principal: \(.principal)",
    "      commands: \(.capability) units | status <unit> | logs <unit> [--since <N>s|m|h] [--lines <N>]",
    "      published units: \(if (.units | length) == 0 then "none" else (.units | join(", ")) end)",
    "      network: exactly \(.address) TCP port \(.port)"' <<<"$policy_json"
  printf '%s\n' \
    '    certificate: one hour (5 minutes back for clock skew), random serial, no pty or forwarding' \
    '    renewal: none in the guest; re-enter through sandbox shell/exec'
  status=$(ssh_signer_status) || printf '    host: NOT READY: %s\n' "$status"
}

show_callbacks() {
  if [[ $(jq '.callbacks.port_ranges | length' <<<"$policy_json") -eq 0 ]]; then
    printf '%s\n' '  Browser callbacks: none (all guest ports remain denied on the host)'
    return
  fi

  cat <<'EOF'
  Browser callbacks: dynamic TCP forwarding on host loopback only
EOF
  jq -r '.callbacks.port_ranges[] | "    127.0.0.1:[\(.[0]), \(.[1])] -> guest localhost:[\(.[0]), \(.[1])]"' \
    <<<"$policy_json"
  cat <<'EOF'
    Lima creates a host listener only while the guest listens on a declared
    port. Declarations do not reserve host ports when this VM starts. If a
    host port is already in use when a guest listener appears, Lima cannot
    forward that listener; stop the conflicting process or choose another
    declared OAuth callback port. No fallback port is selected here.

EOF
}

prepare_git_worktree() {
  local index="$1" source="$2" branch="$3" destination actual_root actual_branch
  destination="$mount_root/mount-$index"

  if [[ -e "$destination" ]]; then
    actual_root=$(git -C "$destination" rev-parse --show-toplevel 2>/dev/null) ||
      die "temporary mount $destination exists but is not a Git worktree; remove it manually"
    [[ "$actual_root" == "$destination" ]] || die \
      "temporary mount $destination is not a worktree root; remove it manually"
    actual_branch=$(git -C "$destination" symbolic-ref --quiet --short HEAD 2>/dev/null || true)
    [[ "$actual_branch" == "$branch" ]] || die \
      "temporary mount $destination has branch ${actual_branch:-detached}, expected $branch"
  else
    mkdir -p "$mount_root"
    if git -C "$source" show-ref --verify --quiet "refs/heads/$branch"; then
      git -C "$source" worktree add "$destination" "$branch" >&2
    else
      git -C "$source" worktree add -b "$branch" "$destination" HEAD >&2
    fi
  fi
  printf '%s\n' "$destination"
}

prepare_declared_mounts() {
  local count index source kind branch location mount_point access
  mount_locations=()
  mount_points=()
  mount_accesses=()
  count=$(jq '.mounts | length' <<<"$policy_json")
  for ((index = 0; index < count; index++)); do
    source=$(jq -r ".mounts[$index].source" <<<"$policy_json")
    kind=$(jq -r ".mounts[$index].kind" <<<"$policy_json")
    mount_point=$(jq -r ".mounts[$index].mount_point" <<<"$policy_json")
    access=$(jq -r ".mounts[$index].access" <<<"$policy_json")
    if [[ "$kind" == git ]]; then
      branch=$(jq -r ".mounts[$index].branch" <<<"$policy_json")
      location=$(prepare_git_worktree "$index" "$source" "$branch")
    else
      location="$source"
    fi
    mount_locations+=("$location")
    mount_points+=("$mount_point")
    mount_accesses+=("$access")
  done
}

prepare_spec_mount() {
  local config_path temporary
  config_path=$(jq -r '.config_path // empty' <<<"$policy_json")
  [[ -n "$config_path" ]] || return
  mkdir -p "$spec_mount_root"
  temporary=$(mktemp "$spec_mount_root/.sandbox.toml.XXXXXX")
  cp "$config_path" "$temporary"
  chmod 444 "$temporary"
  mv "$temporary" "$spec_mount_root/.sandbox.toml"
}

append_declared_mounts() {
  local index writable
  prepare_declared_mounts
  prepare_spec_mount
  for ((index = 0; index < ${#mount_locations[@]}; index++)); do
    [[ "${mount_accesses[$index]}" == rw ]] && writable=true || writable=false
    printf '%s\n' "- location: $(json_string "${mount_locations[$index]}")"
    printf '%s\n' "  mountPoint: ${mount_points[$index]}" "  writable: $writable"
  done
  if [[ -n $(jq -r '.config_path // empty' <<<"$policy_json") ]]; then
    printf '%s\n' '  # Visible project specification, independently read-only.'
    printf '%s\n' "- location: $(json_string "$spec_mount_root")"
    printf '%s\n' '  mountPoint: /sandbox-spec' '  writable: false'
  fi
}

append_common_template() {
  {
    cat <<'YAML'
minimumLimaVersion: 2.0.0
base:
- template:_images/ubuntu-lts

YAML
    printf '%s\n' "vmType: $SANDBOX_VM_TYPE" "arch: $SANDBOX_VM_ARCH" "mountType: $SANDBOX_VM_MOUNT_TYPE"
    cat <<'YAML'
propagateProxyEnv: false
containerd:
  system: false
  user: false
ssh:
  forwardAgent: false
  loadDotSSHPubKeys: false
YAML
    if [[ "$SANDBOX_VM_TYPE" == vz ]]; then
      # Rosetta runs the occasional amd64-only binary on Apple Silicon. A
      # Linux host's guest already matches the host CPU and emulates nothing.
      cat <<'YAML'
vmOpts:
  vz:
    rosetta:
      enabled: true
      binfmt: true
YAML
    fi
    cat <<'YAML'
user:
  # Do not derive an account name or home from the host: the operator's account
  # name may be invalid on Linux, and the fixed Home Manager profile owns this
  # precise guest home.
  name: lima
  home: /home/lima
  shell: /bin/bash
YAML
    if [[ "$SANDBOX_VM_TYPE" == qemu ]]; then
      # 9p presents shared files with their host uid, and the guest kernel
      # checks access against that uid. Give the unprivileged agent the host
      # uid (see agent_uid_option) and move this transport account out of the
      # way, so a read-write mount is writable by agent and nobody else.
      printf '  uid: %s\n' "$lima_transport_uid"
    fi
    cat <<'YAML'

# Lima evaluates port-forwarding rules in order. Explicit callback rules are
# deliberately dynamic: Lima creates their host listener only after the guest
# opens the matching port, and removes it again when that listener closes.
portForwards:
YAML
    jq -r '.callbacks.port_ranges[] | "- guestPortRange: [\(.[0]), \(.[1])]\n  hostIP: \"127.0.0.1\"\n  hostPortRange: [\(.[0]), \(.[1])]\n  proto: tcp"' \
      <<<"$policy_json"
    cat <<'YAML'
# Lima appends an all-ports loopback forwarding rule unless a preceding rule
# matches. This deny rule covers every guest listener, including one bound to
# 127.0.0.1, so the VM never publishes a service on the host by default.
- guestIP: "0.0.0.0"
  guestIPMustBeZero: false
  guestPortRange: [1, 65535]
  proto: any
  ignore: true

YAML
    if [[ "$nix_store_mode" == persistent ]]; then
      printf '%s\n' 'additionalDisks:'
      printf '%s\n' "- name: $(json_string "$nix_store_disk")" '  # Format only when the new disk has no Lima label.'
      printf '%s\n' '  format: true' '  fsType: ext4'
    fi
    printf '%s\n' 'mounts:'
    append_declared_mounts
    printf '%s\n' '  # Fixed, store-built guest profile; read-only and not a host secret.'
    printf '%s\n' "- location: $(json_string "$SANDBOX_GUEST_PROFILE")"
    printf '%s\n' '  mountPoint: /mnt/sandbox-profile' '  writable: false'
    if guest_seed_planned; then
      printf '%s\n' '  # Bundle closures this host exported before first boot; read-only.'
      printf '%s\n' "- location: $(json_string "$guest_seed_dir")"
      printf '%s\n' '  mountPoint: /mnt/sandbox-seed' '  writable: false'
    fi
  } >>"$template"
}

# --- Guest package seed (NixOS hosts) --------------------------------------
#
# A Linux host builds for its guest's own system, so it realises the selected
# bundles with its own substituters (hpp-1, then cache.nixos.org) and exports
# their closures as a file:// binary cache that the template mounts read-only.
# The guest's root imports them before the Home Manager switch, so a new VM
# builds nothing that this host already holds. The guest gains no network
# grant or credential: the export is a host directory, like the profile mount.
# A macOS host cannot build Linux paths, so its guest keeps building them.
guest_seed_planned() {
  [[ "$SANDBOX_VM_TYPE" == qemu ]] &&
    jq -e '((.profile.bundles // []) | length > 0) or (.omnigent != null)' <<<"$policy_json" >/dev/null
}

seed_guest_packages() {
  local -a installables paths
  guest_seed_planned || return 0
  mapfile -t installables < <(
    jq -r --arg profile "path:$SANDBOX_GUEST_PROFILE" \
      '.profile.bundles[] | "\($profile)#sandboxBundles.\(.name)"' <<<"$policy_json"
    if omnigent_declared; then
      printf '%s\n' "path:$SANDBOX_GUEST_PROFILE#sandboxOmnigentHost"
    fi
  )
  mapfile -t paths < <(
    jq -r '.profile.bundles[].packages[].path' <<<"$policy_json"
    if omnigent_declared; then
      jq -r '.omnigent.packages[].path' <<<"$policy_json"
    fi
  )
  rm -rf -- "$guest_seed_dir"
  mkdir -p -- "$guest_seed_dir"
  note "building the selected bundles on this host to seed the guest"
  # The guest checks these exact catalog paths after activation, so the seed
  # must contain them rather than whatever the build happened to produce.
  # The profile is a read-only store path without a lock file; its inputs are
  # already locked by rev and narHash, so the computed lock is not written.
  if nix --extra-experimental-features 'nix-command flakes' \
    build --no-link --no-write-lock-file "${installables[@]}" &&
    nix-store --check-validity "${paths[@]}" &&
    nix --extra-experimental-features nix-command copy --quiet --to "file://$guest_seed_dir?compression=zstd" "${paths[@]}"; then
    printf '%s\n' "${paths[@]}" >"$guest_seed_dir/store-paths"
    note "guest packages: pre-seeded from this host ($(nix-store --query --requisites "${paths[@]}" | wc -l) paths)"
  else
    rm -rf -- "$guest_seed_dir"
    mkdir -p -- "$guest_seed_dir"
    note 'guest packages: could not seed from this host; the guest will build them'
  fi
}

# Lima keeps the seed mount for the VM's life, so keep the directory but drop
# the export once the first boot has imported it.
clear_guest_seed() {
  guest_seed_planned || return 0
  rm -rf -- "$guest_seed_dir"
  mkdir -p -- "$guest_seed_dir"
}

append_persistent_nix_store_provision() {
  [[ "$nix_store_mode" == persistent ]] || return 0
  cat >>"$template" <<YAML

    # Lima owns this separate ext4 volume. Keep only Nix's content-addressed
    # store, database, and profile roots there; the guest OS, agent home, and
    # all project state remain on the disposable VM disk.
    persistent_nix_root=/mnt/lima-$nix_store_disk
    test -d "\$persistent_nix_root"
    systemctl stop nix-daemon.service nix-daemon.socket 2>/dev/null || true
    if test -e "\$persistent_nix_root/.coding-sandbox-nix-cache-v1"; then
      test -d "\$persistent_nix_root/store"
      test -d "\$persistent_nix_root/db"
      test -d "\$persistent_nix_root/profiles"
      test -d "\$persistent_nix_root/gcroots"
    else
      install -d -m 0755 \\
        "\$persistent_nix_root/store" \\
        "\$persistent_nix_root/db" \\
        "\$persistent_nix_root/profiles" \\
        "\$persistent_nix_root/gcroots"
      cp -a /nix/store/. "\$persistent_nix_root/store/"
      cp -a /nix/var/nix/db/. "\$persistent_nix_root/db/"
      cp -a /nix/var/nix/profiles/. "\$persistent_nix_root/profiles/"
      cp -a /nix/var/nix/gcroots/. "\$persistent_nix_root/gcroots/"
      touch "\$persistent_nix_root/.coding-sandbox-nix-cache-v1"
    fi
    mountpoint -q /nix/store || mount --bind "\$persistent_nix_root/store" /nix/store
    mountpoint -q /nix/var/nix/db || mount --bind "\$persistent_nix_root/db" /nix/var/nix/db
    mountpoint -q /nix/var/nix/profiles || mount --bind "\$persistent_nix_root/profiles" /nix/var/nix/profiles
    mountpoint -q /nix/var/nix/gcroots || mount --bind "\$persistent_nix_root/gcroots" /nix/var/nix/gcroots
    systemctl start nix-daemon.service
YAML
}

policy_nft_set() {
  local field="$1"
  jq -r --arg field "$field" '
    .[$field] | if length == 0 then "" else "elements = { " + join(", ") + " }" end
  ' <<<"${2:-$policy_json}"
}

# [ssh] grants: a root-owned client configuration and pinned known_hosts, so
# `ssh <target> ...` works in any agent session that holds a certificate.
# Nothing here is secret. Each value comes from this workstation's catalog,
# validated by the policy helper; the per-session key and certificate are
# found through SANDBOX_SSH_DIR, which only a granted session sets.
append_ssh_client_provision() {
  ssh_grants_declared || return 0
  local client_config known_hosts
  # Literal ${SANDBOX_SSH_DIR}: ssh expands it per connection.
  # shellcheck disable=SC2016
  client_config=$(jq -r '.ssh[] |
    "Host \(.name)",
    "  HostName \(.address)",
    "  Port \(.port)",
    "  User \(.account)",
    "  HostKeyAlias \(.name)",
    "  IdentityFile ${SANDBOX_SSH_DIR}/\(.name)",
    "  CertificateFile ${SANDBOX_SSH_DIR}/\(.name)-cert.pub",
    "  IdentitiesOnly yes",
    "  IdentityAgent none",
    "  UserKnownHostsFile /etc/ssh/coding-sandbox-known-hosts",
    "  GlobalKnownHostsFile /dev/null",
    "  StrictHostKeyChecking yes",
    "  UpdateHostKeys no",
    "  CheckHostIP no",
    "  ForwardAgent no",
    "  ForwardX11 no",
    "  ClearAllForwardings yes",
    "  RequestTTY no",
    "  ControlMaster no",
    "  ControlPath none",
    "  BatchMode yes"' <<<"$policy_json" | sed 's/^/    /')
  known_hosts=$(jq -r '.ssh[] | "\(.name) \(.host_key)"' <<<"$policy_json" | sed 's/^/    /')
  cat >>"$template" <<YAML
- mode: system
  script: |
    #!/bin/bash
    set -euxo pipefail
    install -d -m 0755 /etc/ssh/ssh_config.d
    cat >/etc/ssh/ssh_config.d/50-coding-sandbox.conf <<'SSH_CONFIG'
$client_config
    SSH_CONFIG
    cat >/etc/ssh/coding-sandbox-known-hosts <<'KNOWN_HOSTS'
$known_hosts
    KNOWN_HOSTS
    chmod 0644 /etc/ssh/ssh_config.d/50-coding-sandbox.conf /etc/ssh/coding-sandbox-known-hosts
YAML
}

append_profile_provision() {
  local use_proxy="$1" profile_state environment_exports omnigent_module_data
  append_ssh_client_provision
  profile_state=$(jq -c '{ profile, startup, environment }' <<<"$policy_json")
  environment_exports=$(jq -r '.environment | to_entries[] | "export \(.key)=\(.value | @sh)"' <<<"$policy_json")
  omnigent_module_data=$(omnigent_module_data_json)
  {
    cat <<'YAML'
- mode: system
  script: |
    #!/bin/bash
    set -euxo pipefail
    agent_home=/home/agent
    marker="$agent_home/.local/state/coding-sandbox/profile-ready"
    if test -e "$marker"; then
      exit 0
    fi
    # A previous boot's failure must not be reported for this attempt.
    rm -f "$agent_home/.local/state/coding-sandbox/failed-startup"
    state_dir="$agent_home/.local/state/coding-sandbox"
    install -d -m 0700 -o agent -g agent \
      "$agent_home/.local/share/coding-sandbox/profile" \
      "$state_dir" \
      "$agent_home/.local/state/nix/profiles" \
      "$agent_home/.config/coding-sandbox"
    cat >"$agent_home/.config/coding-sandbox/environment.sh" <<'ENVIRONMENT'
YAML
    printf '%s\n' "$environment_exports" | sed 's/^/    /'
    cat <<'YAML'
    # uv installs tool entrypoints here. Keep them available in every agent
    # shell and startup command without requiring `uv tool update-shell`.
    export PATH="$HOME/.local/bin:$PATH"
    ENVIRONMENT
    cat >"$agent_home/.bash_profile" <<'BASH_PROFILE'
    if [[ -r "$HOME/.bashrc" ]]; then
      source "$HOME/.bashrc"
    fi
    source "$HOME/.config/coding-sandbox/environment.sh"
    BASH_PROFILE
    cp -a /mnt/sandbox-profile/. "$agent_home/.local/share/coding-sandbox/profile/"
    # The source is a read-only Nix-store mount. Nix writes the initial lock
    # file beside the guest's private copy, never into that source.
    chown -R agent:agent "$agent_home/.local" "$agent_home/.config" "$agent_home/.bash_profile"
    chmod 0600 "$agent_home/.config/coding-sandbox/environment.sh" "$agent_home/.bash_profile"
    chmod -R u+w "$agent_home/.local/share/coding-sandbox/profile"
YAML
    cat <<YAML
    cat >"\$state_dir/profile.json" <<'PROFILE_STATE'
    $profile_state
    PROFILE_STATE
    cat >"\$agent_home/.local/share/coding-sandbox/profile/sandbox-profile.nix" <<'PROFILE_MODULE'
    { ... }: {
      imports = [
YAML
    jq -r '.profile.modules[] | "        (builtins.toPath \(.guest_path | @json))"' <<<"$policy_json"
    cat <<'YAML'
      ];
    }
    PROFILE_MODULE
    # The guest flake imports exactly these catalog names; it reads nothing
    # else from the policy.
    jq -c '[.profile.bundles // [] | .[].name]' "$state_dir/profile.json" \
      >"$agent_home/.local/share/coding-sandbox/profile/sandbox-bundles.json"
YAML
    # shellcheck disable=SC2016
    printf '    cat >"$agent_home/.local/share/coding-sandbox/profile/sandbox-omnigent.json" <<\x27SANDBOX_OMNIGENT\x27\n'
    printf '    %s\n' "$omnigent_module_data"
    cat <<'YAML'
    SANDBOX_OMNIGENT
    chown agent:agent "$state_dir/profile.json" \
      "$agent_home/.local/share/coding-sandbox/profile/sandbox-profile.nix" \
      "$agent_home/.local/share/coding-sandbox/profile/sandbox-bundles.json" \
      "$agent_home/.local/share/coding-sandbox/profile/sandbox-omnigent.json"

    verify_source() {
      local guest_path="$1" expected_digest="$2" actual_digest
      actual_digest="sha256:$(sha256sum "$guest_path" | awk '{ print $1 }')"
      test "$actual_digest" = "$expected_digest"
    }

    module_count=$(jq '.profile.modules | length' "$state_dir/profile.json")
    for ((module_index = 0; module_index < module_count; module_index++)); do
      verify_source \
        "$(jq -r ".profile.modules[$module_index].guest_path" "$state_dir/profile.json")" \
        "$(jq -r ".profile.modules[$module_index].digest" "$state_dir/profile.json")"
    done
YAML
    if [[ "$use_proxy" == true ]]; then
      cat <<'YAML'
    proxy_environment=(
      http_proxy=http://127.0.0.1:3128 https_proxy=http://127.0.0.1:3128
      HTTP_PROXY=http://127.0.0.1:3128 HTTPS_PROXY=http://127.0.0.1:3128 ALL_PROXY=http://127.0.0.1:3128
    )
YAML
    else
      cat <<'YAML'
    proxy_environment=()
YAML
    fi
    if guest_seed_planned; then
      cat <<'YAML'
    # The host exported the selected bundles' closures before first boot
    # (seed_guest_packages). Import them as root, the store's trusted user:
    # the host built them unsigned and is already the guest's trust root,
    # since it supplies the profile flake. Anything not imported is still
    # substituted or built by the switch below. Nix creates its own
    # subdirectories when it opens a file:// cache, even to read it, so
    # import from a private local copy rather than the read-only mount.
    if test -s /mnt/sandbox-seed/store-paths; then
      mapfile -t seed_paths </mnt/sandbox-seed/store-paths
      seed_cache=$(mktemp -d /var/tmp/coding-sandbox-seed.XXXXXX)
      if ! { cp -a /mnt/sandbox-seed/. "$seed_cache/" &&
        /nix/var/nix/profiles/default/bin/nix --extra-experimental-features nix-command \
          copy --no-check-sigs --from "file://$seed_cache" "${seed_paths[@]}"; } \
        >"$state_dir/seed.log" 2>&1; then
        echo 'guest package seed import failed; the profile switch builds them instead' >>"$state_dir/seed.log"
      fi
      rm -rf "$seed_cache"
      chown agent:agent "$state_dir/seed.log"
    fi
YAML
    fi
    cat <<'YAML'
    runuser -u agent -- env HOME="$agent_home" "${proxy_environment[@]}" bash -lc '
      source /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
      profile="$HOME/.local/share/coding-sandbox/profile"
      nix run "$profile#home-manager" -- switch --impure --flake "$profile#agent"
    ' >"$state_dir/home-manager.log" 2>&1
    chown agent:agent "$state_dir/home-manager.log"

    # Each selected bundle must have realized the exact store paths the host
    # displayed in `sandbox plan`; a guest that resolved different bytes fails
    # provisioning instead of silently running them.
    bundle_closure=$(runuser -u agent -- env HOME="$agent_home" bash -lc '
      source /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh
      nix-store --query --requisites "$HOME/.local/state/nix/profiles/home-manager"
    ')
    while IFS= read -r bundle_path; do
      [[ -n "$bundle_path" ]] || continue
      if ! grep -Fxq "$bundle_path" <<<"$bundle_closure"; then
        printf 'bundle store path missing from the agent profile: %s\n' "$bundle_path" |
          tee -a "$state_dir/home-manager.log" >&2
        exit 1
      fi
    done < <(jq -r '.profile.bundles // [] | .[].packages[].path' "$state_dir/profile.json")

    startup_count=$(jq '.startup | length' "$state_dir/profile.json")
    agent_profile_path="$agent_home/.nix-profile/bin:$PATH"
    for ((startup_index = 0; startup_index < startup_count; startup_index++)); do
      startup_name=$(jq -r ".startup[$startup_index].name" "$state_dir/profile.json")
      startup_path=$(jq -r ".startup[$startup_index].guest_path" "$state_dir/profile.json")
      startup_digest=$(jq -r ".startup[$startup_index].digest" "$state_dir/profile.json")
      startup_log="$state_dir/startup-$startup_name.log"
      verify_source "$startup_path" "$startup_digest"
      mapfile -d '' -t startup_args < <(jq -j ".startup[$startup_index].args[] | ., \"\\u0000\"" "$state_dir/profile.json")
      if ! runuser -u agent -- env HOME="$agent_home" PATH="$agent_profile_path" "${proxy_environment[@]}" \
        bash -c 'source "$HOME/.config/coding-sandbox/environment.sh"; exec bash "$@"' \
        sandbox-startup "$startup_path" "${startup_args[@]}" >"$startup_log" 2>&1; then
        chown agent:agent "$startup_log"
        printf '%s\n' "$startup_name" >"$state_dir/failed-startup"
        chown agent:agent "$state_dir/failed-startup"
        exit 1
      fi
      chown agent:agent "$startup_log"
    done
    touch "$marker"
    chown agent:agent "$marker"
YAML
  } >>"$template"
}

# The Omnigent host unit is deliberately not enabled in default.target:
# lingering starts the agent's user manager at boot, before this boot's
# persistent-store mounts, firewall reload and GitHub drop have run. Instead
# every boot ends with this script, which enables linger safely on first boot
# and starts the identity-checked unit once all provisioning is complete.
append_omnigent_start_provision() {
  omnigent_declared || return 0
  cat >>"$template" <<'YAML'
- mode: system
  script: |
    #!/bin/bash
    set -euxo pipefail
    test -e /home/agent/.local/state/coding-sandbox/profile-ready
    if ! loginctl show-user agent -p Linger --value 2>/dev/null | grep -Fxq yes; then
      loginctl enable-linger agent
    fi
    uid=$(id -u agent)
    for _ in $(seq 1 50); do
      if test -S "/run/user/$uid/bus"; then
        break
      fi
      systemctl start "user@$uid.service" || true
      sleep 0.2
    done
    test -S "/run/user/$uid/bus"
    runuser -u agent -- env XDG_RUNTIME_DIR="/run/user/$uid" \
      DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
      systemctl --user daemon-reload
    # A missing or unverified login makes ExecStartPre fail closed; the unit's
    # Restart=on-failure retries every 10s after the user logs in.
    runuser -u agent -- env XDG_RUNTIME_DIR="/run/user/$uid" \
      DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" \
      systemctl --user start omnigent-host.service || true
YAML
}

append_github_drop_provision() {
  [[ $(jq -r '.drop_github_after_provision // false' <<<"$policy_json") == true ]] || return 0
  local runtime_policy domains hosts strict_v4 strict_v6
  runtime_policy=$(jq -c '.post_provision' <<<"$policy_json")
  domains=$(jq -r '.strict_domains[].name' <<<"$runtime_policy" | sed 's/^/    /')
  hosts=$(jq -r '.strict_domains[] | .name as $name | .addresses[] | "\(.) \($name)"' <<<"$runtime_policy" | sed 's/^/    /')
  strict_v4=$(policy_nft_set strict_v4 "$runtime_policy")
  strict_v6=$(policy_nft_set strict_v6 "$runtime_policy")
  cat >>"$template" <<YAML
- mode: system
  script: |
    #!/bin/bash
    set -euxo pipefail
    rm -f /run/coding-sandbox-github-dropped
    test -e /home/agent/.local/state/coding-sandbox/profile-ready
    # Stop the proxy to close bootstrap tunnels and its cached connections.
    # A failed update leaves it stopped and shell/exec blocked by the marker.
    systemctl stop squid
    cat >/etc/squid/coding-sandbox.domains <<'DOMAINS'
$domains
    DOMAINS
    cat >/etc/squid/coding-sandbox.hosts <<'HOSTS'
$hosts
    HOSTS
    if test -z "\$(ip -6 addr show scope global)"; then
      sed -i '/:/d' /etc/squid/coding-sandbox.hosts
    fi
    sed -i '/^  set strict_v4 {\$/,/^  }\$/c\\
      set strict_v4 {\\
        type ipv4_addr\\
        flags interval\\
        $strict_v4\\
      }' /etc/nftables.conf
    sed -i '/^  set strict_v6 {\$/,/^  }\$/c\\
      set strict_v6 {\\
        type ipv6_addr\\
        flags interval\\
        $strict_v6\\
      }' /etc/nftables.conf
    squid -k parse
    # nft applies the file as one transaction; restarting the unit can flush
    # the firewall between its stop and start commands.
    nft -f /etc/nftables.conf
    systemctl start squid
    touch /run/coding-sandbox-github-dropped
YAML
}

append_protected_provision() {
  local mode="$1" packages strict_domains strict_hosts granted_v4 granted_v6 strict_v4 strict_v6 ssh_v4 ssh_v6 use_proxy=false
  granted_v4=$(policy_nft_set grants_v4)
  granted_v6=$(policy_nft_set grants_v6)
  ssh_v4=$(policy_nft_set ssh_endpoints_v4)
  ssh_v6=$(policy_nft_set ssh_endpoints_v6)
  strict_v4=$(policy_nft_set strict_v4)
  strict_v6=$(policy_nft_set strict_v6)
  packages='ca-certificates curl git jq nftables unzip'
  if [[ "$mode" == restricted ]]; then
    packages+=' squid'
    strict_domains=$(jq -r '.strict_domains | map(.name) | join(" ")' <<<"$policy_json")
    # Squid must use the exact addresses reviewed into strict_v4/strict_v6,
    # rather than independently selecting another address from a CDN-backed
    # name.  Otherwise nftables correctly drops that unreviewed connection.
    # Each line carries its own YAML block indentation, so the template below
    # places this variable at column 0. An extra indent on the first line
    # survives into the guest file, where Squid rejects it ("Bad IP address")
    # and silently leaves the first bootstrap domain unpinned.
    strict_hosts=$(jq -r '.strict_domains[] | .name as $name | .addresses[] | "\(.) \($name)"' <<<"$policy_json" | sed 's/^/    /')
    use_proxy=true
  else
    strict_domains=''
    strict_hosts=''
  fi

  cat >>"$template" <<YAML
provision:
- mode: system
  script: |
    #!/bin/bash
    set -euxo pipefail
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y $packages

    # Lima is the privileged transport/bootstrap account. Untrusted commands
    # run only as agent, which has no sudo or administrative group membership.
    if ! id -u agent >/dev/null 2>&1; then
      useradd --create-home --user-group --shell /bin/bash $agent_uid_flag agent
    fi
    gpasswd -d agent sudo 2>/dev/null || true
    ! id -nG agent | tr ' ' '\n' | grep -Fxq sudo
    install -d -m 0700 -o lima -g lima /home/lima
    install -d -m 0700 -o agent -g agent /home/agent

    # Bootstrap is trusted launcher code; no worktree command has run and no
    # host credential is mounted. The firewall below is active before the
    # guest profile or any sandbox command is realized.
    if ! test -x /nix/var/nix/profiles/default/bin/nix; then
      curl --proto '=https' --tlsv1.2 -fsSL https://install.determinate.systems/nix \\
        | sh -s -- install --no-confirm
    fi

YAML
  append_persistent_nix_store_provision
  cat >>"$template" <<YAML

    # Lima's NAT supplies the default route and the resolver. Under VZ the
    # gateway is both; QEMU's user-mode network answers DNS on a separate
    # on-link address (192.168.5.3 beside the 192.168.5.2 gateway). Permit
    # exactly the IPv4 resolvers DHCP handed the default-route link, refuse
    # one reached through a router, and fall back to the gateway only when
    # the link reports none. That is never a private-subnet exception.
    gateway="\$(ip -4 route show default | awk '/default/ { print \$3; exit }')"
    default_link="\$(ip -4 route show default | awk '/default/ { print \$5; exit }')"
    test -n "\$gateway"
    test -n "\$default_link"
    resolvers=()
    for resolver in \$(resolvectl dns "\$default_link" 2>/dev/null | sed 's/^[^:]*://'); do
      [[ \$resolver =~ ^[0-9]+(\\.[0-9]+){3}\$ ]] || continue
      resolver_route="\$(ip -4 route get "\$resolver")"
      if [[ \$resolver_route == *" via "* || \$resolver_route != *" dev \$default_link "* ]]; then
        echo "resolver \$resolver is not on-link via \$default_link: \$resolver_route" >&2
        exit 1
      fi
      resolvers+=("\$resolver")
    done
    if test "\${#resolvers[@]}" -eq 0; then
      resolvers=("\$gateway")
    fi
    resolver_set="\$(IFS=,; printf '%s' "\${resolvers[*]}")"
    install -d /etc/coding-sandbox
    rm -f /run/coding-sandbox-github-dropped
    cat >/etc/coding-sandbox/policy.json <<'POLICY'
    $policy_json
    POLICY
YAML

  if [[ "$mode" == restricted ]]; then
    cat >>"$template" <<YAML
    # Squid checks exact requested names; nftables below additionally confines
    # its connections to this inspectable, plan-time address set.  Squid's
    # hosts_file prevents a separate CDN DNS answer from escaping that set.
    cat >/etc/squid/coding-sandbox.hosts <<HOSTS
$strict_hosts
    HOSTS
    # A guest with no global IPv6 address cannot use a pinned IPv6 answer.
    # QEMU's user-mode network advertises an IPv6 default route but only a
    # site-local fec0::/64 address, and Squid 7 returns 503 after that first
    # IPv6 failure instead of trying the pinned IPv4 answer. Pin IPv4 only
    # there; nftables still holds exactly the reviewed address sets.
    if test -z "\$(ip -6 addr show scope global)"; then
      sed -i '/:/d' /etc/squid/coding-sandbox.hosts
    fi
    cat >/etc/squid/squid.conf <<SQUID
    dns_nameservers \${resolvers[*]}
    hosts_file /etc/squid/coding-sandbox.hosts
    http_port 127.0.0.1:3128
    acl allowed_domains dstdomain "/etc/squid/coding-sandbox.domains"
    http_access allow allowed_domains
    http_access deny all
    cache deny all
    forwarded_for delete
    via off
    SQUID
    printf '%s\n' $strict_domains >/etc/squid/coding-sandbox.domains
    squid -k parse
    systemctl restart squid

    install -d /etc/systemd/system/nix-daemon.service.d
    cat >/etc/systemd/system/nix-daemon.service.d/coding-sandbox-proxy.conf <<'PROXY'
    [Service]
    Environment="http_proxy=http://127.0.0.1:3128"
    Environment="https_proxy=http://127.0.0.1:3128"
    Environment="HTTP_PROXY=http://127.0.0.1:3128"
    Environment="HTTPS_PROXY=http://127.0.0.1:3128"
    Environment="ALL_PROXY=http://127.0.0.1:3128"
    PROXY
    systemctl daemon-reload
    systemctl restart nix-daemon.service

    cat >/etc/profile.d/coding-sandbox-proxy.sh <<'PROXY'
    export HTTP_PROXY=http://127.0.0.1:3128
    export HTTPS_PROXY=http://127.0.0.1:3128
    export ALL_PROXY=http://127.0.0.1:3128
    export NO_PROXY=127.0.0.1,localhost
    PROXY
YAML
  fi

  cat >>"$template" <<YAML
    cat >/etc/nftables.conf <<NFT
    flush ruleset
    table inet coding_sandbox {
      set protected_v4 {
        type ipv4_addr
        flags interval
        elements = { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 }
      }
      set protected_v6 {
        type ipv6_addr
        flags interval
        # fec0::/10 is the deprecated site-local range. QEMU's user-mode
        # network uses fec0::/64, and its fec0::2 gateway reaches the host's
        # own loopback, so it is a host-side destination like 192.168.5.2.
        elements = { fc00::/7, fec0::/10, fe80::/10 }
      }
      set granted_v4 {
        type ipv4_addr
        flags interval
        $granted_v4
      }
      set granted_v6 {
        type ipv6_addr
        flags interval
        $granted_v6
      }
      # [ssh] grants: one exact address and TCP port per target.
      set ssh_v4 {
        type ipv4_addr . inet_service
        $ssh_v4
      }
      set ssh_v6 {
        type ipv6_addr . inet_service
        $ssh_v6
      }
      set strict_v4 {
        type ipv4_addr
        flags interval
        $strict_v4
      }
      set strict_v6 {
        type ipv6_addr
        flags interval
        $strict_v6
      }
      chain output {
        type filter hook output priority filter; policy drop;
        oifname "lo" accept
        # Replies to a connection initiated by Lima (notably its SSH
        # transport) must remain possible after a VM restart.  This precedes
        # the protected-destination drop because the peer is on Lima's
        # private NAT subnet; it never authorizes a new guest connection.
        ct state established,related accept
        # Lima infrastructure only: DHCP, and DNS to the discovered NAT
        # resolver(s). It is not a general private-gateway exception.
        ip daddr 255.255.255.255 udp sport 68 udp dport 67 accept
        ip daddr { \$resolver_set } udp dport 53 accept
        ip daddr { \$resolver_set } tcp dport 53 accept
        # Permit only IPv6 neighbour discovery / DHCPv6 control messages, then
        # deny all IPv6 multicast and link-local application traffic below.
        ip6 daddr ff02::/16 icmpv6 type { nd-router-solicit, nd-neighbor-solicit, nd-neighbor-advert } accept
        ip6 daddr ff02::1:2 udp sport 546 udp dport 547 accept
        ip daddr @granted_v4 accept
        ip6 daddr @granted_v6 accept
        ip daddr . tcp dport @ssh_v4 accept
        ip6 daddr . tcp dport @ssh_v6 accept
        ip daddr @protected_v4 drop
        ip6 daddr @protected_v6 drop
        ip daddr 224.0.0.0/4 drop
        ip daddr 255.255.255.255 drop
        ip6 daddr ff00::/8 drop
YAML
  if [[ "$mode" == restricted ]]; then
    cat >>"$template" <<'YAML'
        meta skuid "proxy" ip daddr @strict_v4 accept
        meta skuid "proxy" ip6 daddr @strict_v6 accept
        ct state established,related accept
YAML
  else
    cat >>"$template" <<'YAML'
        accept
YAML
  fi
  cat >>"$template" <<'YAML'
      }
    }
    NFT
    systemctl enable --now nftables
YAML
  append_profile_provision "$use_proxy"
  append_github_drop_provision
}

append_public_provision() {
  append_protected_provision public
}

append_restricted_provision() {
  append_protected_provision restricted
}

append_open_provision() {
  {
    cat <<'YAML'
provision:
- mode: system
  script: |
    #!/bin/bash
    set -euxo pipefail
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y ca-certificates curl git jq unzip
    if ! id -u agent >/dev/null 2>&1; then
YAML
    printf '%s\n' "      useradd --create-home --user-group --shell /bin/bash $agent_uid_flag agent"
    cat <<'YAML'
    fi
    gpasswd -d agent sudo 2>/dev/null || true
    ! id -nG agent | tr ' ' '\n' | grep -Fxq sudo
    install -d -m 0700 -o lima -g lima /home/lima
    install -d -m 0700 -o agent -g agent /home/agent
    if ! test -x /nix/var/nix/profiles/default/bin/nix; then
      curl --proto '=https' --tlsv1.2 -fsSL https://install.determinate.systems/nix \
        | sh -s -- install --no-confirm
    fi
YAML
  } >>"$template"
  append_persistent_nix_store_provision
  append_profile_provision false
}

# Guest uids are guest-local, so reusing the host's uid for agent grants it
# nothing on the host. Under VZ, virtiofs already makes shared files writable
# by the accessing guest account and both accounts keep Lima's defaults.
lima_transport_uid=64000
agent_uid_option() {
  local host_uid
  [[ "$SANDBOX_VM_TYPE" == qemu ]] || return 0
  host_uid=$(id -u)
  [[ "$host_uid" != 0 && "$host_uid" != "$lima_transport_uid" ]] ||
    die "cannot map host uid $host_uid onto the guest agent account"
  printf -- '--uid %s' "$host_uid"
}

make_template() {
  ensure_omnigent_identity
  # Interpolated into the provision scripts; never a substitution over the
  # rendered template, which also embeds project-owned policy data.
  agent_uid_flag=$(agent_uid_option)
  template=$(mktemp "${TMPDIR:-/tmp}/coding-sandbox.XXXXXX.yaml")
  append_common_template
  case "$network_mode" in
    public) append_public_provision ;;
    restricted) append_restricted_provision ;;
    open) append_open_provision ;;
  esac
  append_omnigent_start_provision
}

show_template() {
  make_template
  trap 'rm -f "$template"' EXIT
  cat "$template"
}

validate_template() {
  check_host
  make_template
  trap 'rm -f "$template"' EXIT
  limactl validate "$template"
  show_callbacks
  note 'template is valid. Next gate: inspect with sandbox plan, then sandbox start.'
}

confirm_start() {
  local response='' confirmation
  case "$network_mode" in
    public)
      confirmation='START PUBLIC'
      cat <<'EOF'

Network mode: public
Public internet is allowed. LAN, tailnet, host-side, and other protected
destinations are blocked at the IP layer except for the grants listed above.
EOF
      ;;
    restricted)
      confirmation='START RESTRICTED'
      cat <<'EOF'

Network mode: restricted
Only the listed exact public domains and internal grants are reachable.
All other public and protected destinations are blocked.
EOF
      ;;
    open)
      confirmation='OPEN NETWORK'
      cat <<'EOF'

WARNING: Network mode: open
This VM may reach public internet, LAN, tailnet, host-side services, and other
internal targets reachable from this host. No lateral network boundary applies.
EOF
      ;;
  esac

  cat <<'EOF'

The selected Home Manager modules activate as the unprivileged agent account.
After activation, every selected startup script executes as that same account.
EOF

  if github_grant_declared; then
    confirmation+=' WITH GITHUB'
    printf '\nGitHub credential: every shell/exec session receives a fresh one-hour token for\n%s with %s.\nCode in the guest can read and copy that token until it expires.\n' \
      "$(jq -r '.github.repository' <<<"$policy_json")" "$(github_grant_permissions)"
  fi
  if secrets_declared; then
    if github_grant_declared; then
      confirmation+=' AND SECRETS'
    else
      confirmation+=' WITH SECRETS'
    fi
    printf '\nSession secrets: every shell/exec session receives %s.\nCode in the guest can read and copy them; rotate a secret to revoke it.\n' \
      "$(session_secret_summary)"
  fi
  if ssh_grants_declared; then
    if github_grant_declared || secrets_declared; then
      confirmation+=' AND SSH'
    else
      confirmation+=' WITH SSH'
    fi
    printf '\nSSH observation: every shell/exec session receives a one-hour certificate for\n%s (read-only status and bounded logs of published units).\nCode in the guest can copy it; the target accepts it only until it expires.\n' \
      "$(ssh_grant_summary)"
  fi
  if omnigent_declared; then
    if github_grant_declared || secrets_declared || ssh_grants_declared; then
      confirmation+=' AND OMNIGENT'
    else
      confirmation+=' WITH OMNIGENT'
    fi
    printf '\nOmnigent host: after you log in, this VM runs agent sessions for\n%s as %s. Any code in the guest can read\nthat login and the per-session runner tokens, and act as %s on that\nserver, including starting sessions on every other host %s owns.\nLog in only as a sandbox-only account. Never use your main account.\nApprove the login from a private window signed in as %s.\n' \
      "$(omnigent_server_url)" "$(omnigent_account)" "$(omnigent_account)" \
      "$(omnigent_account)" "$(omnigent_account)"
  fi

  show_previous_policy_changes

  "$assume_yes" && return
  printf 'Type %s to create this VM: ' "$confirmation"
  read -r response
  [[ "$response" == "$confirmation" ]] || die 'not started'
}

# The compared part of a policy. Guest pins and bundle store paths follow the
# workstation's flake.lock; a VM keeps what it was built from. Bundle names
# and source digests stay in the contract. A secret's domain coverage is a
# render-time DNS observation, not policy.
policy_contract='
  del(.strict_domains, .strict_v4, .strict_v6, .post_provision, .guest_pins)
  | if .profile.bundles then .profile.bundles |= map(del(.packages)) else . end
  | if .secrets then .secrets |= map({ name, env }) else . end
  | if .ssh then .ssh |= map({ name, address, port, host_key, account, principal, capability }) else . end
  | if .omnigent then .omnigent |= { server_url, account, harnesses } else . end'

# policy_contract_diff OLD NEW: one line per changed leaf of the compared
# contract, "+ path: value", "- path: value" or "~ path: old -> new". An
# entry in a list of tables is addressed by its identity (name, mount point
# or guest path) rather than its position, so inserting one reads as one
# addition. Lists of scalars compare as sets, so an added CIDR reads as one
# "+" line; a pure reorder, which the exact comparison still refuses, reads
# as "~".
policy_contract_diff() {
  jq -nr --argjson old "$1" --argjson new "$2" "
    def contract: $policy_contract;"'
    def show: if type == "string" then . else tojson end;
    def scalars: type != "object" and type != "array";
    def flat(path):
      if type == "object" and length > 0 then
        to_entries[] | .key as $key | .value | flat(if path == "" then $key else "\(path).\($key)" end)
      elif type == "array" and any(.[]; scalars | not) then
        to_entries[] | .key as $index | .value
        | ((objects | .name // .mount_point // .guest_path) // $index) as $id
        | flat("\(path)[\($id)]")
      else {key: path, value: .} end;
    def leaves: [flat("")] | from_entries;
    ($old | contract | leaves) as $o | ($new | contract | leaves) as $n
    | (($o | keys) + ($n | keys) | unique)[] as $key
    | ($o | has($key)) as $had | ($n | has($key)) as $has
    | if $had and $has and $o[$key] == $n[$key] then empty
      elif $had and $has and ($o[$key] | type) == "array" and ($n[$key] | type) == "array" then
        [($n[$key] - $o[$key])[] | "  + \($key): \(show)"]
        + [($o[$key] - $n[$key])[] | "  - \($key): \(show)"]
        | if length > 0 then .[]
          else "  ~ \($key): \($o[$key] | show) -> \($n[$key] | show)" end
      elif $had and $has then "  ~ \($key): \($o[$key] | show) -> \($n[$key] | show)"
      elif $has then "  + \($key): \($n[$key] | show)"
      else "  - \($key): \($o[$key] | show)" end'
}

# Before creating a VM, show what changed since this project's previous VM
# for the same network mode, so a grant edited into .sandbox.toml (by the
# guest itself, perhaps) is visible at the confirmation that adopts it.
show_previous_policy_changes() {
  local previous changes
  [[ -r "$previous_policy_record" ]] || return 0
  limactl list --format '{{.Name}}' 2>/dev/null | grep -Fxq "$instance" && return 0
  previous=$(jq -ce '.policy' "$previous_policy_record" 2>/dev/null) || return 0
  changes=$(policy_contract_diff "$previous" "$policy_json")
  if [[ -z "$changes" ]]; then
    printf '\nPolicy unchanged since the previous VM for this project.\n'
  else
    printf '\nPolicy changes since the previous VM for this project:\n%s\n' "$changes"
  fi
}

policy_matches_instance() {
  local recorded current_contract recorded_contract
  [[ -r "$policy_record" ]] || die \
    "existing $instance has no recorded policy; destroy it before using this network-policy version"
  recorded=$(jq -ce '.policy' "$policy_record") ||
    die "cannot read recorded policy for $instance; destroy it before continuing"
  # The strict bootstrap names are pinned into the VM at creation.  Public
  # CDN answers may legitimately rotate afterwards, so compare the policy
  # contract without those derived addresses and retain the recorded policy
  # for all actions and plan output against this existing VM.  Internal grants
  # remain in the compared contract and still require recreation on change.
  current_contract=$(jq -cS "$policy_contract" <<<"$policy_json")
  recorded_contract=$(jq -cS "$policy_contract" <<<"$recorded")
  if [[ "$recorded_contract" != "$current_contract" ]]; then
    printf 'sandbox: effective policy changed for %s:\n%s\n' \
      "$instance" "$(policy_contract_diff "$recorded" "$policy_json")" >&2
    die 'inspect sandbox plan, then destroy and recreate the VM'
  fi
  policy_json="$recorded"
}

record_policy() {
  local record_dir temporary
  record_dir=$(dirname "$policy_record")
  mkdir -p "$record_dir"
  temporary=$(mktemp "$record_dir/.policy.XXXXXX")
  jq -cn --arg instance "$instance" --argjson policy "$policy_json" \
    '{ instance: $instance, policy: $policy }' >"$temporary"
  mv "$temporary" "$policy_record"
  rm -f "$previous_policy_record"
}

persistent_disk_exists() {
  limactl disk list 2>/dev/null | awk -v disk="$nix_store_disk" '$1 == disk { found = 1 } END { exit !found }'
}

ensure_persistent_disk() {
  [[ "$nix_store_mode" == persistent ]] || return 0
  if persistent_disk_exists; then
    return
  fi
  note "creating persistent 50 GiB Nix cache disk $nix_store_disk"
  limactl disk create --size 50GiB --format qcow2 --yes "$nix_store_disk"
}

cache_status() {
  check_host
  case "$nix_store_mode" in
    instance)
      if persistent_disk_exists; then
        printf '%s\n' "Nix cache: persistent disk $nix_store_disk retained from an earlier persistent setting."
        cat <<'EOF'

The current storage.nix_store setting is instance, but this project still has
an older persistent cache disk. It can be purged after the VM is destroyed.
EOF
      else
        cat <<'EOF'
Nix cache: instance-local

It remains warm while this VM is stopped, then is deleted with the VM. There
is no separately persistent Lima disk for this project.
EOF
      fi
      ;;
    persistent)
      if persistent_disk_exists; then
        limactl disk list | awk -v disk="$nix_store_disk" '$1 == disk { print "Nix cache: persistent " $0; found = 1 } END { exit !found }'
        printf '%s\n' "It is isolated to $instance and survives sandbox destroy."
      else
        printf '%s\n' "Nix cache: persistent mode selected; disk $nix_store_disk has not been created yet."
      fi
      ;;
  esac
}

cache_purge() {
  check_host
  if limactl list --format '{{.Name}}' | grep -Fxq "$instance"; then
    die "destroy $instance before purging its persistent cache disk"
  fi
  if ! persistent_disk_exists; then
    if [[ "$nix_store_mode" == instance ]]; then
      die 'storage.nix_store is instance and no retained persistent cache disk exists'
    fi
    note "persistent cache disk $nix_store_disk does not exist"
    return
  fi
  if ! "$assume_yes"; then
    local response
    printf 'Type purge cache %s to delete this persistent Nix cache: ' "$nix_store_disk"
    read -r response
    [[ "$response" == "purge cache $nix_store_disk" ]] || die 'cache not purged'
  fi
  limactl disk delete "$nix_store_disk"
  note "deleted persistent Nix cache disk $nix_store_disk"
}

cache_command() {
  local action="${1:-}"
  case "$action" in
    status | purge)
      shift
      ;;
    *)
      die 'sandbox cache needs status or purge'
      ;;
  esac
  parse_target "$@"
  ((${#command[@]} == 0)) || die "sandbox cache $action does not accept a guest command"
  case "$action" in
    status) cache_status ;;
    purge) cache_purge ;;
  esac
}

# The VM's Lima configuration mounts this store path for its whole life, and
# a flake.lock bump moves the current one. Root it so garbage collection
# cannot remove a mount an existing VM still needs.
root_guest_profile() {
  nix-store --add-root "$guest_profile_root" --realise "$SANDBOX_GUEST_PROFILE" >/dev/null
}

# The unprivileged agent cannot attest that both root-owned network configs
# were narrowed. Provisioning writes this marker only after both loads succeed.
# /run clears it each boot so a concurrent session cannot trust a prior boot.
check_network_narrowed() {
  [[ $(jq -r '.drop_github_after_provision // false' <<<"$policy_json") == true ]] || return 0
  limactl shell --workdir "$transport_workdir" "$instance" \
    sudo test -e /run/coding-sandbox-github-dropped ||
    die "$instance has not completed the post-provision GitHub network restriction; inspect sandbox status before continuing"
}

# Lima reports an instance ready even when a provision script failed, so
# confirm the guest profile and every startup entry completed.
check_provisioned() {
  local state_dir=/home/agent/.local/state/coding-sandbox state failed
  # One probe that always prints, so a transport failure is not mistaken for
  # an unprovisioned guest.
  state=$(limactl shell --workdir "$transport_workdir" "$instance" \
    sudo sh -c "if test -e '$state_dir/profile-ready'; then echo ready; else echo pending; fi") ||
    die "cannot inspect $instance; check it with sandbox status before changing it"
  if [[ "$state" == ready ]]; then
    check_network_narrowed
    return
  fi
  [[ "$state" == pending ]] || die "cannot inspect provisioning state for $instance"
  failed=$(limactl shell --workdir "$transport_workdir" "$instance" \
    sudo cat "$state_dir/failed-startup" 2>/dev/null || true)
  if [[ -n "$failed" ]]; then
    printf 'sandbox: startup entry %s failed; last lines of startup-%s.log:\n' "$failed" "$failed" >&2
    limactl shell --workdir "$transport_workdir" "$instance" \
      sudo tail -n 20 "$state_dir/startup-$failed.log" >&2 || true
  else
    printf '%s\n' 'sandbox: guest profile activation did not complete; last lines of home-manager.log:' >&2
    limactl shell --workdir "$transport_workdir" "$instance" \
      sudo tail -n 20 "$state_dir/home-manager.log" >&2 || true
  fi
  die "$instance did not finish provisioning; fix the profile, then destroy and recreate it"
}

start() {
  check_host
  if limactl list --format '{{.Name}}' | grep -Fxq "$instance"; then
    policy_matches_instance
  fi
  show_plan
  require_omnigent_reachable
  confirm_start

  if limactl list --format '{{.Name}}' | grep -Fxq "$instance"; then
    limactl start "$instance"
    check_provisioned
    note "ready. Run: sandbox shell --network $network_mode $project"
    return
  fi
  ensure_persistent_disk
  seed_guest_packages
  make_template
  # A failed or timed-out first boot must not leave the export behind: a
  # restart of an existing VM never seeds, so nothing else would clear it.
  trap 'rm -f "$template"; clear_guest_seed' EXIT

  note "creating or starting $instance; first boot downloads Ubuntu, Nix, and the selected guest profile"
  limactl start --tty=false --name="$instance" "$template"
  clear_guest_seed
  record_policy
  root_guest_profile
  check_provisioned
  note "ready. Run: sandbox shell --network $network_mode $project"
}

instance_action() {
  local action="$1"
  shift
  check_host
  if ! limactl list --format '{{.Name}}' | grep -Fxq "$instance"; then
    die "$instance does not exist; run sandbox start first"
  fi
  policy_matches_instance
  local session_status=0
  local -a proxy_environment=()
  session_stage=''
  case "$action" in
    shell | exec)
      [[ "$action" == shell ]] || ((${#command[@]})) || die 'sandbox exec needs a command after --'
      check_network_narrowed
      # Every granted secret must be readable before anything is minted or
      # staged: the credential stream runs in a pipeline, where a failure
      # could not stop the launcher.
      local with_github=false with_secrets=false with_ssh=false
      github_grant_declared && with_github=true
      secrets_declared && with_secrets=true
      ssh_grants_declared && with_ssh=true
      if "$with_secrets"; then
        check_session_secrets
      fi
      if "$with_ssh" || "$with_github" || "$with_secrets"; then
        # Before issuing or staging, so an interrupt or failure after a key
        # exists on this host or in the guest still removes it.
        trap remove_session_stage EXIT
      fi
      if "$with_ssh"; then
        issue_ssh_certificates
      fi
      if "$with_github"; then
        mint_github_token
      fi
      if "$with_github" || "$with_secrets" || "$with_ssh"; then
        stage_session_credentials
      fi
      if "$with_github"; then
        printf 'sandbox: GitHub token for %s expires %s; re-enter through sandbox %s for a fresh one\n' \
          "$(jq -r '.github.repository' <<<"$policy_json")" "$github_token_expiry" "$action" >&2
      fi
      if "$with_secrets"; then
        printf 'sandbox: session secrets: %s\n' "$(session_secret_summary)" >&2
      fi
      if "$with_ssh"; then
        printf '%s' "$ssh_issued" >&2
        printf 'sandbox: try "ssh %s units"; re-enter through sandbox %s for a fresh certificate\n' \
          "$(jq -r '.ssh[0].name' <<<"$policy_json")" "$action" >&2
      fi
      ;;
  esac
  case "$action" in
    shell)
      # /etc/profile.d supplies the loopback proxy for the normal interactive
      # path in restricted mode.  Use a login shell explicitly: Lima's raw SSH
      # shell need not source the system profile. Lima is only the transport
      # account; the interactive agent process has no administrative privilege.
      # The command below is evaluated by the guest shell, not this launcher.
      # shellcheck disable=SC2016
      limactl shell --workdir "$transport_workdir" "$instance" sudo -H -u agent -- \
        bash -c "$session_prelude"'cd "$1"; exec bash --login' \
        sandbox-agent-shell "$guest_workdir" "$session_stage" || session_status=$?
      ;;
    exec)
      if [[ "$network_mode" == restricted ]]; then
        # Unlike an interactive login shell, an arbitrary command never reads
        # /etc/profile.d.  Inject only the guest-local proxy endpoints, never
        # a host proxy, so `sandbox exec -- curl …` has the documented
        # allowlisted path while direct connections stay default-drop.
        proxy_environment=(
          HTTP_PROXY=http://127.0.0.1:3128
          HTTPS_PROXY=http://127.0.0.1:3128
          ALL_PROXY=http://127.0.0.1:3128
          NO_PROXY="127.0.0.1,localhost"
          http_proxy=http://127.0.0.1:3128
          https_proxy=http://127.0.0.1:3128
        )
      fi
      # A command is not a login shell, so nothing reads /etc/profile, whose
      # profile.d puts Nix and the agent profile (the base tools and every
      # bundle command) on PATH. Source it first, then the project
      # environment, in the order `sandbox shell`'s login shell does. Its
      # path is an argument ($3) rather than literal text so the launcher
      # tests' limactl stand-in can redirect it away from the test host's
      # own profile.
      # The command below is evaluated by the guest shell, not this launcher.
      # shellcheck disable=SC2016
      limactl shell --workdir "$transport_workdir" "$instance" sudo -H -u agent -- env \
        "${proxy_environment[@]}" \
        bash -c 'if [[ -r "$3" ]]; then source "$3"; fi; source "$HOME/.config/coding-sandbox/environment.sh"'"$session_prelude"'cd "$1"; shift 3; exec "$@"' \
        sandbox-agent-exec "$guest_workdir" "$session_stage" /etc/profile "${command[@]}" || session_status=$?
      ;;
    status)
      limactl list "$instance"
      ;;
    stop)
      limactl stop "$instance"
      note "stopped. State remains until sandbox destroy."
      ;;
  esac
  # Return the guest command's status; the EXIT trap still removes a
  # staged credential that the session never consumed.
  return "$session_status"
}

destroy() {
  local instance_nix_store_mode="$nix_store_mode" recorded_policy
  local revocation_policy="$policy_json" vm_status
  revocation_failed=false
  check_host
  if ! limactl list --format '{{.Name}}' | grep -Fxq "$instance"; then
    die "$instance does not exist"
  fi
  # Destruction must use the lifecycle captured when this VM was created.  A
  # user may have changed .sandbox.toml from persistent to instance while
  # deciding to tear it down; that must not orphan a cache disk which the
  # current policy can no longer address.
  if [[ -r "$policy_record" ]]; then
    recorded_policy=$(jq -cer '.policy' "$policy_record") ||
      die "cannot read recorded policy for $instance; use sandbox delete to remove this legacy VM"
    instance_nix_store_mode=$(jq -r '.storage.nix_store // "instance"' <<<"$recorded_policy")
    revocation_policy="$recorded_policy"
  fi
  show_plan
  if ! "$assume_yes"; then
    printf '\nType destroy to delete this VM and all guest state: '
    read -r response
    [[ "$response" == destroy ]] || die 'not destroyed'
  fi
  vm_status=$(limactl list --format '{{.Status}}' "$instance")
  revoke_omnigent_login "$instance" "$revocation_policy" "$vm_status"
  if [[ "$instance_nix_store_mode" == persistent ]] && [[ "$vm_status" == Running ]]; then
    # `limactl delete --force` kills the VM immediately. Flush and stop a VM
    # with a persistent ext4 cache disk first so its Nix database and store do
    # not survive a torn write.
    note "flushing persistent Nix cache disk $nix_store_disk"
    limactl shell "$instance" sudo sync
    limactl stop "$instance"
    # The guest is already down and the disk is detached. `--force` only
    # removes Lima's stopped-instance state here, avoiding its redundant
    # second disk-unlock attempt.
    limactl delete --force "$instance"
  else
    limactl delete --force "$instance"
  fi
  # Keep the destroyed VM's policy so the next start can show what changed.
  if [[ -e "$policy_record" ]]; then
    mv -f "$policy_record" "$previous_policy_record"
  fi
  rm -f "$guest_profile_root"
  rm -rf -- "$guest_seed_dir"
  if [[ "$revocation_failed" == true ]]; then
    if [[ "$instance_nix_store_mode" == persistent ]]; then
      note "deleted, but the Omnigent login was NOT revoked. Persistent Nix cache disk $nix_store_disk was retained."
    else
      note 'deleted, but the Omnigent login was NOT revoked'
    fi
  elif [[ "$instance_nix_store_mode" == persistent ]]; then
    note "deleted VM. Persistent Nix cache disk $nix_store_disk was retained."
  else
    note 'deleted. Declared host paths and generated Git worktrees were retained.'
  fi
}

delete_instance() {
  local instance_to_delete='' response='' revocation_policy='' vm_status
  local delete_state="${XDG_STATE_HOME:-$HOME/.local/state}/coding-sandbox"
  revocation_failed=false
  assume_yes=false

  while (($#)); do
    case "$1" in
      --yes)
        assume_yes=true
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      -*)
        die "unknown option: $1"
        ;;
      *)
        [[ -z "$instance_to_delete" ]] || die 'sandbox delete accepts one instance name'
        instance_to_delete="$1"
        shift
        ;;
    esac
  done

  [[ -n "$instance_to_delete" ]] || die 'sandbox delete needs an instance name from sandbox list'
  [[ "$instance_to_delete" == coding-sandbox-* ]] || die 'sandbox delete only accepts sandbox instances'
  check_host
  if ! limactl list --format '{{.Name}}' | grep -Fxq "$instance_to_delete"; then
    die "$instance_to_delete does not exist"
  fi

  if ! "$assume_yes"; then
    printf 'Type delete %s to delete this VM and all guest state: ' "$instance_to_delete"
    read -r response
    [[ "$response" == "delete $instance_to_delete" ]] || die 'not deleted'
  fi
  if [[ -r "$delete_state/$instance_to_delete.policy.json" ]] &&
    revocation_policy=$(jq -cer '.policy' "$delete_state/$instance_to_delete.policy.json" 2>/dev/null); then
    if jq -e '.omnigent != null' <<<"$revocation_policy" >/dev/null 2>&1; then
      vm_status=$(limactl list --format '{{.Status}}' "$instance_to_delete")
      revoke_omnigent_login "$instance_to_delete" "$revocation_policy" "$vm_status"
    fi
  else
    revocation_failed=true
    printf 'WARNING: could not revoke the Omnigent login for %s: no readable policy record.\nThe grant stays valid for up to 30 days. If this VM logged in to an Omnigent server, revoke host %s by hand in that server'\''s settings.\n' \
      "$instance_to_delete" "$instance_to_delete" >&2
  fi
  limactl delete --force "$instance_to_delete"
  rm -f "$delete_state/$instance_to_delete.guest-profile"
  rm -rf -- "$delete_state/$instance_to_delete.seed"
  if [[ "$revocation_failed" == true ]]; then
    note 'deleted, but the Omnigent login was NOT revoked'
  else
    note 'deleted. No declared host path was changed.'
  fi
}

main() {
  (($#)) || {
    usage
    exit 2
  }
  subcommand="$1"
  shift

  case "$subcommand" in
    doctor)
      (($# == 0)) || die 'sandbox doctor accepts no arguments'
      doctor
      ;;
    list)
      (($# == 0)) || die 'sandbox list accepts no arguments'
      list_instances
      ;;
    cache)
      cache_command "$@"
      ;;
    delete)
      delete_instance "$@"
      ;;
    plan | template | validate | start | shell | exec | status | stop | destroy)
      case "$subcommand" in
        plan | start) policy_coverage=true ;;
      esac
      parse_target "$@"
      case "$subcommand" in
        plan)
          # For an existing VM, report the address set it actually enforces,
          # rather than a fresh CDN lookup that would only apply after
          # recreation.  A plan remains usable without Lima for a new project.
          if command -v limactl >/dev/null &&
            limactl list --format '{{.Name}}' 2>/dev/null | grep -Fxq "$instance"; then
            policy_matches_instance
          fi
          show_plan
          ;;
        template) show_template ;;
        validate) validate_template ;;
        start) start ;;
        shell | exec | status | stop) instance_action "$subcommand" ;;
        destroy) destroy ;;
      esac
      ;;
    -h | --help | help)
      usage
      ;;
    *)
      die "unknown command: $subcommand"
      ;;
  esac
}

main "$@"
