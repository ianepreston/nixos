# shellcheck shell=bash
# Age of an unconfirmed join-code registration. Read from
# valheim-joincode-notify's pending file rather than from the
# journal: the notifier already parses those lines, and duplicating
# the parse here would be a second place to get the wording wrong.
#
# Opportunistic, exactly like the player roster in metrics.sh — an absent
# file means "confirmed, nothing pending" and publishes no series.
joincode_unconfirmed=
if [ -f @pending@ ]; then
  read -r _jccode _jcwhen _jcrest <@pending@ || true
  case "${_jcwhen:-}" in
    "" | *[!0-9]*) _jcwhen= ;;
  esac
  if [ -n "${_jcwhen:-}" ]; then
    joincode_unconfirmed=$(($(date +%s) - _jcwhen))
    # A clock step backwards is the only way this goes negative,
    # and a negative age would read as "confirmed" to the rule.
    if [ "$joincode_unconfirmed" -lt 0 ]; then
      joincode_unconfirmed=0
    fi
  fi
fi
