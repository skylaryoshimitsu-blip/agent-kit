#!/usr/bin/env bash
# Records this agent-kit session as runs in Koliseum: one run per repo it works in.
#
# Called by the hooks when a session starts work, on each message and finished
# turn, on commits/pushes/PRs, and at the end. The ingest function upserts on
# (session, repo), so repeated posts update the same rows.
#
# Contract, like discord-post.sh: this NEVER fails a session. It is a silent
# no-op unless KOLISEUM_INGEST_SECRET is set, and every error is swallowed.
#
# A cloud session also sends its own id, so Koliseum can match the run to the task
# it started the session for.
#
# Usage: koliseum-post.sh <open|update|close> <session_id> [status]
#   open    this project's run only
#   update  this project's run, plus any other repo the session has worked in
#           since its runs last closed (finished ones are left alone)
#   close   the same runs, with a status (succeeded|failed|cancelled) and summary:
#           the one saved by koliseum-finish.sh, else one built from the log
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

url="${KOLISEUM_INGEST_URL:-$KOLISEUM_INGEST_DEFAULT}"
main_repo="$(repo_name)"
result="$(state_get "$sid" result)"
printf '%s' "$result" | jq -e . >/dev/null 2>&1 || result='{}'

# This session's commits, pushes and PRs. Events without a repo field are older
# ones, attributed to this project.
work='[]'
if [ -f "$SESSION_LOG" ]; then
  work="$(jq -cs --arg s "$sid" --arg r "$main_repo" \
    '[.[] | select(.session==$s and (.type=="commit" or .type=="push" or .type=="pr_opened"))
          | .repo = (.repo // $r)]
     # GitHub accepts a repo name in any letter case, so a clone and its PR can spell it
     # differently. One repo is one run: use the spelling of this project, else of the PR.
     | (([{repo:$r}] + map(select(.type=="pr_opened")) + .) | reverse
        | map({(.repo | ascii_downcase): .repo}) | add) as $names
     | map(.repo = $names[.repo | ascii_downcase])' "$SESSION_LOG" 2>/dev/null)"
  [ -n "$work" ] || work='[]'
fi

# Measured by report.py from the same log, for the work report Koliseum posts.
times='{}'
if [ "$action" = close ]; then
  times="$(CLAUDE_PROJECT_DIR="$PROJECT_DIR" python3 "$HOOK_DIR/report.py" data 2>/dev/null | jq -c --arg s "$sid" \
    'if .session==$s and .measured then {agent_seconds, hands_on_seconds} else {} end' 2>/dev/null)"
  [ -n "$times" ] || times='{}'
fi

# What the session has used so far. The figure given to koliseum-finish.sh is from the end
# of an earlier turn, so the larger of the two is the later one.
cost=null
if [ "$action" != open ]; then
  used="$(python3 "$HOOK_DIR/session_cost.py" "$(state_get "$sid" transcript)" 2>/dev/null)"
  cost="$(printf '%s' "$result" | jq -c --arg used "$used" \
    '[.cost_usd, ($used | tonumber? // null)] | max' 2>/dev/null)"
  [ -n "$cost" ] || cost=null
fi

repos="$main_repo"
if [ "$action" != "open" ]; then
  repos="$(printf '%s' "$work" | jq -r --arg r "$main_repo" --arg since "$(state_get "$sid" koliseum_closed_at)" \
    '([$r] + map(select(.at >= $since) | .repo)) | unique | .[]' 2>/dev/null)"
  [ -n "$repos" ] || repos="$main_repo"
fi

send() {
  # One run. The secret goes in a header via $VAR expansion, so it is never printed.
  local repo="$1" act="$action" branch="" head="" payload
  if [ "$repo" = "$main_repo" ]; then branch="$(branch_name)"; head="$(head_sha)"
  # Other repos have no "open" of their own; new work there (re)opens the run.
  elif [ "$act" = update ]; then act=open; fi
  payload="$(printf '%s' "$work" | jq -c \
    --arg a "$act" --arg s "$sid" --arg repo "$repo" --arg main "$main_repo" \
    --arg b "$branch" --arg h "$head" --arg status "$status" \
    --arg stopped "$(state_get "$sid" stopped)" --arg cloud "${CLAUDE_CODE_REMOTE_SESSION_ID:-}" --argjson result "$result" --argjson times "$times" --argjson cost "$cost" '
    map(select(.repo==$repo)) as $mine
    | ($mine | map(select(.type=="commit"))) as $commits
    | ($mine | map(select(.type=="pr_opened") | .url) | unique
       | map({number: (capture("/pull/(?<n>[0-9]+)").n | tonumber), url: .})) as $prs
    | ($mine | map(select(.branch)) | last // {}) as $last
    | (if $b == "" or $b == "?" then ($last.branch // "") else $b end) as $branch
    | (if $h == "" then ($last.sha // "") else $h end) as $head
    | {action:$a, session_id:$s, repo:$repo, prs:$prs,
       commits: ($commits | length),
       pushes: ($mine | map(select(.type=="push")) | length)}
    + (if $branch != "" then {branch:$branch} else {} end)
    + (if $head != "" then {head_sha:$head} else {} end)
    + (if $cloud != "" then {cloud_session_id:$cloud} else {} end)
    + (if $a != "close" then {} else $times +
        {status: $status,
         summary: ($result.summary // (
           ([if $stopped != "" then "Stopped from Koliseum." else "Ended without a written summary." end]
            + ($commits[-4:] | map("Commit: " + (.subject // .sha)))
            + (if ($prs | length) > 0
               then ["PRs opened: " + ($prs | map("#" + (.number | tostring)) | join(", "))]
               else [] end)
            + (if ($commits | length) == 0 and ($prs | length) == 0
               then ["No commits or PRs were made in this repo."] else [] end)
           ) | join("\n")))}
      end)
    # Cost covers the whole session, so it goes on one run only.
    + (if $repo == $main and $cost != null then {cost_usd: $cost} else {} end)
  ' 2>/dev/null)"
  [ -n "$payload" ] || return 0
  curl -fsS -m 6 -X POST "$url" \
    -H "content-type: application/json" \
    -H "x-ingest-secret: $KOLISEUM_INGEST_SECRET" \
    --data-binary "$payload" >/dev/null 2>&1 || true
}

# Side by side, with a short timeout, so a slow network never stalls a hook.
while IFS= read -r r; do [ -n "$r" ] && send "$r" & done <<< "$repos"
wait
exit 0
