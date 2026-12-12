# CB-A restored-catalog prerequisite census — 2026-12-08

Read-only, non-authorizing. Candidate checkpoint 9dd80591e05167a15337475723412d85dc16c0cd. Runs 47879180890 and 47879181094 succeeded. Job 146838961267 emitted PR359_CBA_ACTUAL_DRAFT_CONCURRENT_QUEUE_REPLAY_PASS, PR359_CBA_ACTUAL_DRAFT_PAYMENT_COMMIT_ROLLBACK_PASS, PR359_CBA_ACTUAL_DRAFT_TWO_SESSION_CLAIM_PASS and PR359_CBA_HISTORICAL_LIFECYCLE_A1_FIXTURE_PASS. Historical replay 47879180875/job 146838959874 still fails at 0005, SQLSTATE 42883, before composition.

The exact query in supabase/tests/pr359_cba_writer_catalog_preflight.sql was executed against the catalog of the identified powerhub-staging-dr project using SELECT only on 2026-12-08. It returned six rows: plain, offline, opening, deposit and bulk present with the expected lexical marker; lifecycle absent. Deposit also contains textual references to plain and offline writers. No table data was read, no routine executed and no hosted write was performed. These observations are not a complete call graph, exact anchor/ACL parity or runtime acceptance.

The existing draft already fails on the absent lifecycle prerequisite. Historical lifecycle source is pinned by scripts/pr359-cba-lifecycle-fixture-check.mjs to migration blob e41dd91c9eb76d49fb9834b57b2733ee96fc7cf8; its synthetic fixture passed. Do not recreate a privileged writer on a hosted target or infer an approved recovery from that result. Restore only through existing reviewed environment controls; inspect the complete prerequisite census on the local clone before candidate installation. The protected restore workflow is unchanged. Any recovery of missing objects needs an independently reviewed source, ownership and permission decision.

FULL_SCHEMA_ACCEPTANCE=FALSE
FULL_CALLER_CLOSURE_APPROVED=FALSE
CB_A_FINAL_APPROVED=FALSE
