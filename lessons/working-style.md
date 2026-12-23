# Working style

How Golden works, learned from his corrections. Same format as fixes:
when this comes up → why it matters → what to do.
New entries arrive only through a PR that Golden merges.

### L-004 · Typed approvals in Discord never reach the agent; gate button taps do
- **When:** Asking Golden to approve something, or Golden types "go" or "approved" in a Discord channel and nothing happens.
- **Why:** discord-post.sh only sends messages through webhooks, so the agent never sees typed replies. Gates raised with koliseum-gate.sh are different: a tap on Approve or Reject is saved in Koliseum, where the agent can read it.
- **Do:** Raise gates with koliseum-gate.sh and keep the approval id it prints. Check koliseum-gate-status.sh in the background until it says approved or rejected; nothing notifies the agent on its own. If no id is printed or the message has no buttons (it falls back to a plain post without the bot), say in Discord and in the session chat: "Approve in the Claude session". A chat reply always counts as approval too; log it to #logs as approved via session chat. A tap records the decision only: merging the PR is still up to Golden.
- **Source:** content-studio /feature (2026-11-27); updated from koliseum /fix (2026-12-22)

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

### L-023 · Do the step yourself; when only Golden can do it, say why and make it one short action
- **When:** Handing Golden a step, especially one Golden has already done once, such as saving a secret or editing a pull request.
- **Why:** Golden was asked to edit a PR description that the agent could edit, and to save a secret again without being told plainly that the first copy did not match. Both cost time and trust.
- **Do:** Try the step with your own access first. If only Golden can do it, say what is wrong and why it has to be Golden, then give the exact place and the exact thing to paste, short answer first. If something Golden already did has to be repeated, say so directly and say what caused it. Raise a known problem before asking for any other approval.
- **Source:** koliseum /feature (2026-12-23)
