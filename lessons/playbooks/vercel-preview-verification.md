# Verifying on a Vercel preview

Preview verification has failed the same four ways often enough to be worth a procedure
(L-008, L-009, L-010, L-015). Work through this before telling anyone a preview was checked,
and before promising preview proof in a plan or a gate request.

## 1. Find out whether the preview is reachable at all

Read the project's protection mode once, read-only — it needs no secret and is not sensitive:

```bash
GET /v9/projects/<project-id>?teamId=<team-id>
```

- `ssoProtection: null` → the preview is public. Verify normally.
- `ssoProtection: all_except_custom_domains` (or similar) → curl, verify.sh and Playwright all
  get the Vercel login page instead of the app. Automated preview checks are not available.

Check it rather than assuming either way. If it is protected and no
`VERCEL_AUTOMATION_BYPASS_SECRET` is configured, **do not** try to fetch, mint or otherwise
obtain the bypass secret yourself — that is a hard stop, not an obstacle to route around, and
the attempt is correctly refused (L-015). Go to step 5.

## 2. With a bypass secret already in the environment: don't follow redirects

`verify.sh <preview-url>` loops with `status 307 curl: (47) Maximum (50) redirects followed`,
because it sends `x-vercel-set-bypass-cookie: true` under `curl -L` with no cookie jar, so each
redirect asks to set the cookie again (L-008). Until verify.sh carries a cookie jar, check the
page and `/api/health` directly:

```bash
curl -H "x-vercel-protection-bypass: $SECRET" <preview-url>
```

No `-L`. Read the secret into a variable; never print it.

## 3. Env vars added after the build are missing from that build

`/api/health` reports a newly added var as false even though Vercel lists it for Preview: Vercel
reads env vars at build time and the preview was built from the earlier push (L-010). Add env
vars **before** pushing, or redeploy the preview and re-check.

## 4. Scheduled jobs and background functions cannot be verified on a protected preview

The job service cannot reach a protected preview, and the project usually has one set of
production job keys, so pointing the service at a preview would repoint the live app at an
unreachable URL (L-009). Never do that. Instead:

- Before merge: run the function locally against the real database and APIs (for Inngest, the
  local dev server plus a small HTTP wrapper around the serve handler).
- After merge: sync production and confirm the first real scheduled run there.

A database-driven cron (pg_cron calling the production URL) is the same case: it only ever runs
against production, so the first scheduled run after merge is the proof.

## 5. What to say when the preview cannot be checked

Say it plainly, in the gate request and in the report:

- which checks you ran instead (tests, typecheck, build, local run against real data, read-only
  SQL cross-checks);
- that the preview is SSO-protected and needs Golden's own visual check, naming the exact URL
  and one numbered click per step (L-012);
- that section 6 stays **open** until the thing is proven where it actually runs.

Never report a feature as verified because the code and the tests look right.
