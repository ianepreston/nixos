# shellcheck shell=bash
# Absent rather than 0 when there is nothing pending, for the same
# reason valheim_players_online is: 0 is a meaningful value here
# ("registered this instant") and must not double as no-data.
#
# Note this legitimately reads 1-4 on an ordinary re-registration,
# since every confirmation is preceded by a brief pending window.
# The alert threshold is what distinguishes that from a fault; see
# ValheimJoinCodeUnconfirmed in metrics.nix.
if [ -n "${joincode_unconfirmed:-}" ]; then
  echo "# HELP valheim_joincode_unconfirmed_seconds Seconds since the server registered a PlayFab join code without its confirming 'is active' line arriving. Absent while the live code is confirmed. A value past @graceSeconds@ means the server's own join-code check never completed and the advertised code most likely does not resolve (#683)."
  echo "# TYPE valheim_joincode_unconfirmed_seconds gauge"
  echo "valheim_joincode_unconfirmed_seconds $joincode_unconfirmed"
fi
