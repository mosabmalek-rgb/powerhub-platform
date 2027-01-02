# CB-A / A1 — scoped accounting technical acceptance, 2026-12-18

**Decision:** PASS — refundable subscriber deposits and source-backed corrections, on the independently restored disposable candidate at the tested revision below. This closes the technical mapping verification, not professional certification, hosted deployment, or CB-A final acceptance.

## Immutable evidence

- Tested revision: `dc917e2952223c17417a4bad2db645bff05522d5`.
- Independent restore: [run 50250125325, job 154989297894](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/50250125325/job/154989297894), success (the separate unmodified historical replay remains failed).
- [Verified candidate artifact 17206752310](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/50250125325/artifacts/17206752310); downloaded SHA-256 matches GitHub's artifact digest: `658f630625747ea17f3a1c792d742fafac01319ddaa0ffa6fe3465ef7d0088b9`.
- All 34 package manifest hashes and all 18 acceptance evidence hashes independently checked.
- `clean-build-acceptance.json`: `82b17c986b6ec2e0a762e696a88782206e97bd2060422efc356ea6d8cd167459`.
- `local-accounting-document-closure.json`: `dfd93b876791a0b8e19455c5c3edf298fd4b6235eb1bb73f6ddf6574fb9c7eb3`.
- `local-financial-evidence.json`: `5d0f9abf39a9290243d89a097c6c945a2ab485a490ff356ae21d8343c3230932`.
- [Candidate isolated checks, 16/16](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/50250125231) and [broader caller regressions, 6/6](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/50250125181), successful at the tested revision.
- Exact mapping under review: [pr359-cba-refundable-deposit-accounting-mapping-20261218.md](pr359-cba-refundable-deposit-accounting-mapping-20261218.md), SHA-256 `ab4cdae3fd0a2152927c35d9553dac4e0685263e402a48a6fcbeab4925c84c0c`.

## Accepted technical evidence

| Control | Result |
| --- | --- |
| Receipt compensations, refund recoveries, application reversals | 3 + 3 + 3 |
| Distinct original and outcome journals | 9 + 9 |
| Matched source documents and maker/checker audit records | 27 and 9 |
| Subscriber liability vs receipt lots vs GL at consecutive Gaza period cutoffs | 2 cutoffs; 0 differences; 0 unbound liability lines |
| Document mismatches and orphan journals | 0 / 0 |
| Source fingerprints, chart class, normal balance | verified |
| Application DML during audit | 0; source-lock transaction rolled back |
| Mixed-family concurrency, cross-period cash correction, settlement source race | passed |
| Stale approval, locked period/source writes, exact replay | denied / denied / verified |
| Test balances (ILS, not business data) | cash 181; electronic 42; receivables 240; deposit liability 223; deposit liability difference 0 |
| Operating collections from correction fixture | 0 |
| Positive unapplied-credit control | 75 |
| Settlement variance | -1, documented and reviewed; not concealed or used to adjust the GL |

## Decision boundaries and remaining policy custody

- `technicalMappingAcceptance.technicalTestsPassed = true` (tested artifact).
- `accountingMappingApproved = false`; `accountingCertification = NOT_CERTIFIED`; `operationalCutoverApproved = false`; `releaseAuthorized = false`.
- Approval of the exact policy by the authorized accounting policy holder is a business decision, not another synthetic test. Record the approver's identity, authority, explicit decision, date, exact policy hash, and opening/recognition evidence before changing a policy approval flag. Do not infer approval or professional credentials from an engineering instruction.
- No hosted correction route is enabled. The local-only execution guard, maker/checker and RLS remain intact. Actual opening balances, supplier/stock/payroll/service recognition/tax policy and entity-wide financial statements are not covered by this scoped acceptance.
- This is a dated evidence record, not a perpetual attestation for later commits. Before operational cutover require same-revision clean candidate evidence and the remaining CB-A gates; no release can follow from this record alone.
