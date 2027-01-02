# CB-A — historical delta review, 2026-12-09

Scope: independently restored application schema at `1928624956f315c02f1d264a6b1f5aa6fdfd1506`, source package artifact 16329936404 (run 48391555774). All six SHA256 manifest entries verified on downloaded package. Historical 978, candidate 1033, matched 968. The independent restore achieved strict 1033/1033 and SQL 3867/3867; that is NOT historical ownership or dependency closure.

## Complete review frontier (no inferred removal)

| Category | Objects | Functions | Relations | Migration mention | Candidate SQL mention | Runtime mention |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Historical only | 10 | 4 | 6 | 4 | 0 | 1 |
| Candidate only | 65 | 63 | 2 | 54 | 14 | 43 |
| Shared identity, changed metadata | 99 | 49 | 50 | 99 | 14 | 79 |
| Total | 174 | 116 | 58 | 157 | 28 | 123 |

Reference categories overlap. 168 identities have at least one tracked lexical reference; six have none (three functions and three relations, all historical-only). Of the 10 historical-only identities, three have a migration reference but no runtime reference, one has both, and six have neither. The no-reference result is not permission to retire any object. 22 candidate-only and 20 changed identities lack a runtime-source mention; SQL dependencies and indirect/external use remain to be reviewed.

## Invoice share contract: static lineage established

The historical-only eight-argument invoice-share creation identity and the candidate seven-argument identity must not be conflated by name matching. The candidate package contains exactly one seven-argument function definition with named parameters p_tenant_id, p_site_id, p_user_id, p_invoice_id, p_token_hash, p_token_preview, p_expires_at, returning TABLE(share_link_id bigint). The original migration 0040_powerhub_invoice_share_links.sql declares the same seven arguments. At review revision `bcb614fe0d5145d4ecd473033ed20bccc1b37849`, server/powerhub.ts:3426-3447 supplies the seven matching named arguments in invoices.createShareLink. The positional calls in 20261011140000_powerhub_invoice_bulk_send_safety.sql:110 and 20261020123000_powerhub_unify_invoice_issued_automation.sql:248 also supply seven arguments. This establishes compatibility of the reviewed current source call shapes with the extracted signature, not runtime acceptance, historical provenance for the eighth argument, complete caller closure, or permission to drop the historical overload. No new grants, function changes, or data mutations.

## Acceptance boundary

All 174 entries remain subject to ownership/dependency disposition. Historical-only entries must be explicitly reconciled; candidate-only entries require provenance; changed entries require functional intent and dependency review. The original unmodified replay remains red. The corrected candidate execution and strict independent restore are separate evidence. No source pin, approval flag, hosted write, or deployment change.

## Verified historical and current observations — 2026-12-10

At `dc00bb9cfbf8a41473d07289e1eecf2a7b87118c`, [historical composition job 148958813909](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48490161474/job/148958813909) produced the owner observation counts 174 total, 99 retained owner and extension, 65 candidate owners with source references, 10 historical absences, and 164 current direct-dependency observations. The archived dependency binding covered 109 roots, including the 10 absent identities and three identity-owned table/sequence pairs. Candidate artifact 16375640061 was downloaded and all SHA256SUMS entries verified. [Independent restore job 148964193400](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48490161474/job/148964193400) passed strict restore and the 49-relation empty boundary. Original replay remains failed. The historic root and current direct-dependency scopes are not interchangeable.

The next fixture exercises the current seven-argument invoice-share contract with named arguments after the already reconciled invoice/payment/GL source chain, requiring exactly one link and audit record and unchanged financial sources. This is proposed runtime evidence pending CI; it does not authorize retirement of the historical overload or prove complete caller closure. The three absent table/sequence pairs remain protected from removal decisions; absence of a tracked reference is insufficient. No hosted writes, release approval, or historical migration edits.

## 2026-12-10 — explicit historical disposition register

Verified candidate revision `6a8507b82b5cc344bb2a4722037e960a93f63de8`: composition job 148966365054 reports DIRECT_INVOICE_SHARE_CURRENT_CONTRACT_PASS; independent restore job 148971512879 reports strict parity and the 49-relation empty boundary. Candidate artifact 16375587803: all six SHA256SUMS entries verified, and all ten absent identities enumerated. The archived R0 table/constraint/index inventory binds three absent table groups: emergency_requests (7 constraints, 1 index), sms_dispatch_queue (7 constraints, 1 index), tweet_sms_report_snapshots (2 constraints, 1 index); each has a recorded identity-owned sequence. The four absent routine identities have archived definition digests but not source bodies in that snapshot. The current seven-argument invoice-share contract is locally exercised; the historical eight-argument overload remains unresolved. The new register attaches these observations to candidate comparison output and explicitly keeps all ten historical identities protected pending canonical source, data and dependency decisions. Unknown future absences are reported as unclassified, never auto-retired. No actual retirement, hosted change or approval.
