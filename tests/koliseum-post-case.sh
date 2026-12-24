#!/usr/bin/env bash
# Checks that hooks/koliseum-post.sh reports one run per repo, however its name is
# spelled: GitHub accepts any letter case, so a clone and its PR can differ.
# A stand-in curl keeps what would be sent; nothing leaves this machine.
# Usage: bash tests/koliseum-post-case.sh [path to koliseum-post.sh]
hook="${1:-$(cd "$(dirname "$0")/.." && pwd)/hooks/koliseum-post.sh}"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fails=0
mkdir "$tmp/bin"
cat > "$tmp/bin/curl" <<'C'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do [ "$1" = --data-binary ] && printf '%s' "$2" > "$(mktemp "$SENT/XXXXXX")"; shift; done
C
chmod +x "$tmp/bin/curl"

# check <name> <expected "repo commits pushes prs" lines> <session log lines...>
check() {
  local name="$1" want="$2" dir="$tmp/$RANDOM$RANDOM" got; shift 2
  mkdir -p "$dir/.agent" "$dir/sent"
  git init -q "$dir"; git -C "$dir" remote add origin https://github.com/o/main.git
  printf '%s\n' "$@" | jq -c '. + {session:"test", at:"2026-01-01T00:00:00Z"}' > "$dir/.agent/session-log.jsonl"
  SENT="$dir/sent" PATH="$tmp/bin:$PATH" KOLISEUM_INGEST_SECRET=test CLAUDE_PROJECT_DIR="$dir" bash "$hook" close test succeeded
  got="$(cat "$dir"/sent/* | jq -r '"\(.repo) \(.commits) \(.pushes) \(.prs | length)"' | sort)"
  if [ "$got" = "$want" ]; then echo "PASS  $name"; else echo "FAIL  $name"; echo "$got"; fails=$((fails + 1)); fi
}

commit() { echo "{\"type\":\"commit\",\"repo\":\"$1\",\"sha\":\"a1\",\"branch\":\"x\",\"subject\":\"s\"}"; }
push() { echo "{\"type\":\"push\",\"repo\":\"$1\",\"sha\":\"a1\",\"branch\":\"x\"}"; }
pr() { echo "{\"type\":\"pr_opened\",\"repo\":\"$1\",\"url\":\"https://github.com/$1/pull/5\"}"; }

check "clone in small letters, PR as GitHub spells it" "O/App 1 1 1
o/main 0 0 0" "$(commit o/app)" "$(push o/app)" "$(pr O/App)"
check "this project spelled differently keeps its own name" "o/main 1 1 1" "$(commit O/Main)" "$(push o/main)" "$(pr O/Main)"
check "no PR yet: still one run" "o/app 2 0 0
o/main 0 0 0" "$(commit o/app)" "$(commit O/App)"
check "two different repos stay apart" "o/a 1 0 0
o/b 1 0 0
o/main 0 0 0" "$(commit o/a)" "$(commit o/b)"
check "an older event without a repo is this project's" "o/main 1 0 0" '{"type":"commit","sha":"a1","branch":"x","subject":"s"}'

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
