---
description: Session report (Discord message + PDF), or the weekly rollup with "weekly"
argument-hint: "[weekly [YYYY-MM-DD]]"
---

Report: $ARGUMENTS

If the argument starts with `weekly`: run `bash <hooks>/report.sh weekly [date]` and stop. (`<hooks>` is the hooks path printed at session start.)

Otherwise, write the session report:

1. **Get the facts:** `python3 <hooks>/report.py data`. It prints times (measured, not estimated), commits, pushes, and PRs for this session. If the hooks didn't run, it says so and times are marked "not measured" — continue anyway, and list commits/PRs from `git log` and GitHub in the content. Never fill in times yourself.
2. **Write the content** to `.agent/report-input.json`, following Section 11 of the rules:
   ```json
   {
     "completed":   [{"task": "plain-language result", "proof": "how it was verified"}],
     "in_progress": ["..."],
     "blocked":     ["what is needed and from whom"],
     "links":       [{"label": "PR #9", "url": "https://..."}],
     "next":        ["..."]
   }
   ```
   - Only work that actually happened this session and is backed by a commit, PR, deploy, or verification. Unverified work goes under in_progress, never completed.
   - Plain language for the profile's audience. No secrets, no internal notes, nothing from other projects; no file paths unless the audience is technical.
   - Do not write any times — the script measures them.
3. **Build, post, archive:** `bash <hooks>/report.sh session .agent/report-input.json`. This saves the report to the agent-reports repo. When Koliseum records the session, Koliseum posts the message and PDF to #reports about 10 minutes after the run closes; otherwise the script posts them itself.
4. If the archive step fails because agent-reports isn't reachable: attach the `skylaryoshimitsu-blip/agent-reports` repo to this session (push access), then run `bash <hooks>/report.sh archive`. Never rerun `report.sh session` — that can post the report to #reports twice. If it still fails, say so plainly; the Discord report still counts as delivered.
5. Post "Session ended" with the end time to #logs.
   Then **save the run's result** for Koliseum: write a 3 to 6 line plain-language summary (what was done, what is open; same rules as the report, since this text becomes the work report in #reports) to `.agent/run-summary.txt` and run `bash <hooks>/koliseum-finish.sh <succeeded|failed|cancelled> .agent/run-summary.txt [cost_usd]`. The run closes when this turn ends.
   - `succeeded`: the session did what was asked. `failed`: it couldn't. `cancelled`: Golden stopped it.
   - `cost_usd`: only if the `get_session` tool is available. Call it without a session id and use `external_metadata.usage.cost_usd`. Otherwise leave it out; never estimate.
6. **Lessons** (Section 12). If this session produced anything worth remembering — a solved bug, a correction from Golden, a rejected plan, a failed verification — write `.agent/lessons-input.json`:
   ```json
   [{"type": "fixes", "title": "...", "symptom": "...", "cause": "...", "fix": "...", "source": "/fix (date)"}]
   ```
   (`"type": "working-style"` for how Golden wants things done: symptom = when it comes up, cause = why, fix = what to do.)
   - General enough to help on any project. agent-kit is public: no names, code, data, repos, or URLs of the project it came from.
   - Check `lessons.sh search` first; don't propose a duplicate of an existing lesson.
   Then run `bash <hooks>/lessons.sh propose .agent/lessons-input.json`. It pushes each lesson to agent-kit, opens a PR for each and posts it to #lessons; if Golden asked to approve every push, show them the lessons first. Never merge them: Golden approves or rejects each one on Koliseum's Home or on GitHub.
   If nothing is worth a lesson, skip this step and say so.
7. In the report's "next" items, note any lesson that was applied this session (by ID).
