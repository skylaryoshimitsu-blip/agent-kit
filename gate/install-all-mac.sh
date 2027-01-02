#!/usr/bin/env bash
# Turn on the review gate for all of your own GitHub repos, on the Mac that runs the watcher.
# Usage: bash gate/install-all-mac.sh <github account> <general checklist.md> [only these repos ...]
#        bash gate/install-all-mac.sh <github account> ""  all         (every repo, except "skip" in the settings)
# It looks at GitHub every 5 minutes and grades each of your pull requests once, wherever it was made.
# Report only: nothing is held back and nothing is written to GitHub. Safe to run again: it keeps your
# settings, and changes the list of repos only if you give one.
# Turn it off: launchctl unload ~/Library/LaunchAgents/com.agentkit.gate.plist && rm that file
set -euo pipefail
KIT="$(cd "$(dirname "$0")/.." && pwd)"
OWNER="${1:-}"; [ -z "$OWNER" ] && { echo "usage: install-all-mac.sh <github account> <general checklist.md> [only these repos ...]" >&2; exit 2; }
LIST="${2:-}"; shift; [ $# -gt 0 ] && shift
H="${AGENT_KIT_HOME:-$HOME/.agent-kit}"
for b in jq gh claude python3 git; do command -v "$b" >/dev/null || { echo "missing: $b" >&2; exit 2; }; done
mkdir -p "$H/gate" "$H/watch/logs"; chmod 700 "$H/gate"
if [ -n "$LIST" ] || [ ! -f "$H/gate/general.md" ]; then
  { [ -f "$LIST" ] && grep -q '^Version: [0-9]' "$LIST"; } || { echo "give your general checklist (with a line like \"Version: 1\")" >&2; exit 2; }
  cp "$LIST" "$H/gate/general.md"
fi
S="$H/gate/all.json"
[ -f "$S" ] || jq -n --arg o "$OWNER" --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{owner: $o, since: $t, quiet_minutes: 15, only: [], skip: ["agent-reports"], approvals_channel: ""}' > "$S"
if [ $# -gt 0 ]; then
  [ "$1" = all ] && set --
  jq '.only = $ARGS.positional' "$S" --args "$@" > "$S.tmp" && mv "$S.tmp" "$S"
fi
# One channel for every alert: the one a project on this Mac already uses.
if [ -z "$(jq -r '.approvals_channel // ""' "$S")" ]; then
  for f in "$H"/gate/*.json; do
    ch="$(jq -r 'if type == "object" and .reviewer then .approvals_channel // "" else "" end' "$f")"
    [ -n "$ch" ] && { jq --arg c "$ch" '.approvals_channel = $c' "$S" > "$S.tmp" && mv "$S.tmp" "$S"; break; }
  done
fi
for k in KOLISEUM_INGEST_SECRET DISCORD_BOT_TOKEN; do
  grep -qE "^(export )?$k=.+" "$H/secrets.env" 2>/dev/null || echo "Still to do: add $k to $H/secrets.env, or alerts won't all arrive."
done
[ -n "$(jq -r '.approvals_channel // ""' "$S")" ] || echo "Still to do: set approvals_channel in $S, or alerts won't reach Discord."
PATH_LINE=/usr/bin:/bin:/usr/sbin:/sbin
for b in python3 node npm pnpm jq claude gh; do
  p="$(command -v "$b" || true)"
  if [ -n "$p" ]; then PATH_LINE="$(dirname "$p"):$PATH_LINE"; else echo "Note: $b isn't installed, so tests that need it won't run."; fi
done
PLIST="$HOME/Library/LaunchAgents/com.agentkit.gate.plist"
mkdir -p "$HOME/Library/LaunchAgents"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>com.agentkit.gate</string>
  <key>ProgramArguments</key><array><string>$(command -v python3)</string><string>$KIT/gate/all.py</string></array>
  <key>EnvironmentVariables</key><dict><key>PATH</key><string>$PATH_LINE</string></dict>
  <key>RunAtLoad</key><true/>
  <key>StartInterval</key><integer>300</integer>
  <key>AbandonProcessGroup</key><true/>
  <key>StandardOutPath</key><string>$H/watch/logs/gate-all.log</string>
  <key>StandardErrorPath</key><string>$H/watch/logs/gate-all.log</string>
</dict></plist>
PL
launchctl unload "$PLIST" 2>/dev/null || true
launchctl load "$PLIST"
echo "Review gate on for $OWNER: $(jq -r 'if (.only | length) > 0 then (.only | join(", ")) + " only" else "every repo except " + (.skip | join(", ")) end' "$S"), report only."
echo "See what it is doing: python3 $KIT/gate/all.py status"
