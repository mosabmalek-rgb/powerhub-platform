# CB-A restored catalog preflight — 2026-12-07

Non-authorizing. Read-only catalog and migration-ledger inspection of powerhub-staging-dr, not hosted writes or a restored runtime test.

On b042fe49ba5fece9a0fcbf9fdf20dbe9243a7969, candidate and broader caller runs 47875174287/47875174424 passed. Historical replay run 47875174180 failed. The existing staging shadow restore process is separate and uses protected source configuration; do not grant new secret access to the integration branch.

Exact writer-anchor observations: plain 2/2, opening 1/1, bulk 3/3. Offline-numbered identity requires six text arguments. The initial manual catalog probe omitted one argument; the corrected probe found the function and both anchors matched once. A fresh fetch confirms the draft already uses six text arguments, so no signature change is needed. Add historical-signature regression and explicit prerequisite checks instead.

Lifecycle exact identity is absent in Staging (no public overload observed). Historical file 20261007143000_powerhub_subscriber_lifecycle_archive_retention.sql exists in repository but version 20261007143000 was not returned by Staging ledger inspection; versions 20261024120000 and 20261025211819 were returned. The later ACL hardening explicitly tolerates absent legacy RPCs. The actual candidate server still calls the lifecycle RPC. This is a genuine prerequisite discrepancy, not approval to restore the historical file wholesale. Review source and current dependencies, reconcile a forward local-only candidate and its writer behavior before any release migration. Keep failure explicit; never skip this writer in the full composition.

Local candidate now rejects absent lifecycle or offline-numbered writer early. The new source-identity regression is not live catalog parity, independent approval, or full-schema acceptance. Continue restored-catalog tests only on reviewed disposable restores; do not copy source data into CI artifacts. No hosted mutation, source-pin changes, release SQL or merge.

FULL_SCHEMA_ACCEPTANCE=FALSE
CB_A_FINAL_APPROVED=FALSE

## Portable provider fingerprint (candidate only)

The verified package contains `provider-fingerprint.sql` (a read-only
catalog probe) and `provider-restore-evidence.json` (matching pre- and
post-import measurements on the disposable stack, bound to the source
revision). The probe emits six managed symbols' digests/overload counts,
the Postgres major and two extension schemas/versions. It neither reads
application records nor prints provider function bodies or ACL contents.

For a separately authorized read-only comparison, run the packaged SQL
against the designated target and save just its one JSON result. Extract
`before` from the evidence JSON, then pass that snapshot and the observed
snapshot to `node scripts/pr359-cba-provider-fingerprint.mjs baseline.json
observed.json`. Differences fail closed and name the changed prerequisites.
Exact equality is diagnostic only: it does not approve hosted compatibility,
provider ownership, historical replay, or any import.
