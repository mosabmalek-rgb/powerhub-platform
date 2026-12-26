#!/usr/bin/env bash
# Status-only WhatsApp UPDATE vs five exact foreign-key parent row locks. Disposable restore only.
cba_whatsapp_status_parent_lock() (
 set -euo pipefail
 [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 ]]
 [[ "$(sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND current_user='postgres' AND current_setting('cron.launch_active_jobs', true)='off' AND NOT pg_is_in_recovery()" </dev/null)" == t ]]
 local row tenant site subscriber template actor parent_table parent_id parent_pid='' ready=false work
 row="$(sql -qAt <<'SQL'
INSERT INTO public.notification_messages(tenant_id,site_id,subscriber_id,template_id,claimed_by,channel,event_type,recipient,status,provider_message_id)
 SELECT t.id,s.id,sub.id,a.template_id,u.id,'whatsapp','manual','fixture-only','submitted','cba-lane-parent-row-20261225'
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 JOIN public.powerhub_message_templates tmpl ON tmpl.id=a.template_id AND tmpl.tenant_id=t.id
 JOIN public.subscribers sub ON sub.tenant_id=t.id AND sub.site_id=s.id AND sub.full_name='CB-A visibility subscriber'
 JOIN public.users u ON u.email='cba-a2-vis@example.invalid'
 WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment' RETURNING notification_messages.id;
SQL
 )"
 [[ "$row" =~ ^[1-9][0-9]*$ ]]
 IFS='|' read -r tenant site subscriber template actor <<<"$(sql -qAt -c "SELECT tenant_id,site_id,subscriber_id,template_id,claimed_by FROM public.notification_messages WHERE id=$row" </dev/null)"
 for parent_id in "$tenant" "$site" "$subscriber" "$template" "$actor"; do
  [[ "$parent_id" =~ ^[1-9][0-9]*$ ]]
 done
 work="$(mktemp -d)"
 cleanup() {
  : >"$work/release"
  if [[ -n "$parent_pid" ]]; then wait "$parent_pid" || :; fi
  rm -rf "$work"
  sql -qAt -c "DELETE FROM public.notification_messages WHERE id=$row AND provider_message_id='cba-lane-parent-row-20261225'" </dev/null >/dev/null || :
 }
 trap cleanup EXIT
 for parent_table in tenants sites subscribers powerhub_message_templates users; do
 case "$parent_table" in
  tenants) parent_id="$tenant" ;;
  sites) parent_id="$site" ;;
  subscribers) parent_id="$subscriber" ;;
  powerhub_message_templates) parent_id="$template" ;;
  users) parent_id="$actor" ;;
 esac
 rm -f "$work/release"
 ready=false
 (
  cat <<SQL
BEGIN;
SET LOCAL statement_timeout='10s';
SET LOCAL idle_in_transaction_session_timeout='18s';
SET LOCAL application_name='cba-whatsapp-parent-holder';
SELECT id AS held_parent_id FROM public.$parent_table WHERE id=$parent_id FOR UPDATE \gset
SELECT pg_advisory_xact_lock(981723610);
SQL
  for _ in {1..140}; do
   [[ ! -e "$work/release" ]] || break
   sleep 0.1
  done
  [[ -e "$work/release" ]] || exit 1
  printf 'ROLLBACK;\n'
 ) | sql -qAt >&2 &
 parent_pid=$!
 for attempt in {1..25}; do
  if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_locks l JOIN pg_stat_activity a ON a.pid=l.pid WHERE a.application_name='cba-whatsapp-parent-holder' AND a.datname=current_database() AND a.state='idle in transaction' AND a.wait_event='ClientRead' AND l.locktype='advisory' AND l.classid=0 AND l.objid=981723610 AND l.granted)" </dev/null)" == t ]]; then
   ready=true
   break
  fi
  sleep 0.15
 done
 [[ "$ready" == true ]]
 sql -qAt -v "row=$row" -v "tenant=$tenant" -v "site=$site" >&2 <<'SQL'
BEGIN;
SET LOCAL statement_timeout='5s';
SET LOCAL lock_timeout='750ms';
SET LOCAL ROLE service_role;
SELECT set_config('cba.test.whatsapp_fixture', :'row', true);
SELECT set_config('cba.test.whatsapp_tenant', :'tenant', true);
SELECT set_config('cba.test.whatsapp_site', :'site', true);
DO $probe$
DECLARE
  fixture_id bigint := current_setting('cba.test.whatsapp_fixture')::bigint;
  fixture_tenant bigint := current_setting('cba.test.whatsapp_tenant')::bigint;
  fixture_site bigint := current_setting('cba.test.whatsapp_site')::bigint;
  original public.notification_messages%ROWTYPE;
  updated public.notification_messages%ROWTYPE;
  blocked boolean := false;
BEGIN
 SELECT * INTO STRICT original FROM public.notification_messages WHERE id=fixture_id;
 UPDATE public.notification_messages SET status='delivered'
 WHERE tenant_id=fixture_tenant AND channel='whatsapp' AND provider_message_id='cba-lane-parent-row-20261225'
  AND status IN ('pending','processing','submitted','failed') RETURNING * INTO STRICT updated;
 IF updated.id<>fixture_id OR updated.status<>'delivered'
    OR ROW(updated.tenant_id,updated.site_id,updated.subscriber_id,updated.template_id,updated.claimed_by)
       IS DISTINCT FROM ROW(original.tenant_id,fixture_site,original.subscriber_id,original.template_id,original.claimed_by)
 THEN RAISE EXCEPTION 'CB_A_WHATSAPP_WRONG_NOTIFICATION_OR_PARENT_CHANGED'; END IF;
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,site_id,subscriber_id,template_id,claimed_by,channel,event_type,recipient,status,provider_message_id)
  VALUES(original.tenant_id,original.site_id,original.subscriber_id,original.template_id,original.claimed_by,
         'whatsapp','manual','fixture-only','submitted','cba-lane-parent-row-control-20261225');
 EXCEPTION WHEN lock_not_available THEN blocked := true;
 END;
 IF NOT blocked THEN RAISE EXCEPTION 'CB_A_WHATSAPP_PARENT_CONTROL_DID_NOT_BLOCK'; END IF;
END $probe$;
ROLLBACK;
SQL
 : >"$work/release"
 wait "$parent_pid"
 parent_pid=''
 [[ "$(sql -qAt -c "SELECT status FROM public.notification_messages WHERE id=$row" </dev/null)" == submitted ]]
 echo "PR359_CBA_RESTORED_WHATSAPP_STATUS_PARENT_PASS parent=$parent_table status_update_completed=true fresh_insert_blocked=true rolled_back=true no_real_provider=true global_order_approved=false"
 done
 sql -qAt -c "DELETE FROM public.notification_messages WHERE id=$row AND provider_message_id='cba-lane-parent-row-20261225'" </dev/null
 rm -rf "$work"
 trap - EXIT
 echo 'PR359_CBA_RESTORED_WHATSAPP_STATUS_TENANT_PARENT_PASS status_update_completed=true fresh_insert_blocked=true rolled_back=true no_real_provider=true global_order_approved=false'
 echo 'PR359_CBA_RESTORED_WHATSAPP_STATUS_LINKED_PARENT_SET_PASS parents=5 status_only=true rollback=true global_order_approved=false'
)
