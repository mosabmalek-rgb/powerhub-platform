#!/usr/bin/env bash
# Status-only WhatsApp UPDATE vs a real tenant parent row lock. Disposable restore only.
cba_whatsapp_status_parent_lock() (
 set -euo pipefail
 [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 ]]
 [[ "$(sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND current_user='postgres' AND current_setting('cron.launch_active_jobs', true)='off' AND NOT pg_is_in_recovery()" </dev/null)" == t ]]
 local row tenant parent_pid='' ready=false
 row="$(sql -qAt <<'SQL'
INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient,status,provider_message_id)
 SELECT id,'whatsapp','manual','fixture-only','submitted','cba-lane-parent-row-20261225'
 FROM public.tenants WHERE slug='cba-a2-vis-fixture' RETURNING id;
SQL
 )"
 [[ "$row" =~ ^[1-9][0-9]*$ ]]
 tenant="$(sql -qAt -c "SELECT tenant_id FROM public.notification_messages WHERE id=$row" </dev/null)"
 [[ "$tenant" =~ ^[1-9][0-9]*$ ]]
 cleanup() {
  if [[ -n "$parent_pid" ]]; then wait "$parent_pid" || :; fi
  sql -qAt -c "DELETE FROM public.notification_messages WHERE id=$row AND provider_message_id='cba-lane-parent-row-20261225'" </dev/null >/dev/null || :
 }
 trap cleanup EXIT
 sql -qAt -v "tenant=$tenant" >&2 <<'SQL' &
BEGIN;
SET LOCAL application_name='cba-whatsapp-parent-holder';
SELECT id FROM public.tenants WHERE id=:tenant FOR UPDATE;
SELECT pg_advisory_xact_lock(981723610);
SELECT pg_sleep(10);
ROLLBACK;
SQL
 parent_pid=$!
 for attempt in {1..25}; do
  if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_locks l JOIN pg_stat_activity a ON a.pid=l.pid WHERE a.application_name='cba-whatsapp-parent-holder' AND l.locktype='advisory' AND l.classid=0 AND l.objid=981723610 AND l.granted)" </dev/null)" == t ]]; then
   ready=true
   break
  fi
  sleep 0.15
 done
 [[ "$ready" == true ]]
 sql -qAt -v "row=$row" -v "tenant=$tenant" >&2 <<'SQL'
BEGIN;
SET LOCAL statement_timeout='5s';
SET LOCAL lock_timeout='750ms';
SET LOCAL ROLE service_role;
SELECT set_config('cba.test.whatsapp_fixture', :'row', true);
SELECT set_config('cba.test.whatsapp_tenant', :'tenant', true);
DO $probe$
DECLARE
  fixture_id bigint := current_setting('cba.test.whatsapp_fixture')::bigint;
  fixture_tenant bigint := current_setting('cba.test.whatsapp_tenant')::bigint;
  updated_id bigint;
  blocked boolean := false;
BEGIN
 UPDATE public.notification_messages SET status='delivered'
 WHERE tenant_id=fixture_tenant AND channel='whatsapp' AND provider_message_id='cba-lane-parent-row-20261225'
  AND status IN ('pending','processing','submitted','failed') RETURNING id INTO STRICT updated_id;
 IF updated_id<>fixture_id THEN RAISE EXCEPTION 'CB_A_WHATSAPP_WRONG_NOTIFICATION'; END IF;
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient,status,provider_message_id)
  VALUES(fixture_tenant,'whatsapp','manual','fixture-only','submitted','cba-lane-parent-row-control-20261225');
 EXCEPTION WHEN lock_not_available THEN blocked := true;
 END;
 IF NOT blocked THEN RAISE EXCEPTION 'CB_A_WHATSAPP_PARENT_CONTROL_DID_NOT_BLOCK'; END IF;
END $probe$;
ROLLBACK;
SQL
 wait "$parent_pid"
 parent_pid=''
 [[ "$(sql -qAt -c "SELECT status FROM public.notification_messages WHERE id=$row" </dev/null)" == submitted ]]
 sql -qAt -c "DELETE FROM public.notification_messages WHERE id=$row AND provider_message_id='cba-lane-parent-row-20261225'" </dev/null
 trap - EXIT
 echo 'PR359_CBA_RESTORED_WHATSAPP_STATUS_TENANT_PARENT_PASS status_update_completed=true fresh_insert_blocked=true rolled_back=true no_real_provider=true global_order_approved=false'
)
