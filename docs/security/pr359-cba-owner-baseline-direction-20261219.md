# CB-A owner decisions — 2026-12-19

At 19:35 Gaza time the owner directed: “حسنا بالتوازي أغلق ما تبقى واعتمد كل ما يريد اعتماد”. This records the business direction separately from engineering acceptance and deployment authorization.

- **Baseline direction:** proceed with the repaired, independently restored clean candidate as the intended baseline, subject to same-revision technical acceptance. Retain the unchanged historical replay as a failing negative control; no waiver of historical evidence.
- **Clean-start reference content:** proceed with the reviewed 150 reference rows (11 relations) and 27 knowledge articles for the clean candidate. Reference SQL SHA-256: d3734e8afca2c352fc92da51c5c254cbe1dc4caa381833f96c231828b9926fe3. Knowledge SQL SHA-256: 050627a7c378af0c8938a1e9ae86c4df2ebe90fe32fc4e7c76ba85c05ede52af. This is approval of reference content, not identity transfer, production insertion, current balances, or enabling dormant services. The bootstrap still requires an authorized author at application.
- **Deposit policy remains approved:** refundable liability, not revenue; Excel-import amounts remain statistical only. No copying trial balances or creating starting balances from test rows.
- **Ownership and operation:** retain protected history and shared objects until responsibilities and dependencies are technically verified. This decision does not prove external caller closure, global lock order, hosted browser readiness, delivery readiness, operational accounting, or post-install cutover. No schema or record retirement, published deployment, or provider dispatch follows from this record.

The unified technical check continues to use one exact integration revision. This record does not change any final operational flag; CB-B remains behind CB-A.

## Retained Realtime dependency observation

Read-only comparison of independent candidate package 17262601825 (`candidate-catalog.json`, revision `dddbdf5`) and the November 19 [staging](pr359-r0-staging-functions-20261119.json) and [production](pr359-r0-production-functions-20261119.json) function inventories: `private.chat_broadcast_message_event()`, `private.chat_broadcast_notification_event()`, and `private.chat_broadcast_receipt_event()` all retain owner `postgres` and the same recorded ACL. Each definition has three distinct hashes across the observations. The candidate definitions match the versioned September 16 migration. These dated observations establish source drift, not current hosted behavior or authority to transfer ownership. Retain all three as shared Realtime dependencies; do not replace or retire them based on the candidate hashes.

## Scope decision, 2026-12-22 at 23:18 Gaza

The owner directed us to skip operational verification in a matching environment and finish the remaining work. The CB-A engineering batch therefore does not wait for a matching hosted test environment. Record that operational verification as **owner-deferred, not run**. That is not evidence of parity, elapsed 48-hour offline acceptance, or authorization to release, modify hosted data, send provider messages, or relax safeguards.

The [same-revision independent restore](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/51163777825/job/158019029581) separately proved that a mounted field browser kept an offline draft after it did not receive a committed response, retried the same operation, and acknowledged exactly one pending-review reading with no invoice. This was a disposable test, not an elapsed 48-hour run. Preserve this distinction in the unified evidence. The scope decision does not waive proof of remaining isolated lock and caller boundaries or certify any other open gate.
