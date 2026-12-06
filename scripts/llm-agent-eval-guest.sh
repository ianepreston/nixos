# shellcheck shell=bash
# One tier-2 cell inside the coding sandbox (#1190), fed to `bash -s` on the
# stdin of `sandbox exec` by scripts/llm-agent-eval.py. Not a file in the
# guest: the mounted /eval is writable by the agent, and bash reads a script
# file as it runs it, so a wrapper living there could be edited mid-cell.
#
#   bash -s -- run <cell dir> <timeout s> <agent argv...>   one cell
#   bash -s -- reap                                         kill leftovers only
#
# `run` resets the agent's home state, runs the agent (pi or opencode, by
# the name of argv's first word, #1189) in <cell dir>/ws with the cell's own
# config, applies the timeout here in the guest (killing the host-side
# `sandbox exec` only kills the local ssh client, never the agent), then
# kills everything else the agent account still runs. The agent's JSON
# events go to stdout; the exit status is the agent's, or 124 when the
# timeout fired.
#
# The whole body is one function so bash has parsed all of it before the
# agent starts.
main() {
  # reap kills every process the current account owns: only ever as the
  # guest's unprivileged agent account, never on a host by mistake.
  if [ "$(id -un)" != agent ]; then
    echo "llm-agent-eval-guest: refusing to run as $(id -un), not the sandbox agent account" >&2
    return 126
  fi

  # `sandbox exec` runs a bare command with the system PATH: no Nix, and
  # not the agent profile that holds the bundles, the agents among them.
  # Give the agent (and so its shell tool) the environment a `sandbox shell` login shell
  # has, then re-apply the project environment on top, as its
  # ~/.bash_profile does.
  # shellcheck disable=SC1091
  source /etc/profile
  # shellcheck disable=SC1091
  source "$HOME/.config/coding-sandbox/environment.sh"
  set -u
  local mode=${1:-}
  shift || true

  # Every process this account owns except this shell, its own subshells,
  # and a systemd user manager if PAM started one. Repeats until nothing is
  # left, since a dying process can still fork.
  reap() {
    local pid comm round killed
    for round in 1 2 3 4 5 6 7 8 9 10; do
      killed=0
      for pid in $(pgrep -U "$(id -u)"); do
        case $pid in "$$" | "$BASHPID") continue ;; esac
        comm=$(cat "/proc/$pid/comm" 2>/dev/null) || continue
        case $comm in systemd | "(sd-pam)") continue ;; esac
        kill -KILL "$pid" 2>/dev/null && killed=1
      done
      [ "$killed" = 0 ] && return 0
      sleep 1
    done
    echo "llm-agent-eval-guest: processes survived $round kill rounds" >&2
    return 1
  }

  case $mode in
    reap)
      reap
      return
      ;;
    run) ;;
    *)
      echo "usage: bash -s -- run <cell> <timeout> <agent argv...> | reap" >&2
      return 2
      ;;
  esac

  local cell=$1 timeout=$2
  shift 2

  # Each agent's config lives in the cell, written by the host. opencode's
  # three switches match OPENCODE_ENV in llm-agent-eval.py: no project or
  # parent-dir opencode.json, no models.dev fetch, no self-update.
  local -a agent_env
  case ${1##*/} in
    pi) agent_env=(PI_CODING_AGENT_DIR="$cell/pi-agent" PI_OFFLINE=1 PI_TELEMETRY=0) ;;
    opencode)
      agent_env=(
        OPENCODE_CONFIG="$cell/opencode-config/config.json"
        OPENCODE_DISABLE_PROJECT_CONFIG=1
        OPENCODE_DISABLE_MODELS_FETCH=1
        OPENCODE_DISABLE_AUTOUPDATE=true
      )
      ;;
    *)
      echo "llm-agent-eval-guest: unknown agent ${1:-}" >&2
      return 2
      ;;
  esac

  # Nothing from an earlier cell: no process, no pi/opencode state (its
  # sessions and snapshots live under the XDG dirs), no scratch files. The
  # per-cell agent config is fresh from the host anyway.
  reap || return 125
  rm -rf "$HOME/.pi" "$HOME/.config/opencode" "$HOME/.local/share/opencode" \
    "$HOME/.cache/opencode" "$HOME/.local/state/opencode"
  find /tmp /var/tmp -mindepth 1 -maxdepth 1 -user "$(id -u)" -exec rm -rf {} + 2>/dev/null

  local prompt rc=0 started=$SECONDS
  prompt=$(cat "$cell/prompt.md") || return 125
  # timeout (without --foreground) signals the agent's whole process group,
  # then KILLs it 10 s later; reap below catches anything it detached.
  (
    cd "$cell/ws" || exit 125
    exec env "${agent_env[@]}" timeout --kill-after=10 "$timeout" "$@" -- "$prompt" </dev/null
  ) || rc=$?
  # 124 is timeout's own report; 137 is its KILL fallback, which an agent
  # killed some other way (OOM) can also return, so it counts only when
  # the deadline has passed.
  if [ "$rc" = 137 ] && [ $((SECONDS - started)) -ge "$timeout" ]; then
    rc=124
  fi
  reap || return 125
  return "$rc"
}

main "$@"
exit
