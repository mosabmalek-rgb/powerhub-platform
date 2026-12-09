#!/usr/bin/env bash
# Concurrent exact replay of a prepared receipt page. Local candidate only;
# no provider calls, credentials, or hosted database access.
cba_queue_race() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]] || exit 2
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]] || exit 2
  work="$(mktemp -d)" || exit 1
  first_pid= second_pid=
  cleanup_queue() {
    if [[ -n "$first_pid" ]]; then wait "$first_pid" || :; fi
    if [[ -n "$second_pid" ]]; then wait "$second_pid" || :; fi
    rm -rf "$work"
  }
  trap cleanup_queue EXIT
  sql < supabase/tests/pr359_cba_composed_queue_race_fixture.sql || exit 1
  cat >"$work/page.sql" <<'SQL'
SET LOCAL ROLE service_role;
DO $queue$
DECLARE tenant bigint; site bigint; automation bigint; template bigint; actor bigint;
 payment bigint; subscriber bigint; phone text; op text; page jsonb;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role' THEN RAISE EXCEPTION 'disposable queue race only'; END IF;
 SELECT t.id,s.id,a.id,a.template_id INTO STRICT tenant,site,automation,template FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id WHERE t.slug='cba-a2-queue-race-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-queue-race-operator@example.invalid' AND role='admin' AND platform_role='platform_admin' AND account_status='active';
 SELECT p.id,p.subscriber_id,s.phone INTO STRICT payment,subscriber,phone
 FROM public.payments p JOIN public.subscribers s ON s.id=p.subscriber_id AND s.tenant_id=p.tenant_id AND s.site_id=p.site_id
 WHERE p.tenant_id=tenant AND p.site_id=site AND p.payment_no='CBA-QUEUE-RACE' AND p.status='completed';
 op:=format('automation:%s:payment:%s',automation,payment);
 page:=jsonb_build_array(jsonb_build_object('subscriber_id',subscriber,'payment_id',payment,
 'operation_key',op,'event_type','payment_received','template_id',template,'recipient',phone,
 'scheduled_at','2026-12-09T08:00:00Z'::timestamptz,'payload',jsonb_build_object('operationKey',op,'automationId',automation,
 'occurrenceKey','cba-queue-race','renderedText','Disposable concurrent receipt')));
 PERFORM public.powerhub_queue_automation_page_v2(tenant,site,automation,'cba-queue-race','cba00000-0000-4000-8000-000000000001'::uuid,actor,page);
 IF (SELECT count(*) FROM public.notification_messages m WHERE m.tenant_id=tenant AND m.operation_key=op)<>1
 THEN RAISE EXCEPTION 'CB_A_QUEUE_RACE_MESSAGE_COUNT'; END IF;
END $queue$;
SQL
  observe_queue() {
    sql -qAt -c "SET ROLE service_role; /* CBA_QUEUE_RACE_OBSERVE:$1 */
      SELECT count(*) FROM public.notification_messages m JOIN public.tenants t ON t.id=m.tenant_id
      WHERE t.slug='cba-a2-queue-race-fixture' AND m.payload->>'occurrenceKey'='cba-queue-race';" </dev/null
  }
  [[ "$(observe_queue initial)" == 0 ]] || exit 1
  { printf "BEGIN;\nSET LOCAL statement_timeout='45s';\nSET LOCAL application_name='cba_queue_first';\n"; cat "$work/page.sql"; printf 'SELECT pg_sleep(24);\nCOMMIT;\n'; } | sql -qAt >"$work/first" 2>&1 &
  first_pid=$!
  ready=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "/* CBA_QUEUE_RACE_READY */ SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_queue_first' AND wait_event='PgSleep');" </dev/null)" == t ]]; then ready=true; break; fi
    if ! kill -0 "$first_pid" 2>/dev/null; then cat "$work/first" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$ready" == true ]] || { cat "$work/first" >&2; exit 1; }
  { printf "BEGIN;\nSET LOCAL statement_timeout='45s';\nSET LOCAL application_name='cba_queue_second';\n"; cat "$work/page.sql"; printf 'COMMIT;\n'; } | sql -qAt >"$work/second" 2>&1 &
  second_pid=$!
  blocked=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "/* CBA_QUEUE_RACE_BLOCKED */ SELECT EXISTS(SELECT 1 FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid)) WHERE a.datname=current_database() AND b.datname=current_database() AND a.application_name='cba_queue_second' AND b.application_name='cba_queue_first' AND a.wait_event_type='Lock');" </dev/null)" == t ]]; then blocked=true; break; fi
    if ! kill -0 "$second_pid" 2>/dev/null; then cat "$work/second" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { echo PR359_CBA_QUEUE_RACE_BLOCK_NOT_OBSERVED >&2; exit 1; }
  [[ "$(observe_queue before_commit)" == 0 ]] || exit 1
  if ! wait "$first_pid"; then first_pid=; cat "$work/first" >&2; exit 1; fi
  first_pid=
  if ! wait "$second_pid"; then second_pid=; cat "$work/second" >&2; exit 1; fi
  second_pid=
  [[ "$(observe_queue after_commit)" == 1 ]] || { echo PR359_CBA_QUEUE_RACE_DUPLICATE >&2; exit 1; }
  sql <<'SQL' || exit 1
BEGIN;
SET LOCAL ROLE service_role;
DO $finish$
DECLARE tenant bigint; site bigint; automation bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role' THEN RAISE EXCEPTION 'disposable queue race only'; END IF;
 SELECT t.id,s.id,a.id INTO STRICT tenant,site,automation FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id WHERE t.slug='cba-a2-queue-race-fixture';
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,'cba-queue-race','cba00000-0000-4000-8000-000000000001'::uuid,'completed',1,1,0,0,NULL);
 IF NOT EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs r WHERE r.tenant_id=tenant AND r.site_id=site AND r.automation_id=automation AND r.occurrence_key='cba-queue-race' AND r.status='completed' AND r.requested=1 AND r.queued=1)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(tenant,site,automation,'cba-queue-race-next',0))
 THEN RAISE EXCEPTION 'CB_A_QUEUE_RACE_FINAL_STATE'; END IF;
END $finish$;
COMMIT;
SQL
  echo 'PR359_CBA_COMPOSED_A2_CONCURRENT_QUEUE_REPLAY_PASS; observed blocking and one committed receipt'
)
