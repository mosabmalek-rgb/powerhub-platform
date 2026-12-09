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
