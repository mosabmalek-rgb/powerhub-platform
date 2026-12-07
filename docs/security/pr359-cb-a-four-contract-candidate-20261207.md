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
