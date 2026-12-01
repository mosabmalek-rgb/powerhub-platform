# CB-A payment visibility reconciliation

Status: open. These findings do not authorize a hosted migration or count as acceptance.

The server calls `powerhub_update_company_account_payment_visibility(bigint,bigint,bigint,bigint,boolean)` in `server/powerhub.ts` after checking `manageExpenses`. When the capability argument is supplied, `requireSupabaseSiteRole` does not restrict the user to the listed `owner` and `manager` roles. The effective capability may come from a custom role or individual grant; platform admin is admitted separately.

The RPC already exists in `supabase/migrations/20261006153000_powerhub_subaccount_archive_and_payment_rpc_reconciliation.sql` and the R0 Production catalog, but the R0 Staging catalog records it absent. The historical RPC permits only an owner membership or manager staff profile. It cannot be installed unchanged as a fix for Staging: it would reject authorized custom capability holders and platform admins, while it lacks several current account, membership, suspension and policy checks.

The flag belongs to `company_accounts`, so changing it changes all linked branches. A candidate rule is tenant owner with effective entitlement, or a staff user with effective `manageExpenses` on **every** linked branch. A staff member with access to only one branch must be denied. This rule is a candidate, pending product acceptance and a test against actual effective access. An account with no linked branches needs an explicit policy as well.

The later `powerhub_payment_documentation_access` resolver checks the global feature, subscription package, admin control and owner preference; enabling visibility must use its current result. The account UPDATE trigger in `20261105102000_powerhub_account_transaction_tenant_recent_index.sql` already publishes the Delta projection including `allow_payment_documentation`; do not publish a duplicate change. A no-op must avoid UPDATE, audit and Delta output.

The service-role RPC receives a user ID rather than a caller JWT. `private.powerhub_has_site_capability` reads caller identity from JWT and cannot be used with a claimed user ID. The isolated candidate needs a caller-ID-aware helper matching the B5.20 snapshot logic, with active user/site/tenant, unexpired membership and subscription, current profile and suspension, explicit/custom/default permissions, member/staff overrides and platform role denies. Recheck under the mutation lock so a prior HTTP precheck is not the only authority.

Acceptance matrix: owner; platform admin; manager and custom role with all linked branches; one-branch grant on shared account; individual allow and deny; expired membership; suspended profile; inactive user/site/account; feature and subscription disable; cross-tenant or unlinked account; no-op; concurrent opposite updates; exact audit and one Delta change on a real update. Restore the original definition, ACL and configuration after isolated tests. No release SQL or hosted writes are included here.
