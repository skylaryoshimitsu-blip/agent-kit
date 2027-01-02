#!/usr/bin/env python3
"""Checks gate/gate.py from end to end with stand-ins for gh, claude and curl. Sends nothing.

Usage: python3 tests/gate.py            (all, side by side)
       python3 tests/gate.py Gate.<test>
"""
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

APPROVALS = "https://discord.com/api/v10/channels/5/messages"      # the bot's channel, not the webhook's
KIT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.dont_write_bytecode = True

GH = r'''#!/usr/bin/env python3
import json, os, re, sys
d = os.path.dirname(os.path.abspath(__file__)) + "/../"
if os.path.exists(d + "gh-401"): sys.exit("HTTP 401: Bad credentials")
url = re.sub(r"[?&]per_page=.*", "", sys.argv[-1])
data = json.load(open(d + "github.json"))
if url not in data: sys.exit("HTTP 404")
print(json.dumps(data[url]))
'''
# Each call takes the next answer for its kind; the last one repeats.
CLAUDE = r'''#!/usr/bin/env python3
import fcntl, json, os, sys, time
d = os.path.dirname(os.path.abspath(__file__)) + "/../"
a = sys.argv
schema = json.loads(a[a.index("--json-schema") + 1])["properties"]
kind = "second" if "results" in schema else "review" if "sent_back" in schema else "text" if "text of one submission" in a[2] else "grade"
with open(d + "claude.lock", "w") as l:
    fcntl.flock(l, fcntl.LOCK_EX)
    with open(d + "calls.jsonl", "a") as f:
        f.write(json.dumps({"kind": kind, "cwd": os.getcwd(), "env": dict(os.environ), "args": a[1:],
          "files": sorted(os.listdir("inputs")) if os.path.isdir("inputs") else [],
          "remotes": os.popen("git -C repo remote 2>/dev/null").read(), "main": os.popen("git -C repo rev-parse -q --verify origin/main 2>/dev/null").read().strip(), "head": os.popen("git -C repo rev-parse HEAD 2>/dev/null").read().strip()}) + "\n")
    answers = json.load(open(d + "answers.json"))
    mine = answers.get(kind) or ["crash"]
    now = mine.pop(0) if len(mine) > 1 else mine[0]
    answers[kind] = mine
    json.dump(answers, open(d + "answers.json", "w"))
if now == "hang": time.sleep(30)
if now == "crash": sys.exit("boom")
if now == "login": sys.exit("Not logged in. Please run /login")
if now == "usage": print(json.dumps({"subtype": "error", "is_error": True, "result": "You have hit your session limit"})); sys.exit(1)
if now == "unsealed": print("Commands will run WITHOUT sandboxing.", file=sys.stderr)
print(json.dumps({"type": "result", "subtype": "success", "total_cost_usd": 1.5, "structured_output": now}))
'''
CURL = r'''#!/usr/bin/env python3
import json, os, sys
d = os.path.dirname(os.path.abspath(__file__)) + "/../"
a = sys.argv
body = a[a.index("-d") + 1] if "-d" in a else sys.stdin.read()
if os.path.exists(d + "discord-down") and any("discord" in x for x in a): sys.exit("404" if any(x.startswith("-f") for x in a) else 0)
with open(d + "sent.jsonl", "a") as f:
    f.write(json.dumps({"to": next(x for x in a if x.startswith("http")), "body": json.loads(body)}) + "\n")
print('{"discord": true}')
'''


def finding(title="Totals are wrong", area="other", impact="Bad number"):
    return {"title": title, "area": area, "impact": impact, "evidence": "SECRET-CODE", "reproduced": True,
            "location": "app/x.py:1", "similar_cases": ""}


def graded(*blocking, verdict=None, missing=(), shell=True):
    return {"commands_worked": shell, "verdict": verdict or ("fail" if blocking else "pass"), "summary": "s", "blocking": list(blocking),
            "notes": [], "checklist": [], "tests_run": [], "missing_inputs": list(missing)}


def second(*outcomes, same=()):
    same = dict(same)
    return {"results": [{"claim": i, "outcome": o, "same_as": same.get(i, 0), "fact": "", "reproduced": True,
                         "allowed_by": "", "reason": "r"} for i, o in enumerate(outcomes, 1)]}


class Gate(unittest.TestCase):
    def setUp(self):
        self.t = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, self.t, True)
        for name, text in (("gh", GH), ("claude", CLAUDE), ("curl", CURL), ("bwrap", "#!/bin/sh\n"), ("socat", "#!/bin/sh\n")):
            self.write("bin/" + name, text)
            os.chmod(self.t + "/bin/" + name, 0o755)
        self.home = self.t + "/home"
        self.write("home/gate/p.json", json.dumps({"repo": "Org/App", "reviewer": "lead", "issues": [2], "local_path": self.t + "/app"}))
        self.env = {"PATH": self.t + "/bin:" + os.environ["PATH"], "HOME": self.t, "AGENT_KIT_HOME": self.home,
                    "DISCORD_LOG_WEBHOOK": "http://discord/logs", "DISCORD_APPROVALS_WEBHOOK": "http://discord/approvals",
                    "DISCORD_LOG_MIRROR_WEBHOOK": "http://discord/client-mirror", "KOLISEUM_INGEST_SECRET": "k",
                    "KOLISEUM_INGEST_URL": "http://koliseum", "GH_TOKEN": "hidden", "TZ": "UTC",
                    "DISCORD_BOT_TOKEN": "t", "DISCORD_APPROVALS_CHANNEL_ID": "5"}
        self.write("home/gate/p/checklist.md", "Version: 1\n\nCL-1 Works.\n")
        self.app = self.t + "/app"
        self.git("init", "-q", "-b", "main", self.app, cwd=self.t)
        self.git("config", "user.email", "t@example.com")
        self.git("config", "user.name", "t")
        self.git("remote", "add", "origin", "https://github.com/org/app.git")
        self.commit("README.md")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("checkout", "-q", "-b", "work")
        self.sha = self.commit("app/x.py")
        self.answers()
        self.github()

    def write(self, path, text):
        path = os.path.join(self.t, path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)

    def git(self, *a, cwd=None):
        return subprocess.run(["git"] + list(a), cwd=cwd or self.app, check=True, capture_output=True, text=True).stdout.strip()

    def commit(self, path):
        self.write("app/" + path, str(time.time()))
        self.git("add", "-A")
        self.git("commit", "-q", "-m", path)
        return self.git("rev-parse", "HEAD")

    def answers(self, grade=None, second_=None, text=None, review=None):
        self.write("answers.json", json.dumps({"grade": grade or [graded()], "second": second_ or [second("confirmed")],
                                               "text": text or [graded()], "review": review or ["crash"]}))

    def github(self, comments=(), body="Does #9"):
        pr = {"number": 7, "title": "T", "body": body, "user": {"login": "me"},
              "head": {"sha": self.git("rev-parse", "work")}, "base": {"sha": self.git("rev-parse", "main")}}
        data = {"repos/Org/App/pulls/7": pr, "repos/Org/App/pulls?state=open&head=Org:work": [pr],
                "repos/Org/App/issues/comments/55": {"body": "Submission: 3 files changed"}}
        for n in (2, 7, 9):
            data["repos/Org/App/issues/%d" % n] = {"title": "Task", "user": {"login": "lead"}, "body": "Do it"}
            data["repos/Org/App/issues/%d/comments" % n] = list(comments) if n == 7 else []
        data["repos/Org/App/pulls/7/comments"] = data["repos/Org/App/pulls/7/reviews"] = []
        self.write("github.json", json.dumps(data))

    def gate(self, *a, stdin="", **env):
        p = subprocess.run([sys.executable, KIT + "/gate/gate.py"] + list(a), env=dict(self.env, **env), input=stdin,
                           capture_output=True, text=True, timeout=60)
        self.assertNotIn("Traceback", p.stderr)
        return p.stdout

    def hook(self, command, event="PostToolUse", out="", wait=True):
        got = self.gate("hook", stdin=json.dumps({"hook_event_name": event, "tool_name": "Bash", "cwd": self.app,
                                                  "tool_input": {"command": command}, "tool_response": {"stdout": out}}))
        if wait:
            self.settle()
        return got

    def settle(self):
        """Wait for the background work to end."""
        quiet = 0
        for _ in range(400):
            busy = subprocess.run(["pgrep", "-f", "gate.py (run|intake) p"], capture_output=True, text=True).stdout.split()
            busy = [p for p in busy if self.home in self.environ(p)]
            quiet = 0 if busy else quiet + 1
            if quiet >= 3:
                return
            time.sleep(0.05)
        self.fail("background work did not end")

    @staticmethod
    def environ(pid):
        try:
            with open("/proc/%s/environ" % pid) as f:
                return f.read()
        except OSError:
            return subprocess.run(["ps", "eww", "-p", pid], capture_output=True, text=True).stdout

    def lines(self, name):
        try:
            with open(os.path.join(self.t, name)) as f:
                return [json.loads(x) for x in f]
        except OSError:
            return []

    def grades(self):
        return [r for r in self.lines("home/gate/p/log.jsonl") if r["type"] == "grade"]

    def alerts(self):
        return [r["alert"] for r in self.lines("home/gate/p/log.jsonl") if r["type"] == "alert"]

    def calls(self, kind=None):
        return [c for c in self.lines("calls.jsonl") if kind in (None, c["kind"])]

    # --- what counts as a submission
    def test_what_is_a_submission(self):
        spec = importlib.util.spec_from_file_location("gate", KIT + "/gate/gate.py")
        g = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(g)
        for cmd, kind in (("gh pr create --title x --body y", "pr"), ("cd /a && git push -u origin b", "push"),
                          ("git -C /a push", "push"), ("gh pr comment 7 --body hi", "comment"),
                          ("gh issue comment 23 --body-file f", "comment"),
                          ("gh api repos/o/r/pulls -f title=x -f head=b", "pr"),
                          ("gh api -X POST repos/o/r/issues/7/comments -F body=@f", "comment"),
                          ("gh api repos/o/r/pulls", None), ("gh api -X GET repos/o/r/pulls -f state=open", None),
                          ("gh api repos/o/r/issues/7/comments", None), ("git push --dry-run", None),
                          ("git push origin --delete b", None), ("git stash push", None), ("git status", None), ("ls", None)):
            got = g.parse("Bash", {"command": cmd})
            self.assertEqual(got and got["kind"], kind, cmd)

    def test_other_repos_and_plain_replies_are_left_alone(self):
        self.hook("gh pr comment 7 --body 'Thanks, noted.'")
        self.hook("gh pr comment 7 -R other/repo --body 'Submission ready for review'")
        self.git("remote", "set-url", "origin", "https://github.com/someone/else.git")
        self.hook("git push")
        self.assertEqual(self.calls(), [])

    def test_push_without_a_pr_waits_for_the_pr(self):
        self.write("github.json", json.dumps({"repos/Org/App/pulls?state=open&head=Org:work": []}))
        self.hook("git push")
        self.assertEqual(self.calls(), [])

    # --- grading
    def test_pass_is_logged_without_an_alert(self):
        self.assertEqual(self.hook("git push"), "")
        self.assertEqual([(g["verdict"], g["pr"], g["sha"], g["graders"]) for g in self.grades()], [("pass", 7, self.sha, 1)])
        self.assertEqual(self.alerts(), [])
        sent = self.lines("sent.jsonl")
        self.assertIn("http://discord/logs", [s["to"] for s in sent])
        self.assertNotIn(APPROVALS, [s["to"] for s in sent])
        run = [s["body"] for s in sent if s["body"].get("action") == "close"][0]
        self.assertEqual((run["status"], run["cost_usd"], run["repo"]), ("succeeded", 1.5, "Org/App"))

    def test_grader_is_cut_off(self):
        before = self.git("for-each-ref") + self.git("status", "--porcelain")
        self.hook("git push")
        call = self.calls("grade")[0]
        self.assertEqual(call["head"], self.sha)
        self.assertEqual(call["remotes"], "")
        self.assertEqual(call["files"], ["checklist.md", "submission.md", "thread-2.md", "thread-7.md", "thread-9.md"])
        for name in ("GH_TOKEN", "KOLISEUM_INGEST_SECRET", "DISCORD_LOG_WEBHOOK", "AGENT_KIT_HOME"):
            self.assertNotIn(name, call["env"])
        settings = json.loads(call["args"][call["args"].index("--settings") + 1])
        self.assertTrue(settings["sandbox"]["failIfUnavailable"] and settings["sandbox"]["network"]["strictAllowlist"])
        self.assertFalse(settings["sandbox"]["allowUnsandboxedCommands"])
        # On a Mac a refused folder is refused all the way down, even to a session that works in it.
        refused = [os.path.expanduser(p).replace(os.path.expanduser("~"), call["env"]["HOME"]) for p in settings["sandbox"]["filesystem"]["denyRead"]]
        self.assertEqual([p for p in refused if (call["cwd"] + "/").startswith(p + "/")], [])
        for other in ("b", "second", "look", "inputs"):
            self.assertIn(os.path.join(os.path.dirname(call["cwd"]), other), refused)
        self.assertFalse(os.path.exists(call["cwd"]))
        self.assertEqual(before, self.git("for-each-ref") + self.git("status", "--porcelain"))

    def test_no_sandbox_means_no_grade(self):
        os.remove(self.t + "/bin/bwrap")
        if sys.platform == "darwin" or shutil.which("bwrap"):
            self.skipTest("this computer has a sandbox")
        self.hook("git push")
        self.assertEqual((self.calls(), self.alerts(), self.grades()[0]["verdict"]), ([], ["sandbox"], "crashed"))

    def test_an_unsealed_session_is_thrown_away(self):
        self.answers(grade=["unsealed"])
        self.write("answers.json", json.dumps({"grade": ["unsealed"]}))
        self.hook("git push")
        self.assertEqual((self.alerts(), self.grades()[0]["verdict"]), (["sandbox"], "crashed"))

    def test_reading_without_running_is_never_a_pass(self):
        self.answers(grade=[graded(shell=False)])
        self.hook("git push")
        self.commit("app/y.py")
        self.github()
        self.answers(grade=[graded(finding(), shell=False)])
        self.hook("git push")
        self.assertEqual([g["verdict"] for g in self.grades()], ["crashed", "fail"])
        self.assertEqual(self.alerts(), ["sandbox", "sandbox"])

    def test_risky_change_gets_two_graders_and_one_second_check(self):
        self.sha = self.commit("migrations/0002.py")
        self.github()
        self.answers(grade=[graded(finding("A")), graded(finding("B"))], second_=[second("confirmed", "confirmed", same=[(2, 1)])])
        self.hook("git push")
        self.assertEqual((len(self.calls("grade")), len(self.calls("second"))), (2, 1))
        g = self.grades()[0]
        self.assertEqual((g["graders"], g["verdict"], g["confirmed"]), (2, "fail", 1))

    def test_second_check_can_dismiss_only_unprotected_findings(self):
        self.answers(grade=[graded(finding("Typo in a table"))], second_=[second("refuted")])
        self.hook("git push")
        self.assertEqual(self.grades()[-1]["verdict"], "pass")
        for area, title in (("charges", "X"), ("permissions", "X"), ("migrations", "X"), ("other", "Customer is charged twice")):
            for outcome in ("refuted", "note", "unsure"):
                self.commit("app/y.py")
                self.github()
                self.answers(grade=[graded(finding(title, area))], second_=[second(outcome)])
                self.hook("git push")
                g = self.grades()[-1]
                self.assertEqual((g["verdict"], g["disputed"]), ("disputed", 1), (area, title, outcome))
                self.assertEqual(self.alerts()[-1], "serious")

    def test_a_claim_the_second_check_skipped_is_disputed(self):
        self.answers(grade=[graded(finding("A"), finding("B"))], second_=[second("note")])
        self.hook("git push")
        self.assertEqual((self.grades()[0]["verdict"], self.grades()[0]["disputed"]), ("disputed", 1))

    def test_alerts_carry_no_finding_text_and_never_reach_the_mirror(self):
        self.answers(grade=[graded(finding("Leaks SECRET-CODE", "security"))])
        self.hook("git push")
        self.assertEqual(self.alerts(), ["serious"])
        sent = self.lines("sent.jsonl")
        self.assertNotIn("SECRET-CODE", json.dumps(sent))
        self.assertNotIn("http://discord/client-mirror", [s["to"] for s in sent])
        text = [s["body"]["content"] for s in sent if s["to"] == APPROVALS][0]
        self.assertNotIn("http://discord/approvals", [s["to"] for s in sent])
        for part in ("What happened", "What I need from you", "https://github.com/Org/App/pull/7"):
            self.assertIn(part, text)
        self.assertIn("alerts", [s["body"].get("kind") for s in sent if s["to"] == "http://koliseum"])

    def test_an_alert_discord_refused_is_not_recorded_as_sent(self):
        self.write("discord-down", "")
        self.answers(grade=[graded(finding("X", "charges"))])
        self.hook("git push")
        row = [r for r in self.lines("home/gate/p/log.jsonl") if r["type"] == "alert"][0]
        self.assertFalse(row["sent"])

    def test_crash_is_tried_again_and_is_not_a_fail(self):
        self.answers(grade=["crash", graded()])
        self.hook("git push")
        self.assertEqual((self.grades()[0]["verdict"], self.alerts()), ("pass", []))
        self.commit("app/y.py")
        self.github()
        self.answers(grade=["crash"])
        self.hook("git push")
        self.assertEqual((self.grades()[1]["verdict"], self.alerts()), ("crashed", ["crash"]))

    def test_expired_access_and_usage_limit(self):
        self.answers(grade=["login"])
        self.hook("git push")
        self.commit("app/y.py")
        self.github()
        self.answers(grade=["usage"])
        self.hook("git push")
        self.write("gh-401", "")
        self.commit("app/z.py")
        self.hook("git push")
        self.assertEqual(self.alerts(), ["access", "limit", "access"])

    def test_missing_file_is_a_question_not_a_fail(self):
        self.answers(grade=[graded(verdict="question", missing=["the plan"])])
        self.hook("git push")
        self.assertEqual((self.grades()[0]["verdict"], self.alerts()), ("question", ["question"]))

    def test_time_limit_and_day_limit(self):
        self.write("home/gate/p.json", json.dumps({"repo": "Org/App", "reviewer": "lead", "grade_minutes": 0.02, "day_usd": 7}))
        self.answers(grade=["hang"])
        self.hook("git push")
        self.assertEqual((self.grades()[0]["verdict"], self.grades()[0]["usd"]), ("stopped", 6))
        self.commit("app/y.py")
        self.github()
        self.answers()
        self.hook("git push")
        self.assertEqual((self.grades()[1]["verdict"], len(self.calls())), ("stopped", 1))
        self.assertEqual(self.alerts(), ["limit", "limit"])

    def test_three_fails_alert_once_and_a_pass_starts_over(self):
        self.answers(grade=[graded(finding())])
        for i in range(4):
            self.hook("git push")
            self.commit("app/%d.py" % i)
            self.github()
        self.assertEqual(self.alerts(), ["fails"])

    def test_a_pass_between_fails_starts_the_count_over(self):
        bad = graded(finding())
        self.answers(grade=[bad, bad, graded(), bad, bad])
        for i in range(5):
            self.hook("git push")
            self.commit("app/%d.py" % i)
            self.github()
        self.assertEqual(([g["verdict"] for g in self.grades()], self.alerts()), (["fail", "fail", "pass", "fail", "fail"], []))

    def test_opening_a_pr_grades_code_and_text_together(self):
        self.hook("gh pr create --title x --body-file f", out="https://github.com/Org/App/pull/7")
        self.assertEqual([c["kind"] for c in self.calls()], ["grade"])

    def test_submission_comment_after_a_push_checks_the_text_only(self):
        self.hook("git push")
        self.hook("gh pr comment 7 --body-file f", out="https://github.com/Org/App/pull/7#issuecomment-55")
        self.assertEqual([c["kind"] for c in self.calls()], ["grade", "text"])
        self.assertEqual([g["scope"] for g in self.grades()], ["full", "text"])
        self.hook("git push")
        self.assertEqual(len(self.calls()), 2)

    # --- the reviewer answers
    def test_a_miss_is_logged_and_alerted(self):
        self.hook("git push")
        comment = {"id": 1, "user": {"login": "Lead"}, "created_at": "2099-01-01T00:00:00Z", "body": "Fix this please"}
        self.github([comment])
        self.answers(review=[{"relates": True, "sent_back": True, "wrongly_flagged": [], "additions": ["Check x"],
                              "items": [{"title": "t", "gate": "missed", "finding": "", "repeat": True}]}])
        self.gate("tick", "p", "on", "22-07", "1,2")
        self.assertEqual(self.alerts(), ["miss"])
        row = [r for r in self.lines("home/gate/p/log.jsonl") if r["type"] == "review"][0]
        self.assertEqual((row["missed"], row["repeats"], row["gate"]), (1, 1, "pass"))
        self.assertIn("missed 1", self.gate("summary", "p"))
        checkin = [s["body"] for s in self.lines("sent.jsonl") if s["body"].get("action") == "checkin"]
        self.assertEqual([(c["watcher"], c["hours"], c["days"], c["time_zone"]) for c in checkin], [("p", "22-07", "1,2", "UTC")])
        self.gate("tick", "p", "on", "22-07", "1,2")            # too soon: nothing again
        self.assertEqual(len(self.calls("review")), 1)
        self.assertEqual(self.calls("review")[0]["args"][self.calls("review")[0]["args"].index("--tools") + 1], "")

    def test_summary_goes_out_once_after_enough_submissions(self):
        self.write("home/gate/p.json", json.dumps({"repo": "Org/App", "reviewer": "lead", "summary_after": 1}))
        self.hook("git push")
        self.github([{"id": 1, "user": {"login": "lead"}, "created_at": "2099-01-01T00:00:00Z", "body": "Accepted"}])
        self.answers(review=[{"relates": True, "sent_back": False, "wrongly_flagged": [], "additions": [], "items": []}])
        for shift in ("on", "off"):
            self.gate("tick", "p", shift, "22-07", "1")
        got = [s for s in self.lines("sent.jsonl") if s["to"] == APPROVALS]
        self.assertEqual(len(got), 1)
        self.assertIn("stays off until you turn it on", got[0]["body"]["content"])

    def test_a_grade_whose_process_died_is_started_again_then_reported(self):
        self.hook("git push")
        runs = self.home + "/gate/p/runs/"
        run = runs + os.listdir(runs)[0]
        for _ in range(2):
            os.remove(run + "/result.json")
            with open(run + "/pid", "w") as f:
                f.write("999999")
            self.gate("tick", "p", "on", "22-07", "1")
            self.settle()
        self.assertEqual((len(self.calls("grade")), self.alerts()), (2, ["crash"]))

    # --- blocking, which stays off until Golden turns it on
    def test_report_mode_never_holds_anything_back(self):
        self.answers(grade=[graded(finding("X", "charges"))])
        self.assertEqual(self.hook("git push", event="PreToolUse"), "")
        self.assertEqual(self.calls(), [])

    def test_block_mode_holds_until_this_exact_commit_passes(self):
        self.write("home/gate/p.json", json.dumps({"repo": "Org/App", "reviewer": "lead", "mode": "block"}))
        self.assertIn("separate command", self.hook("git commit -m x && git push", event="PreToolUse"))
        self.assertIn("being graded", self.hook("git push", event="PreToolUse"))
        self.assertEqual(self.hook("git push", event="PreToolUse"), "")
        self.answers(grade=[graded(finding())])
        for i in range(3):
            self.commit("app/%d.py" % i)
            self.assertIn("being graded", self.hook("git push", event="PreToolUse"))
            self.assertIn("deny", self.hook("git push", event="PreToolUse"))
        self.assertIn("failed 3 times", self.hook("git push", event="PreToolUse"))
        self.assertEqual(self.alerts(), ["fails"])

    def test_no_checklist_means_no_grade_and_a_question(self):
        os.remove(self.home + "/gate/p/checklist.md")
        self.hook("git push")
        self.assertEqual((self.calls(), self.grades()[0]["verdict"], self.alerts()), ([], "question", ["question"]))

    def test_nothing_is_kept_inside_a_git_repo(self):
        self.git("init", "-q", self.home)
        self.hook("git push")
        self.assertEqual((self.calls(), self.lines("home/gate/p/log.jsonl")), ([], []))

    def test_checklist_additions_keep_the_old_version(self):
        out = self.gate("checklist", "p", "add", "New rule.")
        self.assertIn("Version: 2", out)
        self.assertIn("CL-2 New rule.", out)
        self.assertTrue(os.path.exists(self.home + "/gate/p/checklist-versions/v1.md"))

    def test_installer_keeps_what_is_there(self):
        self.write("home/watch/q.conf", 'REPO="o/r"; LOCAL_PATH="/x"; REVIEWER="lead"; ISSUES="2,5"; DISCORD_APPROVALS_CHANNEL_ID=6\n')
        mine = {"model": "m", "hooks": {"PreToolUse": [{"matcher": "Edit", "hooks": [{"type": "command", "command": "mine"}]}]}}
        self.write(".claude/settings.json", json.dumps(mine))
        self.assertNotEqual(subprocess.run(["bash", KIT + "/gate/install-mac.sh", "q"], env=self.env, capture_output=True).returncode, 0)
        self.write("list.md", "Version: 3\n")
        for _ in range(2):
            subprocess.run(["bash", KIT + "/gate/install-mac.sh", "q", self.t + "/list.md"], env=self.env, check=True, capture_output=True)
        with open(self.t + "/.claude/settings.json") as f:
            s = json.load(f)
        self.assertEqual(s["model"], "m")
        self.assertEqual([len(s["hooks"][e]) for e in ("PreToolUse", "PostToolUse")], [2, 1])
        with open(self.home + "/gate/q.json") as f:
            c = json.load(f)
        self.assertEqual((c["issues"], c["mode"], c["approvals_channel"]), ([2, 5], "report", "6"))


def everything():
    names = unittest.TestLoader().getTestCaseNames(Gate)
    parts = [subprocess.Popen([sys.executable, os.path.abspath(__file__)] + ["Gate." + n for n in names[i::4]]) for i in range(4)]
    failed = [p for p in parts if p.wait()]
    print("%d tests, %s" % (len(names), "some FAILED" if failed else "all passed"))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(everything()) if len(sys.argv) == 1 else unittest.main()
