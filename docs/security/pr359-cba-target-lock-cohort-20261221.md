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

Compare a restored pipe-delimited artifact with a hosted query result
exported as a plain JSON array:

```sh
node scripts/pr359-cba-compare-lock-cohort.mjs restored-lock-cohort.txt staging-probe.json
```

Keep the restore as the reference. `reference_only` is absent from the
target; `target_only` is an extra signature. A changed signature may
appear as one of each. The comparator rejects incomplete reports and
never confers runtime or hosted approval.

## Exact restored candidate against both targets

Reference: `8783005604b28f36e21ee40e09583f1d8ff7f4a8`,
[independent restore job](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/50881145711/job/157056611888).
Hosted reports were read-only. “Different” means different definition
bytes, not necessarily different lock behavior.

| Routine | Staging vs. restore | Production vs. restore |
| --- | --- | --- |
| `powerhub_approve_payroll` | Identical | Different |
| `powerhub_financial_accrual_guard_d4_sources` | Identical | Absent |
| `powerhub_financial_accrual_guard_source_write` | Identical | Absent |
| `powerhub_guard_locked_financial_settlement` | Different | Different |
| `powerhub_inventory_correct_stock_movement` | Identical | Identical |
| `powerhub_inventory_post_stocktake` | Different | Different |
| `powerhub_inventory_purchase_auto_receive` | Different | Absent |
| `powerhub_inventory_receive_purchase` | Different | Different |
| `powerhub_inventory_record_fuel_fill` | Different | Different |
| `powerhub_pay_payroll` | Different | Different |

The same restore passed real payroll historical/current month ordering,
settlement namespace isolation, stocktake/transfer in both start
orders, receipt modes across branches, and fuel/maintenance with
different stock keys. Those are scoped witnesses, not evidence for
unreviewed writer combinations or a deployed target.
