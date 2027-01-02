# Using agent-kit in a project

## One-time account setup (Claude Code environment variables)

Add these once in claude.ai/code → environment → Edit → Environment variables. Every
project reuses them; the agent copies what each project needs into its hosting itself.

| Name | Where to get it |
|---|---|
| `DISCORD_LOG_WEBHOOK`, `DISCORD_APPROVALS_WEBHOOK`, `DISCORD_REPORTS_WEBHOOK`, `DISCORD_LESSONS_WEBHOOK` | Discord channel → Edit Channel → Integrations → Webhooks |
| `VERCEL_TOKEN` | vercel.com → Account Settings → Tokens |
| `SUPABASE_ACCESS_TOKEN` | supabase.com → Account → Access Tokens |
| `CAPTIONS_ANTHROPIC_API_KEY` | console.anthropic.com → API Keys (`ANTHROPIC_API_KEY` is reserved by Claude Code, so use this name) |
| `DEEPGRAM_API_KEY` | console.deepgram.com → API Keys |
| `INNGEST_EVENT_KEY`, `INNGEST_SIGNING_KEY` | app.inngest.com → Manage (Production environment) |

New keys only reach sessions started after they're saved, and only in the environment
that holds them.

## Brand-new repo (first session)

Slash commands only exist after the kit is installed, so the first message must not start
with `/`. In a new session on the new repo, send:

> Install the agent kit into this repo: attach skylaryoshimitsu-blip/agent-kit to this
> session, clone it next to this repo, run `bash ../agent-kit/install.sh .`, commit on this
> session's branch and open a PR into main. Then follow `.claude/commands/new.md` for this
> request: <describe the project>.

The agent installs the kit, writes the spec, and stops at the spec gate. After that it
provisions Supabase and Vercel itself.

## Main way: install script (works in cloud/phone sessions)

From a clone of agent-kit, with the project cloned next to it:

```
bash install.sh /path/to/project
```

This copies the kit into the project's `.agent-kit/` folder, adds the commands
(`/new`, `/feature`, `/fix`, `/pair`, `/report`, `/handoff`) to `.claude/commands/`,
merges the hooks into `.claude/settings.json` (existing settings are kept), adds
`@.agent-kit/CLAUDE.md` to the project's CLAUDE.md, and creates `agent-profile.yaml`
from the template if missing.

Commit the result on a branch and open a PR. To update a project to the latest kit,
rerun the script — it replaces only what it installed — and open a PR again.
`.agent-kit/VERSION` shows which kit commit a project is on.

If the project already has a command with the same name (e.g. its own `fix.md`),
the script keeps the project's version and tells you.

## Optional: plugin (desktop/terminal Claude Code only)

Cloud sessions don't load plugins from repo settings, so this is only for local use:

```
/plugin install agent-kit --marketplace skylaryoshimitsu-blip/agent-kit
```

Commands are then `/agent-kit:fix` etc. Don't use the plugin in a repo that also has
the kit installed by script — the hooks would run twice.

## Environment variables

Set in Claude Code's environment settings, never in a repo:
`DISCORD_LOG_WEBHOOK`, `DISCORD_APPROVALS_WEBHOOK`, `DISCORD_REPORTS_WEBHOOK`, `DISCORD_LESSONS_WEBHOOK`.

## Reports archive

`/report` posts to #reports (through Koliseum when it records the session) and also saves each report (JSON + PDF) to the private
`agent-reports` repo under `reports/<project_id>/`. The weekly rollup reads from it.

- The repo is cloned next to the project (`../agent-reports`) on first use.
- **Start cloud sessions with only the project repo attached.** A session with two or
  more repos starts in a parent folder, and the kit's hooks don't load there (no
  measured time, no automatic #logs messages).
- When `/report` needs `agent-reports` (or a lesson PR needs `agent-kit`), the agent
  attaches it mid-session, then runs `report.sh archive` (or `lessons.sh propose` again, if it said the repo was not reachable).
  The report itself has already posted to #reports, so it is never posted twice.

Optional overrides (defaults work for most setups):

- `AGENT_REPORTS_DIR` — local path of the archive clone. Default: `../agent-reports`
  (the folder next to the project).
- `AGENT_REPORTS_URL` — git URL of the archive repo.
  Default: `https://github.com/skylaryoshimitsu-blip/agent-reports`.

## Automatic PR feedback from your Mac (no changes to the client's repo)

The watcher runs on your own computer during your working hours. Every ~2.5 minutes it
checks the client repo on GitHub and:
- tags the reviewer in the shared Discord channel when you open a PR ("ready for your review")
  or approve one ("approved, ready to merge") — no Claude run needed;
- runs Claude Code when the reviewer leaves feedback on your PRs (no tag needed; "thanks",
  "LGTM", emoji and approvals are ignored) or when you or they write "@claude";
- runs Claude Code on the reviewer's comments on issues you're involved in (plus `ISSUES` in the
  config): answers questions, revises documents, and starts work they authorize.
Visibility in your #logs: a live status line edited every check, shift start/end lines, a 🔎
decision line for every comment, and ▶️/✅ lines for every Claude run.
If Claude hits your usage limit, the watcher pauses (⏸ in #logs) and retries when it resets.
Nothing is added to the client's repo. A failed run is retried twice, then you're told in #approvals.
Set `autofix_max_lines: 0` in the profile for no size limit on feedback fixes.

### Reply from Discord, and progress reports (optional, free)
1. discord.com/developers/applications → New Application → **Bot**: Reset Token (put it in
   `~/.agent-kit/secrets.env` as `DISCORD_BOT_TOKEN=`), turn on **Message Content Intent**.
2. **OAuth2 → URL Generator**: scope `bot`; permissions View Channels, Read Message History,
   Send Messages, Add Reactions. Open the URL and add the bot to the server with your #approvals.
3. In the watcher config: `DISCORD_APPROVALS_CHANNEL_ID`, `OWNER_DISCORD_ID`, `REPORT_EVERY_SHIFTS=2`.
   In secrets: `DISCORD_EOD_WEBHOOK=` (the channel reports are posted to).
4. Save the last report you posted as `~/.agent-kit/reports/<name>/last.md` — new reports copy
   its format and continue its numbering.

**Mirror updates to the client's server (optional).** Create a webhook in the client's channel
(Edit Channel → Integrations → Webhooks) and add it as `DISCORD_LOG_MIRROR_WEBHOOK=` in
`secrets.env`. Everything posted to your #logs (status line, shift start/end, runs, failures) and the
shift-end "unfinished" list are copied there. #approvals stays private. Restart the watcher after adding it.

In #approvals you can then write: `#17 approved`, `#17 <instructions>` (or reply to a watcher
message about #17), `send` / `edit: <changes>` / `skip` for a report draft, or `report now`.
The watcher reacts ✅ when it has picked up your message. Only your messages are read.

**Several watchers sharing #approvals.** Each watcher checks that `#17` exists in its own repo
before acting. The one that has it reacts ✅ and replies "Got it — working on #17 in <repo>";
the others post one line in #logs saying they left it for another watcher. If no watcher's repo
has that number, you see that line from each of them, so a message never goes nowhere silently.
If GitHub can't be reached, the watcher says so in #approvals instead of guessing.

**Usage limits.** When Claude reports its usage limit, the watcher pauses until the reset time
in the message (counted from when Claude printed it) and then retries. If the reset has already
passed, it retries straight away. If Claude prints the limit message but never exits, the
watcher stops that run after `LIMIT_HANG_SECS` (default 300) of silence and pauses the same way.

One-time setup on the Mac (Terminal):
1. Install tools: `brew install gh jq` and `npm install -g @anthropic-ai/claude-code`.
   Log in: `gh auth login` and `claude` (then exit).
2. Clone the kit and the client repo: `git clone https://github.com/skylaryoshimitsu-blip/agent-kit ~/agent-kit`
   and `git clone <client repo> ~/code/<name>`.
3. Config: `mkdir -p ~/.agent-kit/watch ~/.agent-kit/profiles`, copy `watch/example.conf` to
   `~/.agent-kit/watch/<name>.conf` and fill it in; copy `profiles/_template.yaml` to
   `~/.agent-kit/profiles/<name>.yaml` (owner type client, team settings).
4. Secrets: copy `watch/secrets.env.example` to `~/.agent-kit/secrets.env`, paste the webhooks
   there (only there), then `chmod 600 ~/.agent-kit/secrets.env`.
5. Test once: `bash ~/agent-kit/watch/watch.sh <name> --once` — the first run only records
   what already exists; it doesn't act on old comments.
6. Start it at login: `bash ~/agent-kit/watch/install-mac.sh <name>`.

Keep the Mac plugged in during your shift (it stays awake by itself during working hours).
Stop: `launchctl unload ~/Library/LaunchAgents/com.agentkit.watch.<name>.plist`.

### Review gate (optional)

A fresh Claude session that didn't write the code grades each submission: a new PR, a push to an open
PR, or a submission comment. It checks the task, all earlier reviewer feedback and your checklist. PRs
that touch charges, permissions or migrations get two graders. A second session then tries to disprove
every serious problem; on charges, permissions and migrations it can only mark one "disputed".

1. In `~/.agent-kit/secrets.env`, add `KOLISEUM_INGEST_SECRET` and `CLIENT_NAMES` (client names, GitHub
   accounts and repo names, separated by commas). Alerts go to #approvals through the bot, so its token
   and channel id must be set up as above.
2. Save your private checklist outside every repo, such as `~/Downloads/checklist.md`: a line
   `Version: 1`, then items `CL-1 ...`, `CL-2 ...`. Then run, with the watcher's name:
   `bash ~/agent-kit/gate/install-mac.sh <name> ~/Downloads/checklist.md`
   It copies the checklist to `~/.agent-kit/gate/<name>/checklist.md`, the copy the gate reads.
3. If the project's tests need set-up (packages, a database), write a script and put its path in
   `prepare` in `~/.agent-kit/gate/<name>.json`. It runs in each grader's own copy, and prints
   `NAME=value` for the variables the tests need.
4. Restart the watcher.

- It starts in `report` mode: it grades in the background and holds nothing back. Only you change
  `mode` to `block`.
- It covers the watcher's runs and your own Claude sessions on that Mac. A push you type yourself, or
  one from a cloud session, isn't seen: use `gate.py grade <name> <pr>`.
- Graders have no internet, no sign-ins and no way to change your clone. Where Claude's command
  sandbox isn't available, nothing is graded and you are told.
- Settings, checklist and grades stay in `~/.agent-kit/gate`, never in a repo, because they can name a client.
- The note telling the reviewer that a PR is ready waits until its CI passes.
- Limits: 30 minutes and $6 for each session, $40 a day (`grade_minutes`, `grade_usd`, `day_usd`).

`python3 ~/agent-kit/gate/gate.py` with `status`, `show`, `summary` or `checklist` shows the rest.
Tests: `python3 tests/gate.py` and `bash tests/watch-state.sh`. They send nothing.

### Review gate for all of your own repos (optional)

The gate above covers one client project, worked on from this Mac. This grades every pull request you open
in your own GitHub repos, wherever the work was done: cloud sessions, Koliseum's agents or your own pushes.

1. Save a private general checklist outside every repo, in the same form as above (`Version: 1`, then items).
2. Start with one repo: `bash ~/agent-kit/gate/install-all-mac.sh <github account> ~/Downloads/general.md <repo>`
3. Later, for every repo: `bash ~/agent-kit/gate/install-all-mac.sh <github account> "" all`. New repos are then
   covered by themselves. Name the ones to leave out under `skip` in `~/.agent-kit/gate/all.json`.

- Every 5 minutes it asks GitHub what is new. A pull request is graded once it has merged, or when its newest
  commit is 15 minutes old. Ones that change only documents are skipped; `CLAUDE.md` and `.claude/` count as code.
- It installs the packages in `pnpm-lock.yaml` or `package-lock.json` for the tests, without running their
  install scripts. Other projects are graded with what the Mac has.
- It only reports. Nothing is written to GitHub, and only serious findings and a broken gate reach your phone.
  Every grade is a line in #logs.
- One grade at a time, and a client project's goes first. Together these use at most $25 of the $40 a day (`own_usd`).
- It checks in with Koliseum as `review-gate`, so you are told if it stops. If the Mac sleeps, that is a second
  alert next to the watcher's.
- A repo in another account is never covered by this. Set a client's project up by itself, as above.

`python3 ~/agent-kit/gate/all.py status` shows what is waiting. Tests: `python3 tests/gate-all.py`.

## Names that must stay out of this repo

The kit is public, and so is Koliseum. Before every push, `.githooks/pre-push` checks the commits being
pushed and blocks the push if one holds a client's name, a checklist or a grade. The names can't be
listed here, so they come from `CLIENT_NAMES`: in the Claude Code environment for cloud sessions, in
`~/.agent-kit/secrets.env` on the Mac. Without it, every push from these two repos is blocked.
Git turns this on once for each clone: the session start hook, `gate/install-mac.sh` and Koliseum's
`pnpm install` do it. By hand: `git config core.hooksPath .githooks`. Edits made on GitHub's site
aren't checked. To check all files now: `python3 .githooks/private.py`. Tests: `bash tests/private-push.sh`.
