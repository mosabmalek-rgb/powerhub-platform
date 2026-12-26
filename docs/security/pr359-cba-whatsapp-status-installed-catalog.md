# WhatsApp status-only caller: installed database attachments

Source scope: `server/messaging-webhooks.ts` at blob `372e982076ea59ae5ffd2cd3e99ba1d07d0bb517` writes only `notification_messages.status`, filtered by tenant, channel, provider message ID, and previous status. This is a table writer, not an RPC.

`scripts/pr359-cba-whatsapp-status-catalog.sql` inventories direct PostgreSQL attachments in one read-only snapshot. It records effective table and column privileges, generic and matching column-specific UPDATE triggers, internal and constraint attachments, statement-level triggers, firing mode, and fingerprints for each trigger definition and function. It separately counts UPDATE rules and foreign keys; neither count proves a lock path. Row data, callbacks, credentials, and function bodies are not returned. Missing columns/roles or partitioned/inherited targets are rejected rather than reported as empty.

Bind the report to the exact Supabase project and observation time separately. Do not infer the deployed receiver or provider subscription from source or catalog metadata. Examine transitive routine calls, rewrite rules, and foreign key edges before reconciling the lock order. This report cannot authorize a callback, retirement, deployment, or release, and it does not close the external caller.

## Staging observation, 26 December 2026 06:08 UTC

In `powerhub-staging-dr`, the service role had effective status UPDATE and predicate SELECT; the anonymous and authenticated roles had no status UPDATE. Ten attached UPDATE triggers were catalogued in origin mode: eight internal constraint triggers and two application triggers. No UPDATE rewrite rule was installed. Eight neighboring FK constraints still need lock-path review where relevant.

The installed application routine fingerprints matched definitions loaded in a disposable database from `0001_powerhub_core.sql` and `20260927112000_powerhub_sms_lease_recovery.sql` at revision `9d1cff4b2602627ef2f7f8d039c1619e5b1b0514`. The first routine sets `updated_at`; the second has only in-row assignments gated to the SMS channel. This narrows the two observed application roots, not the internal FK work, deployed receiver, provider subscription, or global lock order. No hosted writes and no provider traffic occurred.

### Foreign-key scope for the rolled-back witness

The Staging catalog shows seven outbound keys to tenants, sites, subscribers, invoice, template, automation, and the user in `claimed_by`, plus the incoming campaign-recipient key. No key directly names the `status` column. That catalog fact alone does not prove the absence of locking or trigger-induced changes.

The disposable witness now gives the notification five non-null outbound keys (tenant, branch, subscriber, template, claiming user), locks their actual parent tuples one at a time, and verifies an exact-scope status update with all five keys unchanged. A fresh insert with those same keys must block while each holder is present; each writer rolls back. This proves nothing about the still-unexercised invoice/automation or campaign-recipient keys, provider route, or complete lock order.

The seven-parent extension adds a separate, disposable invoice-issued notification with a disabled invoice automation. It references an existing invoice in the same synthetic subscriber and branch, without creating or changing an invoice. An unlocked control insert must succeed and roll back before the two blocking checks. It uses the normal invoice producer validation and checks that neither invoice nor automation changes during the status update. Its two new lock controls require successful status-only updates and lock-timeout failures for fresh inserts while the matching parent tuple is held. The campaign-recipient reverse edge remains outside this witness.

The reverse-edge witness commits a synthetic completed campaign and recipient linked to the manual notification. In the disposable restore, an unlocked notification DELETE must cascade to the recipient and roll back; with the recipient row locked by another transaction, the DELETE must time out, while the exact status-only UPDATE must finish without changing the link. The two scopes are distinct: seven outbound parents and one incoming campaign reference. They do not certify the deployed provider route or the global lock order.
