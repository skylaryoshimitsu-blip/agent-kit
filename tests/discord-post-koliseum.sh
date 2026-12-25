#!/usr/bin/env bash
# Checks what discord-post.sh and koliseum-gate.sh send to Koliseum and to Discord,
# with each answer Koliseum can give. A stand-in curl keeps it; nothing leaves this machine.
# Usage: bash tests/discord-post-koliseum.sh
hooks="$(cd "$(dirname "$0")/.." && pwd)/hooks"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fails=0
mkdir "$tmp/bin" "$tmp/repo"
git init -q "$tmp/repo"; git -C "$tmp/repo" remote add origin https://github.com/o/main.git
cat > "$tmp/bin/curl" <<'C'
#!/usr/bin/env bash
to=discord; body=""; code=""
while [ $# -gt 0 ]; do
  case "$1" in
    http*ingest*) to=koliseum ;;
    http*mirror*) to=mirror ;;
    http*/channels/*) to=bot ;;
    -d|--data-binary) body="$2"; shift ;;
    --form-string) body="${2#payload_json=}"; shift ;;
    -w) code=1; shift ;;
  esac
  shift
done
[ "$body" = @- ] && body="$(cat)"
printf '%s' "$body" | jq -c --arg to "$to" '{to:$to} + .' >> "$SENT"
[ -n "$code" ] && printf 200
[ "$to" = koliseum ] && { [ "$ANSWER" = down ] && exit 22; printf '%s' "$ANSWER"; }
exit 0
C
chmod +x "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH" SENT="$tmp/sent" CLAUDE_PROJECT_DIR="$tmp/repo" KOLISEUM_INGEST_URL=http://x/ingest
export DISCORD_LOG_WEBHOOK=http://x/l DISCORD_APPROVALS_WEBHOOK=http://x/a DISCORD_REPORTS_WEBHOOK=http://x/r DISCORD_TEAM_WEBHOOK=http://x/t DISCORD_LESSONS_WEBHOOK=http://x/s
unset DISCORD_LOG_MIRROR_WEBHOOK DISCORD_BOT_TOKEN DISCORD_APPROVALS_CHANNEL_ID DRY_RUN

# run <answer> <script> <args...>: then `check` compares the places it reached.
run() { : > "$SENT"; ANSWER="$1"; export ANSWER; shift; (cd "$tmp/repo" && bash "$hooks/$1" "${@:2}" >/dev/null 2>&1); }
check() { # check <name> <expected> [jq program]
  local got; got="$(jq -rs "${3:-map(.to) | join(\" \")}" "$SENT")"
  if [ "$got" = "$2" ]; then echo "PASS  $1"; else echo "FAIL  $1: $got"; fails=$((fails + 1)); fi
}
yes='{"ok":true,"discord":true}' no='{"ok":true,"discord":false}' first='.[0] | "\(.kind) \(.repo) \(.body)"'

export KOLISEUM_INGEST_SECRET=test
run "$yes" discord-post.sh logs "hi";                     check "switched on: both" "koliseum discord"
check "kind and repo are filled in" "log o/main hi" "$first"
run "$no" discord-post.sh logs "hi";                      check "switched off: Koliseum only" "koliseum"
run down discord-post.sh logs "hi";                       check "no answer: Discord still gets it" "koliseum discord"
run '{"ok":false}' discord-post.sh logs "hi";             check "an older Koliseum: Discord still gets it" "koliseum discord"
run "$no" discord-post.sh team "hi";                      check "the team channel is never switched or kept" "discord"
run "$no" discord-post.sh logs --kind agents --repo o/two "hi"; check "kind and repo can be given" "agents o/two hi" "$first"
run "$yes" discord-post.sh approvals --discord-only "hi"; check "--discord-only" "discord"
run "$yes" discord-post.sh logs "TOKEN=abcdef";           check "secrets are redacted for both" "true" 'map(tostring | contains("abcdef") | not) | all'
run "$yes" discord-post.sh logs "$(head -c 5000 /dev/zero | tr '\0' x)"; check "Koliseum gets the long version" "5000" '.[0].body | length'
printf '%%PDF-1' > "$tmp/r.pdf"
run "$no" discord-post.sh reports --file "$tmp/r.pdf" "R"; check "a report's PDF goes along" "%PDF-1" '.[0].pdf | @base64d'
DISCORD_LOG_MIRROR_WEBHOOK=http://x/mirror run "$no" discord-post.sh logs "hi"; check "a client's mirror has no switch" "koliseum mirror"
DRY_RUN=1 run "$yes" discord-post.sh logs "hi";           check "a dry run sends nothing" ""

run '{"approval_id":"a1","discord":true}' koliseum-gate.sh spec "T";  check "gate: kept once, then posted" "koliseum discord"
run '{"approval_id":"a1","discord":false}' koliseum-gate.sh spec "T"; check "gate switched off" "koliseum"
run '{"approval_id":"a1"}' koliseum-gate.sh spec "T";                 check "gate, an older Koliseum" "koliseum discord"
run down koliseum-gate.sh spec "T";                                   check "gate not recorded: still posted" "koliseum koliseum discord"
export DISCORD_BOT_TOKEN=b DISCORD_APPROVALS_CHANNEL_ID=1
run '{"approval_id":"a1","discord":true}' koliseum-gate.sh spec "T";  check "gate with buttons" "koliseum bot"
run '{"approval_id":"a1","discord":false}' koliseum-gate.sh spec "T"; check "gate with buttons switched off" "koliseum"

unset KOLISEUM_INGEST_SECRET
run "$no" discord-post.sh logs "hi";                      check "without the secret: Discord only" "discord"

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
