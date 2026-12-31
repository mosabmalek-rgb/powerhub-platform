#!/usr/bin/env bash
# Actual isolated peer only. No provider calls or held grants are issued.
cba_combined_lane_real_race() (
 set -euo pipefail
 [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 && "$repaired_sha" =~ ^[a-f0-9]{64}$ && "$GITHUB_SHA" =~ ^[a-f0-9]{40}$ ]]
 [[ "$(sql -qAt -c "SELECT current_database()='pr359_cba_repaired_package_peer' AND current_user='postgres' AND session_user=current_user AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery() AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle' AND EXISTS(SELECT FROM cba_combined_admission_probe.target WHERE singleton AND project_ref=repeat('c',20) AND epoch=2 AND revision='$GITHUB_SHA' AND repaired_sha='$repaired_sha' AND database_oid=(SELECT oid FROM pg_database WHERE datname=current_database())) AND (SELECT count(*)=3 FROM cba_combined_admission_probe.decision WHERE NOT approved) AND NOT EXISTS(SELECT FROM public.notification_messages) AND NOT EXISTS(SELECT FROM powerhub_private.cba_offline_reading_device_fences);" </dev/null)" == t ]]
 local work reader= revoker= lane attempt stale denied before after state_sql blocked i
 work=$(mktemp -d)
 cleanup(){ local rc=$?; trap - EXIT; exec 8>&- ||:; [[ -z "$reader" ]]||{ kill "$reader" 2>/dev/null||:;wait "$reader" 2>/dev/null||:; }; [[ -z "$revoker" ]]||{ kill "$revoker" 2>/dev/null||:;wait "$revoker" 2>/dev/null||:; }; rm -rf -- "$work"; exit "$rc"; }
 trap cleanup EXIT
 sql -qAt <<'SQL'
BEGIN;
INSERT INTO auth.users(id,email,aud,role) VALUES('cba00000-0000-4000-8000-000000000104','cba-combined-offline@example.invalid','authenticated','authenticated');
INSERT INTO public.powerhub_user_device_locks(user_id,device_id,locked_until,last_seen_at)
VALUES('cba00000-0000-4000-8000-000000000104','cba00000-0000-4000-8000-000000000105',transaction_timestamp()+interval '1 hour',transaction_timestamp());
COMMIT;
SQL
 local online; online=$(sql -qAt -c "SELECT to_jsonb(d) FROM public.powerhub_user_device_locks d WHERE user_id='cba00000-0000-4000-8000-000000000104'" </dev/null); [[ -n "$online" ]]
 approve(){ sql -qAt -c "BEGIN; SELECT 1 FROM cba_combined_admission_probe.target WHERE singleton FOR SHARE; UPDATE cba_combined_admission_probe.decision d SET approved=true,repaired_sha=t.repaired_sha FROM cba_combined_admission_probe.target t WHERE d.lane='$lane' AND t.singleton; COMMIT;" </dev/null >/dev/null; }
 revoke(){ sql -qAt -c "BEGIN; SELECT 1 FROM cba_combined_admission_probe.target WHERE singleton FOR SHARE; UPDATE cba_combined_admission_probe.decision SET approved=false WHERE lane='$lane'; COMMIT;" </dev/null >/dev/null; }
 snapshot(){ sql -qAt -c "$state_sql" </dev/null; }
 wait_log(){ local wanted=$1 j; for((j=0;j<150;j++));do grep -Fxq "$wanted" "$work/$lane/reader"&&return 0; kill -0 "$reader" 2>/dev/null||break;sleep .1;done;cat "$work/$lane/reader" >&2;return 1; }
 for lane in offline queue; do
  mkdir "$work/$lane"; mkfifo "$work/$lane/input"
  if [[ "$lane" == offline ]];then
   attempt="SELECT reserved_until=transaction_timestamp()+interval '48 hours' FROM public.powerhub_cba_reserve_offline_reading_device('cba00000-0000-4000-8000-000000000104','cba00000-0000-4000-8000-000000000105',transaction_timestamp(),transaction_timestamp()+interval '48 hours')"
   stale="PERFORM public.powerhub_cba_reserve_offline_reading_device('cba00000-0000-4000-8000-000000000104','cba00000-0000-4000-8000-000000000105',transaction_timestamp(),transaction_timestamp()+interval '48 hours')"
   denied="$stale"
   state_sql="SELECT to_jsonb(f) FROM powerhub_private.cba_offline_reading_device_fences f WHERE user_id='cba00000-0000-4000-8000-000000000104'"
  else
   attempt="INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient) SELECT id,'sms','manual','+970599000095' FROM public.tenants WHERE slug='cba-finance-activation-peer' RETURNING status='pending' AND attempts=0"
   stale="UPDATE public.notification_messages SET status='delivered' WHERE recipient='+970599000095' AND event_type='manual'"
   denied="INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient) SELECT id,'sms','manual','+970599000096' FROM public.tenants WHERE slug='cba-finance-activation-peer'"
   state_sql="SELECT to_jsonb(m) FROM public.notification_messages m WHERE recipient='+970599000095' AND event_type='manual'"
  fi
  # Owner commit does not suffice if the package digest is wrong.
  sql -qAt -c "BEGIN; SELECT 1 FROM cba_combined_admission_probe.target WHERE singleton FOR SHARE; UPDATE cba_combined_admission_probe.decision SET approved=true,repaired_sha=CASE WHEN repaired_sha=repeat('e',64) THEN repeat('d',64) ELSE repeat('e',64) END WHERE lane='$lane'; COMMIT;" </dev/null >/dev/null
  [[ "$(sql -qAt -c "SET ROLE service_role; SELECT NOT cba_combined_admission_probe.admits_locked('$lane');" </dev/null)" == t ]]
  sql -qAt <<SQL
BEGIN;SET LOCAL ROLE service_role;
DO \$denied\$ BEGIN $denied;RAISE EXCEPTION 'CB_A_WRONG_PACKAGE_ACCEPTED';EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'CB_A_COMBINED_LANE_NOT_APPROVED' THEN RAISE;END IF;END \$denied\$;ROLLBACK;
SQL
  approve
  [[ "$(sql -qAt -c "SET ROLE service_role; SELECT cba_combined_admission_probe.admits_locked('$lane') AND NOT cba_combined_admission_probe.admits('finance') AND NOT cba_combined_admission_probe.admits(CASE WHEN '$lane'='offline' THEN 'queue' ELSE 'offline' END);" </dev/null)" == t ]]
  exec 8<>"$work/$lane/input"
  (exec 8>&-;sql -qAt <"$work/$lane/input" >"$work/$lane/reader" 2>&1)& reader=$!
  cat >&8 <<SQL
SET application_name='cba-combined-$lane-reader';SET idle_in_transaction_session_timeout='20s';SET idle_session_timeout='20s';SET statement_timeout='15s';
BEGIN;SET LOCAL ROLE service_role;
$attempt;
SELECT 'operation_locked';
SQL
  wait_log operation_locked;grep -Fxq t "$work/$lane/reader"
  (exec 8>&-;sql -qAt >"$work/$lane/revoker" 2>&1 <<SQL
SET application_name='cba-combined-$lane-revoker';SET statement_timeout='15s';
BEGIN;SELECT 1 FROM cba_combined_admission_probe.target WHERE singleton FOR SHARE;
UPDATE cba_combined_admission_probe.decision SET approved=false WHERE lane='$lane';COMMIT;
SQL
  )& revoker=$!
  blocked=f;for((i=0;i<100;i++));do blocked=$(sql -qAt -c "SELECT EXISTS(SELECT FROM pg_stat_activity r CROSS JOIN pg_stat_activity h WHERE r.application_name='cba-combined-$lane-revoker' AND h.application_name='cba-combined-$lane-reader' AND h.pid=ANY(pg_blocking_pids(r.pid)));" </dev/null);[[ "$blocked" != t ]]||break;sleep .1;done;[[ "$blocked" == t ]]
  printf '%s\n' 'COMMIT;' >&8;wait "$revoker";revoker=
  before=$(snapshot);[[ -n "$before" ]]
  approve
  cat >&8 <<SQL
BEGIN ISOLATION LEVEL REPEATABLE READ;SELECT CASE WHEN approved THEN 'snapshot_approved_true' ELSE 'snapshot_approved_false' END FROM cba_combined_admission_probe.decision WHERE lane='$lane';SELECT 'stale_snapshot_taken';
SQL
  wait_log stale_snapshot_taken;grep -Fxq snapshot_approved_true "$work/$lane/reader"
  revoke
  cat >&8 <<SQL
SET LOCAL ROLE service_role;
DO \$stale\$ BEGIN $stale; RAISE EXCEPTION 'CB_A_STALE_COMBINED_LANE_ACCEPTED'; EXCEPTION WHEN serialization_failure THEN NULL; END \$stale\$;
COMMIT; SELECT 'stale_failed_closed';
\q
SQL
  wait "$reader";reader=;exec 8>&-;grep -Fxq stale_failed_closed "$work/$lane/reader"
  sql -qAt <<SQL
BEGIN;SET LOCAL ROLE service_role;
DO \$denied\$ BEGIN $stale; RAISE EXCEPTION 'CB_A_REVOKED_COMBINED_LANE_ACCEPTED'; EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'CB_A_COMBINED_LANE_NOT_APPROVED' THEN RAISE; END IF; END \$denied\$;
ROLLBACK;
SQL
  after=$(snapshot);[[ "$before" == "$after" ]]
 done
 [[ "$(sql -qAt -c "SELECT to_jsonb(d) FROM public.powerhub_user_device_locks d WHERE user_id='cba00000-0000-4000-8000-000000000104'" </dev/null)" == "$online" ]]
 [[ "$(sql -qAt -c "SELECT (SELECT count(*)=3 FROM cba_combined_admission_probe.decision WHERE NOT approved) AND (SELECT count(*)=1 AND bool_and(provider_message_id IS NULL AND provider_request_started_at IS NULL AND status='pending' AND attempts=0) FROM public.notification_messages) AND (SELECT count(*)=1 FROM powerhub_private.cba_offline_reading_device_fences);" </dev/null)" == t ]]
 echo 'PR359_CBA_COMBINED_REAL_LANE_RACE_PASS offline_queue=true revocation_serialized=true stale_failed_closed=true existing_rows_unchanged=true no_provider_attempt=true finance_readonly_previous_proof=true global_order=false hosted=false'
)

# Same committed registry, actual finance refund. The prior 27.50 read-only
# witness and both other lanes remain unchanged; never a provider operation.
cba_combined_finance_refund_race() (
 set -euo pipefail
 [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 && "$repaired_sha" =~ ^[a-f0-9]{64}$ && "$GITHUB_SHA" =~ ^[a-f0-9]{40}$ ]]
 [[ "$(sql -qAt -c "SELECT current_database()='pr359_cba_repaired_package_peer' AND current_user='postgres' AND session_user=current_user AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery() AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle' AND EXISTS(SELECT FROM cba_combined_admission_probe.target WHERE singleton AND project_ref=repeat('c',20) AND epoch=2 AND revision='$GITHUB_SHA' AND repaired_sha='$repaired_sha' AND database_oid=(SELECT oid FROM pg_database WHERE datname=current_database())) AND (SELECT count(*)=3 FROM cba_combined_admission_probe.decision WHERE NOT approved);" </dev/null)" == t ]]
 local work reader= revoker= setup tenant site actor subscriber account call snapshot_sql before after blocked i
 work=$(mktemp -d)
 cleanup(){ local rc=$?;trap - EXIT;exec 8>&-||:;[[ -z "$reader" ]]||{ kill "$reader" 2>/dev/null||:;wait "$reader" 2>/dev/null||:; };[[ -z "$revoker" ]]||{ kill "$revoker" 2>/dev/null||:;wait "$revoker" 2>/dev/null||:; };rm -rf -- "$work";exit "$rc"; }
 trap cleanup EXIT
 approve(){ sql -qAt -c "BEGIN;SELECT 1 FROM cba_combined_admission_probe.target WHERE singleton FOR SHARE;UPDATE cba_combined_admission_probe.decision d SET approved=true,repaired_sha=t.repaired_sha FROM cba_combined_admission_probe.target t WHERE d.lane='finance' AND t.singleton;COMMIT;" </dev/null >/dev/null; }
 revoke(){ sql -qAt -c "BEGIN;SELECT 1 FROM cba_combined_admission_probe.target WHERE singleton FOR SHARE;UPDATE cba_combined_admission_probe.decision SET approved=false WHERE lane='finance';COMMIT;" </dev/null >/dev/null; }
 approve
 sql -qAt <<'SQL'
BEGIN;
DO $fixture$
DECLARE tenant bigint;site bigint;package text;actor bigint;subscriber bigint;account bigint;authid uuid:='cba00000-0000-4000-8000-000000000115';
BEGIN
 SELECT package_code INTO STRICT package FROM public.tenants WHERE slug='cba-finance-activation-peer';
 INSERT INTO public.tenants(name,slug,status,package_code) VALUES('Synthetic finance custody','cba-finance-custody-peer','active',package) RETURNING id INTO tenant;
 INSERT INTO public.sites(tenant_id,name,code,status) VALUES(tenant,'Finance custody site','CBA-FIN-CUSTODY','active') RETURNING id INTO site;
 INSERT INTO public.tenant_subscriptions(tenant_id,package_code,status,billing_cycle,started_at,ends_at,auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at) VALUES(tenant,package,'active','monthly',now()-interval '1 day',now()+interval '20 days',false,0,NULL,false,NULL);
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit) VALUES(tenant,'subscriber_management','enabled','unlimited',NULL);
 INSERT INTO auth.users(id,email,aud,role) VALUES(authid,'cba-fin-custody@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,account_status) VALUES(authid,'Finance custody actor','cba-fin-custody@example.invalid','user','active') ON CONFLICT(auth_user_id) DO NOTHING;
 SELECT id INTO STRICT actor FROM public.users WHERE auth_user_id=authid AND role='user' AND account_status='active';
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status) VALUES(tenant,actor,'owner',true,'active');
 INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active) VALUES(tenant,site,actor,'owner',true);
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active) VALUES(tenant,'Finance custody cash','cash',0,'#64748b',true) RETURNING id INTO account;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(tenant,account,site);
 INSERT INTO public.subscribers(tenant_id,site_id,full_name,subscriber_no,phone,service_status) VALUES(tenant,site,'Finance custody subscriber','SUB-000318','0000000001','active') RETURNING id INTO subscriber;
END $fixture$;
COMMIT;
SQL
 setup=$(sql -qAt -c "SELECT t.id,s.id,u.id,b.id,a.id FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id JOIN public.tenant_members m ON m.tenant_id=t.id JOIN public.users u ON u.id=m.user_id JOIN public.subscribers b ON b.tenant_id=t.id AND b.site_id=s.id JOIN public.company_accounts a ON a.tenant_id=t.id WHERE t.slug='cba-finance-custody-peer' AND u.email='cba-fin-custody@example.invalid';" </dev/null)
 IFS='|' read -r tenant site actor subscriber account <<<"$setup"
 for i in "$tenant" "$site" "$actor" "$subscriber" "$account";do [[ "$i" =~ ^[1-9][0-9]*$ ]];done
 [[ "$(sql -qAt -c "SET ROLE service_role;SELECT payment_id IS NOT NULL AND NOT replayed FROM public.powerhub_record_security_deposit_receipt($tenant,$site,$actor,$subscriber,'CBA-FIN-CUSTODY-RECEIPT',40,$account,'cash',NULL,'cba00000-0000-4000-8000-000000000116');" </dev/null)" == t ]]
 call="public.powerhub_refund_subscriber_security_deposit($tenant,$site,$actor,$subscriber,40,'CBA-FIN-CUSTODY-REFUND',$account,'cash',NULL,'cba00000-0000-4000-8000-000000000117',false)"
 snapshot_sql="SELECT jsonb_build_array((SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.payments x WHERE tenant_id=$tenant),(SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.account_transactions x WHERE tenant_id=$tenant),(SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.subscriber_balance_ledger x WHERE tenant_id=$tenant),(SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.billing_adjustments x WHERE tenant_id=$tenant),(SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.audit_logs x WHERE tenant_id=$tenant),(SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.offline_sync_operations x WHERE tenant_id=$tenant),(SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.financial_gl_entries x WHERE tenant_id=$tenant),(SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.notification_messages x WHERE tenant_id=$tenant));"
 snapshot(){ sql -qAt -c "$snapshot_sql" </dev/null; }
 wait_log(){ local wanted=$1 j;for((j=0;j<150;j++));do grep -Fxq "$wanted" "$work/reader"&&return 0;kill -0 "$reader" 2>/dev/null||break;sleep .1;done;cat "$work/reader" >&2;return 1; }
 mkfifo "$work/input";exec 8<>"$work/input"
 (exec 8>&-;sql -qAt <"$work/input" >"$work/reader" 2>&1)& reader=$!
 cat >&8 <<SQL
SET application_name='cba-finance-refund-reader';SET idle_in_transaction_session_timeout='20s';SET idle_session_timeout='20s';SET statement_timeout='15s';BEGIN;SET LOCAL ROLE service_role;
SELECT refunded_amount=40 AND applied_to_invoices=0 AND security_deposit_balance=0 AND NOT replayed AND payment_id IS NOT NULL FROM $call;
SELECT 'refund_locked';
SQL
 wait_log refund_locked;grep -Fxq t "$work/reader"
 (exec 8>&-;sql -qAt >"$work/revoker" 2>&1 <<'SQL'
SET application_name='cba-finance-refund-revoker';SET statement_timeout='15s';BEGIN;SELECT 1 FROM cba_combined_admission_probe.target WHERE singleton FOR SHARE;UPDATE cba_combined_admission_probe.decision SET approved=false WHERE lane='finance';COMMIT;
SQL
 )& revoker=$!
 blocked=f;for((i=0;i<100;i++));do blocked=$(sql -qAt -c "SELECT EXISTS(SELECT FROM pg_stat_activity r CROSS JOIN pg_stat_activity h WHERE r.application_name='cba-finance-refund-revoker' AND h.application_name='cba-finance-refund-reader' AND h.pid=ANY(pg_blocking_pids(r.pid)));" </dev/null);[[ "$blocked" != t ]]||break;sleep .1;done;[[ "$blocked" == t ]]
 printf '%s\n' 'COMMIT;' >&8;wait "$revoker";revoker=
 [[ "$(sql -qAt -c "SELECT (SELECT count(*)=1 FROM public.payments p WHERE p.tenant_id=$tenant AND p.payment_no='CBA-FIN-CUSTODY-REFUND' AND p.payment_purpose='security_deposit_refund' AND p.amount=40 AND p.status='completed') AND (SELECT count(*)=1 FROM public.account_transactions x JOIN public.payments p ON p.id=x.related_payment_id WHERE x.tenant_id=$tenant AND p.payment_no='CBA-FIN-CUSTODY-REFUND' AND x.account_id=$account AND x.transaction_type='withdrawal' AND x.amount=40) AND (SELECT count(*)=1 FROM public.subscriber_balance_ledger l JOIN public.payments p ON p.id=l.payment_id WHERE l.tenant_id=$tenant AND p.payment_no='CBA-FIN-CUSTODY-REFUND' AND l.direction='debit' AND l.entry_type='refund' AND l.amount=40) AND NOT EXISTS(SELECT FROM public.powerhub_payment_completion_events_v2 e JOIN public.payments p ON p.id=e.payment_id WHERE p.tenant_id=$tenant AND p.payment_no='CBA-FIN-CUSTODY-REFUND') AND NOT EXISTS(SELECT FROM public.powerhub_payment_completion_targets_v2 e JOIN public.payments p ON p.id=e.payment_id WHERE p.tenant_id=$tenant AND p.payment_no='CBA-FIN-CUSTODY-REFUND') AND NOT EXISTS(SELECT FROM public.notification_messages WHERE tenant_id=$tenant);" </dev/null)" == t ]]
 before=$(snapshot);[[ -n "$before" ]];approve
 cat >&8 <<'SQL'
BEGIN ISOLATION LEVEL REPEATABLE READ;SELECT CASE WHEN approved THEN 'finance_snapshot_approved_true' ELSE 'finance_snapshot_approved_false' END FROM cba_combined_admission_probe.decision WHERE lane='finance';SELECT 'finance_snapshot_taken';
SQL
 wait_log finance_snapshot_taken;grep -Fxq finance_snapshot_approved_true "$work/reader";revoke
 cat >&8 <<SQL
SET LOCAL ROLE service_role;DO \$stale\$ BEGIN PERFORM $call;RAISE EXCEPTION 'CB_A_FINANCE_STALE_ACCEPTED';EXCEPTION WHEN serialization_failure THEN NULL;END \$stale\$;COMMIT;SELECT 'finance_stale_denied';
\q
SQL
 wait "$reader";reader=;exec 8>&-;grep -Fxq finance_stale_denied "$work/reader"
 sql -qAt <<SQL
BEGIN;SET LOCAL ROLE service_role;DO \$denied\$ BEGIN PERFORM $call;RAISE EXCEPTION 'CB_A_FINANCE_REVOKED_ACCEPTED';EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM<>'CB_A_COMBINED_LANE_NOT_APPROVED' THEN RAISE;END IF;END \$denied\$;ROLLBACK;
SQL
 after=$(snapshot);[[ "$before" == "$after" ]]
 [[ "$(sql -qAt -c "SELECT count(*)=3 FROM cba_combined_admission_probe.decision WHERE NOT approved;" </dev/null)" == t ]]
 echo 'PR359_CBA_FINANCE_ACTUAL_REFUND_REVOCATION_PASS refund=40 one_payment=true one_withdrawal=true one_lot_debit=true revoke_serialized=true stale_failed_closed=true replay_denied=true custody_unchanged=true hosted=false'
)
