# Working style

How Golden works, learned from his corrections. Same format as fixes:
when this comes up → why it matters → what to do.
New entries arrive only through a PR that Golden merges.

### L-004 · Approvals given in Discord never reach the agent
- **When:** Golden replies "go" or "approved" in a Discord channel and nothing happens; the agent keeps waiting.
- **Why:** discord-post.sh only sends messages through webhooks. The agent cannot read Discord, so replies there are invisible to it.
- **Do:** Every gate request (plan, merge, anything else) must say in Discord and in the session chat: "Approve in the Claude session". Treat a chat reply as the approval and log it to #logs as approved via session chat.
- **Source:** content-studio /feature (2026-11-27)

### L-012 · UI test steps for Golden: exact live URL, one numbered click at a time
- **When:** When asking Golden to press buttons in the app to finish a verification.
- **Why:** Instructions that pointed at a preview link were ambiguous; Golden had already merged the PR and was testing on production, so nothing was pressed the first time.
- **Do:** Check whether the PR is merged before writing the steps. Give the exact URL of the environment he will use (usually production), what he should see on arrival, and one numbered click per step with the button's exact label. Then confirm each step in the database rather than relying on his recollection.
- **Source:** content-studio /feature (2026-11-30)

### L-014 · Distinguish a regression from a pre-existing bug with git stash, not assumption
- **When:** A console error or test failure shows up while testing a change, and it's unclear whether the current edits caused it or it was already broken before them.
- **Why:** Assuming either way (blaming the new change, or assuming it's pre-existing) risks either chasing a non-issue for hours or shipping a real regression unreported.
- **Do:** `git stash -u` the current changes, rebuild, and try to reproduce the same error on the prior commit. If it reproduces identically, it's pre-existing — document it as such (e.g. in the PR body) rather than fixing it as part of the current task. Then `git stash pop` and rebuild again to confirm the working tree is back to normal (typecheck/build pass) before continuing.
- **Source:** content-studio /feature (2026-12-04)

### L-016 · A merged lessons PR can carry an empty diff if two proposals collide on the same ID
- **When:** A lessons PR shows as merged on GitHub, but the proposed lesson never shows up in lessons/fixes.md or working-style.md locally after pulling main.
- **Why:** lessons.sh assigns the next free lesson ID (e.g. L-013) at propose time, based on main as it was then. If a second lessons PR is open at the same time and gets merged first, the first PR's branch is later updated against the new main (e.g. via GitHub's "Update branch" or a manual merge of main into it) to resolve the now-duplicate ID heading. That update can resolve the conflict by keeping main's version of the file, which silently drops the branch's own new lesson — the PR still merges cleanly afterward, with a clean (empty) diff, no error or warning anywhere.
- **Do:** After merging and pulling any lessons PR, confirm the specific lesson is actually present (`grep` for its title or `git diff <prev-main>..<new-main> -- lessons/` and check it is non-empty), not just that the PR shows merged=true. If a second lessons PR is still open while one just merged, update the second branch yourself with `lessons.sh propose` again against the new main (which assigns a fresh, non-colliding ID) rather than letting an automatic branch update silently resolve the conflict.
- **Source:** agent-kit /report (2026-12-04)

### L-024 · Kit scripts that push on your behalf break a promise to approve every push
- **When:** Golden has asked to be asked before every push. A kit command is then run as part of a normal flow — `lessons.sh propose` during /report is the known case — and it commits AND pushes the branch itself. The push is discovered afterwards, when the branch turns out to already be on the remote. Golden never got the chance to say yes, and the agent has effectively broken a commitment it made earlier in the same session.
- **Why:** The promise is made about the agent's own `git push` commands, but pushes also happen inside kit scripts, where there is no prompt and no opportunity to ask. The agent does not know a script pushes until it has already happened, so good intent is not enough to keep the promise.
- **Do:** Before running a kit command while an ask-before-push rule is in force, say which commands push: `lessons.sh propose` pushes its branch, and `report.sh` writes to agent-reports. Name them when the flow is agreed, so the approval covers them, or get a blanket yes for that flow. If a push is discovered after the fact, disclose it in the same message rather than letting it pass — say which repo and branch, what the diff was, and that it went out inside the script. Do not treat the earlier request as satisfied just because the content was harmless. The same applies to any instruction of Golden's about an action class (pushes, deploys, SQL): check whether the tooling performs that action without going through you, and say so up front.
- **Source:** koliseum /new (2026-12-22)
