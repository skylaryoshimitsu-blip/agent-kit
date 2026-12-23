#!/usr/bin/env bash
# Save how this session went. Its runs close in Koliseum when the current turn
# ends (work after that reopens them). Used by /report.
#
# Usage: koliseum-finish.sh <succeeded|failed|cancelled> <summary.txt> [cost_usd]
#   summary.txt  3 to 6 plain lines, no secrets
#   cost_usd     only a figure read from the session record; never an estimate
source "$(dirname "$0")/lib.sh"

status="${1:-}"; file="${2:-}"; cost="${3:-}"
case "$status" in succeeded|failed|cancelled) ;; *)
  echo "usage: koliseum-finish.sh <succeeded|failed|cancelled> <summary.txt> [cost_usd]" >&2; exit 2 ;;
esac
[ -f "$file" ] || { echo "no such file: $file" >&2; exit 2; }
summary="$(grep -v '^[[:space:]]*$' "$file")"
lines="$(printf '%s\n' "$summary" | wc -l | tr -d ' ')"
if [ -z "$summary" ] || [ "$lines" -lt 3 ] || [ "$lines" -gt 6 ]; then
  echo "the summary must be 3 to 6 lines (got $([ -z "$summary" ] && echo 0 || echo "$lines"))" >&2; exit 2
fi
if [ -n "$cost" ] && ! printf '%s' "$cost" | grep -qE '^[0-9]+(\.[0-9]+)?$'; then
  echo "cost_usd must be a plain number" >&2; exit 2
fi

sid="$(jq -r 'select(.type=="session_start") | .session' "$SESSION_LOG" 2>/dev/null | tail -1)"
[ -n "$sid" ] || { echo "no session in the log (hooks didn't run, lesson L-003)" >&2; exit 1; }
state_set "$sid" result "$(jq -cn --arg s "$status" --arg t "$summary" --arg c "$cost" \
  '{status:$s, summary:$t} + (if $c != "" then {cost_usd:($c|tonumber)} else {} end)')"
state_set "$sid" result_pending 1
echo "saved: the run closes as $status when this turn ends"
