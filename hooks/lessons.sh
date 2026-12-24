#!/usr/bin/env bash
# Lessons: look them up, and propose new ones (as a PR Golden merges).
#
#   lessons.sh index                       titles of all lessons (printed at session start)
#   lessons.sh search "<error or topic>"   best-matching lessons, full text
#   lessons.sh propose <proposals.json>    suggest new lessons: each one becomes a file and a PR of
#                                          its own in agent-kit, so Golden decides on each by itself.
#                                          Pushes, opens the PRs and posts them to #lessons.
#   lessons.sh announce <pr-url> <id>      post one to #lessons, when its PR was opened by hand
#
# proposals.json: [{"type":"fixes|working-style","title":"","symptom":"","cause":"","fix":"","source":""}]
#
# Lessons live in lessons/fixes.md and lessons/working-style.md, and newer ones in a file each
# (lessons/fixes/L-NNN.md). agent-kit is public, so propose refuses a lesson that names another
# repo the session worked in, or that holds an address, an email or a key.
#
# Koliseum shows the PRs of claude/lesson-* branches on Home, with Approve and Reject. The number
# is reserved by pushing that branch, so two sessions can't take the same one. All git work happens
# in a temporary worktree: a suggestion is never counted as work on the session's own task.
#
# Where the kit lives: the agent-kit repo itself, or a clone at $AGENT_KIT_DIR / ../agent-kit
# (attach agent-kit to the session). The vendored .agent-kit/ copy is used read-only for search.
source "$(dirname "$0")/lib.sh"
set -u

KIT_SELF="$(cd "$HOOK_DIR/.." && pwd)"
kit_repo() {
  # The writable agent-kit clone, if any.
  for d in "${AGENT_KIT_DIR:-}" "$PROJECT_DIR" "$(dirname "$PROJECT_DIR")/agent-kit" "$PWD/agent-kit" "$HOME/agent-kit" "$KIT_SELF"; do
    [ -n "$d" ] && [ -f "$d/install.sh" ] && [ -d "$d/.git" ] && { echo "$d"; return 0; }
  done
  return 1
}
lessons_dir() {
  local k; k="$(kit_repo)" && [ -d "$k/lessons" ] && { echo "$k/lessons"; return; }
  echo "$KIT_SELF/lessons"
}

post_lesson() { # <id> <title> <body> <pr-url>
  post lessons "💡 **Lesson $1** — $2
$3
Approve or reject it on Koliseum's Home, or on GitHub (merge or close). To change the wording, edit the file in the PR.
$4"
}

cmd="${1:-}"; shift || true
case "$cmd" in
  index)
    d="$(lessons_dir)"
    grep -rhE --include='*.md' '^### L-[0-9]+' "$d" 2>/dev/null | sed -E 's/^### //' | sort -V || true
    ;;

  search)
    q="${*:-}"; [ -z "$q" ] && { echo "usage: lessons.sh search \"<text>\"" >&2; exit 2; }
    d="$(lessons_dir)"
    python3 - "$d" "$q" <<'PY'
import re, sys, pathlib
d, q = pathlib.Path(sys.argv[1]), sys.argv[2].lower()
stop = {"the","and","with","that","this","from","when","then","into","have","does","not","for","are","was"}
words = {w for w in re.findall(r"[a-z0-9_.-]{3,}", q) if w not in stop}

def score(text, heading):
    t, h = text.lower(), heading.lower()
    return sum(3 if w in h else 1 for w in words if w in t)

entries = []
# Lessons: one entry per "### L-NNN" block, printed in full.
for f in sorted(p for p in d.rglob("*.md") if "playbooks" not in p.relative_to(d).parts):
    for block in re.split(r"(?m)^(?=### L-\d+)", f.read_text()):
        if block.startswith("### L-"):
            s = score(block, block.split("\n")[0])
            if s:
                entries.append((s, block.strip()))
# Playbooks: a procedure, not a lesson, so it has no "### L-NNN" heading to split on and the
# whole file is too long to print. One entry per file, shown as a pointer to open.
for f in sorted((d / "playbooks").glob("*.md")):
    if f.name == "README.md":
        continue
    text = f.read_text()
    title = next((l[2:].strip() for l in text.splitlines() if l.startswith("# ")), f.stem)
    body = []
    for l in text.splitlines():                       # first real paragraph, unwrapped
        if l.startswith("#") or (not l.strip() and not body):
            continue
        if not l.strip():
            break
        body.append(l.strip())
    body = " ".join(body)
    body = body[:157].rsplit(" ", 1)[0] + "..." if len(body) > 160 else body
    s = score(text, title)
    if s:
        entries.append((s, f"### Playbook \u00b7 {title}\n- {body}\n- **Open:** lessons/playbooks/{f.name}"))
entries.sort(key=lambda e: -e[0])
if not entries:
    print("No matching lessons. Debug from scratch; if you solve it, propose a lesson at /report.")
for _, b in entries[:3]:
    print(b + "\n")
PY
    ;;

  propose)
    f="${1:-}"; [ -f "$f" ] || { echo "usage: lessons.sh propose <proposals.json>" >&2; exit 2; }
    k="$(kit_repo)" || { echo "LESSONS FAILED: agent-kit repo not reachable. Attach skylaryoshimitsu-blip/agent-kit to this session (mid-session is fine), then rerun." >&2; exit 1; }
    kit="$(repo_name "$k")"

    # Every checkout this session can see, and every repo its log says it worked in.
    checkouts="$(for d in "$PROJECT_DIR" "$(dirname "$PROJECT_DIR")"/*/; do
      [ -e "$d/.git" ] && printf '%s\t%s\n' "$(repo_name "$d")" "${d%/}"; done
      jq -r '.repo // empty | . + "\t"' "$SESSION_LOG" 2>/dev/null | sort -u)"
    # Which run a lesson came from. Koliseum can match it; to anyone else it says nothing.
    run="${CLAUDE_CODE_REMOTE_SESSION_ID:-}"; run="${run#cse_}"; run="${run#session_}"
    [ -n "$run" ] && run="$(printf '%s' "$run" | sha256sum | cut -c1-12)"

    entries="$(CHECKOUTS="$checkouts" RUN="$run" python3 - "$f" <<'PY'
import json, os, pathlib, re, sys

def stop(why):
    print(why, file=sys.stderr); sys.exit(1)

try:
    props = json.load(open(sys.argv[1]))
    assert isinstance(props, list) and props
except Exception:
    stop("LESSONS FAILED: the proposals file must be a JSON list with at least one lesson.")

# Names that would tell which project a lesson came from. These three are the kit's own tools.
OWN = {"agent-kit", "agent-reports", "koliseum"}
terms = set()
for line in os.environ["CHECKOUTS"].splitlines():
    repo, _, folder = line.partition("\t")
    name = repo.rsplit("/", 1)[-1]
    if name.lower() in OWN:
        continue
    terms.add(name)
    prof = pathlib.Path(folder or "/nonexistent") / "agent-profile.yaml"
    if prof.is_file():
        for v in re.findall(r"(?m)^\s*(?:project_id|name|display_name|github|production_url):[ \t]*([^#\n]+)", prof.read_text()):
            v = re.sub(r"^https?://", "", v.strip().strip("\"'")).rstrip("/")
            terms.update(v.split("/"))
terms = {t for t in terms if len(t) >= 4 and t.lower() not in OWN | {"main", "none"}}
# "Acme-App" is also found written "acme app".
patterns = [(t, r"(?<![a-z0-9])" + r"[-_ ]?".join(map(re.escape, re.split(r"[-_ ]+", t))) + r"(?![a-z0-9])") for t in sorted(terms)]
patterns += [
    ("an address of a project", r"\.vercel\.app\b|\.supabase\.co\b|github\.com/(?!skylaryoshimitsu-blip/agent-kit\b)[\w.-]+/[\w.-]+"),
    ("an email address", r"[\w.+-]+@[\w-]+\.[a-z]{2,}"),
    ("something that looks like a key", r"\b(?:sk|pk|rk)[-_][\w-]{16,}|\bgh[pousr]_\w{20,}|\bgithub_pat_\w+|\bsb[ps]?_\w{20,}|\beyJ[\w-]{20,}|\bAKIA[A-Z0-9]{12,}"),
]

out = []
for p in props:
    style = p.get("type") == "working-style"
    t = {k: " ".join(str(p.get(k) or "").split()) for k in ("title", "symptom", "cause", "fix", "source")}
    missing = [k for k in ("title", "symptom", "cause", "fix") if not t[k]]
    if missing:
        stop(f"LESSONS FAILED: a lesson has no {', '.join(missing)}. Nothing was sent.")
    text = "\n".join(t.values())
    hits = [n for n, rx in patterns if re.search(rx, text, re.I)]
    if hits:
        stop(f"LESSONS BLOCKED: \"{t['title']}\" mentions: {', '.join(hits)}. agent-kit is public. Generalize it and rerun. Nothing was sent.")
    labels = ("When", "Why", "Do") if style else ("Symptom", "Root cause", "Fix")
    source = " · ".join(x for x in (t["source"], os.environ["RUN"] and f"run {os.environ['RUN']}") if x)
    body = "".join(f"- **{l}:** {t[k]}\n" for l, k in zip(labels, ("symptom", "cause", "fix")))
    out.append({"kind": "working-style" if style else "fixes", "title": t["title"], "body": f"{body}- **Source:** {source}\n"})
print(json.dumps(out))
PY
)" || exit 1

    git -C "$k" fetch -q origin main || { echo "LESSONS FAILED: could not fetch agent-kit" >&2; exit 1; }
    # Numbers in use: on main, and on the branches of lessons still waiting or turned down.
    last="$({ git -C "$k" grep -hoE '^### L-[0-9]+' FETCH_HEAD -- lessons
      git -C "$k" ls-remote origin 'refs/heads/claude/lesson-*'; } | sed -E 's/.*-0*([0-9]+)$/\1/' | sort -n | tail -1)"
    base="$(git -C "$k" rev-parse FETCH_HEAD)"
    tmp="$(mktemp -d)"
    trap 'git -C "$k" worktree remove --force "$tmp/w" 2>/dev/null; rm -rf "$tmp"' EXIT
    git -C "$k" worktree add -q --detach "$tmp/w" "$base" || exit 1

    n="${last:-0}"; failed=0
    while IFS= read -r e; do
      title="$(jq -r .title <<<"$e")"; kind="$(jq -r .kind <<<"$e")"; branch=""
      for _ in 1 2 3 4 5; do
        n=$((n + 1)); id="$(printf 'L-%03d' "$n")"
        git -C "$tmp/w" checkout -q --detach "$base" && mkdir -p "$tmp/w/lessons/$kind"
        printf '### %s · %s\n%s\n' "$id" "$title" "$(jq -r .body <<<"$e")" > "$tmp/w/lessons/$kind/$id.md"
        git -C "$tmp/w" add lessons && git -C "$tmp/w" commit -qm "Lesson $id: $title" || break
        # Refused when another session has just taken this number: the branch is there already.
        if err="$(git -C "$tmp/w" push -q origin "HEAD:refs/heads/claude/lesson-${id#L-}" 2>&1)"; then branch="claude/lesson-${id#L-}"; break; fi
        case "$err" in *rejected*fetch\ first*|*rejected*non-fast-forward*|*rejected*already\ exists*) ;; *) break ;; esac
      done
      if [ -z "$branch" ]; then
        echo "LESSONS FAILED: \"$title\" was not sent. ${err:-}" >&2; failed=1; continue
      fi
      url="$(gh api "repos/$kit/pulls" -f title="Lesson $id: $title" -f head="$branch" -f base=main \
        -f body="$(jq -r .body <<<"$e")" -q .html_url 2>/dev/null)"
      case "$url" in https://*) ;; *)
        echo "LESSONS: $id is on branch $branch, but its PR could not be opened. Don't rerun propose. Open a PR on $kit from $branch into main titled \"Lesson $id: $title\", then run: lessons.sh announce <pr-url> $id" >&2
        failed=1; continue ;;
      esac
      echo "Suggested $id: $title"
      echo "  $url"
      post_lesson "$id" "$title" "$(jq -r .body <<<"$e")" "$url"
    done < <(jq -c '.[]' <<<"$entries")
    [ "$failed" = 0 ] && echo "Golden approves or rejects each one on Koliseum's Home. Never merge them."
    exit "$failed"
    ;;

  announce)
    url="${1:-}"; id="${2:-}"; [ -n "$id" ] || { echo "usage: lessons.sh announce <pr-url> <id>" >&2; exit 2; }
    k="$(kit_repo)" && git -C "$k" fetch -q origin "claude/lesson-${id#L-}" || { echo "no lesson branch for $id" >&2; exit 1; }
    file="$(git -C "$k" ls-tree -r --name-only FETCH_HEAD lessons | grep -E "/$id\.md$")"
    [ -n "$file" ] || { echo "no lesson $id on its branch" >&2; exit 1; }
    text="$(git -C "$k" show "FETCH_HEAD:$file")"
    head="$(head -1 <<<"$text")"
    post_lesson "$id" "${head#*· }" "$(tail -n +2 <<<"$text")" "$url"
    ;;

  *) sed -n '2,11p' "$0"; exit 2 ;;
esac
