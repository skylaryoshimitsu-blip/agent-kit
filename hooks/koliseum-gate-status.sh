#!/usr/bin/env bash
# Read a gate's decision from Koliseum, so you can act on it.
#
# Usage: koliseum-gate-status.sh <approval_id>
# Prints one of: pending | approved | rejected | unknown
source "$(dirname "$0")/lib.sh"

aid="$1"
if [ -z "$aid" ]; then
  echo "usage: koliseum-gate-status.sh <approval_id>" >&2
  exit 2
fi
if [ -z "${KOLISEUM_INGEST_SECRET:-}" ]; then
  echo "unknown"
  exit 0
fi

url="${KOLISEUM_INGEST_URL:-https://zhdkftiljrajirtqcshi.supabase.co/functions/v1/agent-ingest}"
resp="$(curl -fsS -m 8 -X POST "$url" \
  -H "content-type: application/json" \
  -H "x-ingest-secret: $KOLISEUM_INGEST_SECRET" \
  --data-binary "$(jq -cn --arg a "$aid" '{action:"gate_status", approval_id:$a}')" 2>/dev/null)"
dec="$(printf '%s' "$resp" | jq -r '.decision // "unknown"' 2>/dev/null)"
[ -n "$dec" ] || dec="unknown"   # empty on a 404 or network error
printf '%s\n' "$dec"
exit 0
