#!/usr/bin/env bash
# Raise an approval gate: record it in Koliseum AND post it to #approvals.
#
# Usage: koliseum-gate.sh <spec|prod_merge|prod_sql> "<title>" ["<detail>"]
#
# Posting, in order of preference:
#   - If the Koliseum bot is configured (DISCORD_BOT_TOKEN + the channel id) and
#     the gate was recorded, the message is posted AS THE BOT with Approve/Reject
#     buttons; a tap decides it from Discord (even on a phone).
#   - Otherwise it falls back to a plain #approvals webhook post, which always
#     works but has no buttons.
#
# Prints the Koliseum approval id, which you can poll with koliseum-gate-status.sh.
# This never blocks: the owner decides from the dashboard or Discord.
source "$(dirname "$0")/lib.sh"

gate_type="$1"
title="$2"
detail="${3:-}"
if [ -z "$gate_type" ] || [ -z "$title" ]; then
  echo "usage: koliseum-gate.sh <spec|prod_merge|prod_sql> <title> [detail]" >&2
  exit 2
fi

repo="$(repo_name)"
content="🚦 **Gate — ${gate_type}** · \`${repo}\`
${title}${detail:+
${detail}}"

# 1) Record the gate in Koliseum (if configured), to get the approval id.
aid=""; wanted=true
if [ -n "${KOLISEUM_INGEST_SECRET:-}" ]; then
  ingest_url="${KOLISEUM_INGEST_URL:-https://zhdkftiljrajirtqcshi.supabase.co/functions/v1/agent-ingest}"
  payload="$(jq -cn --arg repo "$repo" --arg gt "$gate_type" --arg t "$title" --arg d "$detail" \
    '{action:"gate", repo:$repo, gate_type:$gt, title:$t} + (if $d != "" then {detail:$d} else {} end)')"
  resp="$(curl -fsS -m 8 -X POST "$ingest_url" \
    -H "content-type: application/json" \
    -H "x-ingest-secret: $KOLISEUM_INGEST_SECRET" \
    --data-binary "$payload" 2>/dev/null)"
  aid="$(printf '%s' "$resp" | jq -r '.approval_id // empty' 2>/dev/null)"
  # The owner can switch approvals off for Discord; Koliseum then shows them alone.
  [ -n "$aid" ] && wanted="$(printf '%s' "$resp" | jq -r '.discord | tostring' 2>/dev/null)"
fi

# 2) Post the gate. Buttons via the bot when we can; plain webhook otherwise.
posted_with_buttons=""
if [ "$wanted" != false ] && [ -n "${DISCORD_BOT_TOKEN:-}" ] && [ -n "${DISCORD_APPROVALS_CHANNEL_ID:-}" ] && [ -n "$aid" ]; then
  body="$(jq -cn --arg content "$content" --arg aid "$aid" '{
    content: $content,
    components: [ { type: 1, components: [
      { type: 2, style: 3, label: "Approve", custom_id: ("gate:" + $aid + ":approve") },
      { type: 2, style: 4, label: "Reject",  custom_id: ("gate:" + $aid + ":reject") }
    ] } ]
  }')"
  api_base="${DISCORD_API_BASE:-https://discord.com/api/v10}"
  code="$(curl -sS -o /dev/null -w '%{http_code}' -m 10 \
    -X POST "${api_base}/channels/${DISCORD_APPROVALS_CHANNEL_ID}/messages" \
    -H "authorization: Bot ${DISCORD_BOT_TOKEN}" \
    -H "content-type: application/json" \
    --data-binary "$body" 2>/dev/null)"
  case "$code" in 2*) posted_with_buttons=1 ;; esac
fi

# Fallback: plain webhook post (also covers a failed bot post).
if [ "$wanted" != false ] && [ -z "$posted_with_buttons" ]; then
  # Koliseum keeps the gate itself, so this copy is only for Discord.
  post approvals ${aid:+--discord-only} "$content"
fi

if [ -n "$aid" ]; then
  echo "koliseum approval: $aid"
fi
exit 0
