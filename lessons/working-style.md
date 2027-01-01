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

### L-028 · Kit scripts that push on your behalf break a promise to approve every push
- **When:** Golden has asked to be asked before every push. A kit command is then run as part of a normal flow — `lessons.sh propose` during /report is the known case — and it commits AND pushes the branch itself. The push is discovered afterwards, when the branch turns out to already be on the remote. Golden never got the chance to say yes, and the agent has effectively broken a commitment it made earlier in the same session.
- **Why:** The promise is made about the agent's own `git push` commands, but pushes also happen inside kit scripts, where there is no prompt and no opportunity to ask. The agent does not know a script pushes until it has already happened, so good intent is not enough to keep the promise.
- **Do:** Before running a kit command while an ask-before-push rule is in force, say which commands push: `lessons.sh propose` pushes its branch, and `report.sh` writes to agent-reports. Name them when the flow is agreed, so the approval covers them, or get a blanket yes for that flow. If a push is discovered after the fact, disclose it in the same message rather than letting it pass — say which repo and branch, what the diff was, and that it went out inside the script. Do not treat the earlier request as satisfied just because the content was harmless. The same applies to any instruction of Golden's about an action class (pushes, deploys, SQL): check whether the tooling performs that action without going through you, and say so up front.
- **Source:** koliseum /new (2026-12-22)

### L-029 · A hardcoded echo in a command chain is not verification
- **When:** A check reports success that never happened. A shell one-liner ends with something like `cmd && ls ... ; echo "all aligned"`, the real command fails, and the trailing echo still prints its reassuring text because `;` runs regardless of the exit status. The claim then goes into a message, a commit or a report as though it were evidence. In one case a rename was reported as done and verified while the rename had actually failed.
- **Why:** The text that gets reported is written by hand in advance and is independent of the result it purports to describe. `&&` and `;` behave differently in a chain, so a failure part-way can skip the real check and still reach the summary line. The output looks exactly like a passing check.
- **Do:** Only report what a command computed. Derive the sentence from the data: compare two lists with `diff`, print the actual field, let the exit status drive the message with `if ... then ... else`. Never pre-write the success text. When a chain mixes `&&` and `;`, assume the tail can run after a failure and structure it so it cannot. If a claim has already been made and turns out to be false, correct it in the next message rather than quietly fixing it: a wrong verification is worse than no verification, because it stops anyone looking again.
- **Source:** 

### L-033 · Deploy the artefact that was tested, not a copy of it
- **When:** A build output is verified by running it, then the only available deploy route needs the file's contents passed inline, so it gets transcribed by hand. What ships is a retyped copy of the thing that was tested, and any slip is silent. The same pull appears whenever a tool takes content as an argument instead of a path.
- **Why:** Verification attaches to specific bytes. Retyping breaks that link while leaving the claim 'this was tested' feeling true, because the source it was copied from really was tested.
- **Do:** Prefer a route that reads the file from disk: a CLI, or an API endpoint that accepts a file upload. Where that needs a credential the environment lacks, ask for it rather than hand-copying, and say why. If transcription genuinely cannot be avoided, say plainly that what was deployed is a copy and that the verification covers the original, then re-verify the deployed artefact in place before calling it done.
- **Source:** 

### L-037 · Finish the flow: after each action, show the next step where the action was taken
- **When:** Building a feature with several steps (make, approve, start, result) where Golden acts in one place and the next step or the result is somewhere else.
- **Why:** Twice, a tested feature looked broken to Golden: a run's result was not shown where it was started, and after an approval nothing offered the next step. Every part passed its own test.
- **Do:** Before asking for a test, walk the whole flow as Golden would, on a phone, from the last thing he taps. At each point the same screen must show what happened and the next button, and no wording may claim a step that has not happened.
- **Source:** koliseum /feature (2026-12-23)

### L-050 · Look up a service's current steps before giving Golden dashboard clicks
- **When:** Giving Golden steps to follow in an outside dashboard, such as a hosting or database console.
- **Why:** Steps written from memory named the wrong settings page and a switch without saying which panel it was in. Golden could not find the switch, and the wrong page led to a paid upgrade instead of a free update.
- **Do:** Read the service's current docs first and link the exact page and panel. Name the button and what should appear. If a similar button nearby costs money, say so. If you can't see the screen, say the wording may differ.
- **Source:** /fix (2026-12-28) · run 8dee9e1551b9
