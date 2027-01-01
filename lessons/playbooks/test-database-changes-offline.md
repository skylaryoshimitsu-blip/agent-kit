# Testing database changes without touching the live project

Proving a Supabase migration, access rule or performance change on a throwaway copy has come
up often enough, with different tools each time, to be worth one procedure (L-011, L-034,
L-045, L-047, L-049). Use it whenever the live project and preview branches are off limits, or
there are none.

## 1. Pick the smallest copy that can prove the change

| What you need to prove | Use |
|---|---|
| Who may call a function or read a row (policies, grants, security definer) | PGlite in a normal test (step 2) |
| The app still works end to end against the new schema | supabase/postgres Docker image + PostgREST (step 3) |
| Numbers from real data, on a project that can't be restored | The owner's backup dump in a local Postgres (step 4) |
| A change doesn't make queries slower | Any of the above, with realistic row counts (step 5) |

Never pause, restore or upgrade a project to get a copy without Golden's approval (L-011).

## 2. Access rules: PGlite (L-047)

1. Add `@electric-sql/pglite` as a dev dependency.
2. In the test, create only what the migration needs: the `anon` and `authenticated` roles,
   stub `auth.jwt()` and `auth.uid()` that read a setting, and the few tables it touches.
3. Run the real migration file, not a copy of its SQL.
4. `set role` to each kind of caller (signed out, normal user, admin) and assert who is allowed,
   who is refused, and that refused calls changed nothing.

## 3. Full app: Supabase's own Postgres image (L-045)

1. Run the `supabase/postgres` Docker image; add stubs for what the hosted services normally
   create (for example `auth.jwt()`), and apply the migrations as the `postgres` role.
2. Put PostgREST in front, plus a small proxy that answers `/rest/v1` and a stand-in
   `/auth/v1/user` with a locally signed token.
3. Build the app against it and click through with Playwright. Save function outputs before and
   after the change and diff them.
4. Give the local API the same 1,000-row response limit as the real one, and seed more rows than
   that, or paging bugs stay hidden (L-034).
5. Say in the PR that real sign-in was not tested.

## 4. Real data, read only: a backup dump (L-011)

Ask the owner for the project's backup download, load the plain SQL dump into a local Postgres,
run aggregate SELECTs only, then delete the copy. In cloud containers use a short owner-only
folder such as `/tmp/<name>` (socket path max 107 bytes; the postgres user can't read the
scratchpad).

## 5. Performance: time it, don't assume it (L-049)

Time the real queries before and after, at current size and several times that, with realistic
login claims. Change one function at a time. Leave a change that is clearly slower and say so.

## 6. Report

In the PR and the report, name the copy used, what was real and what was stubbed, and what was
not tested. After merge, the migration's first run on the real project still needs its own
read-only check (section 6 of CLAUDE.md), and the local filename must match the version the
remote history recorded (L-025).
