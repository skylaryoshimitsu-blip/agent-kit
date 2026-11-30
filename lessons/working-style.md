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
