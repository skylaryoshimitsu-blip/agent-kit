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

# With the review gate on, a "ready" note waits for CI. $1 = what CI says.
mkdir -p "$tmp/home/gate" "$tmp/bin2"; echo '{}' > "$tmp/home/gate/t.json"
cat > "$tmp/bin2/gh" <<'G'
#!/bin/bash
case "$*" in
  *check-runs*) cat "$CI_FILE" ;;
  *--jq\ .head.sha*) echo abc ;;
  pr\ list*) echo '[{"number":7,"url":"u7","isDraft":false,"headRefOid":"abc"}]' ;;
  *) echo '[]' ;;
esac
G
chmod +x "$tmp/bin2/"*
held() {
  printf '%s' "$1" > "$tmp/ci"
  CI_FILE="$tmp/ci" PATH="$tmp/bin2:$PATH" GH_BIN="$tmp/bin2/gh" run
}
run_ci='{"check_runs":[{"status":"completed","conclusion":"success"},{"status":"%s","conclusion":%s}]}'
jq -c . <<<"$base" > "$state"
held "$(printf "$run_ci" in_progress null)"; ! grep -q 'ready for your review' "$tmp/out" && [ "$(jq '.held | length' "$state")" = 1 ]
ok "ready note: waits while CI runs" $?
held "$(printf "$run_ci" completed '"failure"')"; ! grep -q 'ready for your review' "$tmp/out" && grep -q 'CI failed on PR #7' "$tmp/out"
ok "ready note: held when CI fails, and Golden is told" $?
held "$(printf "$run_ci" completed '"failure"')"; ! grep -q 'CI failed on PR #7' "$tmp/out"
ok "ready note: told only once" $?
held "$(printf "$run_ci" completed '"success"')"; grep -q 'PR #7 ready for your review' "$tmp/out" && [ "$(jq '.held | length' "$state")" = 0 ]
ok "ready note: sent when CI passes" $?
jq -c '.held = [{n:"7", text:"no CI note", at:1, told:false}] | .announced = ["7"]' "$state" > "$state.x" && mv "$state.x" "$state"
held '{"check_runs":[]}'; grep -q 'no CI note' "$tmp/out"; ok "ready note: sent when no CI ever starts" $?
rm "$tmp/home/gate/t.json"; jq -c . <<<"$base" > "$state"
held "$(printf "$run_ci" in_progress null)"; grep -q 'PR #7 ready for your review' "$tmp/out"
ok "without the gate: sent at once, as before" $?

[ "$fails" = 0 ] && echo "All passed." || echo "$fails failed."
exit "$fails"
