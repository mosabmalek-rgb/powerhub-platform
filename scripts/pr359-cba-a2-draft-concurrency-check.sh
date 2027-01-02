#!/usr/bin/env bash
# Actual draft bodies, independently connected sessions, synthetic local database only.
set -euo pipefail
test "${PGHOST:-}" = 127.0.0.1
test "${PGPORT:-}" = 5432
test "${PGDATABASE:-}" = pr359_runtime_integration_test
test "${GITHUB_ACTIONS:-}" = true
test "${GITHUB_REF:-}" = refs/heads/test/cba-runtime-integration-20261207
work="$(mktemp -d)"
p1= p2=
cleanup() {
  for pid in "$p1" "$p2"; do if test -n "$pid"; then kill "$pid" 2>/dev/null || :; fi; done
  rm -rf "$work"
}
trap cleanup EXIT
sql() { psql -X -w -qAt -v ON_ERROR_STOP=1 "$@"; }
aid="$(sql <<'SQL'
WITH template AS (
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
 VALUES(10,'cba two sessions','sms','payment_received','receipt') RETURNING id
)
INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,schedule_type)
SELECT 10,20,id,'cba two sessions','payment_received','automatic','none' FROM template RETURNING id;
SQL
)"
[[ "$aid" =~ ^[1-9][0-9]*$ ]]
a=00000000-0000-4000-8000-000000000011
b=00000000-0000-4000-8000-000000000012
occ=event:payment_received:concurrent-draft
run_pair() {
  local first="$1" second="$2" expected="$3"
  rm -f "$work/first" "$work/second" "$work/ready"
  # First psql stays in the open transaction until the controller sees
  # actual contention. A bounded wait prevents an orphaned test process.
  (
    printf 'BEGIN;\n%s\n' "$first"
    printf '\\o %s\nSELECT 1;\n\\o\n' "$work/ready"
    printf 'SELECT pg_sleep(10);\nCOMMIT;\n'
  ) | PGAPPNAME=cba_draft_first sql >"$work/first" 2>&1 &
  p1=$!
  for i in $(seq 1 100); do
    if test -s "$work/ready"; then break; fi
    kill -0 "$p1" 2>/dev/null || { cat "$work/first"; return 1; }
    sleep 0.1
  done
  test -s "$work/ready"
  PGAPPNAME=cba_draft_second sql -c "$second" >"$work/second" 2>&1 &
  p2=$!
  local blocked=false
  for i in $(seq 1 80); do
    if test "$(sql -c "SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE application_name='cba_draft_second' AND cardinality(pg_blocking_pids(pid))>0)")" = t; then
      blocked=true; break
    fi
    sleep 0.1
  done
  test "$blocked" = true
  wait "$p1"; p1=
  wait "$p2"; p2=
  test "$(tr -d '[:space:]' < "$work/second")" = "$expected"
}
run_pair \
 "SELECT public.powerhub_claim_unified_automation_run_v2(10,20,$aid,'$occ','$a');" \
 "SELECT public.powerhub_claim_unified_automation_run_v2(10,20,$aid,'$occ','$b');" f
grep -qx t "$work/first"
test "$(sql -c "SELECT count(*) FROM public.powerhub_message_automation_runs WHERE automation_id=$aid AND occurrence_key='$occ' AND status='processing' AND producer_attempt_id='$a'")" = 1
echo PR359_CBA_ACTUAL_DRAFT_TWO_SESSION_CLAIM_PASS
# A committed payment transition and the same transition rolled back must
# not become visible before commit, and rollback must leave no event.
sql -c "INSERT INTO public.payments(id,tenant_id,site_id,subscriber_id,invoice_id,amount,status) VALUES(800011,10,20,101,502,10,'pending'),(800012,10,20,101,502,10,'pending');"
for mode in COMMIT ROLLBACK; do
  id=800011
  if test "$mode" = ROLLBACK; then id=800012; fi
  rm -f "$work/ready"
  (
    printf 'BEGIN;\nUPDATE public.payments SET status=\x27completed\x27 WHERE id=%s;\n' "$id"
    printf '\\o %s\nSELECT 1;\n\\o\n' "$work/ready"
    printf 'SELECT pg_sleep(5);\n%s;\n' "$mode"
  ) | PGAPPNAME=cba_draft_payment sql >"$work/payment" 2>&1 &
  p1=$!
  for i in $(seq 1 100); do
    if test -s "$work/ready"; then break; fi
    kill -0 "$p1" 2>/dev/null || { cat "$work/payment"; exit 1; }
    sleep 0.1
  done
  test -s "$work/ready"
  test "$(sql -c "SELECT count(*) FROM public.powerhub_payment_completion_events_v2 WHERE payment_id=$id")" = 0
  wait "$p1"; p1=
  expected=1
  if test "$mode" = ROLLBACK; then expected=0; fi
  test "$(sql -c "SELECT count(*) FROM public.powerhub_payment_completion_events_v2 WHERE payment_id=$id")" = "$expected"
  test "$(sql -c "SELECT count(*) FROM public.powerhub_payment_completion_targets_v2 WHERE payment_id=$id AND automation_id=$aid")" = "$expected"
done
echo PR359_CBA_ACTUAL_DRAFT_PAYMENT_COMMIT_ROLLBACK_PASS

# Competing identical page replays must serialize on the same valid attempt.
# Each contender prepares a distinct token; only the first durable operation
# can retain a share link and its audit. These are synthetic fixture values.
op="automation:$aid:payment:800011"
page_sql() {
  local token_char="$1"
  cat <<SQL
SELECT public.powerhub_queue_automation_page_v2(
  10,20,$aid,'$occ','$a',1,
  jsonb_build_array(jsonb_build_object(
    'subscriber_id',101,'invoice_id',502,'payment_id',800011,
    'operation_key','$op','event_type','payment_received',
    'template_id',(SELECT template_id FROM public.powerhub_message_automations WHERE id=$aid),
    'recipient',(SELECT phone FROM public.subscribers WHERE id=101),
    'scheduled_at',now(),'link_token_hash',repeat('$token_char',64),
    'link_token_preview','ABCDEFGH',
    'payload',jsonb_build_object('operationKey','$op','automationId',$aid,
      'occurrenceKey','$occ','renderedText','synthetic concurrent receipt')
  )));
SQL
}
# Verify the preconditions so historical fixture content cannot mask duplication.
test "$(sql -c "SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND operation_key='$op'")" = 0
test "$(sql -c "SELECT count(*) FROM public.invoice_share_links WHERE token_hash IN (repeat('c',64),repeat('d',64))")" = 0
audit_before="$(sql -c "SELECT count(*) FROM public.audit_logs WHERE entity_type='invoice_share_link'")"
run_pair "$(page_sql c)" "$(page_sql d)" ''
test "$(sql -c "SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND operation_key='$op' AND payload->>'occurrenceKey'='$occ'")" = 1
test "$(sql -c "SELECT count(*) FROM public.invoice_share_links WHERE token_hash=repeat('c',64)")" = 1
test "$(sql -c "SELECT count(*) FROM public.invoice_share_links WHERE token_hash=repeat('d',64)")" = 0
test "$(sql -c "SELECT count(*) FROM public.audit_logs WHERE entity_type='invoice_share_link'")" = "$((audit_before+1))"
echo PR359_CBA_ACTUAL_DRAFT_CONCURRENT_QUEUE_REPLAY_PASS

echo 'FULL_SCHEMA_ACCEPTANCE=FALSE; CB_A_FINAL_APPROVED=FALSE'
