# CB-A shared dependency frontier, 23 December

Reviewed from [independent restore artifact 17697687028](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/51414814062/artifacts/17697687028), revision `4d7dcd3504efe4a69ce174d9fca2c97e18c13fd2`. These are the nine changed roots classified as shared dependency candidates in `a5-disposition.json`, not approved ownership or retirement. A changed frontier is broader: 338 candidate app roots, nine candidate shared roots, and ten protected historical identities.

| Exact root | Observed dependency | Disposition |
| --- | --- | --- |
| `private.chat_broadcast_message_event()` | Realtime lexical reference | Retain; validate provider parity separately. |
| `private.chat_broadcast_notification_event()` | Realtime lexical reference | Retain; candidate behavior is not hosted trigger parity. |
| `private.chat_broadcast_receipt_event()` | Realtime lexical reference | Retain; candidate behavior is not hosted trigger parity. |
| `powerhub_cba_reserve_offline_reading_device(uuid,uuid,timestamp with time zone,timestamp with time zone)` | Cron lexical reference | Keep candidate execution bounded to its existing scope; no evidence of hosted scheduler parity. |
| `powerhub_financial_gl_post_inter_site_source(bigint,bigint,bigint,bigint)` | Extensions lexical reference | Exact restored posting and replay passed; retain the extension dependency without changing its owner. |
| `powerhub_staging_bootstrap_first_platform_admin()` | Auth lexical reference | Staging-only; not part of the production identity transfer or knowledge seed. |
| `public.account_transactions#r` | Installed index depends on `extensions.gin_trgm_ops USING gin` | Keep the index and managed operator class; catalog evidence only for the edge. |
| `public.staff_password_reset_intents#r` | Installed FK depends on `auth.users.id` and `auth.users_pkey` | Retain the Auth FK; no hosted lifecycle or deletion accepted. |
| `public.users#r` | Installed FK to Auth identity and policy references `auth.uid()` | Retain the FK and identity policy; no hosted identity transfer accepted. |

Lexical references are leads, not resolved execution edges. The restored Auth-bound knowledge author is a disposable identity; it neither transfers a historical identity nor authorizes selecting a production author. The observed relationships do not supersede the hold on protected historical objects, do not certify the remaining application ownership frontier, and do not authorize a release.
