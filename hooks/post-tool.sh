#!/usr/bin/env bash
# PostToolUse hook (all tools):
#  - announces the session in #logs on its first tool use
#  - posts commits (detected by HEAD changing), pushes, and opened PRs
#  - ends the turn when Golden pressed Stop on this session in Koliseum
source "$(dirname "$0")/lib.sh"
# Claude Code reads the stop from stdout, so nothing else may print there.
exec 3>&1 1>/dev/null

input="$(cat)"
sid="$(printf '%s' "$input" | jq -r '.session_id // "unknown"')"
tool="$(printf '%s' "$input" | jq -r '.tool_name // ""')"
# Last, whichever way this script ends, so the action just finished is recorded first.
trap 'koliseum_stop_if_asked "$sid" >&3' EXIT

# Log each PR once per session, under the repo in its URL. All are logged before
# anything is sent, so a slow network can't lose one to the hook's time limit.
record_prs() {
  local sid="$1" url repo new=""
  for url in $2; do
    grep -F '"pr_opened"' "$SESSION_LOG" 2>/dev/null | grep -F "\"$sid\"" | grep -qF "\"$url\"" && continue
    repo="$(printf '%s' "$url" | sed -E 's#https://github\.com/([^/]+/[^/]+)/pull/.*#\1#')"
    log_event "pr_opened" "$sid" "$(jq -cn --arg u "$url" --arg repo "$repo" '{url:$u, repo:$repo}')"
    new="$new $url"
  done
  [ -n "$new" ] || return 0
  for url in $new; do
    post logs --repo "$(printf '%s' "$url" | sed -E 's#https://github\.com/([^/]+/[^/]+)/pull/.*#\1#')" "🔀 PR opened: $url"
  done
  koliseum_update "$sid"
}

announce_if_needed "$sid"
koliseum_open_if_needed "$sid"

koliseum_heartbeat "$sid"

# A PR opened through a GitHub tool rather than the command line.
case "$tool" in *create_pull_request)
  url="$(printf '%s' "$input" | jq -r '.tool_response | tostring' | grep -oE 'https://github\.com/[^/ "\\]+/[^/ "\\]+/pull/[0-9]+' | head -1)"
  record_prs "$sid" "$url" ;;
esac

[ "$tool" = "Bash" ] || exit 0
cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // ""')"
case "$cmd" in *git*|*gh\ pr*|*gh\ api*) ;; *) exit 0 ;; esac
out="$(printf '%s' "$input" | jq -r '[.tool_response.stdout // "", .tool_response.stderr // ""] | join("\n")')"

ran_commit=""; ran_push=""
printf '%s' "$cmd" | grep -qE 'git( -C [^ ]+)?( -c [^ ]+)* commit' && ran_commit=1
printf '%s' "$cmd" | grep -qE 'git( -C [^ ]+)?( -c [^ ]+)* push' && ran_push=1

# Every checkout the command could have worked in: the project, the shell's
# folder, and any folder named by `cd` or `git -C`. One line per checkout.
cwd="$(printf '%s' "$input" | jq -r '.cwd // ""')"
dirs="$(
  { printf '%s\n%s\n' "$PROJECT_DIR" "$cwd"
    printf '%s' "$cmd" | grep -oE '(^|[;&|( ])(cd|git -C) +[^ ;&|)]+' | sed -E 's/^.*(cd|git -C) +//; s/^["'"'"']//; s/["'"'"']$//'
  } | while IFS= read -r d; do
    [ -n "$d" ] || continue
    case "$d" in /*) ;; "~"*) d="$HOME${d#\~}" ;; *) d="${cwd:-$PROJECT_DIR}/$d" ;; esac
    git -C "$d" rev-parse --show-toplevel 2>/dev/null
  done | awk '!seen[$0]++'
)"

while IFS= read -r dir; do
  [ -n "$dir" ] || continue
  repo="$(repo_name "$dir")"
  br="$(branch_name "$dir")"
  # The project keeps its plain state names; other checkouts get their own.
  key=""; [ "$dir" = "$PROJECT_DIR" ] || key="-$(printf '%s' "$dir" | cksum | cut -d' ' -f1)"
  prev_head="$(state_get "$sid" "head$key")"
  cur_head="$(head_sha "$dir")"

  # Commit: HEAD moved during a command that ran `git commit`.
  # Works regardless of -q, combined commands, or how output is printed.
  # A checkout seen for the first time has no earlier HEAD to compare with, so
  # there it counts only if the commit was made in the last two minutes.
  if [ -n "$ran_commit" ] && [ -n "$cur_head" ] && [ "$cur_head" != "$prev_head" ]; then
    age=$(( $(date +%s) - $(git -C "$dir" log -1 --format=%ct 2>/dev/null || echo 0) ))
    if [ -n "$prev_head" ] || [ "$age" -le 120 ]; then
      subj="$(git -C "$dir" log -1 --format=%s 2>/dev/null)"
      log_event "commit" "$sid" "$(jq -cn --arg sha "$cur_head" --arg b "$br" --arg s "$subj" --arg repo "$repo" '{sha:$sha, branch:$b, subject:$s, repo:$repo}')"
      post logs --repo "$repo" "📝 Committed \`$cur_head\` on \`$br\` (\`$repo\`) — $subj"
      koliseum_update "$sid"
    fi
  fi
  [ -n "$cur_head" ] && state_set "$sid" "head$key" "$cur_head"

  # Quiet push: no "x -> y" line to read below, so see whether the upstream moved.
  prev_up="$(state_get "$sid" "upstream$key")"
  cur_up="$(upstream_sha "$dir")"
  if [ -n "$ran_push" ] && [ -n "$prev_up" ] && [ "$cur_up" != "$prev_up" ] && [ -n "$cur_up" ] \
     && ! printf '%s' "$out" | grep -qE -- '->'; then
    log_event "push" "$sid" "$(jq -cn --arg sha "$cur_up" --arg b "$br" --arg repo "$repo" '{sha:$sha, branch:$b, repo:$repo}')"
    post logs --repo "$repo" "⬆️ Pushed \`$cur_up\` to \`$br\` (\`$repo\`)"
    koliseum_update "$sid"
  fi
  [ -n "$cur_up" ] && state_set "$sid" "upstream$key" "$cur_up"
done <<< "$dirs"

# Push: git prints "To <repo url>" and then one "x -> y" line per branch.
if [ -n "$ran_push" ]; then
  # Drop harmless push-negotiation noise ("expected 'acknowledgments'…") before judging.
  pout="$(printf '%s' "$out" | grep -vE "acknowledgments|push negotiation")"
  pushed="$(printf '%s\n' "$pout" | awk '
    /^To / { repo=$2; sub(/\.git$/, "", repo); n=split(repo, p, /[\/:]/); repo=p[n-1] "/" p[n]; next }
    repo != "" && / -> / && !/rejected|error/ { sub(/.* -> */, ""); split($0, b, " "); print repo "\t" b[1] }')"
  if [ -n "$pushed" ]; then
    while IFS="$(printf '\t')" read -r repo rb; do
      dir="$(while IFS= read -r d; do [ "$(repo_name "$d")" = "$repo" ] && { echo "$d"; break; }; done <<< "$dirs")"
      sha="$(git -C "${dir:-$PROJECT_DIR}" rev-parse --short "$rb" 2>/dev/null)"
      [ -n "$sha" ] || sha="$(head_sha "${dir:-$PROJECT_DIR}")"
      log_event "push" "$sid" "$(jq -cn --arg sha "$sha" --arg b "$rb" --arg repo "$repo" '{sha:$sha, branch:$b, repo:$repo}')"
      post logs --repo "$repo" "⬆️ Pushed \`$sha\` to \`$rb\` (\`$repo\`)"
    done <<< "$pushed"
    koliseum_update "$sid"
  elif printf '%s' "$pout" | grep -qE 'rejected|error: failed to push|denied|Authentication failed|could not read|returned error: 4[0-9][0-9]'; then
    post logs "❌ Push failed (\`$(repo_name)\`):
\`\`\`
$(printf '%s' "$pout" | grep -E 'rejected|error|fatal|hint' | head -8)
\`\`\`"
  fi
fi

# PRs opened by the command, which may open several. Each pattern below matches
# the PR URLs to read from the output.
pr_patterns=""
any_repo='[^/ "\\]+/[^/ "\\]+'
# `gh pr create` prints the new PR's URL...
printf '%s' "$cmd" | grep -qE 'gh pr create' && pr_patterns="$any_repo"
# ...and so does `gh api repos/<repo>/pulls` with fields to send (cloud sessions).
# Each `gh api` call is judged on its own, so one that only lists PRs is skipped.
endpoint='repos/[^ /]+(/[^ /]+)?/pulls["'"'"']?( |\\|$)'
while IFS= read -r call; do
  printf '%s' "$call" | grep -qE -- '( -f| -F|--field|--raw-field|--input|POST)' || continue
  printf '%s' "$call" | grep -qE -- '(-X|--method)[ =]?["'"'"']?GET' && continue
  prepo="$(printf '%s' "$call" | grep -oE "$endpoint" | head -1 | sed -E 's#^repos/(.*)/pulls.*#\1#; s#\.#\\.#g')"
  # A repo given as a shell variable or {owner}/{repo} isn't known here.
  case "$prepo" in *'$'*|*'{'*) prepo="$any_repo" ;; esac
  pr_patterns="$pr_patterns
$prepo"
done <<< "$(printf '%s' "$cmd" | tr '\n' ' ' | awk '{ gsub(/gh api/, "\n&"); print }' | grep -E "^gh api.*$endpoint")"

pr_patterns="$(printf '%s\n' "$pr_patterns" | grep . | paste -sd'|' -)"
if [ -n "$pr_patterns" ]; then
  # A PR's own title and description can link to other PRs, so leave them out.
  # GitHub accepts a repo name in any letter case and answers with its own spelling.
  record_prs "$sid" "$(printf '%s' "$out" | sed -E 's/"(title|body)": *"([^"\\]|\\.)*"//g' \
    | grep -oiE "https://github\.com/($pr_patterns)/pull/[0-9]+" | awk '!seen[$0]++')"
fi
exit 0
