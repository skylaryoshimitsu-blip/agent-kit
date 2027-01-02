#!/usr/bin/env python3
"""The review gate for all of Golden's own repos, wherever the work was done.

Run every few minutes on the Mac (gate/install-all-mac.sh). It asks GitHub for Golden's pull requests,
and grades each one once: when it has been quiet for a while, or has merged. It only reports: nothing is
held back, and nothing is written to GitHub. One grade at a time, and a client's project goes first.

Settings are in ~/.agent-kit/gate/all.json, never in a repo:
  owner          the GitHub account whose repos are covered, and whose pull requests are graded
  only, skip     repo names. With "only", no other repo is covered; otherwise all but "skip"
  since          nothing that finished before this is graded
  quiet_minutes  how long a pull request's newest commit must have been there
The checklist every repo gets is ~/.agent-kit/gate/general.md.

  all.py           one visit
  all.py status    what is waiting, and the latest grades
"""
import datetime as dt
import fcntl
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gate  # noqa: E402

SETTINGS = os.path.join(gate.ROOT, "all.json")
STATE = os.path.join(gate.ROOT, "all-state.json")
GITHUB = os.environ.get("GATE_GITHUB", "https://github.com")
WINDOW = 7                  # days. Older than this, a pull request is no longer looked for
# Rules and commands are what an agent runs on, so they count as code.
DOCS = re.compile(r"^(?!(.*/)?(CLAUDE|AGENTS)\.md$|(.*/)?\.claude/).*\.(md|txt|png|jpe?g|gif|svg|pdf)$", re.I)


def covered(s, repo):
    name = repo.split("/")[1].lower()
    only, skip = ([x.lower() for x in s.get(k) or []] for k in ("only", "skip"))
    return name in only if only else name not in skip


def project(s, repo):
    """The repo's gate settings, made the first time. None when Golden set that repo up by hand."""
    for c in gate.configs():
        if c["repo"].lower() == repo.lower():
            return c if c["found"] else None
    name = re.sub(r"[^a-z0-9_-]", "-", repo.split("/")[1].lower())
    if name == "all" or os.path.exists(os.path.join(gate.ROOT, name + ".json")):
        name = "own-" + name
    gate.save(os.path.join(gate.ROOT, name + ".json"),
              {"repo": repo, "found": True, "mode": "report", "approvals_channel": s.get("approvals_channel", "")})
    return gate.config(name)


def waiting(s):
    """Golden's pull requests that are open or merged and changed lately, oldest first. None when GitHub can't be read."""
    start = max(s["since"], (dt.datetime.now(dt.timezone.utc) - dt.timedelta(days=WINDOW)).strftime("%Y-%m-%dT%H:%M:%SZ"))
    out = []
    for which in ("is:merged+merged", "is:open+updated"):
        got = gate.api("search/issues?q=user:%s+author:%s+is:pr+%s:%%3E=%s" % (s["owner"], s["owner"], which, start))
        if got is None:
            return None
        for x in got:
            repo = "/".join(x["repository_url"].split("/")[-2:])
            if covered(s, repo):
                out.append({"id": "%s#%d" % (repo, x["number"]), "repo": repo, "pr": x["number"], "updated": x["updated_at"],
                            "merged": which.startswith("is:merged")})
    return out


def clone(c, pr):
    """A copy of the repo that only the gate uses, with this pull request in it. Returns the folder."""
    d = os.path.join(c["dir"], "clone")
    if not os.path.isdir(d):
        gate.sh(["git", "init", "-q", "--bare", d])
    rc, _, _ = gate.sh(["git", "-C", d, "-c", "credential.helper=", "-c", "credential.helper=!%s auth git-credential" % gate.GH,
                        "fetch", "-q", "--prune", "%s/%s.git" % (GITHUB, c["repo"]), "+refs/heads/*:refs/remotes/origin/*",
                        "+refs/pull/%d/head:refs/remotes/origin/gate-pr-%d" % (pr, pr)],
                       env=dict(os.environ, GIT_TERMINAL_PROMPT="0"), timeout=600)
    return d if rc == 0 else ""


def came_from(d, pr):
    """The commit this pull request started from. Once merged, main holds its commits, so look just before the merge."""
    into = pr["merge_commit_sha"] + "^1" if pr.get("merged_at") else "refs/remotes/origin/" + pr["base"]["ref"]
    return gate.git(d, "merge-base", into, pr["head"]["sha"])


def busy():
    """Is a grade running or about to? Then this visit starts none, so a client's project never waits behind these."""
    for c in gate.configs():
        runs = os.path.join(c["dir"], "runs")
        for key in os.listdir(runs):
            d = os.path.join(runs, key)
            if "." in key or os.path.exists(os.path.join(d, "result.json")):
                continue
            pid = gate.read(os.path.join(d, "pid"))
            # No process yet: it has just been started, unless it is so old that it never will be.
            if gate.alive(pid) if pid else time.time() - os.path.getmtime(d) < 3600:
                return True
    return False


def visit(s):
    state = gate.load(STATE, {})
    me = {"repo": s["owner"] + "/agent-kit", "dir": gate.ROOT, "approvals_channel": s.get("approvals_channel", "")}
    if time.time() - state.get("checked_in", 0) >= 540:
        if gate.koliseum(me, {"action": "checkin", "watcher": "review-gate", "repo": me["repo"], "hours": "00-24", "days": "1,2,3,4,5,6,7",
                              "time_zone": gate.time_zone()}) is None:
            gate.say("Koliseum did not take the check-in")
        state["checked_in"] = time.time()
    for c in gate.configs():
        if c["found"]:
            gate.revive(c)
    try:
        prs = waiting(s)
        if prs is None:
            gate.say("could not read the pull requests")
        else:
            state["prs"] = choose(s, prs, state.get("prs", {}))
    except gate.Access:
        gate.tell_once(me, "access-%s" % dt.date.today(), "access")
    gate.save(STATE, state)


def choose(s, prs, known):
    """Look at what changed, and start at most one grade. Returns what to remember."""
    free, seen = not busy(), {}
    for x in sorted(prs, key=lambda x: (not x["merged"], x["updated"])):
        was = seen[x["id"]] = dict(known.get(x["id"]) or {"since": time.time()})
        if was.get("done") and was.get("updated") == x["updated"]:
            continue
        pr = gate.api("repos/%s/pulls/%d" % (x["repo"], x["pr"]))
        if not pr:
            continue
        if was.get("sha") != pr["head"]["sha"]:
            was.update(sha=pr["head"]["sha"], since=time.time(), done=False)
        was["updated"] = x["updated"]
        if was.get("done") or not free or not (pr.get("merged_at") or time.time() - was["since"] >= 60 * s.get("quiet_minutes", 15)):
            continue
        c = project(s, x["repo"])
        if not c:
            was["done"] = "set up by hand"
            continue
        if gate.left_today(c) < 2 * min(2, c["grade_usd"]):
            was["wait"] = "today's limit"
            free = False
            continue
        was["done"], free = begin(c, pr), False
        was.pop("wait", None)
        if not was["done"]:                         # tried again on the next visit, a few times
            was["tries"] = was.get("tries", 0) + 1
            if was["tries"] >= 3:
                was["done"] = "could not be read"
                gate.log_line(c, "🧪 Review gate: PR #%d could not be fetched from GitHub, so it was not graded." % x["pr"])
    return seen


def begin(c, pr):
    """Start the grade. Returns what was done, or nothing when the code could not be fetched."""
    d, sha = clone(c, pr["number"]), pr["head"]["sha"]
    start = came_from(d, pr) if d else ""
    if not start or not gate.git(d, "cat-file", "-t", sha):
        return ""
    files = gate.git(d, "diff", "--name-only", start, sha).splitlines()
    if all(DOCS.match(f) for f in files):
        return "documents only"
    gate.start(c, {"kind": "pr", "pr": pr["number"], "sha": sha, "folder": d, "text": "", "comment_on": None, "base": pr["base"]["sha"], "from": start})
    gate.say("grading", c["repo"], pr["number"], sha[:7])
    return "graded"


def status(s):
    for name, x in sorted(gate.load(STATE, {}).get("prs", {}).items()):
        print("%-45s %s" % (name, x.get("done") or x.get("wait") or "waiting"))
    for c in gate.configs():
        for r in gate.rows(c, "grade")[-5:] if c["found"] else []:
            print("%s  %s PR #%s: %s, $%.2f  (gate.py show %s %s)" % (r["at"], c["repo"].split("/")[1], r["pr"], r["verdict"], r["usd"], c["name"], r["key"]))


def main(a):
    s = gate.load(SETTINGS)
    if not isinstance(s, dict) or not s.get("owner") or not s.get("since"):
        print(__doc__, file=sys.stderr)
        return 2
    if a == ["status"]:
        status(s)
        return 0
    lock = open(os.path.join(gate.ROOT, "all.lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        return 0
    visit(s)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
