#!/usr/bin/env bash
# Disposable PostgreSQL fixtures already created by the integration workflow.
# No hosted calls; no changes to application migration definitions.
set -Eeuo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${PGPASSWORD:-}" == postgres && "$#" == 0 ]] || exit 2
tmp="$(mktemp -d)"
a_pid=''; b_pid=''
a1_clone_created=0
cleanup() {
 for pid in "$a_pid" "$b_pid"; do
  if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fi
 done
 if [[ "$a1_clone_created" == 1 ]]; then
  psql -X -w -qAt -h 127.0.0.1 -p 5432 -U postgres -d postgres -v ON_ERROR_STOP=1 -c 'DROP DATABASE pr359_a1_quota_concurrency_test' || :
 fi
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
 if ! IFS= read -r -t 20 n <&"$a_out"; then
  echo "writer failed before WRITER_HELD" >&2; cat "$tmp/a.err" >&2; exit 1
 fi
 [[ "$n" == WRITER_HELD ]] || { echo "unexpected writer handshake: $n" >&2; cat "$tmp/a.err" >&2; exit 1; }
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
  if [[ "$n" == 1 ]]; then
   if [[ "${4:-}" == tenant || "${4:-}" == tenant10 ]]; then
    local tenant_lock_id=1
    [[ "${4:-}" != tenant10 ]] || tenant_lock_id=10
    n="$(run_sql <<SQL
SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a ON a.pid=l.pid
WHERE a.datname=current_database() AND a.application_name='pr359_delta_producer_b'
 AND l.locktype='advisory' AND NOT l.granted AND l.objsubid=1
 AND l.classid::bigint=((hashtextextended('powerhub:company-account-delta-tenant:$tenant_lock_id',0)>>32)&4294967295::bigint)
 AND l.objid::bigint=(hashtextextended('powerhub:company-account-delta-tenant:$tenant_lock_id',0)&4294967295::bigint);
SQL
)"
   fi
   if [[ "$n" == 1 ]]; then blocked=1; break; fi
  fi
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


# Compose the actual versioned idempotent manual movement/transfer RPCs with
# the actual Delta triggers in the existing disposable company fixture.
# Only missing supporting schema is synthetic; no hosted changes.
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'company_account_delta_sync_test'
 OR to_regclass('public.company_account_movement_operations') IS NOT NULL
 OR to_regclass('public.audit_logs') IS NOT NULL
 OR to_regclass('public.users') IS NOT NULL
 OR to_regclass('public.financial_settlements') IS NOT NULL
 THEN RAISE EXCEPTION 'disposable company RPC composition required'; END IF;
END $guard$;
ALTER TABLE public.sites ADD UNIQUE(tenant_id,id);
ALTER TABLE public.account_transactions ADD UNIQUE(tenant_id,id);
CREATE SEQUENCE public.pr359_company_rpc_tx_seq START WITH 900000000;
ALTER TABLE public.account_transactions ALTER COLUMN id SET DEFAULT nextval('public.pr359_company_rpc_tx_seq');
CREATE TABLE public.users(id bigint PRIMARY KEY,platform_role text);
CREATE TABLE public.financial_settlements(
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint NOT NULL,
 period_start timestamptz NOT NULL,period_end timestamptz NOT NULL,status text NOT NULL);
CREATE TABLE public.audit_logs(
 id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint NOT NULL,user_id bigint NOT NULL,
 actor_platform_role text,entity_type text NOT NULL,entity_id text NOT NULL,action text NOT NULL,after_data jsonb,metadata jsonb);
INSERT INTO public.users VALUES(7,'platform_admin');
INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(1,390012,10);
GRANT SELECT ON public.sites,public.users,public.financial_settlements,public.company_account_sites TO service_role;
GRANT SELECT,UPDATE ON public.company_accounts TO service_role;
GRANT SELECT,INSERT ON public.account_transactions,public.audit_logs TO service_role;
GRANT USAGE,SELECT ON SEQUENCE public.pr359_company_rpc_tx_seq,public.audit_logs_id_seq TO service_role;
SQL
run_sql < supabase/migrations/20261104084805_20261103211000_powerhub_company_account_movement_idempotency.sql
rpc_original() {
 run_sql <<'SQL'
SELECT pg_get_functiondef(p.oid)||';' FROM pg_proc p
WHERE p.oid IN ('public.powerhub_add_account_movement_idempotent(bigint,bigint,bigint,bigint,text,numeric,text,text,uuid)'::regprocedure,
 'public.powerhub_transfer_company_accounts_idempotent(bigint,bigint,bigint,bigint,bigint,numeric,text,uuid)'::regprocedure)
ORDER BY p.proname;
SQL
}
rpc_metadata() {
 run_sql <<'SQL'
SELECT (to_jsonb(p)-'prosrc')::text FROM pg_proc p
WHERE p.oid IN ('public.powerhub_add_account_movement_idempotent(bigint,bigint,bigint,bigint,text,numeric,text,text,uuid)'::regprocedure,
 'public.powerhub_transfer_company_accounts_idempotent(bigint,bigint,bigint,bigint,bigint,numeric,text,uuid)'::regprocedure)
ORDER BY p.proname;
SQL
}
rpc_original >"$tmp/company-rpc-original.sql"
rpc_metadata >"$tmp/company-rpc-metadata"
run_sql <<'SQL'
DO $candidate$
DECLARE
 r record;
 anchor text := '  PERFORM pg_advisory_xact_lock(hashtextextended(';
BEGIN
 FOR r IN SELECT p.oid,pg_get_functiondef(p.oid) AS def FROM pg_proc p
 WHERE p.oid IN ('public.powerhub_add_account_movement_idempotent(bigint,bigint,bigint,bigint,text,numeric,text,text,uuid)'::regprocedure,
 'public.powerhub_transfer_company_accounts_idempotent(bigint,bigint,bigint,bigint,bigint,numeric,text,uuid)'::regprocedure)
 LOOP
  IF (length(r.def)-length(replace(r.def,anchor,'')))<>length(anchor)
  OR strpos(r.def,anchor)>=strpos(r.def,'FOR UPDATE;')
  OR strpos(r.def,anchor)>=strpos(r.def,'SELECT op.* INTO v_operation')
  THEN RAISE EXCEPTION 'company RPC prelock anchor drift'; END IF;
  -- Acquire before operation-key and account locks; exact replay also waits.
  EXECUTE replace(r.def,anchor,
   '  PERFORM pg_advisory_xact_lock(hashtextextended(''powerhub:company-account-delta-tenant:''||p_tenant_id::text,0));'||chr(10)||anchor);
 END LOOP;
END $candidate$;
SQL
rpc_metadata >"$tmp/company-rpc-meta-candidate"
cmp "$tmp/company-rpc-metadata" "$tmp/company-rpc-meta-candidate"
movement() {
 printf "SELECT transaction_id::text||'|'||replayed::text FROM public.powerhub_add_account_movement_idempotent(1,10,7,%s,'deposit',%s,'PR359 RPC deposit','PR359-RPC-%s','a3590000-0000-4000-8000-%012d'::uuid);" "$1" "$2" "$3" "$3"
}
transfer() {
 printf "SELECT from_transaction_id::text||'|'||to_transaction_id::text||'|'||replayed::text FROM public.powerhub_transfer_company_accounts_idempotent(1,10,7,%s,%s,%s,'PR359 RPC transfer','a3590000-0000-4000-8000-%012d'::uuid);" "$1" "$2" "$3" "$4"
}
wrap_rpc() {
 printf 'SET LOCAL ROLE service_role; DO $rpc$ BEGIN PERFORM * FROM (%s) r; END $rpc$;' "${1%;}"
}
rpc1="$(movement 390011 5 1)"
rpc2="$(movement 390012 7 2)"
rpc3="$(transfer 390012 390011 2 3)"
rpc4="$(transfer 390011 390012 3 4)"
rpc5="$(transfer 390012 390011 1 5)"
wait_pair "$(wrap_rpc "$rpc1")" "$(wrap_rpc "$rpc2")" ROLLBACK tenant
run_sql <<'SQL'
DO $verify$ BEGIN
 IF EXISTS(SELECT 1 FROM public.company_account_movement_operations WHERE operation_key='a3590000-0000-4000-8000-000000000001')
 OR EXISTS(SELECT 1 FROM public.account_transactions WHERE account_id=390011)
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE metadata->>'operationKey'='a3590000-0000-4000-8000-000000000001')
 THEN RAISE EXCEPTION 'company RPC rollback leaked effects'; END IF;
END $verify$;
SQL
wait_pair "$(wrap_rpc "$rpc1")" "$(wrap_rpc "$rpc3")" COMMIT tenant
wait_pair "$(wrap_rpc "$rpc4")" "$(wrap_rpc "$rpc5")" COMMIT tenant
run_sql <<'SQL'
DO $verify$ BEGIN
 IF (SELECT count(*) FROM public.company_account_movement_operations WHERE tenant_id=1)<>5
 OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=1 AND account_id IN (390011,390012))<>8
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=1 AND entity_type='company_account' AND metadata->>'operationKey' LIKE 'a3590000-%')<>5
 OR EXISTS(SELECT 1 FROM public.company_account_movement_operations o
   JOIN public.account_transactions a ON a.tenant_id=o.tenant_id AND a.id=o.primary_transaction_id
   LEFT JOIN public.account_transactions b ON b.tenant_id=o.tenant_id AND b.id=o.counterpart_transaction_id
   WHERE o.operation_type='transfer' AND (b.id IS NULL OR a.transaction_type<>'transfer_out' OR b.transaction_type<>'transfer_in'
    OR a.amount IS DISTINCT FROM b.amount OR a.related_account_id IS DISTINCT FROM b.account_id OR b.related_account_id IS DISTINCT FROM a.account_id))
 OR (public.powerhub_delta_sync_project_company_account(1,NULL,390011)->>'balance')::numeric IS DISTINCT FROM 25::numeric
 OR (public.powerhub_delta_sync_project_company_account(1,NULL,390012)->>'balance')::numeric IS DISTINCT FROM 37::numeric
 OR EXISTS(SELECT 1 FROM (VALUES(390011::bigint,10::bigint,'company_accounts'),(390012,10,'company_accounts'),(390012,20,'company_accounts'),(390011,10,'company_accounts_all'),(390011,20,'company_accounts_all'),(390012,10,'company_accounts_all'),(390012,20,'company_accounts_all')) s(account_id,site_id,entity_type)
 WHERE (SELECT c.row_data FROM public.powerhub_sync_changes c WHERE c.tenant_id=1 AND c.site_id=s.site_id AND c.entity_type=s.entity_type AND c.entity_id=s.account_id::text ORDER BY c.cursor DESC LIMIT 1)
 IS DISTINCT FROM public.powerhub_delta_sync_project_company_account(1,CASE WHEN s.entity_type='company_accounts' THEN s.site_id ELSE NULL END,s.account_id))
 THEN RAISE EXCEPTION 'company RPC prelock committed effects mismatch'; END IF;
END $verify$;
SQL
rpc_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE tenant_id=1 AND account_id IN (390011,390012)),
 (SELECT jsonb_agg(to_jsonb(o) ORDER BY o.operation_key) FROM public.company_account_movement_operations o),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.audit_logs a),
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.site_id,s.entity_type) FROM public.powerhub_sync_scope_state s WHERE tenant_id=1 AND entity_type IN ('company_accounts','company_accounts_all')),
 (SELECT jsonb_agg(to_jsonb(c) ORDER BY c.site_id,c.entity_type,c.cursor) FROM public.powerhub_sync_changes c WHERE tenant_id=1 AND entity_type IN ('company_accounts','company_accounts_all'))
)::text);
SQL
}
rpc_before="$(rpc_fingerprint)"
for sql in "$rpc1" "$rpc2" "$rpc3" "$rpc4" "$rpc5"; do
 result="$(printf '%s\n' 'SET ROLE service_role;' "$sql" | run_sql)"
 [[ "$result" =~ ^[1-9][0-9]*(\|[1-9][0-9]*)?\|true$ ]]
done
[[ "$(rpc_fingerprint)" == "$rpc_before" ]]
echo PR359_COMPANY_ACTUAL_RPC_PRELOCK_CONCURRENCY_REPLAY_PASS
# Changed payload must still fail without durable effects.
if printf '%s\n' 'SET ROLE service_role;' "$(movement 390011 6 1)" | run_sql >"$tmp/company-conflict.out" 2>"$tmp/company-conflict.err"; then exit 1; fi
grep -q 'P0001:.*IDEMPOTENCY_KEY_REUSED' "$tmp/company-conflict.err"
[[ "$(rpc_fingerprint)" == "$rpc_before" ]]
echo PR359_COMPANY_ACTUAL_RPC_PRELOCK_CONFLICT_PASS

# Committed exact replay must wait on the tenant publication lock, but return
# the original IDs without changing ledger, audit, or either Delta stream.
replay_movement="DO \$replay\$ DECLARE r record; BEGIN SELECT * INTO STRICT r FROM public.powerhub_add_account_movement_idempotent(1,10,7,390011,'deposit',5,'PR359 RPC deposit','PR359-RPC-1','a3590000-0000-4000-8000-000000000001'); IF r.replayed IS DISTINCT FROM true OR r.transaction_id IS DISTINCT FROM (SELECT primary_transaction_id FROM public.company_account_movement_operations WHERE tenant_id=1 AND operation_key='a3590000-0000-4000-8000-000000000001') THEN RAISE EXCEPTION 'movement replay identity mismatch'; END IF; END \$replay\$;"
replay_transfer="DO \$replay\$ DECLARE r record; BEGIN SELECT * INTO STRICT r FROM public.powerhub_transfer_company_accounts_idempotent(1,10,7,390012,390011,2,'PR359 RPC transfer','a3590000-0000-4000-8000-000000000003'); IF r.replayed IS DISTINCT FROM true OR r.from_transaction_id IS DISTINCT FROM (SELECT primary_transaction_id FROM public.company_account_movement_operations WHERE tenant_id=1 AND operation_key='a3590000-0000-4000-8000-000000000003') OR r.to_transaction_id IS DISTINCT FROM (SELECT counterpart_transaction_id FROM public.company_account_movement_operations WHERE tenant_id=1 AND operation_key='a3590000-0000-4000-8000-000000000003') THEN RAISE EXCEPTION 'transfer replay identity mismatch'; END IF; END \$replay\$;"
wait_pair "$prelock" "SET LOCAL ROLE service_role; $replay_movement" COMMIT tenant
[[ "$(rpc_fingerprint)" == "$rpc_before" ]]
wait_pair "$prelock" "SET LOCAL ROLE service_role; $replay_transfer" ROLLBACK tenant
[[ "$(rpc_fingerprint)" == "$rpc_before" ]]
echo PR359_COMPANY_ACTUAL_RPC_COMMITTED_REPLAY_WAIT_PASS

# RPC argument-scope and privilege boundaries, not authenticated HTTP proof.
run_sql <<'SQL'
DO $acl$ BEGIN
 IF EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid IN (
 'public.powerhub_add_account_movement_idempotent(bigint,bigint,bigint,bigint,text,numeric,text,text,uuid)'::regprocedure,
 'public.powerhub_transfer_company_accounts_idempotent(bigint,bigint,bigint,bigint,bigint,numeric,text,uuid)'::regprocedure)
 AND (has_function_privilege('anon',p.oid,'EXECUTE') OR has_function_privilege('authenticated',p.oid,'EXECUTE') OR NOT has_function_privilege('service_role',p.oid,'EXECUTE')))
 THEN RAISE EXCEPTION 'company candidate RPC ACL mismatch'; END IF;
END $acl$;
SET ROLE service_role;
DO $negative$ BEGIN
 BEGIN
  PERFORM * FROM public.powerhub_transfer_company_accounts_idempotent(1,10,7,390012,390011,3,'PR359 RPC transfer','a3590000-0000-4000-8000-000000000003');
  RAISE EXCEPTION 'unexpected transfer success';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'IDEMPOTENCY_KEY_REUSED' THEN RAISE; END IF;
 END;
 BEGIN
  PERFORM * FROM public.powerhub_add_account_movement_idempotent(1,20,7,390011,'deposit',1,'PR359 wrong branch',NULL,'a3590000-0000-4000-8000-000000000008');
  RAISE EXCEPTION 'unexpected branch success';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'ACCOUNT_SITE_OUT_OF_SCOPE' THEN RAISE; END IF;
 END;
 BEGIN
  PERFORM * FROM public.powerhub_transfer_company_accounts_idempotent(1,20,7,390012,390011,1,'PR359 wrong branch','a3590000-0000-4000-8000-000000000009');
  RAISE EXCEPTION 'unexpected branch transfer success';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'ACCOUNT_SITE_OUT_OF_SCOPE' THEN RAISE; END IF;
 END;
END $negative$;
RESET ROLE;
SQL
[[ "$(rpc_fingerprint)" == "$rpc_before" ]]
echo PR359_COMPANY_ACTUAL_RPC_SCOPE_ACL_CONFLICT_PASS

# Two individually affordable withdrawals must not overdraw the same account.
# A commits 20 from 25; B waits on the exact tenant lock and then rejects 10.
withdraw1="SELECT transaction_id::text||'|'||replayed::text FROM public.powerhub_add_account_movement_idempotent(1,10,7,390011,'withdrawal',20,'PR359 concurrent withdrawal',NULL,'a3590000-0000-4000-8000-000000000006');"
withdraw2="SET LOCAL ROLE service_role; DO \$reject\$ BEGIN BEGIN PERFORM * FROM public.powerhub_add_account_movement_idempotent(1,10,7,390011,'withdrawal',10,'PR359 concurrent withdrawal',NULL,'a3590000-0000-4000-8000-000000000007'); RAISE EXCEPTION 'unexpected overspend success'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'INSUFFICIENT_ACCOUNT_BALANCE' THEN RAISE; END IF; END; END \$reject\$;"
wait_pair "$(wrap_rpc "$withdraw1")" "$withdraw2" COMMIT tenant
run_sql <<'SQL'
DO $verify$ BEGIN
 IF (SELECT count(*) FROM public.company_account_movement_operations WHERE tenant_id=1)<>6
 OR NOT EXISTS(SELECT 1 FROM public.company_account_movement_operations o JOIN public.account_transactions t ON t.tenant_id=o.tenant_id AND t.id=o.primary_transaction_id WHERE o.tenant_id=1 AND o.operation_key='a3590000-0000-4000-8000-000000000006' AND t.account_id=390011 AND t.transaction_type='withdrawal' AND t.amount=20)
 OR EXISTS(SELECT 1 FROM public.company_account_movement_operations WHERE tenant_id=1 AND operation_key='a3590000-0000-4000-8000-000000000007')
 OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=1 AND account_id IN (390011,390012))<>9
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=1 AND entity_type='company_account' AND metadata->>'operationKey' LIKE 'a3590000-%')<>6
 OR (public.powerhub_delta_sync_project_company_account(1,NULL,390011)->>'balance')::numeric IS DISTINCT FROM 5::numeric
 OR (public.powerhub_delta_sync_project_company_account(1,NULL,390012)->>'balance')::numeric IS DISTINCT FROM 37::numeric
 OR EXISTS(SELECT 1 FROM (VALUES(390011::bigint,10::bigint,'company_accounts'),(390011,10,'company_accounts_all'),(390011,20,'company_accounts_all')) s(account_id,site_id,entity_type)
 WHERE (SELECT c.row_data FROM public.powerhub_sync_changes c WHERE c.tenant_id=1 AND c.site_id=s.site_id AND c.entity_type=s.entity_type AND c.entity_id=s.account_id::text ORDER BY c.cursor DESC LIMIT 1)
 IS DISTINCT FROM public.powerhub_delta_sync_project_company_account(1,CASE WHEN s.entity_type='company_accounts' THEN s.site_id ELSE NULL END,s.account_id))
 THEN RAISE EXCEPTION 'company concurrent withdrawal effects mismatch'; END IF;
END $verify$;
SQL
withdraw_before="$(rpc_fingerprint)"
withdraw_replay="$(printf '%s\n' 'SET ROLE service_role;' "$withdraw1" | run_sql)"
[[ "$withdraw_replay" =~ ^[1-9][0-9]*\|t$ || "$withdraw_replay" =~ ^[1-9][0-9]*\|true$ ]]
[[ "$(rpc_fingerprint)" == "$withdraw_before" ]]
echo PR359_COMPANY_ACTUAL_RPC_CONCURRENT_OVERSPEND_REPLAY_PASS

run_sql <"$tmp/company-rpc-original.sql"
rpc_original >"$tmp/company-rpc-restored.sql"
rpc_metadata >"$tmp/company-rpc-meta-restored"
cmp "$tmp/company-rpc-original.sql" "$tmp/company-rpc-restored.sql"
cmp "$tmp/company-rpc-metadata" "$tmp/company-rpc-meta-restored"
echo PR359_COMPANY_ACTUAL_RPC_DEFINITIONS_RESTORED_PASS
echo PR359_COMPANY_ACTUAL_RPC_FULL_CALLER_CLOSURE_APPROVED=FALSE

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

# Actual supplier payment producers; dedicated cash account, existing received purchases.
run_sql <<'SQL'
INSERT INTO public.company_accounts(id,tenant_id,name,account_type,opening_balance,is_active)
VALUES(390021,10,'PR359 supplier concurrency cash','cash',100,true);
SQL
pay_date="$(run_sql <<'SQL'
SELECT current_date;
SQL
)"
pay_supplier="$(run_sql <<'SQL'
SELECT id FROM public.suppliers WHERE tenant_id=10 AND supplier_code='PUR-WF-SUP';
SQL
)"
[[ "$pay_supplier" =~ ^[1-9][0-9]*$ ]]
p1="${ids[1]}"
p2="${ids[2]}"
p3="${ids[3]}"
payment() {
 printf "SELECT payment_id::text||'|'||account_transaction_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_supplier_payment(10,100,1,%s,390021,%s,'%s'::date,'%s','PR359 supplier concurrency','%s');" "$1" "$2" "$pay_date" "$3" "$3"
}
batch_payment() {
 printf "SELECT payment_id::text||'|'||account_transaction_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_supplier_payment_batch(10,100,1,%s,390021,7,'%s'::date,'pr359-sup-pay-batch','PR359 supplier concurrency','pr359-sup-pay-batch',jsonb_build_array(jsonb_build_object('purchase_id',%s,'amount',2),jsonb_build_object('purchase_id',%s,'amount',5)));" "$pay_supplier" "$pay_date" "$p1" "$p3"
}
supplier_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.supplier_payments p WHERE p.tenant_id=10 AND p.company_account_id=390021),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.payment_id,a.id) FROM public.supplier_payment_allocations a JOIN public.supplier_payments p ON p.tenant_id=a.tenant_id AND p.id=a.payment_id WHERE p.tenant_id=10 AND p.company_account_id=390021),
 (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=10 AND t.account_id=390021),
 (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.supplier_ledger_entries e JOIN public.supplier_payments p ON p.tenant_id=e.tenant_id AND p.id=e.supplier_payment_id WHERE p.tenant_id=10 AND p.company_account_id=390021),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.audit_logs a WHERE a.tenant_id=10 AND a.entity_type='supplier_payment'),
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.site_id,s.entity_type) FROM public.powerhub_sync_scope_state s WHERE s.tenant_id=10 AND s.entity_type='supplier_ledger')
)::text);
SQL
}
pay1="$(payment "$p1" 3 pr359-sup-pay-a)"
pay2="$(payment "$p2" 4 pr359-sup-pay-b)"
pay3="$(batch_payment)"
before="$(revision)"
wait_pair "$(wrap_receive "$pay1")" "$(wrap_receive "$pay2")" ROLLBACK
[[ "$(revision)" == "$((before+4))" ]]
run_sql <<'SQL'
DO $verify$ BEGIN
 IF EXISTS(SELECT 1 FROM public.supplier_payments WHERE tenant_id=10 AND operation_key='pr359-sup-pay-a')
 OR EXISTS(SELECT 1 FROM public.account_transactions WHERE tenant_id=10 AND account_id=390021 AND reference_no='pr359-sup-pay-a')
 OR EXISTS(SELECT 1 FROM public.supplier_ledger_entries WHERE tenant_id=10 AND reference_no='pr359-sup-pay-a')
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND metadata->>'operationKey'='pr359-sup-pay-a')
 THEN RAISE EXCEPTION 'supplier payment rollback leaked effects'; END IF;
END $verify$;
SQL
before="$(revision)"
wait_pair "$(wrap_receive "$pay1")" "$(wrap_receive "$pay3")" COMMIT
[[ "$(revision)" == "$((before+9))" ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.supplier_payments WHERE tenant_id=10 AND company_account_id=390021 AND site_id=100 AND status='posted')<>3
 OR (SELECT sum(amount) FROM public.supplier_payments WHERE tenant_id=10 AND company_account_id=390021) IS DISTINCT FROM 14::numeric
 OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=10 AND account_id=390021 AND transaction_type='withdrawal')<>3
 OR (SELECT sum(amount) FROM public.account_transactions WHERE tenant_id=10 AND account_id=390021) IS DISTINCT FROM 14::numeric
 OR EXISTS(SELECT 1 FROM public.supplier_payments p WHERE p.tenant_id=10 AND p.company_account_id=390021 AND (
  NOT EXISTS(SELECT 1 FROM public.account_transactions t WHERE t.tenant_id=p.tenant_id AND t.id=p.account_transaction_id AND t.account_id=p.company_account_id AND t.amount=p.amount AND t.related_supplier_payment_id=p.id AND t.transaction_type='withdrawal')
  OR (SELECT count(*) FROM public.supplier_ledger_entries e WHERE e.tenant_id=p.tenant_id AND e.supplier_payment_id=p.id AND e.entry_type='payment' AND e.site_id=100 AND e.debit_amount=p.amount)<>1
  OR (SELECT sum(a.amount) FROM public.supplier_payment_allocations a WHERE a.tenant_id=p.tenant_id AND a.payment_id=p.id) IS DISTINCT FROM p.amount
  OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=p.tenant_id AND a.site_id=100 AND a.entity_type='supplier_payment' AND a.entity_id=p.id::text AND a.action IN ('post_payment','post_batch_payment'))<>1))
 OR (SELECT count(*) FROM public.supplier_payment_allocations a JOIN public.supplier_payments p ON p.tenant_id=a.tenant_id AND p.id=a.payment_id WHERE p.tenant_id=10 AND p.company_account_id=390021)<>4
 OR (SELECT sum(a.amount) FROM public.supplier_payment_allocations a JOIN public.supplier_payments p ON p.tenant_id=a.tenant_id AND p.id=a.payment_id WHERE p.tenant_id=10 AND p.company_account_id=390021 AND a.purchase_id=$p1) IS DISTINCT FROM 5::numeric
 OR (SELECT sum(a.amount) FROM public.supplier_payment_allocations a JOIN public.supplier_payments p ON p.tenant_id=a.tenant_id AND p.id=a.payment_id WHERE p.tenant_id=10 AND p.company_account_id=390021 AND a.purchase_id=$p2) IS DISTINCT FROM 4::numeric
 OR (SELECT sum(a.amount) FROM public.supplier_payment_allocations a JOIN public.supplier_payments p ON p.tenant_id=a.tenant_id AND p.id=a.payment_id WHERE p.tenant_id=10 AND p.company_account_id=390021 AND a.purchase_id=$p3) IS DISTINCT FROM 5::numeric
 THEN RAISE EXCEPTION 'supplier payment concurrent effects mismatch'; END IF;
END \$verify\$;
SQL
supplier_before="$(supplier_fingerprint)"
for sql in "$pay1" "$pay2" "$pay3"; do
 result="$(printf '%s\n' "$sql" | run_sql)"
 [[ "$result" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
done
[[ "$(supplier_fingerprint)" == "$supplier_before" ]]
echo PR359_SUPPLIER_SINGLE_BATCH_PAYMENT_CONCURRENCY_REPLAY_PASS

# Two individually affordable allocations to the same invoice exceed its balance.
pay4="$(payment "$p1" 5 pr359-sup-pay-c)"
pay5="DO \$reject\$ BEGIN BEGIN PERFORM * FROM public.powerhub_inventory_record_supplier_payment(10,100,1,$p1,390021,1,'$pay_date'::date,'pr359-sup-pay-excess','PR359 supplier concurrency','pr359-sup-pay-excess'); RAISE EXCEPTION 'unexpected allocation success'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'PURCHASE_BALANCE_EXCEEDED' THEN RAISE; END IF; END; END \$reject\$;"
before="$(revision)"
wait_pair "$(wrap_receive "$pay4")" "$pay5" COMMIT
[[ "$(revision)" == "$((before+4))" ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF EXISTS(SELECT 1 FROM public.supplier_payments WHERE tenant_id=10 AND operation_key='pr359-sup-pay-excess')
 OR EXISTS(SELECT 1 FROM public.account_transactions WHERE tenant_id=10 AND account_id=390021 AND reference_no='pr359-sup-pay-excess')
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND metadata->>'operationKey'='pr359-sup-pay-excess')
 OR (SELECT sum(a.amount) FROM public.supplier_payment_allocations a JOIN public.supplier_payments p ON p.tenant_id=a.tenant_id AND p.id=a.payment_id WHERE p.tenant_id=10 AND p.company_account_id=390021 AND p.status='posted' AND a.purchase_id=$p1) IS DISTINCT FROM 10::numeric
 OR (SELECT sum(amount) FROM public.account_transactions WHERE tenant_id=10 AND account_id=390021 AND transaction_type='withdrawal') IS DISTINCT FROM 19::numeric
 THEN RAISE EXCEPTION 'supplier over-allocation effects mismatch'; END IF;
END \$verify\$;
SQL
echo PR359_SUPPLIER_CONCURRENT_OVERALLOCATION_REJECT_PASS

# Two sessions reverse the same batch; only one compensating posting may persist.
batch_id="$(run_sql <<'SQL'
SELECT id FROM public.supplier_payments WHERE tenant_id=10 AND operation_key='pr359-sup-pay-batch';
SQL
)"
[[ "$batch_id" =~ ^[1-9][0-9]*$ ]]
reverse_sql="SELECT payment_id::text||'|'||status||'|'||replayed::text FROM public.powerhub_inventory_reverse_supplier_payment_flexible(10,100,1,$batch_id,'PR359 concurrent batch reversal');"
reverse_replay="DO \$reverse\$ DECLARE r record; BEGIN SELECT * INTO STRICT r FROM public.powerhub_inventory_reverse_supplier_payment_flexible(10,100,1,$batch_id,'PR359 concurrent batch reversal'); IF r.replayed IS DISTINCT FROM true OR r.status IS DISTINCT FROM 'reversed' THEN RAISE EXCEPTION 'reversal replay mismatch'; END IF; END \$reverse\$;"
before="$(revision)"
wait_pair "$(wrap_receive "$reverse_sql")" "$reverse_replay" COMMIT
[[ "$(revision)" == "$((before+2))" ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.supplier_payments WHERE tenant_id=10 AND id=$batch_id AND status='reversed')
 OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=10 AND account_id=390021 AND transaction_type='deposit' AND amount=7 AND reference_no='REV-SUPPLIER-PAYMENT-$batch_id')<>1
 OR (SELECT count(*) FROM public.supplier_ledger_entries WHERE tenant_id=10 AND supplier_payment_id=$batch_id AND entry_type='reversal' AND credit_amount=7)<>1
 OR (SELECT count(*) FROM public.supplier_payment_allocations WHERE tenant_id=10 AND payment_id=$batch_id)<>2
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND entity_type='supplier_payment' AND entity_id='$batch_id' AND action='reverse')<>1
 OR (SELECT 100+sum(CASE WHEN transaction_type='deposit' THEN amount ELSE -amount END) FROM public.account_transactions WHERE tenant_id=10 AND account_id=390021) IS DISTINCT FROM 88::numeric
 OR EXISTS(SELECT 1 FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=100 AND entity_type='supplier_ledger')
 THEN RAISE EXCEPTION 'supplier reversal concurrent effects mismatch'; END IF;
END \$verify\$;
SQL
supplier_before="$(supplier_fingerprint)"
[[ "$(printf '%s\n' "$reverse_sql" | run_sql)" == "$batch_id|reversed|true" ]]
[[ "$(supplier_fingerprint)" == "$supplier_before" ]]
echo PR359_SUPPLIER_BATCH_REVERSAL_CONCURRENCY_REPLAY_PASS
echo PR359_SUPPLIER_FULL_PRODUCER_APPROVED=FALSE

# Actual return producers: shared warehouse/item, cash and non-cash returns.
return_call() {
 local purchase="$1" key="$2" refund="$3" account="$4" line
 line="$(printf '%s\n' "SELECT id FROM public.supplier_purchase_lines WHERE tenant_id=10 AND purchase_id=$purchase;" | run_sql)"
 [[ "$line" =~ ^[1-9][0-9]*$ ]]
 printf "SELECT return_id::text||'|'||replayed::text FROM public.powerhub_inventory_return_to_supplier(10,100,1,%s,'%s'::date,'%s','PR359 concurrent return',null,jsonb_build_array(jsonb_build_object('purchase_line_id',%s,'quantity',0.5)),%s,%s);" "$purchase" "$pay_date" "$key" "$line" "$refund" "$account"
}
ret1="$(return_call "$p2" pr359-return-a 0 null)"
ret2="$(return_call "$p3" pr359-return-b 5 390021)"
ret3="$(return_call "$p3" pr359-return-c 0 null)"
ret4="$(return_call "$p3" pr359-return-excess 0 null)"
stock_state() {
 run_sql <<'SQL'
SELECT coalesce(sum(CASE WHEN m.movement_type IN ('opening_balance','purchase_receipt','adjustment_in','return_from_issue') THEN m.quantity ELSE -m.quantity END),0)::text||'|'||
 coalesce(sum(CASE WHEN m.movement_type IN ('opening_balance','purchase_receipt','adjustment_in','return_from_issue') THEN m.total_cost_amount ELSE -m.total_cost_amount END),0)::text
FROM public.inventory_stock_movements m
WHERE m.tenant_id=10 AND m.site_id=100
 AND m.warehouse_id=(SELECT id FROM public.inventory_warehouses WHERE tenant_id=10 AND site_id=100 AND code='PUR-WF-MAIN')
 AND m.item_id=(SELECT id FROM public.inventory_items WHERE tenant_id=10 AND sku='PUR-WF-ITEM-01');
SQL
}
IFS='|' read -r stock_quantity_before stock_value_before <<<"$(stock_state)"
[[ "$stock_quantity_before" =~ ^[0-9]+(\.[0-9]+)?$ && "$stock_value_before" =~ ^[0-9]+(\.[0-9]+)?$ ]]
before="$(revision)"
wait_pair "$(wrap_receive "$ret1")" "$(wrap_receive "$ret2")" ROLLBACK
[[ "$(revision)" == "$((before+5))" ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF EXISTS(SELECT 1 FROM public.supplier_purchase_returns WHERE tenant_id=10 AND operation_key='pr359-return-a')
 OR EXISTS(SELECT 1 FROM public.supplier_purchase_return_lines WHERE tenant_id=10 AND purchase_id=$p2)
 OR EXISTS(SELECT 1 FROM public.inventory_stock_movements WHERE tenant_id=10 AND purchase_id=$p2 AND movement_type='supplier_return')
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND metadata->>'operationKey'='pr359-return-a')
 THEN RAISE EXCEPTION 'supplier return rollback leaked effects'; END IF;
END \$verify\$;
SQL
# Returning half of p2 reduces its unpaid balance from 6 to 1. A payment
# of 2 was affordable before the return but must fail after purchase-row wait.
mixed_payment="DO \$reject\$ BEGIN BEGIN PERFORM * FROM public.powerhub_inventory_record_supplier_payment(10,100,1,$p2,390021,2,'$pay_date'::date,'pr359-return-payment-race','PR359 concurrent payment','pr359-return-payment-race'); RAISE EXCEPTION 'unexpected payment success'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'PURCHASE_BALANCE_EXCEEDED' THEN RAISE; END IF; END; END \$reject\$;"
before="$(revision)"
wait_pair "$(wrap_receive "$ret1")" "$mixed_payment" COMMIT
[[ "$(revision)" == "$((before+4))" ]]
echo PR359_SUPPLIER_RETURN_PAYMENT_CONCURRENT_BALANCE_PASS
# The remaining half of p3 can be returned once, never twice.
reject_return="DO \$reject\$ BEGIN BEGIN PERFORM * FROM (${ret4%;}) r; RAISE EXCEPTION 'unexpected excess return success'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUPPLIER_RETURN_EXCEEDS_UNRETURNED_RECEIPT' THEN RAISE; END IF; END; END \$reject\$;"
before="$(revision)"
wait_pair "$(wrap_receive "$ret3")" "$reject_return" COMMIT
[[ "$(revision)" == "$((before+4))" ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.supplier_purchase_returns WHERE tenant_id=10 AND operation_key IN ('pr359-return-a','pr359-return-b','pr359-return-c') AND status='posted' AND total_credit_amount=5)<>3
 OR EXISTS(SELECT 1 FROM public.supplier_purchase_returns WHERE tenant_id=10 AND operation_key='pr359-return-excess')
 OR EXISTS(SELECT 1 FROM public.supplier_payments WHERE tenant_id=10 AND operation_key='pr359-return-payment-race')
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND metadata->>'operationKey' IN ('pr359-return-excess','pr359-return-payment-race'))
 OR (SELECT count(*) FROM public.supplier_purchase_return_lines l JOIN public.supplier_purchase_returns r ON r.tenant_id=l.tenant_id AND r.id=l.return_id WHERE r.tenant_id=10 AND r.operation_key IN ('pr359-return-a','pr359-return-b','pr359-return-c') AND l.quantity=0.5 AND l.base_quantity=0.5 AND l.supplier_credit_amount=5)<>3
 OR EXISTS(SELECT 1 FROM public.supplier_purchase_returns r WHERE r.tenant_id=10 AND r.operation_key IN ('pr359-return-a','pr359-return-b','pr359-return-c') AND (
   (SELECT sum(l.stock_cost_amount) FROM public.supplier_purchase_return_lines l WHERE l.tenant_id=r.tenant_id AND l.return_id=r.id) IS DISTINCT FROM r.stock_cost_amount
   OR (SELECT count(*) FROM public.supplier_ledger_entries e WHERE e.tenant_id=r.tenant_id AND e.supplier_return_id=r.id AND e.entry_type='supplier_return' AND e.debit_amount=5)<>1
   OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=r.tenant_id AND a.entity_type='supplier_purchase_return' AND a.entity_id=r.id::text AND a.action='post')<>1))
 OR EXISTS(SELECT 1 FROM public.supplier_purchase_return_lines l JOIN public.supplier_purchase_returns r ON r.tenant_id=l.tenant_id AND r.id=l.return_id LEFT JOIN public.inventory_stock_movements m ON m.tenant_id=l.tenant_id AND m.id=l.stock_movement_id WHERE r.tenant_id=10 AND r.operation_key IN ('pr359-return-a','pr359-return-b','pr359-return-c') AND (m.id IS NULL OR m.movement_type<>'supplier_return' OR m.quantity IS DISTINCT FROM l.base_quantity OR m.total_cost_amount IS DISTINCT FROM l.stock_cost_amount))
 OR (SELECT count(*) FROM public.account_transactions t JOIN public.supplier_purchase_returns r ON r.tenant_id=t.tenant_id AND r.id=t.related_supplier_return_id WHERE r.tenant_id=10 AND r.operation_key IN ('pr359-return-a','pr359-return-b','pr359-return-c') AND t.account_id=390021 AND t.transaction_type='deposit' AND t.amount=5)<>1
 OR (SELECT count(*) FROM public.supplier_ledger_entries e JOIN public.supplier_purchase_returns r ON r.tenant_id=e.tenant_id AND r.id=e.supplier_return_id WHERE r.tenant_id=10 AND r.operation_key IN ('pr359-return-a','pr359-return-b','pr359-return-c') AND e.entry_type='credit_note' AND e.credit_amount=5)<>1
 OR (SELECT 100+sum(CASE WHEN transaction_type='deposit' THEN amount ELSE -amount END) FROM public.account_transactions WHERE tenant_id=10 AND account_id=390021) IS DISTINCT FROM 93::numeric
 THEN RAISE EXCEPTION 'supplier return concurrent effects mismatch'; END IF;
END \$verify\$;
SQL
IFS='|' read -r stock_quantity_after stock_value_after <<<"$(stock_state)"
[[ "$stock_quantity_after" =~ ^[0-9]+(\.[0-9]+)?$ && "$stock_value_after" =~ ^[0-9]+(\.[0-9]+)?$ ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF $stock_quantity_before::numeric-$stock_quantity_after::numeric IS DISTINCT FROM 1.5::numeric
 OR $stock_value_before::numeric-$stock_value_after::numeric IS DISTINCT FROM
  (SELECT sum(stock_cost_amount) FROM public.supplier_purchase_returns WHERE tenant_id=10 AND operation_key IN ('pr359-return-a','pr359-return-b','pr359-return-c'))
 THEN RAISE EXCEPTION 'supplier return stock quantity/value mismatch'; END IF;
END \$verify\$;
SQL
return_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id) FROM public.supplier_purchase_returns r WHERE r.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.supplier_purchase_return_lines l WHERE l.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) FROM public.inventory_stock_movements m WHERE m.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.supplier_ledger_entries e WHERE e.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.audit_logs a WHERE a.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.site_id,s.entity_type) FROM public.powerhub_sync_scope_state s WHERE s.tenant_id=10)
)::text);
SQL
}
return_before="$(return_fingerprint)"
cash_before="$(supplier_fingerprint)"
for sql in "$ret1" "$ret2" "$ret3"; do
 result="$(printf '%s\n' "$sql" | run_sql)"
 [[ "$result" =~ ^[1-9][0-9]*\|true$ ]]
done
[[ "$(return_fingerprint)" == "$return_before" && "$(supplier_fingerprint)" == "$cash_before" ]]
echo PR359_SUPPLIER_RETURN_STOCK_REFUND_CONCURRENCY_REPLAY_PASS
echo PR359_SUPPLIER_FULL_PRODUCER_APPROVED=FALSE

# Independent real trigger composition in field reader fixture.
db=field_reading_distribution_test
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'field_reading_distribution_test'
 OR EXISTS(SELECT 1 FROM public.sites WHERE id=12)
 OR NOT EXISTS(SELECT 1 FROM public.field_reading_distribution_settings WHERE tenant_id=1 AND site_id=11 AND is_enabled AND reader_user_ids @> ARRAY[11,12]::bigint[])
 THEN RAISE EXCEPTION 'field multi-site disposable fixture required'; END IF;
END $guard$;
INSERT INTO public.sites(id,tenant_id) VALUES(12,1);
INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,permissions) VALUES
 (1,12,11,'technician','["recordReadings","accessFieldApp"]'),
 (1,12,12,'technician','["recordReadings","accessFieldApp"]');
INSERT INTO public.subscribers(id,tenant_id,site_id,address) VALUES(1201,1,12,'PR359 A'),(1202,1,12,'PR359 B');
SELECT * FROM public.powerhub_configure_field_reading_distribution(1,12,1,true,ARRAY[11,12]::bigint[]);
SQL
field_other() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.site_id) FROM public.field_reading_distribution_settings s WHERE s.tenant_id=2),
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.id) FROM public.subscribers s WHERE s.tenant_id=2),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.audit_logs a WHERE a.tenant_id=2)
)::text);
SQL
}
field_other_before="$(field_other)"
member_disable="UPDATE public.tenant_members SET is_active=false WHERE tenant_id=1 AND user_id=11;"
profile_disable="UPDATE public.staff_profiles SET is_active=false WHERE tenant_id=1 AND site_id=12 AND user_id=12;"
wait_pair "$member_disable" "$profile_disable" ROLLBACK
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.tenant_members WHERE tenant_id=1 AND user_id=11 AND is_active)
 OR NOT EXISTS(SELECT 1 FROM public.field_reading_distribution_settings WHERE tenant_id=1 AND site_id=11 AND is_enabled AND reader_user_ids @> ARRAY[11,12]::bigint[])
 OR NOT EXISTS(SELECT 1 FROM public.field_reading_distribution_settings WHERE tenant_id=1 AND site_id=12 AND NOT is_enabled AND cardinality(reader_user_ids)=0)
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=1 AND site_id=12 AND assigned_reader_user_id IS NOT NULL)
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=1 AND site_id=12 AND action='auto_disable_no_active_readers' AND after_data->>'disabledUserId'='12')<>1
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=1 AND site_id=12 AND action='auto_disable_no_active_readers' AND after_data->>'disabledUserId'='11')
 THEN RAISE EXCEPTION 'field multi-site rollback mismatch'; END IF;
END $verify$;
UPDATE public.staff_profiles SET is_active=true WHERE tenant_id=1 AND site_id=12 AND user_id=12;
SELECT * FROM public.powerhub_configure_field_reading_distribution(1,12,1,true,ARRAY[11,12]::bigint[]);
SQL
wait_pair "$member_disable" "$profile_disable" COMMIT
run_sql <<'SQL'
DO $verify$ BEGIN
 IF EXISTS(SELECT 1 FROM public.tenant_members WHERE tenant_id=1 AND user_id=11 AND is_active)
 OR (SELECT count(*) FROM public.field_reading_distribution_settings WHERE tenant_id=1 AND site_id IN(11,12) AND NOT is_enabled AND cardinality(reader_user_ids)=0)<>2
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=1 AND site_id IN(11,12) AND assigned_reader_user_id IS NOT NULL)
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=1 AND site_id=12 AND action='auto_disable_no_active_readers' AND after_data->>'disabledUserId'='11')<>1
 THEN RAISE EXCEPTION 'field multi-site commit mismatch'; END IF;
END $verify$;
SQL
[[ "$(field_other)" == "$field_other_before" ]]
echo PR359_FIELD_MULTISITE_MEMBERSHIP_PROFILE_CONCURRENCY_PASS
echo PR359_FIELD_GLOBAL_LOCK_ORDER_APPROVED=FALSE

# Actual mobile RPC vs owner reassignment. Re-enable two eligible readers
# after the previous membership/profile races. Fixture only, no Android claim.
run_sql <<'SQL'
UPDATE public.tenant_members SET is_active=true WHERE tenant_id=1 AND user_id=11;
UPDATE public.staff_profiles SET is_active=true WHERE tenant_id=1 AND site_id=12 AND user_id=12;
SELECT * FROM public.powerhub_configure_field_reading_distribution(1,12,1,true,ARRAY[11,12]::bigint[]);
UPDATE public.subscribers SET assigned_reader_user_id=11 WHERE tenant_id=1 AND site_id=12 AND id IN(1201,1202);
SQL
reading_at="$(run_sql <<'SQL'
SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"');
SQL
)"
[[ "$reading_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{6}Z$ ]]
mobile() {
 printf "SELECT reading_id::text||'|'||replayed::text FROM public.powerhub_mobile_create_field_reading(1,12,11,%s,'a3590000-0000-4000-9000-%012d','%s'::timestamptz,125.50,'manual',null,null,'',false,false,'technician',null,null);" "$1" "$2" "$reading_at"
}
move() {
 printf "DO \$move\$ BEGIN PERFORM * FROM public.powerhub_move_subscriber_field_reader(1,12,1,%s,12); END \$move\$;" "$1"
}
mob1="$(mobile 1201 1)"
mob2="$(mobile 1202 2)"
# Transfer holds the actual subscriber row; old actor must be rejected on commit.
reject_mobile="DO \$reject\$ BEGIN BEGIN PERFORM * FROM (${mob1%;}) r; RAISE EXCEPTION 'unexpected stale reader success'; EXCEPTION WHEN SQLSTATE '42501' THEN IF SQLERRM<>'FIELD_READER_ASSIGNMENT_CHANGED' THEN RAISE; END IF; END; END \$reject\$;"
wait_pair "$(move 1201)" "$reject_mobile" COMMIT
# If transfer rolls back, the original reader must still be able to submit.
wait_pair "$(move 1202)" "$(wrap_receive "$mob2")" ROLLBACK
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=1 AND site_id=12 AND id=1201 AND assigned_reader_user_id=12)
 OR NOT EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=1 AND site_id=12 AND id=1202 AND assigned_reader_user_id=11)
 OR EXISTS(SELECT 1 FROM public.meter_readings WHERE client_operation_id='a3590000-0000-4000-9000-000000000001')
 OR (SELECT count(*) FROM public.meter_readings WHERE tenant_id=1 AND subscriber_id=1202 AND entered_by_user_id=11 AND reading_value=125.50 AND client_operation_id='a3590000-0000-4000-9000-000000000002')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=1 AND site_id=12 AND entity_type='meter_reading' AND action='mobile_create' AND after_data->>'clientOperationId'='a3590000-0000-4000-9000-000000000002')<>1
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=1 AND site_id=12 AND entity_type='meter_reading' AND after_data->>'clientOperationId'='a3590000-0000-4000-9000-000000000001')
 THEN RAISE EXCEPTION 'mobile assignment race effects mismatch'; END IF;
END $verify$;
SQL
echo PR359_FIELD_MOBILE_TRANSFER_COMMIT_ROLLBACK_PASS
# Reading-first: owner transfer waits for a new reading's subscriber lock.
mob3="$(mobile 1202 3)"
 # The existing fixture has no same-cycle constraint; this is assignment/replay proof only.
wait_pair "$(wrap_receive "$mob3")" "$(move 1202)" COMMIT
field_reading_id="$(run_sql <<'SQL'
SELECT id FROM public.meter_readings WHERE client_operation_id='a3590000-0000-4000-9000-000000000003';
SQL
)"
[[ "$field_reading_id" =~ ^[1-9][0-9]*$ ]]
field_reading_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id) FROM public.meter_readings r),
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.id) FROM public.subscribers s),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.audit_logs a)
)::text);
SQL
}
field_before="$(field_reading_fingerprint)"
[[ "$(printf '%s\n' "$mob3" | run_sql)" == "$field_reading_id|true" ]]
[[ "$(field_reading_fingerprint)" == "$field_before" ]]
[[ "$(field_other)" == "$field_other_before" ]]
echo PR359_FIELD_MOBILE_READING_FIRST_REPLAY_PASS
echo PR359_FIELD_ANDROID_RUNTIME_APPROVED=FALSE

# Actual C4 close versus D4 guarded source writes. This database retains the
# existing synthetic source aggregator; not production statement acceptance.
db=financial_d4_source_guard_test
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'financial_d4_source_guard_test'
 OR (SELECT count(*) FROM public.financial_accrual_period_reviews WHERE tenant_id=901 AND site_id=9101 AND period IN('2026-09','2026-10') AND status='draft')<>2
 THEN RAISE EXCEPTION 'D4 disposable review prerequisites missing'; END IF;
END $guard$;
-- Make the synthetic aggregate report stock source changes, not a fabricated
-- success. An inserted invalid source must prevent C4 from closing.
CREATE FUNCTION public.pr359_d4_stock_dirty() RETURNS trigger LANGUAGE plpgsql AS $fixture$
BEGIN
 IF NEW.tenant_id=901 AND NEW.site_id=9101 THEN
 UPDATE public.d2_sources SET blockers='{"invalidInventoryCount":1}'::jsonb
 WHERE tenant_id=NEW.tenant_id AND site_id=NEW.site_id
 AND period=to_char(NEW.occurred_at AT TIME ZONE 'Asia/Gaza','YYYY-MM');
 END IF;
 RETURN NEW;
END $fixture$;
CREATE TRIGGER pr359_d4_stock_dirty AFTER INSERT ON public.inventory_stock_movements
FOR EACH ROW EXECUTE FUNCTION public.pr359_d4_stock_dirty();
SQL
close9="DO \$close\$ BEGIN PERFORM public.powerhub_financial_accrual_period_lock(901,9101,'2026-09',9902); END \$close\$;"
close10="DO \$close\$ BEGIN PERFORM public.powerhub_financial_accrual_period_lock(901,9101,'2026-10',9902); END \$close\$;"
stock9="INSERT INTO public.inventory_stock_movements(id,tenant_id,site_id,item_id,warehouse_id,movement_type,quantity,unit_cost,total_cost_amount,occurred_at,operation_key) VALUES(390091,901,9101,7,2,'issue',1,4,4,'2026-09-12 12:00+03','PR359-D4-STOCK-SEP');"
purchase10="INSERT INTO public.supplier_purchases(id,tenant_id,site_id,supplier_id,warehouse_id,invoice_date,status,subtotal_amount,discount_amount,tax_amount,other_charges_amount,total_amount,payment_mode) VALUES(390092,901,9101,25,2,'2026-10-12','confirmed',10,0,0,0,10,'credit');"
reject_close9="DO \$reject\$ BEGIN BEGIN PERFORM public.powerhub_financial_accrual_period_lock(901,9101,'2026-09',9902); RAISE EXCEPTION 'unexpected close success'; EXCEPTION WHEN SQLSTATE '22023' THEN IF SQLERRM<>'ACCRUAL_CLOSE_UNRESOLVED_SOURCE_invalidInventoryCount' THEN RAISE; END IF; END; END \$reject\$;"
wait_pair "$stock9" "$reject_close9" COMMIT
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.inventory_stock_movements WHERE id=390091 AND tenant_id=901 AND site_id=9101)
 OR NOT EXISTS(SELECT 1 FROM public.financial_accrual_period_reviews WHERE tenant_id=901 AND site_id=9101 AND period='2026-09' AND status='draft' AND source_fingerprint IS NULL)
 THEN RAISE EXCEPTION 'stock-first C4 close mismatch'; END IF;
END $verify$;
SQL
# Real C4 transaction holds the period key, purchase writer waits then rejects.
reject_purchase10="DO \$reject\$ BEGIN BEGIN $purchase10 RAISE EXCEPTION 'unexpected purchase success'; EXCEPTION WHEN SQLSTATE '22023' THEN IF SQLERRM<>'D4_ACCRUAL_SOURCE_PERIOD_LOCKED' THEN RAISE; END IF; END; END \$reject\$;"
wait_pair "$close10" "$reject_purchase10" COMMIT
run_sql <<'SQL'
DO $verify$ BEGIN
 IF EXISTS(SELECT 1 FROM public.supplier_purchases WHERE id=390092)
 OR NOT EXISTS(SELECT 1 FROM public.financial_accrual_period_reviews WHERE tenant_id=901 AND site_id=9101 AND period='2026-10' AND status='locked' AND locked_by_user_id=9902 AND source_fingerprint IS NOT NULL AND locked_snapshot IS NOT NULL)
 OR (public.powerhub_financial_accrual_period_review_status(901,9101,'2026-10')->>'driftDetected')::boolean IS DISTINCT FROM false
 OR (public.powerhub_financial_accrual_period_lock(901,9101,'2026-10',9902)->>'alreadyLocked')::boolean IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'close-first purchase rejection or replay mismatch'; END IF;
END $verify$;
SQL
echo PR359_D4_ACTUAL_CLOSE_STOCK_PURCHASE_RACE_PASS
echo PR359_FULL_FINANCIAL_CLOSE_APPROVED=FALSE

# Cross-family supplier payment lock-order characterization, actual RPCs.
# A is paused by a third backend holding only the purchase row. B locks the
# supplier and waits for A's raw account key. Releasing the barrier exposes
# the supplier FK KEY SHARE / FOR UPDATE inversion without fabricated errors.
db=maintenance_phase_c_test
single_race="$(payment "$p2" 0.5 pr359-supplier-lock-single)"
batch_race="SELECT payment_id::text||'|'||account_transaction_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_supplier_payment_batch(10,100,1,$pay_supplier,390021,1,'$pay_date'::date,'pr359-supplier-lock-batch','PR359 lock order','pr359-supplier-lock-batch',jsonb_build_array(jsonb_build_object('purchase_id',$p3,'amount',1)));"
batch_identity='public.powerhub_inventory_record_supplier_payment_batch(bigint,bigint,bigint,bigint,bigint,numeric,date,text,text,text,jsonb)'
run_sql <<SQL >"$tmp/supplier-batch-original.sql"
SELECT pg_get_functiondef('$batch_identity'::regprocedure)||';';
SQL
batch_metadata_sql="SELECT to_jsonb(p)-'prosrc' FROM pg_proc p WHERE p.oid='$batch_identity'::regprocedure;"
batch_metadata="$(printf '%s\n' "$batch_metadata_sql" | run_sql)"
wait_edge() {
 local waiter="$1" blocker="$2" n
 for _ in $(seq 1 100); do
  n="$(run_sql <<SQL
SELECT count(*) FROM pg_stat_activity a JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(a.pid))
WHERE a.datname=current_database() AND b.datname=current_database()
AND a.application_name='$waiter' AND b.application_name='$blocker' AND a.wait_event_type='Lock';
SQL
)"
  [[ "$n" == 1 ]] && return 0
  sleep .1
 done
 cat "$tmp/supplier-race-a.err" "$tmp/supplier-race-b.err" >&2
 return 1
}
supplier_order_race() {
 local mode="$1" finish="$2" n rc_a rc_b
 # Barrier backend lives in a coprocess; A/B are separately tracked psql jobs.
 coproc BARRIER { run_sql 2>"$tmp/supplier-race-barrier.err"; }
 local barrier_pid="$BARRIER_PID" barrier_in="${BARRIER[1]}" barrier_out="${BARRIER[0]}"
 printf '%s\n' "SET application_name='pr359_supplier_barrier';" "SET statement_timeout='30s';" 'BEGIN;' "DO \$hold\$ BEGIN PERFORM 1 FROM public.supplier_purchases WHERE tenant_id=10 AND id=$p2 FOR UPDATE; END \$hold\$;" "SELECT 'BARRIER_HELD';" >&"$barrier_in"
 IFS= read -r -t 20 n <&"$barrier_out"
 [[ "$n" == BARRIER_HELD ]]
 {
  printf '%s\n' "SET application_name='pr359_supplier_race_a';" "SET statement_timeout='30s';" "SET deadlock_timeout='100ms';" 'BEGIN;' "$single_race" "$finish;"
 } | run_sql >"$tmp/supplier-race-a.out" 2>"$tmp/supplier-race-a.err" &
 a_pid="$!"
 wait_edge pr359_supplier_race_a pr359_supplier_barrier
 {
  printf '%s\n' "SET application_name='pr359_supplier_race_b';" "SET statement_timeout='30s';" "SET deadlock_timeout='5s';" 'BEGIN;' "$batch_race" "$finish;"
 } | run_sql >"$tmp/supplier-race-b.out" 2>"$tmp/supplier-race-b.err" &
 b_pid="$!"
 wait_edge pr359_supplier_race_b pr359_supplier_race_a
 # B must be waiting for the raw account advisory lock, not a random row.
 n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a ON a.pid=l.pid
WHERE a.datname=current_database() AND a.application_name='pr359_supplier_race_b'
AND l.locktype='advisory' AND NOT l.granted AND l.objsubid=1
AND l.classid=0 AND l.objid=390021;
SQL
)"
 [[ "$n" == 1 ]]
 printf '%s\n' 'ROLLBACK;' '\q' >&"$barrier_in"
 wait "$barrier_pid"
 rc_a=0; rc_b=0
 wait "$a_pid" || rc_a=$?
 a_pid=''
 wait "$b_pid" || rc_b=$?
 b_pid=''
 if [[ "$mode" == original ]]; then
  [[ $(( (rc_a!=0)+(rc_b!=0) )) == 1 ]] || { cat "$tmp/supplier-race-a.err" "$tmp/supplier-race-b.err" >&2; return 1; }
  if [[ "$rc_a" != 0 ]]; then grep -q '40P01:.*deadlock detected' "$tmp/supplier-race-a.err"
  else grep -q '40P01:.*deadlock detected' "$tmp/supplier-race-b.err"; fi
 else
  [[ "$rc_a" == 0 && "$rc_b" == 0 ]] || { cat "$tmp/supplier-race-a.err" "$tmp/supplier-race-b.err" >&2; return 1; }
  grep -Eq '^[0-9]+\|[0-9]+\|false$' "$tmp/supplier-race-a.out"
  grep -Eq '^[0-9]+\|[0-9]+\|false$' "$tmp/supplier-race-b.out"
 fi
}
supplier_before="$(supplier_fingerprint)"
return_before="$(return_fingerprint)"
supplier_order_race original ROLLBACK
[[ "$(supplier_fingerprint)" == "$supplier_before" && "$(return_fingerprint)" == "$return_before" ]]
echo PR359_SUPPLIER_SINGLE_BATCH_FK_LOCK_INVERSION_REPRODUCED
echo PR359_SUPPLIER_SINGLE_BATCH_INVERSION_ATOMIC_ROLLBACK_PASS

# Candidate only: move the batch supplier row lock behind the raw account
# lock. Preserve the supplier validation, original body metadata and ACL.
run_sql <<'SQL'
DO $candidate$
DECLARE
 def text;
 supplier_block text:=$block$  select s.* into v_supplier from public.suppliers s
  where s.tenant_id=p_tenant_id and s.id=p_supplier_id for update;
  if not found then raise exception 'SUPPLIER_OUT_OF_SCOPE' using errcode='P0001'; end if;
  if not v_supplier.is_active then raise exception 'SUPPLIER_INACTIVE' using errcode='P0001'; end if;$block$;
 account_anchor text:=$anchor$  if not v_account.is_active then raise exception 'COMPANY_ACCOUNT_INACTIVE' using errcode='P0001'; end if;$anchor$;
BEGIN
 IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'supplier candidate disposable only'; END IF;
 SELECT pg_get_functiondef('public.powerhub_inventory_record_supplier_payment_batch(bigint,bigint,bigint,bigint,bigint,numeric,date,text,text,text,jsonb)'::regprocedure) INTO STRICT def;
 IF (length(def)-length(replace(def,supplier_block,'')))<>length(supplier_block)
 OR (length(def)-length(replace(def,account_anchor,'')))<>length(account_anchor)
 OR strpos(def,supplier_block)>=strpos(def,account_anchor)
 THEN RAISE EXCEPTION 'supplier batch definition drift'; END IF;
 EXECUTE replace(replace(def,supplier_block,''),account_anchor,account_anchor||chr(10)||supplier_block);
END $candidate$;
SQL
[[ "$(printf '%s\n' "$batch_metadata_sql" | run_sql)" == "$batch_metadata" ]]
supplier_order_race candidate ROLLBACK
[[ "$(supplier_fingerprint)" == "$supplier_before" && "$(return_fingerprint)" == "$return_before" ]]
before="$(revision)"
supplier_order_race candidate COMMIT
[[ "$(revision)" == "$((before+8))" ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.supplier_payments WHERE tenant_id=10 AND company_account_id=390021 AND operation_key IN('pr359-supplier-lock-single','pr359-supplier-lock-batch') AND status='posted')<>2
 OR (SELECT sum(amount) FROM public.supplier_payments WHERE tenant_id=10 AND operation_key IN('pr359-supplier-lock-single','pr359-supplier-lock-batch')) IS DISTINCT FROM 1.5::numeric
 OR (SELECT sum(t.amount) FROM public.account_transactions t JOIN public.supplier_payments p ON p.tenant_id=t.tenant_id AND p.id=t.related_supplier_payment_id WHERE p.tenant_id=10 AND p.operation_key IN('pr359-supplier-lock-single','pr359-supplier-lock-batch') AND t.account_id=390021 AND t.transaction_type='withdrawal') IS DISTINCT FROM 1.5::numeric
 OR (SELECT sum(a.amount) FROM public.supplier_payment_allocations a JOIN public.supplier_payments p ON p.tenant_id=a.tenant_id AND p.id=a.payment_id WHERE p.tenant_id=10 AND ((p.operation_key='pr359-supplier-lock-single' AND a.purchase_id=$p2) OR (p.operation_key='pr359-supplier-lock-batch' AND a.purchase_id=$p3))) IS DISTINCT FROM 1.5::numeric
 OR (SELECT sum(e.debit_amount) FROM public.supplier_ledger_entries e JOIN public.supplier_payments p ON p.tenant_id=e.tenant_id AND p.id=e.supplier_payment_id WHERE p.tenant_id=10 AND p.operation_key IN('pr359-supplier-lock-single','pr359-supplier-lock-batch') AND e.entry_type='payment') IS DISTINCT FROM 1.5::numeric
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND entity_type='supplier_payment' AND metadata->>'operationKey' IN('pr359-supplier-lock-single','pr359-supplier-lock-batch'))<>2
 OR (SELECT 100+sum(CASE WHEN transaction_type='deposit' THEN amount ELSE -amount END) FROM public.account_transactions WHERE tenant_id=10 AND account_id=390021) IS DISTINCT FROM 91.5::numeric
 THEN RAISE EXCEPTION 'supplier lock candidate committed reconciliation mismatch'; END IF;
END \$verify\$;
SQL
supplier_before="$(supplier_fingerprint)"
for sql in "$single_race" "$batch_race"; do
 result="$(printf '%s\n' "$sql" | run_sql)"
 [[ "$result" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
done
[[ "$(supplier_fingerprint)" == "$supplier_before" ]]
echo PR359_SUPPLIER_ACCOUNT_BEFORE_SUPPLIER_CANDIDATE_PASS
run_sql <"$tmp/supplier-batch-original.sql"
run_sql <<SQL >"$tmp/supplier-batch-restored.sql"
SELECT pg_get_functiondef('$batch_identity'::regprocedure)||';';
SQL
cmp "$tmp/supplier-batch-original.sql" "$tmp/supplier-batch-restored.sql"
[[ "$(printf '%s\n' "$batch_metadata_sql" | run_sql)" == "$batch_metadata" ]]
echo PR359_SUPPLIER_BATCH_DEFINITION_RESTORED_PASS
echo PR359_SUPPLIER_LOCK_CANDIDATE_RELEASE_APPROVED=FALSE
echo PR359_GLOBAL_LOCK_ORDER_APPROVED=FALSE


# Opening payable + mixed document allocation: actual independent RPC sessions.
# The new supplier and accounts are unique to this disposable fixture.
run_sql <<'SQL' >"$tmp/opening-fixture"
INSERT INTO public.suppliers(tenant_id,supplier_code,name,default_payment_terms_days,created_by_user_id)
VALUES(10,'PR359-OPENING-CONCURRENT','PR359 opening payable fixture',30,1) RETURNING id;
INSERT INTO public.company_accounts(id,tenant_id,name,account_type,opening_balance,is_active)
VALUES(390022,10,'PR359 opening cash A','cash',50,true),(390023,10,'PR359 opening cash B','cash',50,true);
SQL
open_supplier="$(cat "$tmp/opening-fixture")"
[[ "$open_supplier" =~ ^[1-9][0-9]*$ ]]
open_purchase="$(run_sql <<SQL
SELECT purchase_id FROM public.powerhub_inventory_create_purchase(
 10,100,1,$open_supplier,
 (SELECT id FROM public.inventory_warehouses WHERE tenant_id=10 AND site_id=100 AND code='PUR-WF-MAIN'),
 'PR359-OPENING-MIXED',current_date,null,30,'PR359-OPENING',null,'pr359-opening-mixed-invoice',
 jsonb_build_array(jsonb_build_object('item_id',(SELECT id FROM public.inventory_items WHERE tenant_id=10 AND sku='PUR-WF-ITEM-01'),
 'quantity',1,'unit','liter','units_to_base_factor',1,'unit_price',10,'discount_amount',0,'tax_amount',0))
);
SQL
)"
[[ "$open_purchase" =~ ^[1-9][0-9]*$ ]]
printf '%s\n' "$(confirm "$open_purchase")" | run_sql
opening_sql="SELECT ledger_entry_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_supplier_opening_balance(10,100,1,$open_supplier,20,'$pay_date'::date,'PR359-OPENING','Concurrent opening payable');"
before="$(revision)"
wait_pair "$(wrap_receive "$opening_sql")" "$(wrap_receive "$opening_sql")" ROLLBACK
[[ "$(revision)" == "$((before+1))" ]]
open_id="$(run_sql <<SQL
SELECT id FROM public.supplier_ledger_entries WHERE tenant_id=10 AND site_id=100 AND supplier_id=$open_supplier AND entry_type='opening_balance' AND credit_amount=20;
SQL
)"
[[ "$open_id" =~ ^[1-9][0-9]*$ ]]
opening_fingerprint() {
 run_sql <<SQL
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.supplier_ledger_entries e WHERE e.tenant_id=10 AND e.supplier_id=$open_supplier),
 (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.supplier_payments p WHERE p.tenant_id=10 AND p.supplier_id=$open_supplier),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.supplier_payment_allocations a JOIN public.supplier_payments p ON p.tenant_id=a.tenant_id AND p.id=a.payment_id WHERE p.tenant_id=10 AND p.supplier_id=$open_supplier),
 (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=10 AND t.account_id IN(390022,390023)),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.audit_logs a WHERE a.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.site_id,s.entity_type) FROM public.powerhub_sync_scope_state s WHERE s.tenant_id=10)
)::text);
SQL
}
opening_before="$(opening_fingerprint)"
opening_replay="DO \$replay\$ DECLARE r record; BEGIN SELECT * INTO STRICT r FROM public.powerhub_inventory_record_supplier_opening_balance(10,100,1,$open_supplier,20,'$pay_date'::date,'PR359-OPENING','Concurrent opening payable'); IF r.ledger_entry_id IS DISTINCT FROM $open_id::bigint OR r.replayed IS DISTINCT FROM true THEN RAISE EXCEPTION 'opening replay mismatch'; END IF; END \$replay\$;"
wait_pair "$opening_replay" "$opening_replay" COMMIT
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.supplier_ledger_entries WHERE tenant_id=10 AND site_id=100 AND supplier_id=$open_supplier AND entry_type='opening_balance')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='supplier_opening_balance' AND entity_id='$open_id' AND action='create')<>1
 THEN RAISE EXCEPTION 'opening payable durable effects mismatch'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_inventory_record_supplier_opening_balance(10,100,1,$open_supplier,21,'$pay_date'::date,'PR359-OPENING','Concurrent opening payable');
  RAISE EXCEPTION 'unexpected changed opening success';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'SUPPLIER_OPENING_BALANCE_ALREADY_EXISTS' THEN RAISE; END IF;
 END;
END \$verify\$;
SQL
[[ "$(opening_fingerprint)" == "$opening_before" ]]
echo PR359_SUPPLIER_OPENING_BALANCE_CONCURRENCY_REPLAY_PASS

# Different cash accounts still contend on the same supplier/opening liability.
# Individually valid mixed allocations exceed the opening amount together.
mixed_a="SELECT payment_id::text||'|'||account_transaction_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_supplier_payment_batch(10,100,1,$open_supplier,390022,12,'$pay_date'::date,'PR359-MIXED-A','Mixed opening and invoice','pr359-mixed-a',jsonb_build_array(jsonb_build_object('purchase_id',$open_purchase,'amount',4),jsonb_build_object('supplier_ledger_entry_id',$open_id,'amount',8)));"
mixed_b="SELECT payment_id::text||'|'||account_transaction_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_supplier_payment_batch(10,100,1,$open_supplier,390023,16,'$pay_date'::date,'PR359-MIXED-B','Mixed opening and invoice','pr359-mixed-b',jsonb_build_array(jsonb_build_object('purchase_id',$open_purchase,'amount',3),jsonb_build_object('supplier_ledger_entry_id',$open_id,'amount',13)));"
before="$(revision)"
wait_pair "$(wrap_receive "$mixed_a")" "$(wrap_receive "$mixed_b")" ROLLBACK
[[ "$(revision)" == "$((before+5))" ]]
mixed_b_id="$(run_sql <<'SQL'
SELECT id FROM public.supplier_payments WHERE tenant_id=10 AND operation_key='pr359-mixed-b';
SQL
)"
[[ "$mixed_b_id" =~ ^[1-9][0-9]*$ ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF EXISTS(SELECT 1 FROM public.supplier_payments WHERE tenant_id=10 AND operation_key='pr359-mixed-a')
 OR EXISTS(SELECT 1 FROM public.account_transactions WHERE tenant_id=10 AND account_id=390022)
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND metadata->>'operationKey'='pr359-mixed-a')
 OR (SELECT count(*) FROM public.supplier_payment_allocations WHERE tenant_id=10 AND payment_id=$mixed_b_id)<>2
 OR NOT EXISTS(SELECT 1 FROM public.supplier_payment_allocations WHERE tenant_id=10 AND payment_id=$mixed_b_id AND supplier_ledger_entry_id=$open_id AND amount=13)
 THEN RAISE EXCEPTION 'mixed allocation rollback mismatch'; END IF;
END \$verify\$;
SQL
mixed_reverse="SELECT payment_id::text||'|'||status||'|'||replayed::text FROM public.powerhub_inventory_reverse_supplier_payment_flexible(10,100,1,$mixed_b_id,'PR359 mixed document reversal');"
before="$(revision)"
[[ "$(printf '%s\n' "$mixed_reverse" | run_sql)" == "$mixed_b_id|reversed|false" ]]
[[ "$(revision)" == "$((before+2))" ]]
opening_before="$(opening_fingerprint)"
[[ "$(printf '%s\n' "$mixed_reverse" | run_sql)" == "$mixed_b_id|reversed|true" ]]
[[ "$(opening_fingerprint)" == "$opening_before" ]]
# A commits; B must now reject on the opening document, not the cash balance.
mixed_c="${mixed_b//PR359-MIXED-B/PR359-MIXED-C}"
mixed_c="${mixed_c//pr359-mixed-b/pr359-mixed-c}"
reject_mixed="DO \$reject\$ BEGIN BEGIN PERFORM * FROM (${mixed_c%;}) r; RAISE EXCEPTION 'unexpected excess opening allocation'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUPPLIER_OPENING_BALANCE_EXCEEDED' THEN RAISE; END IF; END; END \$reject\$;"
before="$(revision)"
wait_pair "$(wrap_receive "$mixed_a")" "$reject_mixed" COMMIT
[[ "$(revision)" == "$((before+5))" ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF EXISTS(SELECT 1 FROM public.supplier_payments WHERE tenant_id=10 AND operation_key='pr359-mixed-c')
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND metadata->>'operationKey'='pr359-mixed-c')
 OR (SELECT count(*) FROM public.supplier_payments WHERE tenant_id=10 AND supplier_id=$open_supplier AND status='posted' AND amount=12 AND operation_key='pr359-mixed-a')<>1
 OR (SELECT sum(a.amount) FROM public.supplier_payment_allocations a JOIN public.supplier_payments p ON p.tenant_id=a.tenant_id AND p.id=a.payment_id WHERE p.tenant_id=10 AND p.status='posted' AND a.supplier_ledger_entry_id=$open_id) IS DISTINCT FROM 8::numeric
 OR (SELECT sum(a.amount) FROM public.supplier_payment_allocations a JOIN public.supplier_payments p ON p.tenant_id=a.tenant_id AND p.id=a.payment_id WHERE p.tenant_id=10 AND p.status='posted' AND a.purchase_id=$open_purchase) IS DISTINCT FROM 4::numeric
 OR (SELECT sum(credit_amount-debit_amount) FROM public.supplier_ledger_entries WHERE tenant_id=10 AND site_id=100 AND supplier_id=$open_supplier) IS DISTINCT FROM 18::numeric
 OR (SELECT 50+sum(CASE WHEN transaction_type='deposit' THEN amount ELSE -amount END) FROM public.account_transactions WHERE tenant_id=10 AND account_id=390022) IS DISTINCT FROM 38::numeric
 OR (SELECT 50+sum(CASE WHEN transaction_type='deposit' THEN amount ELSE -amount END) FROM public.account_transactions WHERE tenant_id=10 AND account_id=390023) IS DISTINCT FROM 50::numeric
 OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=10 AND account_id=390023)<>2
 OR (SELECT count(*) FROM public.supplier_ledger_entries WHERE tenant_id=10 AND supplier_id=$open_supplier AND supplier_payment_id=$mixed_b_id AND entry_type='reversal' AND credit_amount=16)<>1
 THEN RAISE EXCEPTION 'mixed opening allocation reconciliation mismatch'; END IF;
END \$verify\$;
SQL
opening_before="$(opening_fingerprint)"
mixed_a_result="$(printf '%s\n' "$mixed_a" | run_sql)"
[[ "$mixed_a_result" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
[[ "$(opening_fingerprint)" == "$opening_before" ]]
echo PR359_SUPPLIER_MIXED_OPENING_ALLOCATION_REVERSAL_CONCURRENCY_PASS
echo PR359_SUPPLIER_FULL_PRODUCER_APPROVED=FALSE


# Actual supplier cash writers + actual Company Delta + actual branch resolver.
# Compose only the relevant versioned functions/triggers; unrelated source
# tables below are empty fixture prerequisites, not evidence for those writers.
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'maintenance_phase_c_test'
 OR to_regprocedure('public.powerhub_publish_company_account_delta(bigint,bigint,bigint[],boolean)') IS NOT NULL
 OR to_regprocedure('public.powerhub_set_account_transaction_site_scope()') IS NOT NULL
 OR EXISTS(SELECT 1 FROM public.company_accounts WHERE id=390024)
 THEN RAISE EXCEPTION 'disposable composed supplier/company fixture required'; END IF;
END $guard$;
ALTER TABLE public.sites ADD COLUMN IF NOT EXISTS name text NOT NULL DEFAULT 'Disposable site';
ALTER TABLE public.company_accounts ADD COLUMN IF NOT EXISTS phone_number text,
 ADD COLUMN IF NOT EXISTS color text,
 ADD COLUMN IF NOT EXISTS allow_payment_documentation boolean NOT NULL DEFAULT false,
 ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now(),
 ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();
ALTER TABLE public.account_transactions ADD COLUMN IF NOT EXISTS site_id bigint,
 ADD COLUMN IF NOT EXISTS related_expense_id bigint;
CREATE UNIQUE INDEX pr359_composed_sites_scope_idx ON public.sites(tenant_id,id);
CREATE UNIQUE INDEX pr359_composed_transactions_scope_idx ON public.account_transactions(tenant_id,id);
CREATE TABLE IF NOT EXISTS public.payments(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint NOT NULL);
CREATE TABLE IF NOT EXISTS public.expenses(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint NOT NULL,reference_no text,category text);
CREATE TABLE IF NOT EXISTS public.employee_adjustments(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint,disbursement_transaction_id bigint);
CREATE TABLE IF NOT EXISTS public.employee_adjustment_repayments(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint,account_transaction_id bigint);
ALTER TABLE public.account_transactions ADD CONSTRAINT pr359_composed_site_fk
 FOREIGN KEY(tenant_id,site_id) REFERENCES public.sites(tenant_id,id);
SQL

# Extract complete, unmodified routines from the versioned source at CI time.
# Fail on missing/duplicate definitions rather than silently substituting SQL.
extract_routine() {
 local file="$1" name="$2"
 awk -v name="$name" '
  index(tolower($0),"create or replace function public." name "(")==1 {active=1; count++}
  active {print}
  active && ($0=="$$;" || $0=="$function$;") {active=0; ended++}
  END {if(count!=1 || ended!=1 || active) exit 1}
 ' "$file"
}
company_history=supabase/migrations/20261101082641_powerhub_delta_company_account_history.sql
company_scope=supabase/migrations/20261104084757_20261103210100_powerhub_company_account_delta_site_scope.sql
transaction_scope=supabase/migrations/20261104084749_20261103210000_powerhub_account_transaction_site_scope.sql
{
 extract_routine "$company_history" powerhub_append_sync_change
 extract_routine "$company_scope" powerhub_delta_sync_project_company_account
 extract_routine "$company_scope" powerhub_publish_company_account_delta
 extract_routine "$company_history" powerhub_capture_company_account_delta_sync_change
 for name in powerhub_set_account_transaction_site_scope powerhub_apply_account_transaction_audit_site powerhub_assert_account_transaction_site; do
  extract_routine "$transaction_scope" "$name"
 done
 sed -n '/^drop trigger if exists powerhub_delta_sync_company_accounts on /,/^revoke all on function public.powerhub_delta_sync_project_company_account/{ /^revoke all on function/!p; }' "$company_history"
 sed -n '/^DROP TRIGGER IF EXISTS account_transactions_resolve_site_before_write /,/^DROP POLICY IF EXISTS account_transactions_site_scope_read/{ /^DROP POLICY/!p; }' "$transaction_scope"
} >"$tmp/composed-company-routines.sql"
run_sql <"$tmp/composed-company-routines.sql"
run_sql < supabase/migrations/20261104191321_powerhub_account_transaction_account_id_scope_guard.sql
run_sql < supabase/migrations/20261104084805_20261103211000_powerhub_company_account_movement_idempotency.sql
run_sql <<'SQL'
-- Mirror server-only execution ACL for the extracted routines.
REVOKE ALL ON FUNCTION public.powerhub_append_sync_change(bigint,bigint,text,text,text,jsonb),
 public.powerhub_delta_sync_project_company_account(bigint,bigint,bigint),
 public.powerhub_publish_company_account_delta(bigint,bigint,bigint[],boolean),
 public.powerhub_capture_company_account_delta_sync_change(),
 public.powerhub_set_account_transaction_site_scope(),
 public.powerhub_apply_account_transaction_audit_site(),
 public.powerhub_assert_account_transaction_site() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_append_sync_change(bigint,bigint,text,text,text,jsonb),
 public.powerhub_delta_sync_project_company_account(bigint,bigint,bigint),
 public.powerhub_publish_company_account_delta(bigint,bigint,bigint[],boolean),
 public.powerhub_capture_company_account_delta_sync_change(),
 public.powerhub_set_account_transaction_site_scope(),
 public.powerhub_apply_account_transaction_audit_site(),
 public.powerhub_assert_account_transaction_site() TO service_role;
DO $guard$ BEGIN
 IF (SELECT count(*) FROM pg_trigger WHERE NOT tgisinternal AND tgenabled='O' AND tgname IN(
 'powerhub_delta_sync_company_accounts','powerhub_delta_sync_company_accounts_delete',
 'powerhub_delta_sync_company_account_sites','powerhub_delta_sync_account_transactions',
 'account_transactions_resolve_site_before_write','account_transactions_site_required_deferred',
 'audit_logs_scope_account_transactions'))<>7
 THEN RAISE EXCEPTION 'composed actual trigger bindings missing'; END IF;
END $guard$;
INSERT INTO public.company_accounts(id,tenant_id,name,account_type,opening_balance,is_active)
VALUES(390024,10,'PR359 composed supplier cash','cash',10,true);
INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(10,390024,100),(10,390024,101);
SQL
composed_payment="SELECT payment_id::text||'|'||account_transaction_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_supplier_payment(10,100,1,$open_purchase,390024,6,'$pay_date'::date,'PR359-COMPOSED-PAY','Composed supplier cash','pr359-composed-pay');"
manual1="SELECT transaction_id::text||'|'||replayed::text FROM public.powerhub_add_account_movement_idempotent(10,101,1,390024,'withdrawal',7,'Composed cash withdrawal','PR359-COMPOSED-WITHDRAW','35900000-0000-4000-8000-000000000001');"
manual2="SELECT transaction_id::text||'|'||replayed::text FROM public.powerhub_add_account_movement_idempotent(10,101,1,390024,'deposit',7,'Composed cash restore','PR359-COMPOSED-DEPOSIT','35900000-0000-4000-8000-000000000002');"
manual3="SELECT transaction_id::text||'|'||replayed::text FROM public.powerhub_add_account_movement_idempotent(10,101,1,390024,'withdrawal',7,'Composed rejected withdrawal','PR359-COMPOSED-REJECT','35900000-0000-4000-8000-000000000003');"
composed_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=10 AND t.account_id IN(390024,390025)),
 (SELECT jsonb_agg(to_jsonb(o) ORDER BY o.operation_key) FROM public.company_account_movement_operations o WHERE o.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(c) ORDER BY c.site_id,c.entity_type,c.cursor) FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.entity_type IN('company_accounts','company_accounts_all')),
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.site_id,s.entity_type) FROM public.powerhub_sync_scope_state s WHERE s.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.audit_logs a WHERE a.tenant_id=10)
)::text);
SQL
}
composed_check() {
 local balance="$1" count="$2" account="${3:-390024}"
 run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.account_transactions WHERE tenant_id=10 AND account_id=$account)<>$count
 OR (SELECT (public.powerhub_delta_sync_project_company_account(10,NULL,$account)->>'balance')::numeric) IS DISTINCT FROM $balance::numeric
 OR EXISTS(SELECT 1 FROM public.account_transactions WHERE tenant_id=10 AND account_id=$account AND site_id IS NULL)
 OR EXISTS(SELECT 1 FROM public.powerhub_sync_changes WHERE tenant_id=20 AND entity_type IN('company_accounts','company_accounts_all') AND entity_id='$account')
 OR EXISTS(
  SELECT 1 FROM (
   SELECT site_id,'company_accounts' AS entity_type FROM public.company_account_sites WHERE tenant_id=10 AND account_id=$account
   UNION ALL SELECT id,'company_accounts_all' FROM public.sites WHERE tenant_id=10
  ) s
  WHERE (SELECT c.row_data FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.site_id=s.site_id
   AND c.entity_type=s.entity_type AND c.entity_id='$account' ORDER BY c.cursor DESC LIMIT 1)
  IS DISTINCT FROM public.powerhub_delta_sync_project_company_account(10,CASE WHEN s.entity_type='company_accounts' THEN s.site_id ELSE NULL END,$account)
 )
 OR EXISTS(
  SELECT 1 FROM (VALUES(100::bigint),(101::bigint)) s(site_id)
  CROSS JOIN LATERAL jsonb_array_elements(public.powerhub_delta_sync_project_company_account(10,s.site_id,$account)->'transactions') tx
  WHERE (tx->>'site_id')::bigint IS DISTINCT FROM s.site_id
 )
 THEN RAISE EXCEPTION 'composed supplier/company branch projection mismatch'; END IF;
END \$verify\$;
SQL
}
before="$(revision)"
wait_pair "$(wrap_receive "$composed_payment")" "$(wrap_receive "$manual1")" ROLLBACK
[[ "$(revision)" == "$before" ]]
composed_check 3 1
[[ "$(printf '%s\n' "$manual2" | run_sql)" =~ ^[1-9][0-9]*\|false$ ]]
composed_check 10 2
reject_manual="DO \$reject\$ BEGIN BEGIN PERFORM * FROM (${manual3%;}) r; RAISE EXCEPTION 'unexpected competing withdrawal'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'INSUFFICIENT_ACCOUNT_BALANCE' THEN RAISE; END IF; END; END \$reject\$;"
before="$(revision)"
wait_pair "$(wrap_receive "$composed_payment")" "$reject_manual" COMMIT
[[ "$(revision)" == "$((before+4))" ]]
composed_check 4 3
composed_payment_id="$(run_sql <<'SQL'
SELECT id FROM public.supplier_payments WHERE tenant_id=10 AND operation_key='pr359-composed-pay';
SQL
)"
[[ "$composed_payment_id" =~ ^[1-9][0-9]*$ ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.account_transactions t JOIN public.supplier_payments p ON p.tenant_id=t.tenant_id AND p.account_transaction_id=t.id WHERE p.id=$composed_payment_id AND t.tenant_id=10 AND t.site_id=100 AND t.account_id=390024 AND t.related_supplier_payment_id=p.id AND t.amount=6)
 OR EXISTS(SELECT 1 FROM public.company_account_movement_operations WHERE tenant_id=10 AND operation_key='35900000-0000-4000-8000-000000000003')
 OR EXISTS(SELECT 1 FROM public.account_transactions WHERE tenant_id=10 AND account_id=390024 AND reference_no='PR359-COMPOSED-REJECT')
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND metadata->>'operationKey'='35900000-0000-4000-8000-000000000003')
 THEN RAISE EXCEPTION 'composed withdrawal/supplier durable effects mismatch'; END IF;
END \$verify\$;
SQL
composed_before="$(composed_fingerprint)"
opening_before="$(opening_fingerprint)"
[[ "$(printf '%s\n' "$composed_payment" | run_sql)" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
[[ "$(printf '%s\n' "$manual1" | run_sql)" =~ ^[1-9][0-9]*\|true$ ]]
[[ "$(composed_fingerprint)" == "$composed_before" && "$(opening_fingerprint)" == "$opening_before" ]]
echo PR359_SUPPLIER_COMPANY_CASH_DELTA_CONCURRENT_OVERSPEND_PASS
composed_reverse="SELECT payment_id::text||'|'||status||'|'||replayed::text FROM public.powerhub_inventory_reverse_supplier_payment_flexible(10,100,1,$composed_payment_id,'PR359 composed reversal');"
before="$(revision)"
[[ "$(printf '%s\n' "$composed_reverse" | run_sql)" == "$composed_payment_id|reversed|false" ]]
[[ "$(revision)" == "$((before+2))" ]]
composed_check 10 4
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.account_transactions WHERE tenant_id=10 AND site_id=100 AND account_id=390024 AND transaction_type='deposit' AND amount=6 AND reference_no='REV-SUPPLIER-PAYMENT-$composed_payment_id')<>1
 OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=10 AND site_id=101 AND account_id=390024)<>2
 OR (SELECT count(*) FROM public.supplier_ledger_entries WHERE tenant_id=10 AND supplier_payment_id=$composed_payment_id AND entry_type='reversal' AND credit_amount=6)<>1
 THEN RAISE EXCEPTION 'composed reversal branch scope mismatch'; END IF;
END \$verify\$;
SQL
composed_before="$(composed_fingerprint)"
opening_before="$(opening_fingerprint)"
[[ "$(printf '%s\n' "$composed_reverse" | run_sql)" == "$composed_payment_id|reversed|true" ]]
[[ "$(composed_fingerprint)" == "$composed_before" && "$(opening_fingerprint)" == "$opening_before" ]]
echo PR359_SUPPLIER_COMPANY_REVERSAL_BRANCH_DELTA_REPLAY_PASS
echo PR359_SUPPLIER_COMPANY_FULL_COMPOSITION_APPROVED=FALSE
echo PR359_GLOBAL_LOCK_ORDER_APPROVED=FALSE


# Mixed invoice/opening allocation vs real two-account transfer on another
# branch. Both draw on the same cash balance; test rollback and commit paths.
run_sql <<'SQL'
INSERT INTO public.company_accounts(id,tenant_id,name,account_type,opening_balance,is_active)
VALUES(390025,10,'PR359 composed transfer destination','cash',0,true);
INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(10,390025,100),(10,390025,101);
SQL
composed_batch="SELECT payment_id::text||'|'||account_transaction_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_supplier_payment_batch(10,100,1,$open_supplier,390024,4,'$pay_date'::date,'PR359-COMPOSED-BATCH','Composed mixed payment','pr359-composed-batch',jsonb_build_array(jsonb_build_object('purchase_id',$open_purchase,'amount',2),jsonb_build_object('supplier_ledger_entry_id',$open_id,'amount',2)));"
transfer_a="SELECT from_transaction_id::text||'|'||to_transaction_id::text||'|'||replayed::text FROM public.powerhub_transfer_company_accounts_idempotent(10,101,1,390024,390025,7,'PR359 composed transfer','35900000-0000-4000-8000-000000000004');"
transfer_b="SELECT from_transaction_id::text||'|'||to_transaction_id::text||'|'||replayed::text FROM public.powerhub_transfer_company_accounts_idempotent(10,101,1,390025,390024,7,'PR359 composed reverse transfer','35900000-0000-4000-8000-000000000005');"
before="$(revision)"
wait_pair "$(wrap_receive "$composed_batch")" "$(wrap_receive "$transfer_a")" ROLLBACK
[[ "$(revision)" == "$before" ]]
composed_check 3 5
composed_check 7 1 390025
run_sql <<'SQL'
DO $verify$ BEGIN
 IF EXISTS(SELECT 1 FROM public.supplier_payments WHERE tenant_id=10 AND operation_key='pr359-composed-batch')
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND metadata->>'operationKey'='pr359-composed-batch')
 THEN RAISE EXCEPTION 'composed batch rollback leaked effects'; END IF;
END $verify$;
SQL
[[ "$(printf '%s\n' "$transfer_b" | run_sql)" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|false$ ]]
composed_check 10 6
composed_check 0 2 390025
reject_transfer="DO \$reject\$ BEGIN BEGIN PERFORM * FROM public.powerhub_transfer_company_accounts_idempotent(10,101,1,390024,390025,7,'PR359 rejected transfer','35900000-0000-4000-8000-000000000006'); RAISE EXCEPTION 'unexpected competing transfer success'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'INSUFFICIENT_ACCOUNT_BALANCE' THEN RAISE; END IF; END; END \$reject\$;"
before="$(revision)"
wait_pair "$(wrap_receive "$composed_batch")" "$reject_transfer" COMMIT
[[ "$(revision)" == "$((before+5))" ]]
composed_check 6 7
composed_check 0 2 390025
composed_batch_id="$(run_sql <<'SQL'
SELECT id FROM public.supplier_payments WHERE tenant_id=10 AND operation_key='pr359-composed-batch';
SQL
)"
[[ "$composed_batch_id" =~ ^[1-9][0-9]*$ ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.account_transactions t JOIN public.supplier_payments p ON p.tenant_id=t.tenant_id AND p.account_transaction_id=t.id WHERE p.id=$composed_batch_id AND t.tenant_id=10 AND t.site_id=100 AND t.account_id=390024 AND t.related_supplier_payment_id=p.id AND t.amount=4 AND t.transaction_type='withdrawal')
 OR (SELECT count(*) FROM public.supplier_payment_allocations WHERE tenant_id=10 AND payment_id=$composed_batch_id)<>2
 OR (SELECT sum(amount) FROM public.supplier_payment_allocations WHERE tenant_id=10 AND payment_id=$composed_batch_id AND purchase_id=$open_purchase) IS DISTINCT FROM 2::numeric
 OR (SELECT sum(amount) FROM public.supplier_payment_allocations WHERE tenant_id=10 AND payment_id=$composed_batch_id AND supplier_ledger_entry_id=$open_id) IS DISTINCT FROM 2::numeric
 OR (SELECT count(*) FROM public.supplier_ledger_entries WHERE tenant_id=10 AND supplier_payment_id=$composed_batch_id AND entry_type='payment' AND debit_amount=4)<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='supplier_payment' AND entity_id='$composed_batch_id' AND action='post_batch_payment')<>1
 OR (SELECT count(*) FROM public.company_account_movement_operations WHERE tenant_id=10 AND operation_key IN('35900000-0000-4000-8000-000000000004','35900000-0000-4000-8000-000000000005') AND operation_type='transfer')<>2
 OR EXISTS(SELECT 1 FROM public.company_account_movement_operations WHERE tenant_id=10 AND operation_key='35900000-0000-4000-8000-000000000006')
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND metadata->>'operationKey'='35900000-0000-4000-8000-000000000006')
 OR EXISTS(SELECT 1 FROM public.company_account_movement_operations o
   LEFT JOIN public.account_transactions a ON a.tenant_id=o.tenant_id AND a.id=o.primary_transaction_id
   LEFT JOIN public.account_transactions b ON b.tenant_id=o.tenant_id AND b.id=o.counterpart_transaction_id
   WHERE o.tenant_id=10 AND o.operation_key IN('35900000-0000-4000-8000-000000000004','35900000-0000-4000-8000-000000000005')
   AND (a.id IS NULL OR b.id IS NULL OR a.site_id IS DISTINCT FROM 101::bigint OR b.site_id IS DISTINCT FROM 101::bigint
    OR a.transaction_type IS DISTINCT FROM 'transfer_out' OR b.transaction_type IS DISTINCT FROM 'transfer_in'
    OR a.related_account_id IS DISTINCT FROM b.account_id OR b.related_account_id IS DISTINCT FROM a.account_id
    OR a.amount IS DISTINCT FROM 7::numeric OR b.amount IS DISTINCT FROM 7::numeric))
 THEN RAISE EXCEPTION 'composed mixed batch/transfer effects mismatch'; END IF;
END \$verify\$;
SQL
composed_before="$(composed_fingerprint)"
opening_before="$(opening_fingerprint)"
for sql in "$composed_batch" "$transfer_a" "$transfer_b"; do
 [[ "$(printf '%s\n' "$sql" | run_sql)" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
done
[[ "$(composed_fingerprint)" == "$composed_before" && "$(opening_fingerprint)" == "$opening_before" ]]
echo PR359_SUPPLIER_COMPANY_BATCH_TRANSFER_CONCURRENT_OVERSPEND_PASS
batch_reverse="SELECT payment_id::text||'|'||status||'|'||replayed::text FROM public.powerhub_inventory_reverse_supplier_payment_flexible(10,100,1,$composed_batch_id,'PR359 composed batch reversal');"
before="$(revision)"
[[ "$(printf '%s\n' "$batch_reverse" | run_sql)" == "$composed_batch_id|reversed|false" ]]
[[ "$(revision)" == "$((before+2))" ]]
composed_check 10 8
composed_check 0 2 390025
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.supplier_ledger_entries WHERE tenant_id=10 AND supplier_payment_id=$composed_batch_id AND entry_type='reversal' AND credit_amount=4)<>1
 OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=10 AND site_id=100 AND account_id=390024 AND transaction_type='deposit' AND amount=4 AND reference_no='REV-SUPPLIER-PAYMENT-$composed_batch_id')<>1
 OR (SELECT count(*) FROM public.supplier_payment_allocations WHERE tenant_id=10 AND payment_id=$composed_batch_id)<>2
 THEN RAISE EXCEPTION 'composed mixed batch reversal mismatch'; END IF;
END \$verify\$;
SQL
composed_before="$(composed_fingerprint)"
opening_before="$(opening_fingerprint)"
[[ "$(printf '%s\n' "$batch_reverse" | run_sql)" == "$composed_batch_id|reversed|true" ]]
[[ "$(composed_fingerprint)" == "$composed_before" && "$(opening_fingerprint)" == "$opening_before" ]]
echo PR359_SUPPLIER_COMPANY_BATCH_TRANSFER_REVERSAL_REPLAY_PASS
echo PR359_SUPPLIER_COMPANY_FULL_COMPOSITION_APPROVED=FALSE
echo PR359_GLOBAL_LOCK_ORDER_APPROVED=FALSE


# Actual cash refund plus a branch withdrawal which is affordable only after
# the refund commits. Use a fully paid fresh invoice and actual stock receipt.
refund_purchase="$(run_sql <<SQL
SELECT purchase_id FROM public.powerhub_inventory_create_purchase(
 10,100,1,$open_supplier,
 (SELECT id FROM public.inventory_warehouses WHERE tenant_id=10 AND site_id=100 AND code='PUR-WF-MAIN'),
 'PR359-COMPOSED-REFUND',current_date,null,30,'PR359-REFUND',null,'pr359-composed-refund-purchase',
 jsonb_build_array(jsonb_build_object('item_id',(SELECT id FROM public.inventory_items WHERE tenant_id=10 AND sku='PUR-WF-ITEM-01'),
 'quantity',1,'unit','liter','units_to_base_factor',1,'unit_price',10,'discount_amount',0,'tax_amount',0))
);
SQL
)"
[[ "$refund_purchase" =~ ^[1-9][0-9]*$ ]]
printf '%s\n' "$(confirm "$refund_purchase")" | run_sql
[[ "$(printf '%s\n' "$(receipt "$refund_purchase")" | run_sql)" =~ ^[1-9][0-9]*\|false$ ]]
refund_payment="SELECT payment_id::text||'|'||account_transaction_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_supplier_payment(10,100,1,$refund_purchase,390024,10,'$pay_date'::date,'PR359-REFUND-PAY','Fully paid refund fixture','pr359-composed-refund-pay');"
[[ "$(printf '%s\n' "$refund_payment" | run_sql)" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|false$ ]]
composed_check 0 9
refund_a="$(return_call "$refund_purchase" pr359-composed-refund-a 5 390024)"
refund_b="$(return_call "$refund_purchase" pr359-composed-refund-b 5 390024)"
refund_draw="SELECT transaction_id::text||'|'||replayed::text FROM public.powerhub_add_account_movement_idempotent(10,101,1,390024,'withdrawal',4,'PR359 refund funded withdrawal','PR359-REFUND-DRAW','35900000-0000-4000-8000-000000000007');"
# Remove only the trailing SQL semicolon before embedding the SELECT.
reject_refund_draw="DO \$reject\$ BEGIN BEGIN PERFORM * FROM (${refund_draw%;}) r; RAISE EXCEPTION 'unexpected unfunded withdrawal'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'INSUFFICIENT_ACCOUNT_BALANCE' THEN RAISE; END IF; END; END \$reject\$;"
before="$(revision)"
composed_before="$(composed_fingerprint)"
return_before="$(return_fingerprint)"
opening_before="$(opening_fingerprint)"
wait_pair "$(wrap_receive "$refund_a")" "$reject_refund_draw" ROLLBACK
[[ "$(revision)" == "$before" && "$(composed_fingerprint)" == "$composed_before" && "$(return_fingerprint)" == "$return_before" && "$(opening_fingerprint)" == "$opening_before" ]]
composed_check 0 9
IFS='|' read -r refund_stock_quantity refund_stock_value <<<"$(stock_state)"
wait_pair "$(wrap_receive "$refund_a")" "$(wrap_receive "$refund_draw")" COMMIT
[[ "$(revision)" == "$((before+5))" ]]
composed_check 1 11
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.supplier_purchase_returns WHERE tenant_id=10 AND purchase_id=$refund_purchase AND operation_key='pr359-composed-refund-a' AND total_credit_amount=5 AND status='posted')<>1
 OR (SELECT count(*) FROM public.account_transactions t JOIN public.supplier_purchase_returns r ON r.tenant_id=t.tenant_id AND r.id=t.related_supplier_return_id WHERE r.tenant_id=10 AND r.operation_key='pr359-composed-refund-a' AND t.account_id=390024 AND t.site_id=100 AND t.transaction_type='deposit' AND t.amount=5)<>1
 OR (SELECT count(*) FROM public.supplier_ledger_entries e JOIN public.supplier_purchase_returns r ON r.tenant_id=e.tenant_id AND r.id=e.supplier_return_id WHERE r.tenant_id=10 AND r.operation_key='pr359-composed-refund-a' AND e.entry_type='credit_note' AND e.credit_amount=5)<>1
 OR (SELECT count(*) FROM public.supplier_ledger_entries e JOIN public.supplier_purchase_returns r ON r.tenant_id=e.tenant_id AND r.id=e.supplier_return_id WHERE r.tenant_id=10 AND r.operation_key='pr359-composed-refund-a' AND e.entry_type='supplier_return' AND e.debit_amount=5)<>1
 OR (SELECT count(*) FROM public.audit_logs a JOIN public.supplier_purchase_returns r ON r.tenant_id=a.tenant_id AND r.id::text=a.entity_id WHERE r.tenant_id=10 AND r.operation_key='pr359-composed-refund-a' AND a.entity_type='supplier_purchase_return' AND a.site_id=100 AND a.action='post')<>1
 OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=10 AND account_id=390024 AND site_id=101 AND reference_no='PR359-REFUND-DRAW' AND transaction_type='withdrawal' AND amount=4)<>1
 THEN RAISE EXCEPTION 'composed cash refund source or audit mismatch'; END IF;
END \$verify\$;
SQL
IFS='|' read -r refund_stock_quantity_after refund_stock_value_after <<<"$(stock_state)"
run_sql <<SQL
DO \$verify\$ BEGIN
 IF $refund_stock_quantity::numeric-$refund_stock_quantity_after::numeric IS DISTINCT FROM 0.5::numeric
 OR $refund_stock_value::numeric-$refund_stock_value_after::numeric IS DISTINCT FROM (SELECT stock_cost_amount FROM public.supplier_purchase_returns WHERE tenant_id=10 AND operation_key='pr359-composed-refund-a')
 THEN RAISE EXCEPTION 'composed cash refund stock valuation mismatch'; END IF;
END \$verify\$;
SQL
composed_before="$(composed_fingerprint)"
return_before="$(return_fingerprint)"
[[ "$(printf '%s\n' "$refund_a" | run_sql)" =~ ^[1-9][0-9]*\|true$ ]]
[[ "$(printf '%s\n' "$refund_draw" | run_sql)" =~ ^[1-9][0-9]*\|true$ ]]
[[ "$(composed_fingerprint)" == "$composed_before" && "$(return_fingerprint)" == "$return_before" ]]
echo PR359_SUPPLIER_COMPANY_REFUND_WITHDRAWAL_CONCURRENCY_REPLAY_PASS

# Characterize the ORIGINAL publisher when link removal races an actual refund
# on the remaining branch. No candidate prelock is installed in this fixture.
unlink_refund="DELETE FROM public.company_account_sites WHERE tenant_id=10 AND account_id=390024 AND site_id=101;"
relink_refund="INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES(10,390024,101);"
before="$(revision)"
wait_pair "$unlink_refund" "$(wrap_receive "$refund_b")" COMMIT
[[ "$(revision)" == "$((before+5))" ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF EXISTS(SELECT 1 FROM public.company_account_sites WHERE tenant_id=10 AND account_id=390024 AND site_id=101)
 OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=10 AND account_id=390024)<>12
 OR (SELECT (public.powerhub_delta_sync_project_company_account(10,NULL,390024)->>'balance')::numeric) IS DISTINCT FROM 6::numeric
 OR (SELECT count(*) FROM public.supplier_purchase_returns WHERE tenant_id=10 AND purchase_id=$refund_purchase AND operation_key IN('pr359-composed-refund-a','pr359-composed-refund-b') AND status='posted' AND total_credit_amount=5)<>2
 OR (SELECT count(*) FROM public.account_transactions t JOIN public.supplier_purchase_returns r ON r.tenant_id=t.tenant_id AND r.id=t.related_supplier_return_id WHERE r.tenant_id=10 AND r.operation_key='pr359-composed-refund-b' AND t.account_id=390024 AND t.site_id=100 AND t.transaction_type='deposit' AND t.amount=5)<>1
 THEN RAISE EXCEPTION 'unlink/refund durable state mismatch'; END IF;
END \$verify\$;
SQL
unlink_result="$(run_sql <<'SQL'
SELECT CASE WHEN NOT EXISTS(
 SELECT 1 FROM (SELECT 100::bigint AS site_id,'company_accounts' AS entity_type
 UNION ALL SELECT id,'company_accounts_all' FROM public.sites WHERE tenant_id=10) s
 WHERE (SELECT row_data FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.site_id=s.site_id AND c.entity_type=s.entity_type AND c.entity_id='390024' ORDER BY cursor DESC LIMIT 1)
 IS DISTINCT FROM public.powerhub_delta_sync_project_company_account(10,CASE WHEN s.entity_type='company_accounts' THEN s.site_id ELSE NULL END,390024)
) AND EXISTS(SELECT 1 FROM (
 SELECT change_type,row_data FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=101 AND entity_type='company_accounts' AND entity_id='390024' ORDER BY cursor DESC LIMIT 1
) c WHERE c.change_type='delete' AND c.row_data IS NULL) THEN 'MATCH' ELSE 'STALE' END;
SQL
)"
[[ "$unlink_result" == MATCH || "$unlink_result" == STALE ]]
echo "PR359_SUPPLIER_COMPANY_ORIGINAL_REFUND_UNLINK=$unlink_result"
# A new withdrawal on the removed branch must fail; replay of an existing
# operation is not used to test fresh authorization.
composed_before="$(composed_fingerprint)"
return_before="$(return_fingerprint)"
run_sql <<'SQL'
DO $reject$ BEGIN BEGIN
 PERFORM * FROM public.powerhub_add_account_movement_idempotent(10,101,1,390024,'withdrawal',1,'PR359 unlinked branch','PR359-UNLINKED','35900000-0000-4000-8000-000000000008');
 RAISE EXCEPTION 'unexpected unlinked branch withdrawal';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'ACCOUNT_SITE_OUT_OF_SCOPE' THEN RAISE; END IF; END;
END $reject$;
SQL
[[ "$(composed_fingerprint)" == "$composed_before" && "$(return_fingerprint)" == "$return_before" ]]
printf '%s\n' "$relink_refund" | run_sql
# Explicitly republish all scopes in the disposable fixture after characterizing
# the original race. This is not a hosted or production repair strategy.
run_sql <<'SQL'
DO $refresh$ BEGIN PERFORM public.powerhub_publish_company_account_delta(10,390024,ARRAY[]::bigint[],false); END $refresh$;
SQL
composed_check 6 12
composed_check 0 2 390025
composed_before="$(composed_fingerprint)"
return_before="$(return_fingerprint)"
[[ "$(printf '%s\n' "$refund_b" | run_sql)" =~ ^[1-9][0-9]*\|true$ ]]
[[ "$(composed_fingerprint)" == "$composed_before" && "$(return_fingerprint)" == "$return_before" ]]
echo PR359_SUPPLIER_COMPANY_REFUND_LINK_SCOPE_REPLAY_PASS
echo PR359_SUPPLIER_COMPANY_FULL_COMPOSITION_APPROVED=FALSE
echo PR359_GLOBAL_LOCK_ORDER_APPROVED=FALSE


# Load the actual link writer from the reconciled migration, whose body
# matches the read-only Staging definition reviewed on 2026-11-30.
# Preserve the original routine and characterize ambiguous output names
# without committing a link mutation.
link_source=supabase/migrations/0089_reconcile_staff_rbac_and_company_account_rpcs.sql
awk '
 index(tolower($0),"create or replace function public.powerhub_update_company_account_sites(")==1 {active=1; count++}
 active {print}
 active && /end; \$\$;[[:space:]]*$/ {active=0; ended++}
 END {if(count!=1 || ended!=1 || active) exit 1}
' "$link_source" >"$tmp/composed-link-original-source.sql"
run_sql <"$tmp/composed-link-original-source.sql"
run_sql <<'SQL'
REVOKE ALL ON FUNCTION public.powerhub_update_company_account_sites(bigint,bigint,bigint,bigint,bigint[]) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_update_company_account_sites(bigint,bigint,bigint,bigint,bigint[]) TO service_role;
DO $guard$ BEGIN
 IF has_function_privilege('anon','public.powerhub_update_company_account_sites(bigint,bigint,bigint,bigint,bigint[])','EXECUTE')
 OR has_function_privilege('authenticated','public.powerhub_update_company_account_sites(bigint,bigint,bigint,bigint,bigint[])','EXECUTE')
 OR NOT has_function_privilege('service_role','public.powerhub_update_company_account_sites(bigint,bigint,bigint,bigint,bigint[])','EXECUTE')
 THEN RAISE EXCEPTION 'actual link RPC ACL mismatch'; END IF;
END $guard$;
SQL
composed_before="$(composed_fingerprint)"
run_sql <<'SQL'
DO $probe$ BEGIN
 BEGIN
  PERFORM * FROM public.powerhub_update_company_account_sites(10,100,1,390024,ARRAY[100::bigint]);
  RAISE EXCEPTION 'rollback successful original link probe' USING ERRCODE='PZ001';
 EXCEPTION WHEN SQLSTATE 'PZ001' THEN
  RAISE NOTICE 'PR359_COMPANY_ACTUAL_LINK_ORIGINAL=EXECUTABLE';
 WHEN ambiguous_column THEN
  IF position('account_id' in SQLERRM)=0 THEN RAISE; END IF;
  RAISE NOTICE 'PR359_COMPANY_ACTUAL_LINK_ORIGINAL=AMBIGUOUS_ACCOUNT_ID';
 END;
END $probe$;
SQL
[[ "$(composed_fingerprint)" == "$composed_before" ]]
[[ "$(run_sql <<'SQL'
SELECT count(*) FROM public.company_account_sites WHERE tenant_id=10 AND account_id=390024 AND site_id IN(100,101);
SQL
)" == 2 ]]

# Add only missing expense fixture fields and load the versioned expense
# posting/idempotency/classification chain. This is not the full hosted schema.
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'maintenance_phase_c_test' OR EXISTS(SELECT 1 FROM public.expenses)
 OR to_regprocedure('public.powerhub_create_expense_with_account(bigint,bigint,bigint,bigint,bigint,text,text,numeric,text)') IS NOT NULL
 THEN RAISE EXCEPTION 'empty disposable expense composition required'; END IF;
END $guard$;
ALTER TABLE public.sites ADD COLUMN IF NOT EXISTS status text NOT NULL DEFAULT 'active';
ALTER TABLE public.expenses ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY;
ALTER TABLE public.expenses ADD COLUMN IF NOT EXISTS generator_id bigint,
 ADD COLUMN IF NOT EXISTS description text,
 ADD COLUMN IF NOT EXISTS amount numeric(14,2),
 ADD COLUMN IF NOT EXISTS created_by_user_id bigint,
 ADD COLUMN IF NOT EXISTS occurred_at timestamptz NOT NULL DEFAULT now();
SQL
run_sql < supabase/migrations/20260930163000_powerhub_expense_account_linkage.sql
run_sql < supabase/migrations/20261101083158_powerhub_offline_expense_idempotency.sql
run_sql < supabase/migrations/20261109123000_powerhub_expense_operating_classification.sql
run_sql <<'SQL'
ALTER TABLE public.account_transactions ADD CONSTRAINT pr359_composed_expense_source_fk FOREIGN KEY(related_expense_id) REFERENCES public.expenses(id) ON DELETE SET NULL;
DO $guard$ BEGIN
 IF EXISTS(
 SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public'
 AND p.proname IN('powerhub_create_expense_with_account','powerhub_create_expense_with_account_idempotent','powerhub_create_expense_classified_idempotent')
 AND (has_function_privilege('anon',p.oid,'EXECUTE') OR has_function_privilege('authenticated',p.oid,'EXECUTE') OR NOT has_function_privilege('service_role',p.oid,'EXECUTE'))
 ) THEN RAISE EXCEPTION 'expense composition RPC ACL mismatch'; END IF;
END $guard$;
SQL
# Compose the current collection/discount bodies and the actual credit helper.
# Their bodies match Staging's read-only pg_proc snapshot on 2026-11-30.
# Supporting tables are deliberately minimal disposable fixtures.
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'maintenance_phase_c_test' OR EXISTS(SELECT 1 FROM public.payments)
 OR to_regclass('public.subscriber_balance_ledger') IS NOT NULL
 OR to_regprocedure('public.powerhub_create_payment(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid)') IS NOT NULL
 THEN RAISE EXCEPTION 'empty disposable collection composition required'; END IF;
END $guard$;
-- Match the hosted nullable audit-role and before-image columns used by the actual collection/discount RPCs.
ALTER TABLE public.audit_logs ADD COLUMN IF NOT EXISTS actor_tenant_role text,
 ADD COLUMN IF NOT EXISTS before_data jsonb;
CREATE TABLE public.subscribers(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint NOT NULL,service_status text NOT NULL DEFAULT 'active',archived_at timestamptz);
CREATE TABLE public.invoices(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint NOT NULL,subscriber_id bigint NOT NULL,invoice_no text NOT NULL,created_by_user_id bigint REFERENCES public.users(id),issue_date timestamptz NOT NULL DEFAULT now(),status text NOT NULL,total_amount numeric(14,2) NOT NULL,paid_amount numeric(14,2) NOT NULL DEFAULT 0,balance_due numeric(14,2) NOT NULL,discount_amount numeric(14,2) NOT NULL DEFAULT 0,due_date timestamptz NOT NULL DEFAULT now()+interval '7 days',updated_at timestamptz NOT NULL DEFAULT now());
ALTER TABLE public.payments ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY;
ALTER TABLE public.payments ADD COLUMN subscriber_id bigint,
 ADD COLUMN invoice_id bigint,
 ADD COLUMN payment_no text UNIQUE,
 ADD COLUMN client_operation_id text UNIQUE,
 ADD COLUMN amount numeric(14,2),
 ADD COLUMN payment_method text,
 ADD COLUMN transfer_from_account text,
 ADD COLUMN transfer_from_type text,
 ADD COLUMN transfer_to_account text,
 ADD COLUMN transfer_to_type text,
 ADD COLUMN reference_no text,
 ADD COLUMN receipt_image_key text,
 ADD COLUMN receipt_image_hash text,
 ADD COLUMN status text DEFAULT 'completed',
 ADD COLUMN collected_by_user_id bigint,
 ADD COLUMN collector_session_id bigint;
CREATE TABLE public.collector_sessions(id bigint PRIMARY KEY,tenant_id bigint,site_id bigint,collector_user_id bigint,status text);
CREATE TABLE public.offline_sync_operations(id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,tenant_id bigint,site_id bigint,user_id bigint,client_operation_id text,operation_type text,entity_type text,entity_id bigint,response jsonb,request_fingerprint text,UNIQUE(user_id,client_operation_id));
CREATE TABLE public.invoice_lines(id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,tenant_id bigint,invoice_id bigint,line_type text,description text,quantity numeric,unit_price numeric,amount numeric,display_order integer);
CREATE TABLE public.billing_adjustments(id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,tenant_id bigint,site_id bigint,subscriber_id bigint,invoice_id bigint,adjustment_type text,amount numeric,state text,idempotency_key text UNIQUE,created_by_user_id bigint,metadata jsonb);
ALTER TABLE public.account_transactions ADD CONSTRAINT pr359_composed_payment_source_fk FOREIGN KEY(related_payment_id) REFERENCES public.payments(id) ON DELETE SET NULL;
SQL
credit_source=supabase/migrations/20261103131052_powerhub_subscriber_credit_ledger.sql
collection_source=supabase/migrations/20261103131104_powerhub_subscriber_liability_and_cash_allocation.sql
# Load ledger table/checks from versioned prefixes only, not unrelated functions.
awk 'tolower($0) ~ /^create or replace function / {exit} {print}' "$credit_source" | run_sql
awk 'tolower($0) ~ /^create or replace function / {exit} {print}' "$collection_source" | run_sql
run_sql < supabase/migrations/20261103174023_powerhub_subscriber_balance_ledger_application_scope_fix.sql
# The versioned discount function ends on the same line as its END.
extract_collection_routine() {
 local file="$1" name="$2"
 awk -v name="$name" '
  index(tolower($0),"create or replace function public." name "(")==1 {active=1; count++}
  active {print}
  active && ($0=="$;" || $0=="$$;" || $0=="$function$;" || $0=="end;$function$;") {active=0; ended++}
  END {if(count!=1 || ended!=1 || active) {printf "routine extraction failed: %s (definitions=%d, endings=%d, active=%d)\n",name,count,ended,active > "/dev/stderr"; exit 1}}
 ' "$file"
}
{
 extract_collection_routine "$credit_source" powerhub_apply_subscriber_credit_to_invoice
 extract_collection_routine "$collection_source" powerhub_create_payment
 extract_collection_routine "$collection_source" powerhub_create_payment_with_discount
} >"$tmp/composed-collection-routines.sql"
run_sql <"$tmp/composed-collection-routines.sql"
run_sql <<'SQL'
REVOKE ALL ON FUNCTION public.powerhub_apply_subscriber_credit_to_invoice(bigint,bigint,bigint,bigint,bigint),public.powerhub_create_payment(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid),public.powerhub_create_payment_with_discount(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid,numeric,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_apply_subscriber_credit_to_invoice(bigint,bigint,bigint,bigint,bigint),public.powerhub_create_payment(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid),public.powerhub_create_payment_with_discount(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid,numeric,text) TO service_role;
INSERT INTO public.subscribers(id,tenant_id,site_id) VALUES(390030,10,100);
INSERT INTO public.invoices(id,tenant_id,site_id,subscriber_id,invoice_no,created_by_user_id,status,total_amount,balance_due)
VALUES(390031,10,100,390030,'PR359-COL-1',1,'issued',5,5),(390032,10,100,390030,'PR359-COL-2',1,'issued',10,10);
SQL

# Compose the actual documentation approval/rejection definitions (exact
# Staging body match, 2026-11-30). Minimal request fixture, not hosted DDL.
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'maintenance_phase_c_test'
 OR to_regclass('public.payment_documentation_requests') IS NOT NULL
 THEN RAISE EXCEPTION 'disposable documentation fixture required'; END IF;
END $guard$;
CREATE TABLE public.payment_documentation_requests(
 id bigint PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint NOT NULL,
 subscriber_id bigint NOT NULL REFERENCES public.subscribers(id),
 invoice_id bigint NOT NULL REFERENCES public.invoices(id),
 destination_account_id bigint NOT NULL REFERENCES public.company_accounts(id),
 payment_amount numeric(14,2) NOT NULL CHECK(payment_amount>0),
 payment_method text NOT NULL,sender_phone text,reference_no text,
 receipt_image_key text,receipt_image_hash text,status text NOT NULL DEFAULT 'pending'
 CHECK(status IN('pending','approved','rejected')),rejection_reason text,
 reviewed_by_user_id bigint REFERENCES public.users(id),reviewed_at timestamptz,
 payment_id bigint UNIQUE REFERENCES public.payments(id),
 created_at timestamptz NOT NULL DEFAULT now(),updated_at timestamptz NOT NULL DEFAULT now(),
 receipt_image_retention_until timestamptz);
SQL
run_sql < supabase/migrations/20261102111500_powerhub_receipt_image_retention_15_days.sql
run_sql <<'SQL'
REVOKE ALL ON FUNCTION public.powerhub_approve_payment_documentation(bigint,bigint,bigint,bigint),public.powerhub_reject_payment_documentation(bigint,bigint,bigint,bigint,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_approve_payment_documentation(bigint,bigint,bigint,bigint),public.powerhub_reject_payment_documentation(bigint,bigint,bigint,bigint,text) TO service_role;
DO $acl$ BEGIN
 IF EXISTS(SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname='public' AND p.proname IN('powerhub_approve_payment_documentation','powerhub_reject_payment_documentation')
 AND (p.prosecdef OR has_function_privilege('anon',p.oid,'EXECUTE') OR has_function_privilege('authenticated',p.oid,'EXECUTE') OR NOT has_function_privilege('service_role',p.oid,'EXECUTE')))
 THEN RAISE EXCEPTION 'documentation RPC ACL mismatch'; END IF;
END $acl$;
SQL

# Actual payroll routines, with deliberately minimal disposable source tables.
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'maintenance_phase_c_test' OR to_regclass('public.payroll_runs') IS NOT NULL
 OR EXISTS(SELECT 1 FROM public.employee_adjustments) OR EXISTS(SELECT 1 FROM public.employee_adjustment_repayments)
 THEN RAISE EXCEPTION 'empty disposable payroll fixture required'; END IF;
END $guard$;
ALTER TABLE public.tenant_members ADD COLUMN IF NOT EXISTS expires_at timestamptz;
CREATE TABLE public.payroll_runs(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint NOT NULL,
 period text NOT NULL,status text NOT NULL CHECK(status IN('draft','approved','paid','cancelled')),
 total_gross numeric(14,2) NOT NULL,total_deductions numeric(14,2) NOT NULL,total_net numeric(14,2) NOT NULL,
 created_by_user_id bigint NOT NULL REFERENCES public.users(id),approved_by_user_id bigint REFERENCES public.users(id),
 paid_from_account_id bigint REFERENCES public.company_accounts(id),paid_at timestamptz,updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.payroll_items(id bigint PRIMARY KEY,payroll_run_id bigint NOT NULL REFERENCES public.payroll_runs(id),
 employee_id bigint NOT NULL,advance_deduction numeric(14,2) NOT NULL,base_amount numeric(14,2) NOT NULL,
 extra_amount numeric(14,2) NOT NULL DEFAULT 0,other_deduction numeric(14,2) NOT NULL DEFAULT 0,net_amount numeric(14,2) NOT NULL,
 UNIQUE(payroll_run_id,employee_id));
ALTER TABLE public.employee_adjustments
 ADD COLUMN IF NOT EXISTS employee_id bigint,ADD COLUMN IF NOT EXISTS adjustment_type text,
 ADD COLUMN IF NOT EXISTS amount numeric(14,2),ADD COLUMN IF NOT EXISTS remaining_amount numeric(14,2),
 ADD COLUMN IF NOT EXISTS status text,ADD COLUMN IF NOT EXISTS disbursement_account_id bigint,
 ADD COLUMN IF NOT EXISTS disbursed_at timestamptz,ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();
CREATE TABLE public.payroll_adjustment_allocations(id bigint PRIMARY KEY,payroll_run_id bigint NOT NULL REFERENCES public.payroll_runs(id),
 adjustment_id bigint NOT NULL REFERENCES public.employee_adjustments(id),amount numeric(14,2) NOT NULL CHECK(amount>0),UNIQUE(payroll_run_id,adjustment_id));
ALTER TABLE public.employee_adjustment_repayments ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY;
ALTER TABLE public.employee_adjustment_repayments
 ADD COLUMN IF NOT EXISTS adjustment_id bigint REFERENCES public.employee_adjustments(id),
 ADD COLUMN IF NOT EXISTS repayment_method text,ADD COLUMN IF NOT EXISTS amount numeric(14,2),
 ADD COLUMN IF NOT EXISTS company_account_id bigint,ADD COLUMN IF NOT EXISTS payroll_run_id bigint REFERENCES public.payroll_runs(id),
 ADD COLUMN IF NOT EXISTS payment_date date,ADD COLUMN IF NOT EXISTS reference_no text,
 ADD COLUMN IF NOT EXISTS notes text,ADD COLUMN IF NOT EXISTS operation_key text UNIQUE,
 ADD COLUMN IF NOT EXISTS operation_payload_hash text,ADD COLUMN IF NOT EXISTS created_by_user_id bigint;
SQL
# Extract only the actual approval function from the multi-RPC migration.
awk '
 index(tolower($0),"create or replace function public.powerhub_approve_payroll(")==1 {active=1; count++}
 active {print}
 active && $0=="$function$" {print ";"; active=0; ended++}
 END {if(count!=1 || ended!=1 || active) exit 1}
' supabase/migrations/20261110141819_powerhub_payroll_disbursed_advance_integrity.sql >"$tmp/composed-payroll-approve.sql"
extract_collection_routine supabase/migrations/20261104203839_powerhub_payroll_expense_account_linkage.sql powerhub_pay_payroll >"$tmp/composed-payroll-pay.sql"
run_sql < supabase/migrations/20261110145822_powerhub_payroll_advance_cash_date_crosscheck.sql
run_sql <"$tmp/composed-payroll-approve.sql"
run_sql <"$tmp/composed-payroll-pay.sql"
run_sql <<'SQL'
REVOKE ALL ON FUNCTION public.powerhub_approve_payroll(bigint,bigint,bigint,bigint),public.powerhub_pay_payroll(bigint,bigint,bigint,bigint,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_approve_payroll(bigint,bigint,bigint,bigint),public.powerhub_pay_payroll(bigint,bigint,bigint,bigint,bigint) TO service_role;
DO $acl$ BEGIN
 IF EXISTS(SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public'
 AND p.proname IN('powerhub_approve_payroll','powerhub_pay_payroll','powerhub_payroll_advance_allocations_valid')
 AND (p.prosecdef OR has_function_privilege('anon',p.oid,'EXECUTE') OR has_function_privilege('authenticated',p.oid,'EXECUTE') OR NOT has_function_privilege('service_role',p.oid,'EXECUTE')))
 THEN RAISE EXCEPTION 'payroll RPC ACL mismatch'; END IF;
END $acl$;
SQL

# Compose actual draft, disbursement and cash repayment callers, not surrogate SQL.
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'maintenance_phase_c_test' OR to_regclass('public.employees') IS NOT NULL
 THEN RAISE EXCEPTION 'disposable employee composition required'; END IF;
END $guard$;
CREATE TABLE public.employees(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint,full_name text NOT NULL,base_wage numeric(14,2) NOT NULL,employment_status text NOT NULL);
ALTER TABLE public.employee_adjustments ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (START WITH 400000);
ALTER TABLE public.employee_adjustments ADD COLUMN advance_kind text,ADD COLUMN monthly_deduction numeric(14,2),
 ADD COLUMN reason text,ADD COLUMN created_by_user_id bigint,ADD COLUMN created_at timestamptz NOT NULL DEFAULT now();
ALTER TABLE public.payroll_runs ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (START WITH 400000);
ALTER TABLE public.payroll_items ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (START WITH 400000);
ALTER TABLE public.payroll_items ADD COLUMN notes text;
ALTER TABLE public.payroll_adjustment_allocations ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (START WITH 400000);
SQL
# Use the exact versioned bodies without running unrelated backfill or GL DDL.
extract_collection_routine supabase/migrations/20261106203048_powerhub_employee_advance_account_transaction_site_scope.sql powerhub_issue_employee_advance >"$tmp/composed-advance-issue.sql"
extract_collection_routine supabase/migrations/20261106203048_powerhub_employee_advance_account_transaction_site_scope.sql powerhub_repay_employee_advance >"$tmp/composed-advance-repay.sql"
awk '
 index(tolower($0),"create or replace function public.powerhub_create_payroll_draft(")==1 {active=1; count++}
 active {print}
 active && $0=="$function$" {print ";"; active=0; ended++}
 END {if(count!=1 || ended!=1 || active) exit 1}
' supabase/migrations/20261110141819_powerhub_payroll_disbursed_advance_integrity.sql >"$tmp/composed-payroll-draft.sql"
run_sql <"$tmp/composed-advance-issue.sql"
run_sql <"$tmp/composed-advance-repay.sql"
run_sql <"$tmp/composed-payroll-draft.sql"
run_sql <<'SQL'
REVOKE ALL ON FUNCTION public.powerhub_issue_employee_advance(bigint,bigint,bigint,bigint,text,numeric,numeric,bigint,date,text,text),public.powerhub_repay_employee_advance(bigint,bigint,bigint,bigint,bigint,numeric,date,text,text,text),public.powerhub_create_payroll_draft(bigint,bigint,bigint,text,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_issue_employee_advance(bigint,bigint,bigint,bigint,text,numeric,numeric,bigint,date,text,text),public.powerhub_repay_employee_advance(bigint,bigint,bigint,bigint,bigint,numeric,date,text,text,text),public.powerhub_create_payroll_draft(bigint,bigint,bigint,text,jsonb) TO service_role;
DO $acl$ BEGIN
 IF EXISTS(SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public'
 AND p.proname IN('powerhub_issue_employee_advance','powerhub_repay_employee_advance','powerhub_create_payroll_draft')
 AND (p.prosecdef OR has_function_privilege('anon',p.oid,'EXECUTE') OR has_function_privilege('authenticated',p.oid,'EXECUTE') OR NOT has_function_privilege('service_role',p.oid,'EXECUTE')))
 THEN RAISE EXCEPTION 'advance/draft RPC ACL mismatch'; END IF;
END $acl$;
SQL

# Account settings: use versioned actual RPCs, preserve the original phone bug
# as a negative control, and test a narrowly scoped disposable correction.
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'maintenance_phase_c_test'
 OR to_regprocedure('public.powerhub_create_company_account(bigint,bigint,bigint,text,text,text,numeric,text,bigint[])') IS NOT NULL
 THEN RAISE EXCEPTION 'disposable account settings composition required'; END IF;
END $guard$;
ALTER TABLE public.company_accounts ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (START WITH 400000);
SQL
for name in powerhub_create_company_account powerhub_update_company_account_phone powerhub_update_company_account_opening_balance; do
 awk -v name="$name" '
  index(tolower($0),"create or replace function public." name "(")==1 {active=1; count++}
  active {print}
  active && $0=="end; $$;" {active=0; ended++}
  END {if(count!=1 || ended!=1 || active) {print "account settings extraction failed: " name > "/dev/stderr"; exit 1}}
 ' supabase/migrations/0089_reconcile_staff_rbac_and_company_account_rpcs.sql >"$tmp/$name.sql"
 run_sql <"$tmp/$name.sql"
done
run_sql <<'SQL'
REVOKE ALL ON FUNCTION public.powerhub_create_company_account(bigint,bigint,bigint,text,text,text,numeric,text,bigint[]),public.powerhub_update_company_account_phone(bigint,bigint,bigint,bigint,text),public.powerhub_update_company_account_opening_balance(bigint,bigint,bigint,bigint,numeric) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_create_company_account(bigint,bigint,bigint,text,text,text,numeric,text,bigint[]),public.powerhub_update_company_account_phone(bigint,bigint,bigint,bigint,text),public.powerhub_update_company_account_opening_balance(bigint,bigint,bigint,bigint,numeric) TO service_role;
DO $original$ BEGIN
 IF EXISTS(SELECT 1 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public'
 AND p.proname IN('powerhub_create_company_account','powerhub_update_company_account_phone','powerhub_update_company_account_opening_balance')
 AND (p.prosecdef OR has_function_privilege('anon',p.oid,'EXECUTE') OR has_function_privilege('authenticated',p.oid,'EXECUTE') OR NOT has_function_privilege('service_role',p.oid,'EXECUTE')))
 THEN RAISE EXCEPTION 'account settings RPC ACL mismatch'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_update_company_account_phone(10,100,1,390024,'0591234567');
  RAISE EXCEPTION 'original phone defect did not reproduce';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'INVALID_ACCOUNT_PHONE' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_update_company_account_opening_balance(10,100,1,390024,8);
  RAISE EXCEPTION 'original opening balance ambiguity did not reproduce';
 EXCEPTION WHEN SQLSTATE '42702' THEN
  IF position('account_id' in SQLERRM)=0 THEN RAISE; END IF;
 END;
END $original$;
SQL
echo PR359_ACTUAL_ACCOUNT_PHONE_ORIGINAL_VALID_INPUT_REJECTED
echo PR359_ACTUAL_ACCOUNT_OPENING_ORIGINAL_AMBIGUOUS_ACCOUNT_ID

# Compose actual security-deposit receipt/refund and the outer credit allocator.
# The invoice INSERT trigger remains a separate caller boundary, not a surrogate.
run_sql <<'SQL'
ALTER TABLE public.subscribers ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();
SQL
extract_collection_routine "$collection_source" powerhub_record_security_deposit_receipt >"$tmp/composed-deposit-receipt.sql"
extract_collection_routine "$credit_source" powerhub_apply_subscriber_credit_to_open_invoices >"$tmp/composed-credit-open.sql"
awk '
 index(tolower($0),"create function public.powerhub_refund_subscriber_security_deposit(")==1 {active=1; count++}
 active {print}
 active && $0=="$$;" {active=0; ended++}
 END {if(count!=1 || ended!=1 || active) exit 1}
' "$collection_source" >"$tmp/composed-deposit-refund.sql"
run_sql < supabase/migrations/20261011230708_powerhub_company_account_balance_rollup_20261012.sql
run_sql <"$tmp/composed-deposit-receipt.sql"
run_sql <"$tmp/composed-deposit-refund.sql"
run_sql <"$tmp/composed-credit-open.sql"
run_sql <<'SQL'
REVOKE ALL ON FUNCTION public.powerhub_record_security_deposit_receipt(bigint,bigint,bigint,bigint,text,numeric,bigint,text,text,uuid),public.powerhub_refund_subscriber_security_deposit(bigint,bigint,bigint,bigint,numeric,text,bigint,text,text,uuid,boolean),public.powerhub_apply_subscriber_credit_to_open_invoices(bigint,bigint,bigint,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_record_security_deposit_receipt(bigint,bigint,bigint,bigint,text,numeric,bigint,text,text,uuid),public.powerhub_refund_subscriber_security_deposit(bigint,bigint,bigint,bigint,numeric,text,bigint,text,text,uuid,boolean),public.powerhub_apply_subscriber_credit_to_open_invoices(bigint,bigint,bigint,bigint) TO service_role;
DO $acl$ BEGIN
 IF (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public'
 AND p.proname IN('powerhub_record_security_deposit_receipt','powerhub_refund_subscriber_security_deposit','powerhub_apply_subscriber_credit_to_open_invoices')
 AND p.prosecdef AND NOT has_function_privilege('anon',p.oid,'EXECUTE') AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE') AND has_function_privilege('service_role',p.oid,'EXECUTE'))<>3
 THEN RAISE EXCEPTION 'deposit/credit RPC ACL mismatch'; END IF;
END $acl$;
SQL

# Actual policy-aware issuer reconstructed from versioned base + allocator +
# issue-date patches. The offline grant caller is deliberately not exercised here.
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'maintenance_phase_c_test' OR to_regclass('public.meter_readings') IS NOT NULL
 OR to_regclass('public.tariffs') IS NOT NULL OR to_regclass('public.site_billing_policies') IS NOT NULL
 THEN RAISE EXCEPTION 'disposable invoice issuer fixture required'; END IF;
END $guard$;
CREATE TABLE public.meter_readings(id bigint GENERATED BY DEFAULT AS IDENTITY (START WITH 400000) PRIMARY KEY,tenant_id bigint NOT NULL,subscriber_id bigint NOT NULL,
 status text NOT NULL DEFAULT 'pending_review',previous_reading_value numeric,reading_value numeric NOT NULL,consumption_kwh numeric,
 client_operation_id text UNIQUE,reading_at timestamptz NOT NULL DEFAULT now(),capture_method text NOT NULL DEFAULT 'manual',
 image_key text,image_hash text,notes text,entered_by_user_id bigint REFERENCES public.users(id),reviewed_by_user_id bigint REFERENCES public.users(id),
 reviewed_at timestamptz,version_no integer NOT NULL DEFAULT 1,is_opening_baseline boolean NOT NULL DEFAULT false,
 created_at timestamptz NOT NULL DEFAULT now(),updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.tariffs(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint NOT NULL,is_active boolean NOT NULL,
 price_per_kwh numeric NOT NULL,fixed_fee numeric NOT NULL,tax_rate numeric NOT NULL,effective_from timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.powerhub_invoice_sequences(invoice_year integer PRIMARY KEY,next_sequence bigint NOT NULL);
ALTER TABLE public.invoices ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (START WITH 400000);
ALTER TABLE public.invoices ADD COLUMN reading_id bigint REFERENCES public.meter_readings(id),
 ADD COLUMN tariff_id bigint REFERENCES public.tariffs(id),ADD COLUMN client_operation_id text UNIQUE,
 ADD COLUMN billing_period text,ADD COLUMN previous_reading numeric,ADD COLUMN current_reading numeric,
 ADD COLUMN consumption_kwh numeric,ADD COLUMN price_per_kwh numeric,ADD COLUMN fixed_fee numeric,ADD COLUMN tax_amount numeric;
ALTER TABLE public.invoices ADD CONSTRAINT pr359_composed_invoice_no_unique UNIQUE(invoice_no);
ALTER TABLE public.billing_adjustments ADD COLUMN source_adjustment_id bigint REFERENCES public.billing_adjustments(id),
 ADD COLUMN source_invoice_id bigint REFERENCES public.invoices(id),ADD COLUMN applied_to_invoice_id bigint REFERENCES public.invoices(id);
SQL
billing_source=supabase/migrations/20261014130000_powerhub_site_billing_policies.sql
# Load the actual policy table and its constraints; skip unrelated billing DDL.
awk 'tolower($0) ~ /^create table if not exists public.billing_adjustments/ {exit} {print}' "$billing_source" | run_sql
awk '
 index(tolower($0),"create or replace function public.powerhub_issue_invoice_from_reading(")==1 {active=1; count++}
 active {print}
 active && $0=="end;$$;" {active=0; ended++}
 END {if(count!=1 || ended!=1 || active) exit 1}
' "$billing_source" >"$tmp/composed-invoice-issuer.sql"
run_sql <"$tmp/composed-invoice-issuer.sql"
# Extract exactly the existing allocator patch, not the unrelated offline wrapper.
awk '
 /^do \$patch_invoice_allocator\$/ {active=1; count++}
 active {print}
 active && $0=="$patch_invoice_allocator$;" {active=0; ended++}
 END {if(count!=1 || ended!=1 || active) exit 1}
' supabase/migrations/20261024160000_powerhub_offline_invoice_number_claim.sql >"$tmp/composed-invoice-allocator.sql"
run_sql <"$tmp/composed-invoice-allocator.sql"
run_sql < supabase/migrations/20261105162317_powerhub_invoice_period_lock_uses_issue_date.sql
extract_collection_routine "$credit_source" powerhub_apply_subscriber_credit_after_invoice_insert >"$tmp/composed-invoice-credit-trigger.sql"
run_sql <"$tmp/composed-invoice-credit-trigger.sql"
run_sql <<'SQL'
REVOKE ALL ON FUNCTION public.powerhub_issue_invoice_from_reading(bigint,bigint,bigint,bigint,bigint,text,timestamptz,numeric,uuid),public.powerhub_apply_subscriber_credit_after_invoice_insert() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_issue_invoice_from_reading(bigint,bigint,bigint,bigint,bigint,text,timestamptz,numeric,uuid),public.powerhub_apply_subscriber_credit_after_invoice_insert() TO service_role;
DO $provenance$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid='public.powerhub_issue_invoice_from_reading(bigint,bigint,bigint,bigint,bigint,text,timestamptz,numeric,uuid)'::regprocedure
  AND md5(p.prosrc)='3d4d5fbddf0e32237e17b1b8c8f9297c' AND NOT p.prosecdef
  AND p.proconfig=ARRAY['search_path=public, pg_temp'] AND NOT has_function_privilege('anon',p.oid,'EXECUTE') AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE') AND has_function_privilege('service_role',p.oid,'EXECUTE'))
 OR NOT EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid='public.powerhub_apply_subscriber_credit_after_invoice_insert()'::regprocedure
  AND md5(p.prosrc)='c0dd6db142394a1d5f9d28c9a65b6fba' AND p.prosecdef
  AND p.proconfig=ARRAY['search_path=pg_catalog, public, pg_temp'] AND NOT has_function_privilege('anon',p.oid,'EXECUTE') AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE') AND has_function_privilege('service_role',p.oid,'EXECUTE'))
 THEN RAISE EXCEPTION 'invoice issuer or credit trigger provenance mismatch'; END IF;
END $provenance$;
SQL
echo PR359_ACTUAL_INVOICE_ISSUER_AND_CREDIT_TRIGGER_PROVENANCE_PASS

# Actual offline-number claim tables and RPC from the versioned foundation.
# Do not run the historical subscriber-number reconciliation in this fixture.
offline_source=supabase/migrations/20261024120000_powerhub_offline_number_range_foundation.sql
awk '
 /^create table if not exists public.powerhub_offline_number_grants / {active=1; count++}
 active && /^create or replace function / {active=0; ended++; exit}
 active {print}
 END {if(count!=1 || ended!=1 || active) exit 1}
' "$offline_source" >"$tmp/composed-offline-number-tables.sql"
run_sql <"$tmp/composed-offline-number-tables.sql"
extract_collection_routine "$offline_source" powerhub_claim_offline_number >"$tmp/composed-offline-number-claim.sql"
run_sql <"$tmp/composed-offline-number-claim.sql"
run_sql <<'SQL'
REVOKE ALL ON FUNCTION public.powerhub_claim_offline_number(uuid,bigint,bigint,bigint,uuid,text,text,text,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_claim_offline_number(uuid,bigint,bigint,bigint,uuid,text,text,text,text,text) TO service_role;
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid='public.powerhub_claim_offline_number(uuid,bigint,bigint,bigint,uuid,text,text,text,text,text)'::regprocedure
 AND md5(p.prosrc)='0e00f064945d0e8525ebcb45a23ce82b' AND p.prosecdef AND p.proconfig=ARRAY['search_path=pg_catalog, public, pg_temp']
 AND NOT has_function_privilege('anon',p.oid,'EXECUTE') AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE') AND has_function_privilege('service_role',p.oid,'EXECUTE'))
 THEN RAISE EXCEPTION 'offline number claim provenance/ACL mismatch'; END IF;
 IF EXISTS(SELECT 1 FROM pg_class c WHERE c.oid IN('public.powerhub_offline_number_grants'::regclass,'public.powerhub_offline_number_claims'::regclass)
 AND (NOT c.relrowsecurity OR has_table_privilege('anon',c.oid,'SELECT') OR has_table_privilege('authenticated',c.oid,'SELECT')))
 THEN RAISE EXCEPTION 'offline number table access mismatch'; END IF;
END $verify$;
SQL
echo PR359_ACTUAL_OFFLINE_NUMBER_CLAIM_PROVENANCE_PASS

# Load the real allocator separately; its subscriber branch is not exercised
# here. The invoice-year row is the same one used by the actual online issuer.
extract_collection_routine "$offline_source" powerhub_reserve_offline_number_grant >"$tmp/composed-offline-number-reserve.sql"
run_sql <"$tmp/composed-offline-number-reserve.sql"
run_sql <<'SQL'
REVOKE ALL ON FUNCTION public.powerhub_reserve_offline_number_grant(bigint,bigint,bigint,uuid,uuid,text,text,integer,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_reserve_offline_number_grant(bigint,bigint,bigint,uuid,uuid,text,text,integer,integer) TO service_role;
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid='public.powerhub_reserve_offline_number_grant(bigint,bigint,bigint,uuid,uuid,text,text,integer,integer)'::regprocedure
 AND md5(p.prosrc)='27929db22df615b6fbd901b3dcf0d303' AND p.prosecdef AND p.proconfig=ARRAY['search_path=pg_catalog, public, pg_temp']
 AND NOT has_function_privilege('anon',p.oid,'EXECUTE') AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE') AND has_function_privilege('service_role',p.oid,'EXECUTE'))
 THEN RAISE EXCEPTION 'offline allocator provenance/ACL mismatch'; END IF;
END $verify$;
SQL
echo PR359_ACTUAL_OFFLINE_RESERVATION_PROVENANCE_PASS

# Actual reading creation and atomic wrappers. Pending-review approval is
# deliberately not stubbed; this composition exercises approved-reading recovery.
run_sql <<'SQL'
CREATE TABLE public.notification_messages(id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,tenant_id bigint NOT NULL,
 invoice_id bigint REFERENCES public.invoices(id),subscriber_id bigint,channel text NOT NULL,event_type text NOT NULL,
 status text NOT NULL DEFAULT 'pending',recipient text NOT NULL,payload jsonb);
SQL
run_sql < supabase/migrations/20261010170000_powerhub_reading_opening_baseline_save_fix.sql
run_sql < supabase/migrations/20261010190809_powerhub_platform_reading_auto_invoice_20261010.sql
run_sql < supabase/migrations/20261011084348_powerhub_auto_invoice_replay_notification_recovery.sql
# The hosted body differs from the two versioned sources only by this newline
# and indentation. Normalize exactly that anchor and require the catalog hash.
run_sql <<'SQL'
DO $format$
DECLARE def text; old text:=E'      ), array[]::bigint[]),\n      coalesce(v_issued.replayed,false);';
BEGIN
 SELECT pg_get_functiondef('public.powerhub_create_reading_and_issue_invoice(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,boolean,timestamptz,text)'::regprocedure) INTO def;
 IF (length(def)-length(replace(def,old,'')))<>length(old) THEN RAISE EXCEPTION 'atomic wrapper formatting anchor drift'; END IF;
 EXECUTE replace(def,old,'      ), array[]::bigint[]),coalesce(v_issued.replayed,false);');
END $format$;
SQL
awk '
 /^create or replace function public.powerhub_create_reading_and_issue_invoice_with_offline_number\(/ {active=1; count++}
 active {print}
 active && $0=="$offline_invoice_wrapper$;" {active=0; ended++}
 END {if(count!=1 || ended!=1 || active) exit 1}
' supabase/migrations/20261024160000_powerhub_offline_invoice_number_claim.sql >"$tmp/composed-offline-invoice-wrapper.sql"
run_sql <"$tmp/composed-offline-invoice-wrapper.sql"
run_sql <<'SQL'
REVOKE ALL ON FUNCTION public.powerhub_create_reading_and_issue_invoice_with_offline_number(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,boolean,timestamptz,text,uuid,uuid,text,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_create_reading_and_issue_invoice_with_offline_number(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,boolean,timestamptz,text,uuid,uuid,text,text) TO service_role;
DO $verify$ BEGIN
 IF (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname='public' AND (
 (p.proname='powerhub_create_reading' AND md5(p.prosrc)='d77443eca372bfa983237126918daa14' AND NOT p.prosecdef)
 OR (p.proname='powerhub_create_reading_and_issue_invoice' AND md5(p.prosrc)='825cac122059d9ef64bde3f30e6410ca' AND p.prosecdef)
 OR (p.proname='powerhub_create_reading_and_issue_invoice_with_offline_number' AND md5(p.prosrc)='53ff6ab65e6e0aaf153e0f5dda800752' AND p.prosecdef))
 AND p.proconfig=ARRAY['search_path=public, pg_temp'] AND NOT has_function_privilege('anon',p.oid,'EXECUTE')
 AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE') AND has_function_privilege('service_role',p.oid,'EXECUTE'))<>3
 THEN RAISE EXCEPTION 'reading/atomic/offline wrapper provenance or ACL mismatch'; END IF;
END $verify$;
SQL
echo PR359_ACTUAL_READING_AND_ATOMIC_WRAPPERS_PROVENANCE_PASS

# Exact read-only Staging catalog capture, not canonical migration provenance.
# Minimal relation fixtures cover direct mobile approval and details-mode
# SMS/WhatsApp rendering; share links, full triggers and HTTP are out of scope.
run_sql <<'SQL'
ALTER TABLE public.sites ADD COLUMN IF NOT EXISTS code text;
UPDATE public.sites SET code='PR359-MOBILE' WHERE id=100 AND code IS NULL;
ALTER TABLE public.subscribers ADD COLUMN full_name text,ADD COLUMN subscriber_no text,
 ADD COLUMN phone text,ADD COLUMN whatsapp_number text;
ALTER TABLE public.invoices ADD COLUMN created_at timestamptz NOT NULL DEFAULT now();
ALTER TABLE public.notification_messages ADD COLUMN scheduled_at timestamptz NOT NULL DEFAULT now(),
 ADD COLUMN send_type text,ADD COLUMN schedule_type text,ADD COLUMN template_id bigint,
 ADD COLUMN automation_id bigint,ADD COLUMN operation_key text;
ALTER TABLE public.notification_messages ADD CONSTRAINT pr359_notification_operation_unique UNIQUE(tenant_id,operation_key);
CREATE TABLE public.platform_settings(id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,setting_key text UNIQUE NOT NULL,is_enabled boolean NOT NULL,value jsonb);
CREATE TABLE public.tenant_messaging_configurations(id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,tenant_id bigint NOT NULL,channel text NOT NULL,is_active boolean NOT NULL,
 invoice_message_style text NOT NULL DEFAULT 'details',auto_send_after_approval boolean NOT NULL DEFAULT false,
 invoice_sms_schedule_mode text NOT NULL DEFAULT 'immediate',invoice_sms_schedule_anchor_at timestamptz,updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.powerhub_message_templates(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,channel text NOT NULL,event_type text,body text NOT NULL,is_active boolean NOT NULL,updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.powerhub_message_automations(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint,template_id bigint NOT NULL,event_type text,
 send_type text NOT NULL,schedule_type text NOT NULL,schedule_anchor_at timestamptz,enabled boolean NOT NULL,updated_at timestamptz NOT NULL DEFAULT now(),archived_at timestamptz);
CREATE TABLE public.tenant_invoice_message_templates(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,channel text NOT NULL,event_type text NOT NULL,body text NOT NULL,is_active boolean NOT NULL,updated_at timestamptz NOT NULL DEFAULT now());
CREATE TABLE public.site_portal_settings(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,site_id bigint NOT NULL,portal_code text NOT NULL,is_enabled boolean NOT NULL);
SQL
run_sql < supabase/tests/fixtures/pr359_mobile_notification_catalog_20261130.sql
run_sql <<'SQL'
DO $verify$ BEGIN
 IF (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname='public' AND (
 (p.proname='powerhub_approve_and_issue_mobile_reading' AND md5(p.prosrc)='19d5fe10951323e9a59c4dcc27fed5b4' AND p.prosecdef)
 OR (p.proname='powerhub_enqueue_invoice_sms' AND md5(p.prosrc)='e0e579202ebf09edafb307105d734314' AND p.prosecdef)
 OR (p.proname='powerhub_format_message_amount' AND md5(p.prosrc)='1e2ea13b803b0c8fe9ca3d7f63cb753b' AND p.prosecdef)
 OR (p.proname='powerhub_invoice_sms_next_schedule' AND md5(p.prosrc)='77568dbde135045051665cdba9c9f8ec' AND NOT p.prosecdef))
 AND p.proconfig=ARRAY['search_path=public, pg_temp'] AND NOT has_function_privilege('anon',p.oid,'EXECUTE')
 AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE') AND has_function_privilege('service_role',p.oid,'EXECUTE'))<>4
 THEN RAISE EXCEPTION 'mobile notification catalog capture hash/ACL mismatch'; END IF;
END $verify$;
SQL
echo PR359_ACTUAL_MOBILE_NOTIFICATION_CATALOG_CAPTURE_PASS

# Actual subscriber creation and quota routines. Only the subscriber quota
# branch is exercised; minimal relation fixtures do not claim full schema parity.
run_sql <<'SQL'
ALTER TABLE public.subscribers ALTER COLUMN id ADD GENERATED BY DEFAULT AS IDENTITY (START WITH 500000);
ALTER TABLE public.subscribers ADD COLUMN client_operation_id text UNIQUE,ADD COLUMN address text,
 ADD COLUMN subscription_type text NOT NULL DEFAULT 'residential';
ALTER TABLE public.subscribers ADD CONSTRAINT pr359_subscriber_no_unique UNIQUE(subscriber_no);
CREATE SEQUENCE public.subscriber_global_number_seq AS bigint MINVALUE 1 MAXVALUE 999999 START WITH 700000 INCREMENT BY 1 NO CYCLE;
CREATE TABLE public.tenant_subscriptions(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,package_code text,status text NOT NULL,ends_at timestamptz NOT NULL);
CREATE TABLE public.tenant_addon_requests(id bigint PRIMARY KEY,tenant_id bigint NOT NULL,addon_code text NOT NULL,quantity integer NOT NULL,status text NOT NULL,starts_at timestamptz,ends_at timestamptz);
SQL
run_sql < supabase/tests/fixtures/pr359_quota_catalog_20261130.sql
extract_collection_routine "$offline_source" powerhub_create_subscriber_with_offline_number >"$tmp/composed-offline-subscriber.sql"
run_sql <"$tmp/composed-offline-subscriber.sql"
run_sql <<'SQL'
REVOKE ALL ON FUNCTION public.powerhub_create_subscriber_with_offline_number(bigint,bigint,bigint,uuid,uuid,text,text,text,text,text,text,uuid) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_create_subscriber_with_offline_number(bigint,bigint,bigint,uuid,uuid,text,text,text,text,text,text,uuid) TO service_role;
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid='public.powerhub_effective_tenant_quota(bigint,text,timestamptz)'::regprocedure
  AND md5(p.prosrc)='c17f1f7912301568bc231e6f77be96f0' AND p.prosecdef AND p.proconfig=ARRAY['search_path=public, pg_temp']
  AND NOT has_function_privilege('anon',p.oid,'EXECUTE') AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE') AND has_function_privilege('service_role',p.oid,'EXECUTE'))
 OR NOT EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid='public.powerhub_create_subscriber_with_offline_number(bigint,bigint,bigint,uuid,uuid,text,text,text,text,text,text,uuid)'::regprocedure
  AND md5(p.prosrc)='e29ce5d909534d75b6b5850bb5901582' AND p.prosecdef AND p.proconfig=ARRAY['search_path=pg_catalog, public, pg_temp']
  AND NOT has_function_privilege('anon',p.oid,'EXECUTE') AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE') AND has_function_privilege('service_role',p.oid,'EXECUTE'))
 THEN RAISE EXCEPTION 'actual subscriber/quota provenance or ACL mismatch'; END IF;
END $verify$;
SQL
echo PR359_ACTUAL_OFFLINE_SUBSCRIBER_QUOTA_PROVENANCE_PASS

# Actual online creation shares the global subscriber sequence and quota lock.
extract_collection_routine "$offline_source" powerhub_create_subscriber >"$tmp/composed-online-subscriber.sql"
run_sql <"$tmp/composed-online-subscriber.sql"
run_sql <<'SQL'
REVOKE ALL ON FUNCTION public.powerhub_create_subscriber(bigint,bigint,bigint,text,text,text,text,text,uuid,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_create_subscriber(bigint,bigint,bigint,text,text,text,text,text,uuid,integer) TO service_role;
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid='public.powerhub_create_subscriber(bigint,bigint,bigint,text,text,text,text,text,uuid,integer)'::regprocedure
 AND md5(p.prosrc)='e9f4eed785b92c3461b7d843ca8d4699' AND NOT p.prosecdef AND p.proconfig=ARRAY['search_path=public, pg_temp']
 AND NOT has_function_privilege('anon',p.oid,'EXECUTE') AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE') AND has_function_privilege('service_role',p.oid,'EXECUTE'))
 THEN RAISE EXCEPTION 'online subscriber provenance/ACL mismatch'; END IF;
END $verify$;
SQL
echo PR359_ACTUAL_ONLINE_SUBSCRIBER_PROVENANCE_PASS

# Cross-family candidate: acquire the same tenant publication lock before
# source/operation/account locks in thirty-six real RPC/helper bodies, including
# the collection and discount wrapper before their nested credit helper.

candidate_names="'powerhub_inventory_record_supplier_payment','powerhub_inventory_record_supplier_payment_batch','powerhub_inventory_reverse_supplier_payment_flexible','powerhub_inventory_return_to_supplier','powerhub_add_account_movement_idempotent','powerhub_transfer_company_accounts_idempotent','powerhub_update_company_account_sites','powerhub_create_expense_with_account','powerhub_create_expense_with_account_idempotent','powerhub_create_expense_classified_idempotent','powerhub_create_payment','powerhub_create_payment_with_discount','powerhub_apply_subscriber_credit_to_invoice','powerhub_approve_payment_documentation','powerhub_reject_payment_documentation','powerhub_approve_payroll','powerhub_pay_payroll','powerhub_issue_employee_advance','powerhub_repay_employee_advance','powerhub_create_payroll_draft','powerhub_create_company_account','powerhub_update_company_account_phone','powerhub_update_company_account_opening_balance','powerhub_record_security_deposit_receipt','powerhub_refund_subscriber_security_deposit','powerhub_apply_subscriber_credit_to_open_invoices','powerhub_issue_invoice_from_reading','powerhub_claim_offline_number','powerhub_create_reading','powerhub_create_reading_and_issue_invoice','powerhub_create_reading_and_issue_invoice_with_offline_number','powerhub_approve_and_issue_mobile_reading','powerhub_enqueue_invoice_sms','powerhub_reserve_offline_number_grant','powerhub_create_subscriber_with_offline_number','powerhub_create_subscriber'"
candidate_filter="n.nspname='public' AND p.proname IN ($candidate_names)"
candidate_defs="SELECT pg_get_functiondef(p.oid)||';' FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE $candidate_filter ORDER BY p.oid;"
candidate_meta="SELECT md5(jsonb_agg(jsonb_build_array(p.oid,p.proowner,p.proacl,p.proconfig,p.prosecdef,p.provolatile,p.proparallel,p.proisstrict,p.proleakproof,p.proargnames,p.proargtypes::text,p.prorettype,p.proretset,p.procost,p.prorows) ORDER BY p.oid)::text) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE $candidate_filter;"
printf '%s\n' "$candidate_defs" | run_sql >"$tmp/composed-prelock-original.sql"
candidate_count="$(printf '%s\n' "SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE $candidate_filter;" | run_sql)"
[[ "$candidate_count" == 36 ]] || { echo "expected thirty-six candidate routines; found $candidate_count" >&2; exit 1; }
candidate_meta_before="$(printf '%s\n' "$candidate_meta" | run_sql)"
[[ "$candidate_meta_before" =~ ^[0-9a-f]{32}$ ]]
run_sql <<SQL
DO \$candidate\$
DECLARE r record; def text; patched text; touched integer:=0;
BEGIN
 IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'disposable composed candidate only'; END IF;
 FOR r IN SELECT p.oid,p.proargnames FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE $candidate_filter ORDER BY p.oid LOOP
  IF NOT coalesce('p_tenant_id'=ANY(r.proargnames),false) THEN RAISE EXCEPTION 'candidate tenant argument missing'; END IF;
  def:=pg_get_functiondef(r.oid);
  IF strpos(def,'powerhub:company-account-delta-tenant:')<>0 THEN RAISE EXCEPTION 'unexpected existing tenant prelock'; END IF;
  patched:=regexp_replace(def,chr(10)||'[[:blank:]]*BEGIN[[:blank:]]*'||chr(10),
   chr(10)||'BEGIN'||chr(10)||'  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(''powerhub:company-account-delta-tenant:''||p_tenant_id::text,0));'||chr(10),'i');
  IF patched=def THEN RAISE EXCEPTION 'candidate BEGIN anchor missing for %',r.oid::regprocedure; END IF;
  IF r.oid='public.powerhub_update_company_account_sites(bigint,bigint,bigint,bigint,bigint[])'::regprocedure THEN
   IF (length(patched)-length(replace(patched,'delete from public.company_account_sites where tenant_id=p_tenant_id and account_id=p_account_id;','')))<>length('delete from public.company_account_sites where tenant_id=p_tenant_id and account_id=p_account_id;') THEN
    RAISE EXCEPTION 'actual link delete anchor drift';
   END IF;
   patched:=replace(patched,'delete from public.company_account_sites where tenant_id=p_tenant_id and account_id=p_account_id;',
    'delete from public.company_account_sites AS link where link.tenant_id=p_tenant_id and link.account_id=p_account_id;');
  END IF;
  IF r.oid IN ('public.powerhub_update_company_account_phone(bigint,bigint,bigint,bigint,text)'::regprocedure,
   'public.powerhub_update_company_account_opening_balance(bigint,bigint,bigint,bigint,numeric)'::regprocedure) THEN
   -- RETURNS TABLE(account_id ...) shadows unqualified table columns.
   IF (length(patched)-length(replace(patched,'from public.company_account_sites where account_id=p_account_id','')))<>2*length('from public.company_account_sites where account_id=p_account_id') THEN
    RAISE EXCEPTION 'account settings link scope anchor drift: %',r.oid::regprocedure;
   END IF;
   patched:=replace(patched,'from public.company_account_sites where account_id=p_account_id',
    'from public.company_account_sites AS link where link.account_id=p_account_id');
  END IF;
  IF r.oid='public.powerhub_update_company_account_opening_balance(bigint,bigint,bigint,bigint,numeric)'::regprocedure THEN
   IF (length(patched)-length(replace(patched,'from public.account_transactions where tenant_id=p_tenant_id and account_id=p_account_id','')))<>length('from public.account_transactions where tenant_id=p_tenant_id and account_id=p_account_id') THEN
    RAISE EXCEPTION 'opening balance movement scope anchor drift';
   END IF;
   patched:=replace(patched,'from public.account_transactions where tenant_id=p_tenant_id and account_id=p_account_id',
    'from public.account_transactions AS tx where tx.tenant_id=p_tenant_id and tx.account_id=p_account_id');
  END IF;
  IF r.oid='public.powerhub_update_company_account_phone(bigint,bigint,bigint,bigint,text)'::regprocedure THEN
   -- chr(92) avoids shell/SQL/regex escape ambiguity; match exactly one old pattern.
   IF (length(patched)-length(replace(patched,'^'||repeat(chr(92),2)||'+?[0-9]{7,20}$','')))<>length('^'||repeat(chr(92),2)||'+?[0-9]{7,20}$') THEN
    RAISE EXCEPTION 'actual phone pattern anchor drift';
   END IF;
   patched:=replace(patched,'^'||repeat(chr(92),2)||'+?[0-9]{7,20}$','^[+]?[0-9]{7,20}$');
  END IF;
  EXECUTE patched;
  touched:=touched+1;
 END LOOP;
 IF touched<>36 THEN RAISE EXCEPTION 'candidate expected thirty-six exact routines, got %',touched; END IF;
END \$candidate\$;
SQL
[[ "$(printf '%s\n' "$candidate_meta" | run_sql)" == "$candidate_meta_before" ]]
echo PR359_SUPPLIER_COMPANY_EARLY_PRELOCK_INSTALL_METADATA_PASS
# Fresh received and fully paid invoice; current shared account balance is 6.
fund_candidate="SELECT transaction_id::text||'|'||replayed::text FROM public.powerhub_add_account_movement_idempotent(10,101,1,390024,'deposit',4,'PR359 candidate funding','PR359-CANDIDATE-FUND','35900000-0000-4000-8000-000000000009');"
[[ "$(printf '%s\n' "$fund_candidate" | run_sql)" =~ ^[1-9][0-9]*\|false$ ]]
candidate_purchase="$(run_sql <<SQL
SELECT purchase_id FROM public.powerhub_inventory_create_purchase(
 10,100,1,$open_supplier,
 (SELECT id FROM public.inventory_warehouses WHERE tenant_id=10 AND site_id=100 AND code='PUR-WF-MAIN'),
 'PR359-CANDIDATE-REFUND',current_date,null,30,'PR359-CANDIDATE',null,'pr359-candidate-refund-purchase',
 jsonb_build_array(jsonb_build_object('item_id',(SELECT id FROM public.inventory_items WHERE tenant_id=10 AND sku='PUR-WF-ITEM-01'),
 'quantity',1,'unit','liter','units_to_base_factor',1,'unit_price',10,'discount_amount',0,'tax_amount',0))
);
SQL
)"
[[ "$candidate_purchase" =~ ^[1-9][0-9]*$ ]]
printf '%s\n' "$(confirm "$candidate_purchase")" | run_sql
[[ "$(printf '%s\n' "$(receipt "$candidate_purchase")" | run_sql)" =~ ^[1-9][0-9]*\|false$ ]]
candidate_pay="SELECT payment_id::text||'|'||account_transaction_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_supplier_payment(10,100,1,$candidate_purchase,390024,10,'$pay_date'::date,'PR359-CANDIDATE-PAY','Candidate fully paid','pr359-candidate-pay');"
[[ "$(printf '%s\n' "$candidate_pay" | run_sql)" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|false$ ]]
composed_check 0 14
candidate_refund_a="$(return_call "$candidate_purchase" pr359-candidate-refund-a 5 390024)"
candidate_refund_b="$(return_call "$candidate_purchase" pr359-candidate-refund-b 5 390024)"
actual_unlink="SELECT account_id FROM public.powerhub_update_company_account_sites(10,100,1,390024,ARRAY[100::bigint]);"
actual_relink="SELECT account_id FROM public.powerhub_update_company_account_sites(10,100,1,390024,ARRAY[100::bigint,101::bigint]);"
link_audit_count() {
 run_sql <<'SQL'
SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='company_account' AND entity_id='390024' AND action='update_sites';
SQL
}
link_audit_before="$(link_audit_count)"
before="$(revision)"
wait_pair "$(wrap_receive "$actual_unlink")" "$(wrap_receive "$candidate_refund_a")" ROLLBACK tenant10
[[ "$(link_audit_count)" == "$link_audit_before" ]]
[[ "$(revision)" == "$((before+5))" ]]
composed_check 5 15
[[ "$(run_sql <<'SQL'
SELECT count(*) FROM public.company_account_sites WHERE tenant_id=10 AND account_id=390024 AND site_id=101;
SQL
)" == 1 ]]
before="$(revision)"
wait_pair "$(wrap_receive "$actual_unlink")" "$(wrap_receive "$candidate_refund_b")" COMMIT tenant10
[[ "$(link_audit_count)" == "$((link_audit_before+1))" ]]
[[ "$(revision)" == "$((before+5))" ]]
composed_check 10 16
run_sql <<'SQL'
DO $verify$ BEGIN
 IF EXISTS(SELECT 1 FROM public.company_account_sites WHERE tenant_id=10 AND account_id=390024 AND site_id=101)
 OR NOT EXISTS(SELECT 1 FROM (
 SELECT change_type,row_data FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=101 AND entity_type='company_accounts' AND entity_id='390024' ORDER BY cursor DESC LIMIT 1
 ) c WHERE c.change_type='delete' AND c.row_data IS NULL)
 THEN RAISE EXCEPTION 'early prelock refund/unlink tombstone mismatch'; END IF;
END $verify$;
SQL
echo PR359_SUPPLIER_COMPANY_EARLY_PRELOCK_REFUND_UNLINK_MATCH_PASS
# Relink first; actual manual movement must wait at the tenant lock, not at
# the publication cursor. The relink must be visible to the movement.
candidate_draw="SELECT transaction_id::text||'|'||replayed::text FROM public.powerhub_add_account_movement_idempotent(10,101,1,390024,'withdrawal',2,'PR359 candidate relink withdrawal','PR359-CANDIDATE-DRAW','35900000-0000-4000-8000-000000000010');"
wait_pair "$(wrap_receive "$actual_relink")" "$(wrap_receive "$candidate_draw")" COMMIT tenant10
[[ "$(link_audit_count)" == "$((link_audit_before+2))" ]]
composed_check 8 17
echo PR359_SUPPLIER_COMPANY_EARLY_PRELOCK_RELINK_MOVEMENT_PASS
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='company_account' AND entity_id='390024' AND action='update_sites' AND after_data->'siteIds'='[100]'::jsonb)
 OR NOT EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='company_account' AND entity_id='390024' AND action='update_sites' AND after_data->'siteIds'='[100,101]'::jsonb)
 THEN RAISE EXCEPTION 'actual link audit scope mismatch'; END IF;
END $verify$;
SQL
composed_before="$(composed_fingerprint)"
run_sql <<'SQL'
DO $reject$ BEGIN
 BEGIN
  PERFORM * FROM public.powerhub_update_company_account_sites(10,100,1,390024,ARRAY[]::bigint[]);
  RAISE EXCEPTION 'unexpected empty link update';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'ACCOUNT_SITES_REQUIRED' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_update_company_account_sites(10,100,1,390024,ARRAY[100::bigint,-1::bigint]);
  RAISE EXCEPTION 'unexpected wrong site update';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'ACCOUNT_SITE_OUT_OF_SCOPE' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_update_company_account_sites(20,100,1,390024,ARRAY[100::bigint]);
  RAISE EXCEPTION 'unexpected cross tenant update';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'ACCOUNT_NOT_FOUND' THEN RAISE; END IF; END;
END $reject$;
SQL
[[ "$(composed_fingerprint)" == "$composed_before" && "$(link_audit_count)" == "$((link_audit_before+2))" ]]
echo PR359_COMPANY_ACTUAL_LINK_RPC_AUDIT_SCOPE_NEGATIVES_PASS

# Distinct accounts share tenant cursor anchors. A payment and a deposit must
# serialize BEFORE either calculates a projection, even with no shared cash.
candidate_other_deposit="SELECT transaction_id::text||'|'||replayed::text FROM public.powerhub_add_account_movement_idempotent(10,101,1,390025,'deposit',3,'PR359 candidate other account','PR359-CANDIDATE-OTHER','35900000-0000-4000-8000-000000000011');"
candidate_batch="SELECT payment_id::text||'|'||account_transaction_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_supplier_payment_batch(10,100,1,$open_supplier,390024,2,'$pay_date'::date,'PR359-CANDIDATE-BATCH','Candidate cross account batch','pr359-candidate-batch',jsonb_build_array(jsonb_build_object('purchase_id',$open_purchase,'amount',1),jsonb_build_object('supplier_ledger_entry_id',$open_id,'amount',1)));"
before="$(revision)"
wait_pair "$(wrap_receive "$candidate_batch")" "$(wrap_receive "$candidate_other_deposit")" ROLLBACK tenant10
[[ "$(revision)" == "$before" ]]
composed_check 8 17
composed_check 3 3 390025
candidate_transfer="SELECT from_transaction_id::text||'|'||to_transaction_id::text||'|'||replayed::text FROM public.powerhub_transfer_company_accounts_idempotent(10,101,1,390024,390025,3,'PR359 candidate composed transfer','35900000-0000-4000-8000-000000000012');"
before="$(revision)"
wait_pair "$(wrap_receive "$candidate_batch")" "$(wrap_receive "$candidate_transfer")" COMMIT tenant10
[[ "$(revision)" == "$((before+5))" ]]
composed_check 3 19
composed_check 6 4 390025
candidate_batch_id="$(run_sql <<'SQL'
SELECT id FROM public.supplier_payments WHERE tenant_id=10 AND operation_key='pr359-candidate-batch';
SQL
)"
[[ "$candidate_batch_id" =~ ^[1-9][0-9]*$ ]]
candidate_reverse="SELECT payment_id::text||'|'||status||'|'||replayed::text FROM public.powerhub_inventory_reverse_supplier_payment_flexible(10,100,1,$candidate_batch_id,'PR359 candidate cross account reversal');"
before="$(revision)"
[[ "$(printf '%s\n' "$candidate_reverse" | run_sql)" == "$candidate_batch_id|reversed|false" ]]
[[ "$(revision)" == "$((before+2))" ]]
composed_check 5 20
composed_check 6 4 390025
composed_before="$(composed_fingerprint)"
opening_before="$(opening_fingerprint)"
return_before="$(return_fingerprint)"
for sql in "$candidate_pay" "$candidate_batch" "$candidate_transfer"; do
 [[ "$(printf '%s\n' "$sql" | run_sql)" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
done
for sql in "$candidate_refund_a" "$candidate_refund_b" "$candidate_draw" "$candidate_other_deposit"; do
 [[ "$(printf '%s\n' "$sql" | run_sql)" =~ ^[1-9][0-9]*\|true$ ]]
done
[[ "$(printf '%s\n' "$candidate_reverse" | run_sql)" == "$candidate_batch_id|reversed|true" ]]
[[ "$(composed_fingerprint)" == "$composed_before" && "$(opening_fingerprint)" == "$opening_before" && "$(return_fingerprint)" == "$return_before" ]]
echo PR359_SUPPLIER_COMPANY_EARLY_PRELOCK_BATCH_TRANSFER_REPLAY_PASS

# Actual classified expense chain against a withdrawal on the other branch:
# first transaction rollback leaves funds available, commit rejects overspend.
expense_a="SELECT expense_id::text||'|'||transaction_id::text||'|'||replayed::text FROM public.powerhub_create_expense_classified_idempotent(10,100,1,NULL,390024,'other','PR359 composed expense',4,'PR359-COMPOSED-EXPENSE','35900000-0000-4000-8000-000000000013','non_operating');"
expense_draw="SELECT transaction_id::text||'|'||replayed::text FROM public.powerhub_add_account_movement_idempotent(10,101,1,390024,'withdrawal',3,'PR359 expense competing draw','PR359-EXPENSE-DRAW','35900000-0000-4000-8000-000000000014');"
expense_restore="SELECT transaction_id::text||'|'||replayed::text FROM public.powerhub_add_account_movement_idempotent(10,101,1,390024,'deposit',3,'PR359 expense restore','PR359-EXPENSE-RESTORE','35900000-0000-4000-8000-000000000015');"
expense_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.expenses e WHERE tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(o) ORDER BY o.operation_key) FROM public.powerhub_expense_offline_operation_results o WHERE tenant_id=10)
)::text);
SQL
}
before="$(revision)"
expense_before="$(expense_fingerprint)"
wait_pair "$(wrap_receive "$expense_a")" "$(wrap_receive "$expense_draw")" ROLLBACK tenant10
[[ "$(revision)" == "$before" && "$(expense_fingerprint)" == "$expense_before" ]]
composed_check 2 21
[[ "$(printf '%s\n' "$expense_restore" | run_sql)" =~ ^[1-9][0-9]*\|false$ ]]
composed_check 5 22
reject_expense_draw="DO \$reject\$ BEGIN BEGIN PERFORM * FROM public.powerhub_add_account_movement_idempotent(10,101,1,390024,'withdrawal',3,'PR359 rejected expense draw','PR359-EXPENSE-REJECT','35900000-0000-4000-8000-000000000016'); RAISE EXCEPTION 'unexpected expense overspend'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'INSUFFICIENT_ACCOUNT_BALANCE' THEN RAISE; END IF; END; END \$reject\$;"
wait_pair "$(wrap_receive "$expense_a")" "$reject_expense_draw" COMMIT tenant10
[[ "$(revision)" == "$before" ]]
composed_check 1 23
run_sql <<'SQL'
DO $verify$ BEGIN
 IF (SELECT count(*) FROM public.expenses e WHERE e.tenant_id=10 AND e.site_id=100 AND e.company_account_id=390024 AND e.amount=4 AND e.reference_no='PR359-COMPOSED-EXPENSE' AND e.expense_classification='non_operating')<>1
 OR (SELECT count(*) FROM public.powerhub_expense_offline_operation_results o
 JOIN public.expenses e ON e.id=o.expense_id AND e.tenant_id=o.tenant_id
 JOIN public.account_transactions t ON t.id=o.transaction_id AND t.tenant_id=o.tenant_id
 WHERE o.tenant_id=10 AND o.site_id=100 AND o.operation_key='35900000-0000-4000-8000-000000000013'
 AND t.account_id=390024 AND t.site_id=100 AND t.related_expense_id=e.id AND t.amount=e.amount AND t.transaction_type='withdrawal')<>1
 OR (SELECT count(*) FROM public.audit_logs a JOIN public.expenses e ON e.tenant_id=a.tenant_id AND e.id::text=a.entity_id WHERE a.tenant_id=10 AND a.site_id=100 AND a.entity_type='expense' AND a.action='create' AND e.reference_no='PR359-COMPOSED-EXPENSE' AND a.after_data->>'expenseClassification'='non_operating')<>1
 OR EXISTS(SELECT 1 FROM public.company_account_movement_operations WHERE tenant_id=10 AND operation_key='35900000-0000-4000-8000-000000000016')
 THEN RAISE EXCEPTION 'classified expense composed effects mismatch'; END IF;
END $verify$;
SQL
expense_before="$(expense_fingerprint)"
composed_before="$(composed_fingerprint)"
[[ "$(printf '%s\n' "$expense_a" | run_sql)" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
run_sql <<'SQL'
DO $reject$ BEGIN
 BEGIN
  PERFORM * FROM public.powerhub_create_expense_classified_idempotent(10,100,1,NULL,390024,'other','PR359 composed expense',4,'PR359-COMPOSED-EXPENSE','35900000-0000-4000-8000-000000000013','operating');
  RAISE EXCEPTION 'unexpected changed classification replay';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'IDEMPOTENCY_KEY_REUSED' THEN RAISE; END IF; END;
END $reject$;
SQL
[[ "$(expense_fingerprint)" == "$expense_before" && "$(composed_fingerprint)" == "$composed_before" ]]
echo PR359_COMPANY_CLASSIFIED_EXPENSE_PRELOCK_CONCURRENCY_REPLAY_PASS

# Committed replay does not reacquire the FK parent rows created by either
# writer. Hold those exact rows with FOR UPDATE (conflicts with KEY SHARE),
# rather than relying on elapsed time or an idle database.
run_fk_replay_check() {
 local held transfer_expected expense_expected actual
 transfer_expected="$(run_sql <<'SQL'
SELECT primary_transaction_id::text||'|'||counterpart_transaction_id::text||'|true'
FROM public.company_account_movement_operations
WHERE tenant_id=10 AND operation_key='35900000-0000-4000-8000-000000000012'
AND operation_type='transfer';
SQL
)"
 expense_expected="$(run_sql <<'SQL'
SELECT expense_id::text||'|'||transaction_id::text||'|true'
FROM public.powerhub_expense_offline_operation_results
WHERE tenant_id=10 AND operation_key='35900000-0000-4000-8000-000000000013';
SQL
)"
 [[ "$transfer_expected" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
 [[ "$expense_expected" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
 coproc FK_HOLDER { run_sql 2>"$tmp/fk-holder.err"; }
 a_pid="$FK_HOLDER_PID"
 local fk_in="${FK_HOLDER[1]}" fk_out="${FK_HOLDER[0]}"
 cat >&"$fk_in" <<'SQL'
BEGIN;
SET LOCAL statement_timeout='20s';
DO $hold$
DECLARE n bigint;
BEGIN
 PERFORM 1 FROM public.expenses e
 JOIN public.powerhub_expense_offline_operation_results o ON e.id=o.expense_id AND e.tenant_id=o.tenant_id
 WHERE o.tenant_id=10 AND o.operation_key='35900000-0000-4000-8000-000000000013'
 FOR UPDATE OF e;
 GET DIAGNOSTICS n=ROW_COUNT;
 IF n<>1 THEN RAISE EXCEPTION 'expense FK parent holder mismatch'; END IF;
 PERFORM 1 FROM public.account_transactions t
 WHERE t.tenant_id=10 AND t.id IN (
  SELECT transaction_id FROM public.powerhub_expense_offline_operation_results
  WHERE tenant_id=10 AND operation_key='35900000-0000-4000-8000-000000000013'
  UNION ALL
  SELECT u.id FROM public.company_account_movement_operations o
  CROSS JOIN LATERAL unnest(ARRAY[o.primary_transaction_id,o.counterpart_transaction_id]) u(id)
  WHERE o.tenant_id=10 AND o.operation_key='35900000-0000-4000-8000-000000000012'
 )
 ORDER BY t.id FOR UPDATE OF t;
 GET DIAGNOSTICS n=ROW_COUNT;
 IF n<>3 THEN RAISE EXCEPTION 'account transaction FK parent holder mismatch'; END IF;
END $hold$;
SELECT 'FK_PARENTS_HELD';
SQL
 if ! IFS= read -r -t 10 held <&"$fk_out" || [[ "$held" != FK_PARENTS_HELD ]]; then
  cat "$tmp/fk-holder.err" >&2
  return 1
 fi
 actual="$(printf '%s\n' "SET lock_timeout='1500ms';" 'SET ROLE service_role;' "$candidate_transfer" "$expense_a" | run_sql)"
 [[ "$actual" == "$transfer_expected"$'\n'"$expense_expected" ]]
 printf '%s\n' 'ROLLBACK;' '\q' >&"$fk_in"
 wait "$a_pid"
 a_pid=''
}
run_fk_replay_check
[[ "$(expense_fingerprint)" == "$expense_before" && "$(composed_fingerprint)" == "$composed_before" ]]
echo PR359_COMPANY_TRANSFER_OFFLINE_EXPENSE_FK_PARENT_REPLAY_PASS

# Different accounts still share the publication cursor. Hold a real expense
# on account B while supplier reversal replay waits at the common tenant key.
expense_b="SELECT expense_id::text||'|'||transaction_id::text||'|'||replayed::text FROM public.powerhub_create_expense_classified_idempotent(10,101,1,NULL,390025,'other','PR359 other account expense',2,'PR359-OTHER-EXPENSE','35900000-0000-4000-8000-000000000017','operating');"
before="$(revision)"
wait_pair "$(wrap_receive "$expense_b")" "$(wrap_receive "$candidate_reverse")" COMMIT tenant10
[[ "$(revision)" == "$before" ]]
composed_check 1 23
composed_check 4 5 390025
expense_before="$(expense_fingerprint)"
composed_before="$(composed_fingerprint)"
[[ "$(printf '%s\n' "$expense_b" | run_sql)" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
[[ "$(expense_fingerprint)" == "$expense_before" && "$(composed_fingerprint)" == "$composed_before" ]]
echo PR359_COMPANY_EXPENSE_SUPPLIER_REVERSAL_PRELOCK_REPLAY_PASS

# Real collection on branch 100 funds a withdrawal on 101. Invoice settlement
# and credit split must both roll back if collection rolls back.
collection_a="SELECT payment_id::text||'|'||replayed::text FROM public.powerhub_create_payment(10,100,1,390030,390031,'PR359-COLLECT-A',8,'cash',390024,NULL,NULL,'PR359-COLLECT-A',NULL,NULL,NULL,'35900000-0000-4000-8000-000000000018');"
collection_draw="SELECT transaction_id::text||'|'||replayed::text FROM public.powerhub_add_account_movement_idempotent(10,101,1,390024,'withdrawal',6,'PR359 collection funded draw','PR359-COLLECT-DRAW','35900000-0000-4000-8000-000000000019');"
reject_collection_draw="DO \$reject\$ BEGIN BEGIN PERFORM * FROM (${collection_draw%;}) r; RAISE EXCEPTION 'unexpected unfunded collection draw'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'INSUFFICIENT_ACCOUNT_BALANCE' THEN RAISE; END IF; END; END \$reject\$;"
collection_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(i) ORDER BY i.id) FROM public.invoices i WHERE i.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.payments p WHERE p.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(o) ORDER BY o.id) FROM public.offline_sync_operations o WHERE o.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(l) ORDER BY l.id) FROM public.invoice_lines l WHERE l.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.billing_adjustments a WHERE a.tenant_id=10)
)::text);
SQL
}
before="$(revision)"
collection_before="$(collection_fingerprint)"
composed_before="$(composed_fingerprint)"
wait_pair "$(wrap_receive "$collection_a")" "$reject_collection_draw" ROLLBACK tenant10
[[ "$(revision)" == "$before" && "$(collection_fingerprint)" == "$collection_before" && "$(composed_fingerprint)" == "$composed_before" ]]
composed_check 1 23
wait_pair "$(wrap_receive "$collection_a")" "$(wrap_receive "$collection_draw")" COMMIT tenant10
[[ "$(revision)" == "$before" ]]
composed_check 3 25
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.invoices WHERE id=390031 AND tenant_id=10 AND paid_amount=5 AND balance_due=0 AND status='paid')
 OR (SELECT count(*) FROM public.payments p JOIN public.account_transactions t ON t.related_payment_id=p.id AND t.tenant_id=p.tenant_id
 WHERE p.tenant_id=10 AND p.site_id=100 AND p.payment_no='PR359-COLLECT-A' AND p.amount=8 AND p.invoice_applied_amount=5 AND p.subscriber_credit_amount=3 AND p.payment_purpose='invoice_collection_with_credit'
 AND t.site_id=100 AND t.account_id=390024 AND t.transaction_type='collection' AND t.amount=8)<>1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l JOIN public.payments p ON p.id=l.payment_id AND p.tenant_id=l.tenant_id WHERE p.payment_no='PR359-COLLECT-A' AND l.tenant_id=10 AND l.site_id=100 AND l.subscriber_id=390030 AND l.balance_type='available_credit' AND l.direction='credit' AND l.amount=3)<>1
 OR (SELECT count(*) FROM public.offline_sync_operations o JOIN public.payments p ON p.id=o.entity_id AND p.tenant_id=o.tenant_id WHERE p.payment_no='PR359-COLLECT-A' AND o.tenant_id=10 AND o.site_id=100 AND o.operation_type='payment_create' AND o.client_operation_id=p.client_operation_id)<>1
 THEN RAISE EXCEPTION 'collection split/source mismatch'; END IF;
END $verify$;
SQL
collection_before="$(collection_fingerprint)"
composed_before="$(composed_fingerprint)"
[[ "$(printf '%s\n' "$collection_a" | run_sql)" =~ ^[1-9][0-9]*\|true$ ]]
[[ "$(collection_fingerprint)" == "$collection_before" && "$(composed_fingerprint)" == "$composed_before" ]]
echo PR359_COMPANY_COLLECTION_SPLIT_PRELOCK_CONCURRENCY_REPLAY_PASS

# Actual discounted collection applies the previously recorded available
# credit, with a distinct-account expense replay waiting at the tenant lock.
discount_a="SELECT payment_id::text||'|'||replayed::text FROM public.powerhub_create_payment_with_discount(10,100,1,390030,390032,'PR359-COLLECT-DISCOUNT',5,'cash',390024,NULL,NULL,'PR359-COLLECT-DISCOUNT',NULL,NULL,NULL,'35900000-0000-4000-8000-000000000020',2,'PR359 approved discount');"
wait_pair "$(wrap_receive "$discount_a")" "$(wrap_receive "$expense_b")" COMMIT tenant10
[[ "$(revision)" == "$before" ]]
composed_check 8 26
composed_check 4 5 390025
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.invoices WHERE id=390032 AND tenant_id=10 AND total_amount=8 AND discount_amount=2 AND credit_applied_amount=3 AND paid_amount=5 AND balance_due=0 AND status='paid')
 OR (SELECT count(*) FROM public.payments p JOIN public.account_transactions t ON t.related_payment_id=p.id AND t.tenant_id=p.tenant_id
 WHERE p.tenant_id=10 AND p.payment_no='PR359-COLLECT-DISCOUNT' AND p.amount=5 AND p.invoice_applied_amount=5 AND p.subscriber_credit_amount=0 AND p.payment_purpose='invoice_collection'
 AND t.site_id=100 AND t.account_id=390024 AND t.transaction_type='collection' AND t.amount=5)<>1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger WHERE tenant_id=10 AND site_id=100 AND subscriber_id=390030 AND direction='debit' AND entry_type='application' AND invoice_id=390032 AND amount=3)<>1
 OR (SELECT sum(CASE WHEN direction='credit' THEN amount ELSE -amount END) FROM public.subscriber_balance_ledger WHERE tenant_id=10 AND site_id=100 AND subscriber_id=390030 AND balance_type='available_credit') IS DISTINCT FROM 0::numeric
 OR (SELECT count(*) FROM public.billing_adjustments WHERE tenant_id=10 AND site_id=100 AND invoice_id=390032 AND adjustment_type='manual_collection_discount' AND amount=2 AND state='applied')<>1
 OR (SELECT count(*) FROM public.invoice_lines WHERE tenant_id=10 AND invoice_id=390032)<>2
 THEN RAISE EXCEPTION 'discounted collection/available credit mismatch'; END IF;
END $verify$;
SQL
collection_before="$(collection_fingerprint)"
composed_before="$(composed_fingerprint)"
[[ "$(printf '%s\n' "$discount_a" | run_sql)" =~ ^[1-9][0-9]*\|true$ ]]
run_sql <<'SQL'
DO $reject$ BEGIN
 BEGIN
  PERFORM * FROM public.powerhub_create_payment_with_discount(10,100,1,390030,390032,'PR359-COLLECT-DISCOUNT',5,'cash',390024,NULL,NULL,'PR359-COLLECT-DISCOUNT',NULL,NULL,NULL,'35900000-0000-4000-8000-000000000020',1,'PR359 approved discount');
  RAISE EXCEPTION 'unexpected changed discount replay';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'PAYMENT_OPERATION_SCOPE_CONFLICT' THEN RAISE; END IF; END;
END $reject$;
SQL
[[ "$(collection_fingerprint)" == "$collection_before" && "$(composed_fingerprint)" == "$composed_before" ]]
echo PR359_COMPANY_DISCOUNT_CREDIT_EXPENSE_PRELOCK_REPLAY_PASS

# Actual approval and rejection, composed with the current collection body.
# Start after all previous collection/credit assertions: balance 8, 26 entries.
run_sql <<'SQL'
INSERT INTO public.invoices(id,tenant_id,site_id,subscriber_id,invoice_no,created_by_user_id,status,total_amount,balance_due)
VALUES(390033,10,100,390030,'PR359-DOC-1',1,'issued',4,4),
      (390034,10,100,390030,'PR359-DOC-2',1,'issued',3,3),
      (390035,10,100,390030,'PR359-DOC-3',1,'issued',2,2);
INSERT INTO public.payment_documentation_requests(id,tenant_id,site_id,subscriber_id,invoice_id,destination_account_id,payment_amount,payment_method,reference_no,receipt_image_key,receipt_image_hash,created_at)
VALUES(390041,10,100,390030,390033,390024,4,'cash','PR359-DOC-1','test/receipt-1.png',repeat('a',64),now()-interval '2 days'),
      (390042,10,100,390030,390034,390024,3,'cash','PR359-DOC-2','test/receipt-2.png',repeat('b',64),now()-interval '2 days'),
      (390043,10,100,390030,390035,390024,2,'cash','PR359-DOC-3','test/receipt-3.png',repeat('c',64),now()-interval '2 days');
SQL
doc_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_agg(to_jsonb(r) ORDER BY r.id)::text)
FROM public.payment_documentation_requests r WHERE tenant_id=10;
SQL
}
doc_approve() {
 printf "SELECT payment_id::text||'|'||replayed::text FROM public.powerhub_approve_payment_documentation(10,100,1,%s);" "$1"
}
doc_reject() {
 printf "SELECT request_id FROM public.powerhub_reject_payment_documentation(10,100,1,%s,'PR359 rejected evidence');" "$1"
}
doc_a="$(doc_approve 390041)"
doc_b="$(doc_approve 390042)"
doc_c="$(doc_approve 390043)"
doc_draw="SELECT transaction_id FROM public.powerhub_add_account_movement_idempotent(10,101,1,390024,'withdrawal',9,'PR359 documentation draw','PR359-DOC-DRAW','35900000-0000-4000-8000-000000000021');"
reject_doc_draw="DO \$reject\$ BEGIN BEGIN PERFORM * FROM (${doc_draw%;}) r; RAISE EXCEPTION 'unexpected unfunded documentation draw'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'INSUFFICIENT_ACCOUNT_BALANCE' THEN RAISE; END IF; END; END \$reject\$;"
doc_before="$(doc_fingerprint)"
collection_before="$(collection_fingerprint)"
composed_before="$(composed_fingerprint)"
wait_pair "$(wrap_receive "$doc_a")" "$reject_doc_draw" ROLLBACK tenant10
[[ "$(doc_fingerprint)" == "$doc_before" && "$(collection_fingerprint)" == "$collection_before" && "$(composed_fingerprint)" == "$composed_before" ]]
composed_check 8 26
# Both approvals serialize at outer transaction entry, second replays.
wait_pair "$(wrap_receive "$doc_a")" "$doc_a" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|true$ ]]
composed_check 12 27
run_sql <<'SQL'
DO $verify$ BEGIN
 IF (SELECT count(*) FROM public.payment_documentation_requests r JOIN public.payments p ON p.id=r.payment_id AND p.tenant_id=r.tenant_id
 JOIN public.account_transactions t ON t.related_payment_id=p.id AND t.tenant_id=p.tenant_id
 JOIN public.invoices i ON i.id=r.invoice_id AND i.tenant_id=r.tenant_id
 WHERE r.id=390041 AND r.status='approved' AND r.reviewed_by_user_id=1 AND r.reviewed_at IS NOT NULL
 AND r.receipt_image_retention_until=r.created_at+interval '15 days'
 AND p.invoice_id=r.invoice_id AND p.subscriber_id=r.subscriber_id AND p.site_id=r.site_id AND p.amount=4
 AND p.receipt_image_key=r.receipt_image_key AND p.receipt_image_hash=r.receipt_image_hash
 AND t.account_id=r.destination_account_id AND t.site_id=100 AND t.amount=4 AND t.transaction_type='collection'
 AND i.paid_amount=4 AND i.balance_due=0 AND i.status='paid')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND user_id=1 AND entity_type='payment_documentation_request' AND entity_id='390041' AND action='approve')<>1
 THEN RAISE EXCEPTION 'documentation approval payment/receipt/audit mismatch'; END IF;
END $verify$;
SQL
doc_before="$(doc_fingerprint)"
collection_before="$(collection_fingerprint)"
composed_before="$(composed_fingerprint)"
[[ "$(printf '%s\n' "$doc_a" | run_sql)" =~ ^[1-9][0-9]*\|true$ ]]
[[ "$(doc_fingerprint)" == "$doc_before" && "$(collection_fingerprint)" == "$collection_before" && "$(composed_fingerprint)" == "$composed_before" ]]
echo PR359_DOCUMENTATION_APPROVAL_ROLLBACK_DUPLICATE_REPLAY_PASS

# Approval rolls back, rejection commits. Then reverse the winner on another request.
wait_pair "$(wrap_receive "$doc_b")" "$(wrap_receive "$(doc_reject 390042)")" ROLLBACK tenant10
[[ "$(collection_fingerprint)" == "$collection_before" ]]
composed_check 12 27
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.payment_documentation_requests WHERE id=390042 AND status='rejected' AND payment_id IS NULL AND rejection_reason='PR359 rejected evidence' AND receipt_image_retention_until=created_at+interval '15 days')
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND entity_type='payment_documentation_request' AND entity_id='390042' AND action='reject')<>1
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND entity_type='payment_documentation_request' AND entity_id='390042' AND action='approve')
 THEN RAISE EXCEPTION 'documentation rejection winner mismatch'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_approve_payment_documentation(10,100,1,390042);
  RAISE EXCEPTION 'unexpected approval of rejected documentation';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'PAYMENT_DOCUMENTATION_REJECTED' THEN RAISE; END IF; END;
END $verify$;
SQL
wait_pair "$(wrap_receive "$(doc_reject 390043)")" "$(wrap_receive "$doc_c")" ROLLBACK tenant10
composed_check 14 28
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.payment_documentation_requests r JOIN public.payments p ON p.id=r.payment_id AND p.tenant_id=r.tenant_id WHERE r.id=390043 AND r.status='approved' AND r.rejection_reason IS NULL AND p.amount=2 AND p.invoice_id=r.invoice_id)
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND entity_type='payment_documentation_request' AND entity_id='390043' AND action='reject')
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND entity_type='payment_documentation_request' AND entity_id='390043' AND action='approve')<>1
 THEN RAISE EXCEPTION 'documentation approval winner mismatch'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_reject_payment_documentation(10,100,1,390043,'cannot reject approved');
  RAISE EXCEPTION 'unexpected rejection of approved documentation';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'PAYMENT_DOCUMENTATION_ALREADY_APPROVED' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_approve_payment_documentation(20,100,1,390043);
  RAISE EXCEPTION 'unexpected cross-tenant documentation approval';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'PAYMENT_DOCUMENTATION_NOT_FOUND' THEN RAISE; END IF; END;
END $verify$;
SQL
doc_before="$(doc_fingerprint)"
collection_before="$(collection_fingerprint)"
composed_before="$(composed_fingerprint)"
[[ "$(printf '%s\n' "$(doc_reject 390042)" | run_sql)" == 390042 ]]
[[ "$(printf '%s\n' "$doc_c" | run_sql)" =~ ^[1-9][0-9]*\|true$ ]]
[[ "$(doc_fingerprint)" == "$doc_before" && "$(collection_fingerprint)" == "$collection_before" && "$(composed_fingerprint)" == "$composed_before" ]]
[[ "$(revision)" == "$before" ]]
echo PR359_DOCUMENTATION_APPROVAL_REJECTION_STATE_RACE_PASS

# Actual payroll approval/payment with an advance backed by a cash transaction.
advance_cash="SELECT transaction_id FROM public.powerhub_add_account_movement_idempotent(10,100,1,390024,'withdrawal',2,'PR359 advance disbursement fixture','EMP-ADV:PR359-390051','35900000-0000-4000-8000-000000000022');"
advance_tx="$(printf '%s\n' "$advance_cash" | run_sql)"
[[ "$advance_tx" =~ ^[1-9][0-9]*$ ]]
run_sql <<SQL
INSERT INTO public.users(id,name,platform_role) VALUES(390051,'PR359 payroll maker',NULL);
-- The inventory fixture has a platform administrator but no tenant membership.
-- Payroll approval explicitly requires active tenant membership even for that actor.
INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status,expires_at)
VALUES(10,1,'member',true,'active',NULL);
DO \$member\$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.users u JOIN public.tenant_members m ON m.user_id=u.id
 WHERE u.id=1 AND u.account_status='active' AND m.tenant_id=10 AND m.is_active
 AND m.membership_status='active' AND (m.expires_at IS NULL OR m.expires_at>statement_timestamp()))
 THEN RAISE EXCEPTION 'payroll approver fixture membership missing'; END IF;
END \$member\$;
INSERT INTO public.employee_adjustments(id,tenant_id,site_id,employee_id,adjustment_type,amount,remaining_amount,status,disbursement_account_id,disbursement_transaction_id,disbursed_at)
SELECT 390051,10,100,390051,'advance',2,2,'open',390024,id,occurred_at FROM public.account_transactions WHERE id=$advance_tx AND tenant_id=10 AND site_id=100;
INSERT INTO public.payroll_runs(id,tenant_id,site_id,period,status,total_gross,total_deductions,total_net,created_by_user_id)
VALUES(390051,10,100,to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM'),'draft',8,2,6,390051);
INSERT INTO public.payroll_items(id,payroll_run_id,employee_id,base_amount,advance_deduction,net_amount) VALUES(390051,390051,390051,8,2,6);
INSERT INTO public.payroll_adjustment_allocations(id,payroll_run_id,adjustment_id,amount) VALUES(390051,390051,390051,2);
SQL
composed_check 12 29
payroll_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id) FROM public.payroll_runs r WHERE r.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.employee_adjustments a WHERE a.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(p) ORDER BY p.id) FROM public.employee_adjustment_repayments p WHERE p.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.payroll_adjustment_allocations a),
 (SELECT jsonb_agg(to_jsonb(i) ORDER BY i.id) FROM public.payroll_items i),
 (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.expenses e WHERE e.tenant_id=10)
)::text);
SQL
}
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT public.powerhub_payroll_advance_allocations_valid(10,100,390051,(SELECT period FROM public.payroll_runs WHERE id=390051))
 THEN RAISE EXCEPTION 'valid backed advance fixture rejected'; END IF;
 BEGIN
  UPDATE public.employee_adjustments SET disbursed_at=disbursed_at-interval '2 days' WHERE id=390051;
  PERFORM * FROM public.powerhub_approve_payroll(10,100,1,390051);
  RAISE EXCEPTION 'unexpected invalid advance approval';
 EXCEPTION WHEN SQLSTATE '23514' THEN IF SQLERRM<>'PAYROLL_ADVANCE_DISBURSEMENT_OR_ALLOCATION_INVALID' THEN RAISE; END IF; END;
 BEGIN
  UPDATE public.tenant_members SET expires_at=now()-interval '1 day' WHERE tenant_id=10 AND user_id=1;
  IF NOT FOUND THEN RAISE EXCEPTION 'expired membership negative did not update a row'; END IF;
  PERFORM * FROM public.powerhub_approve_payroll(10,100,1,390051);
  RAISE EXCEPTION 'unexpected expired approver';
 EXCEPTION WHEN SQLSTATE '22023' THEN IF SQLERRM<>'PAYROLL_APPROVER_OUT_OF_TENANT' THEN RAISE; END IF; END;
END $verify$;
SQL
payroll_approve="SELECT payroll_run_id FROM public.powerhub_approve_payroll(10,100,1,390051);"
payroll_pay="SELECT payroll_run_id::text||'|'||expense_id::text||'|'||transaction_id::text FROM public.powerhub_pay_payroll(10,100,1,390051,390024);"
payroll_before="$(payroll_fingerprint)"
composed_before="$(composed_fingerprint)"
wait_pair "$(wrap_receive "$payroll_approve")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(payroll_fingerprint)" == "$payroll_before" && "$(composed_fingerprint)" == "$composed_before" ]]
wait_pair "$(wrap_receive "$payroll_approve")" "$payroll_approve" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" == 390051 ]]
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.payroll_runs WHERE id=390051 AND status='approved' AND approved_by_user_id=1)
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND entity_type='payroll_run' AND entity_id='390051' AND action='approve')<>1
 THEN RAISE EXCEPTION 'payroll approval replay mismatch'; END IF;
END $verify$;
SQL
echo PR359_PAYROLL_APPROVAL_ADVANCE_PROVENANCE_REPLAY_PASS
payroll_before="$(payroll_fingerprint)"
composed_before="$(composed_fingerprint)"
wait_pair "$(wrap_receive "$payroll_pay")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(payroll_fingerprint)" == "$payroll_before" && "$(composed_fingerprint)" == "$composed_before" ]]
composed_check 12 29
payroll_draw="SELECT transaction_id FROM public.powerhub_add_account_movement_idempotent(10,101,1,390024,'withdrawal',8,'PR359 competing payroll draw','PR359-PAYROLL-DRAW','35900000-0000-4000-8000-000000000023');"
reject_payroll_draw="DO \$reject\$ BEGIN BEGIN PERFORM * FROM (${payroll_draw%;}) r; RAISE EXCEPTION 'unexpected payroll competing draw'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'INSUFFICIENT_ACCOUNT_BALANCE' THEN RAISE; END IF; END; END \$reject\$;"
wait_pair "$(wrap_receive "$payroll_pay")" "$reject_payroll_draw" COMMIT tenant10
composed_check 6 30
run_sql <<'SQL'
DO $verify$ BEGIN
 IF (SELECT count(*) FROM public.payroll_runs r JOIN public.expenses e ON e.tenant_id=r.tenant_id AND e.site_id=r.site_id AND e.reference_no='PAYROLL-'||r.id::text
 JOIN public.account_transactions t ON t.tenant_id=e.tenant_id AND t.site_id=e.site_id AND t.related_expense_id=e.id
 WHERE r.id=390051 AND r.status='paid' AND r.total_gross=8 AND r.total_deductions=2 AND r.total_net=6 AND r.paid_from_account_id=390024 AND r.paid_at IS NOT NULL
 AND e.category='payroll' AND e.amount=6 AND e.company_account_id=390024
 AND t.transaction_type='withdrawal' AND t.account_id=390024 AND t.amount=6)<>1
 OR NOT EXISTS(SELECT 1 FROM public.employee_adjustments WHERE id=390051 AND remaining_amount=0 AND status='settled')
 OR (SELECT count(*) FROM public.employee_adjustment_repayments WHERE tenant_id=10 AND site_id=100 AND adjustment_id=390051 AND payroll_run_id=390051 AND repayment_method='payroll' AND amount=2 AND account_transaction_id IS NULL AND company_account_id IS NULL AND operation_key='PAYROLL-RECOVERY:390051:390051')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='payroll_run' AND entity_id='390051' AND action='pay')<>1
 THEN RAISE EXCEPTION 'payroll cash/advance/audit mismatch'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_pay_payroll(10,100,1,390051,390024);
  RAISE EXCEPTION 'unexpected duplicate payroll pay';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'PAYROLL_RUN_NOT_APPROVED' THEN RAISE; END IF; END;
END $verify$;
SQL
payroll_before="$(payroll_fingerprint)"
composed_before="$(composed_fingerprint)"
[[ "$(printf '%s\n' "$payroll_approve" | run_sql)" == 390051 ]]
[[ "$(payroll_fingerprint)" == "$payroll_before" && "$(composed_fingerprint)" == "$composed_before" ]]
[[ "$(revision)" == "$before" ]]
echo PR359_PAYROLL_PAYMENT_ADVANCE_RECOVERY_CONCURRENCY_PASS

# Full actual advance/draft/approve/pay/repay composition on branch 101.
# Existing shared account has balance 6 and 30 movements.
run_sql <<'SQL'
INSERT INTO public.employees(id,tenant_id,site_id,full_name,base_wage,employment_status)
VALUES(390052,10,101,'PR359 actual advance employee',4,'active');
INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status,expires_at)
VALUES(10,390051,'member',true,'active',NULL);
SQL
advance_issue="SELECT adjustment_id::text||'|'||account_transaction_id::text||'|'||replayed::text FROM public.powerhub_issue_employee_advance(10,101,1,390052,'employee_loan',4,2,390024,current_date,'PR359 actual employee loan','pr359-actual-advance-52');"
advance_draw="SELECT transaction_id FROM public.powerhub_add_account_movement_idempotent(10,100,1,390024,'withdrawal',3,'PR359 competing advance draw','PR359-ADV-DRAW','35900000-0000-4000-8000-000000000024');"
reject_advance_draw="DO \$reject\$ BEGIN BEGIN PERFORM * FROM (${advance_draw%;}) r; RAISE EXCEPTION 'unexpected advance competing withdrawal'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'INSUFFICIENT_ACCOUNT_BALANCE' THEN RAISE; END IF; END; END \$reject\$;"
payroll_before="$(payroll_fingerprint)"
composed_before="$(composed_fingerprint)"
wait_pair "$(wrap_receive "$advance_issue")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(payroll_fingerprint)" == "$payroll_before" && "$(composed_fingerprint)" == "$composed_before" ]]
composed_check 6 30
wait_pair "$(wrap_receive "$advance_issue")" "$reject_advance_draw" COMMIT tenant10
composed_check 2 31
advance_id="$(run_sql <<'SQL'
SELECT a.id FROM public.employee_adjustments a JOIN public.account_transactions t ON t.id=a.disbursement_transaction_id AND t.tenant_id=a.tenant_id
WHERE a.tenant_id=10 AND a.site_id=101 AND a.employee_id=390052 AND a.amount=4 AND a.remaining_amount=4 AND a.advance_kind='employee_loan' AND a.monthly_deduction=2
AND t.reference_no='EMP-ADV:pr359-actual-advance-52' AND t.site_id=101 AND t.account_id=390024 AND t.transaction_type='withdrawal' AND t.amount=4;
SQL
)"
[[ "$advance_id" =~ ^[1-9][0-9]*$ ]]
payroll_before="$(payroll_fingerprint)"
composed_before="$(composed_fingerprint)"
[[ "$(printf '%s\n' "$advance_issue" | run_sql)" =~ ^$advance_id\|[1-9][0-9]*\|true$ ]]
[[ "$(payroll_fingerprint)" == "$payroll_before" && "$(composed_fingerprint)" == "$composed_before" ]]
echo PR359_ACTUAL_ADVANCE_ISSUE_ROLLBACK_OVERSPEND_REPLAY_PASS

draft="SELECT payroll_run_id FROM public.powerhub_create_payroll_draft(10,101,390051,to_char(current_date,'YYYY-MM'),jsonb_build_array(jsonb_build_object('employee_id',390052,'extra_amount',0,'advance_deduction',0,'other_deduction',0)));"
repay3="SELECT repayment_id FROM public.powerhub_repay_employee_advance(10,101,1,$advance_id,390024,3,current_date,'PR359 excess reserve','PR359 reserved negative','pr359-advance-reserved-52');"
reject_reserved="DO \$reject\$ BEGIN BEGIN PERFORM * FROM (${repay3%;}) r; RAISE EXCEPTION 'unexpected repayment of reserved advance'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'ADVANCE_BALANCE_RESERVED' THEN RAISE; END IF; END; END \$reject\$;"
wait_pair "$(wrap_receive "$draft")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(payroll_fingerprint)" == "$payroll_before" && "$(composed_fingerprint)" == "$composed_before" ]]
wait_pair "$(wrap_receive "$draft")" "$reject_reserved" COMMIT tenant10
composed_check 2 31
draft_id="$(run_sql <<SQL
SELECT r.id FROM public.payroll_runs r JOIN public.payroll_items i ON i.payroll_run_id=r.id
JOIN public.payroll_adjustment_allocations a ON a.payroll_run_id=r.id
WHERE r.tenant_id=10 AND r.site_id=101 AND r.status='draft' AND r.total_gross=4 AND r.total_deductions=2 AND r.total_net=2
AND i.employee_id=390052 AND i.advance_deduction=2 AND a.adjustment_id=$advance_id AND a.amount=2;
SQL
)"
[[ "$draft_id" =~ ^[1-9][0-9]*$ ]]
echo PR359_ACTUAL_PAYROLL_DRAFT_RESERVED_ADVANCE_RACE_PASS

repay2="SELECT repayment_id::text||'|'||account_transaction_id::text||'|'||replayed::text FROM public.powerhub_repay_employee_advance(10,101,1,$advance_id,390024,2,current_date,'PR359 cash recovery','PR359 unreserved share','pr359-advance-cash-52');"
payroll_before="$(payroll_fingerprint)"
composed_before="$(composed_fingerprint)"
wait_pair "$(wrap_receive "$repay2")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(payroll_fingerprint)" == "$payroll_before" && "$(composed_fingerprint)" == "$composed_before" ]]
wait_pair "$(wrap_receive "$repay2")" "$repay2" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
composed_check 4 32
run_sql <<SQL
SELECT payroll_run_id FROM public.powerhub_approve_payroll(10,101,1,$draft_id);
SQL
actual_pay="SELECT payroll_run_id FROM public.powerhub_pay_payroll(10,101,1,$draft_id,390024);"
wait_pair "$(wrap_receive "$actual_pay")" "$repay2" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
composed_check 2 33
run_sql <<SQL
DO \$verify\$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.employee_adjustments WHERE id=$advance_id AND tenant_id=10 AND site_id=101 AND remaining_amount=0 AND status='settled')
 OR (SELECT count(*) FROM public.employee_adjustment_repayments WHERE adjustment_id=$advance_id AND tenant_id=10 AND site_id=101)<>2
 OR (SELECT sum(amount) FROM public.employee_adjustment_repayments WHERE adjustment_id=$advance_id AND tenant_id=10 AND site_id=101) IS DISTINCT FROM 4::numeric
 OR (SELECT count(*) FROM public.employee_adjustment_repayments r JOIN public.account_transactions t ON t.id=r.account_transaction_id AND t.tenant_id=r.tenant_id
 WHERE r.adjustment_id=$advance_id AND r.repayment_method='cash' AND r.amount=2 AND r.site_id=101 AND t.site_id=101 AND t.account_id=390024 AND t.transaction_type='deposit' AND t.amount=2)<>1
 OR (SELECT count(*) FROM public.employee_adjustment_repayments WHERE adjustment_id=$advance_id AND repayment_method='payroll' AND payroll_run_id=$draft_id AND amount=2 AND account_transaction_id IS NULL)<>1
 OR (SELECT count(*) FROM public.payroll_runs r JOIN public.expenses e ON e.tenant_id=r.tenant_id AND e.site_id=r.site_id AND e.reference_no='PAYROLL-'||r.id::text
 JOIN public.account_transactions t ON t.related_expense_id=e.id AND t.tenant_id=e.tenant_id AND t.site_id=e.site_id
 WHERE r.id=$draft_id AND r.status='paid' AND r.total_net=2 AND r.approved_by_user_id=1 AND e.amount=2 AND t.amount=2 AND t.account_id=390024 AND t.transaction_type='withdrawal')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=101 AND entity_type='employee_advance' AND entity_id='$advance_id' AND action IN('disburse','repay'))<>2
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=101 AND entity_type='payroll_run' AND entity_id='$draft_id' AND action IN('create','approve','pay'))<>3
 THEN RAISE EXCEPTION 'actual loan/payroll mixed recovery mismatch'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_repay_employee_advance(10,101,1,$advance_id,390024,1,current_date,NULL,NULL,'pr359-extra-repay-52');
  RAISE EXCEPTION 'unexpected settled advance repayment';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'ADVANCE_OUT_OF_SCOPE' THEN RAISE; END IF; END;
END \$verify\$;
SQL
payroll_before="$(payroll_fingerprint)"
composed_before="$(composed_fingerprint)"
[[ "$(printf '%s\n' "$repay2" | run_sql)" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
[[ "$(payroll_fingerprint)" == "$payroll_before" && "$(composed_fingerprint)" == "$composed_before" ]]
[[ "$(revision)" == "$before" ]]
echo PR359_ACTUAL_ADVANCE_CASH_AND_PAYROLL_RECOVERY_REPLAY_PASS

# Actual account creation, opening-balance and phone settings vs cash movements.
settings_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.company_accounts a WHERE a.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.company_account_sites a WHERE a.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(t) ORDER BY t.id) FROM public.account_transactions t WHERE t.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(c) ORDER BY c.site_id,c.entity_type,c.cursor) FROM public.powerhub_sync_changes c WHERE c.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.audit_logs a WHERE a.tenant_id=10)
)::text);
SQL
}
create_settings="SELECT account_id FROM public.powerhub_create_company_account(10,100,1,'PR359 settings account','cash','0591111111',5,'#64748b',ARRAY[100::bigint,101::bigint]);"
settings_before="$(settings_fingerprint)"
wait_pair "$(wrap_receive "$create_settings")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(settings_fingerprint)" == "$settings_before" ]]
settings_id="$(printf '%s\n' "$create_settings" | run_sql)"
[[ "$settings_id" =~ ^[1-9][0-9]*$ ]]
composed_check 5 0 "$settings_id"
opening="SELECT account_id FROM public.powerhub_update_company_account_opening_balance(10,100,1,$settings_id,8);"
settings_draw="SELECT transaction_id FROM public.powerhub_add_account_movement_idempotent(10,101,1,$settings_id,'withdrawal',6,'PR359 opening funded draw','PR359-SETTINGS-DRAW','35900000-0000-4000-8000-000000000025');"
reject_settings_draw="DO \$reject\$ BEGIN BEGIN PERFORM * FROM (${settings_draw%;}) r; RAISE EXCEPTION 'unexpected opening funded withdrawal after rollback'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'INSUFFICIENT_ACCOUNT_BALANCE' THEN RAISE; END IF; END; END \$reject\$;"
settings_before="$(settings_fingerprint)"
wait_pair "$(wrap_receive "$opening")" "$reject_settings_draw" ROLLBACK tenant10
[[ "$(settings_fingerprint)" == "$settings_before" ]]
composed_check 5 0 "$settings_id"
wait_pair "$(wrap_receive "$opening")" "$(wrap_receive "$settings_draw")" COMMIT tenant10
composed_check 2 1 "$settings_id"
settings_before="$(settings_fingerprint)"
run_sql <<SQL
DO \$verify\$ BEGIN
 BEGIN
  PERFORM * FROM public.powerhub_update_company_account_opening_balance(10,100,1,$settings_id,9);
  RAISE EXCEPTION 'unexpected opening balance update after movement';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OPENING_BALANCE_HAS_MOVEMENTS' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(settings_fingerprint)" == "$settings_before" ]]
echo PR359_ACTUAL_ACCOUNT_CREATE_OPENING_CASH_RACE_PASS
phone_local="SELECT account_id FROM public.powerhub_update_company_account_phone(10,100,1,$settings_id,'0592222222');"
phone_intl="SELECT account_id FROM public.powerhub_update_company_account_phone(10,101,1,$settings_id,'+970592222222');"
wait_pair "$(wrap_receive "$phone_local")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(settings_fingerprint)" == "$settings_before" ]]
wait_pair "$(wrap_receive "$phone_local")" "$(wrap_receive "$phone_intl")" COMMIT tenant10
composed_check 2 1 "$settings_id"
run_sql <<SQL
DO \$verify\$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.company_accounts WHERE id=$settings_id AND tenant_id=10 AND phone_number='+970592222222' AND opening_balance=8)
 OR (SELECT count(*) FROM public.company_account_sites WHERE tenant_id=10 AND account_id=$settings_id AND site_id IN(100,101))<>2
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND entity_type='company_account' AND entity_id='$settings_id' AND action='create')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND entity_type='company_account' AND entity_id='$settings_id' AND action='update_opening_balance')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND entity_type='company_account' AND entity_id='$settings_id' AND action='update_phone')<>2
 THEN RAISE EXCEPTION 'account settings audit/projection mismatch'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_update_company_account_phone(10,100,1,$settings_id,'bad');
  RAISE EXCEPTION 'unexpected invalid phone acceptance';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'INVALID_ACCOUNT_PHONE' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_update_company_account_phone(20,200,1,$settings_id,'0593333333');
  RAISE EXCEPTION 'unexpected cross-tenant phone update';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'ACCOUNT_NOT_FOUND' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(revision)" == "$before" ]]
echo PR359_ACTUAL_ACCOUNT_PHONE_CORRECTED_CONCURRENCY_PASS

# Actual security deposit: receipt 6, settle oldest invoice 2, refund 4.
# Use the fresh settings account (balance 2, one transaction).
run_sql <<'SQL'
INSERT INTO public.subscribers(id,tenant_id,site_id) VALUES(390061,10,100),(390062,10,100);
INSERT INTO public.invoices(id,tenant_id,site_id,subscriber_id,invoice_no,created_by_user_id,status,total_amount,balance_due)
VALUES(390061,10,100,390061,'PR359-DEPOSIT-INVOICE',1,'issued',2,2);
SQL
receipt="SELECT payment_id::text||'|'||replayed::text FROM public.powerhub_record_security_deposit_receipt(10,100,1,390061,'PR359-DEPOSIT-RECEIPT',6,$settings_id,'cash','PR359 deposit receipt','35900000-0000-4000-8000-000000000026');"
refund="SELECT payment_id::text||'|'||replayed::text||'|'||applied_to_invoices::text||'|'||refunded_amount::text FROM public.powerhub_refund_subscriber_security_deposit(10,100,1,390061,6,'PR359-DEPOSIT-REFUND',$settings_id,'cash','PR359 deposit refund','35900000-0000-4000-8000-000000000027',false);"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
wait_pair "$(wrap_receive "$receipt")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
wait_pair "$(wrap_receive "$receipt")" "$receipt" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|true$ ]]
composed_check 8 2 "$settings_id"
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.payments p JOIN public.account_transactions t ON t.related_payment_id=p.id AND t.tenant_id=p.tenant_id
 JOIN public.subscriber_balance_ledger l ON l.payment_id=p.id AND l.tenant_id=p.tenant_id
 WHERE p.tenant_id=10 AND p.site_id=100 AND p.subscriber_id=390061 AND p.payment_no='PR359-DEPOSIT-RECEIPT'
 AND p.payment_purpose='security_deposit' AND p.amount=6 AND p.invoice_applied_amount=0 AND p.subscriber_credit_amount=0
 AND t.site_id=100 AND t.account_id=$settings_id AND t.transaction_type='deposit' AND t.amount=6
 AND l.site_id=100 AND l.subscriber_id=390061 AND l.balance_type='security_deposit' AND l.entry_type='receipt' AND l.direction='credit' AND l.amount=6)<>1
 OR NOT EXISTS(SELECT 1 FROM public.invoices WHERE id=390061 AND balance_due=2)
 THEN RAISE EXCEPTION 'deposit receipt liability/source mismatch'; END IF;
END \$verify\$;
SQL
echo PR359_ACTUAL_SECURITY_DEPOSIT_RECEIPT_ROLLBACK_REPLAY_PASS
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
wait_pair "$(wrap_receive "$refund")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
composed_check 8 2 "$settings_id"
wait_pair "$(wrap_receive "$refund")" "$refund" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|true\|2(\.0+)?\|4(\.0+)?$ ]]
composed_check 4 3 "$settings_id"
run_sql <<SQL
DO \$verify\$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.invoices WHERE id=390061 AND tenant_id=10 AND status='paid' AND credit_applied_amount=2 AND paid_amount=0 AND balance_due=0)
 OR (SELECT coalesce(sum(CASE WHEN direction='credit' THEN amount ELSE -amount END),0) FROM public.subscriber_balance_ledger WHERE tenant_id=10 AND site_id=100 AND subscriber_id=390061 AND balance_type='security_deposit')<>0
 OR (SELECT count(*) FROM public.payments p JOIN public.account_transactions t ON t.related_payment_id=p.id AND t.tenant_id=p.tenant_id
 WHERE p.tenant_id=10 AND p.site_id=100 AND p.subscriber_id=390061 AND p.payment_no='PR359-DEPOSIT-REFUND' AND p.payment_purpose='security_deposit_refund' AND p.amount=4
 AND t.site_id=100 AND t.account_id=$settings_id AND t.transaction_type='withdrawal' AND t.amount=4)<>1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l JOIN public.subscriber_balance_ledger r ON r.id=l.source_ledger_id
 WHERE l.tenant_id=10 AND l.site_id=100 AND l.subscriber_id=390061 AND l.balance_type='security_deposit' AND l.direction='debit' AND r.entry_type='receipt'
 AND r.tenant_id=l.tenant_id AND r.site_id=l.site_id AND r.subscriber_id=l.subscriber_id AND ((l.entry_type='application' AND l.amount=2 AND l.invoice_id=390061) OR (l.entry_type='refund' AND l.amount=4)))<>2
 THEN RAISE EXCEPTION 'deposit settlement/refund source mismatch'; END IF;
END \$verify\$;
SQL
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
[[ "$(printf '%s\n' "$refund" | run_sql)" =~ ^[1-9][0-9]*\|true\|2(\.0+)?\|4(\.0+)?$ ]]
[[ "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
echo PR359_ACTUAL_SECURITY_DEPOSIT_SETTLEMENT_REFUND_REPLAY_PASS

# Real collection without invoice creates available credit. Real outer helper
# must apply oldest-first with no cash movement and preserve replay/rollback.
credit_cash="SELECT payment_id FROM public.powerhub_create_payment(10,100,1,390062,NULL,'PR359-OPEN-CREDIT',5,'cash',$settings_id,NULL,NULL,'PR359 open credit',NULL,NULL,NULL,'35900000-0000-4000-8000-000000000028');"
[[ "$(printf '%s\n' "$credit_cash" | run_sql)" =~ ^[1-9][0-9]*$ ]]
composed_check 9 4 "$settings_id"
run_sql <<'SQL'
INSERT INTO public.invoices(id,tenant_id,site_id,subscriber_id,invoice_no,created_by_user_id,issue_date,status,total_amount,balance_due)
VALUES(390062,10,100,390062,'PR359-OPEN-OLD',1,now()-interval '1 day','issued',3,3),
      (390063,10,100,390062,'PR359-OPEN-NEW',1,now(),'issued',4,4);
SQL
apply_open="SELECT public.powerhub_apply_subscriber_credit_to_open_invoices(10,100,390062,1);"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
wait_pair "$(wrap_receive "$apply_open")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
wait_pair "$(wrap_receive "$apply_open")" "$apply_open" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^0(\.0+)?$ ]]
composed_check 9 4 "$settings_id"
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.invoices WHERE id=390062 AND status='paid' AND credit_applied_amount=3 AND balance_due=0)
 OR NOT EXISTS(SELECT 1 FROM public.invoices WHERE id=390063 AND status='partially_paid' AND credit_applied_amount=2 AND balance_due=2)
 OR (SELECT coalesce(sum(CASE WHEN direction='credit' THEN amount ELSE -amount END),0) FROM public.subscriber_balance_ledger WHERE tenant_id=10 AND site_id=100 AND subscriber_id=390062 AND balance_type='available_credit')<>0
 THEN RAISE EXCEPTION 'oldest-first available credit mismatch'; END IF;
END $verify$;
SQL
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
[[ "$(printf '%s\n' "$apply_open" | run_sql)" =~ ^0(\.0+)?$ ]]
[[ "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
[[ "$(revision)" == "$before" ]]
echo PR359_ACTUAL_OPEN_INVOICE_CREDIT_OLDEST_FIRST_REPLAY_PASS

# Attach the real AFTER INSERT credit trigger only after earlier standalone
# allocation tests; otherwise their synthetic invoice setup changes semantics.
run_sql <<'SQL'
CREATE TRIGGER powerhub_apply_subscriber_credit_after_invoice_insert
AFTER INSERT ON public.invoices FOR EACH ROW EXECUTE FUNCTION public.powerhub_apply_subscriber_credit_after_invoice_insert();
INSERT INTO public.subscribers(id,tenant_id,site_id) VALUES(390064,10,100);
INSERT INTO public.meter_readings(id,tenant_id,subscriber_id,status,previous_reading_value,reading_value,consumption_kwh)
VALUES(390064,10,390064,'approved',100,107,7);
INSERT INTO public.tariffs(id,tenant_id,site_id,is_active,price_per_kwh,fixed_fee,tax_rate)
VALUES(390064,10,100,true,1,0,0);
SQL
issue_credit="SELECT payment_id FROM public.powerhub_create_payment(10,100,1,390064,NULL,'PR359-ISSUER-CREDIT',5,'cash',$settings_id,NULL,NULL,'PR359 issuer credit',NULL,NULL,NULL,'35900000-0000-4000-8000-000000000029');"
[[ "$(printf '%s\n' "$issue_credit" | run_sql)" =~ ^[1-9][0-9]*$ ]]
composed_check 14 5 "$settings_id"
issue_invoice="SELECT invoice_id::text||'|'||invoice_no||'|'||replayed::text FROM public.powerhub_issue_invoice_from_reading(10,100,1,390064,390064,to_char(current_date,'YYYY-MM'),current_date+interval '7 days',0,'35900000-0000-4000-8000-000000000030');"
issuer_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.invoice_year) FROM public.powerhub_invoice_sequences s),
 (SELECT jsonb_agg(to_jsonb(i) ORDER BY i.id) FROM public.invoices i WHERE i.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.id) FROM public.subscribers s WHERE s.tenant_id=10)
)::text);
SQL
}
issuer_before="$(issuer_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
wait_pair "$(wrap_receive "$issue_invoice")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
wait_pair "$(wrap_receive "$issue_invoice")" "$issue_invoice" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|INV-[0-9]{4}-[0-9]{8}\|true$ ]]
composed_check 14 5 "$settings_id"
run_sql <<'SQL'
DO $verify$ BEGIN
 IF (SELECT count(*) FROM public.invoices i WHERE i.tenant_id=10 AND i.site_id=100 AND i.subscriber_id=390064 AND i.reading_id=390064 AND i.tariff_id=390064 AND i.total_amount=7 AND i.credit_applied_amount=5 AND i.paid_amount=0 AND i.balance_due=2 AND i.status='partially_paid')<>1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l JOIN public.invoices i ON i.id=l.invoice_id AND i.tenant_id=l.tenant_id
 WHERE i.reading_id=390064 AND l.site_id=100 AND l.subscriber_id=390064 AND l.balance_type='available_credit' AND l.entry_type='application' AND l.direction='debit' AND l.amount=5)<>1
 OR (SELECT coalesce(sum(CASE WHEN direction='credit' THEN amount ELSE -amount END),0) FROM public.subscriber_balance_ledger WHERE tenant_id=10 AND site_id=100 AND subscriber_id=390064 AND balance_type='available_credit')<>0
 OR (SELECT count(*) FROM public.invoice_lines l JOIN public.invoices i ON i.id=l.invoice_id AND i.tenant_id=l.tenant_id WHERE i.reading_id=390064 AND ((l.line_type='energy' AND l.amount=7) OR (l.line_type='fixed_fee' AND l.amount=0) OR (l.line_type='tax' AND l.amount=0) OR (l.line_type='other' AND l.amount=-5)))<>4
 OR (SELECT count(*) FROM public.audit_logs a JOIN public.invoices i ON i.id::text=a.entity_id AND i.tenant_id=a.tenant_id WHERE i.reading_id=390064 AND a.site_id=100 AND a.entity_type='invoice' AND a.action IN('issue','subscriber_credit_applied'))<>2
 OR (SELECT count(*) FROM public.offline_sync_operations o JOIN public.invoices i ON i.id=o.entity_id AND i.tenant_id=o.tenant_id WHERE i.reading_id=390064 AND o.site_id=100 AND o.operation_type='invoice_issue' AND o.entity_type='invoice' AND o.client_operation_id='35900000-0000-4000-8000-000000000030')<>1
 OR (SELECT next_sequence FROM public.powerhub_invoice_sequences WHERE invoice_year=extract(year from current_date)::integer) IS DISTINCT FROM 2::bigint
 THEN RAISE EXCEPTION 'actual invoice issue / trigger credit / sequence mismatch'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_issue_invoice_from_reading(20,200,1,390064,390064,to_char(current_date,'YYYY-MM'),current_date+interval '7 days',0,'35900000-0000-4000-8000-000000000030');
  RAISE EXCEPTION 'unexpected cross-tenant invoice replay';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'INVOICE_OPERATION_SCOPE_CONFLICT' THEN RAISE; END IF; END;
END $verify$;
SQL
issuer_before="$(issuer_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
[[ "$(printf '%s\n' "$issue_invoice" | run_sql)" =~ ^[1-9][0-9]*\|INV-[0-9]{4}-[0-9]{8}\|true$ ]]
[[ "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
[[ "$(revision)" == "$before" ]]
echo PR359_ACTUAL_INVOICE_ISSUE_CREDIT_TRIGGER_ROLLBACK_REPLAY_PASS

# Actual offline-number claim + actual invoice issuer + actual credit trigger.
# Grant allocation is synthetic; its high-water mark is set as a reserved range
# would have done. Exercise the real claim under the issuer's transaction-local
# GUC contract, not the still-uncomposed reading/mobile wrapper.
run_sql <<'SQL'
INSERT INTO public.subscribers(id,tenant_id,site_id) VALUES(390065,10,100),(390066,10,100);
INSERT INTO public.meter_readings(id,tenant_id,subscriber_id,status,previous_reading_value,reading_value,consumption_kwh)
VALUES(390065,10,390065,'approved',50,56,6),(390066,10,390066,'approved',70,73,3);
UPDATE public.powerhub_invoice_sequences SET next_sequence=900003 WHERE invoice_year=extract(year from current_date)::integer;
INSERT INTO public.powerhub_offline_number_grants(id,tenant_id,site_id,user_id,device_id,number_kind,partition_key,reserved_values,expires_at)
VALUES('35900000-0000-4000-8000-000000000031',10,100,1,'35900000-0000-4000-8000-000000000032','invoice',to_char(current_date,'YYYY'),ARRAY[900001::bigint,900002::bigint],clock_timestamp()+interval '2 hours');
SQL
offline_credit="SELECT payment_id FROM public.powerhub_create_payment(10,100,1,390065,NULL,'PR359-OFFLINE-CREDIT',4,'cash',$settings_id,NULL,NULL,'PR359 offline credit',NULL,NULL,NULL,'35900000-0000-4000-8000-000000000033');"
[[ "$(printf '%s\n' "$offline_credit" | run_sql)" =~ ^[1-9][0-9]*$ ]]
composed_check 18 6 "$settings_id"
claim_year="$(printf '%s\n' "SELECT to_char(current_date,'YYYY');" | run_sql)"
[[ "$claim_year" =~ ^[0-9]{4}$ ]]
offline_op="35900000-0000-4000-8000-000000000034"
claim_set="SET LOCAL powerhub.offline_invoice_claim = '{\"grantId\":\"35900000-0000-4000-8000-000000000031\",\"deviceId\":\"35900000-0000-4000-8000-000000000032\",\"numberValue\":\"900001\",\"partitionKey\":\"$claim_year\",\"clientOperationId\":\"$offline_op\"}';"
offline_issue="SELECT invoice_id::text||'|'||invoice_no||'|'||replayed::text FROM public.powerhub_issue_invoice_from_reading(10,100,1,390065,390064,to_char(current_date,'YYYY-MM'),current_date+interval '7 days',0,'$offline_op');"
offline_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(g) ORDER BY g.id) FROM public.powerhub_offline_number_grants g),
 (SELECT jsonb_agg(to_jsonb(c) ORDER BY c.id) FROM public.powerhub_offline_number_claims c)
)::text);
SQL
}
offline_before="$(offline_fingerprint)"
issuer_before="$(issuer_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
wait_pair "$claim_set $(wrap_receive "$offline_issue")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(offline_fingerprint)" == "$offline_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
wait_pair "$claim_set $(wrap_receive "$offline_issue")" "$claim_set $offline_issue" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|INV-$claim_year-00900001\|true$ ]]
composed_check 18 6 "$settings_id"
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.invoices i WHERE i.tenant_id=10 AND i.site_id=100 AND i.subscriber_id=390065 AND i.reading_id=390065 AND i.invoice_no='INV-$claim_year-00900001' AND i.client_operation_id='$offline_op' AND i.total_amount=6 AND i.credit_applied_amount=4 AND i.balance_due=2 AND i.status='partially_paid')<>1
 OR (SELECT count(*) FROM public.powerhub_offline_number_claims c WHERE c.grant_id='35900000-0000-4000-8000-000000000031' AND c.device_id='35900000-0000-4000-8000-000000000032' AND c.tenant_id=10 AND c.site_id=100 AND c.user_id=1 AND c.number_kind='invoice' AND c.entity_type='invoice' AND c.partition_key='$claim_year' AND c.number_value=900001 AND c.client_operation_id='$offline_op')<>1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l JOIN public.invoices i ON i.id=l.invoice_id AND i.tenant_id=l.tenant_id WHERE i.reading_id=390065 AND l.balance_type='available_credit' AND l.entry_type='application' AND l.direction='debit' AND l.amount=4)<>1
 OR (SELECT next_sequence FROM public.powerhub_invoice_sequences WHERE invoice_year=$claim_year) IS DISTINCT FROM 900003::bigint
 THEN RAISE EXCEPTION 'offline claim/invoice/credit/sequence mismatch'; END IF;
END \$verify\$;
SQL
offline_before="$(offline_fingerprint)"
issuer_before="$(issuer_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
# A fresh operation cannot issue another invoice with an already claimed number.
# A wrong device cannot use the other reserved number. Both must be atomic.
run_sql <<SQL
DO \$verify\$ BEGIN
 BEGIN
  PERFORM set_config('powerhub.offline_invoice_claim',jsonb_build_object('grantId','35900000-0000-4000-8000-000000000031','deviceId','35900000-0000-4000-8000-000000000032','numberValue','900001','partitionKey','$claim_year','clientOperationId','35900000-0000-4000-8000-000000000035')::text,true);
  PERFORM * FROM public.powerhub_issue_invoice_from_reading(10,100,1,390066,390064,to_char(current_date,'YYYY-MM'),current_date+interval '7 days',0,'35900000-0000-4000-8000-000000000035');
  RAISE EXCEPTION 'unexpected reuse of claimed invoice number';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_ALREADY_CLAIMED' THEN RAISE; END IF; END;
 BEGIN
  PERFORM set_config('powerhub.offline_invoice_claim',jsonb_build_object('grantId','35900000-0000-4000-8000-000000000031','deviceId','35900000-0000-4000-8000-000000000036','numberValue','900002','partitionKey','$claim_year','clientOperationId','35900000-0000-4000-8000-000000000037')::text,true);
  PERFORM * FROM public.powerhub_issue_invoice_from_reading(10,100,1,390066,390064,to_char(current_date,'YYYY-MM'),current_date+interval '7 days',0,'35900000-0000-4000-8000-000000000037');
  RAISE EXCEPTION 'unexpected wrong-device invoice claim';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_GRANT_INVALID_OR_EXPIRED' THEN RAISE; END IF; END;
 PERFORM set_config('powerhub.offline_invoice_claim','',true);
END \$verify\$;
SQL
[[ "$(offline_fingerprint)" == "$offline_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
# The original operation can replay without another claim or cash mutation.
[[ "$(printf '%s\n' 'BEGIN;' "$claim_set" "$offline_issue" 'COMMIT;' | run_sql)" =~ ^[1-9][0-9]*\|INV-$claim_year-00900001\|true$ ]]
[[ "$(offline_fingerprint)" == "$offline_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
[[ "$(revision)" == "$before" ]]
echo PR359_ACTUAL_OFFLINE_INVOICE_CLAIM_CREDIT_ROLLBACK_REPLAY_PASS

# Real reading creation with opening baseline on the same day and exact
# tenant publication lock; the review transition below is fixture setup.
run_sql <<'SQL'
INSERT INTO public.subscribers(id,tenant_id,site_id) VALUES(390067,10,100);
INSERT INTO public.meter_readings(id,tenant_id,subscriber_id,status,reading_value,consumption_kwh,is_opening_baseline,reading_at)
VALUES(390067,10,390067,'approved',100,0,true,date_trunc('day',now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC');
SQL
reading_op="35900000-0000-4000-8000-000000000038"
reading_args="10,100,1,390067,'$reading_op',date_trunc('day',now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC' + interval '1 hour',109,'manual',NULL,NULL,'PR359 actual reading',false,false,false"
create_reading="SELECT reading_id::text||'|'||consumption_kwh::text||'|'||status||'|'||replayed::text FROM public.powerhub_create_reading($reading_args);"
reading_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id) FROM public.meter_readings r WHERE r.tenant_id=10),
 (SELECT jsonb_agg(to_jsonb(n) ORDER BY n.id) FROM public.notification_messages n WHERE n.tenant_id=10)
)::text);
SQL
}
reading_before="$(reading_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
wait_pair "$(wrap_receive "$create_reading")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(reading_fingerprint)" == "$reading_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
wait_pair "$(wrap_receive "$create_reading")" "$create_reading" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|9(\.0+)?\|pending_review\|true$ ]]
reading_id="$(run_sql <<SQL
SELECT id FROM public.meter_readings WHERE tenant_id=10 AND subscriber_id=390067 AND client_operation_id='$reading_op'
AND status='pending_review' AND previous_reading_value=100 AND reading_value=109 AND consumption_kwh=9 AND version_no=1;
SQL
)"
[[ "$reading_id" =~ ^[1-9][0-9]*$ ]]
reading_before="$(reading_fingerprint)"
settings_before="$(settings_fingerprint)"
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='meter_reading' AND entity_id='$reading_id' AND action='create')<>1
 THEN RAISE EXCEPTION 'reading audit mismatch'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_create_reading(10,100,1,390067,'35900000-0000-4000-8000-000000000039',date_trunc('day',now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC' + interval '2 hours',110,'manual',NULL,NULL,NULL,false,false,false);
  RAISE EXCEPTION 'unexpected duplicate day reading';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SAME_DAY_READING_EXISTS' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_reading(20,200,1,390067,'$reading_op',now(),109,'manual',NULL,NULL,NULL,false,false,false);
  RAISE EXCEPTION 'unexpected cross-tenant reading replay';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_OUT_OF_SCOPE_OR_INACTIVE' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(reading_fingerprint)" == "$reading_before" && "$(settings_fingerprint)" == "$settings_before" ]]
echo PR359_ACTUAL_READING_BASELINE_ROLLBACK_REPLAY_PASS

# Approved-without-invoice is the documented legacy recovery branch.
# The actual mobile approval function and notification producer are not loaded.
run_sql <<SQL
UPDATE public.meter_readings SET status='approved',reviewed_by_user_id=1,reviewed_at=now(),version_no=2 WHERE id=$reading_id;
SQL
wrapper_credit="SELECT payment_id FROM public.powerhub_create_payment(10,100,1,390067,NULL,'PR359-WRAPPER-CREDIT',3,'cash',$settings_id,NULL,NULL,'PR359 wrapper credit',NULL,NULL,NULL,'35900000-0000-4000-8000-000000000040');"
[[ "$(printf '%s\n' "$wrapper_credit" | run_sql)" =~ ^[1-9][0-9]*$ ]]
composed_check 21 7 "$settings_id"
actual_wrapper="SELECT reading_id::text||'|'||invoice_id::text||'|'||invoice_no||'|'||already_processed::text FROM public.powerhub_create_reading_and_issue_invoice_with_offline_number($reading_args,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),'35900000-0000-4000-8000-000000000031','35900000-0000-4000-8000-000000000032','900002','$claim_year');"
reading_before="$(reading_fingerprint)"
offline_before="$(offline_fingerprint)"
issuer_before="$(issuer_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
wait_pair "$(wrap_receive "$actual_wrapper")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(reading_fingerprint)" == "$reading_before" && "$(offline_fingerprint)" == "$offline_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
wait_pair "$(wrap_receive "$actual_wrapper")" "$actual_wrapper" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^$reading_id\|[1-9][0-9]*\|INV-$claim_year-00900002\|true$ ]]
composed_check 21 7 "$settings_id"
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.invoices i WHERE i.tenant_id=10 AND i.site_id=100 AND i.subscriber_id=390067 AND i.reading_id=$reading_id AND i.invoice_no='INV-$claim_year-00900002' AND i.total_amount=9 AND i.credit_applied_amount=3 AND i.balance_due=6 AND i.status='partially_paid')<>1
 OR (SELECT count(*) FROM public.powerhub_offline_number_claims WHERE tenant_id=10 AND site_id=100 AND number_value=900002 AND client_operation_id='$reading_op' AND grant_id='35900000-0000-4000-8000-000000000031')<>1
 OR (SELECT count(*) FROM public.meter_readings WHERE tenant_id=10 AND subscriber_id=390067 AND client_operation_id='$reading_op' AND status='approved' AND version_no=2)<>1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l JOIN public.invoices i ON i.id=l.invoice_id AND i.tenant_id=l.tenant_id WHERE i.reading_id=$reading_id AND l.balance_type='available_credit' AND l.entry_type='application' AND l.amount=3)<>1
 OR (SELECT next_sequence FROM public.powerhub_invoice_sequences WHERE invoice_year=$claim_year) IS DISTINCT FROM 900003::bigint
 THEN RAISE EXCEPTION 'actual atomic offline recovery mismatch'; END IF;
END \$verify\$;
SQL
reading_before="$(reading_fingerprint)"
offline_before="$(offline_fingerprint)"
issuer_before="$(issuer_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
[[ "$(printf '%s\n' "$actual_wrapper" | run_sql)" =~ ^$reading_id\|[1-9][0-9]*\|INV-$claim_year-00900002\|true$ ]]
[[ "$(reading_fingerprint)" == "$reading_before" && "$(offline_fingerprint)" == "$offline_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
# Check GUC cleanup in the same transaction after a successful actual wrapper.
run_sql <<SQL
DO \$verify\$ BEGIN
 PERFORM * FROM public.powerhub_create_reading_and_issue_invoice_with_offline_number($reading_args,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),'35900000-0000-4000-8000-000000000031','35900000-0000-4000-8000-000000000032','900002','$claim_year');
 IF coalesce(current_setting('powerhub.offline_invoice_claim',true),'')<>'' THEN RAISE EXCEPTION 'offline wrapper claim GUC leaked'; END IF;
END \$verify\$;
SQL
[[ "$(reading_fingerprint)" == "$reading_before" && "$(offline_fingerprint)" == "$offline_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
[[ "$(revision)" == "$before" ]]
echo PR359_ACTUAL_ATOMIC_OFFLINE_APPROVED_RECOVERY_ROLLBACK_REPLAY_PASS

# Characterize the actual existing-invoice shortcut before testing a narrow
# disposable claim-binding candidate. A mismatched replay must not silently
# acknowledge a different reserved number, grant or device.
run_sql <<SQL
DO \$verify\$ DECLARE
 v record;
 r record;
BEGIN
 FOR v IN SELECT * FROM (VALUES
 ('35900000-0000-4000-8000-000000000031'::uuid,'35900000-0000-4000-8000-000000000036'::uuid,'900002'),
 ('35900000-0000-4000-8000-000000000036'::uuid,'35900000-0000-4000-8000-000000000032'::uuid,'900002'),
 ('35900000-0000-4000-8000-000000000031'::uuid,'35900000-0000-4000-8000-000000000032'::uuid,'900001')
 ) AS variants(grant_id,device_id,number_value) LOOP
  BEGIN
   PERFORM * FROM public.powerhub_claim_offline_number(v.grant_id,10,100,1,v.device_id,'invoice','$claim_year',v.number_value,'$reading_op','invoice');
   RAISE EXCEPTION 'direct claim unexpectedly accepted changed binding';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
   IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF;
  END;
  SELECT * INTO r FROM public.powerhub_create_reading_and_issue_invoice_with_offline_number($reading_args,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),v.grant_id,v.device_id,v.number_value,'$claim_year');
  IF r.reading_id IS DISTINCT FROM $reading_id::bigint OR r.invoice_no IS DISTINCT FROM 'INV-$claim_year-00900002' OR r.already_processed IS DISTINCT FROM true
   THEN RAISE EXCEPTION 'existing shortcut characterization changed'; END IF;
 END LOOP;
 SELECT * INTO r FROM public.powerhub_create_reading_and_issue_invoice_with_offline_number(10,100,1,390067,'$reading_op',date_trunc('day',now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC' + interval '1 hour',110,'manual',NULL,NULL,'PR359 changed replay payload',false,false,false,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),'35900000-0000-4000-8000-000000000031','35900000-0000-4000-8000-000000000032','900002','$claim_year');
 IF r.reading_id IS DISTINCT FROM $reading_id::bigint OR r.invoice_no IS DISTINCT FROM 'INV-$claim_year-00900002' OR r.already_processed IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'reading payload replay characterization changed'; END IF;
 IF coalesce(current_setting('powerhub.offline_invoice_claim',true),'')<>'' THEN RAISE EXCEPTION 'claim GUC leaked after replay'; END IF;
END \$verify\$;
SQL
[[ "$(reading_fingerprint)" == "$reading_before" && "$(offline_fingerprint)" == "$offline_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
echo PR359_ACTUAL_OFFLINE_WRAPPER_CHANGED_CLAIM_AND_PAYLOAD_REPLAY_GAP_REPRODUCED

# This is an isolated candidate, not a release migration. Check the committed
# claim and the invoice returned by the delegated transaction without claiming
# any new number. Existing exact claims remain replayable after grant expiry.
run_sql <<'SQL'
DO $patch$
DECLARE
 sig regprocedure := 'public.powerhub_create_reading_and_issue_invoice_with_offline_number(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,boolean,timestamptz,text,uuid,uuid,text,text)'::regprocedure;
 original text;
 anchor text := '  return query select v_result.reading_id,v_result.consumption_kwh,v_result.reading_status,';
 candidate text := $guard$
  if v_result.invoice_id is null
     or v_result.invoice_no is distinct from format('INV-%s-%s',p_offline_partition_key,lpad(p_offline_number_value,8,'0'))
     or not exists (
       select 1 from public.powerhub_offline_number_claims c
       where c.user_id=p_user_id and c.tenant_id=p_tenant_id and c.site_id=p_site_id
         and c.client_operation_id=p_client_operation_id::text and c.entity_type='invoice'
         and c.number_kind='invoice' and c.grant_id=p_offline_grant_id
         and c.device_id=p_offline_device_id and c.partition_key=p_offline_partition_key
         and c.number_value=p_offline_number_value::bigint
     ) then
    raise exception 'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' using errcode='P0001';
  end if;
$guard$;
BEGIN
 original := pg_get_functiondef(sig);
 IF (length(original)-length(replace(original,anchor,'')))/length(anchor)<>1 THEN
  RAISE EXCEPTION 'offline wrapper candidate anchor mismatch';
 END IF;
 EXECUTE replace(original,anchor,candidate||anchor);
END $patch$;
SQL

run_sql <<SQL
DO \$verify\$ DECLARE
 v record;
 r record;
 old_expiry timestamptz;
BEGIN
 FOR v IN SELECT * FROM (VALUES
 ('35900000-0000-4000-8000-000000000031'::uuid,'35900000-0000-4000-8000-000000000036'::uuid,'900002'),
 ('35900000-0000-4000-8000-000000000036'::uuid,'35900000-0000-4000-8000-000000000032'::uuid,'900002'),
 ('35900000-0000-4000-8000-000000000031'::uuid,'35900000-0000-4000-8000-000000000032'::uuid,'900001')
 ) AS variants(grant_id,device_id,number_value) LOOP
  BEGIN
   PERFORM * FROM public.powerhub_create_reading_and_issue_invoice_with_offline_number($reading_args,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),v.grant_id,v.device_id,v.number_value,'$claim_year');
   RAISE EXCEPTION 'candidate unexpectedly accepted changed binding';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
   IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF;
  END;
 END LOOP;
 SELECT expires_at INTO STRICT old_expiry FROM public.powerhub_offline_number_grants WHERE id='35900000-0000-4000-8000-000000000031';
 UPDATE public.powerhub_offline_number_grants SET expires_at=clock_timestamp()-interval '1 second' WHERE id='35900000-0000-4000-8000-000000000031';
 SELECT * INTO r FROM public.powerhub_create_reading_and_issue_invoice_with_offline_number($reading_args,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),'35900000-0000-4000-8000-000000000031','35900000-0000-4000-8000-000000000032','900002','$claim_year');
 IF r.reading_id IS DISTINCT FROM $reading_id::bigint OR r.invoice_no IS DISTINCT FROM 'INV-$claim_year-00900002' OR r.already_processed IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'candidate rejected exact replay after expiry'; END IF;
 UPDATE public.powerhub_offline_number_grants SET expires_at=old_expiry WHERE id='35900000-0000-4000-8000-000000000031';
 IF coalesce(current_setting('powerhub.offline_invoice_claim',true),'')<>'' THEN RAISE EXCEPTION 'claim GUC leaked after candidate replay'; END IF;
END \$verify\$;
SQL
[[ "$(reading_fingerprint)" == "$reading_before" && "$(offline_fingerprint)" == "$offline_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
[[ "$(revision)" == "$before" ]]
echo PR359_OFFLINE_WRAPPER_CLAIM_BINDING_CANDIDATE_REPLAY_PASS

# Narrow stored-reading comparison on top of the tested claim-binding guard.
# Do not compare transient object-storage keys (HTTP retries upload a new key).
# Notes/flags, mutable reading corrections, and due-date policy require a
# persisted original-request contract; this is NOT full payload acceptance.
run_sql <<'SQL'
DO $patch$
DECLARE
 sig regprocedure := 'public.powerhub_create_reading_and_issue_invoice_with_offline_number(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,boolean,timestamptz,text,uuid,uuid,text,text)'::regprocedure;
 original text;
 anchor text := '  return query select v_result.reading_id,v_result.consumption_kwh,v_result.reading_status,';
 candidate text := $guard$
  if v_result.replayed and not exists (
    select 1 from public.meter_readings r
    where r.id=v_result.reading_id and r.tenant_id=p_tenant_id
      and r.subscriber_id=p_subscriber_id and r.client_operation_id=p_client_operation_id::text
      and r.reading_value is not distinct from p_reading_value
      and r.reading_at is not distinct from p_reading_at
      and r.capture_method is not distinct from p_capture_method
      and r.image_hash is not distinct from nullif(p_image_hash,'')
  ) then
    raise exception 'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' using errcode='P0001';
  end if;
$guard$;
BEGIN
 original := pg_get_functiondef(sig);
 IF (length(original)-length(replace(original,anchor,'')))/length(anchor)<>1 THEN
  RAISE EXCEPTION 'offline wrapper stored-reading candidate anchor mismatch';
 END IF;
 EXECUTE replace(original,anchor,candidate||anchor);
END $patch$;
SQL
run_sql <<SQL
DO \$verify\$ DECLARE
 v record; r record; original_at timestamptz;
BEGIN
 SELECT reading_at INTO STRICT original_at FROM public.meter_readings WHERE id=$reading_id;
 FOR v IN SELECT * FROM (VALUES
   (110::numeric,original_at,'manual'::text,NULL::text),
   (109::numeric,original_at+interval '1 second','manual',NULL),
   (109::numeric,original_at,'ocr',NULL),
   (109::numeric,original_at,'manual','different-image-hash')
 ) AS variants(value,reading_at,capture_method,image_hash) LOOP
  BEGIN
   PERFORM * FROM public.powerhub_create_reading_and_issue_invoice_with_offline_number(10,100,1,390067,'$reading_op',v.reading_at,v.value,v.capture_method,NULL,v.image_hash,'PR359 actual reading',false,false,false,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),'35900000-0000-4000-8000-000000000031','35900000-0000-4000-8000-000000000032','900002','$claim_year');
   RAISE EXCEPTION 'stored reading candidate accepted changed replay';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
   IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF;
  END;
 END LOOP;
 SELECT * INTO r FROM public.powerhub_create_reading_and_issue_invoice_with_offline_number($reading_args,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),'35900000-0000-4000-8000-000000000031','35900000-0000-4000-8000-000000000032','900002','$claim_year');
 IF r.reading_id IS DISTINCT FROM $reading_id::bigint OR r.invoice_no IS DISTINCT FROM 'INV-$claim_year-00900002' OR r.already_processed IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'stored reading candidate rejected exact replay'; END IF;
 IF coalesce(current_setting('powerhub.offline_invoice_claim',true),'')<>'' THEN RAISE EXCEPTION 'claim GUC leaked after stored reading replay'; END IF;
END \$verify\$;
SQL
[[ "$(reading_fingerprint)" == "$reading_before" && "$(offline_fingerprint)" == "$offline_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
echo PR359_OFFLINE_STORED_READING_REPLAY_CANDIDATE_PASS
echo PR359_OFFLINE_FULL_PAYLOAD_REPLAY_APPROVED=FALSE

# Real mobile approval + real invoice issuer + credit trigger + real SMS and
# WhatsApp producers (details mode, no public links or delivery side effects).
run_sql <<'SQL'
INSERT INTO public.subscribers(id,tenant_id,site_id,full_name,subscriber_no,phone,whatsapp_number)
 VALUES(390068,10,100,'PR359 mobile','390068','0590000068','0590000068');
INSERT INTO public.meter_readings(id,tenant_id,subscriber_id,status,previous_reading_value,reading_value,consumption_kwh,version_no)
 VALUES(390068,10,390068,'pending_review',100,108,8,1);
INSERT INTO public.platform_settings(setting_key,is_enabled,value) VALUES('invoice_delivery_channels',true,'{"smsEnabled":true,"whatsappEnabled":true}');
INSERT INTO public.tenant_messaging_configurations(tenant_id,channel,is_active,auto_send_after_approval) VALUES(10,'sms',true,true),(10,'whatsapp',true,true);
INSERT INTO public.powerhub_message_templates(id,tenant_id,channel,event_type,body,is_active)
 VALUES(390068,10,'sms','invoice_issued','{{total_amount}}|{{balance_due}}|{{total_balance}}',true);
INSERT INTO public.powerhub_message_automations(id,tenant_id,site_id,template_id,event_type,send_type,schedule_type,enabled)
 VALUES(390068,10,100,390068,'invoice_issued','automatic','none',true);
INSERT INTO public.tenant_invoice_message_templates(id,tenant_id,channel,event_type,body,is_active)
 VALUES(390068,10,'whatsapp','invoice_issued','{{total_amount}}|{{balance_due}}|{{total_balance}}',true);
SQL
mobile_credit="SELECT payment_id FROM public.powerhub_create_payment(10,100,1,390068,NULL,'PR359-MOBILE-CREDIT',3,'cash',$settings_id,NULL,NULL,'PR359 mobile credit',NULL,NULL,NULL,'35900000-0000-4000-8000-000000000041');"
[[ "$(printf '%s\n' "$mobile_credit" | run_sql)" =~ ^[1-9][0-9]*$ ]]
composed_check 24 8 "$settings_id"
mobile_approve="SELECT invoice_id::text||'|'||invoice_no||'|'||already_processed::text FROM public.powerhub_approve_and_issue_mobile_reading(10,100,1,390068,1,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),0);"
reading_before="$(reading_fingerprint)"
issuer_before="$(issuer_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
offline_before="$(offline_fingerprint)"
run_sql <<'SQL'
DO $verify$ BEGIN
 BEGIN
  PERFORM * FROM public.powerhub_approve_and_issue_mobile_reading(10,100,1,390068,2,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),0);
  RAISE EXCEPTION 'unexpected mobile stale version acceptance';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'READING_VERSION_CONFLICT' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_approve_and_issue_mobile_reading(20,200,1,390068,1,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),0);
  RAISE EXCEPTION 'unexpected cross-tenant mobile approval';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'READING_OUT_OF_SCOPE' THEN RAISE; END IF; END;
 BEGIN
  INSERT INTO public.financial_settlements(tenant_id,site_id,period_start,period_end,status)
   VALUES(10,100,now()-interval '1 hour',now()+interval '1 hour','locked');
  PERFORM * FROM public.powerhub_approve_and_issue_mobile_reading(10,100,1,390068,1,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),0);
  RAISE EXCEPTION 'unexpected locked period mobile approval';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'FINANCIAL_PERIOD_LOCKED' THEN RAISE; END IF; END;
 BEGIN
  UPDATE public.tariffs SET is_active=false WHERE tenant_id=10 AND site_id=100;
  PERFORM * FROM public.powerhub_approve_and_issue_mobile_reading(10,100,1,390068,1,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),0);
  RAISE EXCEPTION 'unexpected mobile approval without tariff';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'TARIFF_NOT_FOUND' THEN RAISE; END IF; END;
END $verify$;
SQL
[[ "$(reading_fingerprint)" == "$reading_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" && "$(offline_fingerprint)" == "$offline_before" ]]
wait_pair "$(wrap_receive "$mobile_approve")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(reading_fingerprint)" == "$reading_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" && "$(offline_fingerprint)" == "$offline_before" ]]
wait_pair "$(wrap_receive "$mobile_approve")" "$mobile_approve" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|INV-[0-9]{4}-[0-9]{8}\|true$ ]]
composed_check 24 8 "$settings_id"
run_sql <<'SQL'
DO $verify$ DECLARE iid bigint; sid bigint; BEGIN
 SELECT id INTO STRICT iid FROM public.invoices WHERE tenant_id=10 AND site_id=100 AND reading_id=390068
 AND total_amount=8 AND credit_applied_amount=3 AND balance_due=5 AND status='partially_paid';
 IF NOT EXISTS(SELECT 1 FROM public.meter_readings WHERE id=390068 AND status='approved' AND version_no=2 AND reviewed_by_user_id=1 AND reviewed_at IS NOT NULL)
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND entity_type='meter_reading' AND entity_id='390068' AND action='approve')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND entity_type='invoice' AND entity_id=iid::text AND action='issue')<>1
 OR (SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND invoice_id=iid AND event_type='invoice_issued')<>2
 OR (SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND invoice_id=iid AND channel='sms' AND status='pending'
  AND operation_key=format('invoice:%s:invoice_issued',iid) AND payload->>'renderedText'='8.0|5.0|5.0')<>1
 OR (SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND invoice_id=iid AND channel='whatsapp' AND status='pending'
  AND payload->>'renderedText'='8.0|8.0|5.0')<>1
 THEN RAISE EXCEPTION 'mobile invoice/credit/notification characterization mismatch'; END IF;
 SELECT id INTO STRICT sid FROM public.notification_messages WHERE tenant_id=10 AND invoice_id=iid AND channel='sms';
 IF public.powerhub_enqueue_invoice_sms(10,100,iid) IS DISTINCT FROM sid
 OR public.powerhub_enqueue_invoice_sms(20,200,iid) IS NOT NULL
 THEN RAISE EXCEPTION 'actual SMS replay or scope mismatch'; END IF;
END $verify$;
SQL
reading_before="$(reading_fingerprint)"
issuer_before="$(issuer_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
offline_before="$(offline_fingerprint)"
[[ "$(printf '%s\n' "$mobile_approve" | run_sql)" =~ ^[1-9][0-9]*\|INV-[0-9]{4}-[0-9]{8}\|true$ ]]
[[ "$(reading_fingerprint)" == "$reading_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" && "$(offline_fingerprint)" == "$offline_before" ]]
[[ "$(revision)" == "$before" ]]
echo PR359_ACTUAL_MOBILE_APPROVAL_NOTIFICATION_ROLLBACK_REPLAY_PASS
echo PR359_ACTUAL_WHATSAPP_CREDIT_BALANCE_RENDERING_GAP_REPRODUCED

# Preserve the reproduced gap, then test a narrow display-only candidate.
run_sql <<'SQL'
DO $patch$
DECLARE
 sig regprocedure := 'public.powerhub_approve_and_issue_mobile_reading(bigint,bigint,bigint,bigint,integer,timestamptz,text,numeric)'::regprocedure;
 original text;
 old_balance text := $old$v_rendered := replace(v_rendered, '{{balance_due}}', public.powerhub_format_message_amount(p_tenant_id, p_site_id, v_total_amount));$old$;
 new_balance text := $new$v_rendered := replace(v_rendered, '{{balance_due}}', public.powerhub_format_message_amount(p_tenant_id, p_site_id, (select i.balance_due from public.invoices i where i.tenant_id=p_tenant_id and i.site_id=p_site_id and i.id=v_invoice_id)));$new$;
 old_fallback text := $old$v_invoice_no,p_billing_period,v_total_amount,to_char(p_due_date at time zone 'Asia/Gaza','DD/MM/YYYY'));$old$;
 new_fallback text := $new$v_invoice_no,p_billing_period,public.powerhub_format_message_amount(p_tenant_id,p_site_id,v_total_amount),to_char(p_due_date at time zone 'Asia/Gaza','DD/MM/YYYY'));$new$;
BEGIN
 original := pg_get_functiondef(sig);
 IF (length(original)-length(replace(original,old_balance,'')))/length(old_balance)<>1
 OR (length(original)-length(replace(original,old_fallback,'')))/length(old_fallback)<>1 THEN
  RAISE EXCEPTION 'mobile WhatsApp display candidate anchor mismatch';
 END IF;
 EXECUTE replace(replace(original,old_balance,new_balance),old_fallback,new_fallback);
END $patch$;
INSERT INTO public.subscribers(id,tenant_id,site_id,full_name,subscriber_no,phone,whatsapp_number)
 VALUES(390069,10,100,'PR359 corrected mobile','390069','0590000069','0590000069');
INSERT INTO public.meter_readings(id,tenant_id,subscriber_id,status,previous_reading_value,reading_value,consumption_kwh,version_no)
 VALUES(390069,10,390069,'pending_review',100,107,7,1);
SQL
corrected_credit="SELECT payment_id FROM public.powerhub_create_payment(10,100,1,390069,NULL,'PR359-MOBILE-CORRECTED-CREDIT',2,'cash',$settings_id,NULL,NULL,'PR359 corrected mobile credit',NULL,NULL,NULL,'35900000-0000-4000-8000-000000000042');"
[[ "$(printf '%s\n' "$corrected_credit" | run_sql)" =~ ^[1-9][0-9]*$ ]]
composed_check 26 9 "$settings_id"
corrected_mobile="SELECT invoice_id::text||'|'||invoice_no||'|'||already_processed::text FROM public.powerhub_approve_and_issue_mobile_reading(10,100,1,390069,1,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),0);"
reading_before="$(reading_fingerprint)"
issuer_before="$(issuer_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
wait_pair "$(wrap_receive "$corrected_mobile")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(reading_fingerprint)" == "$reading_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
wait_pair "$(wrap_receive "$corrected_mobile")" "$corrected_mobile" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|INV-[0-9]{4}-[0-9]{8}\|true$ ]]
composed_check 26 9 "$settings_id"
run_sql <<'SQL'
DO $verify$ DECLARE iid bigint; BEGIN
 SELECT id INTO STRICT iid FROM public.invoices WHERE tenant_id=10 AND site_id=100 AND reading_id=390069
 AND total_amount=7 AND credit_applied_amount=2 AND balance_due=5 AND status='partially_paid';
 IF (SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND invoice_id=iid
 AND event_type='invoice_issued' AND channel IN('sms','whatsapp') AND payload->>'renderedText'='7.0|5.0|5.0')<>2
 OR (SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND invoice_id=iid)<>2
 THEN RAISE EXCEPTION 'corrected mobile notification balance mismatch'; END IF;
END $verify$;
SQL
reading_before="$(reading_fingerprint)"
issuer_before="$(issuer_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
[[ "$(printf '%s\n' "$corrected_mobile" | run_sql)" =~ ^[1-9][0-9]*\|INV-[0-9]{4}-[0-9]{8}\|true$ ]]
[[ "$(reading_fingerprint)" == "$reading_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
echo PR359_MOBILE_WHATSAPP_CREDIT_BALANCE_DISPLAY_CANDIDATE_PASS

# Real allocation -> fresh platform reading -> actual mobile approval ->
# actual issuer/claim/credit -> actual SMS/WhatsApp -> exact replay.
# Unlike the prior approved-reading recovery, there is no manual approval
# transition or manufactured grant in this scenario.
fresh_device="35900000-0000-4000-8000-000000000043"
fresh_request="35900000-0000-4000-8000-000000000044"
fresh_op="35900000-0000-4000-8000-000000000046"
fresh_next="$(printf '%s\n' "SELECT next_sequence FROM public.powerhub_invoice_sequences WHERE invoice_year=$claim_year;" | run_sql)"
[[ "$fresh_next" =~ ^[1-9][0-9]*$ ]]
fresh_second="$((fresh_next+1))"
fresh_high="$((fresh_next+2))"
reserve_invoice="SELECT grant_id::text||'|'||array_to_string(reserved_values,',') FROM public.powerhub_reserve_offline_number_grant(10,100,1,'$fresh_device','$fresh_request','invoice','$claim_year',2,120);"
issuer_before="$(issuer_fingerprint)"
offline_before="$(offline_fingerprint)"
settings_before="$(settings_fingerprint)"
wait_pair "$(wrap_receive "$reserve_invoice")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(issuer_fingerprint)" == "$issuer_before" && "$(offline_fingerprint)" == "$offline_before" && "$(settings_fingerprint)" == "$settings_before" ]]
wait_pair "$(wrap_receive "$reserve_invoice")" "$reserve_invoice" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[0-9a-f-]{36}\|$fresh_next,$fresh_second$ ]]
fresh_grant="$(cut -d'|' -f1 "$tmp/b.out")"
[[ "$fresh_grant" =~ ^[0-9a-f-]{36}$ ]]
issuer_before="$(issuer_fingerprint)"
offline_before="$(offline_fingerprint)"
[[ "$(printf '%s\n' "$reserve_invoice" | run_sql)" == "$fresh_grant|$fresh_next,$fresh_second" ]]
# A different request restores the still-usable scope grant without allocating.
[[ "$(printf '%s\n' "SELECT grant_id::text||'|'||array_to_string(reserved_values,',') FROM public.powerhub_reserve_offline_number_grant(10,100,1,'$fresh_device','35900000-0000-4000-8000-000000000045','invoice','$claim_year',2,120);" | run_sql)" == "$fresh_grant|$fresh_next,$fresh_second" ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT next_sequence FROM public.powerhub_invoice_sequences WHERE invoice_year=$claim_year) IS DISTINCT FROM $fresh_high::bigint
 OR (SELECT count(*) FROM public.powerhub_offline_number_grants WHERE id='$fresh_grant' AND request_id='$fresh_request' AND tenant_id=10 AND site_id=100 AND user_id=1 AND device_id='$fresh_device' AND reserved_values=ARRAY[$fresh_next::bigint,$fresh_second::bigint])<>1
 THEN RAISE EXCEPTION 'actual reservation high-water/scope mismatch'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_reserve_offline_number_grant(10,100,1,'$fresh_device','$fresh_request','invoice','$claim_year',3,120);
  RAISE EXCEPTION 'unexpected changed reservation count acceptance';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_REQUEST_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(issuer_fingerprint)" == "$issuer_before" && "$(offline_fingerprint)" == "$offline_before" ]]
echo PR359_ACTUAL_OFFLINE_RESERVATION_ROLLBACK_RESTORE_REPLAY_PASS
run_sql <<'SQL'
INSERT INTO public.subscribers(id,tenant_id,site_id,full_name,subscriber_no,phone,whatsapp_number)
 VALUES(390070,10,100,'PR359 fresh offline','390070','0590000070','0590000070');
INSERT INTO public.meter_readings(id,tenant_id,subscriber_id,status,reading_value,consumption_kwh,is_opening_baseline,reading_at)
 VALUES(390070,10,390070,'approved',100,0,true,date_trunc('day',now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC');
SQL
fresh_credit="SELECT payment_id FROM public.powerhub_create_payment(10,100,1,390070,NULL,'PR359-FRESH-OFFLINE-CREDIT',1,'cash',$settings_id,NULL,NULL,'PR359 fresh offline credit',NULL,NULL,NULL,'35900000-0000-4000-8000-000000000047');"
[[ "$(printf '%s\n' "$fresh_credit" | run_sql)" =~ ^[1-9][0-9]*$ ]]
composed_check 27 10 "$settings_id"
fresh_args="10,100,1,390070,'$fresh_op',date_trunc('day',now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC' + interval '1 hour',106,'manual',NULL,NULL,'PR359 fresh offline reading',false,false,false"
fresh_invoice_no="$(printf 'INV-%s-%08d' "$claim_year" "$fresh_next")"
fresh_wrapper="SELECT reading_id::text||'|'||invoice_id::text||'|'||invoice_no||'|'||already_processed::text FROM public.powerhub_create_reading_and_issue_invoice_with_offline_number($fresh_args,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),'$fresh_grant','$fresh_device','$fresh_next','$claim_year');"
reading_before="$(reading_fingerprint)"
issuer_before="$(issuer_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
offline_before="$(offline_fingerprint)"
wait_pair "$(wrap_receive "$fresh_wrapper")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(reading_fingerprint)" == "$reading_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" && "$(offline_fingerprint)" == "$offline_before" ]]
wait_pair "$(wrap_receive "$fresh_wrapper")" "$fresh_wrapper" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|$fresh_invoice_no\|true$ ]]
composed_check 27 10 "$settings_id"
run_sql <<SQL
DO \$verify\$ DECLARE iid bigint; rid bigint; BEGIN
 SELECT id INTO STRICT rid FROM public.meter_readings WHERE tenant_id=10 AND subscriber_id=390070 AND client_operation_id='$fresh_op'
 AND status='approved' AND version_no=2 AND reading_value=106 AND consumption_kwh=6 AND reviewed_by_user_id=1;
 SELECT id INTO STRICT iid FROM public.invoices WHERE tenant_id=10 AND site_id=100 AND subscriber_id=390070 AND reading_id=rid
 AND invoice_no='$fresh_invoice_no' AND total_amount=6 AND credit_applied_amount=1 AND balance_due=5 AND status='partially_paid';
 IF (SELECT count(*) FROM public.powerhub_offline_number_claims WHERE grant_id='$fresh_grant' AND tenant_id=10 AND site_id=100 AND user_id=1 AND device_id='$fresh_device' AND number_value=$fresh_next AND client_operation_id='$fresh_op' AND entity_type='invoice')<>1
 OR (SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND invoice_id=iid AND event_type='invoice_issued' AND channel IN('sms','whatsapp') AND payload->>'renderedText'='6.0|5.0|5.0')<>2
 OR (SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND invoice_id=iid)<>2
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND entity_type='meter_reading' AND entity_id=rid::text AND action IN('create','approve'))<>2
 OR (SELECT next_sequence FROM public.powerhub_invoice_sequences WHERE invoice_year=$claim_year) IS DISTINCT FROM $fresh_high::bigint
 THEN RAISE EXCEPTION 'fresh offline grant/reading/invoice/credit/notification mismatch'; END IF;
END \$verify\$;
SQL
reading_before="$(reading_fingerprint)"
issuer_before="$(issuer_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
offline_before="$(offline_fingerprint)"
[[ "$(printf '%s\n' "$fresh_wrapper" | run_sql)" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|$fresh_invoice_no\|true$ ]]
[[ "$(reading_fingerprint)" == "$reading_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" && "$(offline_fingerprint)" == "$offline_before" ]]
echo PR359_ACTUAL_FRESH_OFFLINE_RESERVE_READING_APPROVAL_INVOICE_NOTIFICATION_PASS

# Lifecycle of the real grant: an exact committed claim remains replayable,
# but its unused number cannot be claimed after expiry or revocation.
# Use nested subtransactions to restore the fixture grant without timestamp
# or other metadata drift.
run_sql <<SQL
DO \$verify\$ DECLARE r record; v_mode text; BEGIN
 FOREACH v_mode IN ARRAY ARRAY['expired','revoked'] LOOP
  BEGIN
   IF v_mode='expired' THEN
    UPDATE public.powerhub_offline_number_grants SET issued_at=clock_timestamp()-interval '2 hours',expires_at=clock_timestamp()-interval '1 hour' WHERE id='$fresh_grant';
   ELSE
    UPDATE public.powerhub_offline_number_grants SET revoked_at=clock_timestamp() WHERE id='$fresh_grant';
   END IF;
   SELECT * INTO r FROM public.powerhub_create_reading_and_issue_invoice_with_offline_number($fresh_args,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),'$fresh_grant','$fresh_device','$fresh_next','$claim_year');
   IF r.invoice_no IS DISTINCT FROM '$fresh_invoice_no' OR r.already_processed IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'committed offline replay rejected after grant lifecycle change';
   END IF;
   BEGIN
    PERFORM * FROM public.powerhub_claim_offline_number('$fresh_grant',10,100,1,'$fresh_device','invoice','$claim_year','$fresh_second','35900000-0000-4000-8000-000000000048','invoice');
    RAISE EXCEPTION 'unused offline number accepted after expiry/revocation';
   EXCEPTION WHEN SQLSTATE 'P0001' THEN
    IF SQLERRM<>'OFFLINE_NUMBER_GRANT_INVALID_OR_EXPIRED' THEN RAISE; END IF;
   END;
   RAISE EXCEPTION 'PR359_LIFECYCLE_FIXTURE_RESTORE' USING ERRCODE='P3590';
  EXCEPTION WHEN SQLSTATE 'P3590' THEN
   IF SQLERRM<>'PR359_LIFECYCLE_FIXTURE_RESTORE' THEN RAISE; END IF;
  END;
 END LOOP;
END \$verify\$;
SQL
[[ "$(reading_fingerprint)" == "$reading_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" && "$(offline_fingerprint)" == "$offline_before" ]]
echo PR359_ACTUAL_OFFLINE_GRANT_EXPIRY_REVOCATION_CLAIM_REPLAY_PASS

# Cross-tenant contention on the actual yearly allocator: different tenant
# prelocks must not mask the globally shared sequence row. A committed online
# issue must precede a distinct tenant reservation; a rolled-back reservation
# must not consume any numbers. The test uses approved reading fixtures here.
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM public.sites WHERE id=200 AND tenant_id=20) THEN
  RAISE EXCEPTION 'cross-tenant reservation fixture site missing'; END IF;
END $verify$;
INSERT INTO public.subscribers(id,tenant_id,site_id) VALUES(390071,10,100),(390072,10,100);
INSERT INTO public.meter_readings(id,tenant_id,subscriber_id,status,previous_reading_value,reading_value,consumption_kwh)
 VALUES(390071,10,390071,'approved',100,102,2),(390072,10,390072,'approved',100,103,3);
SQL
race_start="$(printf '%s\n' "SELECT next_sequence FROM public.powerhub_invoice_sequences WHERE invoice_year=$claim_year;" | run_sql)"
[[ "$race_start" =~ ^[1-9][0-9]*$ ]]
race_first="$((race_start+1))"
race_second="$((race_start+2))"
race_after="$((race_start+3))"
race_final="$((race_start+4))"
race_online_no="$(printf 'INV-%s-%08d' "$claim_year" "$race_start")"
race_rollback_no="$(printf 'INV-%s-%08d' "$claim_year" "$race_after")"
race_online="SELECT invoice_id::text||'|'||invoice_no FROM public.powerhub_issue_invoice_from_reading(10,100,1,390071,390064,to_char(current_date,'YYYY-MM'),current_date+interval '7 days',0,'35900000-0000-4000-8000-000000000049');"
race_reserve="SELECT grant_id::text||'|'||array_to_string(reserved_values,',') FROM public.powerhub_reserve_offline_number_grant(20,200,1,'35900000-0000-4000-8000-000000000050','35900000-0000-4000-8000-000000000051','invoice','$claim_year',2,120);"
wait_pair "$(wrap_receive "$race_online")" "$race_reserve" COMMIT
[[ "$(cat "$tmp/b.out")" =~ ^[0-9a-f-]{36}\|$race_first,$race_second$ ]]
race_grant="$(cut -d'|' -f1 "$tmp/b.out")"
offline_before="$(offline_fingerprint)"
race_reserve_rollback="SELECT grant_id::text||'|'||array_to_string(reserved_values,',') FROM public.powerhub_reserve_offline_number_grant(20,200,1,'35900000-0000-4000-8000-000000000052','35900000-0000-4000-8000-000000000053','invoice','$claim_year',2,120);"
race_online_second="SELECT invoice_id::text||'|'||invoice_no FROM public.powerhub_issue_invoice_from_reading(10,100,1,390072,390064,to_char(current_date,'YYYY-MM'),current_date+interval '7 days',0,'35900000-0000-4000-8000-000000000054');"
wait_pair "$(wrap_receive "$race_reserve_rollback")" "$race_online_second" ROLLBACK
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|$race_rollback_no$ ]]
[[ "$(offline_fingerprint)" == "$offline_before" ]]
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT next_sequence FROM public.powerhub_invoice_sequences WHERE invoice_year=$claim_year) IS DISTINCT FROM $race_final::bigint
 OR (SELECT count(*) FROM public.invoices WHERE tenant_id=10 AND site_id=100 AND ((reading_id=390071 AND invoice_no='$race_online_no' AND total_amount=2 AND balance_due=2) OR (reading_id=390072 AND invoice_no='$race_rollback_no' AND total_amount=3 AND balance_due=3)))<>2
 OR (SELECT count(*) FROM public.powerhub_offline_number_grants WHERE id='$race_grant' AND tenant_id=20 AND site_id=200 AND reserved_values=ARRAY[$race_first::bigint,$race_second::bigint])<>1
 OR EXISTS(SELECT 1 FROM public.powerhub_offline_number_grants WHERE request_id='35900000-0000-4000-8000-000000000053')
 OR EXISTS(SELECT 1 FROM public.invoices WHERE invoice_no IN(format('INV-%s-%s','$claim_year',lpad('$race_first',8,'0')),format('INV-%s-%s','$claim_year',lpad('$race_second',8,'0'))))
 THEN RAISE EXCEPTION 'cross-tenant yearly allocator committed/rollback mismatch'; END IF;
END \$verify\$;
SQL
issuer_before="$(issuer_fingerprint)"
offline_before="$(offline_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
[[ "$(printf '%s\n' "$race_reserve" | run_sql)" == "$race_grant|$race_first,$race_second" ]]
[[ "$(printf '%s\n' "$race_online" | run_sql)" =~ ^[1-9][0-9]*\|$race_online_no$ ]]
[[ "$(printf '%s\n' "$race_online_second" | run_sql)" =~ ^[1-9][0-9]*\|$race_rollback_no$ ]]
[[ "$(issuer_fingerprint)" == "$issuer_before" && "$(offline_fingerprint)" == "$offline_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
composed_check 27 10 "$settings_id"
echo PR359_ACTUAL_CROSS_TENANT_ONLINE_RESERVATION_YEAR_LOCK_PASS

# Independently exercise the corrected fallback formatting (no configured
# active channels; platform WhatsApp fallback permitted). This tests actual
# text production, not provider delivery. No settlement policy is enabled.
run_sql <<'SQL'
UPDATE public.tenant_messaging_configurations SET is_active=false WHERE tenant_id=10;
UPDATE public.platform_settings SET value='{"smsEnabled":false,"whatsappEnabled":true}' WHERE setting_key='invoice_delivery_channels';
INSERT INTO public.subscribers(id,tenant_id,site_id,full_name,subscriber_no,phone,whatsapp_number)
 VALUES(390073,10,100,'PR359 fallback','390073','0590000073','0590000073');
INSERT INTO public.meter_readings(id,tenant_id,subscriber_id,status,previous_reading_value,reading_value,consumption_kwh,version_no)
 VALUES(390073,10,390073,'pending_review',100,102.35,2.35,1);
SQL
fallback_mobile="SELECT invoice_id::text||'|'||invoice_no||'|'||already_processed::text FROM public.powerhub_approve_and_issue_mobile_reading(10,100,1,390073,1,current_date+interval '7 days',to_char(current_date,'YYYY-MM'),0);"
reading_before="$(reading_fingerprint)"
issuer_before="$(issuer_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
wait_pair "$(wrap_receive "$fallback_mobile")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(reading_fingerprint)" == "$reading_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
wait_pair "$(wrap_receive "$fallback_mobile")" "$fallback_mobile" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|INV-[0-9]{4}-[0-9]{8}\|true$ ]]
run_sql <<'SQL'
DO $verify$ DECLARE iid bigint; BEGIN
 SELECT id INTO STRICT iid FROM public.invoices WHERE tenant_id=10 AND site_id=100 AND reading_id=390073 AND total_amount=2.35 AND balance_due=2.35;
 IF (SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND invoice_id=iid)<>1
 OR (SELECT count(*) FROM public.notification_messages WHERE tenant_id=10 AND invoice_id=iid AND channel='whatsapp' AND event_type='invoice_issued' AND status='pending' AND position('بإجمالي 2.4.' in payload->>'renderedText')>0 AND (payload->>'totalAmount')::numeric=2.35)<>1
 THEN RAISE EXCEPTION 'fallback display/financial precision mismatch'; END IF;
END $verify$;
SQL
reading_before="$(reading_fingerprint)"
issuer_before="$(issuer_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
[[ "$(printf '%s\n' "$fallback_mobile" | run_sql)" =~ ^[1-9][0-9]*\|INV-[0-9]{4}-[0-9]{8}\|true$ ]]
[[ "$(reading_fingerprint)" == "$reading_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
[[ "$(revision)" == "$before" ]]
composed_check 27 10 "$settings_id"
echo PR359_ACTUAL_WHATSAPP_FALLBACK_FORMATTING_CANDIDATE_PASS

# Actual subscriber quota and numbering. PostgreSQL nextval is intentionally
# nontransactional: rollback may leave gaps, never reissue consumed values.
subscriber_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.id) FROM public.subscribers s),
 (SELECT jsonb_agg(to_jsonb(o) ORDER BY o.id) FROM public.offline_sync_operations o),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.audit_logs a WHERE a.entity_type='subscriber')
)::text);
SQL
}
run_sql <<'SQL'
INSERT INTO public.tenant_subscriptions(id,tenant_id,package_code,status,ends_at)
 VALUES(390080,10,'pr359-subscriber-quota','active',now()+interval '1 day');
INSERT INTO public.platform_settings(setting_key,is_enabled,value)
 SELECT 'subscription_package_catalog',true,jsonb_build_object('packages',jsonb_build_array(jsonb_build_object('code','pr359-subscriber-quota','active',true,'includedSubscribers',count(*)+1)))
 FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL;
INSERT INTO public.tenant_addon_requests(id,tenant_id,addon_code,quantity,status,starts_at,ends_at)
 VALUES(390080,10,'subscribers50',1,'approved',now()-interval '2 days',now()-interval '1 day'),
 (390081,10,'subscribers50',1,'pending',now()-interval '1 day',now()+interval '1 day');
DO $verify$ DECLARE current_count integer; BEGIN
 SELECT count(*) INTO current_count FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL;
 IF public.powerhub_effective_tenant_quota(10,'subscribers') IS DISTINCT FROM current_count+1
 OR public.powerhub_effective_tenant_quota(20,'subscribers') IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'subscriber quota fixture mismatch'; END IF;
 BEGIN
  INSERT INTO public.tenant_addon_requests(id,tenant_id,addon_code,quantity,status,starts_at,ends_at)
   VALUES(390082,10,'subscribers50',1,'approved',now()-interval '1 day',now()+interval '1 day');
  IF public.powerhub_effective_tenant_quota(10,'subscribers') IS DISTINCT FROM current_count+51 THEN RAISE EXCEPTION 'subscriber add-on quota mismatch'; END IF;
  RAISE EXCEPTION 'PR359_RESTORE_QUOTA_FIXTURE' USING ERRCODE='P3591';
 EXCEPTION WHEN SQLSTATE 'P3591' THEN IF SQLERRM<>'PR359_RESTORE_QUOTA_FIXTURE' THEN RAISE; END IF; END;
END $verify$;
SQL
sub_device="35900000-0000-4000-8000-000000000055"
sub_req="35900000-0000-4000-8000-000000000056"
sub_op="35900000-0000-4000-8000-000000000057"
sub_rollback_reserve="SELECT grant_id FROM public.powerhub_reserve_offline_number_grant(10,100,1,'$sub_device','35900000-0000-4000-8000-000000000058','subscriber','global',2,120);"
offline_before="$(offline_fingerprint)"
wait_pair "$(wrap_receive "$sub_rollback_reserve")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(offline_fingerprint)" == "$offline_before" ]]
[[ "$(printf '%s\n' 'SELECT last_value FROM public.subscriber_global_number_seq;' | run_sql)" == 700001 ]]
sub_reserve="SELECT grant_id::text||'|'||array_to_string(reserved_values,',') FROM public.powerhub_reserve_offline_number_grant(10,100,1,'$sub_device','$sub_req','subscriber','global',3,120);"
wait_pair "$(wrap_receive "$sub_reserve")" "$sub_reserve" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[0-9a-f-]{36}\|700002,700003,700004$ ]]
sub_grant="$(cut -d'|' -f1 "$tmp/b.out")"
[[ "$(printf '%s\n' "$sub_reserve" | run_sql)" == "$sub_grant|700002,700003,700004" ]]
[[ "$(printf '%s\n' 'SELECT last_value FROM public.subscriber_global_number_seq;' | run_sql)" == 700004 ]]
echo PR359_ACTUAL_SUBSCRIBER_RESERVATION_SEQUENCE_GAP_REPLAY_PASS
sub_create="SELECT subscriber_id::text||'|'||subscriber_no||'|'||replayed::text FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,'$sub_device','$sub_grant','700002','PR359 subscriber','0590000080','0590000080','PR359 address','residential','$sub_op');"
offline_before="$(offline_fingerprint)"
sub_before="$(subscriber_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
wait_pair "$(wrap_receive "$sub_create")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(offline_fingerprint)" == "$offline_before" && "$(subscriber_fingerprint)" == "$sub_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
# The quota has only one remaining slot. The second fresh operation must
# see the committed first subscriber, reject, and not consume its claim.
sub_quota_reject="DO \$reject\$ BEGIN BEGIN PERFORM * FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,'$sub_device','$sub_grant','700003','PR359 quota reject','0590000081',NULL,NULL,'residential','35900000-0000-4000-8000-000000000059'); RAISE EXCEPTION 'unexpected quota acceptance'; EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END; END \$reject\$; SELECT 'QUOTA_REJECTED';"
wait_pair "$(wrap_receive "$sub_create")" "$sub_quota_reject" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" == QUOTA_REJECTED ]]
run_sql <<SQL
DO \$verify\$ DECLARE sid bigint; BEGIN
 SELECT s.id INTO STRICT sid FROM public.subscribers s WHERE s.tenant_id=10 AND s.site_id=100 AND s.subscriber_no='SUB-700002' AND s.client_operation_id='$sub_op'
 AND s.full_name='PR359 subscriber' AND s.phone='0590000080' AND s.address='PR359 address' AND s.subscription_type='residential';
 IF (SELECT count(*) FROM public.powerhub_offline_number_claims WHERE grant_id='$sub_grant' AND tenant_id=10 AND site_id=100 AND device_id='$sub_device' AND number_value=700002 AND client_operation_id='$sub_op' AND entity_type='subscriber')<>1
 OR EXISTS(SELECT 1 FROM public.powerhub_offline_number_claims WHERE grant_id='$sub_grant' AND number_value=700003)
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE subscriber_no='SUB-700003')
 OR (SELECT count(*) FROM public.offline_sync_operations o WHERE o.user_id=1 AND o.tenant_id=10 AND o.site_id=100 AND o.client_operation_id='$sub_op' AND o.entity_id=sid AND o.operation_type='subscriber_create' AND o.response->>'subscriberNo'='SUB-700002')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='subscriber' AND entity_id=sid::text AND action='create')<>1
 THEN RAISE EXCEPTION 'actual subscriber claim/quota/audit mismatch'; END IF;
END \$verify\$;
SQL
offline_before="$(offline_fingerprint)"
sub_before="$(subscriber_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
wait_pair "$(wrap_receive "$sub_create")" "$sub_create" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|SUB-700002\|true$ ]]
# Replay at quota is permitted, but a changed claim binding is not.
run_sql <<SQL
DO \$verify\$ DECLARE r record; BEGIN
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,'35900000-0000-4000-8000-000000000060','$sub_grant','700002','PR359 subscriber','0590000080','0590000080','PR359 address','residential','$sub_op');
  RAISE EXCEPTION 'unexpected subscriber changed device acceptance';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
 -- Characterize the real payload gap, not a release acceptance.
 SELECT * INTO r FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,'$sub_device','$sub_grant','700002','PR359 changed name','0590000099',NULL,'changed address','commercial','$sub_op');
 IF r.subscriber_no IS DISTINCT FROM 'SUB-700002' OR r.replayed IS DISTINCT FROM true THEN
  RAISE EXCEPTION 'subscriber replay gap characterization changed'; END IF;
END \$verify\$;
SQL
[[ "$(offline_fingerprint)" == "$offline_before" && "$(subscriber_fingerprint)" == "$sub_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
[[ "$(printf '%s\n' 'SELECT last_value FROM public.subscriber_global_number_seq;' | run_sql)" == 700004 ]]
composed_check 27 10 "$settings_id"
echo PR359_ACTUAL_OFFLINE_SUBSCRIBER_QUOTA_ROLLBACK_REPLAY_PASS
echo PR359_ACTUAL_OFFLINE_SUBSCRIBER_CHANGED_PAYLOAD_GAP_REPRODUCED

# One remaining quota slot: an actual online writer and offline writer must
# serialize on the same tenant guard. A stale caller quota parameter cannot
# bypass the real current quota.
run_sql <<'SQL'
UPDATE public.platform_settings SET value=jsonb_set(value,'{packages,0,includedSubscribers}',to_jsonb((SELECT count(*)+1 FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL)))
 WHERE setting_key='subscription_package_catalog';
SQL
online_op="35900000-0000-4000-8000-000000000061"
online_create="SELECT subscriber_id::text||'|'||subscriber_no||'|'||replayed::text FROM public.powerhub_create_subscriber(10,100,1,'PR359 online subscriber','0590000082',NULL,NULL,'residential','$online_op',999999);"
offline_before="$(offline_fingerprint)"
wait_pair "$(wrap_receive "$online_create")" "$sub_quota_reject" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" == QUOTA_REJECTED ]]
[[ "$(offline_fingerprint)" == "$offline_before" ]]
[[ "$(printf '%s\n' "$online_create" | run_sql)" =~ ^[1-9][0-9]*\|SUB-700005\|true$ ]]
[[ "$(printf '%s\n' 'SELECT last_value FROM public.subscriber_global_number_seq;' | run_sql)" == 700005 ]]
run_sql <<SQL
DO \$verify\$ DECLARE sid bigint; r record; BEGIN
 SELECT id INTO STRICT sid FROM public.subscribers WHERE tenant_id=10 AND site_id=100 AND subscriber_no='SUB-700005' AND client_operation_id='$online_op';
 IF (SELECT count(*) FROM public.offline_sync_operations WHERE tenant_id=10 AND site_id=100 AND user_id=1 AND client_operation_id='$online_op' AND entity_id=sid AND operation_type='subscriber_create')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='subscriber' AND entity_id=sid::text AND action='create')<>1
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE subscriber_no='SUB-700003')
 THEN RAISE EXCEPTION 'online/offline quota contention mismatch'; END IF;
 -- The real online replay path currently also accepts an offline operation
 -- key without checking the original offline grant or submitted payload.
 SELECT * INTO r FROM public.powerhub_create_subscriber(10,100,1,'PR359 changed online name','0590000099',NULL,NULL,'commercial','$sub_op',999999);
 IF r.subscriber_no IS DISTINCT FROM 'SUB-700002' OR r.replayed IS DISTINCT FROM true THEN
  RAISE EXCEPTION 'cross-mode replay characterization changed'; END IF;
END \$verify\$;
SQL
echo PR359_ACTUAL_ONLINE_OFFLINE_SUBSCRIBER_QUOTA_CONTENTION_PASS
echo PR359_ACTUAL_SUBSCRIBER_CROSS_MODE_REPLAY_GAP_REPRODUCED

# Disposable candidate for fresh offline subscriber requests only. Store a
# versioned SHA-256 digest in the EXISTING operation journal, not raw PII.
# Legacy operations lacking a digest and row-only recovery fail closed:
# release must define a compatible authoritative legacy recovery strategy.
run_sql <<'SQL'
DO $patch$
DECLARE
 sig regprocedure := 'public.powerhub_create_subscriber_with_offline_number(bigint,bigint,bigint,uuid,uuid,text,text,text,text,text,text,uuid)'::regprocedure;
 d text;
 old text;
 new text;
 anchors text[] := ARRAY[
  '  v_platform_role text;',
  '  -- Idempotency is scoped to the original tenant, branch, and entity contract.',
  '  select response, tenant_id, site_id, operation_type, entity_type',
  '         v_operation_type, v_operation_entity_type',
  '    if v_operation_tenant_id is distinct from p_tenant_id',
  '    if v_existing_tenant_id is distinct from p_tenant_id',
  '    entity_type, entity_id, response',
  $a$    'subscriber_create', 'subscriber', v_subscriber_id,$a$
 ];
 replacements text[] := ARRAY[
  E'  v_platform_role text;\n  v_request_fingerprint text;\n  v_original_fingerprint text;',
  $a$  v_request_fingerprint := 'subscriber-offline-v1:'||encode(sha256(convert_to(jsonb_build_array(
    p_tenant_id,p_site_id,p_user_id,p_device_id,p_grant_id,p_number_value,p_client_operation_id,
    trim(p_full_name),trim(p_phone),nullif(trim(p_whatsapp_number),''),nullif(trim(p_address),''),p_subscription_type
  )::text,'UTF8')),'hex');
  -- Idempotency is scoped to the original tenant, branch, and entity contract.$a$,
  '  select response, tenant_id, site_id, operation_type, entity_type, request_fingerprint',
  '         v_operation_type, v_operation_entity_type, v_original_fingerprint',
  E'    if v_original_fingerprint is distinct from v_request_fingerprint then\n      raise exception ''OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH'' using errcode=''P0001'';\n    end if;\n    if v_operation_tenant_id is distinct from p_tenant_id',
  E'    raise exception ''OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH'' using errcode=''P0001'';\n    if v_existing_tenant_id is distinct from p_tenant_id',
  '    entity_type, entity_id, response, request_fingerprint',
  $a$    'subscriber_create', 'subscriber', v_subscriber_id,$a$
 ];
 i integer;
BEGIN
 d:=pg_get_functiondef(sig);
 FOR i IN 1..7 LOOP
  old:=anchors[i];new:=replacements[i];
  IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'subscriber fingerprint candidate anchor % drift',i; END IF;
  d:=replace(d,old,new);
 END LOOP;
 old:=$a$      'referenceNotifications', jsonb_build_array()
    )
  );$a$;
 new:=$a$      'referenceNotifications', jsonb_build_array()
    ), v_request_fingerprint
  );$a$;
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'subscriber fingerprint insert anchor drift'; END IF;
 EXECUTE replace(d,old,new);
END $patch$;
UPDATE public.platform_settings SET value=jsonb_set(value,'{packages,0,includedSubscribers}',to_jsonb((SELECT count(*)+1 FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL)))
 WHERE setting_key='subscription_package_catalog';
SQL
fp_op="35900000-0000-4000-8000-000000000062"
fp_create="SELECT subscriber_id::text||'|'||subscriber_no||'|'||replayed::text FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,'$sub_device','$sub_grant','700003','PR359 immutable','0590000083',NULL,'original address','residential','$fp_op');"
offline_before="$(offline_fingerprint)"
sub_before="$(subscriber_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
wait_pair "$(wrap_receive "$fp_create")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(offline_fingerprint)" == "$offline_before" && "$(subscriber_fingerprint)" == "$sub_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
wait_pair "$(wrap_receive "$fp_create")" "$fp_create" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|SUB-700003\|true$ ]]
run_sql <<SQL
DO \$verify\$ DECLARE sid bigint; fp text; r record; v record; BEGIN
 SELECT id INTO STRICT sid FROM public.subscribers WHERE tenant_id=10 AND site_id=100 AND subscriber_no='SUB-700003' AND client_operation_id='$fp_op';
 SELECT request_fingerprint INTO STRICT fp FROM public.offline_sync_operations WHERE user_id=1 AND client_operation_id='$fp_op' AND entity_id=sid;
 IF fp IS NULL OR length(fp)<>length('subscriber-offline-v1:')+64 OR fp !~ '^subscriber-offline-v1:[0-9a-f]{64}' THEN RAISE EXCEPTION 'immutable subscriber fingerprint missing'; END IF;
 FOR v IN SELECT * FROM (VALUES
 ('changed name','0590000083',NULL::text,'original address','residential'),
 ('PR359 immutable','0590000099',NULL,'original address','residential'),
 ('PR359 immutable','0590000083','0590000099','original address','residential'),
 ('PR359 immutable','0590000083',NULL,'changed address','residential'),
 ('PR359 immutable','0590000083',NULL,'original address','commercial')
 ) AS variants(full_name,phone,whatsapp,address,subscription_type) LOOP
  BEGIN
   PERFORM * FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,'$sub_device','$sub_grant','700003',v.full_name,v.phone,v.whatsapp,v.address,v.subscription_type,'$fp_op');
   RAISE EXCEPTION 'immutable subscriber candidate accepted changed payload';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
 END LOOP;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,'$sub_device','$sub_grant','700002','PR359 subscriber','0590000080','0590000080','PR359 address','residential','$sub_op');
  RAISE EXCEPTION 'legacy subscriber without fingerprint was silently accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
 -- Editing the subscriber later must not change the identity of the
 -- original request. Exact normalized replay must return the original ID.
 UPDATE public.subscribers SET full_name='PR359 edited later',address='edited address' WHERE id=sid;
 SELECT * INTO r FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,'$sub_device','$sub_grant','700003',' PR359 immutable ',' 0590000083 ','',' original address ','residential','$fp_op');
 IF r.subscriber_id IS DISTINCT FROM sid OR r.replayed IS DISTINCT FROM true
 OR NOT EXISTS(SELECT 1 FROM public.subscribers WHERE id=sid AND full_name='PR359 edited later' AND address='edited address')
 OR (SELECT request_fingerprint FROM public.offline_sync_operations WHERE user_id=1 AND client_operation_id='$fp_op') IS DISTINCT FROM fp
 THEN RAISE EXCEPTION 'immutable replay after later subscriber edit mismatch'; END IF;
END \$verify\$;
SQL
offline_before="$(offline_fingerprint)"
sub_before="$(subscriber_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
[[ "$(printf '%s\n' "$fp_create" | run_sql)" =~ ^[1-9][0-9]*\|SUB-700003\|true$ ]]
[[ "$(offline_fingerprint)" == "$offline_before" && "$(subscriber_fingerprint)" == "$sub_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
[[ "$(printf '%s\n' 'SELECT last_value FROM public.subscriber_global_number_seq;' | run_sql)" == 700005 ]]
composed_check 27 10 "$settings_id"
echo PR359_OFFLINE_SUBSCRIBER_IMMUTABLE_FINGERPRINT_CANDIDATE_PASS

# Apply the same immutable-intent policy to the actual online writer.
# The version namespace distinguishes online and offline creation; server
# quota is not client intent and is deliberately excluded from the digest.
# No-operation-ID legacy online calls retain their non-idempotent behavior.
run_sql <<'SQL'
DO $patch$
DECLARE
 sig regprocedure := 'public.powerhub_create_subscriber(bigint,bigint,bigint,text,text,text,text,text,uuid,integer)'::regprocedure;
 d text;
 old text;
 new text;
 anchors text[] := ARRAY[
  '  v_effective_limit integer;',
  E'begin\n  if p_client_operation_id is not null then',
  '    select response, tenant_id, site_id, operation_type, entity_type',
  '           v_operation_type, v_operation_entity_type',
  '      if v_operation_tenant_id is distinct from p_tenant_id',
  '      if v_existing_tenant_id is distinct from p_tenant_id',
  '      entity_type, entity_id, response',
  $a$        'referenceNotifications', jsonb_build_array()
      )
    );$a$
 ];
 replacements text[] := ARRAY[
  E'  v_effective_limit integer;\n  v_request_fingerprint text;\n  v_original_fingerprint text;',
  $a$begin
  if p_client_operation_id is not null then
    v_request_fingerprint := 'subscriber-online-v1:'||encode(sha256(convert_to(jsonb_build_array(
      p_tenant_id,p_site_id,p_user_id,p_client_operation_id,trim(p_full_name),trim(p_phone),
      nullif(trim(p_whatsapp_number),''),nullif(trim(p_address),''),p_subscription_type
    )::text,'UTF8')),'hex');$a$,
  '    select response, tenant_id, site_id, operation_type, entity_type, request_fingerprint',
  '           v_operation_type, v_operation_entity_type, v_original_fingerprint',
  E'      if v_original_fingerprint is distinct from v_request_fingerprint then\n        raise exception ''OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH'' using errcode=''P0001'';\n      end if;\n      if v_operation_tenant_id is distinct from p_tenant_id',
  E'      raise exception ''OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH'' using errcode=''P0001'';\n      if v_existing_tenant_id is distinct from p_tenant_id',
  '      entity_type, entity_id, response, request_fingerprint',
  $a$        'referenceNotifications', jsonb_build_array()
      ), v_request_fingerprint
    );$a$
 ];
 i integer;
BEGIN
 d:=pg_get_functiondef(sig);
 -- The early tenant lock was inserted directly after BEGIN; locate the
 -- first idempotency branch by the unique SELECT instead of a BEGIN anchor.
 anchors[2]:=E'  if p_client_operation_id is not null then\n    select response, tenant_id, site_id, operation_type, entity_type';
 replacements[2]:=$a$  if p_client_operation_id is not null then
    v_request_fingerprint := 'subscriber-online-v1:'||encode(sha256(convert_to(jsonb_build_array(
      p_tenant_id,p_site_id,p_user_id,p_client_operation_id,trim(p_full_name),trim(p_phone),
      nullif(trim(p_whatsapp_number),''),nullif(trim(p_address),''),p_subscription_type
    )::text,'UTF8')),'hex');
    select response, tenant_id, site_id, operation_type, entity_type$a$;
 FOR i IN 1..8 LOOP
  old:=anchors[i];new:=replacements[i];
  IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'online fingerprint candidate anchor % drift',i; END IF;
  d:=replace(d,old,new);
 END LOOP;
 EXECUTE d;
END $patch$;
UPDATE public.platform_settings SET value=jsonb_set(value,'{packages,0,includedSubscribers}',to_jsonb((SELECT count(*)+1 FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL)))
 WHERE setting_key='subscription_package_catalog';
SQL
online_fp_op="35900000-0000-4000-8000-000000000063"
online_fp_create="SELECT subscriber_id::text||'|'||subscriber_no||'|'||replayed::text FROM public.powerhub_create_subscriber(10,100,1,'PR359 online immutable','0590000084',NULL,'original online address','residential','$online_fp_op',999999);"
offline_before="$(offline_fingerprint)"
sub_before="$(subscriber_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
wait_pair "$(wrap_receive "$online_fp_create")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(offline_fingerprint)" == "$offline_before" && "$(subscriber_fingerprint)" == "$sub_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
[[ "$(printf '%s\n' 'SELECT last_value FROM public.subscriber_global_number_seq;' | run_sql)" == 700006 ]]
wait_pair "$(wrap_receive "$online_fp_create")" "$online_fp_create" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|SUB-700007\|true$ ]]
run_sql <<SQL
DO \$verify\$ DECLARE sid bigint; fp text; r record; BEGIN
 SELECT id INTO STRICT sid FROM public.subscribers WHERE tenant_id=10 AND site_id=100 AND subscriber_no='SUB-700007' AND client_operation_id='$online_fp_op';
 SELECT request_fingerprint INTO STRICT fp FROM public.offline_sync_operations WHERE user_id=1 AND client_operation_id='$online_fp_op' AND entity_id=sid;
 IF fp IS NULL OR length(fp)<>length('subscriber-online-v1:')+64 OR fp !~ '^subscriber-online-v1:[0-9a-f]{64}' THEN RAISE EXCEPTION 'online fingerprint missing'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber(10,100,1,'PR359 online changed','0590000084',NULL,'original online address','residential','$online_fp_op',999999);
  RAISE EXCEPTION 'online changed intent accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber(10,100,1,'PR359 immutable','0590000083',NULL,'original address','residential','$fp_op',999999);
  RAISE EXCEPTION 'online accepted offline fingerprint';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,'$sub_device','$sub_grant','700004','PR359 online immutable','0590000084',NULL,'original online address','residential','$online_fp_op');
  RAISE EXCEPTION 'offline accepted online fingerprint';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber(10,100,1,'PR359 online subscriber','0590000082',NULL,NULL,'residential','$online_op',999999);
  RAISE EXCEPTION 'legacy online without fingerprint silently accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
 UPDATE public.subscribers SET full_name='PR359 online edited' WHERE id=sid;
 SELECT * INTO r FROM public.powerhub_create_subscriber(10,100,1,' PR359 online immutable ',' 0590000084 ','',' original online address ','residential','$online_fp_op',0);
 IF r.subscriber_id IS DISTINCT FROM sid OR r.replayed IS DISTINCT FROM true
 OR NOT EXISTS(SELECT 1 FROM public.subscribers WHERE id=sid AND full_name='PR359 online edited')
 OR (SELECT request_fingerprint FROM public.offline_sync_operations WHERE user_id=1 AND client_operation_id='$online_fp_op') IS DISTINCT FROM fp
 OR EXISTS(SELECT 1 FROM public.powerhub_offline_number_claims WHERE grant_id='$sub_grant' AND number_value=700004)
 THEN RAISE EXCEPTION 'online immutable/cross-mode replay mismatch'; END IF;
END \$verify\$;
SQL
offline_before="$(offline_fingerprint)"
sub_before="$(subscriber_fingerprint)"
settings_before="$(settings_fingerprint)"
collection_before="$(collection_fingerprint)"
[[ "$(printf '%s\n' "$online_fp_create" | run_sql)" =~ ^[1-9][0-9]*\|SUB-700007\|true$ ]]
[[ "$(offline_fingerprint)" == "$offline_before" && "$(subscriber_fingerprint)" == "$sub_before" && "$(settings_fingerprint)" == "$settings_before" && "$(collection_fingerprint)" == "$collection_before" ]]
[[ "$(printf '%s\n' 'SELECT last_value FROM public.subscriber_global_number_seq;' | run_sql)" == 700007 ]]
composed_check 27 10 "$settings_id"
echo PR359_ONLINE_SUBSCRIBER_IMMUTABLE_CROSS_MODE_CANDIDATE_PASS
echo PR359_SUBSCRIBER_LEGACY_REPLAY_COMPATIBILITY_APPROVED=FALSE
echo PR359_FULL_SUBSCRIBER_PAYLOAD_REPLAY_APPROVED=FALSE
echo PR359_FULL_NOTIFICATION_PRODUCER_CLOSURE_APPROVED=FALSE

# Separate characterization of the actual outer subscriber compositions.
# These are NOT part of the accepted 36-routine early-prelock candidate.
run_sql <<'SQL'
ALTER TABLE public.tenant_subscriptions ADD COLUMN created_at timestamptz NOT NULL DEFAULT now();
CREATE TABLE public.feature_catalog(feature_key text PRIMARY KEY,is_active boolean NOT NULL);
CREATE TABLE public.package_feature_policies(package_code text NOT NULL,feature_key text NOT NULL,policy text NOT NULL,default_limit integer,limit_mode text,PRIMARY KEY(package_code,feature_key));
CREATE TABLE public.tenant_feature_controls(tenant_id bigint NOT NULL,feature_key text NOT NULL,status text,limit_mode text,manual_limit integer,PRIMARY KEY(tenant_id,feature_key));
CREATE TABLE public.tenant_sms_recharge_ledger(tenant_id bigint,credited_messages integer,status text,confirmed_at timestamptz);
INSERT INTO public.feature_catalog VALUES('subscriber_management',true);
INSERT INTO public.package_feature_policies SELECT 'pr359-subscriber-quota','subscriber_management','included',count(*)::integer+10,'inherit' FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL;
SQL
run_sql < supabase/tests/fixtures/pr359_subscriber_composition_catalog_20261130.sql
run_sql <<'SQL'
DO $verify$ BEGIN
 IF (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='public'
 AND ((p.proname='powerhub_create_subscriber_with_opening_reading' AND md5(p.prosrc)='a4c9e6d7a154144f09a037d03885ed2e' AND p.prosecdef AND p.proconfig=ARRAY['search_path=public, pg_temp'])
 OR (p.proname='powerhub_create_subscriber_with_security_deposit' AND md5(p.prosrc)='cc6b9c5305aa722bf7a3c2dc21055f82' AND p.prosecdef AND p.proconfig=ARRAY['search_path=""'])
 OR (p.proname='powerhub_resolve_tenant_feature_policy' AND md5(p.prosrc)='8f609efa0067d3a003241f5d76544c60' AND NOT p.prosecdef AND p.proconfig=ARRAY['search_path=public, pg_temp']))
 AND NOT has_function_privilege('anon',p.oid,'EXECUTE') AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE') AND has_function_privilege('service_role',p.oid,'EXECUTE'))<>3
 THEN RAISE EXCEPTION 'outer subscriber composition catalog metadata mismatch'; END IF;
END $verify$;
SQL
echo PR359_ACTUAL_SUBSCRIBER_COMPOSITION_CATALOG_CAPTURE_PASS

# The actual opening writer checks the journal before scope or intent.
# Characterize cross-mode and cross-tenant replay without leaking fixture
# state outside the test; the marker describes a defect, not acceptance.
sub_before="$(subscriber_fingerprint)"
collection_before="$(collection_fingerprint)"
settings_before="$(settings_fingerprint)"
issuer_before="$(issuer_fingerprint)"
offline_before="$(offline_fingerprint)"
run_sql <<SQL
DO \$verify\$ DECLARE first_result record; replay_result record; existing_id bigint; BEGIN
 SELECT id INTO STRICT existing_id FROM public.subscribers WHERE tenant_id=10 AND site_id=100 AND client_operation_id='$online_fp_op';
 SELECT * INTO replay_result FROM public.powerhub_create_subscriber_with_opening_reading(20,200,1,'changed opening intent','0590000099',NULL,NULL,'commercial','$online_fp_op',0,99,now(),NULL,NULL,true);
 IF replay_result.subscriber_id IS DISTINCT FROM existing_id OR replay_result.replayed IS DISTINCT FROM true OR replay_result.opening_reading_id IS NOT NULL
 THEN RAISE EXCEPTION 'opening cross-scope/cross-mode gap characterization changed'; END IF;
 BEGIN
  SELECT * INTO first_result FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,'PR359 actual opening','0590000085',NULL,NULL,'residential','35900000-0000-4000-8000-000000000064',0,10.25,'2026-11-30T12:00:00Z',NULL,NULL,true);
  IF first_result.replayed IS DISTINCT FROM false OR first_result.opening_reading_status IS DISTINCT FROM 'approved' OR NOT EXISTS(SELECT 1 FROM public.meter_readings m WHERE m.id=first_result.opening_reading_id AND m.subscriber_id=first_result.subscriber_id AND m.tenant_id=10 AND m.reading_value=10.25 AND m.is_opening_baseline AND m.consumption_kwh=0)
  THEN RAISE EXCEPTION 'actual opening composition mismatch'; END IF;
  SELECT * INTO replay_result FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,'PR359 changed opening','0590000099',NULL,NULL,'commercial','35900000-0000-4000-8000-000000000064',0,99,'2026-11-30T12:00:00Z',NULL,NULL,false);
  IF replay_result.subscriber_id IS DISTINCT FROM first_result.subscriber_id OR replay_result.opening_reading_id IS DISTINCT FROM first_result.opening_reading_id OR replay_result.replayed IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'opening changed payload gap characterization changed'; END IF;
  RAISE EXCEPTION 'PR359_RESTORE_OPENING_CHARACTERIZATION' USING ERRCODE='P3591';
 EXCEPTION WHEN SQLSTATE 'P3591' THEN IF SQLERRM<>'PR359_RESTORE_OPENING_CHARACTERIZATION' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(subscriber_fingerprint)" == "$sub_before" && "$(collection_fingerprint)" == "$collection_before" && "$(settings_fingerprint)" == "$settings_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(offline_fingerprint)" == "$offline_before" ]]
echo PR359_ACTUAL_OPENING_CROSS_SCOPE_AND_PAYLOAD_REPLAY_GAP_REPRODUCED

# The actual deposit composition delegates to the inner subscriber and
# receipt fingerprints, but has no immutable binding between their keys.
# Show that an existing plain subscriber operation can be composed with
# two distinct fresh deposit operations; exact deposit replay is still safe.
run_sql <<SQL
DO \$verify\$ DECLARE first_result record; replay_result record; second_result record; BEGIN
 BEGIN
  SELECT * INTO first_result FROM public.powerhub_create_subscriber_with_security_deposit(10,100,1,'PR359 online immutable','0590000084',NULL,'original online address','residential','$online_fp_op',0,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,1,$settings_id,'cash','PR359-COMPOSE-DEPOSIT-A',NULL,'35900000-0000-4000-8000-000000000065');
  SELECT * INTO replay_result FROM public.powerhub_create_subscriber_with_security_deposit(10,100,1,'PR359 online immutable','0590000084',NULL,'original online address','residential','$online_fp_op',0,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,1,$settings_id,'cash','PR359-COMPOSE-DEPOSIT-A',NULL,'35900000-0000-4000-8000-000000000065');
  SELECT * INTO second_result FROM public.powerhub_create_subscriber_with_security_deposit(10,100,1,'PR359 online immutable','0590000084',NULL,'original online address','residential','$online_fp_op',0,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,2,$settings_id,'cash','PR359-COMPOSE-DEPOSIT-B',NULL,'35900000-0000-4000-8000-000000000066');
  IF first_result.replayed IS DISTINCT FROM true OR replay_result.security_deposit_payment_id IS DISTINCT FROM first_result.security_deposit_payment_id OR second_result.subscriber_id IS DISTINCT FROM first_result.subscriber_id OR second_result.security_deposit_payment_id IS NOT DISTINCT FROM first_result.security_deposit_payment_id
  OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=10 AND l.subscriber_id=first_result.subscriber_id AND l.balance_type='security_deposit' AND l.entry_type='receipt' AND l.payment_id IN(first_result.security_deposit_payment_id,second_result.security_deposit_payment_id))<>2
  THEN RAISE EXCEPTION 'outer deposit binding gap characterization changed'; END IF;
  RAISE EXCEPTION 'PR359_RESTORE_DEPOSIT_CHARACTERIZATION' USING ERRCODE='P3591';
 EXCEPTION WHEN SQLSTATE 'P3591' THEN IF SQLERRM<>'PR359_RESTORE_DEPOSIT_CHARACTERIZATION' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(subscriber_fingerprint)" == "$sub_before" && "$(collection_fingerprint)" == "$collection_before" && "$(settings_fingerprint)" == "$settings_before" && "$(issuer_fingerprint)" == "$issuer_before" && "$(offline_fingerprint)" == "$offline_before" ]]
echo PR359_ACTUAL_SUBSCRIBER_DEPOSIT_OUTER_BINDING_GAP_REPRODUCED

# Independent outer candidates; both original definitions and metadata restored.
outer_filter="n.nspname='public' AND p.proname IN ('powerhub_create_subscriber_with_opening_reading','powerhub_create_subscriber_with_security_deposit')"
outer_defs="SELECT pg_get_functiondef(p.oid)||';' FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE $outer_filter ORDER BY p.oid;"
outer_meta="SELECT md5(jsonb_agg(jsonb_build_array(p.oid,p.proowner,p.proacl,p.proconfig,p.prosecdef,p.provolatile,p.proparallel,p.proisstrict,p.proleakproof,p.proargnames,p.proargtypes::text,p.prorettype,p.proretset,p.procost,p.prorows) ORDER BY p.oid)::text) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE $outer_filter;"
printf '%s\n' "$outer_defs" | run_sql >"$tmp/outer-original.sql"
outer_meta_before="$(printf '%s\n' "$outer_meta" | run_sql)"
run_sql < supabase/tests/fixtures/pr359_subscriber_composition_candidate_20261130.sql
[[ "$(printf '%s\n' "$outer_meta" | run_sql)" == "$outer_meta_before" ]]
run_sql <<'SQL'
UPDATE public.platform_settings SET value=jsonb_set(value,'{packages,0,includedSubscribers}',to_jsonb((SELECT count(*)+10 FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL))) WHERE setting_key='subscription_package_catalog';
SQL
composition_fingerprint() {
 run_sql <<'SQL'
SELECT md5(jsonb_build_array(
 (SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) FROM public.meter_readings m),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.audit_logs a),
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.id) FROM public.subscribers s),
 (SELECT jsonb_agg(to_jsonb(o) ORDER BY o.id) FROM public.offline_sync_operations o)
)::text);
SQL
}
composition_state() {
 printf '%s|%s|%s|%s\n' "$(composition_fingerprint)" "$(collection_fingerprint)" "$(settings_fingerprint)" "$(offline_fingerprint)"
}
open_op="35900000-0000-4000-8000-000000000067"
open_create="SELECT subscriber_id::text||'|'||opening_reading_id::text||'|'||replayed::text FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,'PR359 opening immutable','0590000086',NULL,NULL,'residential','$open_op',0,11.25,'2026-11-30T12:00:00Z','photo-original','abc123',true);"
outer_before="$(composition_state)"
wait_pair "$(wrap_receive "$open_create")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(composition_state)" == "$outer_before" ]]
wait_pair "$(wrap_receive "$open_create")" "$open_create" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
outer_before="$(composition_state)"
run_sql <<SQL
DO \$verify\$ DECLARE r record; sid bigint; rid bigint; BEGIN
 SELECT o.entity_id,(o.response->>'openingReadingId')::bigint INTO STRICT sid,rid FROM public.offline_sync_operations o WHERE o.user_id=1 AND o.client_operation_id='$open_op' AND o.request_fingerprint LIKE 'subscriber-opening-v1:%';
 SELECT * INTO r FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,' PR359 opening immutable ','0590000086','',NULL,'residential','$open_op',999,11.250,'2026-11-30T14:00:00+02:00','photo-retry','abc123',true);
 IF r.subscriber_id IS DISTINCT FROM sid OR r.opening_reading_id IS DISTINCT FROM rid OR r.replayed IS DISTINCT FROM true OR NOT EXISTS(SELECT 1 FROM public.meter_readings m WHERE m.id=rid AND m.image_key='photo-original' AND m.is_opening_baseline) THEN RAISE EXCEPTION 'opening normalized replay mismatch'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_opening_reading(20,200,1,'PR359 opening immutable','0590000086',NULL,NULL,'residential','$open_op',0,11.25,'2026-11-30T12:00:00Z','photo-original','abc123',true);
  RAISE EXCEPTION 'opening cross-tenant accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,'PR359 opening immutable','0590000086',NULL,NULL,'residential','$open_op',0,11.26,'2026-11-30T12:00:00Z','photo-original','abc123',true);
  RAISE EXCEPTION 'opening value changed accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,'PR359 opening immutable','0590000086',NULL,NULL,'residential','$open_op',0,11.25,'2026-11-30T12:00:00Z','photo-original','changed',true);
  RAISE EXCEPTION 'opening hash changed accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber(10,100,1,'PR359 opening immutable','0590000086',NULL,NULL,'residential','$open_op',999);
  RAISE EXCEPTION 'plain accepted opening operation';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_OPENING_IMMUTABLE_FINGERPRINT_CANDIDATE_PASS

compound_op="35900000-0000-4000-8000-000000000068"
deposit_op="35900000-0000-4000-8000-000000000069"
compound_create="SELECT subscriber_id::text||'|'||opening_reading_id::text||'|'||security_deposit_payment_id::text||'|'||replayed::text FROM public.powerhub_create_subscriber_with_security_deposit(10,100,1,'PR359 compound immutable','0590000087',NULL,NULL,'residential','$compound_op',0,12.5,'2026-11-30T12:00:00Z',NULL,NULL,true,NULL,NULL,NULL,3,$settings_id,'cash','PR359-COMPOUND-VALID',NULL,'$deposit_op');"
outer_before="$(composition_state)"
# Force failure in actual receipt after subscriber/opening insert.
run_sql <<SQL
DO \$verify\$ BEGIN
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_security_deposit(10,100,1,'PR359 compound immutable','0590000087',NULL,NULL,'residential','$compound_op',0,12.5,'2026-11-30T12:00:00Z',NULL,NULL,true,NULL,NULL,NULL,3,-1,'cash','PR359-COMPOUND-VALID',NULL,'$deposit_op');
  RAISE EXCEPTION 'invalid account accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'COMPANY_ACCOUNT_NOT_FOUND' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(composition_state)" == "$outer_before" ]]
wait_pair "$(wrap_receive "$compound_create")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(composition_state)" == "$outer_before" ]]
wait_pair "$(wrap_receive "$compound_create")" "$compound_create" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
outer_before="$(composition_state)"
run_sql <<SQL
DO \$verify\$ DECLARE o record; BEGIN
 SELECT * INTO STRICT o FROM public.offline_sync_operations WHERE user_id=1 AND client_operation_id='$compound_op' AND request_fingerprint LIKE 'subscriber-deposit-v1:%';
 IF (SELECT count(*) FROM public.payments p JOIN public.account_transactions t ON t.related_payment_id=p.id JOIN public.subscriber_balance_ledger l ON l.payment_id=p.id
  WHERE p.id=(o.response->>'securityDepositPaymentId')::bigint AND p.subscriber_id=o.entity_id AND p.tenant_id=10 AND p.site_id=100 AND p.amount=3 AND p.payment_purpose='security_deposit' AND t.account_id=$settings_id AND t.amount=3 AND l.balance_type='security_deposit' AND l.amount=3)<>1
 THEN RAISE EXCEPTION 'compound financial effect mismatch'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_security_deposit(10,100,1,'PR359 compound immutable','0590000087',NULL,NULL,'residential','$compound_op',0,12.5,'2026-11-30T12:00:00Z',NULL,NULL,true,NULL,NULL,NULL,4,$settings_id,'cash','PR359-COMPOUND-CHANGED',NULL,'35900000-0000-4000-8000-000000000070');
  RAISE EXCEPTION 'changed deposit accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,'PR359 compound immutable','0590000087',NULL,NULL,'residential','$compound_op',0,12.5,'2026-11-30T12:00:00Z',NULL,NULL,true);
  RAISE EXCEPTION 'opening accepted compound operation';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_security_deposit(10,100,1,'PR359 online immutable','0590000084',NULL,'original online address','residential','$online_fp_op',0,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,1,$settings_id,'cash','PR359-COMPOUND-PLAIN',NULL,'35900000-0000-4000-8000-000000000071');
  RAISE EXCEPTION 'compound accepted plain operation';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(composition_state)" == "$outer_before" ]]
[[ "$(printf '%s\n' "$compound_create" | run_sql)" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_OPENING_DEPOSIT_IMMUTABLE_ATOMIC_CANDIDATE_PASS

# A scoped replay preflight can validate a stored compound response even at
# quota, but cannot authorize a fresh create outside the atomic outer writer.
outer_before="$(composition_state)"
run_sql < supabase/tests/fixtures/pr359_subscriber_replay_verifier_candidate_20261201.sql
run_sql <<SQL
BEGIN;
UPDATE public.platform_settings SET value=jsonb_set(value,'{packages,0,includedSubscribers}',
 to_jsonb((SELECT count(*) FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL)))
 WHERE setting_key='subscription_package_catalog';
DO \$verify\$ DECLARE o record; answer jsonb; legacy_key uuid := '35900000-0000-4000-8000-000000000099'; BEGIN
 SELECT * INTO STRICT o FROM public.offline_sync_operations
  WHERE user_id=1 AND client_operation_id='$compound_op';
 SELECT public.pr359_verify_subscriber_deposit_replay_candidate(
  10,100,1,'PR359 compound immutable','0590000087',NULL,NULL,'residential','$compound_op',
  12.5,'2026-11-30T12:00:00Z',NULL,true,NULL,NULL,NULL,3,$settings_id,
  'cash','PR359-COMPOUND-VALID',NULL,'$deposit_op') INTO answer;
 IF answer IS DISTINCT FROM o.response THEN RAISE EXCEPTION 'exact compound replay at quota failed'; END IF;
 -- The original immutable intent is independent of decimal scale, UTC
 -- offset spelling, optional blank fields, and surrounding name/phone space.
 SELECT public.pr359_verify_subscriber_deposit_replay_candidate(
  10,100,1,' PR359 compound immutable ',' 0590000087 ','',' ','residential','$compound_op',
  12.500,'2026-11-30T14:00:00+02:00',' ',true,NULL,NULL,NULL,3.000,$settings_id,
  'cash','PR359-COMPOUND-VALID',NULL,'$deposit_op') INTO answer;
 IF answer IS DISTINCT FROM o.response THEN RAISE EXCEPTION 'normalized compound replay at quota failed'; END IF;
 SELECT public.pr359_verify_subscriber_deposit_replay_candidate(
  10,100,1,'fresh operation','0590000087',NULL,NULL,'residential',
  '35900000-0000-4000-8000-000000000098',12.5,'2026-11-30T12:00:00Z',
  NULL,true,NULL,NULL,NULL,3,$settings_id,'cash','PR359-COMPOUND-VALID',NULL,
  '35900000-0000-4000-8000-000000000097') INTO answer;
 IF answer IS NOT NULL THEN RAISE EXCEPTION 'fresh operation passed replay verifier'; END IF;
 BEGIN
  PERFORM public.pr359_verify_subscriber_deposit_replay_candidate(
   10,100,1,'changed full name','0590000087',NULL,NULL,'residential','$compound_op',
   12.5,'2026-11-30T12:00:00Z',NULL,true,NULL,NULL,NULL,3,$settings_id,
   'cash','PR359-COMPOUND-VALID',NULL,'$deposit_op');
  RAISE EXCEPTION 'changed compound intent accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF;
 END;
 BEGIN
  PERFORM public.pr359_verify_subscriber_deposit_replay_candidate(
   10,100,1,'PR359 compound immutable','0590000087',NULL,NULL,'residential','$compound_op',
   12.5,'2026-11-30T12:00:00Z','changed-image-hash',true,NULL,NULL,NULL,3,$settings_id,
   'cash','PR359-COMPOUND-VALID',NULL,'$deposit_op');
  RAISE EXCEPTION 'changed opening image accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF;
 END;
 BEGIN
  PERFORM public.pr359_verify_subscriber_deposit_replay_candidate(
   10,200,1,'PR359 compound immutable','0590000087',NULL,NULL,'residential','$compound_op',
   12.5,'2026-11-30T12:00:00Z',NULL,true,NULL,NULL,NULL,3,$settings_id,
   'cash','PR359-COMPOUND-VALID',NULL,'$deposit_op');
  RAISE EXCEPTION 'cross-site replay accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF;
 END;
 BEGIN
  PERFORM public.pr359_verify_subscriber_deposit_replay_candidate(
   10,100,1,'PR359 compound immutable','0590000087',NULL,NULL,'residential','$compound_op',
   12.5,'2026-11-30T12:00:00Z',NULL,true,NULL,NULL,NULL,4,$settings_id,
   'cash','PR359-COMPOUND-VALID',NULL,'$deposit_op');
  RAISE EXCEPTION 'changed deposit amount accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF;
 END;
 INSERT INTO public.offline_sync_operations(tenant_id,site_id,user_id,client_operation_id,
  operation_type,entity_type,entity_id,response,request_fingerprint)
 VALUES(10,100,1,legacy_key::text,'subscriber_create','subscriber',o.entity_id,o.response,NULL);
 BEGIN
  PERFORM public.pr359_verify_subscriber_deposit_replay_candidate(
   10,100,1,'PR359 compound immutable','0590000087',NULL,NULL,'residential',legacy_key,
   12.5,'2026-11-30T12:00:00Z',NULL,true,NULL,NULL,NULL,3,$settings_id,
   'cash','PR359-COMPOUND-VALID',NULL,'$deposit_op');
  RAISE EXCEPTION 'legacy journal without immutable intent accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN
  IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF;
 END;
END \$verify\$;
ROLLBACK;
DROP FUNCTION public.pr359_verify_subscriber_deposit_replay_candidate(
 bigint,bigint,bigint,text,text,text,text,text,uuid,numeric,timestamptz,text,
 boolean,uuid,uuid,text,numeric,bigint,text,text,text,uuid);
SQL
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_SUBSCRIBER_COMPOUND_REPLAY_PREFLIGHT_CANDIDATE_PASS
echo PR359_SUBSCRIBER_COMPOUND_NORMALIZED_REPLAY_STATE_CANDIDATE_PASS

# Offline compound branch: rollback after claim and exact replay after commit.
offline_compound_op="35900000-0000-4000-8000-000000000072"
offline_deposit_op="35900000-0000-4000-8000-000000000073"
offline_compound="SELECT subscriber_id::text||'|'||subscriber_no||'|'||security_deposit_payment_id::text||'|'||replayed::text FROM public.powerhub_create_subscriber_with_security_deposit(10,100,1,'PR359 offline compound','0590000088',NULL,NULL,'residential','$offline_compound_op',0,NULL,NULL,NULL,NULL,false,'$sub_device','$sub_grant','700004',2,$settings_id,'cash','PR359-OFFLINE-COMPOUND',NULL,'$offline_deposit_op');"
outer_before="$(composition_state)"
wait_pair "$(wrap_receive "$offline_compound")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(composition_state)" == "$outer_before" ]]
wait_pair "$(wrap_receive "$offline_compound")" "$offline_compound" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|SUB-700004\|[1-9][0-9]*\|true$ ]]
outer_before="$(composition_state)"
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.powerhub_offline_number_claims c WHERE c.grant_id='$sub_grant' AND c.number_value=700004 AND c.client_operation_id='$offline_compound_op')<>1 THEN RAISE EXCEPTION 'offline compound claim mismatch'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,'$sub_device','$sub_grant','700004','PR359 offline compound','0590000088',NULL,NULL,'residential','$offline_compound_op');
  RAISE EXCEPTION 'offline plain accepted compound operation';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_OFFLINE_SUBSCRIBER_DEPOSIT_ATOMIC_CANDIDATE_PASS

# Exercise the remaining online deposit-only branch, with actual receipt.
plain_deposit_sub_op="35900000-0000-4000-8000-000000000074"
plain_deposit_pay_op="35900000-0000-4000-8000-000000000075"
plain_deposit_args="10,100,1,'PR359 online deposit only','0590000089',NULL,NULL,'residential','$plain_deposit_sub_op',0,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL"
plain_deposit_create="SELECT subscriber_id::text||'|'||security_deposit_payment_id::text||'|'||replayed::text FROM public.powerhub_create_subscriber_with_security_deposit($plain_deposit_args,4,$settings_id,'cash','PR359-ONLINE-DEPOSIT-ONLY','original reference','$plain_deposit_pay_op');"
outer_before="$(composition_state)"
wait_pair "$(wrap_receive "$plain_deposit_create")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(composition_state)" == "$outer_before" ]]
wait_pair "$(wrap_receive "$plain_deposit_create")" "$plain_deposit_create" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
outer_before="$(composition_state)"
run_sql <<SQL
DO \$verify\$ DECLARE o record; v record; BEGIN
 SELECT * INTO STRICT o FROM public.offline_sync_operations WHERE user_id=1 AND client_operation_id='$plain_deposit_sub_op' AND request_fingerprint LIKE 'subscriber-deposit-v1:%';
 IF o.response->>'openingReadingId' IS NOT NULL OR EXISTS(SELECT 1 FROM public.meter_readings m WHERE m.subscriber_id=o.entity_id)
 OR (SELECT count(*) FROM public.payments p JOIN public.account_transactions t ON t.related_payment_id=p.id AND t.tenant_id=p.tenant_id JOIN public.subscriber_balance_ledger l ON l.payment_id=p.id AND l.tenant_id=p.tenant_id WHERE p.id=(o.response->>'securityDepositPaymentId')::bigint AND p.subscriber_id=o.entity_id AND p.tenant_id=10 AND p.site_id=100 AND p.amount=4 AND p.payment_purpose='security_deposit' AND t.account_id=$settings_id AND t.amount=4 AND l.balance_type='security_deposit' AND l.entry_type='receipt' AND l.amount=4)<>1 THEN
  RAISE EXCEPTION 'online deposit-only effect mismatch';
 END IF;
 FOR v IN SELECT * FROM (VALUES
   (5::numeric,$settings_id::bigint,'cash'::text,'PR359-ONLINE-DEPOSIT-ONLY'::text,'original reference'::text,'$plain_deposit_pay_op'::uuid),
   (4,-1,'cash','PR359-ONLINE-DEPOSIT-ONLY','original reference','$plain_deposit_pay_op'),
   (4,$settings_id,'card','PR359-ONLINE-DEPOSIT-ONLY','original reference','$plain_deposit_pay_op'),
   (4,$settings_id,'cash','PR359-ONLINE-DEPOSIT-OTHER','original reference','$plain_deposit_pay_op'),
   (4,$settings_id,'cash','PR359-ONLINE-DEPOSIT-ONLY','changed reference','$plain_deposit_pay_op'),
   (4,$settings_id,'cash','PR359-ONLINE-DEPOSIT-ONLY','original reference','35900000-0000-4000-8000-000000000076')
 ) AS variants(amount,account_id,method,payment_no,reference_no,operation_id) LOOP
  BEGIN
   PERFORM * FROM public.powerhub_create_subscriber_with_security_deposit($plain_deposit_args,v.amount,v.account_id,v.method,v.payment_no,v.reference_no,v.operation_id);
   RAISE EXCEPTION 'online deposit-only accepted changed field';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
 END LOOP;
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber(10,100,1,'PR359 online deposit only','0590000089',NULL,NULL,'residential','$plain_deposit_sub_op',0);
  RAISE EXCEPTION 'plain creation accepted deposit-only operation';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(printf '%s\n' "$plain_deposit_create" | run_sql)" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_ONLINE_SUBSCRIBER_DEPOSIT_ONLY_IMMUTABLE_CANDIDATE_PASS

# Characterize quota/feature divergence, not an invented release policy.
# Opening uses feature-policy limits; plain/numbered writers use the catalog
# subscriber quota. Both sources are actual captured functions.
outer_before="$(composition_state)"
run_sql <<'SQL'
DO $verify$ DECLARE n integer; r record; BEGIN
 SELECT count(*)::integer INTO n FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL;
 BEGIN
  UPDATE public.platform_settings SET value=jsonb_set(value,'{packages,0,includedSubscribers}',to_jsonb(n)) WHERE setting_key='subscription_package_catalog';
  UPDATE public.package_feature_policies SET default_limit=n+1 WHERE package_code='pr359-subscriber-quota' AND feature_key='subscriber_management';
  IF public.powerhub_effective_tenant_quota(10,'subscribers') IS DISTINCT FROM n
    OR (SELECT effective_limit FROM public.powerhub_resolve_tenant_feature_policy(10,'subscriber_management')) IS DISTINCT FROM n+1 THEN RAISE EXCEPTION 'quota divergence fixture mismatch'; END IF;
  BEGIN
   PERFORM * FROM public.powerhub_create_subscriber(10,100,1,'PR359 quota plain','0590000090',NULL,NULL,'residential','35900000-0000-4000-8000-000000000077',999999);
   RAISE EXCEPTION 'plain accepted exhausted catalog quota';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
  SELECT * INTO r FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,'PR359 quota opening','0590000090',NULL,NULL,'residential','35900000-0000-4000-8000-000000000078',0,10,'2026-11-30T12:00:00Z',NULL,NULL,true);
  IF r.replayed IS DISTINCT FROM false OR r.opening_reading_id IS NULL THEN RAISE EXCEPTION 'opening quota divergence characterization changed'; END IF;
  RAISE EXCEPTION 'PR359_RESTORE_QUOTA_DIVERGENCE' USING ERRCODE='P3591';
 EXCEPTION WHEN SQLSTATE 'P3591' THEN IF SQLERRM<>'PR359_RESTORE_QUOTA_DIVERGENCE' THEN RAISE; END IF; END;
 BEGIN
  UPDATE public.platform_settings SET value=jsonb_set(value,'{packages,0,includedSubscribers}',to_jsonb(n+1)) WHERE setting_key='subscription_package_catalog';
  INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode) VALUES(10,'subscriber_management','disabled','inherit');
  BEGIN
   PERFORM * FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,'PR359 disabled opening','0590000090',NULL,NULL,'residential','35900000-0000-4000-8000-000000000079',0,10,'2026-11-30T12:00:00Z',NULL,NULL,true);
   RAISE EXCEPTION 'opening accepted disabled feature';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_FEATURE_DISABLED' THEN RAISE; END IF; END;
  SELECT * INTO r FROM public.powerhub_create_subscriber(10,100,1,'PR359 disabled plain','0590000090',NULL,NULL,'residential','35900000-0000-4000-8000-000000000080',0);
  IF r.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'plain feature divergence characterization changed'; END IF;
  RAISE EXCEPTION 'PR359_RESTORE_FEATURE_DIVERGENCE' USING ERRCODE='P3591';
 EXCEPTION WHEN SQLSTATE 'P3591' THEN IF SQLERRM<>'PR359_RESTORE_FEATURE_DIVERGENCE' THEN RAISE; END IF; END;
END $verify$;
SQL
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_ACTUAL_SUBSCRIBER_QUOTA_FEATURE_POLICY_DIVERGENCE_REPRODUCED
echo PR359_SUBSCRIBER_QUOTA_FEATURE_PARITY_APPROVED=FALSE

# Legacy audit reconstruction experiment: exact original intent can be
# recovered from a uniquely bound create audit, not the mutable subscriber.
# This is a rolled-back fixture experiment, never a hosted backfill.
outer_before="$(composition_state)"
run_sql <<SQL
DO \$verify\$ DECLARE o record; a record; r record; recovered text; BEGIN
 SELECT * INTO STRICT o FROM public.offline_sync_operations WHERE tenant_id=10 AND site_id=100 AND user_id=1 AND client_operation_id='$online_op' AND operation_type='subscriber_create' AND request_fingerprint IS NULL;
 SELECT * INTO STRICT a FROM public.audit_logs x WHERE x.tenant_id=o.tenant_id AND x.site_id=o.site_id AND x.user_id=o.user_id AND x.entity_type='subscriber' AND x.entity_id=o.entity_id::text AND x.action='create'
 AND x.after_data->>'clientOperationId'=o.client_operation_id AND x.after_data->>'subscriberNo'=o.response->>'subscriberNo'
 AND x.after_data ?& array['fullName','phone','whatsappNumber','address','subscriptionType','subscriberNo'];
 IF o.response->>'id' IS DISTINCT FROM o.entity_id::text OR a.after_data ? 'offlineNumberGrantId' OR EXISTS(SELECT 1 FROM public.powerhub_offline_number_claims c WHERE c.client_operation_id=o.client_operation_id) THEN RAISE EXCEPTION 'legacy audit is not unambiguous online intent'; END IF;
 recovered:='subscriber-online-v1:'||encode(sha256(convert_to(jsonb_build_array(
   o.tenant_id,o.site_id,o.user_id,o.client_operation_id::uuid,trim(a.after_data->>'fullName'),trim(a.after_data->>'phone'),
   nullif(trim(a.after_data->>'whatsappNumber'),''),nullif(trim(a.after_data->>'address'),''),a.after_data->>'subscriptionType')::text,'UTF8')),'hex');
 BEGIN
  UPDATE public.offline_sync_operations SET request_fingerprint=recovered WHERE id=o.id AND request_fingerprint IS NULL;
  UPDATE public.subscribers SET full_name='PR359 changed legacy subscriber after creation' WHERE id=o.entity_id;
  SELECT * INTO r FROM public.powerhub_create_subscriber(10,100,1,'PR359 online subscriber','0590000082',NULL,NULL,'residential','$online_op',0);
  IF r.subscriber_id IS DISTINCT FROM o.entity_id OR r.replayed IS DISTINCT FROM true THEN RAISE EXCEPTION 'legacy reconstructed original replay mismatch'; END IF;
  BEGIN
   PERFORM * FROM public.powerhub_create_subscriber(10,100,1,'PR359 changed legacy subscriber after creation','0590000082',NULL,NULL,'residential','$online_op',0);
   RAISE EXCEPTION 'legacy replay accepted current mutable subscriber';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' THEN RAISE; END IF; END;
  RAISE EXCEPTION 'PR359_RESTORE_LEGACY_RECONSTRUCTION' USING ERRCODE='P3591';
 EXCEPTION WHEN SQLSTATE 'P3591' THEN IF SQLERRM<>'PR359_RESTORE_LEGACY_RECONSTRUCTION' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_LEGACY_ONLINE_AUDIT_RECONSTRUCTION_EXPERIMENT_PASS

# Actual quota summary includes archived rows, unlike the creation writers.
run_sql < supabase/tests/fixtures/pr359_quota_summary_catalog_20261201.sql
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid='public.powerhub_subscriber_quota_summary(bigint)'::regprocedure
  AND md5(p.prosrc)='65281ffa34274c72d37ba34913d915d3' AND NOT p.prosecdef
  AND p.proconfig=ARRAY['search_path=public, pg_temp'] AND NOT has_function_privilege('anon',p.oid,'EXECUTE')
  AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE') AND has_function_privilege('service_role',p.oid,'EXECUTE'))
 THEN RAISE EXCEPTION 'quota summary capture drift'; END IF;
END $verify$;
SQL
outer_before="$(composition_state)"
run_sql <<SQL
DO \$verify\$ DECLARE n integer; total integer; r record; BEGIN
 BEGIN
  UPDATE public.subscribers SET archived_at=now() WHERE tenant_id=10 AND client_operation_id='$plain_deposit_sub_op';
  IF NOT FOUND THEN RAISE EXCEPTION 'quota archived fixture missing'; END IF;
  SELECT count(*)::integer,count(*) FILTER(WHERE archived_at IS NULL)::integer INTO total,n FROM public.subscribers WHERE tenant_id=10;
  UPDATE public.platform_settings SET value=jsonb_set(value,'{packages,0,includedSubscribers}',to_jsonb(n+1)) WHERE setting_key='subscription_package_catalog';
  SELECT * INTO STRICT r FROM public.powerhub_subscriber_quota_summary(10);
  IF total<=n OR r.current_count IS DISTINCT FROM total OR r.quota_limit IS DISTINCT FROM n+1 OR r.current_count<r.quota_limit THEN RAISE EXCEPTION 'archived quota divergence fixture mismatch'; END IF;
  SELECT * INTO r FROM public.powerhub_create_subscriber(10,100,1,'PR359 archived quota difference','0590000091',NULL,NULL,'residential','35900000-0000-4000-8000-000000000081',0);
  IF r.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'archive count divergence changed'; END IF;
  RAISE EXCEPTION 'PR359_RESTORE_ARCHIVED_QUOTA' USING ERRCODE='P3591';
 EXCEPTION WHEN SQLSTATE 'P3591' THEN IF SQLERRM<>'PR359_RESTORE_ARCHIVED_QUOTA' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_ACTUAL_QUOTA_SUMMARY_ARCHIVED_COUNT_DIVERGENCE_REPRODUCED

# Disposable summary parity candidate follows the existing nonarchived writer
# count, without deciding whether that is the final product quota policy.
run_sql <<'SQL'
DO $patch$ DECLARE d text; old text:='where s.tenant_id = p_tenant_id'; BEGIN
 IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'disposable quota candidate only'; END IF;
 d:=pg_get_functiondef('public.powerhub_subscriber_quota_summary(bigint)'::regprocedure);
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'quota count anchor drift'; END IF;
 EXECUTE replace(d,old,old||' and s.archived_at is null');
END $patch$;
SQL
outer_before="$(composition_state)"
run_sql <<SQL
DO \$verify\$ DECLARE n integer; r record; BEGIN
 BEGIN
  UPDATE public.subscribers SET archived_at=now() WHERE tenant_id=10 AND client_operation_id='$plain_deposit_sub_op';
  IF NOT FOUND THEN RAISE EXCEPTION 'archived subscriber fixture absent'; END IF;
  SELECT count(*)::integer INTO n FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL;
  UPDATE public.platform_settings SET value=jsonb_set(value,'{packages,0,includedSubscribers}',to_jsonb(n+1)) WHERE setting_key='subscription_package_catalog';
  SELECT * INTO STRICT r FROM public.powerhub_subscriber_quota_summary(10);
  IF r.current_count IS DISTINCT FROM n OR r.quota_limit IS DISTINCT FROM n+1 THEN RAISE EXCEPTION 'summary parity headroom mismatch'; END IF;
  SELECT * INTO r FROM public.powerhub_create_subscriber(10,100,1,'PR359 summary parity','0590000092',NULL,NULL,'residential','35900000-0000-4000-8000-000000000083',0);
  IF r.replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'summary parity creation mismatch'; END IF;
  SELECT * INTO STRICT r FROM public.powerhub_subscriber_quota_summary(10);
  IF r.current_count IS DISTINCT FROM n+1 OR r.quota_limit IS DISTINCT FROM n+1 THEN RAISE EXCEPTION 'summary parity at capacity mismatch'; END IF;
  BEGIN
   PERFORM * FROM public.powerhub_create_subscriber(10,100,1,'PR359 summary quota reject','0590000093',NULL,NULL,'residential','35900000-0000-4000-8000-000000000084',999999);
   RAISE EXCEPTION 'summary parity allowed quota overrun';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
  SELECT * INTO r FROM public.powerhub_create_subscriber(10,100,1,'PR359 summary parity','0590000092',NULL,NULL,'residential','35900000-0000-4000-8000-000000000083',0);
  IF r.replayed IS DISTINCT FROM true THEN RAISE EXCEPTION 'summary parity rejected exact replay at capacity'; END IF;
  RAISE EXCEPTION 'PR359_RESTORE_QUOTA_PARITY' USING ERRCODE='P3591';
 EXCEPTION WHEN SQLSTATE 'P3591' THEN IF SQLERRM<>'PR359_RESTORE_QUOTA_PARITY' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(composition_state)" == "$outer_before" ]]
run_sql < supabase/tests/fixtures/pr359_quota_summary_catalog_20261201.sql
run_sql <<'SQL'
DO $verify$ BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid='public.powerhub_subscriber_quota_summary(bigint)'::regprocedure
  AND md5(p.prosrc)='65281ffa34274c72d37ba34913d915d3' AND NOT p.prosecdef
  AND p.proconfig=ARRAY['search_path=public, pg_temp'] AND NOT has_function_privilege('anon',p.oid,'EXECUTE')
  AND NOT has_function_privilege('authenticated',p.oid,'EXECUTE') AND has_function_privilege('service_role',p.oid,'EXECUTE'))
 THEN RAISE EXCEPTION 'quota summary restoration drift'; END IF;
END $verify$;
SQL
echo PR359_QUOTA_SUMMARY_NONARCHIVED_PARITY_CANDIDATE_PASS
echo PR359_SUBSCRIBER_ARCHIVE_QUOTA_POLICY_APPROVED=FALSE

# Exercise the captured actual bulk writer inside one disposable transaction.
# Rollback restores its original definition/ACL and all data. Subscriber number
# sequence gaps are nontransactional and intentionally not asserted away.
outer_before="$(composition_state)"
{
 printf 'BEGIN;\n'
 cat supabase/tests/fixtures/pr359_bulk_catalog_20261201.sql
 cat <<'SQL'
DO $verify$ DECLARE n integer; original record; r record; replay record; rows jsonb; BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid='public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)'::regprocedure
  AND md5(prosrc)='2dc244582d12de42e398746e93b753f8' AND prosecdef AND proconfig=ARRAY['search_path=public, pg_temp']
  AND NOT has_function_privilege('anon',oid,'EXECUTE') AND NOT has_function_privilege('authenticated',oid,'EXECUTE')
  AND has_function_privilege('service_role',oid,'EXECUTE')) THEN RAISE EXCEPTION 'bulk catalog capture drift'; END IF;
 -- Older synthetic financial subscribers may have no subscriber number.
 -- Select a populated, unambiguous subscriber number for the numbered-match test.
 SELECT s.id,s.subscriber_no INTO STRICT original FROM public.subscribers s
 WHERE s.tenant_id=10 AND s.site_id=100 AND s.archived_at IS NULL
   AND nullif(btrim(s.subscriber_no),'') IS NOT NULL
   AND (SELECT count(*) FROM public.subscribers x WHERE x.tenant_id=s.tenant_id AND x.site_id=s.site_id AND upper(x.subscriber_no)=upper(s.subscriber_no))=1
 ORDER BY s.id LIMIT 1;
 UPDATE public.subscribers SET archived_at=now() WHERE id=original.id;
 SELECT count(*)::integer INTO n FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL;
 UPDATE public.package_feature_policies SET default_limit=n+1 WHERE package_code='pr359-subscriber-quota' AND feature_key='subscriber_management';
 IF (SELECT effective_limit FROM public.powerhub_resolve_tenant_feature_policy(10,'subscriber_management')) IS DISTINCT FROM n+1
 THEN RAISE EXCEPTION 'bulk feature limit fixture mismatch'; END IF;
 rows:=jsonb_build_array(
  jsonb_build_object('sourceRow',91,'fullName','PR359 bulk headroom','phone','0590000191','subscriptionType','residential'),
  jsonb_build_object('sourceRow',92,'fullName','PR359 bulk overflow','phone','0590000192','subscriptionType','residential'));
 SELECT * INTO STRICT r FROM public.powerhub_bulk_upsert_subscribers(10,100,1,rows,false,999999,'pr359-bulk-quota-91','pr359-bulk-quota-fingerprint-91');
 IF r.replayed OR jsonb_array_length(r.created)<>1 OR jsonb_array_length(r.failed)<>1 OR jsonb_array_length(r.updated)<>0
  OR (SELECT count(*) FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL)<>n+1 THEN
  RAISE EXCEPTION 'bulk active-only count or feature limit divergence'; END IF;
 SELECT * INTO STRICT replay FROM public.powerhub_bulk_upsert_subscribers(10,100,1,rows,false,0,'pr359-bulk-quota-91','pr359-bulk-quota-fingerprint-91');
 IF NOT replay.replayed OR replay.created IS DISTINCT FROM r.created OR replay.failed IS DISTINCT FROM r.failed THEN
  RAISE EXCEPTION 'bulk replay at capacity divergence'; END IF;
 rows:=jsonb_build_array(jsonb_build_object('sourceRow',93,'fullName','PR359 archived bulk match','phone','0590000193','subscriberNo',original.subscriber_no,'subscriptionType','residential'));
 SELECT * INTO STRICT r FROM public.powerhub_bulk_upsert_subscribers(10,100,1,rows,true,0,'pr359-bulk-archived-93','pr359-bulk-archived-fingerprint-93');
 IF r.replayed OR jsonb_array_length(r.updated)<>1 OR jsonb_array_length(r.created)<>0 OR jsonb_array_length(r.failed)<>0
  OR (r.updated->0->>'id')::bigint IS DISTINCT FROM original.id
  OR NOT EXISTS(SELECT 1 FROM public.subscribers WHERE id=original.id AND archived_at IS NOT NULL AND full_name='PR359 archived bulk match') THEN
  RAISE EXCEPTION 'bulk archived match behavior changed'; END IF;
END $verify$;
SQL
 printf 'ROLLBACK;\n'
} | run_sql
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_ACTUAL_BULK_QUOTA_AND_ARCHIVED_MATCH_CHARACTERIZED
echo PR359_BULK_QUOTA_POLICY_APPROVED=FALSE

# Test the delegated archived-identity policy against the captured bulk body,
# separately from the historical characterization. No release DDL.
outer_before="$(composition_state)"
{
 printf 'BEGIN;\n'
 cat supabase/tests/fixtures/pr359_bulk_catalog_20261201.sql
 cat <<'SQL'
DO $patch$ DECLARE d text; anchor text:='    if req is not null then'; replacement text; BEGIN
 IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'disposable bulk candidate only'; END IF;
 d:=pg_get_functiondef('public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)'::regprocedure);
 IF (length(d)-length(replace(d,anchor,'')))/length(anchor)<>1 THEN RAISE EXCEPTION 'bulk match anchor drift'; END IF;
 replacement:=$body$    -- Ambiguous archived identities require explicit lifecycle reconciliation.
    if exists(select 1 from public.subscribers
      where tenant_id=p_tenant_id and site_id=p_site_id and archived_at is not null
        and ((req is not null and upper(subscriber_no)=req)
          or (req is null and lower(trim(full_name))=lower(f) and phone=ph))) then
      out_failed:=out_failed||jsonb_build_array(jsonb_build_object('sourceRow',n,'fullName',f,'reason','المشترك مؤرشف؛ يلزم مراجعته أو استعادته صراحة.'));
      continue;
    end if;
    if req is not null then$body$;
 d:=replace(d,anchor,replacement);
 -- Explicitly restrict ordinary matching to nonarchived records.
 IF (length(d)-length(replace(d,'where tenant_id=p_tenant_id and site_id=p_site_id and upper(subscriber_no)=req','')))/length('where tenant_id=p_tenant_id and site_id=p_site_id and upper(subscriber_no)=req')<>1
 OR (length(d)-length(replace(d,'where tenant_id=p_tenant_id and site_id=p_site_id and lower(trim(full_name))=lower(f) and phone=ph','')))/length('where tenant_id=p_tenant_id and site_id=p_site_id and lower(trim(full_name))=lower(f) and phone=ph')<>1
 THEN RAISE EXCEPTION 'bulk identity anchor drift'; END IF;
 d:=replace(d,'where tenant_id=p_tenant_id and site_id=p_site_id and upper(subscriber_no)=req','where tenant_id=p_tenant_id and site_id=p_site_id and archived_at is null and upper(subscriber_no)=req');
 d:=replace(d,'where tenant_id=p_tenant_id and site_id=p_site_id and lower(trim(full_name))=lower(f) and phone=ph','where tenant_id=p_tenant_id and site_id=p_site_id and archived_at is null and lower(trim(full_name))=lower(f) and phone=ph');
 EXECUTE d;
END $patch$;
DO $verify$ DECLARE sid bigint; original jsonb; number text; r record; replay record; rows jsonb; n integer; BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid='public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)'::regprocedure
  AND prosecdef AND proconfig=ARRAY['search_path=public, pg_temp']
  AND NOT has_function_privilege('anon',oid,'EXECUTE') AND NOT has_function_privilege('authenticated',oid,'EXECUTE')
  AND has_function_privilege('service_role',oid,'EXECUTE')) THEN RAISE EXCEPTION 'bulk candidate metadata drift'; END IF;
 SELECT s.id,s.subscriber_no INTO STRICT sid,number FROM public.subscribers s
 WHERE s.tenant_id=10 AND s.site_id=100 AND s.archived_at IS NULL
   AND nullif(btrim(s.subscriber_no),'') IS NOT NULL
   AND (SELECT count(*) FROM public.subscribers x WHERE x.tenant_id=s.tenant_id AND x.site_id=s.site_id AND upper(x.subscriber_no)=upper(s.subscriber_no))=1
 ORDER BY s.id LIMIT 1;
 UPDATE public.subscribers SET archived_at=now(),full_name='PR359 archived candidate identity',phone='0590000291' WHERE id=sid;
 SELECT to_jsonb(s) INTO STRICT original FROM public.subscribers s WHERE s.id=sid;
 SELECT count(*)::integer INTO n FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL;
 UPDATE public.package_feature_policies SET default_limit=n+2 WHERE package_code='pr359-subscriber-quota' AND feature_key='subscriber_management';
 IF (SELECT effective_limit FROM public.powerhub_resolve_tenant_feature_policy(10,'subscriber_management')) IS DISTINCT FROM n+2 THEN RAISE EXCEPTION 'bulk candidate quota fixture mismatch'; END IF;
 rows:=jsonb_build_array(jsonb_build_object('sourceRow',94,'fullName','PR359 archived candidate renamed','phone','0590000292','subscriberNo',number,'subscriptionType','residential'));
 SELECT * INTO STRICT r FROM public.powerhub_bulk_upsert_subscribers(10,100,1,rows,true,999999,'pr359-bulk-archive-candidate-94','pr359-bulk-archive-candidate-fp-94');
 IF r.replayed OR jsonb_array_length(r.failed)<>1 OR jsonb_array_length(r.created)<>0 OR jsonb_array_length(r.updated)<>0
 OR r.failed->0->>'reason' IS DISTINCT FROM 'المشترك مؤرشف؛ يلزم مراجعته أو استعادته صراحة.' THEN RAISE EXCEPTION 'archived numbered identity not refused'; END IF;
 SELECT * INTO STRICT replay FROM public.powerhub_bulk_upsert_subscribers(10,100,1,rows,true,0,'pr359-bulk-archive-candidate-94','pr359-bulk-archive-candidate-fp-94');
 IF NOT replay.replayed OR replay.failed IS DISTINCT FROM r.failed OR replay.created IS DISTINCT FROM r.created OR replay.updated IS DISTINCT FROM r.updated THEN RAISE EXCEPTION 'archived rejection replay mismatch'; END IF;
 rows:=jsonb_build_array(jsonb_build_object('sourceRow',95,'fullName','PR359 archived candidate identity','phone','0590000291','subscriptionType','residential'),
 jsonb_build_object('sourceRow',96,'fullName','PR359 new candidate identity','phone','0590000296','subscriptionType','residential'));
 SELECT * INTO STRICT r FROM public.powerhub_bulk_upsert_subscribers(10,100,1,rows,false,0,'pr359-bulk-archive-candidate-95','pr359-bulk-archive-candidate-fp-95');
 IF r.replayed OR jsonb_array_length(r.failed)<>1 OR jsonb_array_length(r.created)<>1 OR jsonb_array_length(r.updated)<>0
 OR (r.failed->0->>'sourceRow')::int<>95 OR (r.created->0->>'sourceRow')::int<>96
 OR r.failed->0->>'reason' IS DISTINCT FROM 'المشترك مؤرشف؛ يلزم مراجعته أو استعادته صراحة.'
 OR (SELECT count(*) FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL)<>n+1
 OR (SELECT to_jsonb(s) FROM public.subscribers s WHERE s.id=sid) IS DISTINCT FROM original
 THEN RAISE EXCEPTION 'archived name/phone candidate or fresh row mismatch'; END IF;
END $verify$;
SQL
 printf 'ROLLBACK;\n'
} | run_sql
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_BULK_ARCHIVED_IDENTITY_POLICY_CANDIDATE_PASS


# Compare one proposed quota contract against the actual catalog and feature
# resolvers. This helper never replaces an application RPC and is rolled back.
outer_before="$(composition_state)"
{
 printf 'BEGIN;\n'
 cat supabase/tests/fixtures/pr359_subscriber_quota_contract_candidate_20261201.sql
 cat <<'SQL'
DO $verify$ DECLARE n integer; c record; BEGIN
 SELECT count(*)::integer INTO n FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL;
 UPDATE public.platform_settings SET value=jsonb_set(value,'{packages,0,includedSubscribers}',to_jsonb(n+1)) WHERE setting_key='subscription_package_catalog';
 UPDATE public.package_feature_policies SET default_limit=n+20 WHERE package_code='pr359-subscriber-quota' AND feature_key='subscriber_management';
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF NOT c.eligible OR NOT c.enabled OR c.active_count<>n OR c.effective_limit<>n+1 OR c.limit_source<>'catalog_and_approved_addons'
 THEN RAISE EXCEPTION 'inherit candidate must use catalog rather than feature default limit'; END IF;
 INSERT INTO public.tenant_addon_requests(id,tenant_id,addon_code,quantity,status,starts_at,ends_at)
 VALUES(390083,10,'subscribers50',1,'approved',now()-interval '1 day',now()+interval '1 day');
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.effective_limit<>n+51 THEN RAISE EXCEPTION 'inherit candidate ignored active approved add-on'; END IF;
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
 VALUES(10,'subscriber_management','inherit','manual',n+2);
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF NOT c.enabled OR c.effective_limit<>n+2 OR c.limit_source<>'manual'
 THEN RAISE EXCEPTION 'manual candidate must override catalog and add-on'; END IF;
 UPDATE public.tenant_feature_controls SET limit_mode='unlimited',manual_limit=NULL WHERE tenant_id=10 AND feature_key='subscriber_management';
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF NOT c.enabled OR c.effective_limit IS NOT NULL OR c.limit_source<>'unlimited'
 THEN RAISE EXCEPTION 'unlimited candidate should have no capacity cap'; END IF;
 UPDATE public.tenant_feature_controls SET status='disabled' WHERE tenant_id=10 AND feature_key='subscriber_management';
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.enabled OR NOT c.eligible THEN RAISE EXCEPTION 'tenant disable must gate writes despite unlimited cap'; END IF;
 UPDATE public.tenant_feature_controls SET status='inherit',limit_mode='inherit' WHERE tenant_id=10 AND feature_key='subscriber_management';
 UPDATE public.tenant_subscriptions SET ends_at=now()-interval '1 day' WHERE tenant_id=10;
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.eligible OR c.enabled THEN RAISE EXCEPTION 'expired subscription must not authorize subscriber creation'; END IF;
END $verify$;
SQL
 printf 'ROLLBACK;\n'
} | run_sql
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_SUBSCRIBER_UNIFIED_QUOTA_RESOLVER_CANDIDATE_PASS
echo PR359_SUBSCRIBER_UNIFIED_QUOTA_POLICY_APPROVED=FALSE

# Connect the captured bulk writer to the selected quota contract in a
# disposable transaction. This is a capacity-policy experiment, independent
# of the archived-identity and concurrency candidates.
outer_before="$(composition_state)"
{
 printf 'BEGIN;\n'
 cat supabase/tests/fixtures/pr359_subscriber_quota_contract_candidate_20261201.sql
 cat supabase/tests/fixtures/pr359_bulk_catalog_20261201.sql
 cat <<'SQL'
DO $patch$ DECLARE d text; anchor text:='from public.powerhub_resolve_tenant_feature_policy(p_tenant_id, ''subscriber_management'')'; BEGIN
 IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'disposable bulk quota candidate only'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid='public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)'::regprocedure
 AND md5(prosrc)='2dc244582d12de42e398746e93b753f8') THEN RAISE EXCEPTION 'bulk quota catalog drift'; END IF;
 d:=pg_get_functiondef('public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)'::regprocedure);
 IF (length(d)-length(replace(d,anchor,'')))/length(anchor)<>1 THEN RAISE EXCEPTION 'bulk quota resolver anchor drift'; END IF;
 EXECUTE replace(d,anchor,'from public.pr359_subscriber_quota_contract_candidate(p_tenant_id)');
END $patch$;
DO $verify$ DECLARE n integer; r record; c record; rows jsonb; BEGIN
 SELECT count(*)::integer INTO n FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL;
 UPDATE public.platform_settings SET value=jsonb_set(value,'{packages,0,includedSubscribers}',to_jsonb(n+1)) WHERE setting_key='subscription_package_catalog';
 UPDATE public.package_feature_policies SET default_limit=n+20 WHERE package_code='pr359-subscriber-quota' AND feature_key='subscriber_management';
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF NOT c.eligible OR NOT c.enabled OR c.effective_limit IS DISTINCT FROM n+1 THEN RAISE EXCEPTION 'bulk inherit precondition'; END IF;
 rows:=jsonb_build_array(
  jsonb_build_object('sourceRow',101,'fullName','PR359 bulk inherit one','phone','0590000301','subscriptionType','residential'),
  jsonb_build_object('sourceRow',102,'fullName','PR359 bulk inherit two','phone','0590000302','subscriptionType','residential'));
 SELECT * INTO STRICT r FROM public.powerhub_bulk_upsert_subscribers(10,100,1,rows,false,999999,'pr359-bulk-contract-101','pr359-bulk-contract-fp-101');
 IF r.replayed OR jsonb_array_length(r.created)<>1 OR jsonb_array_length(r.failed)<>1 OR jsonb_array_length(r.updated)<>0
  OR (r.created->0->>'sourceRow')::int IS DISTINCT FROM 101
  OR (r.failed->0->>'sourceRow')::int IS DISTINCT FROM 102
 THEN RAISE EXCEPTION 'bulk inherited quota result mismatch'; END IF;
 INSERT INTO public.tenant_addon_requests(id,tenant_id,addon_code,quantity,status,starts_at,ends_at)
 VALUES(390083,10,'subscribers50',1,'approved',now()-interval '1 day',now()+interval '1 day');
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.effective_limit IS DISTINCT FROM n+51 THEN RAISE EXCEPTION 'bulk add-on precondition'; END IF;
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
 VALUES(10,'subscriber_management','inherit','manual',n+2);
 rows:=jsonb_build_array(
  jsonb_build_object('sourceRow',103,'fullName','PR359 bulk manual one','phone','0590000303','subscriptionType','residential'),
  jsonb_build_object('sourceRow',104,'fullName','PR359 bulk manual two','phone','0590000304','subscriptionType','residential'));
 SELECT * INTO STRICT r FROM public.powerhub_bulk_upsert_subscribers(10,100,1,rows,false,999999,'pr359-bulk-contract-103','pr359-bulk-contract-fp-103');
 IF r.replayed OR jsonb_array_length(r.created)<>1 OR jsonb_array_length(r.failed)<>1 OR jsonb_array_length(r.updated)<>0
  OR (r.created->0->>'sourceRow')::int IS DISTINCT FROM 103
  OR (r.failed->0->>'sourceRow')::int IS DISTINCT FROM 104
 THEN RAISE EXCEPTION 'bulk manual quota result mismatch'; END IF;
 UPDATE public.tenant_feature_controls SET limit_mode='unlimited',manual_limit=NULL WHERE tenant_id=10 AND feature_key='subscriber_management';
 rows:=jsonb_build_array(
  jsonb_build_object('sourceRow',105,'fullName','PR359 bulk unlimited one','phone','0590000305','subscriptionType','residential'),
  jsonb_build_object('sourceRow',106,'fullName','PR359 bulk unlimited two','phone','0590000306','subscriptionType','residential'));
 SELECT * INTO STRICT r FROM public.powerhub_bulk_upsert_subscribers(10,100,1,rows,false,0,'pr359-bulk-contract-105','pr359-bulk-contract-fp-105');
 IF r.replayed OR jsonb_array_length(r.created)<>2 OR jsonb_array_length(r.failed)<>0 OR jsonb_array_length(r.updated)<>0
 THEN RAISE EXCEPTION 'bulk unlimited quota result mismatch'; END IF;
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.active_count IS DISTINCT FROM n+4 OR c.effective_limit IS NOT NULL THEN RAISE EXCEPTION 'bulk final capacity mismatch'; END IF;
 UPDATE public.tenant_feature_controls SET status='disabled' WHERE tenant_id=10 AND feature_key='subscriber_management';
 rows:=jsonb_build_array(jsonb_build_object('sourceRow',107,'fullName','PR359 bulk disabled','phone','0590000307','subscriptionType','residential'));
 BEGIN
  PERFORM * FROM public.powerhub_bulk_upsert_subscribers(10,100,1,rows,false,0,'pr359-bulk-contract-107','pr359-bulk-contract-fp-107');
  RAISE EXCEPTION 'bulk disabled feature unexpectedly allowed';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_FEATURE_DISABLED' THEN RAISE; END IF; END;
 IF (SELECT count(*) FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL)<>n+4 THEN RAISE EXCEPTION 'bulk disabled count changed'; END IF;
END $verify$;
SQL
 printf 'ROLLBACK;\n'
} | run_sql
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_BULK_UNIFIED_QUOTA_WRITER_CANDIDATE_PASS

# Combined business-contract experiment: both previously isolated candidates
# must coexist and preserve batch outcome, quota count and archived identity.
outer_before="$(composition_state)"
{
 printf 'BEGIN;\n'
 cat supabase/tests/fixtures/pr359_subscriber_quota_contract_candidate_20261201.sql
 cat supabase/tests/fixtures/pr359_bulk_catalog_20261201.sql
 cat <<'SQL'
DO $patch$ DECLARE d text; anchor text:='from public.powerhub_resolve_tenant_feature_policy(p_tenant_id, ''subscriber_management'')'; BEGIN
 IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'disposable bulk quota candidate only'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid='public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)'::regprocedure
 AND md5(prosrc)='2dc244582d12de42e398746e93b753f8') THEN RAISE EXCEPTION 'bulk quota catalog drift'; END IF;
 d:=pg_get_functiondef('public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)'::regprocedure);
 IF (length(d)-length(replace(d,anchor,'')))/length(anchor)<>1 THEN RAISE EXCEPTION 'bulk quota resolver anchor drift'; END IF;
 EXECUTE replace(d,anchor,'from public.pr359_subscriber_quota_contract_candidate(p_tenant_id)');
END $patch$;
DO $patch$ DECLARE d text; anchor text:='    if req is not null then'; replacement text; BEGIN
 IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'disposable bulk candidate only'; END IF;
 d:=pg_get_functiondef('public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)'::regprocedure);
 IF (length(d)-length(replace(d,anchor,'')))/length(anchor)<>1 THEN RAISE EXCEPTION 'bulk match anchor drift'; END IF;
 replacement:=$body$    -- Ambiguous archived identities require explicit lifecycle reconciliation.
    if exists(select 1 from public.subscribers
      where tenant_id=p_tenant_id and site_id=p_site_id and archived_at is not null
        and ((req is not null and upper(subscriber_no)=req)
          or (req is null and lower(trim(full_name))=lower(f) and phone=ph))) then
      out_failed:=out_failed||jsonb_build_array(jsonb_build_object('sourceRow',n,'fullName',f,'reason','المشترك مؤرشف؛ يلزم مراجعته أو استعادته صراحة.'));
      continue;
    end if;
    if req is not null then$body$;
 d:=replace(d,anchor,replacement);
 -- Explicitly restrict ordinary matching to nonarchived records.
 IF (length(d)-length(replace(d,'where tenant_id=p_tenant_id and site_id=p_site_id and upper(subscriber_no)=req','')))/length('where tenant_id=p_tenant_id and site_id=p_site_id and upper(subscriber_no)=req')<>1
 OR (length(d)-length(replace(d,'where tenant_id=p_tenant_id and site_id=p_site_id and lower(trim(full_name))=lower(f) and phone=ph','')))/length('where tenant_id=p_tenant_id and site_id=p_site_id and lower(trim(full_name))=lower(f) and phone=ph')<>1
 THEN RAISE EXCEPTION 'bulk identity anchor drift'; END IF;
 d:=replace(d,'where tenant_id=p_tenant_id and site_id=p_site_id and upper(subscriber_no)=req','where tenant_id=p_tenant_id and site_id=p_site_id and archived_at is null and upper(subscriber_no)=req');
 d:=replace(d,'where tenant_id=p_tenant_id and site_id=p_site_id and lower(trim(full_name))=lower(f) and phone=ph','where tenant_id=p_tenant_id and site_id=p_site_id and archived_at is null and lower(trim(full_name))=lower(f) and phone=ph');
 EXECUTE d;
END $patch$;
DO $verify$ DECLARE sid bigint; number text; original jsonb; n integer; c record; r record; replay record; rows jsonb; audit_count bigint; reading_count bigint; BEGIN
 SELECT s.id,s.subscriber_no INTO STRICT sid,number FROM public.subscribers s
 WHERE s.tenant_id=10 AND s.site_id=100 AND s.archived_at IS NULL
   AND nullif(btrim(s.subscriber_no),'') IS NOT NULL
   AND (SELECT count(*) FROM public.subscribers x WHERE x.tenant_id=s.tenant_id AND x.site_id=s.site_id AND upper(x.subscriber_no)=upper(s.subscriber_no))=1
 ORDER BY s.id LIMIT 1;
 UPDATE public.subscribers SET archived_at=now(),full_name='PR359 combined archived identity',phone='0590000311' WHERE id=sid;
 SELECT to_jsonb(s) INTO STRICT original FROM public.subscribers s WHERE s.id=sid;
 SELECT count(*)::integer INTO n FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL;
 UPDATE public.platform_settings SET value=jsonb_set(value,'{packages,0,includedSubscribers}',to_jsonb(n+1)) WHERE setting_key='subscription_package_catalog';
 UPDATE public.package_feature_policies SET default_limit=n+20 WHERE package_code='pr359-subscriber-quota' AND feature_key='subscriber_management';
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF NOT c.eligible OR NOT c.enabled OR c.active_count IS DISTINCT FROM n OR c.effective_limit IS DISTINCT FROM n+1 THEN RAISE EXCEPTION 'combined candidate precondition'; END IF;
 rows:=jsonb_build_array(
  jsonb_build_object('sourceRow',111,'fullName','PR359 combined archived renamed','phone','0590000312','subscriberNo',number,'subscriptionType','residential'),
  jsonb_build_object('sourceRow',112,'fullName','PR359 combined fresh','phone','0590000313','subscriptionType','residential'),
  jsonb_build_object('sourceRow',113,'fullName','PR359 combined overflow','phone','0590000314','subscriptionType','residential'),
  jsonb_build_object('sourceRow',114,'fullName','PR359 combined archived identity','phone','0590000311','subscriptionType','residential'));
 SELECT * INTO STRICT r FROM public.powerhub_bulk_upsert_subscribers(10,100,1,rows,true,999999,'pr359-bulk-combined-111','pr359-bulk-combined-fp-111');
 IF r.replayed OR jsonb_array_length(r.created)<>1 OR jsonb_array_length(r.failed)<>3 OR jsonb_array_length(r.updated)<>0
 OR (r.created->0->>'sourceRow')::int IS DISTINCT FROM 112
 OR (r.failed->0->>'sourceRow')::int IS DISTINCT FROM 111
 OR (r.failed->1->>'sourceRow')::int IS DISTINCT FROM 113
 OR (r.failed->2->>'sourceRow')::int IS DISTINCT FROM 114
 OR r.failed->0->>'reason' IS DISTINCT FROM 'المشترك مؤرشف؛ يلزم مراجعته أو استعادته صراحة.'
 OR r.failed->1->>'reason' IS DISTINCT FROM 'يتجاوز هذا الصف الحد المتاح للمشتركين في الباقة.'
 OR r.failed->2->>'reason' IS DISTINCT FROM 'المشترك مؤرشف؛ يلزم مراجعته أو استعادته صراحة.'
 THEN RAISE EXCEPTION 'combined archived/quota batch outcome mismatch'; END IF;
 SELECT count(*) INTO audit_count FROM public.audit_logs WHERE tenant_id=10;
 SELECT count(*) INTO reading_count FROM public.meter_readings WHERE tenant_id=10;
 SELECT * INTO STRICT replay FROM public.powerhub_bulk_upsert_subscribers(10,100,1,rows,true,999999,'pr359-bulk-combined-111','pr359-bulk-combined-fp-111');
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF NOT replay.replayed OR replay.created IS DISTINCT FROM r.created OR replay.updated IS DISTINCT FROM r.updated OR replay.failed IS DISTINCT FROM r.failed
 OR c.active_count IS DISTINCT FROM n+1 OR c.effective_limit IS DISTINCT FROM n+1
 OR (SELECT to_jsonb(s) FROM public.subscribers s WHERE s.id=sid) IS DISTINCT FROM original
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10) IS DISTINCT FROM audit_count
 OR (SELECT count(*) FROM public.meter_readings WHERE tenant_id=10) IS DISTINCT FROM reading_count
 THEN RAISE EXCEPTION 'combined replay or preserved state mismatch'; END IF;
END $verify$;
SQL
 cat supabase/tests/fixtures/pr359_subscriber_multi_writer_quota_candidate_20261207.sql
 printf 'ROLLBACK;\n'
} >"$tmp/a1-quota-candidate.sql"
run_sql <"$tmp/a1-quota-candidate.sql"
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_BULK_ARCHIVED_UNIFIED_QUOTA_COMBINED_CANDIDATE_PASS
echo PR359_SUBSCRIBER_MULTI_WRITER_QUOTA_CANDIDATE_PASS


# Independent sessions cannot see the uncommitted definitions above. Clone
# only the verified disposable database; never commit candidate definitions
# into the original fixture. Reuse the exact tested setup in the clone.
[[ "$db" == maintenance_phase_c_test ]]
[[ "$(tail -n 1 "$tmp/a1-quota-candidate.sql")" == 'ROLLBACK;' ]]
psql -X -w -qAt -h 127.0.0.1 -p 5432 -U postgres -d postgres -v ON_ERROR_STOP=1 -c 'CREATE DATABASE pr359_a1_quota_concurrency_test TEMPLATE maintenance_phase_c_test'
a1_clone_created=1
db=pr359_a1_quota_concurrency_test
sed "s/current_database()<>'maintenance_phase_c_test'/current_database()<>'pr359_a1_quota_concurrency_test'/g; \$s/^ROLLBACK;$/COMMIT;/" "$tmp/a1-quota-candidate.sql" >"$tmp/a1-clone-setup.sql"
[[ "$(tail -n 1 "$tmp/a1-clone-setup.sql")" == 'COMMIT;' ]]
run_sql <"$tmp/a1-clone-setup.sql"
run_sql <<'SQL'
DO $prepare$ DECLARE sid bigint; r record; BEGIN
 IF current_database()<>'pr359_a1_quota_concurrency_test' THEN RAISE EXCEPTION 'A1 clone required'; END IF;
 SELECT id INTO STRICT sid FROM public.subscribers WHERE tenant_id=10 AND site_id=100 AND full_name='PR359 combined fresh';
 SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(10,100,1,sid,'archive','35900000-0000-4000-8000-000000000181');
 IF r.replayed OR r.archived_at IS NULL THEN RAISE EXCEPTION 'A1 race archive setup failed'; END IF;
 UPDATE public.tenant_feature_controls SET status='inherit',limit_mode='manual',
  manual_limit=(SELECT count(*)+1 FROM public.subscribers WHERE tenant_id=10 AND archived_at IS NULL)
 WHERE tenant_id=10 AND feature_key='subscriber_management';
END $prepare$;
SQL
a1_plain_commit="$(cat <<'SQL'
DO $race$ DECLARE r record; BEGIN
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber(10,100,1,'PR359 race committed plain','0590000381',NULL,NULL,'residential','35900000-0000-4000-8000-000000000182',999999);
 IF r.replayed OR r.subscriber_id IS NULL THEN RAISE EXCEPTION 'plain race write not fresh'; END IF;
END $race$;
SQL
)"
a1_restore_blocked="$(cat <<'SQL'
DO $race$ DECLARE sid bigint; BEGIN
 SELECT id INTO STRICT sid FROM public.subscribers WHERE tenant_id=10 AND site_id=100 AND full_name='PR359 combined fresh';
 BEGIN
  PERFORM * FROM public.powerhub_change_subscriber_lifecycle(10,100,1,sid,'restore','35900000-0000-4000-8000-000000000183');
  RAISE EXCEPTION 'restore overran committed quota';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
END $race$;
SQL
)"
wait_pair "$a1_plain_commit" "$a1_restore_blocked" COMMIT tenant10
run_sql <<'SQL'
DO $verify$ DECLARE c record; BEGIN
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.active_count IS DISTINCT FROM c.effective_limit
 OR NOT EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=10 AND full_name='PR359 race committed plain' AND archived_at IS NULL)
 OR NOT EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=10 AND full_name='PR359 combined fresh' AND archived_at IS NOT NULL)
 OR EXISTS(SELECT 1 FROM public.offline_sync_operations WHERE user_id=1 AND client_operation_id='35900000-0000-4000-8000-000000000183')
 THEN RAISE EXCEPTION 'committed plain/restore race outcome mismatch'; END IF;
 UPDATE public.tenant_feature_controls SET manual_limit=c.active_count+1 WHERE tenant_id=10 AND feature_key='subscriber_management';
END $verify$;
SQL
a1_plain_rollback="$(cat <<'SQL'
DO $race$ DECLARE r record; BEGIN
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber(10,100,1,'PR359 race rolled back plain','0590000382',NULL,NULL,'residential','35900000-0000-4000-8000-000000000184',0);
 IF r.replayed OR r.subscriber_id IS NULL THEN RAISE EXCEPTION 'rollback race write not fresh'; END IF;
END $race$;
SQL
)"
a1_restore_success="$(cat <<'SQL'
DO $race$ DECLARE sid bigint; r record; BEGIN
 SELECT id INTO STRICT sid FROM public.subscribers WHERE tenant_id=10 AND site_id=100 AND full_name='PR359 combined fresh';
 SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(10,100,1,sid,'restore','35900000-0000-4000-8000-000000000183');
 IF r.replayed OR r.archived_at IS NOT NULL THEN RAISE EXCEPTION 'restore did not consume released slot'; END IF;
END $race$;
SQL
)"
wait_pair "$a1_plain_rollback" "$a1_restore_success" ROLLBACK tenant10
run_sql <<'SQL'
DO $verify$ DECLARE c record; sid bigint; r record; BEGIN
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.active_count IS DISTINCT FROM c.effective_limit
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=10 AND full_name='PR359 race rolled back plain')
 OR EXISTS(SELECT 1 FROM public.offline_sync_operations WHERE user_id=1 AND client_operation_id='35900000-0000-4000-8000-000000000184')
 THEN RAISE EXCEPTION 'rolled back writer left durable state'; END IF;
 SELECT id INTO STRICT sid FROM public.subscribers WHERE tenant_id=10 AND full_name='PR359 combined fresh' AND archived_at IS NULL;
 SELECT * INTO STRICT r FROM public.powerhub_change_subscriber_lifecycle(10,100,1,sid,'restore','35900000-0000-4000-8000-000000000183');
 IF NOT r.replayed OR r.subscriber_id IS DISTINCT FROM sid THEN RAISE EXCEPTION 'restore replay at capacity mismatch'; END IF;
 UPDATE public.tenant_feature_controls SET manual_limit=c.active_count+1 WHERE tenant_id=10 AND feature_key='subscriber_management';
END $verify$;
SQL
a1_bulk_commit="$(cat <<'SQL'
DO $race$ DECLARE r record; BEGIN
 SELECT * INTO STRICT r FROM public.powerhub_bulk_upsert_subscribers(10,100,1,jsonb_build_array(jsonb_build_object('sourceRow',181,'fullName','PR359 race bulk','phone','0590000383','subscriptionType','residential')),false,999999,'pr359-bulk-race-181','pr359-bulk-race-fp-181');
 IF r.replayed OR jsonb_array_length(r.created)<>1 OR jsonb_array_length(r.failed)<>0 THEN RAISE EXCEPTION 'bulk race write mismatch'; END IF;
END $race$;
SQL
)"
a1_open_blocked="$(cat <<'SQL'
DO $race$ BEGIN
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,'PR359 race opening blocked','0590000384',NULL,NULL,'residential','35900000-0000-4000-8000-000000000185',999999,10,'2026-11-30T12:00:00Z',NULL,NULL,true);
  RAISE EXCEPTION 'opening writer overran committed bulk quota';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
END $race$;
SQL
)"
wait_pair "$a1_bulk_commit" "$a1_open_blocked" COMMIT tenant10
run_sql <<'SQL'
DO $verify$ DECLARE c record; BEGIN
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.active_count IS DISTINCT FROM c.effective_limit
 OR NOT EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=10 AND full_name='PR359 race bulk' AND archived_at IS NULL)
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=10 AND full_name='PR359 race opening blocked')
 OR EXISTS(SELECT 1 FROM public.offline_sync_operations WHERE user_id=1 AND client_operation_id='35900000-0000-4000-8000-000000000185')
 THEN RAISE EXCEPTION 'bulk/opening race durable state mismatch'; END IF;
END $verify$;
SQL
# Exercise the remaining numbered and deposit-only paths on the same
# isolated clone. All new rows and grants disappear with the clone.
run_sql <<'SQL'
DO $prepare$ DECLARE c record; BEGIN
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 UPDATE public.tenant_feature_controls SET manual_limit=c.active_count+1 WHERE tenant_id=10 AND feature_key='subscriber_management';
END $prepare$;
SQL
a1_device='35900000-0000-4000-8000-000000000186'
IFS='|' read -r a1_grant a1_number1 a1_number2 <<<"$(run_sql <<SQL
SELECT grant_id::text||'|'||reserved_values[1]||'|'||reserved_values[2]
FROM public.powerhub_reserve_offline_number_grant(10,100,1,'$a1_device','35900000-0000-4000-8000-000000000187','subscriber','global',2,120);
SQL
)"
[[ "$a1_grant" =~ ^[a-f0-9-]{36}$ && -n "$a1_number1" && -n "$a1_number2" && "$a1_number1" != "$a1_number2" ]]
a1_account="$(run_sql <<'SQL'
SELECT account_id FROM public.account_transactions WHERE tenant_id=10 AND related_payment_id=(
 SELECT (response->>'securityDepositPaymentId')::bigint FROM public.offline_sync_operations
 WHERE tenant_id=10 AND site_id=100 AND user_id=1 AND client_operation_id='35900000-0000-4000-8000-000000000074');
SQL
)"
[[ "$a1_account" =~ ^[1-9][0-9]*$ ]]
a1_payments="$(run_sql <<< 'SELECT count(*) FROM public.payments WHERE tenant_id=10;')"
a1_transactions="$(run_sql <<< 'SELECT count(*) FROM public.account_transactions WHERE tenant_id=10;')"
a1_offline_commit="$(cat <<SQL
DO \$race\$ DECLARE r record; BEGIN
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,'$a1_device','$a1_grant','$a1_number1','PR359 race offline committed','0590000385',NULL,NULL,'residential','35900000-0000-4000-8000-000000000188');
 IF r.replayed OR r.subscriber_id IS NULL THEN RAISE EXCEPTION 'offline race not fresh'; END IF;
END \$race\$;
SQL
)"
a1_deposit_args="10,100,1,'PR359 race deposit','0590000386',NULL,NULL,'residential','35900000-0000-4000-8000-000000000189',0,NULL,NULL,NULL,NULL,false,NULL,NULL,NULL,2,$a1_account,'cash','PR359-A1-RACE-DEPOSIT',NULL,'35900000-0000-4000-8000-000000000190'"
a1_deposit_blocked="$(cat <<SQL
DO \$race\$ BEGIN
 BEGIN
  PERFORM * FROM public.powerhub_create_subscriber_with_security_deposit($a1_deposit_args);
  RAISE EXCEPTION 'deposit overran committed offline quota';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'SUBSCRIBER_QUOTA_REACHED' THEN RAISE; END IF; END;
END \$race\$;
SQL
)"
wait_pair "$a1_offline_commit" "$a1_deposit_blocked" COMMIT tenant10
run_sql <<SQL
DO \$verify\$ DECLARE c record; BEGIN
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.active_count IS DISTINCT FROM c.effective_limit
 OR (SELECT count(*) FROM public.powerhub_offline_number_claims WHERE grant_id='$a1_grant')<>1
 OR NOT EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=10 AND full_name='PR359 race offline committed' AND archived_at IS NULL)
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=10 AND full_name='PR359 race deposit')
 OR (SELECT count(*) FROM public.payments WHERE tenant_id=10)<>$a1_payments
 OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=10)<>$a1_transactions
 OR EXISTS(SELECT 1 FROM public.offline_sync_operations WHERE user_id=1 AND client_operation_id IN ('35900000-0000-4000-8000-000000000189','35900000-0000-4000-8000-000000000190'))
 THEN RAISE EXCEPTION 'offline/deposit committed race mismatch'; END IF;
 UPDATE public.tenant_feature_controls SET manual_limit=c.active_count+1 WHERE tenant_id=10 AND feature_key='subscriber_management';
END \$verify\$;
SQL
a1_offline_rollback="$(cat <<SQL
DO \$race\$ DECLARE r record; BEGIN
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,'$a1_device','$a1_grant','$a1_number2','PR359 race offline rollback','0590000387',NULL,NULL,'residential','35900000-0000-4000-8000-000000000191');
 IF r.replayed OR r.subscriber_id IS NULL THEN RAISE EXCEPTION 'rollback offline race not fresh'; END IF;
END \$race\$;
SQL
)"
a1_deposit_success="$(cat <<SQL
DO \$race\$ DECLARE r record; BEGIN
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_security_deposit($a1_deposit_args);
 IF r.replayed OR r.subscriber_id IS NULL OR r.security_deposit_payment_id IS NULL
 THEN RAISE EXCEPTION 'deposit did not consume released slot'; END IF;
END \$race\$;
SQL
)"
wait_pair "$a1_offline_rollback" "$a1_deposit_success" ROLLBACK tenant10
run_sql <<SQL
DO \$verify\$ DECLARE c record; r record; sid bigint; BEGIN
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.active_count IS DISTINCT FROM c.effective_limit
 OR (SELECT count(*) FROM public.powerhub_offline_number_claims WHERE grant_id='$a1_grant')<>1
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE tenant_id=10 AND full_name='PR359 race offline rollback')
 OR EXISTS(SELECT 1 FROM public.offline_sync_operations WHERE user_id=1 AND client_operation_id='35900000-0000-4000-8000-000000000191')
 THEN RAISE EXCEPTION 'offline rollback left capacity or claim state'; END IF;
 SELECT id INTO STRICT sid FROM public.subscribers WHERE tenant_id=10 AND full_name='PR359 race deposit' AND archived_at IS NULL;
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_security_deposit($a1_deposit_args);
 IF NOT r.replayed OR r.subscriber_id IS DISTINCT FROM sid OR r.security_deposit_payment_id IS NULL
 OR (SELECT count(*) FROM public.payments WHERE tenant_id=10)<>$a1_payments+1
 OR (SELECT count(*) FROM public.account_transactions WHERE tenant_id=10)<>$a1_transactions+1
 OR (SELECT count(*) FROM public.subscriber_balance_ledger WHERE tenant_id=10 AND payment_id=r.security_deposit_payment_id AND balance_type='security_deposit' AND amount=2)<>1
 THEN RAISE EXCEPTION 'deposit replay or financial effects mismatch'; END IF;
END \$verify\$;
SQL
echo PR359_SUBSCRIBER_OFFLINE_DEPOSIT_QUOTA_RACE_CANDIDATE_PASS
# Replays of successful mixed writers must remain read-only at capacity.
a1_replay_before="$(composition_state)"
run_sql <<SQL
DO \$verify\$ DECLARE r record; sid bigint; c record; BEGIN
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.active_count IS DISTINCT FROM c.effective_limit THEN RAISE EXCEPTION 'mixed replay requires exhausted quota'; END IF;
 SELECT id INTO STRICT sid FROM public.subscribers WHERE tenant_id=10 AND site_id=100 AND full_name='PR359 race committed plain';
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber(10,100,1,'PR359 race committed plain','0590000381',NULL,NULL,'residential','35900000-0000-4000-8000-000000000182',0);
 IF NOT r.replayed OR r.subscriber_id IS DISTINCT FROM sid THEN RAISE EXCEPTION 'plain replay at capacity mismatch'; END IF;
 SELECT id INTO STRICT sid FROM public.subscribers WHERE tenant_id=10 AND site_id=100 AND full_name='PR359 race offline committed';
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_offline_number(10,100,1,'$a1_device','$a1_grant','$a1_number1','PR359 race offline committed','0590000385',NULL,NULL,'residential','35900000-0000-4000-8000-000000000188');
 IF NOT r.replayed OR r.subscriber_id IS DISTINCT FROM sid THEN RAISE EXCEPTION 'numbered replay at capacity mismatch'; END IF;
 SELECT * INTO STRICT r FROM public.powerhub_bulk_upsert_subscribers(10,100,1,jsonb_build_array(jsonb_build_object('sourceRow',181,'fullName','PR359 race bulk','phone','0590000383','subscriptionType','residential')),false,0,'pr359-bulk-race-181','pr359-bulk-race-fp-181');
 IF NOT r.replayed OR jsonb_array_length(r.created)<>1 OR jsonb_array_length(r.failed)<>0 OR jsonb_array_length(r.updated)<>0 THEN RAISE EXCEPTION 'bulk replay at capacity mismatch'; END IF;
END \$verify\$;
SQL
[[ "$(composition_state)" == "$a1_replay_before" ]]
echo PR359_SUBSCRIBER_MIXED_WRITER_REPLAY_AT_CAPACITY_CANDIDATE_PASS
# The opening writer previously lost the final slot to the bulk writer.
# Release exactly one slot, reuse the previously rejected operation and
# check its original reading and immutable replay when capacity is full again.
run_sql <<'SQL'
DO $verify$ DECLARE r record; c record; sid bigint; rid bigint; BEGIN
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.active_count IS DISTINCT FROM c.effective_limit THEN RAISE EXCEPTION 'opening recovery precondition'; END IF;
 IF EXISTS(SELECT 1 FROM public.offline_sync_operations WHERE user_id=1 AND client_operation_id='35900000-0000-4000-8000-000000000185')
 THEN RAISE EXCEPTION 'rejected opening operation left replay state'; END IF;
 UPDATE public.tenant_feature_controls SET manual_limit=c.active_count+1 WHERE tenant_id=10 AND feature_key='subscriber_management';
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,'PR359 race opening blocked','0590000384',NULL,NULL,'residential','35900000-0000-4000-8000-000000000185',999999,10,'2026-11-30T12:00:00Z',NULL,NULL,true);
 IF r.replayed OR r.subscriber_id IS NULL OR r.opening_reading_id IS NULL THEN RAISE EXCEPTION 'opening recovery failed'; END IF;
 sid:=r.subscriber_id; rid:=r.opening_reading_id;
 IF NOT EXISTS(SELECT 1 FROM public.meter_readings m JOIN public.subscribers sub ON sub.id=m.subscriber_id AND sub.tenant_id=m.tenant_id WHERE m.id=rid AND m.tenant_id=10 AND sub.site_id=100 AND m.subscriber_id=sid AND m.is_opening_baseline AND m.reading_value=10 AND m.consumption_kwh=0 AND m.status='approved')
 THEN RAISE EXCEPTION 'opening baseline not linked'; END IF;
 SELECT * INTO STRICT c FROM public.pr359_subscriber_quota_contract_candidate(10);
 IF c.active_count IS DISTINCT FROM c.effective_limit THEN RAISE EXCEPTION 'opening did not consume exactly one slot'; END IF;
END $verify$;
SQL
a1_open_replay_before="$(composition_state)"
run_sql <<'SQL'
DO $verify$ DECLARE r record; sid bigint; rid bigint; BEGIN
 SELECT id INTO STRICT sid FROM public.subscribers WHERE tenant_id=10 AND site_id=100 AND full_name='PR359 race opening blocked';
 SELECT m.id INTO STRICT rid FROM public.meter_readings m JOIN public.subscribers sub ON sub.id=m.subscriber_id AND sub.tenant_id=m.tenant_id WHERE m.tenant_id=10 AND sub.site_id=100 AND m.subscriber_id=sid AND m.is_opening_baseline;
 SELECT * INTO STRICT r FROM public.powerhub_create_subscriber_with_opening_reading(10,100,1,'PR359 race opening blocked','0590000384',NULL,NULL,'residential','35900000-0000-4000-8000-000000000185',0,10,'2026-11-30T12:00:00Z',NULL,NULL,true);
 IF NOT r.replayed OR r.subscriber_id IS DISTINCT FROM sid OR r.opening_reading_id IS DISTINCT FROM rid
 THEN RAISE EXCEPTION 'opening replay at recovered capacity mismatch'; END IF;
END $verify$;
SQL
[[ "$(composition_state)" == "$a1_open_replay_before" ]]
echo PR359_SUBSCRIBER_OPENING_QUOTA_RECOVERY_REPLAY_CANDIDATE_PASS
db=maintenance_phase_c_test
psql -X -w -qAt -h 127.0.0.1 -p 5432 -U postgres -d postgres -v ON_ERROR_STOP=1 -c 'DROP DATABASE pr359_a1_quota_concurrency_test'
a1_clone_created=0
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_SUBSCRIBER_CROSS_WRITER_QUOTA_CLONE_CANDIDATE_PASS
echo PR359_SUBSCRIBER_CROSS_WRITER_QUOTA_RELEASE_APPROVED=FALSE

# Separate immutable direct-reading candidate: actual create_reading already
# holds the verified tenant prelock. Preserve its pre-candidate definition.
direct_reading_sig="public.powerhub_create_reading(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,boolean)"
direct_reading_defs="SELECT pg_get_functiondef('$direct_reading_sig'::regprocedure)||';';"
printf '%s\n' "$direct_reading_defs" | run_sql >"$tmp/direct-reading-pre-intent.sql"
direct_reading_meta="$(printf '%s\n' "$candidate_meta" | run_sql)"
run_sql < supabase/tests/fixtures/pr359_reading_intent_candidate_20261201.sql
[[ "$(printf '%s\n' "$candidate_meta" | run_sql)" == "$direct_reading_meta" ]]
intent_sub="$(run_sql <<SQL
SELECT id FROM public.subscribers WHERE tenant_id=10 AND site_id=100 AND client_operation_id='$plain_deposit_sub_op';
SQL
)"
[[ "$intent_sub" =~ ^[1-9][0-9]*$ ]]
intent_op="35900000-0000-4000-8000-000000000082"
intent_args="10,100,1,$intent_sub,'$intent_op','2026-12-01T12:00:00Z',8.25,'manual',NULL,NULL,'PR359 original reading intent',false,false,false"
intent_create="SELECT reading_id::text||'|'||replayed::text FROM public.powerhub_create_reading($intent_args);"
outer_before="$(composition_state)"
wait_pair "$(wrap_receive "$intent_create")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(composition_state)" == "$outer_before" ]]
wait_pair "$(wrap_receive "$intent_create")" "$intent_create" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|true$ ]]
outer_before="$(composition_state)"
run_sql <<SQL
DO \$verify\$ DECLARE rid bigint; digest text; r record; v record; BEGIN
 SELECT id,pr359_original_request_fingerprint INTO STRICT rid,digest FROM public.meter_readings WHERE tenant_id=10 AND subscriber_id=$intent_sub AND client_operation_id='$intent_op';
 IF digest IS NULL OR length(digest)<>length('reading-create-v1:')+64 OR digest !~ '^reading-create-v1:[0-9a-f]{64}' THEN RAISE EXCEPTION 'reading immutable digest missing'; END IF;
 FOR v IN SELECT * FROM (VALUES
 (1::bigint,8.26::numeric,'2026-12-01T12:00:00Z'::timestamptz,'manual'::text,'PR359 original reading intent'::text,false,false,false),
 (1,8.25,'2026-12-01T12:00:01Z','manual','PR359 original reading intent',false,false,false),
 (1,8.25,'2026-12-01T12:00:00Z','ocr','PR359 original reading intent',false,false,false),
 (1,8.25,'2026-12-01T12:00:00Z','manual','changed notes',false,false,false),
 (1,8.25,'2026-12-01T12:00:00Z','manual','PR359 original reading intent',true,false,false),
 (1,8.25,'2026-12-01T12:00:00Z','manual','PR359 original reading intent',false,true,false),
 (1,8.25,'2026-12-01T12:00:00Z','manual','PR359 original reading intent',false,false,true),
 (7,8.25,'2026-12-01T12:00:00Z','manual','PR359 original reading intent',false,false,false)
 ) AS variants(actor_id,val,at_time,method,notes,reset,verified,override_day) LOOP
  BEGIN
   PERFORM * FROM public.powerhub_create_reading(10,100,v.actor_id,$intent_sub,'$intent_op',v.at_time,v.val,v.method,NULL,NULL,v.notes,v.reset,v.verified,v.override_day);
   RAISE EXCEPTION 'reading candidate accepted changed intent';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'READING_INTENT_MISMATCH' THEN RAISE; END IF; END;
 END LOOP;
 BEGIN
  PERFORM * FROM public.powerhub_create_reading_and_issue_invoice(10,100,1,$intent_sub,'$intent_op','2026-12-01T12:00:00Z',8.25,'manual',NULL,NULL,'changed wrapper notes',false,false,false,'2026-12-08T12:00:00Z','2026-12');
  RAISE EXCEPTION 'atomic wrapper bypassed changed reading guard';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'READING_INTENT_MISMATCH' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_reading($reading_args);
  RAISE EXCEPTION 'missing legacy reading digest silently accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'READING_INTENT_MISMATCH' THEN RAISE; END IF; END;
 BEGIN
  UPDATE public.meter_readings SET reading_value=9.25,notes='later correction' WHERE id=rid;
  SELECT * INTO r FROM public.powerhub_create_reading(10,100,1,$intent_sub,'$intent_op','2026-12-01T14:00:00+02:00',8.250,'manual','','',' PR359 original reading intent ',false,false,false);
  IF r.reading_id IS DISTINCT FROM rid OR r.replayed IS DISTINCT FROM true OR (SELECT pr359_original_request_fingerprint FROM public.meter_readings WHERE id=rid) IS DISTINCT FROM digest THEN RAISE EXCEPTION 'original reading replay after edit failed'; END IF;
  RAISE EXCEPTION 'PR359_RESTORE_READING_EDIT' USING ERRCODE='P3591';
 EXCEPTION WHEN SQLSTATE 'P3591' THEN IF SQLERRM<>'PR359_RESTORE_READING_EDIT' THEN RAISE; END IF; END;
END \$verify\$;
SQL
[[ "$(composition_state)" == "$outer_before" ]]
[[ "$(printf '%s\n' "$intent_create" | run_sql)" =~ ^[1-9][0-9]*\|true$ ]]
[[ "$(composition_state)" == "$outer_before" ]]
echo PR359_DIRECT_READING_IMMUTABLE_INTENT_CANDIDATE_PASS
# Fresh atomic online and offline requests, using the real approval/issuer
# and the previously captured claim/notification composition.
atomic_defs="SELECT pg_get_functiondef(p.oid)||';' FROM pg_proc p WHERE p.oid IN ('public.powerhub_create_reading_and_issue_invoice(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,boolean,timestamptz,text)'::regprocedure,'public.powerhub_create_reading_and_issue_invoice_with_offline_number(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,boolean,timestamptz,text,uuid,uuid,text,text)'::regprocedure) ORDER BY p.oid;"
printf '%s\n' "$atomic_defs" | run_sql >"$tmp/atomic-intent-original.sql"
run_sql < supabase/tests/fixtures/pr359_atomic_reading_intent_candidate_20261201.sql
[[ "$(printf '%s\n' "$candidate_meta" | run_sql)" == "$direct_reading_meta" ]]
run_sql <<'SQL'
INSERT INTO public.subscribers(id,tenant_id,site_id,full_name,subscriber_no,phone,whatsapp_number)
 VALUES(390090,10,100,'PR359 atomic online','PR359-ATOMIC-ONLINE','0590000094','0590000094'),
 (390091,10,100,'PR359 atomic offline','PR359-ATOMIC-OFFLINE','0590000095','0590000095');
INSERT INTO public.meter_readings(id,tenant_id,subscriber_id,status,reading_value,consumption_kwh,is_opening_baseline,reading_at)
 VALUES(390090,10,390090,'approved',100,0,true,now()-interval '2 days'),
 (390091,10,390091,'approved',100,0,true,now()-interval '2 days');
SQL
atomic_state() {
 printf '%s|%s|%s\n' "$(composition_state)" "$(issuer_fingerprint)" "$(reading_fingerprint)"
}
atomic_online_op="35900000-0000-4000-8000-000000000085"
atomic_offline_op="35900000-0000-4000-8000-000000000086"
atomic_at="date_trunc('day',now() AT TIME ZONE 'UTC') AT TIME ZONE 'UTC' + interval '1 hour'"
atomic_period="to_char($atomic_at,'YYYY-MM')"
atomic_hash="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
atomic_online_args="10,100,1,390090,'$atomic_online_op',$atomic_at,108,'ocr','atomic-photo-original','$atomic_hash','PR359 atomic online',false,false,false"
atomic_offline_args="10,100,1,390091,'$atomic_offline_op',$atomic_at,109,'manual',NULL,NULL,'PR359 atomic offline',false,false,false"
atomic_online="SELECT reading_id::text||'|'||invoice_id::text||'|'||already_processed::text FROM public.powerhub_create_reading_and_issue_invoice($atomic_online_args,current_date+interval '7 days',$atomic_period);"
atomic_offline="SELECT reading_id::text||'|'||invoice_id::text||'|'||invoice_no||'|'||already_processed::text FROM public.powerhub_create_reading_and_issue_invoice_with_offline_number($atomic_offline_args,current_date+interval '7 days',$atomic_period,'$fresh_grant','$fresh_device','$fresh_second','$claim_year');"
atomic_before="$(atomic_state)"
wait_pair "$(wrap_receive "$atomic_online")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(atomic_state)" == "$atomic_before" ]]
wait_pair "$(wrap_receive "$atomic_online")" "$atomic_online" COMMIT tenant10
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|true$ ]]
atomic_before="$(atomic_state)"
run_sql <<SQL
DO \$verify\$ DECLARE rid bigint; iid bigint; r record; BEGIN
 SELECT id INTO STRICT rid FROM public.meter_readings WHERE tenant_id=10 AND subscriber_id=390090 AND client_operation_id='$atomic_online_op' AND status='approved' AND pr359_original_request_fingerprint LIKE 'reading-create-v1:%' AND pr359_atomic_request_fingerprint LIKE 'reading-atomic-v1:%';
 SELECT id INTO STRICT iid FROM public.invoices WHERE tenant_id=10 AND reading_id=rid AND total_amount=8;
 SELECT * INTO r FROM public.powerhub_create_reading_and_issue_invoice(10,100,1,390090,'$atomic_online_op',$atomic_at,108.00,'ocr','atomic-photo-retry','$atomic_hash',' PR359 atomic online ',false,false,false,current_date+interval '8 days',$atomic_period);
 IF r.reading_id IS DISTINCT FROM rid OR r.invoice_id IS DISTINCT FROM iid OR r.already_processed IS DISTINCT FROM true THEN RAISE EXCEPTION 'atomic online normalized replay mismatch'; END IF;
 IF (SELECT due_date FROM public.invoices WHERE id=iid) IS DISTINCT FROM (current_date+interval '7 days') THEN
  RAISE EXCEPTION 'online replay changed original invoice due date';
 END IF;
 BEGIN
  PERFORM * FROM public.powerhub_create_reading_and_issue_invoice_with_offline_number($atomic_online_args,current_date+interval '7 days',$atomic_period,'$fresh_grant','$fresh_device','$fresh_second','$claim_year');
  RAISE EXCEPTION 'online to offline conversion accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'READING_ATOMIC_INTENT_MISMATCH' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_reading_and_issue_invoice($intent_args,'2026-12-08T12:00:00Z','2026-12');
  RAISE EXCEPTION 'direct reading promoted without atomic intent';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'READING_ATOMIC_INTENT_MISMATCH' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_reading_and_issue_invoice(10,100,1,390090,'$atomic_online_op',$atomic_at,108,'ocr','atomic-photo-retry','bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb','PR359 atomic online',false,false,false,current_date+interval '7 days',$atomic_period);
  RAISE EXCEPTION 'changed photo accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'READING_INTENT_MISMATCH' THEN RAISE; END IF; END;
 IF coalesce(current_setting('powerhub.offline_invoice_claim',true),'')<>'' THEN RAISE EXCEPTION 'claim GUC leaked after rejected conversion'; END IF;
 IF EXISTS(SELECT 1 FROM public.powerhub_offline_number_claims c WHERE c.grant_id='$fresh_grant' AND c.number_value=$fresh_second) THEN RAISE EXCEPTION 'online conversion consumed offline number'; END IF;
END \$verify\$;
SQL
[[ "$(atomic_state)" == "$atomic_before" ]]
echo PR359_ATOMIC_ONLINE_READING_INTENT_CANDIDATE_PASS

wait_pair "$(wrap_receive "$atomic_offline")" "$(wrap_receive "$expense_b")" ROLLBACK tenant10
[[ "$(atomic_state)" == "$atomic_before" ]]
wait_pair "$(wrap_receive "$atomic_offline")" "$atomic_offline" COMMIT tenant10
atomic_invoice_no="$(printf 'INV-%s-%08d' "$claim_year" "$fresh_second")"
[[ "$(cat "$tmp/b.out")" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|$atomic_invoice_no\|true$ ]]
atomic_before="$(atomic_state)"
run_sql <<SQL
DO \$verify\$ DECLARE rid bigint; iid bigint; r record; BEGIN
 SELECT id INTO STRICT rid FROM public.meter_readings WHERE tenant_id=10 AND subscriber_id=390091 AND client_operation_id='$atomic_offline_op' AND status='approved' AND pr359_original_request_fingerprint LIKE 'reading-create-v1:%' AND pr359_atomic_request_fingerprint LIKE 'reading-atomic-v1:%';
 SELECT id INTO STRICT iid FROM public.invoices WHERE tenant_id=10 AND reading_id=rid AND invoice_no='$atomic_invoice_no' AND total_amount=9;
 IF (SELECT count(*) FROM public.powerhub_offline_number_claims c WHERE c.grant_id='$fresh_grant' AND c.number_value=$fresh_second AND c.client_operation_id='$atomic_offline_op' AND c.tenant_id=10 AND c.site_id=100 AND c.user_id=1 AND c.device_id='$fresh_device')<>1 THEN RAISE EXCEPTION 'atomic offline claim missing'; END IF;
 BEGIN
  PERFORM * FROM public.powerhub_create_reading_and_issue_invoice($atomic_offline_args,current_date+interval '7 days',$atomic_period);
  RAISE EXCEPTION 'offline to online conversion accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'READING_ATOMIC_INTENT_MISMATCH' THEN RAISE; END IF; END;
 BEGIN
  PERFORM * FROM public.powerhub_create_reading_and_issue_invoice_with_offline_number($atomic_offline_args,current_date+interval '7 days',$atomic_period,'$fresh_grant','$fresh_device','$fresh_next','$claim_year');
  RAISE EXCEPTION 'changed offline claim accepted';
 EXCEPTION WHEN SQLSTATE 'P0001' THEN IF SQLERRM<>'READING_ATOMIC_INTENT_MISMATCH' THEN RAISE; END IF; END;
 BEGIN
  UPDATE public.meter_readings SET reading_value=110,notes='later correction' WHERE id=rid;
  SELECT * INTO r FROM public.powerhub_create_reading_and_issue_invoice_with_offline_number($atomic_offline_args,current_date+interval '8 days',$atomic_period,'$fresh_grant','$fresh_device','$fresh_second','$claim_year');
  IF r.reading_id IS DISTINCT FROM rid OR r.invoice_id IS DISTINCT FROM iid OR r.already_processed IS DISTINCT FROM true THEN RAISE EXCEPTION 'immutable offline replay after edit mismatch'; END IF;
  RAISE EXCEPTION 'PR359_RESTORE_ATOMIC_EDIT' USING ERRCODE='P3591';
 EXCEPTION WHEN SQLSTATE 'P3591' THEN IF SQLERRM<>'PR359_RESTORE_ATOMIC_EDIT' THEN RAISE; END IF; END;
 IF (SELECT due_date FROM public.invoices WHERE id=iid) IS DISTINCT FROM (current_date+interval '7 days') THEN
  RAISE EXCEPTION 'offline replay changed original invoice due date';
 END IF;
 IF coalesce(current_setting('powerhub.offline_invoice_claim',true),'')<>'' THEN RAISE EXCEPTION 'claim context leaked'; END IF;
END \$verify\$;
SQL
[[ "$(atomic_state)" == "$atomic_before" ]]
[[ "$(printf '%s\n' "$atomic_offline" | run_sql)" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|$atomic_invoice_no\|true$ ]]
[[ "$(atomic_state)" == "$atomic_before" ]]
echo PR359_ATOMIC_OFFLINE_READING_INTENT_CANDIDATE_PASS
run_sql <"$tmp/atomic-intent-original.sql"
printf '%s\n' "$atomic_defs" | run_sql >"$tmp/atomic-intent-restored.sql"
cmp "$tmp/atomic-intent-original.sql" "$tmp/atomic-intent-restored.sql"
[[ "$(printf '%s\n' "$candidate_meta" | run_sql)" == "$direct_reading_meta" ]]
run_sql <<'SQL'
ALTER TABLE public.meter_readings DROP COLUMN pr359_atomic_request_fingerprint;
SQL
echo PR359_ATOMIC_READING_INTENT_DEFINITIONS_RESTORED_PASS

run_sql <"$tmp/direct-reading-pre-intent.sql"
printf '%s\n' "$direct_reading_defs" | run_sql >"$tmp/direct-reading-restored.sql"
cmp "$tmp/direct-reading-pre-intent.sql" "$tmp/direct-reading-restored.sql"
[[ "$(printf '%s\n' "$candidate_meta" | run_sql)" == "$direct_reading_meta" ]]
run_sql <<'SQL'
ALTER TABLE public.meter_readings DROP COLUMN pr359_original_request_fingerprint;
SQL
echo PR359_DIRECT_READING_INTENT_DEFINITION_RESTORED_PASS
echo PR359_DIRECT_READING_LEGACY_COMPATIBILITY_APPROVED=FALSE
echo PR359_ATOMIC_READING_MODE_INTENT_APPROVED=FALSE

run_sql <"$tmp/outer-original.sql"
printf '%s\n' "$outer_defs" | run_sql >"$tmp/outer-restored.sql"
cmp "$tmp/outer-original.sql" "$tmp/outer-restored.sql"
[[ "$(printf '%s\n' "$outer_meta" | run_sql)" == "$outer_meta_before" ]]
echo PR359_SUBSCRIBER_OUTER_DEFINITIONS_RESTORED_PASS

echo PR359_SUBSCRIBER_COMPOSITION_FULL_INTENT_APPROVED=FALSE


run_sql <<'SQL'
DROP TRIGGER powerhub_apply_subscriber_credit_after_invoice_insert ON public.invoices;
DO $verify$ BEGIN
 IF (SELECT md5(prosrc) FROM pg_proc WHERE oid='public.powerhub_apply_subscriber_credit_after_invoice_insert()'::regprocedure) IS DISTINCT FROM 'c0dd6db142394a1d5f9d28c9a65b6fba'
 THEN RAISE EXCEPTION 'credit trigger definition changed unexpectedly'; END IF;
END $verify$;
SQL

run_sql <"$tmp/composed-prelock-original.sql"
printf '%s\n' "$candidate_defs" | run_sql >"$tmp/composed-prelock-restored.sql"
cmp "$tmp/composed-prelock-original.sql" "$tmp/composed-prelock-restored.sql"
[[ "$(printf '%s\n' "$candidate_meta" | run_sql)" == "$candidate_meta_before" ]]
echo PR359_SUPPLIER_COMPANY_EARLY_PRELOCK_DEFINITIONS_RESTORED_PASS
echo PR359_SUPPLIER_COMPANY_PRELOCK_RELEASE_APPROVED=FALSE
echo PR359_GLOBAL_LOCK_ORDER_APPROVED=FALSE
