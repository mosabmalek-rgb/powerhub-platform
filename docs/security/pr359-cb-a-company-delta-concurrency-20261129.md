# CB-A company-account Delta concurrency — 2026-11-29

## Verified defect

Run 46281861200 / job 141405621492 on 2bd4ac47ac815e5636efe4d6f897c68be6bad0ac emitted `PR359_COMPANY_DELTA_COMMIT=STALE` and rollback MATCH. Distinct ledger inserts were both committed; a fresh projection differed from at least one latest branch/all journal row. Existing CI intentionally characterizes the outcome instead of accepting it.

## Mechanism and disposable candidate

The publisher computes row JSON before the appender upserts its scope-state row. A waiting appender may therefore serialize cursor allocation without serializing source observation. Candidate acquires `hashtextextended('powerhub:company-account-delta-tenant:'||tenant,0)` before reading account/link/projection state. This is a hypothesis under READ COMMITTED, tested through actual source triggers, not a canonical migration. Tenant granularity is chosen because account windows and all-branch cursor anchors cross accounts. The new candidate tests require strict projection equality and link tombstones, and restore original definition/metadata.

## Open risks

The AFTER-trigger entry occurs after source row locks; bulk account edits, account transfers, financial settlement guards, multiple tenants in a transaction and FK dependencies can invert ordering. Tenant-wide serialization can increase posting latency. The candidate must be examined under stronger isolation, true writer RPCs, multiple accounts, source mutation old/new scope and Realtime before any rollout. Existing old journal rows are not repaired by this candidate; need a scoped repair/checkpoint plan. No `GLOBAL_LOCK_ORDER_APPROVED`, no migration, no hosted change.

## Verified candidate and next release gate

Run 46296869581 / job 141452730104 verified the original STALE and candidate COMMIT/ROLLBACK/RELINK MATCH, UNLINK PASS and definition restoration. The next test deliberately exercises a late-lock inversion: A locks account X and tenant publication; B locks account Y and waits for publication; A requests Y. A genuine 40P01 with both transactions rolled back is required, not treated as release acceptance. A separate explicit caller prelock protocol is tested before either source row, but is not proof of coverage by real RPCs. Do not deploy the late-lock candidate merely because the single-account race was fixed. Pending CI.

## Late-lock inversion verified; actual RPC composition

Run 46298024805 / job 141456334319 emitted `PR359_COMPANY_DELTA_CANDIDATE_LATE_LOCK_INVERSION_REPRODUCED`, atomic rollback PASS and early prelock protocol PASS. Reject late-only candidate release. New disposable test loads actual versioned 20261104084805 idempotent manual movement and transfer writers, patches both before the operation-key lock (so even exact replay waits), and runs through service_role with actual publisher/trigger composition. It verifies the precise tenant advisory wait, committed balances and paired postings, rollback, operation ledger, audit and Delta, exact replay and payload conflict; restores both RPC definitions and metadata. Supporting review/users/audit schema is minimal fixture, not proof of actual settlement guards or all production RPCs. Pending CI. Global order, full caller closure, runtime and historical repair remain false.

### Verified actual company RPC composition; replay and overspend frontier

Head 248432dabee884ee1afdbfb4ea368a681bec78f9: PostgreSQL Integration 46298880046 / job 141458978874 emitted PR359_COMPANY_ACTUAL_RPC_PRELOCK_CONCURRENCY_REPLAY_PASS, PR359_COMPANY_ACTUAL_RPC_PRELOCK_CONFLICT_PASS, PR359_COMPANY_ACTUAL_RPC_DEFINITIONS_RESTORED_PASS; original STALE and late-lock inversion remain characterized, supplier confirmation/receipt PASS. At observation CI, Security, Admin Guard and B5 passed; Docker Shadow still running. New disposable assertions require actual committed movement and transfer replay to wait on the exact tenant advisory key, return original IDs, and leave fingerprints unchanged. Add effective ACL, changed-transfer-payload and wrong-branch negatives; add concurrent withdrawals that individually fit the initial balance but collectively exceed it, requiring rejection of the second and matching scoped Delta, ledger, audit and replay. Pending CI; fixture-only, no performance benchmark, hosted write, global ordering or caller closure approval.

Verified 6dcc04f8: six workflows PASS; PostgreSQL job 141461434376 emitted committed replay wait, scope/ACL/conflict, concurrent overspend/replay and definition restoration PASS. Company caller closure and global order remain FALSE.
