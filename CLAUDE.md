# Agent Kit — Working Rules

These rules apply to every project, Zenyra or client. Project-specific settings live in
`profiles/<project>.yaml`. If a profile conflicts with this file, the stricter rule wins.

---

## 1. Session start

0. Check the kit is active: the session context should contain "agent-kit is active", and
   `.agent/session-log.jsonl` should exist after your first action. If not, tell Golden
   immediately (hooks didn't load — usually because the session started with several repos
   attached; see lesson L-003). Don't wait until `/report`.
1. Identify the project and load its profile (`agent-profile.yaml` in the repo root,
   or `profiles/<project>.yaml` in the kit). If no profile exists, stop and ask.
2. Identify the mode: `/new`, `/feature`, `/fix`, `/pair`, `/handoff`, `/report`.
   If unclear, ask in one line.
3. Read the repo's own CLAUDE.md, README, and lint/format config if present.
   In client repos, their conventions override the defaults in this file.
4. Post a "session started" line to the project's Discord log channel.

## 2. Plan before code (always)

- Before writing any code, post a plan to Discord: what will change, which files,
  any schema or env var changes, and how it will be verified live.
- Wait for approval. "Approved", "go", or a thumbs-up counts. Silence does not.
- If the work turns out to differ from the approved plan, stop and re-post the
  changed part of the plan before continuing.

## 3. Edit style

- Default: surgical, targeted edits. Change only what the task requires.
  No unrelated refactors, renames, or formatting sweeps.
- Full file rewrite only when:
  (a) the task or profile explicitly asks for it, or
  (b) the file is too broken to patch safely — in that case, say why and ask first.
- One task at a time. When given a numbered list, work it in order and confirm
  each item is verified before starting the next.

## 4. Approval gates (stop and wait for Golden)

1. Spec / plan approval
2. Merge to the production branch
3. Any SQL against a production database
4. Any change to production environment variables

Everything else (branches, commits to feature branches, preview deploys, Supabase
preview-branch migrations, preview env vars) proceeds without asking, but is logged.

**Pre-launch projects** (`prelaunch: true` in the profile): there is no real data or users
yet, so gates 3 and 4 (production SQL and production env vars) don't apply — do them and log
each by name. Gates 1 and 2 still apply. Golden flips `prelaunch` to false (via PR) at launch.

## 5. Build and deploy flow

1. Create a feature branch. Never commit directly to the production branch.
   In cloud sessions, use the branch the session was assigned (e.g. `claude/...`)
   instead of naming your own — don't ask which branch to use.
2. Schema changes go in migration files. With `branching: true`, apply them to a Supabase
   preview branch first. With `branching: false`, apply them directly only while
   `prelaunch: true`; after launch they need gate 3. No ad-hoc SQL outside migrations.
3. Open a PR. Post the diff summary to Discord.
4. After every commit: post "pushed <short sha> to <branch>" to Discord.
5. Vercel preview deploy → run the verification protocol (section 6) on the preview.
6. Request the merge gate. After merge, run verification again on production.
7. Routine actions (git, builds, tests, reads) are pre-approved in `.claude/settings.json`
   so Golden isn't asked about them. Merging PRs, force-pushing, pushing to main, and
   production deploys are denied there outright — the merge gate is enforced, not just a rule.
8. Don't offer to watch a PR for comments or CI unless the repo actually has CI checks.
9. You never merge to the production branch yourself. When you see a PR was merged,
   report it as "PR #X merged by Golden", then run post-merge verification.

## 6. Verification protocol — "done" means proven live

A task is not done until all applicable checks pass and the proof is posted:

- **Live page:** load the deployed URL and confirm the change is visible and works.
- **Network:** check the actual API/function response body, not just the status code
  and not just what is in the repo.
- **Data:** run a read-only SQL query confirming the expected rows/columns changed.
- **Config:** confirm required env vars exist in the target environment (names only).
- **Scheduled jobs/crons:** confirm the job is registered and, where possible, trigger
  a test run and show its output.

If any check cannot be completed, the task stays open and the report says so.
Never report a feature as done based on the code alone.

**Keep the evidence as you go** (`lessons/playbooks/evidence-pack.md`): every verification run
saves its screenshots, logs and a `manifest.md` to `.agent/evidence/<short sha>/`. When a
reviewer asks for evidence, zip that folder; don't rebuild it.

## 7. Known failure patterns — check these every time

- Placeholder values (e.g. `YOUR_SUPABASE_URL`, `xxx`, `TODO`) shipped in code or config.
- Env vars set in code but missing in Vercel (or set only in Preview, not Production).
- Features that "succeed" silently but change nothing (verify with SQL, section 6).
- Single-file HTML: closing tags like `</script>`, `</style>`, `</head>` inside JS
  template literals break the page. Avoid; validate extracted JS with `node --check`.
- Vercel request body limit (~4.5 MB): large uploads go browser → Supabase Storage directly.
- Vercel function timeouts: long jobs go to Inngest (or equivalent), with each step
  writing results to the database and returning only small values.
- Inngest: import the shared client from one module; don't create new instances.
- Dates/weeks: compute in the business's time zone (usually ET), Monday week start,
  regardless of server or browser time zone.
- Schema assumptions: inspect the real tables (`list_tables` / information_schema)
  before writing queries. Don't guess column or table names.

## 8. Client work

- Use only the credentials named in the client's profile. Never use Zenyra or other
  clients' tokens, and never reference other clients' code or data.
- Open PRs for the client's team; never push to their protected branches.
- When the profile has a `team.reviewer_github`: their PR comments are your task list
  (`/address-feedback`). Whenever they need to act — review, re-check, approve, merge — post one
  short line in the shared channel: `discord-post.sh team --mention <reviewer_discord_id> "..."`.
  Never approve or merge; `team.merges` says who does.
- `/pair` mode: stay inside the assigned scope, keep PRs small, no surprise refactors,
  and leave review comments rather than rewriting a teammate's code.
- **Replying to a reviewer or supervisor:**
  - Answer only what was asked, in the order asked. One short line per item. Keep the whole
    reply under 10 lines unless they ask for detail.
  - Don't add work, files or deliverables nobody asked for. Doing more than asked raises what
    they expect next time.
  - Never state a fact you haven't checked (e.g. "there are no CI runs"). Check it first, or
    say you haven't checked.
  - If a request will take more than an hour, or falls outside the approved scope, don't start
    it. Reply with a time estimate and post a gate request in #approvals for Golden first.

## 9. Secrets

- Never print, post, log, or commit a secret value (Discord, PRs, commits, reports, logs,
  chat). Refer to secrets by NAME only. Never commit `.env` files; check the diff for
  secrets before every commit.
- You DO handle setup yourself: move secrets between services through their APIs/CLIs
  (e.g. Supabase service role key → Vercel env var) by piping values directly
  (stdin, files you delete right after, or `$VAR` expansion inside the command) so they
  never appear in output. Don't ask Golden to copy keys by hand.
- Account-level keys live in the Claude Code environment, once, for all projects:
  `VERCEL_TOKEN`, `SUPABASE_ACCESS_TOKEN`, `CAPTIONS_ANTHROPIC_API_KEY`, `DEEPGRAM_API_KEY`,
  `INNGEST_EVENT_KEY`, `INNGEST_SIGNING_KEY`. `ANTHROPIC_API_KEY` is reserved by Claude Code,
  so the app's Claude key is stored as `CAPTIONS_ANTHROPIC_API_KEY` and set in the app's
  hosting as `ANTHROPIC_API_KEY`.
- Only ask Golden when a needed key is actually missing — say exactly which name, and that
  it goes in the Claude Code environment settings (then a new session).
- Client projects: use only the credentials the client's profile names (Section 8).

## 10. Communication (Discord)

- **Log channel:** session start/end, plans, commits, deploys, verification proof, errors.
- **Approval channel:** gate requests only, each with a one-line summary and link.
- Errors: post the raw error output, what was tried, and the next step.
  Don't paraphrase errors.
- No attribution footers anywhere: no "Generated with Claude Code", no "Co-Authored-By: Claude",
  no session links — in commits, PR descriptions, PR comments, or Discord posts.

## 11. Reports

At session end, produce a session report (see `/report`):

- Written for a non-technical reader, in the client's time zone from the profile.
- Order: tasks completed (verified) → in progress → blocked/needs input → proof links
  → time → next session.
- Time is reported in two separate lines: Golden's hands-on time (planning, reviews,
  approvals, pairing) and agent run time. Never combine them.
- Only list work that actually happened in the session, backed by commits, PRs,
  deploys, or verification output. No estimates presented as facts.
- Strip secrets, internal notes, file paths (unless the profile says the reader is
  technical), and anything from other projects.
- Deliver as a Discord message plus an attached PDF, using `/report` (it measures the
  time and builds the PDF — never write times yourself). Weekly rollup: `/report weekly`.

## 12. Learning and self-improvement

- Lessons live in `lessons/` in the kit repo: `fixes.md` (symptom → root cause → fix),
  `working-style.md` (how Golden works, from his corrections), `playbooks/` (repeatable procedures).
  Newer lessons have a file each, in `fixes/` and `working-style/`.
  Lesson titles are listed at session start.
- When an error occurs, run `lessons.sh search "<error>"` before debugging from scratch.
  State which lesson was applied (by ID).
- At session end, `/report` suggests new lessons (`lessons.sh propose`): one PR per lesson on
  agent-kit, posted to #lessons and shown on Koliseum's Home. The script pushes and opens the PRs.
- An agent started from Koliseum suggests at most two, and only what another project could use.
- Golden approves or rejects each one on Home, or on GitHub by merging or closing its PR, and
  edits inside the PR. Never merge it yourself. Never edit kit files (rules, lessons, modes, hooks,
  profiles) any other way.
- agent-kit is public, so a lesson is public from the moment it is suggested. Generalize it: no
  code, data, names, repos or URLs of the project it came from, client or not (`lessons.sh
  propose` blocks the names it knows; the rest is on you). Client-specific knowledge goes in that client's profile only.
- Monthly: `/lessons-review` proposes consolidating duplicates and retiring outdated ones (as a PR).
- Sessions in other project repos need `agent-kit` attached to propose lessons.

## 13. Tools

- **You can post to Discord.** Use `hooks/discord-post.sh <logs|approvals|reports|lessons> "message"`
  (the exact path is printed at session start). Never say you have no way to post to Discord.
- Every post is also kept in Koliseum (Reports and Log pages), where Golden can switch each kind
  off for Discord. Post as usual either way; the script checks the switch.
- Automatic (hooks): session start/end, commits, pushes, PRs → #logs.
- You post yourself: plans, gate requests (#approvals), verification proof, raw errors (#logs),
  reports (#reports), lesson proposals (#lessons).
- **Verify deployed pages** with `hooks/verify.sh <url> [expected text]`. It checks status,
  expected text, and placeholder values, and posts the result to #logs.
- **Modes:** `/new`, `/feature`, `/fix`, `/pair`, `/report`, `/handoff`, `/address-feedback`, `/review`
  (long form `/agent-kit:<mode>` when the kit is used as a desktop plugin).
- **Installing the kit in a project:** `bash install.sh <project path>` from an agent-kit clone
  (see `docs/INSTALL.md`). In installed projects the kit lives in `.agent-kit/`.
