#!/usr/bin/env bash
# UserPromptSubmit / Stop hook: records when Golden sends a message ("prompt")
# and when the agent finishes responding ("turn_end"). Used for time tracking,
# and to keep the session's Koliseum run fresh. When /report has saved a result,
# the end of that turn closes the run.
# Usage: turn.sh prompt|turn_end   (hook JSON on stdin)
source "$(dirname "$0")/lib.sh"

kind="${1:-}"
input="$(cat)"
sid="$(printf '%s' "$input" | jq -r '.session_id // "unknown"')"
case "$kind" in
  prompt|turn_end) log_event "$kind" "$sid"; keep_transcript "$sid" "$input" ;;
  *) exit 0 ;;
esac
if [ "$kind" = turn_end ] && [ -n "$(state_get "$sid" result_pending)" ]; then
  koliseum_close "$sid" "$(state_get "$sid" result | jq -r '.status // "succeeded"' 2>/dev/null)"
else
  koliseum_update "$sid"
fi
exit 0
