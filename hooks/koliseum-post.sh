#!/usr/bin/env bash
# Records this agent-kit session as a run in Koliseum (Phase 2: logging).
#
# Called by the hooks when a session starts work, commits/pushes/opens a PR,
# and ends. Each session+repo is one run; the ingest function upserts on
# (session, repo), so repeated posts update one row.
#
# Contract, like discord-post.sh: this NEVER fails a session. It is a silent
# no-op unless KOLISEUM_INGEST_SECRET is set, and every error is swallowed.
#
# Usage: koliseum-post.sh <open|update|close> <session_id> [status]
#   status is used only by close (succeeded|failed|cancelled; default succeeded).
#
# Config (set in the Claude Code environment, once, for every project):
#   KOLISEUM_INGEST_SECRET  required — the shared secret the function checks.
#   KOLISEUM_INGEST_URL     optional — defaults to the deployed function.
source "$(dirname "$0")/lib.sh"

action="$1"
sid="$2"
status="${3:-}"

# No secret, nothing to do. This is the normal state until Golden sets it.
[ -n "${KOLISEUM_INGEST_SECRET:-}" ] || exit 0
[ -n "$action" ] && [ -n "$sid" ] || exit 0

url="${KOLISEUM_INGEST_URL:-https://zhdkftiljrajirtqcshi.supabase.co/functions/v1/agent-ingest}"

repo="$(repo_name)"
branch="$(branch_name)"
head="$(head_sha)"

# Counts and PR links come from the local session log, scoped to this session
# and repo. A session that touches two repos produces two runs, each with its
# own counts (commit/push/pr events carry their repo). Older events without a
# repo field are attributed to the current repo so nothing is lost.
commits=0
pushes=0
prs='[]'
if [ -f "$SESSION_LOG" ]; then
  commits="$(jq -s --arg s "$sid" --arg r "$repo" \
    '[.[] | select(.type=="commit" and .session==$s and ((.repo // $r)==$r))] | length' \
    "$SESSION_LOG" 2>/dev/null || echo 0)"
  pushes="$(jq -s --arg s "$sid" --arg r "$repo" \
    '[.[] | select(.type=="push" and .session==$s and ((.repo // $r)==$r))] | length' \
    "$SESSION_LOG" 2>/dev/null || echo 0)"
  prs="$(jq -cs --arg s "$sid" --arg r "$repo" \
    '[.[] | select(.type=="pr_opened" and .session==$s and ((.repo // $r)==$r)) | {url}]' \
    "$SESSION_LOG" 2>/dev/null || echo '[]')"
fi
# Guard against jq hiccups so the payload always parses.
case "$commits" in ''|*[!0-9]*) commits=0 ;; esac
case "$pushes" in ''|*[!0-9]*) pushes=0 ;; esac
[ -n "$prs" ] || prs='[]'

payload="$(jq -cn \
  --arg a "$action" --arg s "$sid" --arg repo "$repo" --arg b "$branch" \
  --arg h "$head" --argjson commits "$commits" --argjson pushes "$pushes" \
  --argjson prs "$prs" --arg status "$status" '
  {action:$a, session_id:$s, repo:$repo, commits:$commits, pushes:$pushes, prs:$prs}
  + (if $b != "" and $b != "?" then {branch:$b} else {} end)
  + (if $h != "" then {head_sha:$h} else {} end)
  + (if $status != "" then {status:$status} else {} end)
' 2>/dev/null)"
[ -n "$payload" ] || exit 0

# Fire and forget, with a short timeout so a slow network never stalls a hook.
# The secret goes in a header via $VAR expansion, so it is never printed.
curl -fsS -m 6 -X POST "$url" \
  -H "content-type: application/json" \
  -H "x-ingest-secret: $KOLISEUM_INGEST_SECRET" \
  --data-binary "$payload" >/dev/null 2>&1 || true
exit 0
