#!/usr/bin/env bash
# Actual two-session witness. Source only at the end of the disposable clone,
# after rollback proofs, before rename/drop. All inputs are synthetic.
cba_sms_custody_race() (
 set -Eeuo pipefail
 [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 &&
 "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]]
 [[ "$(sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND current_user='postgres' AND session_user='postgres' AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery() AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle';" </dev/null)" == t ]]
 local race_dir first_pid= second_pid= scope tenant site actor sub account n round
 race_dir="$(mktemp -d)"
 cleanup() {
  local rc=$?
  trap - EXIT
  : >"$race_dir/abort"
  if [[ -n "$first_pid" ]]; then wait "$first_pid" || :; fi
  if [[ -n "$second_pid" ]]; then wait "$second_pid" || :; fi
  rm -rf -- "$race_dir"
  exit "$rc"
 }
 trap cleanup EXIT
 scope="$(sql -qAt -c "SELECT t.id,s.id,u.id,b.id FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id JOIN public.subscribers b ON b.tenant_id=t.id AND b.site_id=s.id CROSS JOIN public.users u WHERE t.slug='cba-a2-vis-fixture' AND b.phone='0000000122' AND u.email='cba-baseline-author@example.invalid' AND u.platform_role='platform_admin' AND u.account_status='active';" </dev/null)"
 [[ "$scope" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|[1-9][0-9]*\|[1-9][0-9]*$ ]]
 IFS='|' read -r tenant site actor sub <<<"$scope"
 [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT FROM public.tenant_tweetsms_accounts WHERE tenant_id=$tenant) AND NOT EXISTS(SELECT FROM public.notification_messages WHERE tenant_id=$tenant AND (operation_key LIKE 'cba-sms-custody-race:%' OR (channel='sms' AND status IN ('processing','needs_review') AND provider_request_started_at IS NOT NULL)));" </dev/null)" == t ]]
 # Exact reviewed overlays only. These have independent input/output body
 # pins and exact metadata preservation assertions; never install live.
 {
  printf 'BEGIN ISOLATION LEVEL READ COMMITTED;\n'
  cat supabase/tests/fixtures/pr359_cba_sms_provider_config_lease_candidate.sql
  cat supabase/tests/fixtures/pr359_cba_sms_started_config_custody_candidate.sql
  printf '\nCOMMIT;\n'
 } | sql -qAt
 account="$(sql -qAt -c "INSERT INTO public.tenant_tweetsms_accounts(tenant_id,api_endpoint,credential_ciphertext,credential_iv,sender_name,monthly_limit,is_active,last_tested_at) VALUES($tenant,'https://sms.invalid','synthetic-race-old','synthetic-race-iv','RACE_OLD',100,true,now()) RETURNING id;" </dev/null)"
 [[ "$account" =~ ^[1-9][0-9]*$ ]]
 await_ready() {
  local i
  for ((i=0;i<120;i++)); do
   [[ "$(sql -qAt -c "SELECT EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_sms_custody_first' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]] && return
   kill -0 "$first_pid" 2>/dev/null || { cat "$race_dir/first" >&2; return 1; }
   sleep .05
  done
  return 1
 }
 await_block() {
  local i
  for ((i=0;i<120;i++)); do
   [[ "$(sql -qAt -c "SELECT EXISTS(SELECT FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid)) WHERE a.datname=current_database() AND b.datname=current_database() AND a.application_name='cba_sms_custody_second' AND b.application_name='cba_sms_custody_first' AND a.wait_event_type='Lock' AND pg_blocking_pids(a.pid)=ARRAY[b.pid]);" </dev/null)" == t ]] && return
   kill -0 "$second_pid" 2>/dev/null || { cat "$race_dir/second" >&2; return 1; }
   sleep .05
  done
  return 1
 }
 await_expiry() {
  local i
  for ((i=0;i<240;i++)); do
   [[ "$(sql -qAt -c "SELECT COALESCE(sms_dispatch_lease_until<=clock_timestamp(),false) FROM public.tenant_tweetsms_accounts WHERE id=$account AND tenant_id=$tenant AND sms_dispatch_lease_notification_id=$n;" </dev/null)" == t ]] && return
   sleep .05
  done
  return 1
 }
 join_pair() {
  : >"$race_dir/release"
  if ! wait "$first_pid"; then first_pid=; cat "$race_dir/first" >&2; return 1; fi
  first_pid=
  if ! wait "$second_pid"; then second_pid=; cat "$race_dir/second" >&2; return 1; fi
  second_pid=
 }
 seed() {
  round="$1"
  n="$(sql -qAt -c "INSERT INTO public.notification_messages(tenant_id,site_id,subscriber_id,channel,event_type,recipient,status,attempts,lease_until,send_type,operation_key,payload) VALUES($tenant,$site,$sub,'sms','manual','0000000000','processing',1,clock_timestamp()+interval '10 minutes','manual','cba-sms-custody-race:$round',jsonb_build_object('renderedText','Synthetic race')) RETURNING id;" </dev/null)"
  [[ "$n" =~ ^[1-9][0-9]*$ ]]
  sql -qAt -c "UPDATE public.tenant_tweetsms_accounts SET sms_dispatch_lease_notification_id=$n,sms_dispatch_lease_until=clock_timestamp()+interval '8 seconds' WHERE id=$account AND tenant_id=$tenant;" </dev/null
 }
 audit_count() { sql -qAt -c "SELECT count(*) FROM public.audit_logs WHERE tenant_id=$tenant;" </dev/null; }
 account_snapshot() { sql -qAt -c "SELECT encode(sha256(convert_to(to_jsonb(a)::text,'UTF8')),'hex') FROM public.tenant_tweetsms_accounts a WHERE id=$account AND tenant_id=$tenant;" </dev/null; }
 start_rpc() { printf 'SELECT public.powerhub_mark_sms_provider_request_started(%s,%s,1);\n' "$actor" "$n"; }
 save_rpc() { printf "SELECT count(*) FROM public.powerhub_save_tenant_tweetsms_account(%s,%s,'https://new-race.invalid','synthetic-race-new','synthetic-race-newiv','RACE_NEW',100,true);\n" "$actor" "$tenant"; }
 # Case 1: mark-start obtains and holds account lock. Save starts AFTER
 # lease expiry, waits on that session, then observes the newly committed marker.
 seed mark-first
 local pre_audit pre_account
 pre_audit="$(audit_count)"; pre_account="$(account_snapshot)"
 cba_hold_until_observed "$race_dir" COMMIT >"$race_dir/first" 2>&1 <<SQL &
BEGIN ISOLATION LEVEL READ COMMITTED;
SET LOCAL statement_timeout='35s';
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_sms_custody_first';
$(start_rpc)
SQL
 first_pid=$!
 await_ready
 await_expiry
 sql -qAt >"$race_dir/second" 2>&1 <<SQL &
BEGIN ISOLATION LEVEL READ COMMITTED;
SET LOCAL statement_timeout='35s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_sms_custody_second';
DO \$proof\$ BEGIN
 BEGIN
  PERFORM * FROM public.powerhub_save_tenant_tweetsms_account($actor,$tenant,'https://new-race.invalid','synthetic-race-new','synthetic-race-newiv','RACE_NEW',100,true);
  RAISE EXCEPTION 'CB_A_MARK_FIRST_SAVE_ACCEPTED';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'TWEETSMS_DISPATCH_LEASE_ACTIVE' THEN RAISE; END IF;
 END;
 RAISE NOTICE 'mark-first-save-denied';
END \$proof\$;
COMMIT;
SQL
 second_pid=$!
 await_block
 join_pair
 grep -Fxq t "$race_dir/first"
 grep -Fq 'NOTICE:  mark-first-save-denied' "$race_dir/second"
 [[ "$(account_snapshot)" == "$pre_account" && "$(audit_count)" == "$((pre_audit+1))" ]]
 [[ "$(sql -qAt -c "SELECT status='processing' AND provider_request_started_at IS NOT NULL AND attempts=1 FROM public.notification_messages WHERE id=$n AND tenant_id=$tenant;" </dev/null)" == t ]]
 [[ "$(sql -qAt -c "SELECT count(*) FROM public.audit_logs WHERE tenant_id=$tenant AND entity_type='notification_message' AND entity_id='$n' AND action='sms_provider_request_started';" </dev/null)" == 1 ]]
 echo 'PR359_CBA_SMS_MARK_FIRST_CONFIG_DENIED_PASS exact_blocker=true marker_committed=true after_expiry=true config_unchanged=true provider_calls=0 hosted=false'
 # Explicit synthetic review resolves the first attempt, preserving
 # terminal marker. No provider request or provider-outcome proof.
 sql -qAt -c "UPDATE public.notification_messages SET status='needs_review' WHERE id=$n AND tenant_id=$tenant AND status='processing'; SET ROLE service_role; SELECT * FROM public.powerhub_resolve_sms_needs_review($actor,$n,'submitted','synthetic witness only');" </dev/null
 [[ "$(sql -qAt -c "SELECT status='submitted' AND provider_request_started_at IS NOT NULL FROM public.notification_messages WHERE id=$n AND tenant_id=$tenant;" </dev/null)" == t ]]
 # Case 2: configuration session locks account BEFORE expiry. Worker
 # locks its notification and waits on account. The holder invokes actual
 # save after expiry, without a started marker. Mark must recheck current
 # wall clock AFTER taking the account lock, not stale statement/txn time.
 rm -f "$race_dir/release"
 seed save-first
 pre_audit="$(audit_count)"
 {
 cat <<SQL
BEGIN ISOLATION LEVEL READ COMMITTED;
SET LOCAL statement_timeout='35s';
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_sms_custody_first';
SELECT id FROM public.tenant_tweetsms_accounts WHERE id=$account AND tenant_id=$tenant FOR UPDATE;
SQL
 deadline=$((SECONDS+25))
 while [[ ! -e "$race_dir/release" && ! -e "$race_dir/abort" && "$SECONDS" -lt "$deadline" ]]; do sleep .05; done
 if [[ -f "$race_dir/release" && ! -e "$race_dir/abort" ]]; then
  save_rpc
  printf 'COMMIT;\n'
 else
  printf 'ROLLBACK;\n'
  exit 1
 fi
 } | sql -qAt >"$race_dir/first" 2>&1 &
 first_pid=$!
 await_ready
 [[ "$(sql -qAt -c "SELECT sms_dispatch_lease_until>clock_timestamp() FROM public.tenant_tweetsms_accounts WHERE id=$account;" </dev/null)" == t ]]
 sql -qAt >"$race_dir/second" 2>&1 <<SQL &
BEGIN ISOLATION LEVEL READ COMMITTED;
SET LOCAL statement_timeout='35s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_sms_custody_second';
DO \$proof\$ BEGIN
 BEGIN
  PERFORM public.powerhub_mark_sms_provider_request_started($actor,$n,1);
  RAISE EXCEPTION 'CB_A_SAVE_FIRST_MARK_ACCEPTED';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'SMS_DISPATCH_LEASE_LOST' THEN RAISE; END IF;
 END;
 RAISE NOTICE 'save-first-mark-denied';
END \$proof\$;
COMMIT;
SQL
 second_pid=$!
 await_block
 # Prove worker was already blocked before expiry, then hold until wall
 # clock crosses it. Failure to observe either boundary fails the test.
 [[ "$(sql -qAt -c "SELECT sms_dispatch_lease_until>clock_timestamp() FROM public.tenant_tweetsms_accounts WHERE id=$account;" </dev/null)" == t ]]
 await_expiry
 [[ "$(sql -qAt -c "SELECT EXISTS(SELECT FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid)) WHERE a.datname=current_database() AND b.datname=current_database() AND a.application_name='cba_sms_custody_second' AND b.application_name='cba_sms_custody_first' AND a.wait_event_type='Lock');" </dev/null)" == t ]]
 join_pair
 grep -Fxq 1 "$race_dir/first"
 grep -Fq 'NOTICE:  save-first-mark-denied' "$race_dir/second"
 [[ "$(audit_count)" == "$((pre_audit+1))" ]]
 [[ "$(sql -qAt -c "SELECT status='processing' AND provider_request_started_at IS NULL AND attempts=1 FROM public.notification_messages WHERE id=$n AND tenant_id=$tenant;" </dev/null)" == t ]]
 [[ "$(sql -qAt -c "SELECT sender_name='RACE_NEW' AND NOT is_active AND api_endpoint='https://new-race.invalid' FROM public.tenant_tweetsms_accounts WHERE id=$account AND tenant_id=$tenant;" </dev/null)" == t ]]
 [[ "$(sql -qAt -c "SELECT count(*) FROM public.audit_logs WHERE tenant_id=$tenant AND entity_type='notification_message' AND entity_id='$n' AND action='sms_provider_request_started';" </dev/null)" == 0 ]]
 echo 'PR359_CBA_SMS_CONFIG_FIRST_MARK_DENIED_PASS blocked_before_expiry=true exact_blocker=true after_expiry=true config_committed=true marker_absent=true provider_calls=0 hosted=false'
 # The enclosing disposable-clone trap drops all synthetic records and
 # scoped function overlays. No archive or live restore is modified.
)
