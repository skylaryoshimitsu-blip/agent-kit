#!/usr/bin/env bash
# Shared helpers for the hook scripts.

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Project folder: from Claude Code, else the git repo we're in, else the repo this kit
# belongs to (kit repo itself, or the project that has .agent-kit/ installed).
find_project_dir() {
  local top kit_parent
  top="$(git rev-parse --show-toplevel 2>/dev/null)" && { echo "$top"; return; }
  kit_parent="$(cd "$HOOK_DIR/.." && pwd)"
  if [ "$(basename "$kit_parent")" = ".agent-kit" ]; then dirname "$kit_parent"; else echo "$kit_parent"; fi
}
PROJECT_DIR="${CLAUDE_PROJECT_DIR:-$(find_project_dir)}"
AGENT_DIR="$PROJECT_DIR/.agent"
SESSION_LOG="$AGENT_DIR/session-log.jsonl"
mkdir -p "$AGENT_DIR" 2>/dev/null
KOLISEUM_INGEST_DEFAULT="https://zhdkftiljrajirtqcshi.supabase.co/functions/v1/agent-ingest"

post() { "$HOOK_DIR/discord-post.sh" "$@"; }

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Times shown in Golden's time zone and US Eastern.
now_human() {
  printf '%s (Manila) / %s (ET)' \
    "$(TZ=Asia/Manila date '+%a %b %-d %-I:%M %p')" \
    "$(TZ=America/New_York date '+%-I:%M %p')"
}

# Repo and commit helpers take an optional folder; the default is the project.
repo_name() {
  local r d="${1:-$PROJECT_DIR}"
  r="$(git -C "$d" remote get-url origin 2>/dev/null | sed -E 's#(\.git)?$##; s#.*[/:]([^/]+/[^/]+)$#\1#')"
  echo "${r:-$(basename "$d")}"
}

branch_name() { git -C "${1:-$PROJECT_DIR}" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "?"; }

head_sha() { git -C "${1:-$PROJECT_DIR}" rev-parse --short HEAD 2>/dev/null; }
upstream_sha() { git -C "${1:-$PROJECT_DIR}" rev-parse --short '@{u}' 2>/dev/null; }

# Per-session state files (kept in .agent/, never committed).
state_get() { cat "$AGENT_DIR/state-$1-$2" 2>/dev/null; }
state_set() { printf '%s' "$3" > "$AGENT_DIR/state-$1-$2" 2>/dev/null; }

# Remember where Claude Code keeps this session's transcript: its cost is read from there.
keep_transcript() {
  local path; path="$(printf '%s' "$2" | jq -r '.transcript_path // empty')"
  [ -z "$path" ] || state_set "$1" transcript "$path"
}

# Post "Session started" once, at the session's first real action.
# Background helper sessions never use tools, so they never get announced.
announce_if_needed() {
  local sid="$1"
  [ -n "$(state_get "$sid" announced)" ] && return 0
  state_set "$sid" announced 1
  local started="$(state_get "$sid" started_human)"
  local br="$(state_get "$sid" start_branch)"
  post logs "🟢 **Session started** — \`$(repo_name)\` on \`${br:-$(branch_name)}\`
${started:-$(now_human)}"
}

# Open the run in Koliseum at the first real action, so background helper
# sessions that never use a tool never create an empty run. Session end clears
# the flag, so a resumed session reopens its run at its next action. No-op if
# the Koliseum ingest secret isn't set.
koliseum_open_if_needed() {
  local sid="$1"
  [ -n "$(state_get "$sid" koliseum_open)" ] && return 0
  state_set "$sid" koliseum_open 1
  "$HOOK_DIR/koliseum-post.sh" open "$sid" >/dev/null 2>&1 || true
}

# Tell Koliseum the session is still alive. Only while its run is open.
koliseum_update() {
  local sid="$1"
  [ -n "$(state_get "$sid" koliseum_open)" ] || return 0
  state_set "$sid" koliseum_seen "$(date +%s)"
  "$HOOK_DIR/koliseum-post.sh" update "$sid" >/dev/null 2>&1 || true
}

# During long turns, the same at most every 10 minutes.
koliseum_heartbeat() {
  local last; last="$(state_get "$1" koliseum_seen)"
  [ $(( $(date +%s) - ${last:-0} )) -ge 600 ] && koliseum_update "$1"
  return 0
}

# Close the session's runs. Clearing the flag lets later work reopen them.
koliseum_close() {
  local sid="$1" status="$2"
  [ -n "$(state_get "$sid" koliseum_open)" ] || return 0
  state_set "$sid" koliseum_open ""
  state_set "$sid" result_pending ""
  "$HOOK_DIR/koliseum-post.sh" close "$sid" "$status" >/dev/null 2>&1 || true
  state_set "$sid" koliseum_closed_at "$(now_utc)"
}

# Did Golden press Stop on this session in Koliseum? Claude Code has no way to stop
# a session from outside, so this asks after each action. Prints what ends the turn.
# It is printed again after any later action: inside a subagent it ends only the
# subagent, and a background task finishing starts a new turn by itself.
# No answer means carry on. Only cloud sessions that Koliseum started are asked about.
koliseum_stop_if_asked() {
  local sid="$1" answer first
  [ -n "${KOLISEUM_INGEST_SECRET:-}" ] && [ -n "${CLAUDE_CODE_REMOTE_SESSION_ID:-}" ] || return 0
  if [ -z "$(state_get "$sid" stopped)" ]; then
    [ -n "$(state_get "$sid" stop_never)" ] && return 0
    answer="$(jq -cn --arg c "$CLAUDE_CODE_REMOTE_SESSION_ID" '{action:"stop_status", cloud_session_id:$c}' \
      | curl -fsS -m 3 -X POST "${KOLISEUM_INGEST_URL:-$KOLISEUM_INGEST_DEFAULT}" -H "content-type: application/json" \
          -H "x-ingest-secret: $KOLISEUM_INGEST_SECRET" --data-binary @- 2>/dev/null | jq -r '.stop | tostring' 2>/dev/null)"
    if [ "$answer" = null ]; then
      # Koliseum may still be saving which session it started, so be sure first.
      first="$(state_get "$sid" stop_asked)"
      [ -n "$first" ] || state_set "$sid" stop_asked "$(date +%s)"
      [ -n "$first" ] && [ $(( $(date +%s) - first )) -ge 300 ] && state_set "$sid" stop_never 1
    fi
    [ "$answer" = true ] || return 0
    state_set "$sid" stopped 1
    post logs --kind agents "🛑 **Stopped from Koliseum** — \`$(repo_name)\`" >/dev/null
  fi
  koliseum_close "$sid" cancelled
  jq -cn '{continue:false, stopReason:"Golden stopped this session from Koliseum. It stays stopped. To carry on, use Ask for changes or start another agent there."}'
}

# Append one event to the local session log (feeds the step 4 reports).
log_event() {
  # usage: log_event <type> <session_id> [json-extra]
  local extra="${3:-{\}}"
  jq -cn --arg t "$1" --arg s "$2" --arg at "$(now_utc)" --argjson x "$extra" \
    '{type: $t, session: $s, at: $at} + $x' >> "$SESSION_LOG" 2>/dev/null || true
}
