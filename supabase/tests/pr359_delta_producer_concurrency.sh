#!/usr/bin/env bash
# Disposable PostgreSQL fixtures already created by the integration workflow.
# No hosted calls; no changes to application migration definitions.
set -Eeuo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${PGPASSWORD:-}" == postgres && "$#" == 0 ]] || exit 2
tmp="$(mktemp -d)"
a_pid=''; b_pid=''
cleanup() {
 for pid in "$a_pid" "$b_pid"; do
  if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fi
 done
 rm -rf "$tmp"
}
trap cleanup EXIT
db=company_account_delta_sync_test
run_sql() {
 psql -X -w -qAt -h 127.0.0.1 -p 5432 -U postgres -d "$db" -v ON_ERROR_STOP=1 -v VERBOSITY=verbose
}
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'company_account_delta_sync_test'
 OR to_regprocedure('public.powerhub_publish_company_account_delta(bigint,bigint,bigint[],boolean)') IS NULL
 OR EXISTS(SELECT 1 FROM public.company_accounts WHERE id=390001)
 OR EXISTS(SELECT 1 FROM public.account_transactions WHERE id IN (390001,390002,390003,390004))
 THEN RAISE EXCEPTION 'disposable company concurrency fixture required'; END IF;
END $guard$;
INSERT INTO public.company_accounts(id,tenant_id,name,account_type,opening_balance,is_active)
VALUES(390001,1,'PR359 concurrent shared account','cash',100,true);
INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(1,390001,10),(1,390001,20);
SQL
# A holds actual trigger-produced scope locks. B uses a distinct ledger row
# on the other branch; no external pre-locking or injected sleep.
wait_pair() {
 local first="$1" second="$2" finish="$3" n blocked=0
 coproc WRITER { run_sql 2>"$tmp/a.err"; }
 a_pid="$WRITER_PID"
 local a_in="${WRITER[1]}" a_out="${WRITER[0]}"
 printf '%s\n' "SET application_name='pr359_delta_producer_a';" "SET statement_timeout='30s';" 'BEGIN;' "$first" "SELECT 'WRITER_HELD';" >&"$a_in"
 IFS= read -r -t 20 n <&"$a_out"
 [[ "$n" == WRITER_HELD ]]
 {
  printf '%s\n' "SET application_name='pr359_delta_producer_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$second" 'COMMIT;'
 } | run_sql >"$tmp/b.out" 2>"$tmp/b.err" &
 b_pid="$!"
 for i in $(seq 1 100); do
  n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE a.datname=current_database() AND b.datname=current_database()
 AND a.application_name='pr359_delta_producer_a' AND b.application_name='pr359_delta_producer_b'
 AND b.wait_event_type='Lock';
SQL
)"
  if [[ "$n" == 1 ]]; then blocked=1; break; fi
  sleep 0.1
 done
 [[ "$blocked" == 1 ]] || { cat "$tmp/a.err" "$tmp/b.err" >&2; exit 1; }
 printf '%s\n' "$finish;" '\q' >&"$a_in"
 if ! wait "$a_pid"; then cat "$tmp/a.err" >&2; exit 1; fi
 a_pid=''
 if ! wait "$b_pid"; then cat "$tmp/b.err" >&2; exit 1; fi
 b_pid=''
}
tx() {
 printf "INSERT INTO public.account_transactions(id,tenant_id,account_id,site_id,transaction_type,amount,description,reference_no) VALUES(%s,1,390001,%s,'deposit',%s,'PR359 concurrency fixture','PR359-%s');" "$1" "$2" "$3" "$1"
}
account_check() {
 local expected="$1" count="$2" outcome
 outcome="$(run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.account_transactions WHERE tenant_id=1 AND account_id=390001)<>$count
 OR (SELECT sum(amount)+100 FROM public.account_transactions WHERE tenant_id=1 AND account_id=390001) IS DISTINCT FROM $expected::numeric
 OR EXISTS(SELECT 1 FROM public.powerhub_sync_changes WHERE tenant_id=2 AND entity_type IN ('company_accounts','company_accounts_all') AND entity_id='390001')
 THEN RAISE EXCEPTION 'company concurrency committed ledger or tenant scope mismatch'; END IF;
END \$verify\$;
WITH scopes AS (
 SELECT site_id,entity_type FROM (VALUES(10::bigint),(20::bigint)) s(site_id)
 CROSS JOIN (VALUES('company_accounts'),('company_accounts_all')) e(entity_type)
), projections AS (
 SELECT s.*,public.powerhub_delta_sync_project_company_account(1,CASE WHEN s.entity_type='company_accounts' THEN s.site_id ELSE NULL END,390001) AS expected,
 (SELECT c.row_data FROM public.powerhub_sync_changes c WHERE c.tenant_id=1 AND c.site_id=s.site_id AND c.entity_type=s.entity_type AND c.entity_id='390001' ORDER BY c.cursor DESC LIMIT 1) AS published
 FROM scopes s
)
SELECT CASE WHEN count(*) FILTER(WHERE expected IS NOT NULL AND (expected->>'balance')::numeric=$expected)=4
 THEN CASE WHEN count(*) FILTER(WHERE published IS NOT DISTINCT FROM expected)=4 THEN 'MATCH' ELSE 'STALE' END ELSE 'INVALID' END FROM projections;
SQL
)"
 [[ "$outcome" == MATCH || "$outcome" == STALE ]] || { echo "invalid projection $outcome" >&2; exit 1; }
 # A stale projection is an explicitly open defect, not an acceptance PASS.
 echo "PR359_COMPANY_DELTA_$3=$outcome"
 if [[ "$3" == ROLLBACK || "$3" == CANDIDATE_* ]]; then [[ "$outcome" == MATCH ]]; fi
}
wait_pair "$(tx 390001 10 7)" "$(tx 390002 20 11)" ROLLBACK
account_check 111 1 ROLLBACK
wait_pair "$(tx 390003 10 13)" "$(tx 390004 20 17)" COMMIT
account_check 141 3 COMMIT
echo PR359_COMPANY_DELTA_GLOBAL_ORDER_APPROVED=FALSE


# Candidate only: serialize same-tenant company publication BEFORE reading its
# projection. Tenant scope is intentional: old/new account sets and shared
# all-branch cursor anchors make a per-account lock insufficient in general.
# This does not approve global lock order, stronger isolation, or hosted rollout.
run_sql <<'SQL' >"$tmp/company-original.sql"
SELECT pg_get_functiondef('public.powerhub_publish_company_account_delta(bigint,bigint,bigint[],boolean)'::regprocedure)||';';
SQL
meta_sql="SELECT to_jsonb(p)-'prosrc' FROM pg_proc p WHERE p.oid='public.powerhub_publish_company_account_delta(bigint,bigint,bigint[],boolean)'::regprocedure;"
meta_before="$(printf '%s\n' "$meta_sql" | run_sql)"
run_sql <<'SQL'
DO $candidate$
DECLARE
 def text;
 anchor text := '  select * into v_account';
BEGIN
 IF current_database()<>'company_account_delta_sync_test' THEN RAISE EXCEPTION 'disposable company candidate only'; END IF;
 SELECT pg_get_functiondef('public.powerhub_publish_company_account_delta(bigint,bigint,bigint[],boolean)'::regprocedure) INTO STRICT def;
 IF (length(def)-length(replace(def,anchor,'')))<>length(anchor)
 OR strpos(def,anchor)>=strpos(def,'public.powerhub_delta_sync_project_company_account')
 THEN RAISE EXCEPTION 'company candidate definition drift'; END IF;
 EXECUTE replace(def,anchor,
  '  perform pg_advisory_xact_lock(hashtextextended(''powerhub:company-account-delta-tenant:''||p_tenant_id::text,0));'||chr(10)||anchor);
END $candidate$;
SQL
[[ "$(printf '%s\n' "$meta_sql" | run_sql)" == "$meta_before" ]]
# Prove the same contention now yields fresh data in every anchor.
wait_pair "$(tx 390005 10 19)" "$(tx 390006 20 23)" ROLLBACK
account_check 164 4 CANDIDATE_ROLLBACK
wait_pair "$(tx 390007 10 29)" "$(tx 390008 20 31)" COMMIT
account_check 224 6 CANDIDATE_COMMIT
# Link removal races a different branch ledger write. The removed branch must
# retain its tombstone while other branch and both all-scope anchors stay fresh.
unlink="DELETE FROM public.company_account_sites WHERE tenant_id=1 AND account_id=390001 AND site_id=10;"
wait_pair "$unlink" "$(tx 390009 20 5)" COMMIT
run_sql <<'SQL'
DO $verify$ BEGIN
 IF EXISTS(SELECT 1 FROM public.company_account_sites WHERE tenant_id=1 AND account_id=390001 AND site_id=10)
 OR (SELECT sum(amount)+100 FROM public.account_transactions WHERE tenant_id=1 AND account_id=390001) IS DISTINCT FROM 229::numeric
 OR NOT EXISTS(SELECT 1 FROM (
  SELECT change_type,row_data FROM public.powerhub_sync_changes
  WHERE tenant_id=1 AND site_id=10 AND entity_type='company_accounts' AND entity_id='390001'
  ORDER BY cursor DESC LIMIT 1
 ) c WHERE c.change_type='delete' AND c.row_data IS NULL)
 OR EXISTS(SELECT 1 FROM (VALUES(20::bigint,'company_accounts'),(10::bigint,'company_accounts_all'),(20::bigint,'company_accounts_all')) s(site_id,entity_type)
  WHERE (SELECT c.row_data FROM public.powerhub_sync_changes c WHERE c.tenant_id=1 AND c.site_id=s.site_id
   AND c.entity_type=s.entity_type AND c.entity_id='390001' ORDER BY cursor DESC LIMIT 1)
  IS DISTINCT FROM public.powerhub_delta_sync_project_company_account(1,CASE WHEN s.entity_type='company_accounts' THEN s.site_id ELSE NULL END,390001))
 THEN RAISE EXCEPTION 'company candidate concurrent unlink projection mismatch'; END IF;
END $verify$;
SQL
echo PR359_COMPANY_DELTA_CANDIDATE_UNLINK_PASS
# Re-link and post concurrently; all four scopes must converge again.
link="INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(1,390001,10);"
wait_pair "$link" "$(tx 390010 20 7)" COMMIT
account_check 236 8 CANDIDATE_RELINK

# Cross-account inversion characterization: A holds account X and publication
# lock; B holds Y and waits for publication; A then asks for Y. Both roll back.
run_sql <<'SQL'
INSERT INTO public.company_accounts(id,tenant_id,name,account_type,opening_balance,is_active)
VALUES(390011,1,'PR359 account X','cash',20,true),(390012,1,'PR359 account Y','cash',30,true);
INSERT INTO public.company_account_sites(tenant_id,account_id,site_id)
VALUES(1,390011,10),(1,390012,20);
SQL
company_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.company_accounts a WHERE a.id IN(390011,390012)),
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.site_id,s.entity_type) FROM public.powerhub_sync_scope_state s WHERE s.tenant_id=1 AND s.entity_type IN ('company_accounts','company_accounts_all')),
 (SELECT jsonb_agg(to_jsonb(c) ORDER BY c.site_id,c.entity_type,c.cursor) FROM public.powerhub_sync_changes c WHERE c.tenant_id=1 AND c.entity_type IN ('company_accounts','company_accounts_all'))
)::text);
SQL
}
company_before="$(company_fingerprint)"
coproc WRITER { run_sql 2>"$tmp/company-inversion-a.err"; }
a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
printf '%s\n' "SET application_name='pr359_company_inversion_a';" "SET statement_timeout='30s';" "SET deadlock_timeout='100ms';" 'BEGIN;' "UPDATE public.company_accounts SET name='X uncommitted A' WHERE tenant_id=1 AND id=390011;" "SELECT 'X_HELD';" >&"$a_in"
IFS= read -r -t 20 n <&"$a_out"
[[ "$n" == X_HELD ]]
{
 printf '%s\n' "SET application_name='pr359_company_inversion_b';" "SET statement_timeout='30s';" "SET deadlock_timeout='5s';" 'BEGIN;' "UPDATE public.company_accounts SET name='Y uncommitted B' WHERE tenant_id=1 AND id=390012;" 'ROLLBACK;'
} | run_sql >"$tmp/company-inversion-b.out" 2>"$tmp/company-inversion-b.err" &
b_pid="$!"
blocked=0
for i in $(seq 1 100); do
 n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE a.datname=current_database() AND b.datname=current_database()
 AND a.application_name='pr359_company_inversion_a' AND b.application_name='pr359_company_inversion_b'
 AND b.wait_event_type='Lock' AND b.wait_event='advisory'
 AND EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=b.pid AND l.locktype='advisory' AND NOT l.granted AND l.objsubid=1
 AND l.classid::bigint=((hashtextextended('powerhub:company-account-delta-tenant:1',0)>>32)&4294967295::bigint)
 AND l.objid::bigint=(hashtextextended('powerhub:company-account-delta-tenant:1',0)&4294967295::bigint));
SQL
)"
 if [[ "$n" == 1 ]]; then blocked=1; break; fi
 sleep 0.1
done
[[ "$blocked" == 1 ]] || { cat "$tmp/company-inversion-a.err" "$tmp/company-inversion-b.err" >&2; exit 1; }
printf '%s\n' "UPDATE public.company_accounts SET name='Y uncommitted A' WHERE tenant_id=1 AND id=390012;" 'ROLLBACK;' '\q' >&"$a_in"
a_status=0; b_status=0
if wait "$a_pid"; then :; else a_status=$?; fi
a_pid=''
if wait "$b_pid"; then :; else b_status=$?; fi
b_pid=''
# Require one genuine database deadlock, not an arbitrary timeout/failure.
if [[ "$a_status" != 0 && "$b_status" == 0 ]]; then
 grep -q '40P01:.*deadlock detected' "$tmp/company-inversion-a.err"
elif [[ "$b_status" != 0 && "$a_status" == 0 ]]; then
 grep -q '40P01:.*deadlock detected' "$tmp/company-inversion-b.err"
else
 cat "$tmp/company-inversion-a.err" "$tmp/company-inversion-b.err" >&2; exit 1
fi
[[ "$(company_fingerprint)" == "$company_before" ]]
echo PR359_COMPANY_DELTA_CANDIDATE_LATE_LOCK_INVERSION_REPRODUCED
echo PR359_COMPANY_DELTA_CANDIDATE_INVERSION_ATOMIC_ROLLBACK_PASS
# Protocol experiment only: pre-acquire the same tenant lock before either
# source row. This does NOT establish coverage of actual application callers.
prelock="DO \$lock\$ BEGIN PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:company-account-delta-tenant:1',0)); END \$lock\$;"
wait_pair "$prelock UPDATE public.company_accounts SET name='X committed A' WHERE tenant_id=1 AND id=390011; UPDATE public.company_accounts SET name='Y committed A' WHERE tenant_id=1 AND id=390012;" "$prelock UPDATE public.company_accounts SET name='Y committed B' WHERE tenant_id=1 AND id=390012; UPDATE public.company_accounts SET name='X committed B' WHERE tenant_id=1 AND id=390011;" COMMIT
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.company_accounts WHERE id=390011 AND name='X committed B')
 OR NOT EXISTS(SELECT 1 FROM public.company_accounts WHERE id=390012 AND name='Y committed B')
 OR EXISTS(SELECT 1 FROM (VALUES(390011::bigint,10::bigint,'company_accounts'),(390012,20,'company_accounts'),(390011,10,'company_accounts_all'),(390011,20,'company_accounts_all'),(390012,10,'company_accounts_all'),(390012,20,'company_accounts_all')) s(account_id,site_id,entity_type)
  WHERE (SELECT c.row_data FROM public.powerhub_sync_changes c WHERE c.tenant_id=1 AND c.site_id=s.site_id AND c.entity_type=s.entity_type AND c.entity_id=s.account_id::text ORDER BY c.cursor DESC LIMIT 1)
  IS DISTINCT FROM public.powerhub_delta_sync_project_company_account(1,CASE WHEN s.entity_type='company_accounts' THEN s.site_id ELSE NULL END,s.account_id))
 THEN RAISE EXCEPTION 'company prelock projection mismatch'; END IF;
END $verify$;
SQL
echo PR359_COMPANY_DELTA_CALLER_PRELOCK_PROTOCOL_PASS
echo PR359_COMPANY_DELTA_LATE_LOCK_CANDIDATE_RELEASE_APPROVED=FALSE

run_sql <"$tmp/company-original.sql"
[[ "$(printf '%s\n' "$meta_sql" | run_sql)" == "$meta_before" ]]
run_sql <<'SQL' >"$tmp/company-restored.sql"
SELECT pg_get_functiondef('public.powerhub_publish_company_account_delta(bigint,bigint,bigint[],boolean)'::regprocedure)||';';
SQL
cmp "$tmp/company-original.sql" "$tmp/company-restored.sql"
echo PR359_COMPANY_DELTA_CANDIDATE_DEFINITION_RESTORED_PASS
echo PR359_COMPANY_DELTA_CANDIDATE_GLOBAL_ORDER_APPROVED=FALSE

# Actual supplier revision function, independent fixture from fuel RPC tests.
# This tests the revision helper, not the complete purchase/payment producer.
db=maintenance_phase_c_test
supplier="$(run_sql <<'SQL'
SELECT id FROM public.suppliers WHERE tenant_id=10 ORDER BY id LIMIT 1;
SQL
)"
[[ "$supplier" =~ ^[1-9][0-9]*$ ]]
revision() {
 run_sql <<'SQL'
SELECT coalesce((SELECT last_cursor FROM public.powerhub_sync_scope_state WHERE tenant_id=10 AND site_id=100 AND entity_type='supplier_ledger'),0);
SQL
}
# DO returns no tuples, allowing the common transaction harness to observe its marker.
bump="DO \$bump\$ BEGIN PERFORM public.powerhub_bump_supplier_ledger_revision(10,100,$supplier); END \$bump\$;"
before="$(revision)"
[[ "$before" =~ ^[0-9]+$ ]]
wait_pair "$bump" "$bump" ROLLBACK
[[ "$(revision)" == "$((before+1))" ]]
echo PR359_SUPPLIER_REVISION_HELPER_ROLLBACK_PASS
before="$(revision)"
wait_pair "$bump" "$bump" COMMIT
[[ "$(revision)" == "$((before+2))" ]]
run_sql <<'SQL'
DO $verify$ BEGIN
 IF EXISTS(SELECT 1 FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=100 AND entity_type='supplier_ledger')
 THEN RAISE EXCEPTION 'supplier revision leaked row journal'; END IF;
END $verify$;
SQL
echo PR359_SUPPLIER_REVISION_HELPER_COMMIT_PASS
echo PR359_SUPPLIER_FULL_PRODUCER_APPROVED=FALSE


# Expand the helper proof to actual purchase confirmation RPC producers.
# Each distinct draft uses the same supplier/site revision scope.
purchase_ids="$(run_sql <<'SQL'
SELECT p.purchase_id FROM generate_series(1,4) g
CROSS JOIN LATERAL public.powerhub_inventory_create_purchase(
 10,100,1,
 (SELECT id FROM public.suppliers WHERE tenant_id=10 AND supplier_code='PUR-WF-SUP'),
 (SELECT id FROM public.inventory_warehouses WHERE tenant_id=10 AND site_id=100 AND code='PUR-WF-MAIN'),
 'PR359-SUP-CONCURRENT-'||g,current_date,null,30,'PR359-CONCURRENT',null,'pr359-supplier-concurrent-'||g,
 jsonb_build_array(jsonb_build_object('item_id',(SELECT id FROM public.inventory_items WHERE tenant_id=10 AND sku='PUR-WF-ITEM-01'),
 'quantity',1,'unit','liter','units_to_base_factor',1,'unit_price',10,'discount_amount',0,'tax_amount',0))
) p ORDER BY g;
SQL
)"
mapfile -t ids <<<"$purchase_ids"
[[ "${#ids[@]}" == 4 ]]
for id in "${ids[@]}"; do [[ "$id" =~ ^[1-9][0-9]*$ ]]; done
confirm() {
 printf 'DO $confirm$ BEGIN PERFORM * FROM public.powerhub_inventory_confirm_purchase(10,100,1,%s); END $confirm$;' "$1"
}
before="$(revision)"
wait_pair "$(confirm "${ids[0]}")" "$(confirm "${ids[1]}")" ROLLBACK
[[ "$(revision)" == "$((before+2))" ]]
before="$(revision)"
wait_pair "$(confirm "${ids[2]}")" "$(confirm "${ids[3]}")" COMMIT
[[ "$(revision)" == "$((before+4))" ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.supplier_purchases WHERE tenant_id=10 AND site_id=100 AND id IN (${ids[1]},${ids[2]},${ids[3]}) AND status='confirmed' AND total_amount=10)<>3
 OR NOT EXISTS(SELECT 1 FROM public.supplier_purchases WHERE tenant_id=10 AND site_id=100 AND id=${ids[0]} AND status='draft')
 OR (SELECT count(*) FROM public.supplier_ledger_entries WHERE tenant_id=10 AND site_id=100 AND purchase_id IN (${ids[1]},${ids[2]},${ids[3]}) AND entry_type='purchase' AND credit_amount=10)<>3
 OR EXISTS(SELECT 1 FROM public.supplier_ledger_entries WHERE tenant_id=10 AND purchase_id=${ids[0]})
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='supplier_purchase' AND action='confirm' AND entity_id IN ('${ids[1]}','${ids[2]}','${ids[3]}'))<>3
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND entity_type='supplier_purchase' AND action='confirm' AND entity_id='${ids[0]}')
 THEN RAISE EXCEPTION 'supplier producer committed effects mismatch'; END IF;
END \$verify\$;
SQL
before="$(revision)"
for id in "${ids[1]}" "${ids[2]}" "${ids[3]}"; do
 [[ "$(printf '%s\n' "SELECT replayed FROM public.powerhub_inventory_confirm_purchase(10,100,1,$id);" | run_sql)" == t ]]
done
[[ "$(revision)" == "$before" ]]
echo PR359_SUPPLIER_PURCHASE_CONFIRM_CONCURRENCY_REPLAY_PASS
echo PR359_SUPPLIER_FULL_PRODUCER_APPROVED=FALSE


# Actual receipt RPCs: distinct confirmed purchases, same stock item/site.
receipt_date="$(run_sql <<'SQL'
SELECT current_date;
SQL
)"
receipt() {
 local id="$1" line
 line="$(printf '%s\n' "SELECT id FROM public.supplier_purchase_lines WHERE tenant_id=10 AND purchase_id=$id;" | run_sql)"
 [[ "$line" =~ ^[1-9][0-9]*$ ]]
 printf "SELECT receipt_id::text||'|'||replayed::text FROM public.powerhub_inventory_receive_purchase(10,100,1,%s,'%s'::date,'pr359-supplier-receipt-%s','Concurrent receipt fixture',jsonb_build_array(jsonb_build_object('purchase_line_id',%s,'quantity',1)));" "$id" "$receipt_date" "$id" "$line"
}
receive1="$(receipt "${ids[1]}")"
receive2="$(receipt "${ids[2]}")"
receive3="$(receipt "${ids[3]}")"
# DO wrapper suppresses result rows for the common wait harness.
wrap_receive() {
 printf 'DO $receive$ BEGIN PERFORM * FROM (%s) r; END $receive$;' "${1%;}"
}
before="$(revision)"
wait_pair "$(wrap_receive "$receive1")" "$(wrap_receive "$receive2")" ROLLBACK
after="$(revision)"
[[ "$after" == "$((before+2))" ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.supplier_purchases WHERE tenant_id=10 AND id=${ids[1]} AND status='confirmed')
 OR EXISTS(SELECT 1 FROM public.supplier_purchase_receipts WHERE tenant_id=10 AND purchase_id=${ids[1]})
 OR EXISTS(SELECT 1 FROM public.inventory_stock_movements WHERE tenant_id=10 AND purchase_id=${ids[1]})
 THEN RAISE EXCEPTION 'rolled back receipt leaked durable effects'; END IF;
END \$verify\$;
SQL
wait_pair "$(wrap_receive "$receive1")" "$(wrap_receive "$receive3")" COMMIT
[[ "$(revision)" == "$((after+4))" ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.supplier_purchases WHERE tenant_id=10 AND site_id=100 AND id IN (${ids[1]},${ids[2]},${ids[3]}) AND status='received')<>3
 OR (SELECT count(*) FROM public.supplier_purchase_lines WHERE tenant_id=10 AND purchase_id IN (${ids[1]},${ids[2]},${ids[3]}) AND received_quantity=1)<>3
 OR (SELECT count(*) FROM public.supplier_purchase_receipts WHERE tenant_id=10 AND site_id=100 AND purchase_id IN (${ids[1]},${ids[2]},${ids[3]}))<>3
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND purchase_id IN (${ids[1]},${ids[2]},${ids[3]}) AND movement_type='purchase_receipt' AND quantity=1 AND total_cost_amount=10)<>3
 OR (SELECT count(*) FROM public.supplier_ledger_entries WHERE tenant_id=10 AND site_id=100 AND purchase_id IN (${ids[1]},${ids[2]},${ids[3]}) AND entry_type='purchase' AND credit_amount=10)<>3
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='supplier_purchase_receipt' AND action='receive' AND metadata->>'operationKey' IN ('pr359-supplier-receipt-${ids[1]}','pr359-supplier-receipt-${ids[2]}','pr359-supplier-receipt-${ids[3]}'))<>3
 THEN RAISE EXCEPTION 'supplier receipt contention effects mismatch'; END IF;
END \$verify\$;
SQL
before="$(revision)"
for receive_sql in "$receive1" "$receive2" "$receive3"; do
 result="$(printf '%s\n' "$receive_sql" | run_sql)"
 [[ "$result" =~ ^[1-9][0-9]*\|true$ ]]
done
[[ "$(revision)" == "$before" ]]
echo PR359_SUPPLIER_PURCHASE_RECEIPT_CONCURRENCY_REPLAY_PASS
echo PR359_SUPPLIER_FULL_PRODUCER_APPROVED=FALSE
