# Evidence pack

Collect verification evidence while you verify, so a reviewer's request for proof costs
minutes, not days.

## Every verification run (section 6)

1. Save everything to `.agent/evidence/<short sha>/` for the commit being verified.
   `.agent/` is gitignored; never commit evidence or zips.
2. Screenshots: `screens/<step or task>/<section>-<width>.png` (1440, 834 and 390 px for UI work).
3. Logs: `logs/` holds the test output, accessibility audit, state checks, and the browser
   console, each saved as the raw output.
4. `manifest.md` at the folder root, written in the same run:
   - commit (full SHA), branch, base commit, date
   - commands run, exactly as typed
   - environment (local or preview, database used, dev auth or real)
   - what was real and what was mocked, item by item
   - results (pass and fail counts)
   - known limits and anything not checked
5. Before saving a screenshot, make sure it shows no credentials, tokens or real customer
   data. Use seeded test data.

## When a reviewer asks for evidence

1. Zip the folder for the commit they name:
   `cd .agent/evidence && zip -r pr<N>-<short sha>.zip <short sha>/ && shasum -a 256 pr<N>-<short sha>.zip`
2. Give them the file name, size and SHA-256. Golden sends the ZIP to them directly; never
   put it in the repository.
3. If they ask for something that was never captured, say so plainly. Never recreate or
   back-date evidence. Estimate the time to capture it fresh and gate it in #approvals
   before starting.
