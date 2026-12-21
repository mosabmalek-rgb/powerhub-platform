# CB-A: target lock catalog comparison (2026-12-21)

The same read-only catalog query was run on Staging and Production. It
reads definitions and trigger metadata, not application records, and
does not execute writers or take test locks. The scope is 14 finance,
payroll and stock relations and 10 named lock-relevant routines.

| Catalog facts | Staging | Production |
| --- | ---: | ---: |
| Present scoped relations | 14 | 12 |
| Present routine signatures | 10 | 7 |
| Non-internal trigger definitions | 39 | 5 |
| Outgoing FK constraints (including their RI trigger properties) | 82 | 75 |

Production lacked both GL relations and these routine names:
`powerhub_financial_accrual_guard_d4_sources`,
`powerhub_financial_accrual_guard_source_write`, and
`powerhub_inventory_purchase_auto_receive`. Staging had every named
input. The definition fingerprints also differ across targets in every
observed category. Neither target inherits the candidate's lock evidence.

The next independent restore runs exactly
`scripts/pr359-cba-target-lock-cohort.sql` against the imported candidate.
It retains the query and result in the SHA-256-checked baseline artifact,
as `lock-cohort-probe.sql` and `restored-lock-cohort.txt`. Compare each
kind's complete fingerprint and count. Internal FK trigger names are
not hashed because their generated suffixes are not portable; handler,
owning relation, operation type, enabled state and deferral are hashed.
The comparison neither proves runtime order nor authorizes any hosted
installation. Test actual blocking identities and scoped keys on the
same candidate before any acceptance decision.

## Signature-level read-only follow-up

The probe also emits a sorted `routine_detail` row with one SHA-256
definition digest per complete function signature; no function body is
exported. Its count and aggregate digest must match the `routine`
summary in the independent restore artifact.

The exact revised probe returned the same summary fingerprints as
before on both hosted targets. Of the seven signatures installed on
both targets, three definitions match (stock correction, stocktake,
manual purchase receipt), and four differ (payroll approval, payroll
payment, fuel fill, locked-settlement guard). The three signatures
missing from Production remain missing. These are definition-level
differences, not a ruling on runtime lock order, and not a substitute
for comparing the candidate artifact to each target.
