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
