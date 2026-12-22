#!/usr/bin/env bash
# Raise an approval gate: record it in Koliseum AND post it to #approvals.
#
# Usage: koliseum-gate.sh <spec|prod_merge|prod_sql> "<title>" ["<detail>"]
#
# Always posts to #approvals (works with or without Koliseum). When the Koliseum
# ingest secret is set, it also creates an approval attached to this session's
# open run and prints its id, which you can poll with koliseum-gate-status.sh.
#
# This never blocks: the owner decides from the dashboard (or, later, Discord).
source "$(dirname "$0")/lib.sh"

gate_type="$1"
title="$2"
detail="${3:-}"
if [ -z "$gate_type" ] || [ -z "$title" ]; then
  echo "usage: koliseum-gate.sh <spec|prod_merge|prod_sql> <title> [detail]" >&2
  exit 2
fi

# Always notify #approvals.
post approvals "🚦 **Gate — ${gate_type}** · \`$(repo_name)\`
${title}${detail:+
${detail}}"

# Record the gate in Koliseum, if configured.
if [ -n "${KOLISEUM_INGEST_SECRET:-}" ]; then
  url="${KOLISEUM_INGEST_URL:-https://zhdkftiljrajirtqcshi.supabase.co/functions/v1/agent-ingest}"
  payload="$(jq -cn --arg repo "$(repo_name)" --arg gt "$gate_type" --arg t "$title" --arg d "$detail" \
    '{action:"gate", repo:$repo, gate_type:$gt, title:$t} + (if $d != "" then {detail:$d} else {} end)')"
  resp="$(curl -fsS -m 8 -X POST "$url" \
    -H "content-type: application/json" \
    -H "x-ingest-secret: $KOLISEUM_INGEST_SECRET" \
    --data-binary "$payload" 2>/dev/null)"
  aid="$(printf '%s' "$resp" | jq -r '.approval_id // empty' 2>/dev/null)"
  if [ -n "$aid" ]; then
    echo "koliseum approval: $aid"
  fi
fi
exit 0
