#!/usr/bin/env bash
# Turn on the review gate for a watched project, on the Mac that runs the watcher.
# Usage: bash gate/install-mac.sh <name> [checklist.md]   (the same name as ~/.agent-kit/watch/<name>.conf)
# The checklist is private: it is copied to ~/.agent-kit/gate/<name>/ and never into a repo.
# It writes ~/.agent-kit/gate/<name>.json (report only) and adds the gate's hook to your own
# Claude Code settings, so the watcher's runs and your own sessions are both covered. The
# project's repo is not touched. Safe to run again: it keeps your settings.
# Turn it off: remove ~/.agent-kit/gate/<name>.json
set -euo pipefail
KIT="$(cd "$(dirname "$0")/.." && pwd)"
NAME="${1:-}"; [ -z "$NAME" ] && { echo "usage: install-mac.sh <name> [checklist.md]" >&2; exit 2; }
H="${AGENT_KIT_HOME:-$HOME/.agent-kit}"
CONF="$H/watch/$NAME.conf"
[ -f "$CONF" ] || { echo "no watcher named '$NAME' ($CONF)" >&2; exit 2; }
for b in jq gh claude python3; do command -v "$b" >/dev/null || { echo "missing: $b" >&2; exit 2; }; done
mkdir -p "$H/gate/$NAME"; chmod 700 "$H/gate"
list="$H/gate/$NAME/checklist.md"
if [ ! -f "$list" ]; then
  { [ -f "${2:-}" ] && grep -q '^Version: [0-9]' "$2"; } || { echo "give your checklist file (with a line like \"Version: 1\"): install-mac.sh $NAME <checklist.md>" >&2; exit 2; }
  cp "$2" "$list"
fi
# shellcheck disable=SC1090
source "$CONF"
if [ ! -f "$H/gate/$NAME.json" ]; then
  jq -n --arg r "$REPO" --arg p "$LOCAL_PATH" --arg v "$REVIEWER" --arg i "${ISSUES:-}" --arg a "${DISCORD_APPROVALS_CHANNEL_ID:-}" \
    '{repo: $r, local_path: $p, reviewer: $v, base: "main", issues: ($i | [scan("[0-9]+") | tonumber]), mode: "report", prepare: "", approvals_channel: $a}' \
    > "$H/gate/$NAME.json"
fi
S="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"
mkdir -p "$(dirname "$S")"; [ -f "$S" ] || echo '{}' > "$S"
jq -e 'type == "object"' "$S" >/dev/null || { echo "$S is not valid JSON; nothing changed there" >&2; exit 1; }
cp "$S" "$S.before-gate"
jq --arg c "python3 \"$KIT/gate/gate.py\" hook" '
  reduce ("PreToolUse", "PostToolUse") as $e (.;
    .hooks[$e] = ([(.hooks[$e] // [])[] | select([.hooks[]?.command // ""] | any(test("gate/gate\\.py")) | not)]
      + [{matcher: "Bash|.*create_pull_request", hooks: [{type: "command", command: $c, timeout: 60}]}]))' "$S" > "$S.tmp"
mv "$S.tmp" "$S"
grep -qE '^(export )?KOLISEUM_INGEST_SECRET=.+' "$H/secrets.env" 2>/dev/null \
  || echo "Still to do: add KOLISEUM_INGEST_SECRET to $H/secrets.env, or alerts reach Discord only."
{ [ -n "$(jq -r '.approvals_channel // ""' "$H/gate/$NAME.json")" ] && grep -qE '^(export )?DISCORD_BOT_TOKEN=.+' "$H/secrets.env" 2>/dev/null; } \
  || echo "Still to do: set approvals_channel in $H/gate/$NAME.json and DISCORD_BOT_TOKEN in $H/secrets.env, or no alert reaches Discord."
# This clone checks for client names before every push.
git -C "$KIT" config core.hooksPath .githooks
CLIENT_NAMES="" python3 "$KIT/.githooks/private.py" 2>&1 | grep "CLIENT_NAMES is not set" || true
echo "Review gate on for '$NAME', report only. Settings: $H/gate/$NAME.json (your Claude settings were saved as $S.before-gate)"
