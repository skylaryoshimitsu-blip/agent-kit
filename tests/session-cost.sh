#!/usr/bin/env bash
# Checks hooks/session_cost.py, and that hooks/koliseum-post.sh sends its figure once.
# A stand-in curl keeps what would be sent; nothing leaves this machine.
# Usage: bash tests/session-cost.sh
hooks="$(cd "$(dirname "$0")/.." && pwd)/hooks"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fails=0
is() { if [ "$2" = "$3" ]; then echo "PASS  $1"; else echo "FAIL  $1 (expected: $3, got: $2)"; fails=$((fails + 1)); fi; }

# reply <id> <model> <input> <output> <cache read> <written for an hour> <written for 5 minutes> [time]
reply() {
  jq -cn --arg i "$1" --arg m "$2" --argjson a "$3" --argjson b "$4" --argjson r "$5" --argjson h "$6" --argjson f "$7" --arg t "${8:-2026-01-01T00:00:01Z}" \
    '{type:"assistant", timestamp:$t, message:{id:$i, model:$m, usage:{input_tokens:$a, output_tokens:$b, cache_read_input_tokens:$r,
      cache_creation_input_tokens:($h+$f), cache_creation:{ephemeral_1h_input_tokens:$h, ephemeral_5m_input_tokens:$f}}}}'
}
total() { jq -cn --argjson t "$1" --argjson u "${2:-false}" '{type:"cost-state", totalCostUSD:$t, hasUnknownModelCost:$u}'; }
file() { local f="$tmp/$RANDOM$RANDOM.jsonl"; cat > "$f"; echo "$f"; }
cost() { python3 "$hooks/session_cost.py" "$1"; }

is "a real one-turn session, to the cent Claude Code gave" "$(cost "$(reply a claude-opus-5-6 38 53284 2322096 139083 0 | file)")" 2.6429
is "a reply written in parts counts once, at its last count" \
  "$(cost "$({ reply a claude-opus-5-6 0 10 0 0 0; reply a claude-opus-5-6 0 100000 0 0 0; } | file)")" 2.0000
is "the last total, plus only what came after it" \
  "$(cost "$({ reply a claude-opus-5-6 0 100000 0 0 0; total 5; reply b claude-sonnet-5-6 0 100000 0 0 0; } | file)")" 6.0000
is "a cache kept 5 minutes costs less than one kept an hour" \
  "$(cost "$(reply a claude-opus-5-6 0 0 0 0 1000000 | file)") $(cost "$(reply a claude-opus-5-6 0 0 0 1000000 0 | file)")" "5.0000 8.0000"
is "a long prompt on Haiku costs five times as much" \
  "$(cost "$(reply a claude-haiku-5-5 100000 0 0 0 0 | file)") $(cost "$(reply a claude-haiku-5-5 200000 0 0 0 0 | file)")" "0.0100 0.1000"
is "a model without a price: no figure" "$(cost "$({ reply a claude-opus-5-6 0 9999 0 0 0; reply b claude-new 1 1 0 0 0; } | file)")" ""
is "Claude Code didn't know a price itself: no figure" "$(cost "$(total 5 true | file)")" ""
is "no replies yet: no figure" "$(cost "$(echo '{"type":"user"}' | file)")" ""
is "no transcript: no figure, no error" "$(cost /nowhere.jsonl 2>&1)$(python3 "$hooks/session_cost.py" "" 2>&1)" ""
f="$({ reply a claude-opus-5-6 0 0 0 0 0 2026-01-01T00:00:05Z; total 5; } | file)"; mkdir -p "${f%.jsonl}/subagents"
{ reply s claude-opus-5-6 0 100000 0 0 0 2026-01-01T00:00:01Z; reply t claude-opus-5-6 0 100000 0 0 0 2026-01-01T00:00:09Z; } > "${f%.jsonl}/subagents/agent-1.jsonl"
is "a subagent's replies since the total are added" "$(cost "$f")" 7.0000

mkdir "$tmp/bin"
cat > "$tmp/bin/curl" <<'C'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do [ "$1" = --data-binary ] && printf '%s' "$2" > "$(mktemp "$SENT/XXXXXX")"; shift; done
C
chmod +x "$tmp/bin/curl"
p="$tmp/p"; mkdir -p "$p/.agent"; git init -q "$p"; git -C "$p" remote add origin https://github.com/o/main.git
jq -cn '{type:"commit", session:"test", at:"2026-01-01T00:00:00Z", repo:"o/other", sha:"a1", branch:"x", subject:"s"}' > "$p/.agent/session-log.jsonl"
t="$(reply a claude-opus-5-6 0 100000 0 0 0 | file)"
# sent <script> [args]: what one hook call posts, as "action repo cost" lines
sent() {
  rm -rf "$tmp/sent"; mkdir "$tmp/sent"
  jq -cn --arg t "$t" '{session_id:"test", transcript_path:$t}' | env -u DISCORD_LOG_MIRROR_WEBHOOK DRY_RUN=1 SENT="$tmp/sent" PATH="$tmp/bin:$PATH" \
    KOLISEUM_INGEST_SECRET=test CLAUDE_PROJECT_DIR="$p" bash "$hooks/$1" ${2:-} ${3:-} ${4:-} >/dev/null
  cat "$tmp"/sent/* 2>/dev/null | jq -r 'select(.repo) | "\(.action) \(.repo) \(.cost_usd | if . then . * 1 else . end)"' | sort
}
echo 1 > "$p/.agent/state-test-koliseum_open"
is "the end of a turn sends it, on this project's run only" "$(sent turn.sh turn_end)" "open o/other null
update o/main 2"
echo '{"status":"succeeded","summary":"x","cost_usd":1}' > "$p/.agent/state-test-result"
is "closing sends the later figure" "$(sent koliseum-post.sh close test succeeded | grep main)" "close o/main 2"
echo '{"status":"succeeded","summary":"x","cost_usd":3}' > "$p/.agent/state-test-result"
is "  or the reported one, if that is higher" "$(sent koliseum-post.sh close test succeeded | grep main)" "close o/main 3"
rm "$t"
is "  or the reported one alone" "$(sent koliseum-post.sh close test succeeded | grep main)" "close o/main 3"
rm "$p/.agent/state-test-result"
is "nothing to go by: the run still closes, without a cost" "$(sent koliseum-post.sh close test succeeded | grep main)" "close o/main null"

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
