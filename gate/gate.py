#!/usr/bin/env python3
"""agent-kit review gate: a fresh session that didn't write the code grades each submission.

A submission is a new PR, a push to an open PR, or a submission comment. In "report" mode the
gate grades it in the background and tells only Golden. In "block" mode it must pass first.
Nothing is written to the project's repo. Settings, checklist and results stay in
~/.agent-kit/gate, never in a repo: they can name a client. The gate has no checklist of its own;
without yours it grades nothing and says so.

  gate.py hook                       Claude Code hook (PreToolUse and PostToolUse)
  gate.py tick <name> <on|off> <hours> <days>   from the watcher: check-in, reviews, summary
  gate.py grade <name> <pr>          grade an open PR's current commit now
  gate.py status <name>              the log per PR
  gate.py show <name> <run>          one grade in full
  gate.py summary <name>             caught, missed, wrongly flagged, cost
  gate.py checklist <name> [add "<text>"]
  gate.py alert-test <type> [repo]   send one alert, marked as a test
"""
import concurrent.futures
import datetime as dt
import fcntl
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time

HERE = os.path.dirname(os.path.abspath(__file__))
KIT = os.path.dirname(HERE)
HOME = os.environ.get("AGENT_KIT_HOME") or os.path.expanduser("~/.agent-kit")
ROOT = os.path.join(HOME, "gate")
# Each grade's throwaway copies. Outside ~/.agent-kit, which a sealed session can't read: on a Mac
# that also covers its own folder if it is in there.
WORK = os.path.expanduser("~/.cache/agent-kit-gate")
GH = os.environ.get("GH_BIN", "gh")
CLAUDE = os.environ.get("CLAUDE_BIN", "claude")

DEFAULTS = {
    "mode": "report",            # report | block. Only Golden changes this.
    "base": "main",
    "issues": [],                # issues that hold the task or the reviewer's directives
    "grade_minutes": 30, "grade_usd": 6, "day_usd": 40,
    "summary_after": 5,
    "prepare": "",               # script run in each grader's copy; prints NAME=value for its tests
    "local_path": "",
    "found": False,              # one of Golden's own repos, graded from GitHub by gate/all.py
    "own_usd": 25,               # of day_usd, the most those may use together; the rest is kept for clients
    "approvals_channel": "",     # id of the bot's #approvals channel; else DISCORD_APPROVALS_CHANNEL_ID
    # A change to a file matching this gets two graders.
    "risk": r"migrat|schema|\.sql$|pay|stripe|charg|credit|invoic|billing|ledger|refund|pric|checkout|"
            r"fulfil|subscri|entitle|auth|permission|grant|role|member|polic|rls|token|secret|access|tenant",
}
PROTECTED = {"charges", "permissions", "migrations"}
URGENT = {"charges", "permissions", "security", "data_loss"}
AREAS = ["charges", "permissions", "migrations", "security", "data_loss", "other"]
AREA_WORDS = {
    "charges": r"charg|payment|refund|invoice|credit|debit|billing|ledger|price",
    "permissions": r"permission|grant|role|authoriz|revok|privilege|access control|tenant",
    "migrations": r"migration|schema change|downgrade",
}
SUBMISSION = re.compile(r"\bsubmi(t|ssion)|\bresubmi|ready for (your )?(review|re-?check)|re-?check|"
                        r"\bdelivered\b|feedback addressed|corrective", re.I)

# Fixed wording, so an alert can never carry code, secrets or a finding's text.
ALERTS = {
    "fails": ("3 failed grades", "This PR failed the review gate 3 times in a row.",
              "Decide whether to rethink the approach, submit anyway, or stop."),
    "crash": ("Review gate crashed", "A grade stopped before it finished, twice. It does not count as a fail.",
              "Nothing yet if it is the first one. If it repeats, start a session to look at it."),
    "access": ("Access expired", "The review gate could not sign in to Claude or GitHub.",
               "Sign in again on the Mac (`claude`, or `gh auth login`)."),
    "sandbox": ("Review gate can't seal the grader", "The sealed grader could not run commands on the code, so nothing was graded.",
                "Run it on the Mac, or start a session to look at it."),
    "serious": ("Serious finding", "The gate found a problem involving {areas}. {counts}.",
                "Read the grade before this PR merges."),
    "question": ("A question only you can answer", "The gate is missing a file or access it needs to judge this PR.",
                 "Read what is missing, then provide it or say to go on without it."),
    "miss": ("The gate missed something", "The reviewer sent back work that the gate had passed.",
             "Look at the checklist additions the gate suggests."),
    "limit": ("Gate limit reached", "{limit}", "Nothing, unless you want to raise the limit."),
    "checkins": ("Watcher is not answering", "The watcher missed two check-ins during your shift.",
                 "Check that the Mac is awake and online."),
}


# --- small helpers ---------------------------------------------------------
def now():
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def say(*a):
    print(dt.datetime.now().strftime("%H:%M:%S"), *a, file=sys.stderr, flush=True)


def read(path, default=""):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return default


def load(path, default=None):
    try:
        return json.loads(read(path))
    except ValueError:
        return default


def save(path, value):
    tmp = "%s.%d" % (path, os.getpid())
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(value if isinstance(value, str) else json.dumps(value, indent=1))
    os.replace(tmp, path)


def sh(args, cwd=None, timeout=60, env=None, stdin=None):
    try:
        p = subprocess.run(args, cwd=cwd, timeout=timeout, env=env, input=stdin, capture_output=True,
                           text=True, errors="replace")
        return p.returncode, p.stdout, p.stderr
    except (OSError, subprocess.TimeoutExpired) as e:
        return 124, "", type(e).__name__


def git(cwd, *args, **kw):
    rc, out, _ = sh(["git", "-C", cwd] + list(args), **kw)
    return out.strip() if rc == 0 else ""


class Access(Exception):
    """GitHub refused the sign-in."""


def api(path):
    """GET from GitHub: the value, or None when it can't be read. Lists are read page by page."""
    out, page = [], 1
    while True:
        url = path + ("&" if "?" in path else "?") + "per_page=100&page=%d" % page
        rc, text, err = sh([GH, "api", "-X", "GET", url])
        if rc != 0:
            if re.search(r"HTTP 401|gh auth login|Bad credentials", err):
                raise Access()
            return None
        try:
            got = json.loads(text)
        except ValueError:
            return None
        if isinstance(got, dict) and "items" in got:    # a search
            got = got["items"]
        if not isinstance(got, list):
            return got
        out += got
        if len(got) < 100:
            return out
        page += 1


def secrets():
    """The watcher's own settings file. Never printed."""
    env = dict(os.environ)
    for line in read(os.path.join(HOME, "secrets.env")).splitlines():
        m = re.match(r"\s*(?:export\s+)?([A-Z_][A-Z0-9_]*)=(.*)$", line)
        if m and m.group(2).strip().strip("\"'"):
            env.setdefault(m.group(1), m.group(2).strip().strip("\"'"))
    return env


# --- configuration ---------------------------------------------------------
def configs():
    if not os.path.isdir(ROOT):
        return []
    return [c for c in (config(f[:-5]) for f in sorted(os.listdir(ROOT)) if f.endswith(".json")) if c]


def config(name):
    raw = load(os.path.join(ROOT, name + ".json"))
    if not isinstance(raw, dict) or not raw.get("repo") or not (raw.get("reviewer") or raw.get("found")):
        return None
    c = dict(DEFAULTS, **raw)
    c["name"] = name
    c["dir"] = os.path.join(ROOT, name)
    if git(ROOT, "rev-parse", "--is-inside-work-tree") == "true":
        say("%s is inside a git repo, where grades could be committed. Move it; nothing runs until then." % ROOT)
        return None
    os.makedirs(os.path.join(c["dir"], "runs"), exist_ok=True)
    return c


def rows(c, kind=None):
    out = []
    for line in read(os.path.join(c["dir"], "log.jsonl")).splitlines():
        try:
            r = json.loads(line)
        except ValueError:
            continue
        if kind is None or r.get("type") == kind:
            out.append(r)
    return out


def record(c, row):
    with open(os.path.join(c["dir"], "log.jsonl"), "a", encoding="utf-8") as f:
        f.write(json.dumps(dict(row, at=now())) + "\n")


def spent_today(c, found=False):
    """Every project shares the day's limit. With found, only what Golden's own repos used."""
    today = dt.date.today()
    total = 0.0
    for each in configs() or [c]:
        if found and not each["found"]:
            continue
        for r in rows(each, "cost"):
            at = dt.datetime.strptime(r["at"], "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=dt.timezone.utc)
            if at.astimezone().date() == today:
                total += r.get("usd") or 0
    return total


# --- telling Golden --------------------------------------------------------
def post(c, channel, kind, text):
    """Everything for Golden to read goes to the bot's #approvals; the log line goes to #logs."""
    env = secrets()
    if c.get("approvals_channel"):
        env["DISCORD_APPROVALS_CHANNEL_ID"] = c["approvals_channel"]
    # The mirror copies #logs to a client's server. Nothing about the gate may go there.
    env.pop("DISCORD_LOG_MIRROR_WEBHOOK", None)
    rc, out, err = sh(["bash", os.path.join(KIT, "hooks", "discord-post.sh"), channel, "--kind", kind,
                       "--repo", c["repo"]] + (["--bot"] if channel == "approvals" else []) + [text], env=env, timeout=40, cwd=HOME if os.path.isdir(HOME) else None)
    if os.environ.get("DRY_RUN") == "1":
        print(out, end="")
    if err.strip():
        say(err.strip()[:300])
    return rc == 0 and not err.strip()


def alert(c, kind, pr=None, test=False, **words):
    title, what, need = ALERTS[kind]
    link = "https://github.com/%s%s" % (c["repo"], "/pull/%s" % pr if pr else "")
    text = "🚨 **%s%s** · %s\n**What happened:** %s\n**What I need from you:** %s\n%s" % (
        "TEST: " if test else "", title, "PR #%s" % pr if pr else c["repo"].split("/")[-1],
        what.format(**words), need, link)
    ok = post(c, "approvals", "alerts", text)
    if c.get("dir"):
        record(c, {"type": "alert", "alert": kind, "pr": pr, "sent": ok})
    return ok


def log_line(c, text):
    post(c, "logs", "log", text)


def koliseum(c, payload):
    env = secrets()
    if not env.get("KOLISEUM_INGEST_SECRET") or os.environ.get("DRY_RUN") == "1":
        return None
    script = ('source "$1/hooks/lib.sh"; curl -fsS -m 8 -X POST "${KOLISEUM_INGEST_URL:-$KOLISEUM_INGEST_DEFAULT}" '
              '-H "content-type: application/json" -H "x-ingest-secret: $KOLISEUM_INGEST_SECRET" --data-binary @-')
    env["CLAUDE_PROJECT_DIR"] = c["dir"]
    rc, out, _ = sh(["bash", "-c", script, "_", KIT], env=env, stdin=json.dumps(payload), timeout=15)
    return out if rc == 0 else None


# --- what was submitted ----------------------------------------------------
API_CALL = r"gh api\b[^\n;|&]*?repos/([^/\s\"']+/[^/\s\"']+)/"
FIELDS = r"(\s-f|\s-F|--field|--raw-field|--input|POST)"


def parse(tool, tool_input):
    """What a command submits: {kind, number, repo}, or None."""
    if tool.endswith("create_pull_request"):
        return {"kind": "pr", "number": None, "repo": "%s/%s" % (tool_input.get("owner"), tool_input.get("repo")),
                "text": tool_input.get("body") or ""}
    cmd = tool_input.get("command") or "" if tool == "Bash" else ""
    named = re.search(r"(?:-R|--repo)[ =]+[\"']?([\w.-]+/[\w.-]+)", cmd)
    repo = named.group(1) if named else None
    found = {"text": cmd, "repo": repo, "number": None}
    m = re.search(API_CALL + r"pulls[\"']?(\s|$)[^\n]*", cmd)
    if re.search(r"\bgh pr create\b", cmd):
        return dict(found, kind="pr")
    if m and re.search(FIELDS, m.group(0)) and not re.search(r"(-X|--method)[ =]*GET", m.group(0)):
        return dict(found, kind="pr", repo=m.group(1))
    m = re.search(r"\bgh (?:pr|issue) comment\s+[\"']?(?:https://github\.com/([^/]+/[^/]+)/(?:pull|issues)/)?(\d+)?", cmd)
    if m:
        return dict(found, kind="comment", repo=m.group(1) or repo, number=m.group(2))
    m = re.search(API_CALL + r"issues/(\d+)/comments[^\n]*", cmd)
    if m and re.search(FIELDS, m.group(0)):
        return dict(found, kind="comment", repo=m.group(1), number=m.group(2))
    if re.search(r"\bgit( -C \S+)?( -c \S+)* push\b", cmd) and not re.search(r"--delete|--dry-run|--tags|push \S+ :", cmd):
        return dict(found, kind="push")
    return None


def checkout_of(c, cmd, cwd):
    """The folder the command worked in, if it is a clone of this repo; else the usual clone."""
    dirs = [d.strip("\"'") for d in re.findall(r"(?:^|[;&|( ])(?:cd|git -C) +([^ ;&|)]+)", cmd or "")]
    for d in dirs + [cwd or "", c["local_path"]]:
        d = os.path.join(cwd or "", os.path.expanduser(os.path.expandvars(d))) if d else ""
        if d and os.path.isdir(d):
            origin = re.sub(r"(\.git)?/?$", "", git(d, "remote", "get-url", "origin"))
            if origin.lower().endswith(c["repo"].lower()):
                return d
    return ""


def config_for(sub, cmd, cwd):
    for c in configs():
        if c["found"]:                              # graded from GitHub, once the PR is quiet
            continue
        if sub["repo"]:
            if sub["repo"].lower() == c["repo"].lower():
                return c, checkout_of(c, cmd, cwd)
        else:
            d = checkout_of(dict(c, local_path=""), cmd, cwd)
            if d:
                return c, d
    return None, ""


def resolve(c, sub, folder, posted=""):
    """Fill in the PR, commit and exact text. None when it isn't a submission."""
    if not folder:
        return None
    text = sub["text"] or ""
    m = re.search(r"#issuecomment-(\d+)", posted)
    if sub["kind"] == "comment" and m:
        text = (api("repos/%s/issues/comments/%s" % (c["repo"], m.group(1))) or {}).get("body") or text
    else:
        for f in re.findall(r"(?:--body-file[ =]|--input[ =]|body=@|\s-F )[\"']?([^\s\"']+)", text):
            text += "\n" + read(os.path.join(folder, os.path.expanduser(f)))
    if sub["kind"] == "comment" and not SUBMISSION.search(text):
        return None
    head = git(folder, "rev-parse", "HEAD")
    pr = None
    if sub["kind"] == "comment" and sub["number"]:
        pr = api("repos/%s/pulls/%s" % (c["repo"], sub["number"]))
        if pr is None:                              # an issue: the commit it names decides
            for sha in re.findall(r"\b[0-9a-f]{7,40}\b", text):
                full = git(folder, "rev-parse", "--verify", "-q", sha + "^{commit}")
                if full:
                    head = full
                    pr = next(iter(api("repos/%s/commits/%s/pulls" % (c["repo"], full)) or []), None)
                    if pr:
                        break
            if pr is None:
                return None
    if pr is None:
        m = re.search(r"/pull/(\d+)", posted)
        if m and sub["kind"] == "pr":
            pr = api("repos/%s/pulls/%s" % (c["repo"], m.group(1)))
        else:
            branch = git(folder, "rev-parse", "--abbrev-ref", "HEAD")
            pr = next(iter(api("repos/%s/pulls?state=open&head=%s:%s" % (c["repo"], c["repo"].split("/")[0], branch)) or []), None)
        if pr is None and sub["kind"] == "push":
            return None                             # nobody is reviewing this branch yet
    if pr:
        if sub["kind"] == "pr":
            text = pr.get("body") or text
        theirs = pr["head"]["sha"]
        if sub["kind"] == "comment" and git(folder, "cat-file", "-t", theirs) == "commit":
            head = theirs
    if not head:
        return None
    return {"kind": sub["kind"], "pr": pr["number"] if pr else None, "sha": head, "folder": folder,
            "text": text if sub["kind"] != "push" else "", "comment_on": sub["number"],
            "base": pr["base"]["sha"] if pr else ""}


def digest(*parts):
    return hashlib.sha256("\0".join(str(p) for p in parts).encode()).hexdigest()[:12]


def needed(sub):
    """The grades a submission needs: one bound to the commit, one to the text if that one never saw it."""
    out = [("full", digest("full", sub["sha"]))]
    if sub["text"]:
        out.append(("text", digest("text", sub["sha"], sub["text"])))
    return out


def run_of(c, key):
    d = os.path.join(c["dir"], "runs", key)
    return dict(load(os.path.join(d, "result.json"), {}), dir=d) if os.path.isdir(d) else None


def start(c, sub, again=False):
    """Start whatever grades are missing. Returns the runs that cover this submission."""
    runs = []
    for scope, key in needed(sub):
        have = run_of(c, key)
        if scope == "text":
            full = load(os.path.join(c["dir"], "runs", needed(sub)[0][1], "job.json"), {})
            if full.get("text") == sub["text"]:
                continue                            # the full grade read this exact text
        if have and again and have.get("verdict") not in (None, "pass"):
            os.rename(have["dir"], "%s.%d" % (have["dir"], time.time()))
            have = None
        if not have:
            d = os.path.join(c["dir"], "runs", key)
            try:
                os.mkdir(d)
            except FileExistsError:                 # another hook got here first
                runs.append(run_of(c, key))
                continue
            save(os.path.join(d, "job.json"), dict(sub, scope=scope, key=key, name=c["name"], at=now()))
            detach(["run", c["name"], key], os.path.join(d, "gate.log"))
            have = run_of(c, key)
        runs.append(have)
    return runs


def detach(args, log):
    with open(log, "a") as out:
        subprocess.Popen([sys.executable, os.path.abspath(__file__)] + args, stdin=subprocess.DEVNULL,
                         stdout=out, stderr=out, start_new_session=True, cwd=HOME)


# --- the hook --------------------------------------------------------------
def hook():
    if not os.path.isdir(ROOT):
        return
    data = json.load(sys.stdin)
    tool, tin = data.get("tool_name") or "", data.get("tool_input") or {}
    sub = parse(tool, tin)
    if not sub:
        return
    c, folder = config_for(sub, tin.get("command"), data.get("cwd"))
    if not c:
        return
    if data.get("hook_event_name") == "PostToolUse":
        if c["mode"] != "block":                    # in block mode it was graded before it ran
            out = json.dumps(data.get("tool_response") or "")
            path = os.path.join(c["dir"], "intake-%s.json" % digest(time.time(), os.getpid()))
            save(path, {"sub": sub, "folder": folder, "out": out[-4000:]})
            detach(["intake", c["name"], path], os.path.join(c["dir"], "intake.log"))
        return
    if c["mode"] != "block":
        return

    def deny(why):
        print(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                                 "permissionDecisionReason": "Review gate: " + why}}))
    if sub["kind"] == "push" and re.search(r"\bgit( -C \S+)?( -c \S+)* commit\b", tin.get("command") or ""):
        return deny("commit first, then push in a separate command, so the exact commit can be graded.")
    try:
        done = resolve(c, sub, folder)
    except Access:
        return deny("GitHub refused the sign-in.")
    if not done:
        return
    if done["pr"] and fails_in_a_row(c, done["pr"]) >= 3:
        return deny("this PR failed 3 times in a row. Stop here; Golden has been told and decides what happens next.")
    for run in start(c, done):
        verdict = run.get("verdict")
        if verdict == "pass":
            continue
        report = os.path.join(run["dir"], "report.md")
        if verdict is None:
            return deny("this exact commit and text are being graded. Run `python3 %s wait %s %s`, then repeat this command."
                        % (os.path.abspath(__file__), c["name"], os.path.basename(run["dir"])))
        if verdict == "fail":
            return deny("failed. Read %s. Fix each problem for its whole class: search for similar cases, and add a "
                        "test that fails without the fix. Then commit; the new commit is graded from scratch." % report)
        return deny("no pass (%s). Golden has been told; see %s." % (verdict, report))


def intake(c, path):
    job = load(path, {})
    os.remove(path)
    try:
        sub = resolve(c, job["sub"], job["folder"], job["out"])
    except Access:
        return alert(c, "access", job["sub"].get("number"))
    if sub:
        start(c, sub)
        say("grading", sub["kind"], sub["pr"], sub["sha"][:7])


# --- one sealed Claude session ----------------------------------------------
SCHEMA_FINDING = {"type": "object",
                  "required": ["title", "area", "impact", "evidence", "reproduced", "location", "similar_cases"],
                  "properties": {"title": {"type": "string"}, "area": {"enum": AREAS}, "impact": {"type": "string"},
                                 "evidence": {"type": "string"}, "reproduced": {"type": "boolean"},
                                 "location": {"type": "string"}, "similar_cases": {"type": "string"}}}
SCHEMA_GRADE = {"type": "object",
                "required": ["verdict", "summary", "commands_worked", "blocking", "notes", "checklist", "tests_run", "missing_inputs"],
                "properties": {
                    "verdict": {"enum": ["pass", "fail", "question"]}, "summary": {"type": "string"},
                    "commands_worked": {"type": "boolean", "description": "false if your shell could not run commands, or could not read repo/ or inputs/"},
                    "blocking": {"type": "array", "items": SCHEMA_FINDING},
                    "notes": {"type": "array", "items": {"type": "object", "required": ["title", "area", "detail"], "properties": {
                        "title": {"type": "string"}, "area": {"enum": AREAS}, "detail": {"type": "string"}}}},
                    "checklist": {"type": "array", "items": {"type": "object", "required": ["id", "result", "proof"], "properties": {
                        "id": {"type": "string"}, "result": {"enum": ["ok", "problem", "not_proven", "not_applicable"]},
                        "proof": {"type": "string"}}}},
                    "tests_run": {"type": "array", "items": {"type": "string"}},
                    "missing_inputs": {"type": "array", "items": {"type": "string"}}}}
SCHEMA_SECOND = {"type": "object", "required": ["results"], "properties": {"results": {"type": "array", "items": {
    "type": "object", "required": ["claim", "outcome", "same_as", "fact", "reproduced", "allowed_by", "reason"],
    "properties": {"claim": {"type": "integer"}, "outcome": {"enum": ["confirmed", "note", "refuted", "unsure"]},
                   "same_as": {"type": "integer", "description": "0, or the number of an earlier claim that is the same problem"},
                   "fact": {"type": "string"}, "reproduced": {"type": "boolean"}, "allowed_by": {"type": "string"},
                   "reason": {"type": "string"}}}}}}
SCHEMA_REVIEW = {"type": "object", "required": ["relates", "sent_back", "items", "wrongly_flagged", "additions"], "properties": {
    "relates": {"type": "boolean"}, "sent_back": {"type": "boolean"},
    "items": {"type": "array", "items": {"type": "object", "required": ["title", "gate", "finding", "repeat"], "properties": {
        "title": {"type": "string"}, "gate": {"enum": ["caught", "noted", "missed"]}, "finding": {"type": "string"},
        "repeat": {"type": "boolean"}}}},
    "wrongly_flagged": {"type": "array", "items": {"type": "string"}},
    "additions": {"type": "array", "items": {"type": "string"}}}}

PASS_ENV = ("PATH", "HOME", "USER", "LOGNAME", "SHELL", "LANG", "LC_ALL", "TERM", "CLAUDE_CONFIG_DIR",
            "CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY",
            "NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE")


def sandbox_ready():
    if sys.platform == "darwin":
        return os.path.exists("/usr/bin/sandbox-exec")
    return bool(shutil.which("bwrap") and shutil.which("socat"))


def sealed_settings(cwd):
    private = ["~/.agent-kit", "~/.ssh", "~/.aws", "~/.gnupg", "~/.netrc", "~/.git-credentials", "~/.config/gh",
               "~/.config/gcloud", "~/.docker", "~/.claude/projects", "~/Library/Keychains", "~/Library/Application Support"]
    if not HOME.startswith(os.path.expanduser("~/.agent-kit")):
        private.append(HOME)
    # Nor what the other sessions of this grade were given or wrote.
    private += [os.path.join(os.path.dirname(cwd), n) for n in ("a", "b", "second", "look", "inputs") if n != os.path.basename(cwd)]
    return {"sandbox": {"enabled": True, "failIfUnavailable": True, "allowUnsandboxedCommands": False,
                        "autoAllowBashIfSandboxed": True,
                        "network": {"allowedDomains": [], "strictAllowlist": True, "allowLocalBinding": True},
                        "filesystem": {"denyRead": private}},
            "permissions": {"blockReadsOutsideWorkingDirectories": True}}


def ask(cwd, prompt, schema, minutes, usd, tools="Bash,Read,Grep,Glob,Write,Edit", extra=None):
    """Returns (status, answer, dollars, seconds). Any status but "ok" has no answer."""
    env = {k: os.environ[k] for k in PASS_ENV if k in os.environ}
    # The settings file's sign-in wins, as it does for the watcher. Terminal's own copy can be out of date.
    token = re.search(r"^(?:export\s+)?CLAUDE_CODE_OAUTH_TOKEN=[\"']?([^\s\"']+)", read(os.path.join(HOME, "secrets.env")), re.M)
    if token:
        env["CLAUDE_CODE_OAUTH_TOKEN"] = token.group(1)
    env.update({"PYTHONDONTWRITEBYTECODE": "1", "TMPDIR": os.path.join(cwd, "tmp")}, **(extra or {}))
    os.makedirs(env["TMPDIR"], exist_ok=True)
    args = [CLAUDE, "-p", prompt, "--setting-sources", "", "--settings", json.dumps(sealed_settings(cwd)),
            "--strict-mcp-config", "--tools", tools, "--max-budget-usd", "%.2f" % usd,
            "--no-session-persistence", "--output-format", "json", "--json-schema", json.dumps(schema)]
    if tools:
        args += ["--allowedTools", tools]
    t = time.time()
    try:
        p = subprocess.Popen(args, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, text=True, errors="replace", start_new_session=True)
    except OSError:
        return "crash", None, 0, 0
    try:
        out, err = p.communicate(timeout=minutes * 60)
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        p.communicate()
        return "time", None, usd, time.time() - t        # what it really cost is unknown: count the most
    took = time.time() - t
    if tools and "WITHOUT sandboxing" in err:
        return "sandbox", None, usd, took
    try:
        got = json.loads(out)
        got = [x for x in got if x.get("type") == "result"][-1] if isinstance(got, list) else got
    except (ValueError, IndexError):
        got = {}
    cost = float(got.get("total_cost_usd") or 0)
    if got.get("subtype") == "success" and not got.get("is_error") and isinstance(got.get("structured_output"), dict):
        return "ok", got["structured_output"], cost, took
    text = " ".join([str(got.get("subtype")), str(got.get("result")), err])[:4000]
    if "max_budget" in text:
        return "usd", None, cost, took
    if re.search(r"sandbox.{0,80}(unavailable|not available|missing|required)", text, re.I):
        return "sandbox", None, cost, took
    if re.search(r"usage limit|limit reached|hit your .{0,20}limit|out of usage", text, re.I):
        return "usage", None, cost, took
    if re.search(r"\b401\b|/login|not logged in|authenticat|oauth|expired", text, re.I):
        return "access", None, cost, took
    return "crash", None, cost, took


# --- grading ---------------------------------------------------------------
class Stop(Exception):
    def __init__(self, verdict, alert_kind=None, **words):
        Exception.__init__(self, verdict)
        self.verdict, self.alert_kind, self.words = verdict, alert_kind, words


def stopped(status, c):
    if status in ("time", "usd", "usage"):
        why = {"time": "A grade was stopped at its %s-minute limit." % c["grade_minutes"],
               "usd": "A grade was stopped at its $%s limit." % c["grade_usd"],
               "usage": "Claude's usage limit stopped a grade."}[status]
        return Stop("stopped", "limit", limit=why + " It does not count as a fail.")
    return Stop("crashed", status if status in ("access", "sandbox") else "crash")


def left_today(c):
    left = c["day_usd"] - spent_today(c)
    return min(left, c["own_usd"] - spent_today(c, found=True)) if c["found"] else left


def budget(c, sessions):
    """Dollars each session may use, so that together they stay inside the day's limit."""
    each = min(c["grade_usd"], left_today(c) / sessions)
    if each < min(2, c["grade_usd"]):
        raise Stop("stopped", "limit", limit="Today's $%s limit is used up. Nothing more is graded today." % (c["own_usd"] if c["found"] else c["day_usd"]))
    return each


def session(c, run, *args, **kw):
    """One session, tried once more if it crashes. Every dollar is written down."""
    for attempt in (1, 2):
        status, answer, usd, took = ask(*args, **kw)
        record(c, {"type": "cost", "run": run, "usd": round(usd, 4), "minutes": round(took / 60, 1), "status": status})
        if status != "crash":
            break
    if status != "ok":
        raise stopped(status, c)
    return answer, usd


def comments_on(c, number):
    """Everything said on a PR or issue, oldest first; None when it can't be read."""
    repo = c["repo"]
    got = api("repos/%s/issues/%s/comments" % (repo, number))
    if got is None:
        return None
    out = [{"id": "c%s" % x["id"], "by": x["user"]["login"], "at": x["created_at"], "body": x["body"] or ""} for x in got]
    for x in api("repos/%s/pulls/%s/comments" % (repo, number)) or []:
        out.append({"id": "r%s" % x["id"], "by": x["user"]["login"], "at": x["created_at"],
                    "body": "On %s:\n%s" % (x.get("path"), x["body"] or "")})
    for x in api("repos/%s/pulls/%s/reviews" % (repo, number)) or []:
        if x.get("body"):
            out.append({"id": "v%s" % x["id"], "by": x["user"]["login"], "at": x["submitted_at"] or "",
                        "body": "Review (%s):\n%s" % (x["state"], x["body"])})
    return sorted(out, key=lambda x: x["at"])


def gather(c, job, d):
    """The task and all earlier feedback, as files. Returns what could not be read."""
    os.makedirs(d, exist_ok=True)
    missing, pr = [], None
    numbers = [int(n) for n in c["issues"]]
    if job["pr"]:
        pr = api("repos/%s/pulls/%s" % (c["repo"], job["pr"]))
        if pr is None:
            missing.append("PR #%s could not be read" % job["pr"])
    body = (pr or {}).get("body") or ""
    save(os.path.join(d, "submission.md"), "# What the author submitted\n\nKind: %s\nCommit: %s\n\n## Submission text\n\n%s\n\n## PR description\n\n%s\n"
         % (job["kind"], job["sha"], job["text"] or "(a push, no text)", body or "(no PR yet)"))
    linked = [int(n) for n in re.findall(r"(?:^|[\s(])#(\d+)\b", body + "\n" + (job["text"] or ""))][:6]
    for n in list(dict.fromkeys(([job["pr"]] if job["pr"] else []) + numbers + linked)):
        issue = api("repos/%s/issues/%s" % (c["repo"], n))
        said = comments_on(c, n) if issue else None
        if issue is None or said is None:
            if n == job["pr"] or n in numbers:
                missing.append("#%s could not be read" % n)
            continue
        text = "# #%s %s\n\nBy %s\n\n%s\n" % (n, issue["title"], issue["user"]["login"], issue["body"] or "")
        for x in said:
            role = "REVIEWER" if x["by"].lower() == (c.get("reviewer") or "").lower() else "author side"
            text += "\n---\n## %s, %s (%s)\n\n%s\n" % (x["by"], x["at"], role, x["body"])
        save(os.path.join(d, "thread-%s.md" % n), text)
        for link in re.findall(r"https://github\.com/user-attachments/[^\s)>\"']+", text):
            missing.append("an attachment on #%s was not downloaded: %s" % (n, link))
    save(os.path.join(d, "checklist.md"), checklist_text(c))
    return missing


def snapshot(job, base_name, d):
    """A copy of the exact commit, with no way back to where it came from. Returns the base commit."""
    os.makedirs(d)
    repo = os.path.join(d, "repo")
    rc, _, _ = sh(["git", "clone", "-q", "--no-hardlinks", "--no-checkout", job["folder"], repo], timeout=600)
    if rc:
        raise Stop("crashed", "crash")
    git(repo, "fetch", "-q", "origin", "+refs/remotes/origin/*:refs/gate/*", timeout=600)
    if not git(repo, "cat-file", "-t", job["sha"]):
        sh(["git", "-C", repo, "-c", "protocol.file.allow=always", "fetch", "-q", "origin", job["sha"]], timeout=600)
    base = job.get("from") or git(repo, "merge-base", "refs/gate/" + base_name, job["sha"]) or job.get("base") or ""
    rc, _, _ = sh(["git", "-C", repo, "checkout", "-q", "--detach", job["sha"]], timeout=600)
    if rc or not git(repo, "cat-file", "-t", base or "none"):
        raise Stop("crashed", "crash")
    git(repo, "remote", "remove", "origin")
    if job.get("from"):                             # some projects' own tests compare with the main branch
        git(repo, "update-ref", "refs/remotes/origin/" + base_name, base)
    return base


def risky(c, repo, base, sha):
    files = git(repo, "diff", "--name-only", base, sha).splitlines()
    code = [f for f in files if not re.search(r"\.(md|txt|png|jpg|pdf)$", f, re.I)]
    return any(re.search(c["risk"], f, re.I) for f in code)


# The lock file decides. Nothing in the PR gets to run: no install scripts, no pnpm hooks, no other git.
# Packages are copied, because a grader may change its copy and pnpm otherwise shares one with every project.
INSTALLS = {
    "pnpm-lock.yaml": ["pnpm", "install", "--frozen-lockfile", "--ignore-scripts", "--ignore-pnpmfile", "--package-import-method=clone-or-copy"],
    "package-lock.json": ["npm", "ci", "--ignore-scripts", "--git=git", "--no-audit", "--no-fund"],
}


def install(repo, env):
    for lock, command in INSTALLS.items():
        if os.path.exists(os.path.join(repo, lock)):
            rc, _, _ = sh(command, cwd=repo, env=dict(env, CI="1"), timeout=900)
            return ("The packages in %s are installed, without their install scripts." % lock if rc == 0 else
                    "Installing the packages in %s FAILED: tests may not run. If you needed them to judge this, say so." % lock)
    return "No set-up for this kind of project. Use what is installed."


def prepare(c, d):
    """The project's own set-up, from the private settings. Returns the variables its tests need."""
    env = {k: os.environ[k] for k in PASS_ENV if k in os.environ and k not in ("ANTHROPIC_API_KEY", "CLAUDE_CODE_OAUTH_TOKEN")}
    if not c["prepare"]:
        return {}, install(os.path.join(d, "repo"), env) if c["found"] else "No set-up script. Use what is installed."
    rc, out, _ = sh(["bash", os.path.expanduser(c["prepare"])], cwd=os.path.join(d, "repo"), env=env, timeout=900)
    got = dict(re.findall(r"^([A-Z_][A-Z0-9_]*)=(.*)$", out, re.M))
    return got, "Set-up %s. Variables set for you: %s." % ("ran" if rc == 0 else "FAILED: tests may not run", ", ".join(got) or "none")


def grader(c, key, job, work, which, scope, usd):
    d = os.path.join(work, which)
    base = snapshot(job, c["base"], d)
    shutil.copytree(os.path.join(work, "inputs"), os.path.join(d, "inputs"))
    extra, setup = prepare(c, d) if scope == "full" else ({}, "Not needed for this grade.")
    prompt = read(os.path.join(HERE, "grader.md" if scope == "full" else "text-grader.md"))
    prompt = prompt.replace("@HEAD@", job["sha"]).replace("@BASE@", base).replace("@SETUP@", setup).replace("@MINUTES@", str(c["grade_minutes"]))
    return session(c, key, d, prompt, SCHEMA_GRADE, c["grade_minutes"], usd, extra=extra)


def protected(f):
    """Charges, permissions and migrations, by the grader's word or by the finding's own."""
    text = "%s %s %s" % (f["title"], f["impact"], f["location"])
    return {a for a in PROTECTED if f["area"] == a or re.search(AREA_WORDS[a], text, re.I)}


def settle(blockers, results):
    """The second check's outcomes. It can't dismiss a protected finding, only dispute it."""
    by = {r["claim"]: r for r in results}
    out = []
    for i, f in enumerate(blockers, 1):
        r = by.get(i)
        outcome = r["outcome"] if r else "unsure"
        # A duplicate counts once, but only when the claim it repeats came first and was judged too.
        if r and 0 < r.get("same_as", 0) < i and by.get(r["same_as"]) and by[r["same_as"]].get("same_as", 0) == 0:
            state = "duplicate"
            if outcome == "confirmed" and out[r["same_as"] - 1]["state"] != "confirmed":
                state = "confirmed"
        elif outcome == "confirmed":
            state = "confirmed"
        elif outcome == "unsure" or protected(f):
            state = "disputed"
        else:
            state = outcome
        out.append(dict(f, state=state, areas=sorted(protected(f) | {f["area"]}), second=r))
    return out


def grade(c, key):
    d = os.path.join(c["dir"], "runs", key)
    job = load(os.path.join(d, "job.json"))
    work = os.path.join(WORK, key)
    began = time.time()
    res = {"key": key, "pr": job["pr"], "sha": job["sha"], "scope": job["scope"], "kind": job["kind"],
           "checklist": checklist_version(c), "graders": 0, "findings": [], "notes": [], "missing": [], "summary": ""}
    stop = None
    lock = open(os.path.join(ROOT, "lock"), "w")
    fcntl.flock(lock, fcntl.LOCK_EX)                # one submission at a time
    save(os.path.join(d, "pid"), str(os.getpid()))
    if shutil.which("caffeinate"):
        subprocess.Popen(["caffeinate", "-i", "-w", str(os.getpid())])
    try:
        if superseded(c, job):
            raise Stop("superseded")
        if not res["checklist"]:
            res["missing"] = ["your checklist: " + os.path.join(c["dir"], "checklist.md")]
            raise Stop("question")
        if not sandbox_ready():
            raise Stop("crashed", "sandbox")
        shutil.rmtree(work, ignore_errors=True)
        os.makedirs(WORK, mode=0o700, exist_ok=True)
        os.makedirs(work)
        res["missing"] = gather(c, job, os.path.join(work, "inputs"))
        base = snapshot(job, c["base"], os.path.join(work, "look"))
        two = job["scope"] == "full" and risky(c, os.path.join(work, "look", "repo"), base, job["sha"])
        names = ["a", "b"] if two else ["a"]
        res["graders"] = len(names)
        usd = budget(c, len(names))
        with concurrent.futures.ThreadPoolExecutor(2) as pool:
            jobs = [pool.submit(grader, c, key, job, work, n, job["scope"], usd) for n in names]
            answers, trouble = [], None
            for j in jobs:
                try:
                    answers.append(j.result()[0])
                except Stop as s:
                    trouble = s
        # A grader whose shell never started only read the code.
        if job["scope"] == "full" and not all(a["commands_worked"] for a in answers):
            trouble = trouble or Stop("crashed", "sandbox")
        # Whatever was found still counts, but nothing passes on less than the full check.
        blockers = [f for a in answers for f in a["blocking"]]
        res["notes"] = [n for a in answers for n in a["notes"]]
        res["missing"] += [m for a in answers for m in a["missing_inputs"]]
        res["summary"] = "\n\n".join(a["summary"] for a in answers)
        res["findings"] = [dict(f, state="unchecked", areas=sorted(protected(f) | {f["area"]}), second=None) for f in blockers]
        if trouble and not blockers:
            raise trouble
        if blockers:
            s = os.path.join(work, "second")
            base = snapshot(job, c["base"], s)
            shutil.copytree(os.path.join(work, "inputs"), os.path.join(s, "inputs"))
            os.remove(os.path.join(s, "inputs", "checklist.md"))
            save(os.path.join(s, "inputs", "claims.json"), [dict(f, claim=i) for i, f in enumerate(blockers, 1)])
            extra, setup = prepare(c, s)
            prompt = read(os.path.join(HERE, "second.md")).replace("@HEAD@", job["sha"]).replace("@BASE@", base)
            prompt = prompt.replace("@SETUP@", setup).replace("@MINUTES@", str(c["grade_minutes"]))
            answer, _ = session(c, key, s, prompt, SCHEMA_SECOND, c["grade_minutes"], budget(c, 1), extra=extra)
            res["findings"] = settle(blockers, answer["results"])
        states = {f["state"] for f in res["findings"]}
        res["verdict"] = ("fail" if "confirmed" in states else "disputed" if "disputed" in states else
                          "question" if any(a["verdict"] == "question" for a in answers) else "pass")
        if trouble and res["verdict"] == "pass":
            res.pop("verdict")
        stop = trouble
    except Stop as s:
        stop = s
    except Access:
        stop = Stop("crashed", "access")
    except Exception as e:                           # noqa: BLE001 - a broken gate must say so
        say("gate error: %s" % type(e).__name__, e)
        stop = Stop("crashed", "crash")
    if stop:
        res.setdefault("verdict", stop.verdict)
    res["usd"] = round(sum(r["usd"] for r in rows(c, "cost") if r.get("run") == key), 2)
    res["minutes"] = round((time.time() - began) / 60, 1)
    finish(c, job, res, d, stop)
    shutil.rmtree(work, ignore_errors=True)


def superseded(c, job):
    """A newer commit on the same PR is waiting: grade that one instead."""
    if not job["pr"]:
        return False
    for key in os.listdir(os.path.join(c["dir"], "runs")):
        d = os.path.join(c["dir"], "runs", key)
        other = load(os.path.join(d, "job.json"), {})
        if (other.get("pr") == job["pr"] and other.get("scope") == "full" and other.get("sha") != job["sha"]
                and other.get("at", "") > job["at"] and not os.path.exists(os.path.join(d, "result.json"))):
            return True
    return False


def fails_in_a_row(c, pr):
    n = 0
    for r in rows(c, "grade"):
        if r["pr"] == pr and r["scope"] == "full":
            n = n + 1 if r["verdict"] == "fail" else 0 if r["verdict"] == "pass" else n
    return n


def finish(c, job, res, d, stop):
    count = {s: sum(1 for f in res["findings"] if f["state"] == s) for s in ("confirmed", "disputed", "note", "refuted", "unchecked")}
    save(os.path.join(d, "report.md"), report(c, job, res))
    save(os.path.join(d, "result.json"), res)
    record(c, dict({k: res[k] for k in ("key", "pr", "sha", "scope", "kind", "verdict", "graders", "usd", "minutes", "checklist")},
                   type="grade", mode=c["mode"], submitted=job["at"], **count))
    pr = res["pr"]
    where = "PR #%s" % pr if pr else "a new branch"
    line = "%s at `%s`: **%s**, %d confirmed, %d disputed, %d minor. $%.2f, %.0f min. %s" % (
        where, res["sha"][:7], res["verdict"], count["confirmed"], count["disputed"],
        count["note"] + len(res["notes"]), res["usd"], res["minutes"],
        "CI pending." if c["mode"] == "block" else "Report only: nothing was held back.")
    log_line(c, "🧪 Review gate: " + line + ("\nFull grade on the Mac: `gate.py show %s %s`" % (c["name"], res["key"])))
    # Sent once, already ended, so it is listed with the runs and raises no alert of its own.
    koliseum(c, {"action": "close", "session_id": "gate-%s-%s" % (res["key"], int(time.time())), "repo": c["repo"],
                 "status": "failed" if res["verdict"] == "crashed" else "succeeded", "summary": "Review gate: " + line,
                 "cost_usd": res["usd"], "agent_seconds": int(res["minutes"] * 60), "head_sha": res["sha"][:7]})
    if stop and stop.alert_kind:
        alert(c, stop.alert_kind, pr, **stop.words)
    live = [f for f in res["findings"] if f["state"] in ("confirmed", "disputed", "unchecked")]
    areas = sorted({a for f in live for a in f["areas"]} & URGENT)
    if areas or count["disputed"]:
        alert(c, "serious", pr, areas=", ".join(a.replace("_", " ") for a in areas) or "something the two checks disagree on",
              counts="%d confirmed, %d disputed by the second check, %d not checked twice" % (count["confirmed"], count["disputed"], count["unchecked"]))
    if res["verdict"] == "question" and not c["found"]:   # nobody waits for these: the log line is enough
        alert(c, "question", pr)
    if res["verdict"] == "fail" and res["scope"] == "full" and pr and fails_in_a_row(c, pr) == 3:
        alert(c, "fails", pr)


def report(c, job, res):
    out = ["# Review gate: %s at %s" % ("PR #%s" % res["pr"] if res["pr"] else "new branch", res["sha"][:7]),
           "Verdict: **%s** · scope: %s · graders: %s · checklist version %s" % (res["verdict"], res["scope"], res["graders"], res["checklist"]),
           "CI: pending when graded. Local test results count.", "", res["summary"]]
    for state in ("confirmed", "disputed", "unchecked", "note", "refuted", "duplicate"):
        for f in [f for f in res["findings"] if f["state"] == state]:
            out += ["", "## %s: %s" % (state.capitalize(), f["title"]), "Area: %s · reproduced: %s" % (", ".join(f["areas"]), f["reproduced"]),
                    "Impact: " + f["impact"], "Evidence: " + f["evidence"], "Where: " + f["location"], "Similar cases: " + f["similar_cases"]]
            if f["second"]:
                out += ["Second check (%s): %s" % (f["second"]["outcome"], f["second"]["reason"]), "Allowed by: " + f["second"]["allowed_by"]]
    for title, items in (("Minor notes", ["[%s] %s: %s" % (n["area"], n["title"], n["detail"]) for n in res["notes"]]), ("Missing", res["missing"])):
        if items:
            out += ["", "## " + title] + ["- " + i for i in items]
    return "\n".join(out) + "\n"


# --- after the reviewer answers ----------------------------------------------
def review(c, pr):
    """Compare the reviewer's new comments with what the gate said about the version they saw."""
    grades = [r for r in rows(c, "grade") if r["pr"] == pr and r["verdict"] in ("pass", "fail", "disputed", "question")]
    if not grades:
        return
    seen_path = os.path.join(c["dir"], "seen.json")
    seen = load(seen_path, {})
    known, fresh, threads = set(seen.get(str(pr), [])), [], []
    for n in list(dict.fromkeys([pr] + [int(i) for i in c["issues"]])):
        for x in comments_on(c, n) or []:
            threads.append(x)
            if x["by"].lower() == c["reviewer"].lower() and x["id"] not in known and x["at"] > grades[0]["submitted"]:
                fresh.append(x)
    if not fresh:
        return
    first = min(x["at"] for x in fresh)
    before = [g for g in grades if g["submitted"] < first] or grades[:1]
    last = [g for g in before if g["scope"] == "full"][-1:] or before[-1:]
    shown = [g for g in before if g["sha"] == last[0]["sha"]]
    d = os.path.join(c["dir"], "review-%s" % pr)
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d)
    earlier = [x for x in threads if x["by"].lower() == c["reviewer"].lower() and x["id"] not in {f["id"] for f in fresh}]
    prompt = read(os.path.join(HERE, "review.md"))
    parts = {"@PR@": str(pr),
             "@NEW@": "\n\n---\n".join(x["body"] for x in fresh)[:60000],
             "@EARLIER@": "\n\n---\n".join(x["body"] for x in sorted(earlier, key=lambda x: x["at"])[-15:])[-60000:] or "(none)",
             "@GATE@": "\n\n".join(read(os.path.join(c["dir"], "runs", g["key"], "report.md")) for g in shown)[:60000],
             "@CHECKLIST@": read(os.path.join(c["dir"], "checklist.md"))}
    prompt = re.sub("|".join(parts), lambda m: parts[m.group(0)], prompt)
    try:
        answer, _ = session(c, "review-%s" % pr, d, prompt, SCHEMA_REVIEW, 10, min(2, budget(c, 1)), tools="")
    except Stop as s:
        if s.alert_kind:
            tell_once(c, "review-%s-%s" % (pr, dt.date.today()), s.alert_kind, pr, **s.words)
        return
    finally:
        shutil.rmtree(d, ignore_errors=True)
    seen[str(pr)] = sorted(known | {x["id"] for x in fresh})
    save(seen_path, seen)
    if not answer["relates"]:
        return
    n = {k: sum(1 for i in answer["items"] if i["gate"] == k) for k in ("caught", "noted", "missed")}
    repeats = sum(1 for i in answer["items"] if i["repeat"])
    record(c, dict(n, type="review", pr=pr, sha=last[0]["sha"], gate=last[0]["verdict"], sent_back=answer["sent_back"], repeats=repeats,
                   wrongly_flagged=len(answer["wrongly_flagged"]), detail=answer))
    if answer["additions"]:
        with open(os.path.join(c["dir"], "suggested.md"), "a", encoding="utf-8") as f:
            f.write("\n## PR #%s, %s\n%s\n" % (pr, now()[:10], "\n".join("- " + a for a in answer["additions"])))
    rounds = sum(1 for r in rows(c, "review") if r["pr"] == pr and r["sent_back"])
    log_line(c, "📒 Review gate, PR #%s: the reviewer %s (round %d). The gate caught %d, noted %d, missed %d, wrongly flagged %d. "
             "Repeat findings: %d. Checklist additions to confirm: %d." % (
                 pr, "sent it back" if answer["sent_back"] else "answered", rounds, n["caught"], n["noted"], n["missed"],
                 len(answer["wrongly_flagged"]), repeats, len(answer["additions"])))
    if answer["sent_back"] and last[0]["verdict"] == "pass":
        alert(c, "miss", pr)


def tell_once(c, key, kind, pr=None, **words):
    path = os.path.join(c["dir"], "told.json")
    told = load(path, [])
    if key not in told:
        save(path, (told + [key])[-200:])
        alert(c, kind, pr, **words)


# --- the watcher's regular visit ----------------------------------------------
def revive(c):
    # A grade whose process died (the Mac restarted) never says so itself.
    for key in os.listdir(os.path.join(c["dir"], "runs")):
        d = os.path.join(c["dir"], "runs", key)
        pid = read(os.path.join(d, "pid"))
        if not pid or os.path.exists(os.path.join(d, "result.json")) or alive(pid):
            continue
        job = load(os.path.join(d, "job.json"), {})
        if os.path.exists(os.path.join(d, "retried")):
            save(os.path.join(d, "result.json"), {"key": key, "verdict": "crashed"})
            alert(c, "crash", job.get("pr"))
        else:
            save(os.path.join(d, "retried"), now())
            os.remove(os.path.join(d, "pid"))
            detach(["run", c["name"], key], os.path.join(d, "gate.log"))


def tick(c, on_shift, hours, days):
    lock = open(os.path.join(c["dir"], "tick.lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return
    revive(c)
    state_path = os.path.join(c["dir"], "tick.json")
    state = load(state_path, {})
    # A little under 10 minutes, because the watcher looks every few minutes.
    if time.time() - state.get("at", 0) < 540 and state.get("on") == on_shift:
        return
    save(state_path, {"at": time.time(), "on": on_shift})
    kept = koliseum(c, {"action": "checkin", "watcher": c["name"], "repo": c["repo"], "hours": hours, "days": days, "time_zone": time_zone()})
    if kept is None:
        say("Koliseum did not take the check-in")
    try:
        for pr in sorted({r["pr"] for r in rows(c, "grade") if r["pr"]}):
            review(c, pr)
    except Access:
        tell_once(c, "access-%s" % dt.date.today(), "access")
    full = [r for r in rows(c, "grade") if r["scope"] == "full" and r["verdict"] in ("pass", "fail", "disputed", "question")]
    answered = {(r["pr"], r["sha"]) for r in rows(c, "review")}
    done = os.path.join(c["dir"], "summary-sent")
    if len(full) >= c["summary_after"] and not os.path.exists(done) and all((r["pr"], r["sha"]) in answered for r in full[:c["summary_after"]]):
        save(done, now())
        post(c, "approvals", "reports", summary(c))


def alive(pid):
    rc, out, _ = sh(["ps", "-p", pid.strip(), "-o", "args="])
    return rc == 0 and "gate.py" in out


def time_zone():
    if os.environ.get("TZ"):
        return os.environ["TZ"]
    m = re.search(r"zoneinfo/(.+)$", os.path.realpath("/etc/localtime"))
    return m.group(1) if m else "UTC"


def summary(c):
    grades = [r for r in rows(c, "grade") if r["scope"] == "full" and r["verdict"] in ("pass", "fail", "disputed", "question")]
    reviews = rows(c, "review")
    cost = sum(r["usd"] for r in rows(c, "cost"))
    out = ["🧪 **Review gate: %d submissions graded** · %s" % (len(grades), c["repo"].split("/")[-1])]
    for pr in sorted({g["pr"] for g in grades if g["pr"]}):
        g, r = [x for x in grades if x["pr"] == pr], [x for x in reviews if x["pr"] == pr]
        out.append("- PR #%s: graded %d times (%s). Sent back %d times. Caught %d, noted %d, missed %d, wrongly flagged %d. Repeats: %d." % (
            pr, len(g), ", ".join(x["verdict"] for x in g), sum(x["sent_back"] for x in r), sum(x["caught"] for x in r),
            sum(x["noted"] for x in r), sum(x["missed"] for x in r), sum(x["wrongly_flagged"] for x in r), sum(x["repeats"] for x in r)))
    out.append("Total: caught %d, noted %d, missed %d, wrongly flagged %d. Disputed findings: %d. Cost: $%.2f." % (
        sum(x["caught"] for x in reviews), sum(x["noted"] for x in reviews), sum(x["missed"] for x in reviews),
        sum(x["wrongly_flagged"] for x in reviews), sum(x["disputed"] for x in grades), cost))
    waiting = [g for g in grades if not any(r["pr"] == g["pr"] and r["sha"] == g["sha"] for r in reviews)]
    if waiting:
        out.append("Not reviewed by the reviewer yet: %d." % len(waiting))
    out.append("Blocking is %s." % ("on" if c["mode"] == "block" else "off, and stays off until you turn it on"))
    return "\n".join(out)


# --- the checklist -------------------------------------------------------------
def checklist_text(c):
    """A project's own checklist. Golden's repos also get the general one, which no client's project reads."""
    own = read(os.path.join(c["dir"], "checklist.md"))
    return "\n\n".join(t.strip() for t in (read(os.path.join(ROOT, "general.md")) if c["found"] else "", own) if t.strip()) + "\n"


def checklist_version(c):
    m = re.search(r"^Version: (\d+)", checklist_text(c), re.M)
    return int(m.group(1)) if m else 0


def checklist(c, args):
    path = os.path.join(c["dir"], "checklist.md")
    text = read(path)
    version = re.search(r"^Version: (\d+)", text, re.M)
    if not version:
        say("no checklist yet: put it at %s, with a line \"Version: 1\"" % path)
        return
    if args[:1] == ["add"] and len(args) == 2 and args[1].strip():
        old = os.path.join(c["dir"], "checklist-versions")
        os.makedirs(old, exist_ok=True)
        v = int(version.group(1))
        shutil.copy(path, os.path.join(old, "v%d.md" % v))
        last = max([int(n) for n in re.findall(r"^CL-(\d+)", text, re.M)] or [0])
        text = re.sub(r"^Version: \d+", "Version: %d" % (v + 1), text, count=1, flags=re.M)
        text = text.rstrip() + "\n\nCL-%d %s\n" % (last + 1, args[1].strip())
        save(path, text)
    print(text)


def main(a):
    cmd = a[0] if a else ""
    if cmd == "hook":
        try:
            hook()
        except Exception as e:                       # noqa: BLE001 - never break the session it watches
            say("gate hook: %s" % type(e).__name__)
        return 0
    if cmd == "alert-test" and len(a) > 1 and a[1] in ALERTS:
        c = {"repo": a[2] if len(a) > 2 else "example/project", "dir": ""}
        return 0 if alert(c, a[1], 1, test=True, areas="charges", counts="1 confirmed, 0 disputed by the second check, 0 not checked twice",
                          limit="A grade was stopped at its 30-minute limit. It does not count as a fail.") else 1
    c = config(a[1]) if len(a) > 1 else None
    if not c:
        print(__doc__, file=sys.stderr)
        return 2
    if cmd == "run":
        grade(c, a[2])
    elif cmd == "intake":
        intake(c, a[2])
    elif cmd == "tick":
        tick(c, a[2] == "on", a[3], a[4])
    elif cmd == "wait":
        until = time.time() + 540
        while time.time() < until:
            r = run_of(c, a[2]) or {"verdict": "unknown"}
            if r.get("verdict"):
                print(r["verdict"])
                return 0
            time.sleep(5)
        print("still grading; run this again")
    elif cmd == "grade":
        pr = api("repos/%s/pulls/%s" % (c["repo"], a[2]))
        folder = os.path.expanduser(c["local_path"])
        if c["found"]:
            print("this repo is graded from GitHub, by gate/all.py", file=sys.stderr)
            return 1
        if not pr or not folder:
            print("can't read that PR, or local_path isn't set", file=sys.stderr)
            return 1
        git(folder, "fetch", "-q", "origin", timeout=300)
        start(c, {"kind": "push", "pr": pr["number"], "sha": pr["head"]["sha"], "folder": folder, "text": "", "comment_on": None,
                  "base": pr["base"]["sha"]}, again=True)
        print("grading PR #%s in the background" % a[2])
    elif cmd == "status":
        for r in rows(c):
            if r["type"] in ("grade", "review"):
                print({k: v for k, v in r.items() if k != "detail"})
    elif cmd == "show":
        print(read(os.path.join(c["dir"], "runs", a[2], "report.md"), "no such grade"))
    elif cmd == "summary":
        print(summary(c))
    elif cmd == "checklist":
        checklist(c, a[2:])
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
