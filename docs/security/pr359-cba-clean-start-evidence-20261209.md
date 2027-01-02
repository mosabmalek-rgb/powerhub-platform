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

## Prelaunch path — 2026-12-21

The owner confirmed that both hosted environments contain test data and
no production operation has started. Build the launch target clean
rather than carrying hosted test transactions, opening balances,
identities or notification history forward. Keep the separately approved
reference and knowledge data; provision launch identities separately.
This direction does not authorize deleting or replacing either existing
environment now. Verify a newly configured target read-only before any
operational acceptance; absence in a disposable restore is not a hosted
handoff result.

Independent restore of `8783005604b28f36e21ee40e09583f1d8ff7f4a8`
proved all 188 application relations empty before reference bootstrap.
After bootstrap, the clean-start guard requires `notification_messages`
(the active SMS queue read by `server/notification-worker.ts`) and
`messaging_schedule_runs` (the worker audit table) to be installed and
empty, alongside the V2 completion and other business relations.
`public.sms_dispatch_queue` is a separate historical archive identity:
the guard records its absence, or requires it to be empty if installed.
The first expanded run (50886864017) failed because that archive was
absent, not because it found data; the independent restore was skipped.
Scheduled producers and provider routing still require target-specific
validation. A fresh data store does not prove a producer is disabled.

## Disposable dispatch isolation follow-up

The restored schema-only boundary and both 50-relation business
boundaries passed on `84247e11bbf4143d14bc48fcb9363065e322ee86`
(independent job 157087677485). The follow-up also requires the tenant
provider configuration and automation tables to be empty and observes
the local cron launcher off in the same read-only snapshot. A role
subject to row filtering must error, not report an empty target. No
provider values are inspected. This does not inventory a hosted
provider or scheduler, prove hosted egress, or authorize a deployment.

For isolated application acceptance, configure
`POWERHUB_BLOCK_REAL_SMS=true` before boot. It stops the SMS worker
before a claim or provider request, even if the Vercel preview opt-in
is present and on hosts that lack the Vercel environment marker.
Verify the setting on the actual test server, use no genuine provider
credentials, and enforce test-only outbound routing independently.
This covers real SMS dispatch, not provider connection checks,
WhatsApp callbacks, or deployment authorization.
