#!/usr/bin/env bash
# agent-kit watcher — runs on your own computer; adds nothing to the client's repo.
#
# Every INTERVAL seconds during your working hours it checks the client repo on GitHub:
#   - your new PRs                  → Discord note to the reviewer: "ready for your review"
#   - your approval on a PR         → Discord note to the reviewer: "approved, ready to merge"
#   - reviewer feedback on your PRs → Claude addresses it (no size limit)
#   - reviewer comments on issues   → Claude answers, revises docs, or starts authorized work
#   - "@claude" from you/reviewer   → Claude handles the request (PRs and issues)
# Visibility (your #logs channel): a live status line edited every check, shift start/end,
# one decision line per comment, and start/finish lines for every Claude run.
# Usage limits: when Claude reports its usage limit, the watcher pauses and retries after.
# Discord replies (needs DISCORD_BOT_TOKEN + DISCORD_APPROVALS_CHANNEL_ID + OWNER_DISCORD_ID):
#   in your #approvals channel —  "#17 approved", "#17 <instructions>", or reply to a watcher
#   message mentioning #17 · "send" / "edit: <changes>" / "skip" for a progress-report draft
#   · "report now" to draft one immediately, or "report now from <start> to <end>" for a set
#   period. Only your own messages are read.
# Progress reports: drafted after every REPORT_EVERY_SHIFTS-th shift, shown to you in #approvals,
#   posted to DISCORD_EOD_WEBHOOK only when you reply "send".
#
# Usage:  bash watch.sh <name>          (reads ~/.agent-kit/watch/<name>.conf)
#         bash watch.sh <name> --once   (one check, then exit — for testing)
#         bash watch.sh <name> --sync-now  (one check now, even outside working hours — use it
#                                          after you finish manual work, so the watcher takes over
#                                          from exactly that point)
set -uo pipefail

KIT="$(cd "$(dirname "$0")/.." && pwd)"
NAME="${1:-}"; [ -z "$NAME" ] && { echo "usage: watch.sh <name> [--once]" >&2; exit 2; }
ONCE=0; FORCE=0
[ "${2:-}" = "--once" ] && ONCE=1
[ "${2:-}" = "--sync-now" ] && { ONCE=1; FORCE=1; }
HOME_DIR="${AGENT_KIT_HOME:-$HOME/.agent-kit}"
CONF="$HOME_DIR/watch/$NAME.conf"
[ -f "$CONF" ] || { echo "missing config: $CONF (copy watch/example.conf)" >&2; exit 2; }
# shellcheck disable=SC1090
source "$CONF"
[ -f "$HOME_DIR/secrets.env" ] && { set -a; source "$HOME_DIR/secrets.env"; set +a; }

: "${REPO:?}" "${LOCAL_PATH:?}" "${OWNER:?}" "${REVIEWER:?}" "${REVIEWER_DISCORD_ID:?}"
INTERVAL="${INTERVAL:-150}"
HOURS="${HOURS:-00-24}"                 # local hours, e.g. 22-07 (wraps past midnight)
DAYS="${DAYS:-1,2,3,4,5,6,7}"           # local weekdays a shift starts on (1=Mon)
ISSUES="${ISSUES:-}"                    # issue numbers always watched, e.g. "2"
DISCORD_APPROVALS_CHANNEL_ID="${DISCORD_APPROVALS_CHANNEL_ID:-}"
OWNER_DISCORD_ID="${OWNER_DISCORD_ID:-}"
REPORT_EVERY_SHIFTS="${REPORT_EVERY_SHIFTS:-0}"   # 0 = no progress reports
LIMIT_HANG_SECS="${LIMIT_HANG_SECS:-300}"         # stop a run stuck after a usage-limit message
REPORT_DIR="${REPORT_DIR:-$HOME_DIR/reports/$NAME}"
DISCORD_API="${DISCORD_API:-https://discord.com/api/v10}"
PROFILE="${PROFILE:-$HOME_DIR/profiles/$NAME.yaml}"
STATE_DIR="$HOME_DIR/watch/state"; LOG_DIR="$HOME_DIR/watch/logs"
mkdir -p "$STATE_DIR" "$LOG_DIR" "$REPORT_DIR"
STATE="$STATE_DIR/$NAME.json"
GH="${GH_BIN:-gh}"; CLAUDE="${CLAUDE_BIN:-claude}"
# The review gate (gate/gate.py), when it is set up for this project.
gate_on() { [ -f "$HOME_DIR/gate/$NAME.json" ]; }
gate_tick() {  # check in with Koliseum, and look for reviewer answers; in the background
  gate_on && [ "${DRY_RUN:-0}" != 1 ] || return 0
  python3 "$KIT/gate/gate.py" tick "$NAME" "$1" "$HOURS" "$DAYS" >> "$LOG_DIR/gate-$NAME.log" 2>&1 &
}

log() { printf '%s %s\n' "$(date '+%H:%M:%S')" "$*" | tee -a "$LOG_DIR/$NAME-$(date +%Y-%m-%d).log" >&2; }
# Discord posts never write to stdout (gather_target's stdout is the work list).
team() { bash "$KIT/hooks/discord-post.sh" team --mention "$REVIEWER_DISCORD_ID" "$1" >&2; }
mine() { bash "$KIT/hooks/discord-post.sh" "$1" "$2" >&2; }
short() { printf '%s' "$1" | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g' | cut -c1-80; }
hm() { date -r "$1" '+%-I:%M %p' 2>/dev/null || date -d "@$1" '+%-I:%M %p'; }
ymd() { date -r "$1" '+%Y-%m-%d' 2>/dev/null || date -d "@$1" '+%Y-%m-%d'; }
when() { if [ "$(ymd "$1")" = "$(date +%Y-%m-%d)" ]; then hm "$1"; else echo "$(hm "$1") tomorrow"; fi; }

# --- working hours -------------------------------------------------------
in_hours() {
  [ "$FORCE" = 1 ] && return 0
  local h d start end prev
  h=$((10#$(date +%H))); d=$(date +%u)
  start=$((10#${HOURS%-*})); end=$((10#${HOURS#*-}))
  if [ "$start" -lt "$end" ]; then
    [ "$h" -ge "$start" ] && [ "$h" -lt "$end" ] && [[ ",$DAYS," == *",$d,"* ]]
  else
    prev=$(( d == 1 ? 7 : d - 1 ))
    { [ "$h" -ge "$start" ] && [[ ",$DAYS," == *",$d,"* ]]; } || \
    { [ "$h" -lt "$end" ] && [[ ",$DAYS," == *",$prev,"* ]]; }
  fi
}

# --- one copy at a time ----------------------------------------------------
# Two copies of the same watcher overwrite each other's state file. The lock holds the
# owner's PID; one left by a copy that has died is taken over.
LOCK="$STATE_DIR/$NAME.lock"
lock_owner_alive() {
  local p; p="$(cat "$LOCK" 2>/dev/null)"
  [[ "$p" =~ ^[0-9]+$ ]] && kill -0 "$p" 2>/dev/null || return 1
  [[ "$(ps -p "$p" -o args= 2>/dev/null) " == *"watch.sh $NAME "* ]]   # not a reused PID
}
take_lock() {
  lock_owner_alive && return 1
  rm -f "$LOCK"
  ( set -C; echo $$ > "$LOCK" ) 2>/dev/null || return 1
  sleep 1; [ "$(cat "$LOCK" 2>/dev/null)" = $$ ]   # two copies starting together: one wins
}
waiting=0
until take_lock; do
  [ "$waiting" = 1 ] || log "another copy of watcher '$NAME' is running (pid $(cat "$LOCK" 2>/dev/null)); not starting a second one"
  [ "$ONCE" = 1 ] && exit 1
  waiting=1; sleep 30   # wait instead of exiting: launchd would restart it every 10 seconds
done
trap '[ "$(cat "$LOCK" 2>/dev/null)" = $$ ] && rm -f "$LOCK"' EXIT

# --- state ---------------------------------------------------------------
[ -f "$STATE" ] || echo '{}' > "$STATE"
st_jq() { jq "$@" "$STATE" > "$STATE.tmp" && mv "$STATE.tmp" "$STATE"; }
st_jq '.seen //= [] | .noticed //= [] | .announced //= [] | .approved //= [] | .bootstrapped //= false | .since //= ""
       | .issues_bootstrapped //= false | .fails //= {} | .inflight //= null | .paused_until //= 0
       | .on_shift //= false | .shift //= {comments: 0, runs: 0, notes: 0} | .status_msg //= ""
       | .discord_after //= "" | .held //= [] | .cmds //= [] | .report //= {shifts: 0, draft: ""}'
st_get() { jq -r "$1" "$STATE"; }
# any(...) behaves the same in every jq version (index() on arrays differs between versions).
st_has() { jq -e --arg k "$1" --arg v "$2" '(.[$k] // []) | any(.[]; . == $v)' "$STATE" >/dev/null; }
st_add() { st_jq --arg k "$1" --arg v "$2" '.[$k] += [$v] | .[$k] |= unique'; }
st_count() { st_jq --arg k "$1" '.shift[$k] = ((.shift[$k] // 0) + 1)'; }
# Count a comment once, even if it waits across several checks before it's handled.
note_comment() { st_has noticed "$1" || { st_add noticed "$1"; st_count comments; }; }

trivial() {
  local b; b="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
  [ -z "$b" ] && return 0
  [[ "$b" =~ ^(thanks|thank\ you|thx|ty|lgtm|looks\ good|looks\ good\ to\ me|nice|great|perfect|ok|okay|approved|merged|done)[[:space:][:punct:]]*$ ]] && return 0
  printf '%s' "$b" | grep -qE '[a-z0-9]' || return 0
  return 1
}

# --- notes that wait for CI -------------------------------------------------
# With the review gate on, the reviewer is told a PR is ready only once its CI has passed.
hold_note() { st_jq --arg n "$1" --arg t "$2" --argjson at "$(date +%s)" '.held += [{n: $n, text: $t, at: $at, told: false}]'; }

# CI on a PR's newest commit: pass, fail, pending, none, or unknown (GitHub not reached).
ci_state() {
  local sha
  sha="$($GH api "repos/$REPO/pulls/$1" --jq .head.sha 2>>"$LOG_DIR/gh.err")" && [ -n "$sha" ] || { echo unknown; return; }
  $GH api "repos/$REPO/commits/$sha/check-runs?per_page=100" 2>>"$LOG_DIR/gh.err" | jq -r '
    .check_runs | if length == 0 then "none"
      elif any(.[]; .status == "completed" and (.conclusion | IN("success", "neutral", "skipped") | not)) then "fail"
      elif all(.[]; .status == "completed") then "pass" else "pending" end' 2>/dev/null | grep . || echo unknown
}

release_held() {
  local held h n text at ci
  held="$(st_get '.held | length')"; [ "$held" -gt 0 ] || return 0
  while IFS= read -r h; do
    n="$(jq -r .n <<<"$h")"; text="$(jq -r .text <<<"$h")"; at="$(jq -r .at <<<"$h")"
    ci="$(ci_state "$n")"
    # Some changes start no CI at all: after 10 minutes without any, there is nothing to wait for.
    if [ "$ci" = pass ] || { [ "$ci" = none ] && [ $(( $(date +%s) - at )) -ge 600 ]; }; then
      team "$text"; st_count notes; log "CI $ci on #$n: sent the held note"
      st_jq --argjson h "$h" '.held -= [$h]'
    elif [ "$ci" = fail ] && [ "$(jq -r .told <<<"$h")" = false ]; then
      st_jq --argjson h "$h" '.held |= map(if . == $h then .told = true else . end)'
      DISCORD_APPROVALS_CHANNEL_ID="$DISCORD_APPROVALS_CHANNEL_ID" bash "$KIT/hooks/discord-post.sh" approvals --bot "❓ CI failed on PR #$n, so I'm holding the note to $REVIEWER. It goes out when CI passes. To send it now, reply: \`#$n send the ready note\`
https://github.com/$REPO/pull/$n" >&2
    fi
  done <<< "$(jq -c '.held[]' "$STATE")"
}

# --- live status message (edited in place) --------------------------------
status() {  # live status line, edited in place in #logs (and in the mirror, if set)
  local text="$1"
  if [ "${DRY_RUN:-0}" = 1 ]; then echo "[status] $text" >&2; return; fi
  status_one "${DISCORD_LOG_WEBHOOK:-}" status_msg "$text"
  status_one "${DISCORD_LOG_MIRROR_WEBHOOK:-}" status_msg_mirror "$text"
}
status_one() {  # status_one <webhook url> <state key> <text>
  local url="$1" key="$2" text="$3" id payload resp
  [ -z "$url" ] && return
  payload="$(jq -n --arg c "$text" '{content: $c, allowed_mentions: {parse: []}}')"
  id="$(st_get ".$key // empty")"
  if [ -n "$id" ] && curl -sf --max-time 10 -X PATCH -H 'Content-Type: application/json' \
       -d "$payload" "$url/messages/$id" >/dev/null 2>&1; then return; fi
  resp="$(curl -sf --max-time 10 -H 'Content-Type: application/json' -d "$payload" "$url?wait=true" 2>/dev/null)" || return
  id="$(printf '%s' "$resp" | jq -r '.id // empty')"
  [ -n "$id" ] && st_jq --arg k "$key" --arg i "$id" '.[$k] = $i'
}

# --- Claude runs (one at a time, in the background) ----------------------
prompt_for() {
  local kind="$1" n="$2" text="${3:-}"
  case "$kind" in
    discord)  echo "Golden replied on Discord about #$n in $REPO: \"$text\". Read #$n with gh (PR or issue). If this approves a plan posted there (a comment starting 'Plan (waiting for Golden's approval)'), implement that plan with any changes he gave. Otherwise treat his message as the instruction for #$n and carry it out, following the agent-kit rules." ;;
    report)   echo "Write the next progress report by following $KIT/.claude/commands/progress-report.md. Previous report: $REPORT_DIR/last.md. Save the draft to $REPORT_DIR/draft.md. Do not post it anywhere.$( [ -n "$text" ] && printf ' Golden set the reporting period: "%s". Use exactly that window instead of the default (start and end as he wrote them; times without a zone are in the previous report'"'"'s time zone), gather facts only from inside it, and show it as the report'"'"'s period.' "$text")" ;;
    report-edit) echo "Golden asked for changes to the progress-report draft at $REPORT_DIR/draft.md: \"$text\". Apply exactly those changes, keep everything else and the format unchanged, and save the file in place. Do not post it anywhere." ;;
    feedback) echo "Address @$REVIEWER's new feedback on PR #$n in $REPO by following $KIT/.claude/commands/address-feedback.md. Check out the PR branch first with \`gh pr checkout $n\`." ;;
    issue)    echo "Address @$REVIEWER's new comment(s) on issue #$n in $REPO by following $KIT/.claude/commands/address-issue.md." ;;
    request)  echo "Handle the new @claude request on #$n in $REPO (read the conversation with gh; it may be a PR or an issue). If it approves a plan you posted earlier there (a comment starting 'Plan (waiting for Golden's approval)'), implement that plan with any changes Golden asked for. Otherwise follow $KIT/.claude/commands/fix.md or feature.md as fits; any code change goes on a branch with a PR." ;;
  esac
}

launch() {
  local kind="$1" n="$2" ids="$3" text="${4:-}" from="${5:-github}" ts runlog rcfile task
  ts="$(date +%Y%m%d-%H%M%S)"; runlog="$LOG_DIR/run-$NAME-$ts-$n.log"; rcfile="$STATE_DIR/$NAME-$ts.rc"
  local outbox="$STATE_DIR/$NAME-$ts.outbox.json"
  task="$(prompt_for "$kind" "$n" "$text")"
  (
    cd "$LOCAL_PATH" || { echo 90 > "$rcfile"; exit; }
    git fetch -q origin >/dev/null 2>&1
    "$CLAUDE" -p "$task
Project profile: $PROFILE (owner type client; reviewer $REVIEWER, Discord ID $REVIEWER_DISCORD_ID).
Discord: do NOT run discord-post.sh yourself (it is blocked in this run). Wherever the instructions say to post with discord-post.sh, add the message to the outbox file $outbox instead: a JSON array of objects {\"channel\": \"logs\"|\"team\"|\"approvals\", \"mention\": true|false, \"text\": \"...\"} (mention:true pings $REVIEWER, team channel only). Rewrite the whole file each time with every message so far, oldest first. The watcher posts new entries every few minutes while you work, so add each message as soon as it applies (🚀 before starting work, 🔎 decisions as you make them).
Lessons: bash $KIT/hooks/lessons.sh search \"<error>\".
You are running headless from Golden's watcher: skip Section 1 step 0 (hooks check). There is no size limit on the work. Post a one-line decision to #logs for every comment you look at, starting with 🔎. If something only Golden can provide blocks you, post it to #approvals and stop.
No attribution footers: never add \"Generated with Claude Code\", \"Co-Authored-By: Claude\", or session links to commits, PRs, or comments.
Never approve or merge a pull request, never call the merge API, never print secret values." \
      --append-system-prompt "$(cat "$KIT/CLAUDE.md")" \
      --settings '{"attribution":{"commit":"","pr":""}}' \
      --permission-mode acceptEdits \
      --add-dir "$STATE_DIR" \
      --allowedTools "Read,Edit,Write,Glob,Grep,Bash(git:*),Bash(gh pr view:*),Bash(gh pr diff:*),Bash(gh pr checkout:*),Bash(gh pr comment:*),Bash(gh pr create:*),Bash(gh pr checks:*),Bash(gh run view:*),Bash(gh api:*),Bash(gh issue view:*),Bash(gh issue comment:*),Bash(npm:*),Bash(npx:*),Bash(pnpm:*),Bash(node:*),Bash(python3:*),Bash(python:*),Bash(pytest:*),Bash(pip:*),Bash(bash $KIT/hooks/:*),Bash(jq:*),Bash(ls:*),Bash(cat:*),Bash(mkdir:*)" \
      --disallowedTools "Bash(gh pr merge:*),Bash(gh pr review:*),Bash(gh api -X PUT:*),Bash(gh api --method PUT:*),Bash(git push --force:*),Bash(git push -f:*),Bash(git push origin main:*)" \
      > "$runlog" 2>&1
    echo $? > "$rcfile"
  ) &
  local pid=$!
  st_jq --arg k "$kind" --arg n "$n" --arg ids "$ids" --argjson pid "$pid" --arg log "$runlog" --arg rc "$rcfile" \
        --arg from "$from" --argjson t "$(date +%s)" --arg ob "$outbox" '.inflight = {kind: $k, n: $n, ids: $ids, pid: $pid, log: $log, rc: $rc, started: $t, from: $from, outbox: $ob, posted: 0}'
  st_count runs
  log "started claude for #$n ($kind), pid $pid"
  case "$kind" in
    report) mine logs "📝 Drafting the progress report" ;;
    report-edit) mine logs "📝 Applying your edits to the report draft" ;;
    *) mine logs "▶️ Working on #$n ($kind) — $REPO" ;;
  esac
}

limit_hit() { grep -qiE 'usage limit|limit reached|rate limit|hit your .*limit|out of usage credits|limit will reset|resets at' "$1" 2>/dev/null; }
# Reset time from Claude's message, e.g. "resets 5:20am (Asia/Manila)" → epoch: the first
# occurrence after the message was written (the run log's last change), not after now. A
# reset that has already passed by the time the watcher reads it means "retry now".
mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }
limit_reset_epoch() {
  local t e now ref; now="$(date +%s)"
  ref="$(mtime "$1")"; [ -n "$ref" ] || ref="$now"
  t="$(grep -oiE 'resets? (at )?[0-9]{1,2}(:[0-9]{2})? ?[ap]m' "$1" | tail -1 | grep -oiE '[0-9]{1,2}(:[0-9]{2})? ?[ap]m' | tr -d ' ' | tr '[:lower:]' '[:upper:]')"
  [ -n "$t" ] || return 1
  [[ "$t" == *:* ]] || t="${t%??}:00${t: -2}"
  e="$(date -j -f '%Y-%m-%d %I:%M%p' "$(date +%Y-%m-%d) $t" +%s 2>/dev/null || date -d "$(date +%Y-%m-%d) $t" +%s 2>/dev/null)" || return 1
  [ -n "$e" ] || return 1
  # "today" is the watcher's today; move it to the first occurrence after the message.
  while [ "$e" -le "$ref" ]; do e=$((e + 86400)); done
  while [ $((e - 86400)) -gt "$ref" ]; do e=$((e - 86400)); done
  echo $((e + 120))   # two minutes of slack after the reset (may be in the past: retry now)
}
# Last meaningful lines of a run log, short enough for one Discord line.
fail_reason() { grep -v '^[[:space:]]*$' "$1" 2>/dev/null | tail -3 | tr '\n' ' ' | cut -c1-300; }

# Post the run's new outbox messages (Claude writes them; the watcher sends them).
flush_outbox() {
  local ob posted total i ch men tx
  ob="$(st_get '.inflight.outbox // empty')"; [ -n "$ob" ] && [ -s "$ob" ] || return 0
  jq -e 'type == "array"' "$ob" >/dev/null 2>&1 || return 0   # half-written; try next check
  posted="$(st_get '.inflight.posted // 0')"; total="$(jq length "$ob")"
  i="$posted"
  while [ "$i" -lt "$total" ]; do
    ch="$(jq -r --argjson i "$i" '.[$i].channel // "logs"' "$ob")"
    men="$(jq -r --argjson i "$i" '.[$i].mention // false' "$ob")"
    tx="$(jq -r --argjson i "$i" '.[$i].text // ""' "$ob")"
    if [ -n "$tx" ]; then
      case "$ch" in
        team) if [ "$men" = true ] && gate_on && [[ "$tx" =~ PR\ #([0-9]+) ]]; then hold_note "${BASH_REMATCH[1]}" "$tx"
              elif [ "$men" = true ]; then team "$tx"; st_count notes; else bash "$KIT/hooks/discord-post.sh" team "$tx" >&2; fi ;;
        approvals) mine approvals "$tx" ;;
        *) mine logs "$tx" ;;
      esac
    fi
    i=$((i + 1))
  done
  st_jq --argjson p "$total" 'if .inflight then .inflight.posted = $p else . end'
}

finish_inflight() {
  [ "$(st_get '.inflight != null')" = true ] || return 0
  # A record without these can't be followed up and would crash every check. Drop it: its
  # work is still queued (or its comments still unseen), so it is picked up again.
  if ! jq -e '.inflight | (.pid|type) == "number" and (.started|type) == "number" and ([.n, .kind, .log, .rc] | all(type == "string"))' "$STATE" >/dev/null 2>&1; then
    log "dropped a damaged in-progress record: $(jq -c .inflight "$STATE")"
    st_jq '.inflight = null'
    mine logs "🩹 The in-progress job record for $REPO was damaged, so I cleared it. Unfinished work will be picked up again."
    return 0
  fi
  flush_outbox
  local pid rcfile runlog n kind ids started rc mins from
  from="$(st_get '.inflight.from // "github"')"
  pid="$(st_get .inflight.pid)"; rcfile="$(st_get .inflight.rc)"; runlog="$(st_get .inflight.log)"
  n="$(st_get .inflight.n)"; kind="$(st_get .inflight.kind)"; ids="$(st_get .inflight.ids)"; started="$(st_get .inflight.started)"
  if [ ! -f "$rcfile" ]; then
    if kill -0 "$pid" 2>/dev/null; then
      # Claude sometimes prints its usage-limit message and then never exits, which would
      # hold the queue forever. If the log shows the limit and hasn't changed for
      # LIMIT_HANG_SECS, stop Claude; its wrapper then records the exit code and the
      # normal pause-and-retry below takes over on the next check.
      local quiet; quiet=$(( $(date +%s) - $(mtime "$runlog" || date +%s) ))
      if limit_hit "$runlog" && [ "$quiet" -ge "$LIMIT_HANG_SECS" ] && ! st_has limit_stopped "$pid"; then
        st_add limit_stopped "$pid"
        pkill -TERM -P "$pid" 2>/dev/null || true
        log "run for #$n hit the usage limit and stopped responding; stopped it (pause and retry follow)"
        mine logs "⏹ Run for #$n hit the Claude usage limit and stopped responding — stopped it; pausing and retrying automatically."
      fi
      return 1                                 # still running (or stopping)
    fi
    rc=99                                      # died without an exit code (e.g. Mac restarted)
  else
    rc="$(cat "$rcfile")"; rm -f "$rcfile"
  fi
  local ob; ob="$(st_get '.inflight.outbox // empty')"; [ -n "$ob" ] && rm -f "$ob"
  mins=$(( ( $(date +%s) - started ) / 60 ))
  st_jq '.inflight = null'
  if [ "$rc" = 0 ]; then
    for id in $ids; do st_add seen "$id"; done
    st_jq --arg n "$n" 'del(.fails[$n])'
    [ "$from" = cmd ] && st_jq '.cmds = .cmds[1:]'
    log "finished #$n ($kind) in ${mins}m"
    if [ "$kind" = report ] || [ "$kind" = report-edit ]; then post_draft
    else mine logs "✅ Finished #$n ($kind) in ${mins}m"; fi
  elif [ "$rc" = 99 ]; then
    log "run for #$n stopped before finishing (watcher restarted or computer slept); will retry"
    mine logs "↩️ Run for #$n was interrupted (watcher restarted or computer slept) — retrying on the next check."
  elif limit_hit "$runlog"; then
    local until epoch
    epoch="$(grep -oE 'limit reached\|[0-9]{10}' "$runlog" | tail -1 | cut -d'|' -f2)"
    [ -n "$epoch" ] || epoch="$(limit_reset_epoch "$runlog")"
    until="${epoch:-$(( $(date +%s) + 3600 ))}"
    if [ "$until" -le "$(date +%s)" ]; then
      st_jq '.paused_until = 0'
      log "usage limit was hit but has already reset; retrying #$n now"
      mine logs "↩️ Claude hit its usage limit on #$n, but the limit has already reset — retrying now."
    else
      st_jq --argjson u "$until" '.paused_until = $u'
      log "usage limit reached; pausing until $(when "$until")"
      mine logs "⏸ Claude usage limit reached — pausing until $(when "$until"), then retrying #$n automatically."
    fi
  else
    local f why; f="$(jq -r --arg n "$n" '(.fails[$n] // 0) + 1' "$STATE")"
    why="$(fail_reason "$runlog")"; [ -n "$why" ] || why="no output (exit code $rc)"
    st_jq --arg n "$n" --argjson f "$f" '.fails[$n] = $f'
    log "run for #$n failed with code $rc (attempt $f): $why"
    if [ "$f" -ge 3 ]; then
      for id in $ids; do st_add seen "$id"; done
      [ "$from" = cmd ] && st_jq '.cmds = .cmds[1:]'
      mine approvals "❌ Watcher gave up on $REPO #$n after 3 failed runs.
Last error: \`$why\`
To retry, reply here: \`#$n continue where you left off\`. Full log: $runlog"
    else
      mine logs "⚠️ Run for #$n failed (attempt $f of 3) — retrying on the next check.
Error: \`$why\`"
    fi
  fi
}


# --- progress reports ------------------------------------------------------
post_draft() {
  local d="$REPORT_DIR/draft.md"
  [ -s "$d" ] || { mine approvals "⚠️ The report draft came out empty — reply \`report now\` to try again."; return; }
  st_jq '.report.draft = "ready"'
  local head; head="$(head -c 1200 "$d")"
  bash "$KIT/hooks/discord-post.sh" approvals --file "$d" "📝 **Progress report draft ready** — full draft attached.

$head
…

Reply here: \`send\` to post it to #eod-reports-48-hours · \`edit: <your changes>\` · \`skip\`" >&2
  log "report draft posted for approval"
}

send_report() {
  local d="$REPORT_DIR/draft.md" url="${DISCORD_EOD_WEBHOOK:-}" chunk="" line
  [ "$(st_get .report.draft)" = ready ] && [ -s "$d" ] || { mine approvals "There's no report draft waiting. Reply \`report now\` to draft one."; return; }
  [ -n "$url" ] || [ "${DRY_RUN:-0}" = 1 ] || { mine approvals "⚠️ DISCORD_EOD_WEBHOOK isn't set in ~/.agent-kit/secrets.env, so the report wasn't posted."; return; }
  # Post exactly as written, split at line breaks to stay under Discord's 2000-character limit.
  post_eod() {
    [ -z "$1" ] && return
    if [ "${DRY_RUN:-0}" = 1 ]; then printf '[eod] %s\n' "$(printf '%s' "$1" | head -1)" >&2; return; fi
    jq -n --arg c "$1" '{content: $c, allowed_mentions: {parse: []}}' | \
      curl -sS --max-time 15 -H 'Content-Type: application/json' -d @- "$url" >/dev/null 2>&1
    sleep 1
  }
  while IFS= read -r line || [ -n "$line" ]; do
    if [ $(( ${#chunk} + ${#line} + 1 )) -gt 1900 ]; then post_eod "$chunk"; chunk=""; fi
    chunk="${chunk:+$chunk
}$line"
  done < "$d"
  post_eod "$chunk"
  cp "$d" "$REPORT_DIR/last.md"
  cp "$d" "$REPORT_DIR/sent-$(date +%Y%m%d-%H%M).md"
  rm -f "$d"
  st_jq '.report.draft = "" | .report.shifts = 0'
  mine logs "📤 Progress report posted to #eod-reports-48-hours."
  log "report sent"
}

queue_cmd() {  # queue_cmd <type> <n> <text>
  st_jq --arg t "$1" --arg n "$2" --arg x "${3:-}" '.cmds += [{type: $t, n: $n, text: $x}]'
}

# --- Discord replies (read with the bot; only Golden's messages) ------------
dapi() { curl -sf --max-time 15 -H "Authorization: Bot ${DISCORD_BOT_TOKEN:-}" "$@"; }
react() { dapi -X PUT -H 'Content-Length: 0' "$DISCORD_API/channels/$DISCORD_APPROVALS_CHANNEL_ID/messages/$1/reactions/%E2%9C%85/@me" >/dev/null 2>&1 || true; }

poll_discord() {
  [ -n "${DISCORD_BOT_TOKEN:-}" ] && [ -n "$DISCORD_APPROVALS_CHANNEL_ID" ] && [ -n "$OWNER_DISCORD_ID" ] || return 0
  local after msgs
  after="$(st_get .discord_after)"
  if [ -z "$after" ]; then
    # First run: start from the latest message; never act on older ones.
    msgs="$(dapi "$DISCORD_API/channels/$DISCORD_APPROVALS_CHANNEL_ID/messages?limit=1")" || { log "discord read failed (check bot token / channel ID)"; return 0; }
    after="$(jq -r '.[0].id // "0"' <<<"$msgs")"; st_jq --arg a "$after" '.discord_after = $a'
    return 0
  fi
  msgs="$(dapi "$DISCORD_API/channels/$DISCORD_APPROVALS_CHANNEL_ID/messages?after=$after&limit=50")" || { log "discord read failed"; return 0; }
  [ "$(jq length <<<"$msgs")" -gt 0 ] || return 0
  # Oldest first; snowflake IDs are compared by timestamp to avoid number precision issues.
  st_jq --arg a "$(jq -r 'sort_by(.timestamp) | last | .id' <<<"$msgs")" '.discord_after = $a'
  while IFS= read -r m; do
    [ -z "$m" ] && continue
    local id text low ref n
    id="$(jq -r .id <<<"$m")"; text="$(jq -r .content <<<"$m")"
    low="$(printf '%s' "$text" | tr '[:upper:]' '[:lower:]' | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
    ref="$(jq -r '.referenced_message.content // ""' <<<"$m")"
    n="$(printf '%s' "$text" | grep -oE '#[0-9]+' | head -1 | tr -d '#')"
    [ -z "$n" ] && n="$(printf '%s' "$ref" | grep -oE '#[0-9]+' | head -1 | tr -d '#')"
    if [[ "$low" =~ ^(send|send it|send report|post it)[.!]*$ ]]; then react "$id"; send_report
    elif [[ "$low" =~ ^skip ]]; then react "$id"; rm -f "$REPORT_DIR/draft.md"; st_jq '.report.draft = "" | .report.shifts = 0'; mine approvals "Skipped — the draft was discarded. The next one will be drafted on schedule."
    elif [[ "$low" =~ ^edit: ]]; then react "$id"; queue_cmd report-edit report "${text#*:}"; mine approvals "Got it — applying your edits, then I'll show you the new draft."
    elif [[ "$low" =~ ^report\ now ]]; then
      react "$id"; local per; per="$(printf '%s' "$text" | sed -E 's/^[[:space:]]*[Rr][Ee][Pp][Oo][Rr][Tt][[:space:]]+[Nn][Oo][Ww]//' | sed -E 's/^[[:space:]:,-]+|[[:space:]]+$//g')"
      queue_cmd report report "$per"
      if [ -n "$per" ]; then mine approvals "Drafting the progress report for: $per"; else mine approvals "Drafting the progress report now."; fi
    elif [ -n "$n" ] && [[ "$low" == *"send the ready note"* ]] && jq -e --arg n "$n" 'any(.held[]; .n == $n)' "$STATE" >/dev/null; then
      react "$id"
      while IFS= read -r ref; do team "$(jq -r . <<<"$ref")"; st_count notes; done <<< "$(jq -c --arg n "$n" '.held[] | select(.n == $n) | .text' "$STATE")"
      st_jq --arg n "$n" '.held |= map(select(.n != $n))'
      mine approvals "Sent the note about #$n to $REVIEWER."
    elif [ -n "$n" ]; then
      # Several watchers can share #approvals. Only the one whose repo has #n acts and
      # replies; the others say in #logs that they left it, so nothing happens silently.
      case "$(owns "$n" "$text")" in
        yes) react "$id"; st_jq --arg n "$n" 'del(.fails[$n])'; queue_cmd discord "$n" "$text"
             mine approvals "Got it — working on #$n in ${REPO#*/} with your instructions." ;;
        closed) log "discord: #$n is closed in $REPO; ignored (name the repo to act on it)"
             mine logs "↪️ #$n is closed in ${REPO#*/}, so I ignored it. To work on it anyway, include \`${REPO#*/}\` in the message." ;;
        no)  log "discord: #$n is not in $REPO; left it for another watcher"
             mine logs "↪️ #$n isn't in ${REPO#*/} — left it for the watcher whose repo has it." ;;
        *)   log "discord: could not check #$n in $REPO (GitHub unreachable); not acted on"
             mine approvals "Couldn't reach GitHub to check whether #$n is in ${REPO#*/}, so I didn't act on it. Send it again in a few minutes." ;;
      esac
    else mine approvals "I didn't catch that. Try \`#17 approved\`, \`#17 <instructions>\`, \`send\`, \`edit: <changes>\`, \`skip\`, \`report now\`, or \`report now from <start> to <end>\`."
    fi
  done <<< "$(jq -c --arg o "$OWNER_DISCORD_ID" 'sort_by(.timestamp) | .[] | select(.author.id == $o)' <<<"$msgs")"
}

# Is #n (PR or issue) open in this watcher's repo? Prints yes, closed, no, or unknown.
# A closed one counts only when the message names this repo, so two watchers whose repos
# both have a #n don't both act on it.
owns() {
  local out
  if out="$($GH api "repos/$REPO/issues/$1" --jq .state 2>&1)"; then
    if [ "$out" = open ] || printf '%s' "${2:-}" | grep -qiF "${REPO#*/}"; then echo yes; else echo closed; fi
  elif printf '%s' "$out" | grep -qiE 'not found|HTTP 404|HTTP 410'; then echo no
  else echo unknown; fi
}

# Run the first queued command (Discord instructions, reports) — they go before GitHub work.
launch_cmd() {
  [ "$(st_get '.inflight != null')" = true ] && return 1
  [ "$(date +%s)" -lt "$(st_get .paused_until)" ] && return 1
  local c; c="$(st_get '.cmds[0] // empty')"
  [ -z "$c" ] && return 1
  launch "$(jq -r .type <<<"$c")" "$(jq -r .n <<<"$c")" "" "$(jq -r .text <<<"$c")" cmd
}

# --- gather work ---------------------------------------------------------
# Prints one line per target that needs Claude: "<kind> <number> <ids...>"
gather_target() {
  local n="$1" is_pr="$2" url="$3" bootstrapped="$4" items since act=0 mention=0 pending=""
  since="$(st_get '.since // ""')"
  if [ "$is_pr" = 1 ]; then
    items="$( { $GH api "repos/$REPO/issues/$n/comments" --paginate 2>>"$LOG_DIR/gh.err" | jq -c '.[] | {id: ("c" + (.id|tostring)), user: .user.login, body: (.body // ""), state: "", at: (.created_at // "")}';
                $GH api "repos/$REPO/pulls/$n/comments" --paginate 2>>"$LOG_DIR/gh.err" | jq -c '.[] | {id: ("r" + (.id|tostring)), user: .user.login, body: (.body // ""), state: "", at: (.created_at // "")}';
                $GH api "repos/$REPO/pulls/$n/reviews" --paginate 2>>"$LOG_DIR/gh.err" | jq -c '.[] | {id: ("v" + (.id|tostring)), user: .user.login, body: (.body // ""), state: .state, at: (.submitted_at // "")}'; } )"
  else
    items="$($GH api "repos/$REPO/issues/$n/comments" --paginate 2>>"$LOG_DIR/gh.err" | jq -c '.[] | {id: ("c" + (.id|tostring)), user: .user.login, body: (.body // ""), state: "", at: (.created_at // "")}')"
  fi
  while IFS= read -r it; do
    [ -z "$it" ] && continue
    local id user body state at
    id="$(jq -r .id <<<"$it")"; user="$(jq -r .user <<<"$it")"; body="$(jq -r .body <<<"$it")"
    state="$(jq -r .state <<<"$it")"; at="$(jq -r .at <<<"$it")"
    st_has seen "$id" && continue
    [ "$bootstrapped" = true ] || { st_add seen "$id"; continue; }
    if [ -n "$since" ] && [ -n "$at" ] && [[ "$at" < "$since" ]]; then st_add seen "$id"; continue; fi
    if [ "$is_pr" = 1 ] && [ "$user" = "$OWNER" ] && [ "$state" = APPROVED ]; then
      st_add seen "$id"
      if ! st_has approved "$n"; then st_add approved "$n"; team "PR #$n approved, ready to merge — $url"; st_count notes; log "approved note #$n"; fi
    elif [ "$user" = "$REVIEWER" ] && [ "$state" != APPROVED ] && ! trivial "$body"; then
      act=1; pending="$pending $id"; note_comment "$id"
    elif { [ "$user" = "$OWNER" ] || [ "$user" = "$REVIEWER" ]; } && [[ "$body" == *"@claude"* ]]; then
      mention=1; pending="$pending $id"; note_comment "$id"
    else
      st_add seen "$id"
      if [ "$user" = "$REVIEWER" ]; then
        st_count comments
        mine logs "🔎 $REVIEWER on #$n: \"$(short "$body")\" → no action (acknowledgment/approval)"
      fi
    fi
  done <<< "$items"
  if [ -n "$pending" ]; then
    local kind=request
    if [ "$act" = 1 ]; then if [ "$is_pr" = 1 ]; then kind=feedback; else kind=issue; fi; fi
    echo "$kind $n$pending"
  fi
}

check() {
  local bootstrapped prs issues work="" issue_boot
  bootstrapped="$(st_get .bootstrapped)"
  prs="$($GH pr list -R "$REPO" --author "$OWNER" --state open --json number,url,isDraft 2>>"$LOG_DIR/gh.err")" || { log "gh pr list failed (see gh.err)"; return 1; }
  issues="$($GH issue list -R "$REPO" --state open --search "involves:$OWNER" --json number,url 2>>"$LOG_DIR/gh.err")" || issues='[]'
  [ -z "$issues" ] && issues='[]'
  for i in $(echo "$ISSUES" | tr ',' ' '); do
    issues="$(jq -c --argjson n "$i" 'if any(.[]; .number == $n) then . else . + [{number: $n, url: ""}] end' <<<"$issues")"
  done

  # The first time issues are watched, existing issue comments are recorded, not acted on.
  issue_boot="$bootstrapped"
  [ "$(st_get .issues_bootstrapped)" = true ] || issue_boot=false

  while IFS= read -r p; do
    [ -z "$p" ] && continue
    local n url draft
    n="$(jq -r .number <<<"$p")"; url="$(jq -r .url <<<"$p")"; draft="$(jq -r .isDraft <<<"$p")"
    if [ "$draft" = false ] && ! st_has announced "$n"; then
      st_add announced "$n"
      if [ "$bootstrapped" = true ]; then
        if gate_on; then hold_note "$n" "PR #$n ready for your review — $url"; log "PR #$n: ready note waits for CI"
        else team "PR #$n ready for your review — $url"; st_count notes; log "announced PR #$n"; fi
      fi
    fi
    work="$work$(gather_target "$n" 1 "$url" "$bootstrapped")"$'\n'
  done <<< "$(jq -c '.[]' <<<"$prs")"

  while IFS= read -r p; do
    [ -z "$p" ] && continue
    work="$work$(gather_target "$(jq -r .number <<<"$p")" 0 "$(jq -r .url <<<"$p")" "$issue_boot")"$'\n'
  done <<< "$(jq -c '.[]' <<<"$issues")"

  if [ "$bootstrapped" != true ]; then
    st_jq --arg t "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '.bootstrapped = true | .since = $t'
    log "first run: recorded existing PRs and comments as already handled"
  fi
  if [ "$(st_get .issues_bootstrapped)" != true ]; then
    st_jq '.issues_bootstrapped = true'
    log "issue watching enabled: recorded existing issue comments as already handled"
  fi

  OPEN_PRS="$(jq length <<<"$prs")"; WATCHED_ISSUES="$(jq length <<<"$issues")"
  QUEUED="$(printf '%s' "$work" | grep -c . || true)"

  # Start the next piece of work (one Claude run at a time; the rest waits, unmarked).
  local now paused first
  now="$(date +%s)"; paused="$(st_get .paused_until)"
  if [ "$(st_get '.inflight != null')" != true ] && [ "$now" -ge "$paused" ] && [ "$(st_get '.cmds | length')" = 0 ]; then
    first="$(printf '%s' "$work" | grep . | head -1)"
    if [ -n "$first" ]; then
      # shellcheck disable=SC2086
      set -- $first
      local kind="$1" num="$2"; shift 2
      launch "$kind" "$num" "$*"
      QUEUED=$(( QUEUED - 1 ))
    fi
  fi
}

status_line() {
  local now running="nothing" paused extra=""
  now="$(date '+%a %-I:%M %p')"
  if [ "$(st_get '.inflight != null')" = true ]; then
    running="#$(st_get .inflight.n) ($(st_get .inflight.kind)), started $(( ( $(date +%s) - $(st_get .inflight.started) ) / 60 ))m ago"
  fi
  paused="$(st_get .paused_until)"
  [ "$(date +%s)" -lt "$paused" ] && extra=" · ⏸ paused (usage limit) until $(hm "$paused")"
  status "🟢 Watcher online — $REPO · last check $now · open PRs: ${OPEN_PRS:-?} · issues watched: ${WATCHED_ISSUES:-?} · working on: $running · waiting: ${QUEUED:-0}$extra"
}

# When a usage-limit pause has ended, say so once (in #logs, so the mirror sees it too).
resume_if_due() {
  local p; p="$(st_get '.paused_until // 0')"
  [ "$p" -gt 0 ] && [ "$(date +%s)" -ge "$p" ] || return 0
  st_jq '.paused_until = 0'
  log "usage-limit pause over; resuming"
  mine logs "▶️ Resumed — the Claude usage limit has reset; picking up where it left off."
}

log "watcher '$NAME' started for $REPO (hours $HOURS, days $DAYS, every ${INTERVAL}s)"
while :; do
  resume_if_due
  if in_hours; then
    command -v caffeinate >/dev/null && { caffeinate -i -t $((INTERVAL + 60)) >/dev/null 2>&1 & }
    if [ "$(st_get .on_shift)" != true ]; then
      st_jq '.on_shift = true | .shift = {comments: 0, runs: 0, notes: 0}'
      mine logs "🟢 Shift started — watching $REPO (PRs and issues)."
    fi
    finish_inflight
    poll_discord
    launch_cmd
    check
    release_held
    gate_tick on
    status_line
  else
    finish_inflight
    poll_discord
    release_held
    gate_tick off
    if [ "$(st_get .on_shift)" = true ]; then
      st_jq '.on_shift = false | .report.shifts = ((.report.shifts // 0) + 1)'
      mine logs "🔴 Shift ended — comments seen: $(st_get .shift.comments), Claude runs: $(st_get .shift.runs), notes to $REVIEWER: $(st_get .shift.notes)."
      open_items="$(jq -r '
        [ (if .inflight then "• still running: #\(.inflight.n) (\(.inflight.kind)) — will finish off shift" else empty end),
          (.fails // {} | to_entries[] | select(.value >= 3) | "• gave up: #\(.key) — reply `#\(.key) continue where you left off` to retry"),
          (.fails // {} | to_entries[] | select(.value < 3) | "• failed \(.value)x, will retry next shift: #\(.key)"),
          (if (.paused_until // 0) > now then "• paused for the Claude usage limit" else empty end),
          (.cmds // [] | .[] | "• queued from Discord: \(.type) \(if .n != "" and .type != "report" then "#\(.n)" else "" end)") ] | join("\n")' "$STATE")"
      if [ -n "$open_items" ]; then
        mine approvals "🟡 Unfinished at shift end ($REPO):
$open_items"
        # The mirror gets the same list without the retry instructions (those are for Golden).
        [ -n "${DISCORD_LOG_MIRROR_WEBHOOK:-}" ] && DISCORD_LOG_WEBHOOK="" bash "$KIT/hooks/discord-post.sh" logs "🟡 Unfinished at shift end ($REPO):
$(printf '%s\n' "$open_items" | sed -E 's/ — reply .* to retry$//; s/ — will finish off shift$//')" >&2
      fi
      status "😴 Watcher off shift — $REPO · resumes at the next shift ($HOURS local, days $DAYS)"
      if [ "$REPORT_EVERY_SHIFTS" -gt 0 ] && [ "$(st_get .report.shifts)" -ge "$REPORT_EVERY_SHIFTS" ] && [ "$(st_get .report.draft)" != ready ]; then
        queue_cmd report report ""
      fi
    fi
    launch_cmd
  fi
  if [ "$ONCE" = 1 ]; then
    [ "$(st_get '.inflight != null')" = true ] && wait
    finish_inflight
    break
  fi
  sleep "$INTERVAL"
done
