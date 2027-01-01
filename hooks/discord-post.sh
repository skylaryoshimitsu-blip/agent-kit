#!/usr/bin/env bash
# Send one message to a Discord channel via webhook, with secrets redacted.
#
# Usage:  hooks/discord-post.sh <logs|approvals|reports|lessons|team> [--mention <discord user id>] "message"
#         echo "message" | hooks/discord-post.sh logs
#
# With KOLISEUM_INGEST_SECRET set, Koliseum keeps the message too (never one to
# `team`) and says whether the owner wants that kind in Discord. No answer means yes.
#   --kind <approvals|agents|alerts|reports|lessons|log>  which switch covers it;
#                    by default the one named like the channel
#   --repo <o/n>     the repo it is about; by default the one of the current folder
#   --discord-only   Koliseum already has it
#   --bot            with approvals: send it as the bot to DISCORD_APPROVALS_CHANNEL_ID,
#                    the channel the bot reads, instead of through the webhook
#
# Webhook URLs come from env vars (never from the repo):
#   DISCORD_LOG_WEBHOOK, DISCORD_APPROVALS_WEBHOOK,
#   DISCORD_REPORTS_WEBHOOK, DISCORD_LESSONS_WEBHOOK,
#   DISCORD_TEAM_WEBHOOK (channel shared with a client's developer; use --mention to ping them)
#   DISCORD_LOG_MIRROR_WEBHOOK (optional: every #logs message is also sent here)
#
# DRY_RUN=1 prints the payload instead of sending it.
# This script never fails the session: missing config or network errors exit 0.

set -u

channel="${1:-logs}"
shift || true
file=""; mention=""; kind=""; repo=""; keep=1; bot=""
while :; do
  case "${1:-}" in
    --file) file="${2:-}"; shift 2 || true ;;
    --mention) mention="${2:-}"; shift 2 || true ;;
    --kind) kind="${2:-}"; shift 2 || true ;;
    --repo) repo="${2:-}"; shift 2 || true ;;
    --discord-only) keep=""; shift ;;
    --bot) bot=1; shift ;;
    *) break ;;
  esac
done
[[ "$mention" =~ ^[0-9]{5,25}$ ]] || mention=""
if [ "$#" -gt 0 ]; then msg="$*"; else msg="$(cat)"; fi
[ -z "$msg" ] && [ -z "$file" ] && exit 0

case "$channel" in
  logs)      url="${DISCORD_LOG_WEBHOOK:-}" ;;
  approvals) url="${DISCORD_APPROVALS_WEBHOOK:-}" ;;
  reports)   url="${DISCORD_REPORTS_WEBHOOK:-}" ;;
  lessons)   url="${DISCORD_LESSONS_WEBHOOK:-}" ;;
  team)      url="${DISCORD_TEAM_WEBHOOK:-}" ;;
  *) echo "discord-post: unknown channel '$channel'" >&2; exit 0 ;;
esac

if [ -n "$bot" ]; then
  [ "$channel" = approvals ] || { echo "discord-post: --bot is for approvals only" >&2; exit 0; }
  url=""
  [ -n "${DISCORD_BOT_TOKEN:-}" ] && [[ "${DISCORD_APPROVALS_CHANNEL_ID:-}" =~ ^[0-9]+$ ]] \
    && url="https://discord.com/api/v10/channels/$DISCORD_APPROVALS_CHANNEL_ID/messages"
fi

# Redact anything that looks like a secret before it leaves the machine.
redacted="$(printf '%s' "$msg" | sed -E \
  -e 's#https://(ptb\.|canary\.)?discord(app)?\.com/api/webhooks/[^[:space:]]+#[REDACTED_WEBHOOK]#g' \
  -e 's/gh[pousr]_[A-Za-z0-9]{20,}/[REDACTED_TOKEN]/g' \
  -e 's/github_pat_[A-Za-z0-9_]{20,}/[REDACTED_TOKEN]/g' \
  -e 's/sk-[A-Za-z0-9_-]{20,}/[REDACTED_KEY]/g' \
  -e 's/sb_(secret|publishable)_[A-Za-z0-9_-]{10,}/[REDACTED_KEY]/g' \
  -e 's/eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/[REDACTED_JWT]/g' \
  -e 's/(Bearer|bearer)[[:space:]]+[A-Za-z0-9._~+\/-]{16,}=*/\1 [REDACTED]/g' \
  -e 's/(postgres(ql)?:\/\/[^:[:space:]]+:)[^@[:space:]]+@/\1[REDACTED]@/g' \
  -e 's/([A-Za-z0-9_]*([Kk][Ee][Yy]|[Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Pp][Aa][Ss][Ss])[A-Za-z0-9_]*[[:space:]]*[=:][[:space:]]*)[^[:space:]"'"'"']+/\1[REDACTED]/g')"

wanted=1
if [ -n "$keep" ] && [ "$channel" != team ] && [ -n "${KOLISEUM_INGEST_SECRET:-}" ] && [ "${DRY_RUN:-0}" != 1 ]; then
  [ -n "$kind" ] || kind="${channel/#logs/log}"
  [ -n "$repo" ] || for d in "$PWD" "${CLAUDE_PROJECT_DIR:-$PWD}"; do
    repo="$(git -C "$d" remote get-url origin 2>/dev/null | sed -E 's#(\.git)?/?$##; s#.*[/:]([^/]+/[^/]+)$#\1#')"
    [ -z "$repo" ] || break
  done
  pdf=/dev/null
  case "$file" in *.pdf) [ -f "$file" ] && pdf="$file" ;; esac
  answer="$(base64 < "$pdf" | tr -d '\n' \
    | jq -Rs --arg k "$kind" --arg r "$repo" --arg b "${redacted:-Attached: $(basename "$file")}" \
        '{action:"notice", kind:$k, repo:$r, body:$b} + (if . == "" then {} else {pdf:.} end)' \
    | curl -fsS -m 8 -X POST "${KOLISEUM_INGEST_URL:-https://zhdkftiljrajirtqcshi.supabase.co/functions/v1/agent-ingest}" \
        -H 'content-type: application/json' -H "x-ingest-secret: $KOLISEUM_INGEST_SECRET" --data-binary @- 2>/dev/null \
    | jq -r '.discord | tostring' 2>/dev/null)"
  [ "$answer" != false ] || wanted=""
fi

# Discord's limit is 2000 characters; keep a margin.
if [ "${#redacted}" -gt 1900 ]; then
  redacted="${redacted:0:1880}
…(truncated)"
fi

# Mentions are off by default; --mention pings exactly that one user.
if [ -n "$mention" ]; then
  payload="$(jq -n --arg c "<@$mention> $redacted" --arg u "$mention" '{content: $c, allowed_mentions: {parse: [], users: [$u]}}')"
else
  payload="$(jq -n --arg c "$redacted" '{content: $c, allowed_mentions: {parse: []}}')"
fi

if [ "${DRY_RUN:-0}" = "1" ]; then
  printf '%s\n' "$payload"
  [ -n "$file" ] && echo "[attachment: $file]"
  [ "$channel" = logs ] && [ -n "${DISCORD_LOG_MIRROR_WEBHOOK:-}" ] && echo "[also mirrored]"
  exit 0
fi

# Optional mirror: everything sent to #logs is also sent to DISCORD_LOG_MIRROR_WEBHOOK
# (e.g. a client's own server, so their developer sees the same activity). Off when unset.
mirror=""
[ "$channel" = logs ] && mirror="${DISCORD_LOG_MIRROR_WEBHOOK:-}"

send_to() {  # send_to <url> <label>
  local u="$1" label="$2" auth=(-H "X-Kit: 1")
  [ -n "$bot" ] && auth=(-H "Authorization: Bot $DISCORD_BOT_TOKEN")
  if [ -n "$file" ] && [ -f "$file" ]; then
    curl -fsS --max-time 30 "${auth[@]}" --form-string "payload_json=$payload" \
      -F "files[0]=@$file" "$u" >/dev/null 2>&1 || \
      echo "discord-post: send with attachment to '$label' failed" >&2
  else
    curl -fsS --max-time 8 "${auth[@]}" -H 'Content-Type: application/json' \
      -d "$payload" "$u" >/dev/null 2>&1 || \
      echo "discord-post: send to '$label' failed" >&2
  fi
}

if [ -z "$wanted" ]; then
  echo "discord-post: kept in Koliseum; '$kind' is switched off for Discord there" >&2
elif [ -z "$url" ]; then
  echo "discord-post: $([ -n "$bot" ] && echo "DISCORD_BOT_TOKEN or DISCORD_APPROVALS_CHANNEL_ID" || echo "webhook for '$channel'") not set; message not sent" >&2
else
  send_to "$url" "$channel"
fi
[ -n "$mirror" ] && send_to "$mirror" "$channel mirror"
exit 0
