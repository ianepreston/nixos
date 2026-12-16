#!/usr/bin/env bash
# `task llm:models*` for a host serving through Basalt (#1232).
#
#   scripts/llm-basalt-packs.sh <host> <ssh user> list
#   scripts/llm-basalt-packs.sh <host> <ssh user> fetch
#   scripts/llm-basalt-packs.sh <host> <ssh user> prune <true|false>
#
# Basalt has no GGUF cache to scan: its packs are pinned downloads that
# basalt-packs.service fetches and verifies (modules/system/_basalt). So
# `list` shows the packs on disk against the configured set and the
# server's own listing, `fetch` re-runs that unit (a stat per pack once
# verified, a download for anything missing), and `prune` removes packs
# the host is no longer configured to serve, dry run unless told true.
set -euo pipefail

host=$1
user=$2
action=$3
apply=${4:-false}

attr() { scripts/llm-host-attr.sh "$host" "$@"; }
# As root on the host: sudo there, ssh from elsewhere (scripts/llm-host-run.sh).
on_host() { scripts/llm-host-run.sh "$host" "$user" "$@"; }
dir=$(attr operator.cacheDirectory)
port=$(attr operator.port)
key_file='' key_format='' key_var=''
key_spec=$(scripts/llm-api-key.sh spec "$host")
eval "$key_spec"
configured=$(attr operator.models --json | python3 -c 'import json, sys; print(" ".join(json.load(sys.stdin)))')

case $action in
  list)
    echo -e "\x1B[32m[+] $host — configured packs:\x1B[0m"
    for m in $configured; do echo "      $m.basalt"; done
    # The body runs after scripts/llm-api-key.sh, which defines llm_api_key.
    cat scripts/llm-api-key.sh - <<'EOF' | on_host bash -se -- "$dir" "$port" "$key_file" "$key_format" "$key_var"
set -euo pipefail
DIR=$1 PORT=$2 KEY_FILE=$3 KEY_FORMAT=$4 KEY_VAR=$5
key=$(llm_api_key "$KEY_FILE" "$KEY_FORMAT" "$KEY_VAR" 2>/dev/null || true)
echo
echo "server listing (id, aliases, state):"
curl -sf --max-time 15 "http://127.0.0.1:$PORT/v1/models" ${key:+-H "Authorization: Bearer $key"} |
  python3 -c 'import json, sys
for m in json.load(sys.stdin)["data"]:
    print("      %s %s %s" % (m["id"], ",".join(m.get("aliases") or []), m["status"]["value"]))' ||
  echo "      (basalt not answering)"
echo
echo "on disk in $DIR:"
ls -la "$DIR"
echo
systemctl --no-pager status basalt-packs.service | head -5 || true
EOF
    ;;
  fetch)
    echo -e "\x1B[32m[+] $host — re-running basalt-packs.service (follow it with journalctl -fu basalt-packs on $host)\x1B[0m"
    on_host bash -c 'systemctl restart basalt-packs.service && journalctl -u basalt-packs.service -n 20 --no-pager -o cat'
    ;;
  prune)
    if [ "$apply" = true ]; then
      echo -e "\x1B[31m[!] APPLY=true — deleting unconfigured packs on $host\x1B[0m"
    else
      echo -e "\x1B[32m[+] dry run against $host (APPLY=true to delete)\x1B[0m"
    fi
    # shellcheck disable=SC2086 # $configured is a list of whitespace-free names
    on_host bash -se -- "$dir" "$apply" $configured <<'EOF'
set -euo pipefail
DIR=$1 APPLY=$2
shift 2
cd "$DIR"
found=
for pack in *.basalt *.basalt.part *.basalt.bad; do
  [ -e "$pack" ] || continue
  name=${pack%%.basalt*}
  keep=
  for m in "$@"; do [ "$name" = "$m" ] && keep=1; done
  # A configured pack's partial download is in progress; leave it.
  [ -n "$keep" ] && [ "$pack" != "$name.basalt.bad" ] && continue
  found=1
  echo "    $pack [$(du -h "$pack" | cut -f1)]"
  if [ "$APPLY" = true ]; then
    rm -f "$pack" "$name.basalt.sha256"
  fi
done
[ -n "$found" ] || echo "    nothing to prune"
EOF
    ;;
  *)
    echo "usage: $0 <host> <ssh user> list|fetch|prune [true|false]" >&2
    exit 2
    ;;
esac
