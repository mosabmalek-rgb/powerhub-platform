#!/usr/bin/env bash
# Status-only WhatsApp UPDATE vs exact foreign-key parent row locks. Disposable restore only.
cba_whatsapp_status_parent_lock() (
 set -euo pipefail
 [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 ]]
 [[ "$(sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND current_user='postgres' AND current_setting('cron.launch_active_jobs', true)='off' AND NOT pg_is_in_recovery()" </dev/null)" == t ]]
 local attachment_probe
 attachment_probe="$(sql -qAt < scripts/pr359-cba-whatsapp-status-trigger-probe.sql)"
 node -e '
  const r=JSON.parse(process.argv[1]);
  if(r.status_update_catalog_match!==true || r.reachable_direct_handlers!==2 ||
     r.exact_direct_handlers!==2 || r.provider_custody_verified!==false ||
     r.global_lock_order_approved!==false) process.exit(1);
 ' "$attachment_probe"
 echo 'PR359_CBA_WHATSAPP_STATUS_TRIGGER_CATALOG_PASS direct_handlers=2 provider_custody_verified=false'
 local campaign_id='' campaign_recipient='' expected_child
 local row invoice_row invoice automation invoice_template fixture_row tenant site subscriber template actor parent_table parent_id parent_pid='' ready=false work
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
  cleanup_campaign || :
  if [[ "${invoice:-}" =~ ^[1-9][0-9]*$ && "${automation:-}" =~ ^[1-9][0-9]*$ ]]; then cleanup_invoice || :; fi
  sql -qAt -c "DELETE FROM public.notification_messages WHERE id=$row AND provider_message_id='cba-lane-parent-row-20261225'" </dev/null >/dev/null || :
 }
 cleanup_invoice() {
  sql -qAt <<SQL
BEGIN;
DELETE FROM public.notification_messages WHERE tenant_id=$tenant
 AND provider_message_id='cba-invoice-parent-row-20261226';
DELETE FROM public.powerhub_message_automations WHERE id=$automation AND tenant_id=$tenant
 AND name='CB-A WhatsApp invoice lock witness';
DELETE FROM public.powerhub_message_templates WHERE id=$invoice_template AND tenant_id=$tenant
 AND name='CB-A WhatsApp invoice lock witness';
COMMIT;
SQL
 }
 cleanup_campaign() {
  if [[ "$campaign_id" =~ ^[1-9][0-9]*$ ]]; then
   sql -qAt -c "DELETE FROM public.powerhub_message_campaigns WHERE id=$campaign_id AND tenant_id=$tenant AND operation_id='70512000-4a38-4cc0-8df1-eacbc53a3445'" </dev/null >/dev/null
  fi
 }
 trap cleanup EXIT
 # Create a disabled, properly scoped invoice-issued producer and a separate
 # notification. Reuse a committed invoice from this exact synthetic
 # subscriber/site: inserting another invoice for its cycle is disallowed.
 # No existing invoice may be deleted or modified by this witness.
 IFS='|' read -r invoice automation invoice_template <<<"$(sql -qAt <<'SQL'
WITH scope AS (
 SELECT tenant_id,site_id,subscriber_id,claimed_by
 FROM public.notification_messages WHERE provider_message_id='cba-lane-parent-row-20261225'
), fixture_invoice AS (
 SELECT i.id FROM public.invoices i JOIN scope s
 ON i.tenant_id=s.tenant_id AND i.site_id=s.site_id AND i.subscriber_id=s.subscriber_id
 ORDER BY i.id LIMIT 1
), fixture_template AS (
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
 SELECT tenant_id,'CB-A WhatsApp invoice lock witness','whatsapp','invoice_issued','Disposable fixture'
 FROM scope CROSS JOIN fixture_invoice RETURNING id
), fixture_automation AS (
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type,enabled)
 SELECT tenant_id,site_id,fixture_template.id,'CB-A WhatsApp invoice lock witness','invoice_issued','automatic','none',false
 FROM scope CROSS JOIN fixture_template RETURNING id
)
SELECT fixture_invoice.id,fixture_automation.id,fixture_template.id
FROM fixture_invoice CROSS JOIN fixture_automation CROSS JOIN fixture_template;
SQL
 )"
 [[ "$invoice" =~ ^[1-9][0-9]*$ && "$automation" =~ ^[1-9][0-9]*$ && "$invoice_template" =~ ^[1-9][0-9]*$ ]]
 # Insertion is in a separate statement: the ordinary producer trigger must
 # be able to see the automation, not a sibling data-modifying CTE snapshot.
 invoice_row="$(sql -qAt -c "INSERT INTO public.notification_messages(tenant_id,site_id,subscriber_id,template_id,claimed_by,invoice_id,automation_id,channel,event_type,recipient,status,provider_message_id) VALUES($tenant,$site,$subscriber,$invoice_template,$actor,$invoice,$automation,'whatsapp','invoice_issued','fixture-only','submitted','cba-invoice-parent-row-20261226') RETURNING id" </dev/null)"
 [[ "$invoice_row" =~ ^[1-9][0-9]*$ ]]
 # Prove the same control insert is valid without a row holder, so a lock
 # timeout below cannot hide a later unique or other integrity violation.
 sql -qAt -v "row=$invoice_row" >&2 <<'SQL'
BEGIN;
SET LOCAL ROLE service_role;
INSERT INTO public.notification_messages(tenant_id,site_id,subscriber_id,template_id,claimed_by,
  invoice_id,automation_id,channel,event_type,recipient,status,provider_message_id)
SELECT tenant_id,site_id,subscriber_id,template_id,claimed_by,invoice_id,automation_id,
       'whatsapp',event_type,'fixture-only','submitted','cba-lane-parent-row-control-20261225'
FROM public.notification_messages WHERE id=:'row'::bigint
RETURNING id AS unlocked_control_id \gset
ROLLBACK;
SQL
 # The incoming FK is a different direction: the campaign recipient owns
 # the FK, and deleting its notification cascades to it. Attach an exact
 # synthetic link to the manual message; no campaign worker may run here.
 IFS='|' read -r campaign_id campaign_recipient <<<"$(sql -qAt <<SQL
WITH created_campaign AS (
 INSERT INTO public.powerhub_message_campaigns(tenant_id,site_id,template_id,operation_id,status,
  requested,queued,submitted,created_by,completed_at)
 VALUES($tenant,$site,$template,'70512000-4a38-4cc0-8df1-eacbc53a3445','completed',1,1,1,$actor,now())
 RETURNING id
), created_recipient AS (
 INSERT INTO public.powerhub_message_campaign_recipients(campaign_id,subscriber_id,notification_id)
 SELECT id,$subscriber,$row FROM created_campaign RETURNING id,campaign_id
)
SELECT campaign_id,id FROM created_recipient;
SQL
 )"
 [[ "$campaign_id" =~ ^[1-9][0-9]*$ && "$campaign_recipient" =~ ^[1-9][0-9]*$ ]]
 # Without the holder, verify this exact parent DELETE really cascades,
 # then roll back the positive control before the concurrent case.
 sql -qAt -v "row=$row" -v "recipient=$campaign_recipient" >&2 <<'SQL'
BEGIN;
SET LOCAL ROLE service_role;
SELECT set_config('cba.test.whatsapp_campaign_recipient', :'recipient', true);
DELETE FROM public.notification_messages WHERE id=:'row'::bigint RETURNING id AS unlocked_delete_id \gset
DO $cascade$
BEGIN
 IF EXISTS(SELECT 1 FROM public.powerhub_message_campaign_recipients
     WHERE id=current_setting('cba.test.whatsapp_campaign_recipient')::bigint)
 THEN RAISE EXCEPTION 'CB_A_WHATSAPP_UNHELD_CASCADE_DID_NOT_DELETE_LINK'; END IF;
END $cascade$;
ROLLBACK;
SQL
 [[ "$(sql -qAt -c "SELECT notification_id FROM public.powerhub_message_campaign_recipients WHERE id=$campaign_recipient AND campaign_id=$campaign_id" </dev/null)" == "$row" ]]
 for parent_table in tenants sites subscribers powerhub_message_templates users invoices powerhub_message_automations powerhub_message_campaign_recipients; do
 fixture_row="$row"
 expected_child=0
 case "$parent_table" in
  tenants) parent_id="$tenant" ;;
  sites) parent_id="$site" ;;
  subscribers) parent_id="$subscriber" ;;
  powerhub_message_templates) parent_id="$template" ;;
  users) parent_id="$actor" ;;
  invoices) parent_id="$invoice"; fixture_row="$invoice_row" ;;
  powerhub_message_automations) parent_id="$automation"; fixture_row="$invoice_row" ;;
  powerhub_message_campaign_recipients) parent_id="$campaign_recipient"; expected_child="$campaign_recipient" ;;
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
 sql -qAt -v "row=$fixture_row" -v "tenant=$tenant" -v "site=$site" -v "child=$expected_child" >&2 <<'SQL'
BEGIN;
SET LOCAL statement_timeout='5s';
SET LOCAL lock_timeout='750ms';
SET LOCAL ROLE service_role;
SELECT set_config('cba.test.whatsapp_fixture', :'row', true);
SELECT set_config('cba.test.whatsapp_tenant', :'tenant', true);
SELECT set_config('cba.test.whatsapp_site', :'site', true);
SELECT set_config('cba.test.whatsapp_child', :'child', true);
DO $probe$
DECLARE
  fixture_id bigint := current_setting('cba.test.whatsapp_fixture')::bigint;
  fixture_tenant bigint := current_setting('cba.test.whatsapp_tenant')::bigint;
  fixture_site bigint := current_setting('cba.test.whatsapp_site')::bigint;
  child_id bigint := current_setting('cba.test.whatsapp_child')::bigint;
  original public.notification_messages%ROWTYPE;
  updated public.notification_messages%ROWTYPE;
  blocked boolean := false;
BEGIN
 SELECT * INTO STRICT original FROM public.notification_messages WHERE id=fixture_id;
 UPDATE public.notification_messages SET status='delivered'
 WHERE tenant_id=fixture_tenant AND channel='whatsapp' AND provider_message_id=original.provider_message_id
  AND status IN ('pending','processing','submitted','failed') RETURNING * INTO STRICT updated;
 IF updated.id<>fixture_id OR updated.status<>'delivered'
    OR ROW(updated.tenant_id,updated.site_id,updated.subscriber_id,updated.template_id,updated.claimed_by,updated.invoice_id,updated.automation_id)
       IS DISTINCT FROM ROW(original.tenant_id,fixture_site,original.subscriber_id,original.template_id,original.claimed_by,original.invoice_id,original.automation_id)
 THEN RAISE EXCEPTION 'CB_A_WHATSAPP_WRONG_NOTIFICATION_OR_PARENT_CHANGED'; END IF;
 IF child_id>0 THEN
  IF NOT EXISTS(SELECT 1 FROM public.powerhub_message_campaign_recipients
     WHERE id=child_id AND subscriber_id=original.subscriber_id AND notification_id=fixture_id)
  THEN RAISE EXCEPTION 'CB_A_WHATSAPP_INCOMING_LINK_CHANGED'; END IF;
  BEGIN
   DELETE FROM public.notification_messages WHERE id=fixture_id;
  EXCEPTION WHEN lock_not_available THEN blocked := true;
  END;
  IF NOT blocked THEN RAISE EXCEPTION 'CB_A_WHATSAPP_CAMPAIGN_CASCADE_DID_NOT_BLOCK'; END IF;
  RETURN;
 END IF;
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,site_id,subscriber_id,template_id,claimed_by,invoice_id,automation_id,channel,event_type,recipient,status,provider_message_id)
  VALUES(original.tenant_id,original.site_id,original.subscriber_id,original.template_id,original.claimed_by,
         original.invoice_id,original.automation_id,'whatsapp',original.event_type,'fixture-only','submitted','cba-lane-parent-row-control-20261225');
 EXCEPTION WHEN lock_not_available THEN blocked := true;
 END;
 IF NOT blocked THEN RAISE EXCEPTION 'CB_A_WHATSAPP_PARENT_CONTROL_DID_NOT_BLOCK'; END IF;
END $probe$;
ROLLBACK;
SQL
 : >"$work/release"
 wait "$parent_pid"
 parent_pid=''
 [[ "$(sql -qAt -c "SELECT status FROM public.notification_messages WHERE id=$fixture_row" </dev/null)" == submitted ]]
 if [[ "$expected_child" != 0 ]]; then
  [[ "$(sql -qAt -c "SELECT notification_id FROM public.powerhub_message_campaign_recipients WHERE id=$campaign_recipient AND campaign_id=$campaign_id" </dev/null)" == "$row" ]]
  echo 'PR359_CBA_RESTORED_WHATSAPP_STATUS_CAMPAIGN_REFERENCE_PASS status_update_completed=true delete_cascade_blocked=true link_preserved=true rolled_back=true no_real_provider=true global_order_approved=false'
  continue
 fi
 echo "PR359_CBA_RESTORED_WHATSAPP_STATUS_PARENT_PASS parent=$parent_table status_update_completed=true fresh_insert_blocked=true rolled_back=true no_real_provider=true global_order_approved=false"
 done
 sql -qAt -v "callback_row=$row" < supabase/tests/pr359_cba_whatsapp_provider_identity_rollback.sql
 cleanup_campaign
 cleanup_invoice
 sql -qAt -c "DELETE FROM public.notification_messages WHERE id=$row AND provider_message_id='cba-lane-parent-row-20261225'" </dev/null
 rm -rf "$work"
 trap - EXIT
 echo 'PR359_CBA_RESTORED_WHATSAPP_STATUS_TENANT_PARENT_PASS status_update_completed=true fresh_insert_blocked=true rolled_back=true no_real_provider=true global_order_approved=false'
 echo 'PR359_CBA_RESTORED_WHATSAPP_STATUS_LINKED_PARENT_SET_PASS parents=7 status_only=true rollback=true global_order_approved=false'
)
