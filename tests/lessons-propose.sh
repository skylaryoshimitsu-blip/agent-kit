#!/usr/bin/env bash
# Checks hooks/lessons.sh propose: one branch and one PR per lesson, numbers that can't
# collide, nothing that names another project, and no trace in the session's own checkout.
# agent-kit is a throwaway repo here and gh and curl are stand-ins; nothing leaves this machine.
# Usage: bash tests/lessons-propose.sh
kit="$(cd "$(dirname "$0")/.." && pwd)"
unset KOLISEUM_INGEST_SECRET  # Discord alone here; tests/discord-post-koliseum.sh covers both
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fails=0
shopt -s lastpipe   # so `... | propose` can set $out and $code
export GIT_CONFIG_GLOBAL="$tmp/gitconfig" GIT_CONFIG_SYSTEM=/dev/null SENT="$tmp/sent"
git config --global user.name t; git config --global user.email t@t; git config --global init.defaultBranch main
git config --global "url.$tmp/origin.git.insteadOf" https://github.com/skylaryoshimitsu-blip/agent-kit.git
mkdir "$tmp/bin" "$SENT"
cat > "$tmp/bin/gh" <<'G'
#!/usr/bin/env bash
[ -n "${GH_DOWN:-}" ] && exit 1
n=$(( $(ls "$SENT" | grep -c '^pr-') + 60 )); printf '%s\n' "$@" > "$SENT/pr-$n"
echo "https://github.com/skylaryoshimitsu-blip/agent-kit/pull/$n"
G
printf '#!/usr/bin/env bash\necho x >> "$SENT/curl"\n' > "$tmp/bin/curl"
chmod +x "$tmp/bin/"*; export PATH="$tmp/bin:$PATH"

ok() { if eval "$2"; then echo "PASS  $1"; else echo "FAIL  $1"; echo "$out" | head -5; fails=$((fails + 1)); fi; }
lesson() { jq -cn --arg t "$1" --arg f "${2:-Do it}" --arg y "${3:-fixes}" '{type:$y,title:$t,symptom:"It broke",cause:"Because",fix:$f,source:"/fix (2026-12-24)"}'; }
propose() { jq -s . > "$tmp/in.json"; out="$(CLAUDE_PROJECT_DIR="$tmp/w/agent-kit" CLAUDE_CODE_REMOTE_SESSION_ID="${SID:-}" DISCORD_LESSONS_WEBHOOK=https://x bash "$tmp/w/agent-kit/hooks/lessons.sh" propose "$tmp/in.json" 2>&1)"; code=$?; }
refs() { git -C "$tmp/origin.git" for-each-ref --format='%(refname:short)' "refs/heads/claude/*" | tr '\n' ' '; }
at() { git -C "$tmp/origin.git" show "$1" 2>/dev/null; }

git init -q --bare "$tmp/origin.git"
mkdir -p "$tmp/w"; git clone -q https://github.com/skylaryoshimitsu-blip/agent-kit.git "$tmp/w/agent-kit" 2>/dev/null
cd "$tmp/w/agent-kit" || exit 1
cp -R "$kit/hooks" "$kit/install.sh" . ; mkdir -p lessons/playbooks; echo .agent > .gitignore
printf '# Fixes\n\n### L-009 · Old\n- **Fix:** x\n' > lessons/fixes.md; printf '# Playbook\n\nText\n' > lessons/playbooks/a.md
git add -A; git commit -qm start; git push -q origin HEAD:main; git checkout -qb claude/session
git init -q "$tmp/w/app"; git -C "$tmp/w/app" remote add origin https://github.com/o/Acme-App.git
printf 'project_id: rocket\nowner:\n  name: Jane Client   # who\nproduction_url: https://shop.example.com\nrepo:\n  production_branch: main\n' > "$tmp/w/app/agent-profile.yaml"
before="$(git rev-parse HEAD)"

SID=cse_abc123
{ lesson "First one"; lesson "Second · with a dot" "Do that" working-style; } | propose
ok "two lessons, two branches" '[ $code = 0 ] && [ "$(refs)" = "claude/lesson-010 claude/lesson-011 " ]'
ok "each branch adds its one file" '[ "$(git -C $tmp/origin.git diff --name-status main claude/lesson-010)" = "A	lessons/fixes/L-010.md" ] && [ "$(git -C $tmp/origin.git diff --name-status main claude/lesson-011)" = "A	lessons/working-style/L-011.md" ]'
ok "each opens its own PR into main" 'grep -qx "head=claude/lesson-010" $SENT/pr-60 && grep -qx "title=Lesson L-011: Second · with a dot" $SENT/pr-61 && grep -qx base=main $SENT/pr-61'
ok "working-style has its own labels" 'at claude/lesson-011:lessons/working-style/L-011.md | grep -q "^- \*\*Do:\*\* Do that$"'
want="$(printf abc123 | sha256sum | cut -c1-12)"
ok "names its run without the session id" 'at claude/lesson-010:lessons/fixes/L-010.md | grep -q "Source:\*\* /fix (2026-12-24) · run $want$" && ! at claude/lesson-010:lessons/fixes/L-010.md | grep -q abc123'
ok "both posted to #lessons" '[ "$(wc -l < $SENT/curl)" = 2 ]'
ok "the session's checkout is untouched" '[ "$(git rev-parse HEAD)" = "$before" ] && [ "$(git rev-parse --abbrev-ref HEAD)" = claude/session ] && [ -z "$(git status --porcelain)" ] && [ "$(git worktree list | wc -l)" = 1 ]'

lesson "Third" | propose
ok "skips numbers that are waiting" '[ $code = 0 ] && [[ "$(refs)" == *lesson-012* ]]'
# Another session takes 013 between the look and the push.
real="$(command -v git)"
printf '#!/usr/bin/env bash\nif [[ " $* " == *" push "* ]] && [ ! -e "$SENT/raced" ]; then touch "$SENT/raced"; c=$(%s -C %s commit-tree -m x "main^{tree}"); %s -C %s update-ref refs/heads/claude/lesson-013 $c; fi\nexec %s "$@"\n' "$real" "$tmp/origin.git" "$real" "$tmp/origin.git" "$real" > "$tmp/bin/git"; chmod +x "$tmp/bin/git"
lesson "Fourth" | propose; rm "$tmp/bin/git"; hash -r
ok "a number taken meanwhile is left alone" '[ $code = 0 ] && at claude/lesson-014:lessons/fixes/L-014.md | grep -q "^### L-014 · Fourth$" && [ -z "$(at claude/lesson-013:lessons/fixes/L-013.md)" ]'

now="$(refs)"
for bad in "Fails in Acme-App" "Fails in acme app" "Rocket fails" "Jane Client said so" "See shop.example.com" "See https://x-y.vercel.app" \
  "See github.com/o/other" "Ask me@site.com" "Key sk-$(printf 'a%.0s' {1..30})" "Token ghp_0123456789abcdefghijABCDEFGHIJ"; do
  { lesson "Fine"; lesson "Bad" "$bad"; } | propose
  ok "blocks: ${bad:0:40}" '[ $code = 1 ] && [[ "$out" == *BLOCKED* ]] && [ "$(refs)" = "$now" ]'
done
printf '{"session":"s","type":"push","repo":"o/Hidden-Repo"}\n' > .agent/session-log.jsonl
lesson "Bad" "hidden repo broke" | propose
ok "blocks a repo known only from the session log" '[ $code = 1 ] && [[ "$out" == *Hidden-Repo* ]]'
lesson "No fix" " " | propose
ok "refuses a lesson with a part missing" '[ $code = 1 ] && [ "$(refs)" = "$now" ]'
lesson "Kit words" "Run koliseum-post.sh in agent-kit; the main applications rocketed" | propose
ok "allows the kit's own names and ordinary words" '[ $code = 0 ]'
lesson $'A\n### L-999 · B' | propose
ok "a line break can't start a second lesson" '[ $code = 0 ] && [ "$(at claude/lesson-016:lessons/fixes/L-016.md | grep -c "^### ")" = 1 ]'

GH_DOWN=1; export GH_DOWN; lesson "No PR" | propose; unset GH_DOWN
ok "says what to do when the PR can't be opened" '[ $code = 1 ] && [[ "$out" == *"Don'"'"'t rerun propose"* ]] && [[ "$out" == *claude/lesson-017* ]]'
: > "$SENT/curl"; DISCORD_LESSONS_WEBHOOK=https://x CLAUDE_PROJECT_DIR="$PWD" bash hooks/lessons.sh announce https://github.com/x L-017
ok "and announce posts that one" '[ "$(wc -l < $SENT/curl)" = 1 ]'

git fetch -q origin claude/lesson-010; git merge -q FETCH_HEAD
out="$(bash hooks/lessons.sh index)"
ok "an approved lesson is listed at session start" '[ "$out" = "L-009 · Old
L-010 · First one" ]'
out="$(bash hooks/lessons.sh search "first broke")"
ok "and found by search" '[[ "$out" == *"### L-010 · First one"* ]]'

[ "$fails" -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
