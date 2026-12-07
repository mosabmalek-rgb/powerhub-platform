# CB-A P2 closure handoff — 2026-12-07

Status: review only, pending implementation and acceptance; no approval.

## Observed contracts on 93e2d96bb95d2da45e36ae3f496314c2d1c0cfe0

- `server/powerhub-unified-messaging.ts` reads prior completed run started_at, then selects completed payments by created_at. A completion after the creation-window advances can therefore be missed if pending rows can transition in place. The base definition in `supabase/migrations/0001_powerhub_core.sql` allows pending/completed/cancelled/refunded and has paid_at and created_at, not completed_at. The reviewed payment creation RPC in `20261025101844_powerhub_payment_idempotency_replay_hardening.sql` inserts payments directly. Exhaustive writer/catalog review is outstanding. Do not infer a production incident or choose paid_at as a completion clock.
- `20261009223234_powerhub_unified_messaging_runtime.sql` defines claim/touch/finish by occurrence and lease; the inspected TypeScript uses separate link creation and notification queue writes. Existing read-back only reconciles within-attempt response loss. It cannot establish atomicity or attempt ownership.

## Required integrated delivery

1. Select an authoritative durable completion event/clock from complete current payment writer and trigger inventory. Define historical backfill and no-send policy explicitly. Compare automatic and scheduled behavior. Require boundary/late-commit tests across sessions, cancellation/refund policy, replay and measured indexed scan cost. No unconditional retrospective send.
2. Define a single database transaction for new message intent, optional invoice link and audit, with durable operation identity and existing historical-message preservation. Review current link lifecycle, actor authorization and tenant/site/invoice relationship; no raw token logs or new broad grants. Test response loss, rollback, existing message, duplicate operation, cross-site rejection, and no orphan link. Do not claim completion by compensating deletion.
3. Define attempt ownership shared by claim, touch, queue and finish, with stale attempts refused, without weakening current lease. Require independent review of exact SQL/caller identities and transaction ordering. Verify concurrent retry and takeover in a disposable database with no provider sends.
4. Validate actual HTTP integration and production-like load, not just mocks. Keep source pins, negative gates and historical rows unchanged until approved. No hosted deployment or migration from this handoff.

## Dependencies

A1 and A3 require the independent subscriber caller review; A4 requires mobile cycle review and integrated browser/Android evidence. A5 requires approved ownership and dependency dispositions. P2 cannot substitute for these approvals. All approvals remain pending.
