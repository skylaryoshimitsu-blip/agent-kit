#!/usr/bin/env bash
# SessionEnd hook: log the end time and post the session duration to #logs.
# May not fire if the app is closed abruptly; /report also records the end.
source "$(dirname "$0")/lib.sh"

input="$(cat)"
sid="$(printf '%s' "$input" | jq -r '.session_id // "unknown"')"

# Sessions that never used a tool (background helpers) were never announced; stay silent.
[ -n "$(state_get "$sid" announced)" ] || exit 0

start="$(jq -r --arg s "$sid" 'select(.type=="session_start" and .session==$s) | .at' "$SESSION_LOG" 2>/dev/null | head -1)"
commits="$(jq -r --arg s "$sid" 'select(.type=="commit" and .session==$s) | .sha' "$SESSION_LOG" 2>/dev/null | wc -l | tr -d ' ')"

dur="unknown"
if [ -n "$start" ]; then
  secs=$(( $(date -u +%s) - $(date -u -d "$start" +%s 2>/dev/null || echo "$(date -u +%s)") ))
  dur="$((secs / 3600))h $(((secs % 3600) / 60))m"
fi

log_event "session_end" "$sid" "$(jq -cn --arg d "$dur" '{duration: $d}')"
post logs --kind agents "🔴 **Session ended** — \`$(repo_name)\`
$(now_human) · duration $dur · $commits commit(s)"
# Close the run in Koliseum, unless /report already did. A saved result wins;
# otherwise a session cut off mid-answer is cancelled, and one that finished its
# last turn succeeded. "failed" is only ever declared by the agent.
status=""
[ -n "$(state_get "$sid" result_pending)" ] && status="$(state_get "$sid" result | jq -r '.status // ""' 2>/dev/null)"
if [ -z "$status" ]; then
  last="$(jq -r --arg s "$sid" 'select((.type=="prompt" or .type=="turn_end") and .session==$s) | .type' "$SESSION_LOG" 2>/dev/null | tail -1)"
  [ "$last" = prompt ] && status=cancelled || status=succeeded
fi
keep_transcript "$sid" "$input"
koliseum_close "$sid" "$status"
exit 0
