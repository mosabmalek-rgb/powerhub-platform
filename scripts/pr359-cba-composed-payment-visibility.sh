#!/usr/bin/env bash
# Sourced only by the guarded local composition script. Uses its pinned
# Unix-socket sql helper and disposable database, not external credentials.
cba_payment_visibility() (
  set -euo pipefail
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]] || exit 2
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]] || exit 2
  work="$(mktemp -d)" || exit 1
  writer_pid= second_pid=
  cleanup_visibility() {
    : >"$work/abort"
    if [[ -n "$writer_pid" ]]; then wait "$writer_pid" || :; fi
    if [[ -n "$second_pid" ]]; then wait "$second_pid" || :; fi
    rm -rf "$work"
  }
  trap cleanup_visibility EXIT
  sql < supabase/tests/pr359_cba_composed_payment_visibility_fixture.sql || exit 1
  observe() {
    local phase="$1"
    sql -qAt -c "SET ROLE service_role; /* CBA_VISIBILITY_OBSERVE:$phase */
      WITH scope AS (
        SELECT t.id tenant_id,s.id site_id,a.id automation_id
        FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
        JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
        WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment'
      )
      SELECT (SELECT count(*) FROM scope q JOIN public.payments p ON p.tenant_id=q.tenant_id AND p.site_id=q.site_id),
      (SELECT count(*) FROM scope q JOIN public.powerhub_payment_completion_events_v2 e ON e.tenant_id=q.tenant_id AND e.site_id=q.site_id),
      (SELECT count(*) FROM scope q JOIN public.powerhub_payment_completion_targets_v2 x ON x.tenant_id=q.tenant_id AND x.site_id=q.site_id AND x.automation_id=q.automation_id),
      (SELECT count(*) FROM scope q CROSS JOIN LATERAL public.powerhub_payment_completion_page_v2(q.tenant_id,q.site_id,q.automation_id,'cba-visibility-observer',0));" </dev/null
  }
  observed="$(observe initial)" || exit 1
  test "$observed" = '0|0|0|0' || exit 1
  for mode in COMMIT ROLLBACK; do
    rm -f "$work/release"
    {
      cat <<'SQL'
BEGIN;
SET LOCAL statement_timeout='30s';
SET LOCAL ROLE service_role;
DO $payment$
DECLARE tenant bigint; site bigint; actor bigint; account bigint; subscriber bigint; p record;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'disposable visibility writer only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-vis-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-vis@example.invalid';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A receipt cash';
 SELECT s.id INTO STRICT subscriber FROM public.subscribers s WHERE s.tenant_id=tenant AND s.site_id=site AND s.phone='0000000122';
 SELECT * INTO STRICT p FROM public.powerhub_create_payment(tenant,site,actor,subscriber,NULL,'CBA-'||gen_random_uuid()::text,25,'cash',account,NULL,NULL,NULL,NULL,NULL,NULL,gen_random_uuid());
 IF p.payment_id IS NULL OR p.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_VIS_WRITER_FAILED'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=p.payment_id AND e.tenant_id=tenant AND e.site_id=site)
 THEN RAISE EXCEPTION 'CB_A_VIS_WRITER_EVENT_MISSING'; END IF;
END $payment$;
-- Mark readiness only after the real payment RPC finishes.
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_visibility_writer';
SQL
    } | cba_hold_until_observed "$work" "$mode" >"$work/writer" 2>&1 &
    writer_pid=$!
    ready=false
    for i in $(seq 1 100); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_visibility_writer' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]]; then
        ready=true; break
      fi
      if ! kill -0 "$writer_pid" 2>/dev/null; then cat "$work/writer" >&2; exit 1; fi
      sleep 0.1
    done
    [[ "$ready" == true ]] || { cat "$work/writer" >&2; exit 1; }
    expected_before='0|0|0|0'
    if [[ "$mode" == ROLLBACK ]]; then expected_before='1|1|1|1'; fi
    observed="$(observe "before_$mode")" || exit 1
    [[ "$observed" == "$expected_before" ]] || { echo PR359_CBA_PAYMENT_VISIBILITY_PRECOMMIT_MISMATCH >&2; exit 1; }
    : >"$work/release"
    if ! wait "$writer_pid"; then writer_pid=; cat "$work/writer" >&2; exit 1; fi
    writer_pid=
    observed="$(observe "after_$mode")" || exit 1
    [[ "$observed" == '1|1|1|1' ]] || { echo PR359_CBA_PAYMENT_VISIBILITY_POSTTRANSACTION_MISMATCH >&2; exit 1; }
    echo "PR359_CBA_COMPOSED_A2_REAL_PAYMENT_VISIBILITY_$mode-PASS"
  done
  echo 'PR359_CBA_COMPOSED_A2_REAL_PAYMENT_COMMIT_ROLLBACK_VISIBILITY_PASS; two sessions'
  # Two real writers on distinct subscribers/accounts, same automation scope.
  # Run 48245201208 found the actual site-level financial settlement lock.
  # Assert real blocking and eventual visibility, not an impossible assumed
  # order of commits; late status transitions remain a separate acceptance item.
  ordering_observe() {
    local phase="$1"
    sql -qAt -c "SET ROLE service_role; /* CBA_ORDERING_OBSERVE:$phase */
      WITH scope AS (
        SELECT t.id tenant_id,s.id site_id,a.id automation_id
        FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
        JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
        WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment'
      ), visible AS (
        SELECT p.id,p.payment_no FROM scope q JOIN public.payments p
        ON p.tenant_id=q.tenant_id AND p.site_id=q.site_id
        WHERE p.payment_no IN ('CBA-VIS-FIRST','CBA-VIS-SECOND')
      ), cursor AS (SELECT id FROM visible WHERE payment_no='CBA-VIS-FIRST'),
      page AS (
        SELECT p.id FROM scope q CROSS JOIN LATERAL
        public.powerhub_payment_completion_page_v2(q.tenant_id,q.site_id,q.automation_id,'cba-ordering-first',0) p
      ), next_page AS (
        SELECT p.id FROM scope q CROSS JOIN cursor c CROSS JOIN LATERAL
        public.powerhub_payment_completion_page_v2(q.tenant_id,q.site_id,q.automation_id,'cba-ordering-first',c.id) p
      ), restarted AS (
        SELECT p.id FROM scope q CROSS JOIN LATERAL
        public.powerhub_payment_completion_page_v2(q.tenant_id,q.site_id,q.automation_id,'cba-ordering-next',0) p
      )
      SELECT (SELECT count(*) FROM visible),
      (SELECT count(*) FROM page p JOIN visible v USING(id) WHERE v.payment_no='CBA-VIS-SECOND'),
      (SELECT count(*) FROM page p JOIN visible v USING(id) WHERE v.payment_no='CBA-VIS-FIRST'),
      (SELECT count(*) FROM next_page),
      (SELECT count(*) FROM restarted p JOIN visible v USING(id)),
      (SELECT count(*) FROM visible v CROSS JOIN cursor c WHERE v.payment_no='CBA-VIS-SECOND' AND v.id>c.id);" </dev/null
  }
  observed="$(ordering_observe initial)" || exit 1
  [[ "$observed" == '0|0|0|0|0|0' ]] || exit 1
  rm -f "$work/release"
  cba_hold_until_observed "$work" >"$work/writer" 2>&1 <<'SQL' &
BEGIN;
SET LOCAL statement_timeout='40s';
SET LOCAL ROLE service_role;
DO $payment$
DECLARE tenant bigint; site bigint; actor bigint; account bigint; subscriber bigint; p record;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'disposable visibility writer only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-vis-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-vis@example.invalid';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A receipt cash';
 SELECT s.id INTO STRICT subscriber FROM public.subscribers s WHERE s.tenant_id=tenant AND s.site_id=site AND s.phone='0000000122';
 SELECT * INTO STRICT p FROM public.powerhub_create_payment(tenant,site,actor,subscriber,NULL,'CBA-VIS-FIRST',25,'cash',account,NULL,NULL,NULL,NULL,NULL,NULL,gen_random_uuid());
 IF p.payment_id IS NULL OR p.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_VIS_WRITER_FAILED'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=p.payment_id AND e.tenant_id=tenant AND e.site_id=site)
 THEN RAISE EXCEPTION 'CB_A_VIS_WRITER_EVENT_MISSING'; END IF;
END $payment$;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_visibility_writer';
SQL
  writer_pid=$!
  ready=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_visibility_writer' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]]; then
      ready=true; break
    fi
    if ! kill -0 "$writer_pid" 2>/dev/null; then cat "$work/writer" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$ready" == true ]] || { cat "$work/writer" >&2; exit 1; }
  sql -qAt >"$work/second" 2>&1 <<'SQL' &
BEGIN;
SET LOCAL statement_timeout='45s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_visibility_second';
DO $payment$
DECLARE tenant bigint; site bigint; actor bigint; account bigint; subscriber bigint; p record;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'service_role'
 THEN RAISE EXCEPTION 'disposable visibility writer only'; END IF;
 SELECT t.id,s.id INTO STRICT tenant,site FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-vis-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-a2-vis@example.invalid';
 SELECT a.id INTO STRICT account FROM public.company_accounts a WHERE a.tenant_id=tenant AND a.name='CB-A visibility second cash';
 SELECT s.id INTO STRICT subscriber FROM public.subscribers s WHERE s.tenant_id=tenant AND s.site_id=site AND s.phone='0000000123';
 SELECT * INTO STRICT p FROM public.powerhub_create_payment(tenant,site,actor,subscriber,NULL,'CBA-VIS-SECOND',25,'cash',account,NULL,NULL,NULL,NULL,NULL,NULL,gen_random_uuid());
 IF p.payment_id IS NULL OR p.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'CB_A_VIS_WRITER_FAILED'; END IF;
 IF NOT EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2 e WHERE e.payment_id=p.payment_id AND e.tenant_id=tenant AND e.site_id=site)
 THEN RAISE EXCEPTION 'CB_A_VIS_WRITER_EVENT_MISSING'; END IF;
END $payment$;
COMMIT;
SQL
  second_pid=$!
  blocked=false
  for i in $(seq 1 100); do
    if [[ "$(sql -qAt -c "/* CBA_SITE_SETTLEMENT_BLOCKED */ WITH scoped_key AS (
      SELECT pg_catalog.hashtextextended('powerhub-financial-settlement-site:'||t.id||':'||s.id,0) AS key
      FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id WHERE t.slug='cba-a2-vis-fixture'
    ) SELECT count(*)=1 FROM scoped_key
       CROSS JOIN pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid))
       JOIN pg_locks waiting ON waiting.pid=a.pid AND waiting.locktype='advisory' AND NOT waiting.granted
       JOIN pg_locks holding ON holding.pid=b.pid AND holding.locktype=waiting.locktype AND holding.granted
         AND holding.database=waiting.database AND holding.classid=waiting.classid
         AND holding.objid=waiting.objid AND holding.objsubid=waiting.objsubid
      WHERE a.datname=current_database() AND b.datname=current_database()
        AND a.application_name='cba_visibility_second'
        AND b.application_name='cba_visibility_writer'
        AND a.wait_event_type='Lock' AND a.wait_event='advisory'
        AND waiting.objsubid=1 AND waiting.mode='ExclusiveLock' AND holding.mode='ExclusiveLock'
        AND waiting.classid::bigint=((scoped_key.key >> 32) & 4294967295::bigint)
        AND waiting.objid::bigint=(scoped_key.key & 4294967295::bigint);" </dev/null)" == t ]]; then
      blocked=true; break
    fi
    if ! kill -0 "$second_pid" 2>/dev/null; then cat "$work/second" >&2; exit 1; fi
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { echo PR359_CBA_SITE_SETTLEMENT_BLOCK_NOT_OBSERVED >&2; exit 1; }
  observed="$(ordering_observe while_blocked)" || exit 1
  [[ "$observed" == '0|0|0|0|0|0' ]] || { echo "PR359_CBA_PAYMENT_ORDERING_PRECOMMIT_MISMATCH $observed" >&2; exit 1; }
  : >"$work/release"
  if ! wait "$writer_pid"; then writer_pid=; cat "$work/writer" >&2; exit 1; fi
  writer_pid=
  if ! wait "$second_pid"; then second_pid=; cat "$work/second" >&2; exit 1; fi
  second_pid=
  observed="$(ordering_observe after_serial_commits)" || exit 1
  [[ "$observed" == '2|1|1|1|2|1' ]] || { echo "PR359_CBA_PAYMENT_ORDERING_SERIAL_MISMATCH $observed" >&2; exit 1; }
  echo 'PR359_CBA_COMPOSED_A2_SITE_SETTLEMENT_SERIALIZATION_PASS; observed exact tenant/site settlement key and blocking payment backend; two real payment writers and cursor visibility'
)
