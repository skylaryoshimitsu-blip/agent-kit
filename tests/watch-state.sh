#!/usr/bin/env bash
# Checks that watch/watch.sh survives a damaged in-progress record and never runs twice.
# Uses a throwaway folder and stand-ins for gh, curl and claude; sends nothing.
# Usage: bash tests/watch-state.sh [path to watch.sh]
watch="${1:-$(cd "$(dirname "$0")/.." && pwd)/watch/watch.sh}"
tmp="$(mktemp -d)"; other=""
trap '[ -n "$other" ] && kill "$other" 2>/dev/null; rm -rf "$tmp"' EXIT
fails=0
ok() { if [ "$2" = 0 ]; then echo "PASS  $1"; else echo "FAIL  $1"; fails=$((fails + 1)); fi; }

mkdir -p "$tmp/bin" "$tmp/home/watch/state"
for b in gh curl claude; do printf '#!/bin/bash\necho "[]"\n' > "$tmp/bin/$b"; done
chmod +x "$tmp/bin/"*
cat > "$tmp/home/watch/t.conf" <<C
REPO=o/r; LOCAL_PATH="$tmp"; OWNER=me; REVIEWER=them; REVIEWER_DISCORD_ID=1; HOURS=00-24
C
state="$tmp/home/watch/state/t.json"; lock="$tmp/home/watch/state/t.lock"
run() {
  env -u DISCORD_BOT_TOKEN -u KOLISEUM_INGEST_SECRET -u DISCORD_LOG_MIRROR_WEBHOOK \
    PATH="$tmp/bin:$PATH" AGENT_KIT_HOME="$tmp/home" DRY_RUN=1 bash "$watch" t --once >"$tmp/out" 2>&1
}
base='{"bootstrapped":true,"issues_bootstrapped":true,"on_shift":true,"discord_after":"123","since":"2026-01-01T00:00:00Z"}'

# The record that crash-looped the drscc watcher on 29 Dec 2026.
jq -c '.inflight = {posted: 5}' <<<"$base" > "$state"; run
ok "damaged record: check completes" $?
[ "$(jq -c .inflight "$state")" = null ]; ok "damaged record: cleared" $?
[ "$(jq -r .discord_after "$state")" = 123 ]; ok "damaged record: place in Discord kept" $?

# A healthy record of a job that is still running must be left alone.
sleep 60 & job=$!
jq -c --argjson p "$job" --arg d "$tmp" '.inflight = {kind:"issue", n:"7", ids:"c1", pid:$p, log:($d+"/l"), rc:($d+"/rc"), started:1, from:"github", outbox:"", posted:0}' <<<"$base" > "$state"
( cd "$tmp" && env -u DISCORD_BOT_TOKEN PATH="$tmp/bin:$PATH" AGENT_KIT_HOME="$tmp/home" DRY_RUN=1 bash "$watch" t --once >/dev/null 2>&1 )
[ "$(jq -r .inflight.n "$state")" = 7 ]; ok "healthy record: kept while the job runs" $?
kill "$job" 2>/dev/null

echo "$base" > "$state"
env -u DISCORD_BOT_TOKEN -u KOLISEUM_INGEST_SECRET PATH="$tmp/bin:$PATH" AGENT_KIT_HOME="$tmp/home" DRY_RUN=1 bash "$watch" t >/dev/null 2>&1 & other=$!
sleep 4; run; [ $? != 0 ] && grep -q "another copy" "$tmp/out"; ok "second copy: refused" $?
[ "$(cat "$lock" 2>/dev/null)" = "$other" ]; ok "second copy: first one keeps the lock" $?
kill -9 "$other" 2>/dev/null; wait "$other" 2>/dev/null; other=""
run; ok "lock left by a killed copy: taken over" $?
[ ! -e "$lock" ]; ok "lock removed on a normal exit" $?

[ "$fails" = 0 ] && echo "All passed." || echo "$fails failed."
exit "$fails"
