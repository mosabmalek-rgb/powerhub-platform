# CB-A clean-start and seed evidence — 2026-12-09

Local candidate only. Exact observed run: https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48310281719/job/148325300756
Commit: ac80d459edccc1d10ddef2675cc5c3a56f8c70ce

Observed PostgreSQL markers:
- PR359_CBA_CLEAN_START_BOUNDARY_PASS (ten business and queue relations empty before fixtures).
- PR359_CBA_KNOWLEDGE_SEED_CANDIDATE_PASS source_rows=28 unique_rows=27 replay=0 (disposable author).
- PR359_CBA_LOCAL_COMPOSITION_ONLY (not a full schema acceptance).

Subsequent exact head 032d6f781b25ea3024d00d350405a873db16cae5, https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48311415410/job/148329265756: candidate 624/624 applied; draft installation and catalog checks succeeded; connection was rejected in PostgreSQL recovery mode before clean-start execution. No clean-start assertion failed on a row. Root cause is unconfirmed. This batch adds a bounded read-only readiness probe before business fixtures and a post-transaction empty boundary; never retries a mutating statement. Workflow diagnostics report only category counts, not raw log contents. New execution evidence pending.

Historical original replay, metadata gaps, identity/bootstrap, ownership/dependencies, final caller/lock closure and actual integrated runtime remain open. No hosted writes or approval changes.

## Expanded clean-start verification — 2026-12-09

On `1928624956f315c02f1d264a6b1f5aa6fdfd1506`, [historical candidate job 148616489007](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48391555774/job/148616489007) emitted the 37-relation empty boundary before fixtures and after rollback of transactional fixtures. [Independent restore job 148623934753](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48391555774/job/148623934753) independently verified the same 37-relation empty boundary, with strict catalog and dump parity. These observations supersede the ten-relation scope in the initial entry. Deliberately committed race fixtures are separate from the exported empty baseline. No claim is made about all possible tables or hosted data, full bootstrap, or production readiness.
