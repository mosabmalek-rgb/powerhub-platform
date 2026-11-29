# CB-A company-account Delta concurrency — 2026-11-29

## Verified defect

Run 46281861200 / job 141405621492 on 2bd4ac47ac815e5636efe4d6f897c68be6bad0ac emitted `PR359_COMPANY_DELTA_COMMIT=STALE` and rollback MATCH. Distinct ledger inserts were both committed; a fresh projection differed from at least one latest branch/all journal row. Existing CI intentionally characterizes the outcome instead of accepting it.

## Mechanism and disposable candidate

The publisher computes row JSON before the appender upserts its scope-state row. A waiting appender may therefore serialize cursor allocation without serializing source observation. Candidate acquires `hashtextextended('powerhub:company-account-delta-tenant:'||tenant,0)` before reading account/link/projection state. This is a hypothesis under READ COMMITTED, tested through actual source triggers, not a canonical migration. Tenant granularity is chosen because account windows and all-branch cursor anchors cross accounts. The new candidate tests require strict projection equality and link tombstones, and restore original definition/metadata.

## Open risks

The AFTER-trigger entry occurs after source row locks; bulk account edits, account transfers, financial settlement guards, multiple tenants in a transaction and FK dependencies can invert ordering. Tenant-wide serialization can increase posting latency. The candidate must be examined under stronger isolation, true writer RPCs, multiple accounts, source mutation old/new scope and Realtime before any rollout. Existing old journal rows are not repaired by this candidate; need a scoped repair/checkpoint plan. No `GLOBAL_LOCK_ORDER_APPROVED`, no migration, no hosted change.
