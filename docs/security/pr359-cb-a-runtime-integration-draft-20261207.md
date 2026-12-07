# CB-A executable integration draft (A1/A2.1), 2026-12-07

**Unlinked, untested, not approved. Do not merge, deploy, or apply this SQL to hosted environments.**

Parent: `30c7602e83a29b5de1002665d99f2af4aac5f63b`. Repository-only schema basis, not current deployed catalog evidence.

- A1: real-table SQL resolver and summary contract with nullable quota/remaining, reusing the same candidate entitlement semantics. This is only the read-side SQL; actual writer, admin, owner and UI integration is still required, as are source and lock approvals.
- A2.1: executable draft against `public.payments` and `public.powerhub_message_automations` plus the actual payment scheduler page caller. Journal capture occurs inside the payment transaction, without a historical backfill. A2.2 atomic link/queue and A2.3 attempt fencing are **not** implemented in this draft. Do not activate this caller independently.
- Provisional choice: record eligible automations at first completion, including scheduled ones. Re-enable of an originally eligible automation can resume its backlog; new automations do not inherit backlog. Cancel/refund excludes fresh discovery while status is not completed; first-event identity is retained on recompletion. These choices need product and independent review, including concurrent automation state changes, payment deletes/reuse, scope immutability and historical pending-event drain at cutover.
- The page excludes messages already associated with another occurrence and retains same-occurrence persisted messages for the existing accounting path. Verify malformed/mismatched historical operations cannot be hidden by this filtering before approval. No approval flag or source pin changes.
- Full production schema disposable execution, role/trigger inventory, query plan/index measurement, updated scheduler mocks, actual concurrent integration tests and HTTPS acceptance are outstanding. The script is outside the release migration directory; conversion to an approved forward migration requires reviewed DDL and ACL/RLS. No fallback to created_at is intentionally proposed.
