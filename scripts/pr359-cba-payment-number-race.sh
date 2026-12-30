#!/usr/bin/env bash
# Observe the original conflicting rank without inducing deadlock; then use
# actual RPCs with equal payment numbers in both arrival orders on the clone.
cba_payment_number_race() (
 set -Eeuo pipefail
 [[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 && "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]]
 [[ "$(sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND current_user='postgres' AND session_user='postgres' AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery() AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle';" </dev/null)" == t ]]
 local work gate h= w= scope tenant site actor account sub number op1 op2 hashkey before holder_sql winner loser
 work=$(mktemp -d);gate="$work/gate";mkdir "$gate"
 cleanup(){ local rc=$?;trap - EXIT; : >"$gate/abort"; [[ -z "$h" ]]||wait "$h"||:; [[ -z "$w" ]]||wait "$w"||:; rm -rf -- "$work"; exit "$rc"; }
 trap cleanup EXIT
 # Use a dedicated synthetic tenant/site to avoid existing credit and locked
 # periods from other restored families.
 scope=$(sql -qAt <<'SQL'
BEGIN;
DO $seed$
DECLARE t bigint;s bigint;actor bigint;a bigint;pkg text;
BEGIN
 SELECT package_code INTO STRICT pkg FROM public.tenants WHERE slug='cba-correction-race-fixture';
 SELECT id INTO STRICT actor FROM public.users WHERE email='cba-correction-race-maker@example.invalid' AND account_status='active';
 IF EXISTS(SELECT FROM public.tenants WHERE slug='cba-payment-number-witness') THEN RAISE EXCEPTION 'PAYMENT_NUMBER_SEED_COLLISION';END IF;
 INSERT INTO public.tenants(name,slug,status,package_code)
 VALUES('CB-A payment number witness','cba-payment-number-witness','active',pkg) RETURNING id INTO t;
 INSERT INTO public.tenant_subscriptions(tenant_id,package_code,status,billing_cycle,started_at,ends_at,auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
 VALUES(t,pkg,'active','monthly',now()-interval '1 day',now()+interval '20 days',false,0,NULL,false,NULL);
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
 VALUES(t,'subscriber_management','enabled','unlimited',NULL);
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status) VALUES(t,actor,'owner',true,'active');
 INSERT INTO public.sites(tenant_id,name,code,status) VALUES(t,'CB-A payment number site','CBA-NUMBER-WITNESS','active') RETURNING id INTO s;
 INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active) VALUES(t,s,actor,'owner',true);
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active) VALUES(t,'CB-A payment number cash','cash',0,'#64748b',true) RETURNING id INTO a;
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(t,a,s);
END $seed$;
SELECT t.id,s.id,u.id,a.id FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id JOIN public.company_accounts a ON a.tenant_id=t.id JOIN public.tenant_members m ON m.tenant_id=t.id JOIN public.users u ON u.id=m.user_id JOIN public.staff_profiles p ON p.user_id=u.id AND p.tenant_id=t.id AND p.site_id=s.id WHERE t.slug='cba-payment-number-witness' AND u.email='cba-correction-race-maker@example.invalid' AND m.role='owner' AND m.is_active AND m.membership_status='active' AND p.role='owner' AND p.is_active AND a.name='CB-A payment number cash' AND a.account_type='cash' AND a.is_active;
COMMIT;
SQL
 )
 [[ "$scope" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|[1-9][0-9]*\|[1-9][0-9]*$ ]]
 IFS='|' read -r tenant site actor account <<<"$scope"
 [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT FROM public.subscribers WHERE tenant_id=$tenant AND phone='0000000778');" </dev/null)" == t ]]
 sub=$(sql -qAt -c "SET ROLE service_role; SELECT subscriber_id FROM public.powerhub_create_subscriber($tenant,$site,$actor,'CB-A payment number witness','0000000778',NULL,NULL,'residential',gen_random_uuid(),9999);" </dev/null)
 [[ "$sub" =~ ^[1-9][0-9]*$ ]]
 uuid(){ sql -qAt -c 'SELECT gen_random_uuid()' </dev/null; }
 begin_case(){ rm -f "$gate/release" "$gate/abort"; number="CBA-NUM-$(uuid)";op1=$(uuid);op2=$(uuid);[[ "$number" =~ ^CBA-NUM-[0-9a-f-]{36}$ && "$op1" =~ ^[0-9a-f-]{36}$ && "$op2" =~ ^[0-9a-f-]{36}$ && "$op1" != "$op2" ]]; hashkey="l.locktype='advisory' AND l.objsubid=1 AND l.classid::bigint=((hashtext('$number')::bigint >> 32)&4294967295) AND l.objid::bigint=(hashtext('$number')::bigint&4294967295)"; before=$(sql -qAt -c "SELECT count(*) FROM public.audit_logs WHERE tenant_id=$tenant;" </dev/null); }
 payment_sql(){ local kind_rpc=$1 op=$2; if [[ "$kind_rpc" == payment ]]; then printf "public.powerhub_create_payment(%s,%s,%s,%s,NULL,'%s',10,'cash',%s,NULL,NULL,NULL,NULL,NULL,NULL,'%s'::uuid)" "$tenant" "$site" "$actor" "$sub" "$number" "$account" "$op"; else printf "public.powerhub_record_security_deposit_receipt(%s,%s,%s,%s,'%s',10,%s,'cash',NULL,'%s'::uuid)" "$tenant" "$site" "$actor" "$sub" "$number" "$account" "$op"; fi; }
 await_ready(){ local i;for ((i=0;i<150;i++));do [[ "$(sql -qAt -c "SELECT EXISTS(SELECT FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_number_holder' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]] && return; kill -0 "$h" 2>/dev/null||{ cat "$work/holder" >&2;return 1; };sleep .05;done;cat "$work/holder" >&2;return 1; }
 await_wait(){ local pred=$1 i;for ((i=0;i<150;i++));do [[ "$(sql -qAt -c "SELECT EXISTS(SELECT FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid)) WHERE a.datname=current_database() AND b.datname=current_database() AND a.application_name='cba_number_waiter' AND b.application_name='cba_number_holder' AND a.wait_event_type='Lock' AND pg_blocking_pids(a.pid)=ARRAY[b.pid] AND ($pred));" </dev/null)" == t ]] && return; kill -0 "$w" 2>/dev/null||{ cat "$work/waiter" >&2;return 1; };sleep .05;done;cat "$work/waiter" >&2;return 1; }
 finish_pair(){ : >"$gate/release";if ! wait "$h";then h=;cat "$work/holder" >&2;return 1;fi;h=;if ! wait "$w";then w=;cat "$work/waiter" >&2;return 1;fi;w=; }
 no_rows(){ [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT FROM public.payments WHERE payment_no='$number' OR client_operation_id IN('$op1','$op2')) AND NOT EXISTS(SELECT FROM public.offline_sync_operations WHERE client_operation_id IN('$op1','$op2')) AND (SELECT count(*) FROM public.audit_logs WHERE tenant_id=$tenant)=$before;" </dev/null)" == t ]]; }
 # Legacy: same payment number key observed in opposite resource order.
 begin_case
 holder_sql="SELECT id FROM public.subscribers WHERE id=$sub AND tenant_id=$tenant FOR UPDATE;"
 cba_hold_until_observed "$gate" ROLLBACK >"$work/holder" 2>&1 <<SQL &
BEGIN ISOLATION LEVEL READ COMMITTED;SET LOCAL statement_timeout='40s';SET LOCAL idle_in_transaction_session_timeout='40s';SET LOCAL application_name='cba_number_holder';
$holder_sql
SQL
 h=$!;await_ready
 sql -qAt >"$work/waiter" 2>&1 <<SQL &
BEGIN ISOLATION LEVEL READ COMMITTED;SET LOCAL statement_timeout='40s';SET LOCAL ROLE service_role;SET LOCAL application_name='cba_number_waiter';
SELECT * FROM $(payment_sql payment "$op2");ROLLBACK;
SQL
 w=$!;await_wait "EXISTS(SELECT FROM pg_locks l WHERE l.pid=a.pid AND l.granted AND $hashkey)";finish_pair;no_rows
 begin_case
 cba_hold_until_observed "$gate" ROLLBACK >"$work/holder" 2>&1 <<SQL &
BEGIN ISOLATION LEVEL READ COMMITTED;SET LOCAL statement_timeout='40s';SET LOCAL idle_in_transaction_session_timeout='40s';SET LOCAL application_name='cba_number_holder';SELECT pg_advisory_xact_lock(hashtext('$number'));
SQL
 h=$!;await_ready
 sql -qAt >"$work/waiter" 2>&1 <<SQL &
BEGIN ISOLATION LEVEL READ COMMITTED;SET LOCAL statement_timeout='40s';SET LOCAL ROLE service_role;SET LOCAL application_name='cba_number_waiter';SELECT * FROM $(payment_sql receipt "$op2");ROLLBACK;
SQL
 w=$!;await_wait "EXISTS(SELECT FROM pg_locks l WHERE l.pid=a.pid AND NOT l.granted AND $hashkey)"
 sql -qAt <<SQL
BEGIN;DO \$probe\$ BEGIN
 BEGIN PERFORM id FROM public.subscribers WHERE id=$sub AND tenant_id=$tenant FOR UPDATE NOWAIT;RAISE EXCEPTION 'PAYMENT_NUMBER_SUBSCRIBER_NOT_HELD';EXCEPTION WHEN lock_not_available THEN NULL;END;
 BEGIN PERFORM id FROM public.company_accounts WHERE id=$account AND tenant_id=$tenant FOR UPDATE NOWAIT;RAISE EXCEPTION 'PAYMENT_NUMBER_ACCOUNT_NOT_HELD';EXCEPTION WHEN lock_not_available THEN NULL;END;
END \$probe\$;ROLLBACK;
SQL
 finish_pair;no_rows
 echo 'PR359_CBA_PAYMENT_NUMBER_LEGACY_INVERSION_PASS ordinary_number_before_subscriber=true receipt_subscriber_account_before_number=true exact_pids=true rollback=true global_order=false'
 { printf 'BEGIN;\n';cat supabase/tests/fixtures/pr359_cba_payment_number_rank_candidate.sql;printf '\nCOMMIT;\n'; }|sql -qAt
 # Repaired pair: winner obtains shared subscriber/account/number; follower waits before key.
 for winner in payment receipt;do
  [[ "$winner" == payment ]]&&loser=receipt||loser=payment
  begin_case
  cba_hold_until_observed "$gate" COMMIT >"$work/holder" 2>&1 <<SQL &
BEGIN ISOLATION LEVEL READ COMMITTED;SET LOCAL statement_timeout='40s';SET LOCAL idle_in_transaction_session_timeout='40s';SET LOCAL ROLE service_role;SET LOCAL application_name='cba_number_holder';SELECT * FROM $(payment_sql "$winner" "$op1");
SQL
  h=$!;await_ready
  sql -qAt >"$work/waiter" 2>&1 <<SQL &
BEGIN ISOLATION LEVEL READ COMMITTED;SET LOCAL statement_timeout='40s';SET LOCAL ROLE service_role;SET LOCAL application_name='cba_number_waiter';DO \$proof\$ BEGIN
 BEGIN PERFORM * FROM $(payment_sql "$loser" "$op2");RAISE EXCEPTION 'PAYMENT_NUMBER_DUPLICATE_ACCEPTED';EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'DUPLICATE_PAYMENT_NO' THEN RAISE;END IF;END;
 RAISE NOTICE 'PAYMENT_NUMBER_DUPLICATE_DOMAIN_DENIED';END \$proof\$;ROLLBACK;
SQL
  w=$!;await_wait "NOT EXISTS(SELECT FROM pg_locks l WHERE l.pid=a.pid AND $hashkey) AND EXISTS(SELECT FROM pg_locks l WHERE l.pid=b.pid AND l.granted AND $hashkey)"
  finish_pair;grep -Fq 'PAYMENT_NUMBER_DUPLICATE_DOMAIN_DENIED' "$work/waiter"
  local payment_id replay_count expected_balance
  [[ "$winner" == payment ]] && expected_balance=available_credit || expected_balance=security_deposit
  payment_id=$(sql -qAt -c "SELECT id FROM public.payments WHERE tenant_id=$tenant AND subscriber_id=$sub AND payment_no='$number' AND client_operation_id='$op1' AND amount=10;" </dev/null);[[ "$payment_id" =~ ^[1-9][0-9]*$ ]]
  [[ "$(sql -qAt -c "SELECT count(*)=1 FROM public.payments WHERE payment_no='$number';" </dev/null)" == t ]]
  [[ "$(sql -qAt -c "SELECT (SELECT count(*) FROM public.account_transactions WHERE related_payment_id=$payment_id AND amount=10)=1 AND (SELECT count(*) FROM public.subscriber_balance_ledger WHERE payment_id=$payment_id AND amount=10 AND direction='credit' AND balance_type='$expected_balance' AND entry_type='receipt')=1 AND NOT EXISTS(SELECT FROM public.offline_sync_operations WHERE client_operation_id='$op2');" </dev/null)" == t ]]
  replay_count=$(sql -qAt -c "SELECT count(*) FROM public.audit_logs WHERE tenant_id=$tenant;" </dev/null)
  [[ "$(sql -qAt -c "SET ROLE service_role;SELECT payment_id::text||'|'||replayed::text FROM $(payment_sql "$winner" "$op1");" </dev/null)" == "$payment_id|true" ]]
  [[ "$(sql -qAt -c "SELECT (SELECT count(*) FROM public.account_transactions WHERE related_payment_id=$payment_id)=1 AND (SELECT count(*) FROM public.subscriber_balance_ledger WHERE payment_id=$payment_id)=1 AND (SELECT count(*) FROM public.audit_logs WHERE tenant_id=$tenant)=$replay_count;" </dev/null)" == t ]]
 done
 echo 'PR359_CBA_PAYMENT_NUMBER_SAME_RANK_PASS both_start_orders=true follower_waits_before_number=true duplicate_domain=true exact_replay=true one_payment_movement_ledger=true discount_refund_concurrency_unproven=true global_order=false'
 # Additional real call pairs. Separate subscriber per operation: receipt-first
 # must not invalidate refund's expected deposit balance before it waits.
 local family seq=780 receipt_sub target_sub invoice total seed_op seed_no pid after expected_audit cash_type cash_amt
 fresh_sub(){ local phone;phone=$(printf '%010d' "$1");sql -qAt -c "SET ROLE service_role;SELECT subscriber_id FROM public.powerhub_create_subscriber($tenant,$site,$actor,'CB-A number additional $1','$phone',NULL,NULL,'residential',gen_random_uuid(),9999);" </dev/null; }
 ext_setup(){
  receipt_sub=$(fresh_sub "$seq");seq=$((seq+1));target_sub=$(fresh_sub "$seq");seq=$((seq+1));
  [[ "$receipt_sub" =~ ^[1-9][0-9]*$ && "$target_sub" =~ ^[1-9][0-9]*$ && "$receipt_sub" != "$target_sub" ]]
  case "$family" in discount) total=80;; refund) total=10;; apply) total=40;; esac
  invoice=$(sql -qAt -c "SET ROLE service_role;INSERT INTO public.invoices(tenant_id,site_id,subscriber_id,invoice_no,billing_period,due_date,previous_reading,current_reading,consumption_kwh,price_per_kwh,total_amount,paid_amount,balance_due,status,created_by_user_id,cycle_start_at,cycle_end_at,tax_amount,credit_applied_amount) VALUES($tenant,$site,$target_sub,'CBA-NUM-INV-$target_sub',to_char(now(),'YYYY-MM'),now()+interval '10 days',10,20,10,$total::numeric/10,$total,0,$total,'issued',$actor,now()-interval '1 hour',now(),0,0) RETURNING id;" </dev/null)
  [[ "$invoice" =~ ^[1-9][0-9]*$ ]]
  sql -qAt -c "SET ROLE service_role; INSERT INTO public.invoice_lines(tenant_id,invoice_id,line_type,description,quantity,unit_price,amount,display_order) VALUES($tenant,$invoice,'energy','Synthetic energy charge',10,$total::numeric/10,$total,1);" </dev/null
  if [[ "$family" != discount ]];then
   seed_op=$(uuid);seed_no="CBA-NUM-SEED-$seed_op"
   [[ "$(sql -qAt -c "SET ROLE service_role;SELECT (payment_id IS NOT NULL AND NOT replayed) FROM public.powerhub_record_security_deposit_receipt($tenant,$site,$actor,$target_sub,'$seed_no',30,$account,'cash',NULL,'$seed_op'::uuid);" </dev/null)" == t ]]
  fi
  begin_case
 }
 ext_sql(){ local family_rpc=$1 op=$2;case "$family_rpc" in
  receipt) printf "public.powerhub_record_security_deposit_receipt(%s,%s,%s,%s,'%s',10,%s,'cash',NULL,'%s'::uuid)" "$tenant" "$site" "$actor" "$receipt_sub" "$number" "$account" "$op";;
  discount) printf "public.powerhub_create_payment_with_discount(%s,%s,%s,%s,%s,'%s',10,'cash',%s,NULL,NULL,NULL,NULL,NULL,NULL,'%s'::uuid,5,'Synthetic manual discount')" "$tenant" "$site" "$actor" "$target_sub" "$invoice" "$number" "$account" "$op";;
  refund|apply) printf "public.powerhub_refund_subscriber_security_deposit(%s,%s,%s,%s,30,'%s',%s,'cash',NULL,'%s'::uuid,false)" "$tenant" "$site" "$actor" "$target_sub" "$number" "$account" "$op";;
 esac; }
 # Snapshot full relevant scoped rows, not merely counts, across exact replay.
 ext_snapshot(){ sql -qAt -c "SELECT md5(jsonb_build_array((SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE tenant_id=$tenant),(SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.account_transactions a WHERE tenant_id=$tenant),(SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE tenant_id=$tenant),(SELECT jsonb_agg(to_jsonb(i) ORDER BY i.id) FROM public.invoices i WHERE tenant_id=$tenant),(SELECT jsonb_agg(to_jsonb(il) ORDER BY il.id) FROM public.invoice_lines il WHERE tenant_id=$tenant),(SELECT jsonb_agg(to_jsonb(b) ORDER BY b.id) FROM public.billing_adjustments b WHERE tenant_id=$tenant),(SELECT jsonb_agg(to_jsonb(o) ORDER BY o.id) FROM public.offline_sync_operations o WHERE tenant_id=$tenant),(SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.audit_logs x WHERE tenant_id=$tenant))::text);" </dev/null; }
 for family in discount refund;do for winner in "$family" receipt;do
  [[ "$winner" == receipt ]]&&loser=$family||loser=receipt
  ext_setup
  cba_hold_until_observed "$gate" COMMIT >"$work/holder" 2>&1 <<SQL &
BEGIN ISOLATION LEVEL READ COMMITTED;SET LOCAL statement_timeout='40s';SET LOCAL idle_in_transaction_session_timeout='40s';SET LOCAL ROLE service_role;SET LOCAL application_name='cba_number_holder';SELECT * FROM $(ext_sql "$winner" "$op1");
SQL
  h=$!;await_ready
  sql -qAt >"$work/waiter" 2>&1 <<SQL &
BEGIN ISOLATION LEVEL READ COMMITTED;SET LOCAL statement_timeout='40s';SET LOCAL ROLE service_role;SET LOCAL application_name='cba_number_waiter';DO \$proof\$ BEGIN
 BEGIN PERFORM * FROM $(ext_sql "$loser" "$op2");RAISE EXCEPTION 'PAYMENT_NUMBER_DUPLICATE_ACCEPTED';EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'DUPLICATE_PAYMENT_NO' THEN RAISE;END IF;END;
 RAISE NOTICE 'PAYMENT_NUMBER_DUPLICATE_DOMAIN_DENIED';END \$proof\$;ROLLBACK;
SQL
  w=$!;await_wait "NOT EXISTS(SELECT FROM pg_locks l WHERE l.pid=a.pid AND $hashkey) AND EXISTS(SELECT FROM pg_locks l WHERE l.pid=b.pid AND l.granted AND $hashkey)"
  # Distinct subscribers isolate the account edge. The blocked follower holds
  # its own subscriber row (confirmed NOWAIT), not merely a generic wait.
  local follower_sub=$target_sub; [[ "$loser" == receipt ]] && follower_sub=$receipt_sub
  sql -qAt <<SQL
BEGIN;DO \$probe\$ BEGIN
 BEGIN PERFORM id FROM public.subscribers WHERE id=$follower_sub AND tenant_id=$tenant FOR UPDATE NOWAIT;RAISE EXCEPTION 'PAYMENT_NUMBER_FOLLOWER_SUBSCRIBER_NOT_HELD';EXCEPTION WHEN lock_not_available THEN NULL;END;
 BEGIN PERFORM id FROM public.company_accounts WHERE id=$account AND tenant_id=$tenant FOR UPDATE NOWAIT;RAISE EXCEPTION 'PAYMENT_NUMBER_SHARED_ACCOUNT_NOT_HELD';EXCEPTION WHEN lock_not_available THEN NULL;END;
 END \$probe\$;ROLLBACK;
SQL
  finish_pair;grep -Fq 'PAYMENT_NUMBER_DUPLICATE_DOMAIN_DENIED' "$work/waiter"
  case "$winner" in receipt) cash_type=deposit;cash_amt=10;expected_audit=1;; discount) cash_type=collection;cash_amt=10;expected_audit=2;; refund) cash_type=withdrawal;cash_amt=20;expected_audit=2;; esac
  pid=$(sql -qAt -c "SELECT id FROM public.payments WHERE tenant_id=$tenant AND payment_no='$number' AND client_operation_id='$op1' AND amount=$cash_amt;" </dev/null); [[ "$pid" =~ ^[1-9][0-9]*$ ]]
  [[ "$(sql -qAt -c "SELECT (SELECT count(*) FROM public.payments WHERE payment_no='$number')=1 AND (SELECT count(*) FROM public.account_transactions WHERE related_payment_id=$pid AND account_id=$account AND transaction_type='$cash_type' AND amount=$cash_amt)=1 AND (SELECT count(*) FROM public.account_transactions WHERE related_payment_id=$pid)=1 AND (SELECT count(*) FROM public.audit_logs WHERE tenant_id=$tenant)=$before+$expected_audit AND NOT EXISTS(SELECT FROM public.offline_sync_operations WHERE client_operation_id='$op2') AND NOT EXISTS(SELECT FROM public.payments WHERE client_operation_id='$op2');" </dev/null)" == t ]]
  case "$winner" in
   discount)
    [[ "$(sql -qAt -c "SELECT EXISTS(SELECT FROM public.invoices WHERE id=$invoice AND total_amount=75 AND discount_amount=5 AND paid_amount=10 AND balance_due=65 AND credit_applied_amount=0 AND status='partially_paid') AND (SELECT count(*) FROM public.billing_adjustments WHERE invoice_id=$invoice AND adjustment_type='manual_collection_discount' AND amount=5 AND state='applied')=1 AND (SELECT count(*) FROM public.invoice_lines WHERE invoice_id=$invoice AND line_type='discount' AND amount=5)=1 AND (SELECT count(*) FROM public.invoice_lines WHERE invoice_id=$invoice)=2 AND NOT EXISTS(SELECT FROM public.subscriber_balance_ledger WHERE payment_id=$pid);" </dev/null)" == t ]];;
   refund)
    [[ "$(sql -qAt -c "SELECT EXISTS(SELECT FROM public.invoices WHERE id=$invoice AND total_amount=10 AND paid_amount=0 AND balance_due=0 AND credit_applied_amount=10 AND status='paid') AND (SELECT count(*) FROM public.billing_adjustments WHERE invoice_id=$invoice AND adjustment_type='security_deposit_applied' AND amount=10 AND state='applied')=1 AND (SELECT count(*) FROM public.invoice_lines WHERE invoice_id=$invoice AND amount=-10)=1 AND (SELECT count(*) FROM public.invoice_lines WHERE invoice_id=$invoice)=2 AND (SELECT count(*) FROM public.subscriber_balance_ledger WHERE subscriber_id=$target_sub AND balance_type='security_deposit' AND entry_type='application' AND direction='debit' AND amount=10 AND invoice_id=$invoice)=1 AND (SELECT count(*) FROM public.subscriber_balance_ledger WHERE subscriber_id=$target_sub AND payment_id=$pid AND entry_type='refund' AND direction='debit' AND amount=20)=1 AND (SELECT sum(CASE WHEN direction='credit' THEN amount ELSE -amount END) FROM public.subscriber_balance_ledger WHERE subscriber_id=$target_sub AND balance_type='security_deposit')=0;" </dev/null)" == t ]];;
   receipt)
    [[ "$(sql -qAt -c "SELECT EXISTS(SELECT FROM public.invoices WHERE id=$invoice AND total_amount=$total AND discount_amount=0 AND paid_amount=0 AND balance_due=$total AND credit_applied_amount=0 AND status='issued') AND NOT EXISTS(SELECT FROM public.billing_adjustments WHERE invoice_id=$invoice) AND (SELECT count(*) FROM public.invoice_lines WHERE invoice_id=$invoice)=1 AND EXISTS(SELECT FROM public.invoice_lines WHERE invoice_id=$invoice AND line_type='energy' AND amount=$total) AND NOT EXISTS(SELECT FROM public.subscriber_balance_ledger WHERE subscriber_id=$target_sub AND direction='debit') AND (SELECT count(*) FROM public.subscriber_balance_ledger WHERE payment_id=$pid AND subscriber_id=$receipt_sub AND balance_type='security_deposit' AND entry_type='receipt' AND direction='credit' AND amount=10)=1;" </dev/null)" == t ]];;
  esac
  after=$(ext_snapshot)
  if [[ "$winner" == refund ]];then
   [[ "$(sql -qAt -c "SET ROLE service_role;SELECT (payment_id=$pid AND replayed AND security_deposit_balance=0 AND applied_to_invoices=10 AND refunded_amount=20 AND remaining_outstanding=0 AND NOT terminated AND NOT termination_blocked) FROM $(ext_sql "$winner" "$op1");" </dev/null)" == t ]]
  else
   [[ "$(sql -qAt -c "SET ROLE service_role;SELECT (payment_id=$pid AND replayed) FROM $(ext_sql "$winner" "$op1");" </dev/null)" == t ]]
  fi
  [[ "$(ext_snapshot)" == "$after" ]]
 done;done
 # Full-apply case deliberately reuses an existing receipt's number. No cash
 # is generated by application, so the moved number lock must not add duplicate
 # rejection. Exact zero-cash settlement replay must return the original result.
 family=apply;ext_setup
 [[ "$(sql -qAt -c "SET ROLE service_role;SELECT (payment_id IS NOT NULL AND NOT replayed) FROM $(ext_sql receipt "$op1");" </dev/null)" == t ]]
 local movements_count;movements_count=$(sql -qAt -c "SELECT count(*) FROM public.account_transactions WHERE tenant_id=$tenant;" </dev/null)
 [[ "$(sql -qAt -c "SET ROLE service_role;SELECT (payment_id IS NULL AND NOT replayed AND security_deposit_balance=0 AND applied_to_invoices=30 AND refunded_amount=0 AND remaining_outstanding=10 AND NOT terminated AND NOT termination_blocked) FROM $(ext_sql apply "$op2");" </dev/null)" == t ]]
 [[ "$(sql -qAt -c "SELECT (SELECT count(*) FROM public.payments WHERE payment_no='$number')=1 AND NOT EXISTS(SELECT FROM public.payments WHERE client_operation_id='$op2') AND (SELECT count(*) FROM public.account_transactions WHERE tenant_id=$tenant)=$movements_count AND EXISTS(SELECT FROM public.invoices WHERE id=$invoice AND total_amount=40 AND paid_amount=0 AND balance_due=10 AND credit_applied_amount=30 AND status='partially_paid') AND (SELECT count(*) FROM public.billing_adjustments WHERE invoice_id=$invoice AND adjustment_type='security_deposit_applied' AND state='applied' AND amount=30)=1 AND (SELECT count(*) FROM public.invoice_lines WHERE invoice_id=$invoice AND amount=-30)=1 AND (SELECT count(*) FROM public.invoice_lines WHERE invoice_id=$invoice)=2 AND (SELECT count(*) FROM public.subscriber_balance_ledger WHERE subscriber_id=$target_sub AND balance_type='security_deposit' AND entry_type='application' AND direction='debit' AND invoice_id=$invoice AND amount=30)=1 AND (SELECT sum(CASE WHEN direction='credit' THEN amount ELSE -amount END) FROM public.subscriber_balance_ledger WHERE subscriber_id=$target_sub AND balance_type='security_deposit')=0;" </dev/null)" == t ]]
 after=$(ext_snapshot)
 [[ "$(sql -qAt -c "SET ROLE service_role;SELECT (payment_id IS NULL AND replayed AND security_deposit_balance=0 AND applied_to_invoices=30 AND refunded_amount=0 AND remaining_outstanding=10 AND NOT terminated AND NOT termination_blocked) FROM $(ext_sql apply "$op2");" </dev/null)" == t ]]
 [[ "$(ext_snapshot)" == "$after" ]]
 echo 'PR359_CBA_PAYMENT_NUMBER_DISCOUNT_REFUND_SAME_RANK_PASS four_start_order_pairs=true shared_account_before_number=true duplicate_rollback=true real_invoice_deposit=true exact_replay=true zero_cash_duplicate_retained=true global_order=false'
)
