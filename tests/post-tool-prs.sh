#!/usr/bin/env bash
# Checks that hooks/post-tool.sh records every pull request a command opens.
# Feeds the hook sample input; opens no PR and sends nothing.
# Usage: bash tests/post-tool-prs.sh [path to post-tool.sh]
# Run it as a command of its own: the live hook reads your output too, so typing a
# PR-creating command alongside it would record these sample URLs as real PRs.
hook="${1:-$(cd "$(dirname "$0")/.." && pwd)/hooks/post-tool.sh}"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
gh=https://github.com
fails=0

# check <name> <command> <output> <expected URLs, space separated> [times to run]
check() {
  local dir="$tmp/$RANDOM$RANDOM" got i
  mkdir -p "$dir"
  for i in $(seq "${5:-1}"); do
    jq -cn --arg c "$2" --arg o "$3" --arg d "$dir" \
      '{session_id:"test", tool_name:"Bash", cwd:$d, tool_input:{command:$c}, tool_response:{stdout:$o, stderr:""}}' \
      | env -u KOLISEUM_INGEST_SECRET -u DISCORD_LOG_MIRROR_WEBHOOK DRY_RUN=1 CLAUDE_PROJECT_DIR="$dir" \
        bash "$hook" >/dev/null
  done
  got="$(jq -r 'select(.type=="pr_opened") | .url' "$dir/.agent/session-log.jsonl" 2>/dev/null | paste -sd' ' -)"
  if [ "$got" = "$4" ]; then echo "PASS  $1"; else echo "FAIL  $1 (expected: ${4:-none})"; fails=$((fails + 1)); fi
  echo "      recorded: ${got:-none}"
}

create='gh pr create --title a --body b'
api='gh api repos/o/r/pulls -f title=a -f head=x -f base=main'
json() { printf '{\n  "url": "https://api.github.com/repos/o/r/pulls/%s",\n  "html_url": "%s/o/r/pull/%s",\n  "body": "Say \\"hi\\", follows %s/o/r/pull/99"\n}\n' "$1" "$gh" "$1" "$gh"; }

check "two with gh pr create" "$create && $create" "$gh/o/r/pull/1
$gh/o/r/pull/2" "$gh/o/r/pull/1 $gh/o/r/pull/2"
check "two with gh api, same repo" "$api; $api" "$(json 1; json 2)" "$gh/o/r/pull/1 $gh/o/r/pull/2"
check "two with gh api, different repos" "$api
gh api repos/o/s.x/pulls \\
  --method POST --input b.json" "$gh/o/r/pull/1
$gh/o/s.x/pull/2" "$gh/o/r/pull/1 $gh/o/s.x/pull/2"
check "two with gh api, repo in a loop variable" 'for r in o/r o/s; do gh api "repos/$r/pulls" -f title=a; done' \
  "$gh/o/r/pull/1
$gh/o/s/pull/2" "$gh/o/r/pull/1 $gh/o/s/pull/2"
check "one with gh api, repo typed in another letter case" "${api/o\/r/O\/R}" "$(json 1)" "$gh/o/r/pull/1"
check "gh pr create plus gh api" "$create; $api" "$gh/o/s/pull/1
$gh/o/r/pull/2" "$gh/o/s/pull/1 $gh/o/r/pull/2"
check "same URL printed twice" "$create" "$gh/o/r/pull/1
$gh/o/r/pull/1" "$gh/o/r/pull/1"
check "same command output seen twice" "$create" "$gh/o/r/pull/1" "$gh/o/r/pull/1" 2
check "one with gh pr create" "$create" "$gh/o/r/pull/1" "$gh/o/r/pull/1"
check "one with gh api, description links another PR" "$api" "$(json 1)" "$gh/o/r/pull/1"
check "none: create failed" "$create" "error: no commits between main and x" ""
check "none: listing PRs" "gh api repos/o/r/pulls" "$(json 1; json 2)" ""
check "none: listing PRs with filters" "gh api -X GET repos/o/r/pulls -f state=open" "$(json 1; json 2)" ""
check "none: unrelated command" "git status" "$gh/o/r/pull/1" ""

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
