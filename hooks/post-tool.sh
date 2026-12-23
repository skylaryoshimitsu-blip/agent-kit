#!/usr/bin/env bash
# PostToolUse hook (all tools):
#  - announces the session in #logs on its first tool use
#  - posts commits (detected by HEAD changing), pushes, and opened PRs
source "$(dirname "$0")/lib.sh"

input="$(cat)"
sid="$(printf '%s' "$input" | jq -r '.session_id // "unknown"')"
tool="$(printf '%s' "$input" | jq -r '.tool_name // ""')"

# Log a PR once per session, under the repo in its URL.
record_pr() {
  local sid="$1" url="$2" repo
  [ -n "$url" ] || return 0
  grep -F '"pr_opened"' "$SESSION_LOG" 2>/dev/null | grep -F "\"$sid\"" | grep -qF "\"$url\"" && return 0
  repo="$(printf '%s' "$url" | sed -E 's#https://github\.com/([^/]+/[^/]+)/pull/.*#\1#')"
  log_event "pr_opened" "$sid" "$(jq -cn --arg u "$url" --arg repo "$repo" '{url:$u, repo:$repo}')"
  post logs "🔀 PR opened: $url"
  koliseum_update "$sid"
}

announce_if_needed "$sid"
koliseum_open_if_needed "$sid"

koliseum_heartbeat "$sid"

# A PR opened through a GitHub tool rather than the command line.
case "$tool" in *create_pull_request)
  url="$(printf '%s' "$input" | jq -r '.tool_response | tostring' | grep -oE 'https://github\.com/[^/ "\\]+/[^/ "\\]+/pull/[0-9]+' | head -1)"
  record_pr "$sid" "$url" ;;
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
      post logs "📝 Committed \`$cur_head\` on \`$br\` (\`$repo\`) — $subj"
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
    post logs "⬆️ Pushed \`$cur_up\` to \`$br\` (\`$repo\`)"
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
      post logs "⬆️ Pushed \`$sha\` to \`$rb\` (\`$repo\`)"
    done <<< "$pushed"
    koliseum_update "$sid"
  elif printf '%s' "$pout" | grep -qE 'rejected|error: failed to push|denied|Authentication failed|could not read|returned error: 4[0-9][0-9]'; then
    post logs "❌ Push failed (\`$(repo_name)\`):
\`\`\`
$(printf '%s' "$pout" | grep -E 'rejected|error|fatal|hint' | head -8)
\`\`\`"
  fi
fi

# PR opened with `gh pr create`, which prints the PR's URL...
if printf '%s' "$cmd" | grep -qE 'gh pr create'; then
  record_pr "$sid" "$(printf '%s' "$out" | grep -oE 'https://github\.com/[^/ ]+/[^/ ]+/pull/[0-9]+' | tail -1)"
# ...or with `gh api repos/<repo>/pulls` and fields to send (cloud sessions).
elif printf '%s' "$cmd" | grep -qE 'gh api' \
     && printf '%s' "$cmd" | grep -qE 'repos/[^ /]+/[^ /]+/pulls["'"'"']?( |\\|$)' \
     && printf '%s' "$cmd" | grep -qE -- '( -f| -F|--field|--raw-field|--input|POST)'; then
  prepo="$(printf '%s' "$cmd" | grep -oE 'repos/[^ /]+/[^ /]+/pulls["'"'"']?( |\\|$)' | head -1 | sed -E 's#repos/([^/]+/[^/]+)/pulls.*#\1#')"
  record_pr "$sid" "$(printf '%s' "$out" | grep -oE "https://github\.com/$prepo/pull/[0-9]+" | head -1)"
fi
exit 0
