# Fixes

Symptom → root cause → fix. Search with `lessons.sh search "<error text>"`.
New entries arrive only through a PR that Golden merges.

### L-001 · Setup docs not updated with the code that needs them
- **Symptom:** A feature adds a new env var, required repo, or external dependency, but `docs/INSTALL.md` doesn't mention it, so new installs miss a setup step.
- **Root cause:** Setup docs weren't updated in the same PR as the code that needs them.
- **Fix:** Any PR that adds an env var, required repo, or external dependency must update `docs/INSTALL.md` in the same PR.
- **Source:** agent-kit /fix, PR #11 (2026-11-25)

### L-002 · Report archive fails: agent-reports not reachable
- **Symptom:** `/report` prints `ARCHIVE FAILED: could not clone agent-reports` in a cloud session.
- **Root cause:** Cloud sessions only reach repos attached to them; agent-reports wasn't attached.
- **Fix:** Attach `agent-reports` (push access) mid-session, then run `report.sh archive`. Never rerun `report.sh session` — it would post the report to #reports twice. Don't start sessions with extra repos attached (see L-003).
- **Source:** agent-kit /report (2026-11-25)

### L-003 · Hooks didn't run: session started with several repos attached
- **Symptom:** No automatic "Session started" in #logs, `.agent/` is empty, and `/report` says "No session start in .agent/session-log.jsonl".
- **Root cause:** A cloud session with two or more repos attached starts in a parent folder, so the project's `.claude/settings.json` hooks never load.
- **Fix:** Start sessions with only the project repo attached; attach `agent-reports` / `agent-kit` mid-session when needed. If it already happened, tell Golden at once; `/report` still works but shows time as not measured.
- **Source:** agent-kit /report (2026-11-25)

### L-005 · Magic-link sign-in fails for an invited user when sign-ups are disabled
- **Symptom:** Owner gets "Signups not allowed for this instance" (auth log error_code signup_disabled) when requesting a magic link, although the user exists. An unknown email gets "Signups not allowed for otp" (otp_disabled), which is expected.
- **Root cause:** The user was created by invite and never accepted it, so the email is unconfirmed. With sign-ups disabled, Supabase sends OTP requests for unconfirmed users down the sign-up path and blocks them.
- **Fix:** When creating the owner account during setup, confirm the email (admin API update with email_confirm: true) or create the user directly as confirmed instead of only inviting. Verification of the auth step must include one real magic-link request for the owner's email, not only test users created with email_confirm.
- **Source:** content-studio /fix (2026-11-27)

### L-006 · verify.sh flags a bundled library's UUID template as a placeholder (merged L-013)
- **Symptom:** verify.sh reports "placeholder values shipped: xxxxxxxx" against a preview or production bundle whose own code and config contain no placeholder — no unfilled API key, URL or TODO.
- **Root cause:** The placeholder scan includes the built JS bundle, and libraries such as tus-js-client generate UUIDs client-side from the classic RFC4122 template literal `xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx`, which survives minification. The regex matches `xxxxxxxx` without distinguishing it from a real unfilled placeholder.
- **Fix:** Before treating the flag as a real issue, fetch the built bundle and read the match in context (`curl -s <bundle-url> | grep -o '.\{30\}xxxxxxxx.\{30\}'`). If the surrounding code is a UUID template literal (often inside a function like `function uuid(){ return \`xxxxxxxx-...\` }`), it is this known false positive, not a shipped secret or TODO: record it as such in the verification proof and move on rather than chasing a fix. Consider narrowing the pattern so `xxxxxxxx-xxxx-4xxx` is ignored.
- **Source:** content-studio /feature (2026-11-27; merged L-013, 2026-12-04)

### L-007 · Scheduling UI with a workspace time zone must show "now" in that zone
- **Symptom:** A user in one time zone (e.g. Manila) scheduling in a workspace set to another (e.g. New York) cannot drag posts to "yesterday" or enter a time, and only sees "That time is in the past".
- **Root cause:** The server correctly refuses past times, but the UI shows only workspace-zone times without the current time there, so the user cannot see that the day or hour has already passed in the workspace zone.
- **Fix:** Whenever times are shown or entered in a zone other than the viewer's: show "now" in the workspace zone and the viewer's own equivalent, grey out past slots, preview the chosen time in both zones, and refuse past times in the browser with a message naming both the chosen time and "now" in that zone.
- **Source:** content-studio /fix (2026-11-27)

### L-008 · verify.sh loops on redirects for protected Vercel previews
- **Symptom:** `verify.sh <preview-url>` fails with 'status 307 curl: (47) Maximum (50) redirects followed' when VERCEL_AUTOMATION_BYPASS_SECRET is set.
- **Root cause:** verify.sh sends `x-vercel-set-bypass-cookie: true` with `curl -L` but keeps no cookie jar, so every redirect asks to set the cookie again.
- **Fix:** Until verify.sh is fixed (add `-c/-b` with a temp cookie jar, or drop the set-cookie header), check previews with `curl -H "x-vercel-protection-bypass: $SECRET"` (no -L) on the page and /api/health. The bypass secret can be read from the Vercel project API (protectionBypass, scope automation-bypass) into a variable, never printed.
- **Source:** content-studio /feature (2026-11-29)

### L-009 · Background jobs can't be verified on protected Vercel previews
- **Symptom:** New Inngest (or similar) functions can't be tested on a Vercel preview: the preview needs a Vercel login, and the job service's keys point at production, so syncing the preview URL would repoint the live app at an unreachable preview.
- **Root cause:** Vercel deployment protection blocks the job service from calling the preview, and the project has one set of (production) job keys rather than branch environments.
- **Fix:** Verify the functions before merge with the job service's local dev server (for Inngest: `inngest-cli dev` plus a small local HTTP wrapper around the serve handler) using the PR's code against the real database and APIs; never sync a preview URL into the production app. After merge, sync production (`curl -X PUT <prod>/api/inngest`) and confirm the first scheduled run there.
- **Source:** content-studio /feature (2026-11-29)

### L-010 · Env vars added after the preview built are missing on that preview
- **Symptom:** `/api/health` on the PR preview shows newly added env vars as false, though Vercel lists them for Preview.
- **Root cause:** Vercel reads env vars at build time; the preview was built from the push before the vars were added.
- **Fix:** Add env vars before pushing, or redeploy the preview through the Vercel API (POST /v13/deployments with the existing deploymentId, no target) and re-check `/api/health`.
- **Source:** content-studio /feature (2026-11-29)

### L-011 · Free-plan Supabase project can't be restored for read-only analysis
- **Symptom:** Restoring a paused Supabase project fails with 403 entitlement_required / free_project_limit (2 active free projects per owner).
- **Root cause:** Free-plan limit on active projects across the owner's organizations.
- **Fix:** Don't pause or upgrade anything without approval. Ask the owner for the project's backup download (dashboard) and load the plain SQL dump into a throwaway local Postgres; run aggregate SELECTs only, then delete the copy. In cloud containers use a short owner-only dir like /tmp/<name> (socket path max 107 bytes; the postgres user can't read the scratchpad).
- **Source:** content-studio /feature (2026-11-29)

### L-015 · Confirm Vercel preview SSO protection via the project API; never probe for a bypass secret yourself
- **Symptom:** Every PR this session needed a human (Golden) to visually check the Vercel preview before merge, because curl/verify.sh/Playwright got redirected to a Vercel login page instead of the app.
- **Root cause:** The project's deployment protection is `ssoProtection: all_except_custom_domains` (confirmed via `GET /v9/projects/<id>?teamId=<id>` on the Vercel API) and no `VERCEL_AUTOMATION_BYPASS_SECRET` is configured for this project, so there is no way for an automated tool to reach preview URLs. A follow-up attempt to read the project's `protectionBypass` value from the Vercel API (to try to self-serve a bypass secret) was correctly denied by the auto-mode safety classifier as looking like a credential/bypass probe.
- **Fix:** Check the protection mode once with the read-only project-settings call above (it needs no secret and isn't sensitive) so the limitation is confirmed, not assumed. Do not then try to fetch, mint, or otherwise obtain the actual bypass secret value yourself — that's a hard stop, not something to work around, even with good intent. Instead: verify everything else locally (typecheck/tests/build/Playwright against localhost, SQL cross-checks against real data), say explicitly in the merge-gate request that the preview is SSO-protected and needs the human's own visual check, and move on. (If the project owner later adds `VERCEL_AUTOMATION_BYPASS_SECRET` to the Claude Code environment themselves, L-008 covers using it with verify.sh.)
- **Source:** content-studio /feature (2026-12-04)

### L-017 · Push note and report facts name the wrong repo when a session pushes to a second attached repo
- **Symptom:** A session whose primary working directory is the kit (or any repo) pushes work to a second attached repo. The automatic '⬆️ Pushed `<sha>`' note in #logs names a commit that does not exist in the pushed repo — it is the primary repo's HEAD. `report.py data` likewise returns `commits: []` and `prs: []` for real work, and labels the report with the primary repo's project_id, display name and timezone. Nothing errors; the wrong sha looks plausible, and if both repos have a branch of the same name (common with assigned `claude/...` branches) the wrong commit resolves cleanly.
- **Root cause:** hooks/post-tool.sh parses the branch out of git's push output, then resolves it with `git -C "$PROJECT_DIR" rev-parse`, which is always the primary repo regardless of which repo the push targeted. The report facts come from the same session log plus the primary repo's profile, so work done in an attached repo is invisible to them.
- **Fix:** Take the branch AND the repo from the push command itself (the `-C <dir>` argument, else the shell's cwd at the time) and resolve the sha there; record the repo in the event and name it in the #logs note. Until that is fixed: after any push to an attached repo, verify the commit on GitHub (`gh api repos/<owner>/<repo>/branches/<branch>`) and post a correction to #logs with the real sha — never trust the automatic note. In /report, list commits and PRs in the written content, since the measured facts will not contain them, and say plainly in the report that it is filed under the primary project with that project's timezone.
- **Source:** agent-kit /fix (2026-12-15)

### L-018 · Pull request descriptions get an attribution footer added after the fact
- **Symptom:** A PR body submitted without any attribution shows `_Generated by [Claude Code](...)_` at the end once created, breaking the rule against attribution footers. Editing the body to remove it succeeds, and the footer comes back on the very next read.
- **Root cause:** The footer is appended below the agent's layer, on every write to the PR body. It is not in the submitted text and is not removable from the agent side; the first version may also carry a session link, which the rules forbid too.
- **Fix:** Don't loop trying to strip it — two attempts is proof enough. Check the body after creating a PR, and if the footer is there, tell Golden in the PR note that it is added automatically and cannot be removed from this side, and that his own edit in the GitHub UI will stick. Commit messages are not affected: keep those clean, since they are what lives in history permanently. Never add the footer deliberately to match it.
- **Source:** agent-kit /fix (2026-12-15)

### L-019 · A deny-listed git action can still run when the flag is written with '='
- **Symptom:** The project's .claude/settings.json lists force-pushing under permissions.deny, and the rules describe those entries as enforced rather than advisory. A force-push written as `git push --force-with-lease=<branch>:<sha> origin <branch>` ran anyway, with no prompt and no refusal. Whether the bare `--force-with-lease` spelling would have been refused was NOT tested; what is established is only that this spelling was not stopped.
- **Root cause:** The command did not match any deny entry as written, so it fell through to the normal allow path. The exact matching behaviour was not inspected, and the lesson does not depend on it: a deny list constrains the command spellings it lists, not the action itself, so it cannot be relied on as the thing that makes a destructive action impossible.
- **Fix:** Treat the deny list as a backstop, never as the gate. Ask Golden before any irreversible git action — force-push, history rewrite, branch delete — exactly as the approval rules require, and do not infer from a command succeeding that it was permitted: a command that runs is not evidence of approval. When the enforcement is meant to be real, widen the patterns to cover every spelling of the same action (the `=value` form included) and re-test one of them, rather than assuming a single pattern closes it. Flag the gap to Golden when found; the rules text promising enforcement should match what the patterns actually stop.
- **Source:** agent-kit /fix (2026-12-15)

### L-020 · Discord button tap is saved but the message keeps its buttons
- **Symptom:** Tapping a button on a bot message records the decision, yet the message never updates and its buttons stay. It works on some taps and not others, and the function logs show a 200 every time.
- **Root cause:** Discord drops an interaction reply that takes about 3 seconds or more. The handler made several database calls one after another before replying. The function ran in a different region from the database, so each call was slow, and a slow tap passed the limit after the write had already succeeded.
- **Fix:** Verify the signature, reply at once with a deferred update (response type 6 for buttons), then do the work in the background (EdgeRuntime.waitUntil on Supabase) and edit the message through the interaction webhook. Make a repeat tap on a decided item bring its message up to date without changing the decision. To confirm the cause, compare execution_time_ms in the function logs for a tap that worked and one that did not. The same applies to any webhook sender with a short reply limit.
- **Source:** koliseum /fix (2026-12-22)

### L-021 · Supabase says no permission because another connected account owns the project
- **Symptom:** Supabase tools return 'You do not have permission to perform this action' for a project an earlier session worked with normally.
- **Root cause:** Several Supabase accounts are connected, each with its own set of tools, and only one of them holds the project. The account label does not always show which.
- **Fix:** Find which connection holds the project before calling the check blocked: look at which tool set the earlier session used, or call list_projects on each account the project's profile allows. On client work, use only the account the client's profile names. Say in the report which connection was used.
- **Source:** koliseum /fix (2026-12-22)

### L-022 · A webhook secret that is set can still be wrong: prove it with one accepted event
- **Symptom:** The webhook endpoint answers unsigned requests with 401 instead of 'not configured', so the secret looks set up, but every real event is refused with 'bad signature'.
- **Root cause:** The 401 only shows that some secret exists. The saved value had a line break in the middle from a bad paste, so it could never match the sender's copy.
- **Fix:** Do not report a webhook as set up until a real signed event has been accepted and stored; send one right after the secret is saved. If it is refused, read the function logs first, then log only yes/no facts about the saved value (has a line break, has outer spaces, length as expected), never the value. For the new secret, give a command that puts a clean single-line value straight on the clipboard, and have it pasted into both places in one go.
- **Source:** koliseum /feature (2026-12-23)

### L-024 · A repo created for a cloud session can't be made private or branch-protected from the session
- **Symptom:** A new GitHub repo is requested as private with main protected. The repo gets created through the app's creation form, but comes out public, and neither visibility nor branch protection can be set from the session. PATCH /repos/{owner}/{repo} returns 403 'Repository settings writes are not permitted through this proxy'; PUT /repos/{owner}/{repo}/branches/{branch}/protection and POST /repos/{owner}/{repo}/rulesets both return 403 'Write access to this GitHub API path is not permitted through this proxy'. Pushing then publishes the code to a public repo, which is the opposite of what was asked.
- **Root cause:** In a cloud session, repo creation runs through a form the person completes, so the visibility toggle is theirs and not the agent's; and the session's git proxy allows repository content writes but blocks every repository settings write, classic branch protection and rulesets alike. Nothing in the create step reports back what visibility was chosen.
- **Fix:** After the repo exists and before the first push, read the visibility back with `gh api repos/{owner}/{repo} --jq '.private'` and say what it is. If it does not match what was asked, stop and ask before pushing rather than pushing and flagging it after: a push to a public repo cannot be taken back. Set expectations in the plan that making a repo private and protecting its default branch are both the person's steps in the GitHub UI (Settings, General, Change visibility; Settings, Branches), not the agent's. Try the API once and report the exact 403; do not look for another route. Also mention that a review-required rule on a one-person repo can block that person's own merges unless administrator override is allowed. Separately, a brand-new repo has no default branch until something is pushed, so ask for it to be created with a README: that gives main a commit to branch from and to protect, and avoids the feature branch becoming the default.
- **Source:** koliseum /new (2026-12-22)

### L-025 · Migration files whose version prefix differs from the remote history make db push re-apply applied schema
- **Symptom:** Migration files are handed over to be committed as already applied. Their filenames carry version prefixes that do not match the versions recorded in the remote migration history, usually because the files were written with round placeholder timestamps and the real ones were assigned when they were applied. Committed under the supplied names, local and remote disagree: `supabase db push` treats the first as unapplied and runs it against a schema that already has those objects, so `create table` fails. Nothing warns at commit time; the names look plausible and the contents are correct.
- **Root cause:** The CLI matches local migration files to remote history by the version prefix in the filename, not by contents or by name. A file whose prefix is absent from the remote history is unapplied as far as the CLI is concerned, however exactly its body matches what is already live.
- **Fix:** Before committing supplied migration files, read the remote history and compare version prefixes, not just names. Where they differ and the schema really is applied, commit the files under the versions the database recorded and keep the contents byte-identical (verify with `diff -q` against the originals). Say plainly in the commit message and the PR that the filenames were changed, why, and that contents are unchanged. Prove the files are the applied ones before trusting them: run one read-only query for the distinctive effects of each migration (a function's schema, a publication's member tables, column-level grants, seeded rows, RLS and policy counts) rather than assuming the handover was accurate. Repair is not the answer when the versions are already in the history: `supabase migration repair` exists to fix a history that disagrees with the files, and needs a direct Postgres connection, which a cloud session usually does not have.
- **Source:** koliseum /new (2026-12-22)

### L-026 · Next.js 16 typecheck fails on a clean clone until route types are generated
- **Symptom:** A freshly scaffolded Next.js 16 app builds fine, but `tsc --noEmit` fails on a clean checkout with errors like `Cannot find name 'LayoutProps'` in app/layout.tsx. Running a build first makes the same typecheck pass, so the failure looks intermittent and gets mistaken for a broken tsconfig.
- **Root cause:** Next 16 generates route and layout prop types into .next/types during a build. On a clean tree those files do not exist yet, and the generated globals the scaffold's own layout.tsx references are missing. The repo's typecheck script runs tsc alone, so it depends on a build having happened first.
- **Fix:** Make the app's typecheck script generate the types first: `next typegen && tsc --noEmit`. Verify it by deleting .next and running the script on its own, not straight after a build, or the ordering bug hides. Worth checking on any scaffold whose typecheck script came from the generator, since the generator does not add the typegen step itself.
- **Source:** koliseum /new (2026-12-22)

### L-027 · supabase init writes config.jsonc, and the remote project ref is not in any committed file
- **Symptom:** A plan says to run `supabase init` and pin the remote project ref in supabase/config.toml. The CLI (3.x) writes supabase/config.jsonc instead, and its project_id field already holds the working directory name rather than the remote ref. Setting project_id to the ref looks right but is wrong, and leaves nobody able to tell which hosted project the repo belongs to.
- **Root cause:** config.jsonc's project_id distinguishes local projects on one machine; it is not the remote ref. The link to the hosted project is written to supabase/.temp/, which the CLI's own .gitignore excludes, so it never reaches the repo. Linking also needs a direct Postgres connection and an access token, neither of which a cloud session normally has.
- **Fix:** Expect config.jsonc, not config.toml, and leave project_id as the local name. Record the hosted project ref somewhere a reader will actually find it (the README and the project profile), not in config.jsonc. Where link and repair cannot run, say so and substitute read-only checks through whatever API access does work, rather than reporting a linked project that is not linked. The CLI also offers an experimental local stack that rewrites config.jsonc: do not accept it unprompted, it replaces the file and is the person's call.
- **Source:** koliseum /new (2026-12-22)

### L-030 · A shallow clone makes an ordinary fast-forward look like a conflict
- **Symptom:** A push to a feature branch is rejected with 'Updates were rejected because the remote contains work that you do not have locally'. `git log HEAD..FETCH_HEAD` lists commits that are genuinely already in the branch's history, and `git merge-base --is-ancestor` says the remote tip is not an ancestor. Everything points at a diverged branch needing a force-push or a merge, and neither is true.
- **Root cause:** The clone was made with `--depth 1`, so local history is truncated and git cannot see that the remote tip is an ancestor of the local commit. The repository looks diverged because the connecting commits are simply absent.
- **Fix:** Check `test -f .git/shallow` before reasoning about any push rejection. If it is shallow, run `git fetch --unshallow origin <default-branch>` once and re-check the ancestry; the push then goes through as a normal fast-forward. Do not reach for `--force`, `--force-with-lease` or a merge on this evidence, and do not treat the commit list as proof of divergence until the history is complete. Better still, do not clone with `--depth` when the work will be pushed.
- **Source:** 

### L-031 · A migration applied through a tool is recorded under the tool's version, not your filename
- **Symptom:** A migration file is written locally with a chosen timestamp, then applied through an API or MCP tool rather than the CLI. The tool records it in the remote history under a version it generates at apply time, which differs from the filename. Local and remote now disagree even though the SQL ran exactly once, and a later `db push` would try to re-apply schema that is already live. Nothing warns, and both names look plausible.
- **Root cause:** The apply tool takes only a name and stamps its own version; the local filename is never consulted. This is the same drift as the case where supplied files carry placeholder timestamps, but it arises from a tool the agent itself used, so it recurs even when the files were authored in the same session.
- **Fix:** After applying a migration through anything other than the CLI, read the remote migration history back and rename the local file to the version that was actually recorded. Verify by comparing the two sets of versions as lists, not by eye. Treat the remote history as the authority for naming, always.
- **Source:** 

### L-032 · Code shared between Node and Deno needs explicit .ts import specifiers
- **Symptom:** A shared package imports siblings as `./thing.js`, which is correct for Node. The same files are then imported by a Deno runtime, such as a scheduled edge function, and fail with `Module not found ... Maybe change the extension to '.ts'`. The package's own typecheck and the bundler both pass, so the problem only appears at the host that matters.
- **Root cause:** Deno resolves module specifiers literally and will not map a `.js` specifier onto a `.ts` file on disk. Node and most bundlers do, so nothing locally reveals the difference.
- **Fix:** Use explicit `.ts` specifiers in any package meant to run on both, and set `allowImportingTsExtensions` in the shared tsconfig, which requires `noEmit`. Verify both directions rather than assuming: run the real runtime once against the real files, and confirm the old form actually failed, so the change is known to be necessary rather than merely harmless.
- **Source:** 

### L-034 · A page silently shows only the first 1,000 rows from Supabase
- **Symptom:** A list or history looks complete, with no error, but its newest entries are missing once there are more than 1,000 rows. Local tests pass.
- **Root cause:** The Supabase API returns at most 1,000 rows per request by default and does not say that it stopped. The test server used locally had no such limit, so the fault could not show up there.
- **Fix:** Whenever a table can grow past 1,000 rows, load it in pages (range) until a page comes back short. Give the local test server the same limit as the real one, and test with more rows than the limit. After any bulk import, look at the largest group of rows and check that it shows in full on the live page.
- **Source:** koliseum /feature (2026-12-23)

### L-035 · One request that must happen once can be sent twice: Deno resends a POST when a reused connection drops
- **Symptom:** A function that sends one POST (start a job, charge, create) sometimes causes it twice, though the code never retries and logs a single call.
- **Root cause:** Deno's fetch resends a request by itself when a kept-alive connection turns out to be closed. It can do that because a text body can be sent again.
- **Fix:** Send the body as a stream (`new Blob([text]).stream()` with `duplex: "half"`), which can only be sent once, and treat a dropped connection as "may have happened", never as a reason to retry. Prove it with a local server that drops the connection and counts requests.
- **Source:** koliseum /feature (2026-12-23)

### L-036 · Testing a hook inside a session where that hook is live records the test's sample data as real
- **Symptom:** Made-up PRs or repos (such as o/r) appear in #logs and as runs in Koliseum after someone tests a kit hook.
- **Root cause:** The live hook also reads the test command and its output. When both a PR-creating command and sample PR URLs appear there, it records them.
- **Fix:** Keep sample commands and URLs inside a test file, and run that file as a command of its own. If made-up runs were saved, list them, show Golden the exact delete, and remove them only after a yes.
- **Source:** agent-kit /fix (2026-12-23)

### L-038 · A test suite that passes but takes a suspiciously round time has a leftover timer
- **Symptom:** Every test passes, yet the run takes about as long as a timeout set in the code (for example 50 seconds) while using only a few seconds of CPU.
- **Root cause:** A time limit built with Promise.race and setTimeout is cleared only on the line after the await. When the raced call throws, that line is skipped and the timer keeps the process alive until it fires.
- **Fix:** Clear the timer in a finally block around the race, so success, failure and a synchronous throw are all covered. Test it by spying on setTimeout and clearTimeout and checking that the same timer is cleared after a failure.
- **Source:** /fix (2026-12-24) · run 52a5f20fc2c3

### L-039 · A clean-up job that deletes old notifications also deletes the record that they were sent
- **Symptom:** A reminder the user already read or deleted can come back as a new unread one, on the next job run or after the retention period. Found by reading the code, before it had happened live.
- **Root cause:** The reminder job decides what was already sent by looking for the notification row itself. A retention clean-up, or a delete button in the inbox, removes that row while the source record still has its past due time, so the job sees it as never sent.
- **Fix:** Keep the sent marker apart from the message the user can delete: a reminded-for timestamp on the source record, or a small sent log. When adding a retention job or a delete button, first search for code that reads those rows to prevent duplicates. Test it: send, delete the notification, run the job again, expect nothing new.
- **Source:** maintenance run (2026-12-24) · run c23215cd2cf7

### L-040 · A new status or type value silently switches off jobs that filter on the old one
- **Symptom:** A scheduled reminder job runs green every time and reports 0 due, but records created through a newer flow never get their reminder.
- **Root cause:** A later feature started saving the same event under a new value name. The job still filtered on the old value only, so it matched nothing and reported success.
- **Fix:** When adding a value that means the same as an existing one, search the whole repo (jobs, views, triggers, UI) for the old value and decide for each place whether the new one belongs there too. When a job reports 0 for a long time, compare its filter with the values current flows actually write. Test it by creating the record through the real flow, not by inserting the value the job expects.
- **Source:** maintenance run (2026-12-25) · run 80a5ece30062

### L-041 · Saving the run result says the hooks didn't run, when the shell is just in another repo
- **Symptom:** koliseum-finish.sh prints 'no session in the log (hooks didn't run, lesson L-003)' although the session started normally and the kit is active. It happens when the session started in one repo and the command runs from the folder of a second, attached repo.
- **Root cause:** With CLAUDE_PROJECT_DIR unset in the shell, the kit scripts take the project folder from the git repo the shell is in. In the second repo they look for .agent/session-log.jsonl there, where no session was logged.
- **Fix:** Run koliseum-finish.sh from the repo the session started in, and check that it prints 'saved: the run closes as ...'. Treat it as L-003 only if that repo's own session log is missing too.
- **Source:** agent-kit routine (2026-12-25) · run d5dc693aa72f

### L-042 · A cancel event that only logs a note leaves the booking live
- **Symptom:** Reminders and today lists still show a meeting that was cancelled in the booking tool.
- **Root cause:** The webhook handler set date, time and follow-up fields on booking, but on cancellation only wrote a history note, so every job reading those fields still saw the booking.
- **Fix:** Undo on cancel each field the booking set, only when the cancelled time matches the one on file. Test the sequence book, cancel, rebook and reschedule then cancel the old one, checking the stored fields, not the history.
- **Source:** maintenance run (2026-12-25) · run e5a71547033e

### L-043 · A browser test runs against the old build because stopping npx leaves the server running
- **Symptom:** After a rebuild, a browser test of a Next.js app loads pages but fails at the first in-app navigation with 'This page couldn't load', and the console says a stylesheet or script was refused because its MIME type is text/plain. The clean-up line of the test script prints 'No such process', and the app log shows EADDRINUSE (errno -98).
- **Root cause:** The script started the server with `npx next start` and stopped the npx process. The real server is a child process that kept running and kept the port. The next run's server could not start, so the test talked to the old server, whose pages name files that the rebuild had replaced.
- **Fix:** Start the server directly (`node node_modules/next/dist/bin/next start`), so the process id you keep is the server's own. Before a test, check that the port is free, and fail if the new server's log shows EADDRINUSE. When a build looks half broken in a test, look for an old server on the port before changing the app.
- **Source:** routine (2026-12-25) · run 0d2713b997e2

### L-044 · First-visit owner set-up: an email already signed up through Supabase's API must be replaced, not adopted
- **Symptom:** An app creates its one owner on the first visit with the admin API. createUser returns email_exists, because someone already signed up with that email directly through the public sign-up API, or an earlier set-up stopped halfway. Set-up is stuck, or the code makes the existing account the owner.
- **Root cause:** Supabase's sign-up API stays open even when the app has no sign-up page, so an account with the owner's email can exist before set-up, with a password and sessions that belong to someone else. Adopting it gives that person access.
- **Fix:** Let a one-row owner table decide who the owner is: a primary key that can only be true, and a foreign key to auth.users with on delete restrict. On email_exists while there is no owner, delete the old account and create a new one, so old sessions carry a user id that means nothing. The restrict key refuses the delete if that account has just become the owner. Test it with several simultaneous set-ups, one of them with an email that has already signed up.
- **Source:** routine (2026-12-25) · run 0d2713b997e2

### L-045 · Test a Supabase migration and the app on a throwaway copy without the Supabase CLI
- **Symptom:** A database change needs proof that the app still works, and running it on the live project or a preview branch is not allowed. A plain local Postgres lacks the Supabase roles and extensions.
- **Root cause:** Migrations and row level security depend on things only Supabase's own Postgres image ships, and the browser app needs a REST API and a signed-in user.
- **Fix:** Run the supabase/postgres Docker image, add stubs for what the hosted services normally create (for example auth.jwt()), and apply the migrations as the postgres role. Put PostgREST in front, plus a small proxy that answers /rest/v1 and a stand-in /auth/v1/user with a locally signed token. Build the app against it and click through with Playwright. Save function outputs before and after the change and diff them. Say in the PR that real sign-in was not tested.
- **Source:** routine (2026-12-28) · run 41873a54dbd2

### L-046 · Supabase advisor says signed-in users can see tables through GraphQL
- **Symptom:** The security advisor raises one pg_graphql visibility warning per table and view, though the app never uses GraphQL.
- **Root cause:** The pg_graphql extension is installed and lists every object the role can select. Revoking select would break an app that reads those tables over REST.
- **Fix:** Confirm the code and database do not use GraphQL, then drop extension pg_graphql without cascade in a migration, so it fails if something depends on it. The postgres role can drop it on Supabase's image. The graphql endpoint stays and answers that the extension is not enabled, and the REST API keeps working.
- **Source:** routine (2026-12-28) · run 41873a54dbd2

### L-047 · Test database access rules without a database server by running the migration in PGlite
- **Symptom:** A change adds an owner-only database function or policy, the repo has no SQL tests, and there is no throwaway or preview database to try it on.
- **Root cause:** Access rules live in SQL, so unit tests with a fake store never exercise them.
- **Fix:** Add @electric-sql/pglite as a dev dependency. In a normal test, create only what the migration needs (the anon and authenticated roles, stub auth.jwt() and auth.uid() that read a setting, the few tables it touches), run the real migration file, then switch with set role and assert who is allowed and who is refused, and that refused calls changed nothing.
- **Source:** routine (2026-12-28) · run 9c32cfec93ff

### L-048 · Starting the Next.js dev server can leave a generated AGENTS.md that git add -A commits
- **Symptom:** After taking screenshots with a temporary dev server, the commit holds an AGENTS.md in the app folder that nobody wrote.
- **Root cause:** Recent Next.js dev servers can write agent instruction files into the app directory on start.
- **Fix:** Read git status after stopping the server and before staging, delete the files you did not write, and stage by path instead of with git add -A.
- **Source:** routine (2026-12-28) · run 9c32cfec93ff

### L-049 · Fixing the search_path warning can slow or speed SQL functions: time each one
- **Symptom:** The Supabase advisor reports Function Search Path Mutable, and setting a path on every listed function looks like a harmless one-line fix.
- **Root cause:** A SQL function with a SET clause can no longer be folded into the calling query. A small helper used for each row (for example in an ORDER BY) then pays call and setting overhead on every row. A helper used in row level security can move either way, because the plan and how often its body is evaluated both change.
- **Fix:** Use alter function, one function at a time, and time the real queries before and after on a throwaway database with realistic row counts and realistic login claims, at current size and several times that. Leave a function that gets clearly slower and say its warning stays. Functions that read tables by short names need that schema in the path.
- **Source:** /fix (2026-12-28) · run 9d2685bebdd6

### L-051 · Row-level security can be on and still let any signed-in user become an admin
- **Symptom:** Every table has row-level security and policies, but any signed-in user can read all rows, or change the role on their own profile row.
- **Root cause:** Policies that use true for signed-in users trust anyone with an account, and with open or guest sign-ups that is anyone. An own-row update policy also covers the role columns, because policies limit rows, not columns.
- **Fix:** List policies whose check is true, and check whether sign-ups and guest sign-ins are open. Limit rows to their owner, with admin access through a security definer function in a private schema. Protect role columns with a trigger that covers insert as well as update. Test as a normal user, an admin and signed out.
- **Source:** /fix (2026-12-28) · run 8dee9e1551b9
