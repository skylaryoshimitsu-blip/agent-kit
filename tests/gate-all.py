#!/usr/bin/env python3
"""Checks gate/all.py from end to end, with the stand-ins of tests/gate.py and a made-up GitHub. Sends nothing.

Usage: python3 tests/gate-all.py
"""
import importlib.util
import json
import os
import subprocess
import sys
import time
import unittest

spec = importlib.util.spec_from_file_location("gate_tests", os.path.join(os.path.dirname(os.path.abspath(__file__)), "gate.py"))
t = importlib.util.module_from_spec(spec)
spec.loader.exec_module(t)
PNPM = r'''#!/usr/bin/env python3
import json, os, sys
d = os.path.dirname(os.path.abspath(__file__)) + "/../"
with open(d + "installs.jsonl", "a") as f: f.write(json.dumps({"args": sys.argv[1:], "env": dict(os.environ)}) + "\n")
sys.exit(os.path.exists(d + "no-packages"))
'''
QUERY = "search/issues?q=user:Me+author:Me+is:pr+%s:%%3E=2099-01-01T00:00:00Z"


class All(unittest.TestCase):
    for name in ("write", "git", "answers", "gate", "settle", "environ", "lines", "calls"):
        locals()[name] = t.Gate.__dict__[name]

    def setUp(self):
        t.Gate.setUp(self)
        self.env.update(GATE_GITHUB=self.t + "/github")
        self.write("bin/pnpm", PNPM)
        os.chmod(self.t + "/bin/pnpm", 0o755)
        self.write("home/gate/general.md", "Version: 4\n\nG-1 General rule.\n")
        self.settings()
        self.far = self.t + "/github/Me/Own.git"
        self.git("init", "-q", "-b", "main", self.far, cwd=self.t)
        for k, v in (("user.email", "t@example.com"), ("user.name", "t"), ("uploadpack.allowAnySHA1InWant", "true")):
            self.git("config", k, v, cwd=self.far)
        self.start = self.add("README.md")
        self.prs = {}

    commit = t.Gate.commit
    github = t.Gate.github

    def settings(self, **more):
        self.write("home/gate/all.json", json.dumps(dict({"owner": "Me", "since": "2099-01-01T00:00:00Z", "quiet_minutes": 15}, **more)))

    def add(self, *paths):
        for p in paths:
            self.write("github/Me/Own.git/" + p, str(time.time()))
        self.git("add", "-A", cwd=self.far)
        self.git("commit", "-q", "-m", "x", cwd=self.far)
        return self.git("rev-parse", "HEAD", cwd=self.far)

    def pr(self, n, *paths, merge=None, repo="Own"):
        """Open (or add to) pull request n, and merge it if asked."""
        self.git("checkout", "-q", "-B", "b%d" % n, *([] if n in self.prs else ["main"]), cwd=self.far)
        sha = self.add(*paths)
        self.git("update-ref", "refs/pull/%d/head" % n, sha, cwd=self.far)
        x = {"number": n, "title": "T", "body": "B", "user": {"login": "Me"}, "head": {"sha": sha}, "merged_at": None, "merge_commit_sha": None,
             "base": {"ref": "main", "sha": self.start}, "updated_at": "2099-01-02T00:00:%02dZ" % (len(self.prs) + time.time() % 10), "repo": repo}
        self.git("checkout", "-q", "main", cwd=self.far)
        if merge:
            self.git("merge", "-q", *({"squash": ["--squash"], "merge": ["--no-ff"]}[merge]), "b%d" % n, cwd=self.far)
            if merge == "squash":
                self.git("commit", "-q", "-m", "s", cwd=self.far)
            x.update(merged_at="2099-01-02T00:00:00Z", merge_commit_sha=self.git("rev-parse", "HEAD", cwd=self.far))
        self.prs[n] = x
        self.publish()
        return sha

    def publish(self):
        data = {QUERY % k: {"total_count": 0, "items": []} for k in ("is:merged+merged", "is:open+updated")}
        for n, x in self.prs.items():
            path = "repos/Me/%s" % x["repo"]
            data[QUERY % ("is:merged+merged" if x["merged_at"] else "is:open+updated")]["items"].append(
                {"number": n, "repository_url": "https://api.github.com/" + path, "updated_at": x["updated_at"]})
            data["%s/pulls/%d" % (path, n)] = x
            data["%s/issues/%d" % (path, n)] = {"title": "T", "user": {"login": "Me"}, "body": "B"}
            data["%s/issues/%d/comments" % (path, n)] = []
        self.write("github.json", json.dumps(data))

    def visit(self, *a):
        p = subprocess.run([sys.executable, t.KIT + "/gate/all.py"] + list(a), env=self.env, capture_output=True, text=True, timeout=60)
        self.assertNotIn("Traceback", p.stderr)
        for _ in range(400):
            busy = subprocess.run(["pgrep", "-f", "gate.py run"], capture_output=True, text=True).stdout.split()
            if not [b for b in busy if self.home in self.environ(b)]:
                break
            time.sleep(0.05)
        return p.stdout

    def state(self, change=None):
        path = self.home + "/gate/all-state.json"
        with open(path) as f:
            s = json.load(f)
        if change:
            for x in s["prs"].values():
                x.update(change)
            self.write("home/gate/all-state.json", json.dumps(s))
        return s["prs"]

    def grades(self, name="own"):
        return [(r["pr"], r["verdict"]) for r in self.lines("home/gate/%s/log.jsonl" % name) if r["type"] == "grade"]

    def alerts(self):
        return [r["alert"] for r in self.lines("home/gate/own/log.jsonl") if r["type"] == "alert"]

    # --- what is graded, and when
    def test_a_merged_pull_request_is_graded_once_on_its_own_changes(self):
        for n, how in ((1, "squash"), (2, "merge")):
            sha = self.pr(n, "src/%d.ts" % n, merge=how)
            self.visit()
            self.assertEqual(self.calls("grade")[-1]["head"], sha)
            prompt = self.calls("grade")[-1]["args"][1]
            base = self.git("merge-base", self.prs[n]["merge_commit_sha"] + "^1", sha, cwd=self.far)
            self.assertIn("git -C repo diff %s %s" % (base, sha), prompt)
            self.assertEqual((self.calls("grade")[-1]["main"], self.calls("grade")[-1]["remotes"]), (base, ""))
            self.assertEqual(self.git("diff", "--name-only", base, sha, cwd=self.far), "src/%d.ts" % n)
        self.visit()
        self.assertEqual(self.grades(), [(1, "pass"), (2, "pass")])

    def test_an_open_one_waits_until_it_is_quiet(self):
        self.pr(1, "a.ts")
        self.visit()
        self.assertEqual(self.calls(), [])
        self.state({"since": time.time() - 901})
        sha = self.pr(1, "b.ts")                         # a new commit: the wait starts over
        self.visit()
        self.assertEqual(self.calls(), [])
        self.state({"since": time.time() - 901})
        self.visit()
        self.visit()
        self.assertEqual([c["head"] for c in self.calls("grade")], [sha])

    def test_documents_are_skipped_but_an_agents_rules_are_not(self):
        self.pr(1, "docs/a.md", "logo.png", merge="squash")
        self.visit()
        self.assertEqual((self.calls(), self.state()["Me/Own#1"]["done"]), ([], "documents only"))
        self.pr(2, "CLAUDE.md", merge="squash")
        self.pr(3, ".claude/commands/x.md", merge="squash")
        self.visit()
        self.visit()
        self.assertEqual(sorted(self.grades()), [(2, "pass"), (3, "pass")])

    def test_only_the_repos_asked_for(self):
        self.pr(1, "a.ts", merge="squash")
        for s in ({"only": ["other"]}, {"skip": ["own"]}):
            self.settings(**s)
            self.visit()
        self.assertEqual(self.calls(), [])
        self.settings(only=["OWN"], skip=["own"])
        self.visit()
        self.assertEqual(len(self.calls()), 1)

    def test_one_at_a_time_and_a_clients_project_first(self):
        os.makedirs(self.home + "/gate/p/runs/waiting")
        self.pr(1, "a.ts", merge="squash")
        self.pr(2, "b.ts", merge="squash")
        self.visit()
        self.assertEqual(self.calls(), [])
        self.write("home/gate/p/runs/waiting/result.json", "{}")
        self.visit()
        self.assertEqual(len(self.grades()), 1)
        self.visit()
        self.assertEqual(len(self.grades()), 2)

    def test_a_grade_that_never_started_does_not_hold_everything_up(self):
        os.makedirs(self.home + "/gate/p/runs/stuck")
        os.utime(self.home + "/gate/p/runs/stuck", (1, 1))
        self.pr(1, "a.ts", merge="squash")
        self.visit()
        self.assertEqual(len(self.grades()), 1)

    def test_clients_keep_their_share_of_the_day(self):
        self.pr(1, "a.ts", merge="squash")
        at = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        self.write("home/gate/own.json", json.dumps({"repo": "Me/Own", "found": True}))
        self.write("home/gate/own/log.jsonl", json.dumps({"type": "cost", "usd": 22, "at": at}) + "\n")
        self.visit()
        self.assertEqual((self.calls(), self.state()["Me/Own#1"]["wait"]), ([], "today's limit"))
        self.hook = lambda c: t.Gate.hook(self, c)
        t.Gate.github(self)
        self.hook("git push")
        self.assertEqual(self.grades("p"), [(7, "pass")])

    def test_what_cannot_be_fetched_is_given_up_out_loud(self):
        self.pr(1, "a.ts", merge="squash")
        self.env["GATE_GITHUB"] = self.t + "/nowhere"
        for _ in range(4):
            self.visit()
        self.assertEqual((self.calls(), self.state()["Me/Own#1"]["done"]), ([], "could not be read"))
        self.assertEqual(len([s for s in self.lines("sent.jsonl") if "could not be fetched" in json.dumps(s["body"]) and s["to"].endswith("logs")]), 1)

    # --- how
    def test_the_general_checklist_is_for_own_repos_only(self):
        spec = importlib.util.spec_from_file_location("g", t.KIT + "/gate/gate.py")
        g = importlib.util.module_from_spec(spec)
        os.environ["AGENT_KIT_HOME"] = self.home
        self.addCleanup(os.environ.pop, "AGENT_KIT_HOME")
        spec.loader.exec_module(g)
        self.write("home/gate/own.json", json.dumps({"repo": "Me/Own", "found": True}))
        self.write("home/gate/own/checklist.md", "Version: 1\n\nCL-1 Own rule.\n")
        self.assertIn("General rule", g.checklist_text(g.config("own")))
        self.assertIn("Own rule", g.checklist_text(g.config("own")))
        self.assertNotIn("General rule", g.checklist_text(g.config("p")))

    def test_packages_are_installed_without_running_anything_from_them(self):
        self.pr(1, "a.ts", "pnpm-lock.yaml", merge="squash")
        self.visit()
        got = self.lines("installs.jsonl")
        self.assertEqual(len(got), 1)
        for flag in ("--ignore-scripts", "--ignore-pnpmfile", "--frozen-lockfile", "--package-import-method=clone-or-copy"):
            self.assertIn(flag, got[0]["args"])
        for name in ("GH_TOKEN", "KOLISEUM_INGEST_SECRET", "DISCORD_BOT_TOKEN"):
            self.assertNotIn(name, got[0]["env"])
        self.assertIn("are installed", self.calls("grade")[0]["args"][1])
        self.write("no-packages", "")
        self.pr(2, "b.ts", merge="squash")
        self.visit()
        self.assertIn("FAILED", self.calls("grade")[1]["args"][1])

    def test_only_serious_findings_reach_the_phone(self):
        self.answers(grade=[t.graded(verdict="question", missing=["x"]), t.graded(t.finding("X", "security"))])
        self.pr(1, "a.ts", merge="squash")
        self.visit()
        self.assertEqual((self.grades(), self.alerts()), ([(1, "question")], []))
        self.pr(2, "b.ts", merge="squash")
        self.visit()
        self.assertEqual((self.grades()[1], self.alerts()), ((2, "fail"), ["serious"]))

    def test_the_settings_files_sign_in_wins(self):
        self.write("home/secrets.env", 'CLAUDE_CODE_OAUTH_TOKEN="good"\n')
        self.env["CLAUDE_CODE_OAUTH_TOKEN"] = "bad\ntoken"
        self.pr(1, "a.ts", merge="squash")
        self.visit()
        self.assertEqual(self.calls("grade")[0]["env"]["CLAUDE_CODE_OAUTH_TOKEN"], "good")

    def test_work_on_this_computer_is_left_to_the_visit(self):
        self.write("home/gate/p.json", json.dumps({"repo": "Org/App", "found": True}))
        t.Gate.hook(self, "git push")
        self.assertEqual(self.calls(), [])

    def test_it_checks_in_and_says_when_github_refuses(self):
        self.publish()
        self.visit()
        self.visit()
        self.assertEqual([s["body"]["watcher"] for s in self.lines("sent.jsonl") if s["body"].get("action") == "checkin"], ["review-gate"])
        self.write("gh-401", "")
        self.visit()
        self.visit()
        self.assertEqual([r["alert"] for r in self.lines("home/gate/log.jsonl")], ["access"])

    def test_installer(self):
        self.write("bin/launchctl", "#!/bin/sh\n")
        os.chmod(self.t + "/bin/launchctl", 0o755)
        os.remove(self.home + "/gate/all.json")
        os.remove(self.home + "/gate/general.md")
        self.write("home/gate/p.json", json.dumps({"repo": "Org/App", "reviewer": "lead", "approvals_channel": "77"}))
        self.write("list.md", "Version: 2\n")
        run = lambda *a: subprocess.run(["bash", t.KIT + "/gate/install-all-mac.sh"] + list(a), env=self.env, capture_output=True, text=True)
        self.assertNotEqual(run("Me").returncode, 0)
        got = run("Me", self.t + "/list.md", "koliseum")
        self.assertEqual(got.returncode, 0, got.stderr)
        self.assertIn("koliseum only", got.stdout)
        with open(self.home + "/gate/all.json") as f:
            first = json.load(f)
        self.assertEqual((first["only"], first["approvals_channel"]), (["koliseum"], "77"))
        self.assertEqual(run("Me", "").returncode, 0)
        self.assertIn("every repo", run("Me", "", "all").stdout)
        with open(self.home + "/gate/all.json") as f:
            self.assertEqual(json.load(f), dict(first, only=[]))
        import plistlib
        with open(self.t + "/Library/LaunchAgents/com.agentkit.gate.plist", "rb") as f:
            self.assertEqual(plistlib.load(f)["StartInterval"], 300)


def everything():
    names = unittest.TestLoader().getTestCaseNames(All)
    parts = [subprocess.Popen([sys.executable, os.path.abspath(__file__)] + ["All." + n for n in names[i::4]]) for i in range(4)]
    failed = [p for p in parts if p.wait()]
    print("%d tests, %s" % (len(names), "some FAILED" if failed else "all passed"))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(everything()) if len(sys.argv) == 1 else unittest.main()
