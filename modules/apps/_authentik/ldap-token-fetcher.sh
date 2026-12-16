# shellcheck shell=bash
set -uo pipefail
BOOTSTRAP_TOKEN="$(cat "$CREDENTIALS_DIRECTORY/bootstrap_token")"
HOST="http://localhost:@authentikPort@"

# Poll until the outpost exists and has a token_identifier.
# First deploy: authentik-ready fires when /-/health/ready
# returns 200, but the worker may still be loading the
# blueprint, and /api/v3 may briefly 503 while Django
# initialises. Don't `set -e` over curl — retry instead.
#
# `-m 3` is what makes that retry loop bounded. curl's
# default transfer timeout is infinite, so an authentik that
# accepts the connection and never answers would hang the
# call forever, and so the unit (`Type=oneshot` has no start
# timeout) and the switch-to-configuration it runs in. Worst
# case is ~6min: 60 × (3 + 2) for discovery plus 10 × (3 + 2)
# for the key; requests normally take ~42ms. An API consistently
# slower than 3s exhausts the loop and fails the unit; the
# outpost only `Wants` this unit, so it then starts with the
# last good env file (RuntimeDirectoryPreserve), or fails on
# a first install. Don't add `--retry`: it re-runs the
# request after each timeout, multiplying with this loop.
outpost=""
for _ in $(seq 1 60); do
  resp="$(curl -sS -m 3 \
    -H "Authorization: Bearer $BOOTSTRAP_TOKEN" \
    "$HOST/api/v3/outposts/instances/?name__iexact=ldap" \
    2>/dev/null || true)"
  outpost="$(echo "$resp" |
    jq -r '.results[]? | select(.name == "ldap") | .token_identifier' \
      2>/dev/null || true)"
  [ -n "$outpost" ] && [ "$outpost" != "null" ] && break
  sleep 2
done
if [ -z "$outpost" ] || [ "$outpost" = "null" ]; then
  echo "LDAP outpost not found after 60 attempts" >&2
  exit 1
fi

key=""
# The key request has the same `-m 3` bound as outpost discovery.
for _ in $(seq 1 10); do
  resp="$(curl -sS -m 3 \
    -H "Authorization: Bearer $BOOTSTRAP_TOKEN" \
    "$HOST/api/v3/core/tokens/$outpost/view_key/" \
    2>/dev/null || true)"
  key="$(echo "$resp" | jq -r '.key // empty' 2>/dev/null || true)"
  [ -n "$key" ] && break
  sleep 2
done
if [ -z "$key" ]; then
  echo "Empty token from view_key endpoint" >&2
  exit 1
fi

# RuntimeDirectory= creates /run/authentik-ldap-token
# with mode 0755 and owner=root. The outpost service
# runs as a DynamicUser, so we can't chown — make the
# file world-readable. Token only grants view perms on
# this outpost+provider; full secret hygiene would need
# outpost.service forking, not worth it here.
{
  printf 'AUTHENTIK_HOST=%s\n' "$HOST"
  printf 'AUTHENTIK_TOKEN=%s\n' "$key"
  printf 'AUTHENTIK_INSECURE=true\n'
  printf 'AUTHENTIK_LISTEN__LDAP=127.0.0.1:%s\n' '@ldapPort@'
} >/run/authentik-ldap-token/env
chmod 0444 /run/authentik-ldap-token/env
