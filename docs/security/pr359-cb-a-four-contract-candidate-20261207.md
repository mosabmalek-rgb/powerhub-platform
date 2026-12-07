# CB-A four-contract candidate — 2026-12-07

Status: **unactivated, unreviewed, new-head test evidence required**.

Parent 65f34b90567861359e66d3108b700f4f63f79ead: all six workflows succeeded (CI 47828799961, PostgreSQL 47828800012, Docker Shadow 47828799963, Security 47828799979, Admin Guard 47828799966, B5 47828799939). CI job 146661931288 emitted 407 files / 3069 lexical locations on synthetic merge commit f33c97cbaa904aa2cca488af810d78c27b04f848. These are candidate references, not verified writers.

| Work packet | Implementation in this candidate | Remaining integration |
| --- | --- | --- |
| A1 | Shared read-side quota projection of the existing disposable writer resolver; assertions at inherited limit, archive, disabled/unlimited, compound replay | Runtime owner summary, reports, alert and admission caller revisions; zero versus unlimited payload agreement, replay before admission, reviewed SQL |
| A2.1 | Transactional first-completion event on a minimal payment fixture; no historical backfill; durable per-automation unqueued selection instead of timestamp or max-ID acknowledgement | Complete 407-file inventory disposition, real catalog/trigger/writer integration, activation and automation-specific eligibility policy, refund/recompletion semantics, multi-session late commit and indexed scale |
| A2.2 | In one SQL transaction call repository share-link/audit RPC and insert real fixture queue row; rollback on queue constraint failure; replay and unallocated payment checks | Real render dependencies, raw-link custody, stable operation intent validation, existing historical row compatibility, actual queue RPC and caller review |
| A2.3 | Candidate scoped claim/touch/queue/finish attempt generation, same-occurrence takeover, stale attempt denial, terminal completion | Production run-table compatibility, all statuses, existing lease and different-occurrence policy, multi-session acceptance, real scheduler caller integration |

The messaging candidate uses temporary payment/run/journal relations and the existing disposable invoice automation fixture; its queue and invoice-link RPC are repository code, not a full live schema. It tests sequential ownership transitions, not concurrent sessions. A1 uses existing disposable multi-writer definitions. No candidate migration is installed, no live API changes, no historical sends, no source pins changed. No independent acceptance, no hosted mutation, no merge. All existing approval flags remain FALSE. Candidate markers must be read from actual CI before any PASS claim.

## Pre-link compatibility review

The historical 0040 link RPC calls pg_advisory_xact_lock(bigint,bigint), which is not a standard PostgreSQL overload. The disposable fixture explicitly requires reproduction of the undefined-function error without persistent link or audit effects, then replaces the single exact source anchor in its transaction with a namespaced bigint hash key. New marker PR359_SHARE_LINK_LOCK_SIGNATURE_CANDIDATE_PASS required. This is a candidate lock choice only: no historical migration edit, hosted DDL, global lock-order approval or claim that the original RPC was accepted unchanged. Current live function definition and all competing lock users require independent review before promotion.


## 2026-12-07 — Verified four-contract candidate; multi-session composition

Head 5db8f41c4af6560c4efe722b664383041aeb7eb2: all six workflows succeeded (CI 47833356183, PostgreSQL 47833356321/job 146677735239, Docker Shadow 47833356134, Security 47833356439, Admin Guard 47833356244, B5 47833355995). Direct PostgreSQL logs emitted PR359_SHARE_LINK_LOCK_SIGNATURE_CANDIDATE_PASS, PR359_PAYMENT_COMPLETION_JOURNAL_CANDIDATE_PASS, PR359_PAYMENT_ATOMIC_LINK_QUEUE_CANDIDATE_PASS, PR359_PRODUCER_ATTEMPT_FENCING_CANDIDATE_PASS, PR359_SUBSCRIBER_WRITER_SUMMARY_PARITY_CANDIDATE_PASS and the rollback marker; runtime approval explicitly FALSE. Android a5a11a5a792cff0a726141d18e1a74e3919f4919 CI 47821703432 succeeded; no independent approvals. New candidate reuses the exact isolated messaging definitions in a separate disposable cloned database for multi-session late completion commit, completion rollback, concurrent queue replay and competing claim/takeover. No runtime caller, release migration, provider, hosted changes, source-pin changes or approval changes. New-head CI and markers required. This is still not real payment-writer integration, all-status lease compatibility, independent lock review or HTTPS acceptance. NO-GO unchanged.
