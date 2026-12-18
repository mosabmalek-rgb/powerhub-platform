# Optional subscriber security deposit statistics

The subscriber workbook accepts an optional `مبلغ التأمين (اختياري)` column.
Blank and zero do not create an observation; malformed, negative and over-precision
amounts are rejected. Positive values are for new subscribers only, not the
update mode. The import requires subscriber-management and financial
permissions. The existing bulk creation and operation fingerprint remain the
authority for subscriber creation, scope, quota and replay.

A positive amount creates a scoped, traceable **statistical observation** atomically with its new
subscriber. This is not a historical receipt or an available balance. There are
no receipt lots, cash movements, invoices, messages or accounting entries.
Only the API service role can call the wrapper; direct browser roles cannot
read or insert observations. The uploaded operation and row identify the preparer
and source, not approval or evidence of historical cash. This import does not post the amount or assign it to any financial account. A real deposit must use the separate authorized receipt flow.

The versioned migration is on a working branch outside the fixed CB-A
historical replay counts. Do not apply it to a hosted environment or include it
in baseline evidence without separately verifying the new candidate and
updating the controlled migration inventory.

For a disposable PostgreSQL proof, install `@electric-sql/pglite` in a temporary
directory and from the repository run
`node scripts/pr359-canonical/test-subscriber-opening-deposit-import.mjs /ABSOLUTE/temp/node_modules/@electric-sql/pglite/dist/index.js`.
The proof uses the historical bulk RPC and new wrapper together, with a minimal
in-memory schema. It does not access any real organization or validate a hosted
deployment.
