# Sourced only by the independent restore, which supplies runtime_sql.
# The clone is discarded by its existing cleanup; no hosted connection.
cba_finance_fk_replay() (
 set -Eeuo pipefail
 [[ "$(runtime_sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND current_user='postgres' AND current_setting('cron.launch_active_jobs',true)='off'" </dev/null)" == t ]]
 local scope tenant site actor cash wallet transfer expense t_expected e_expected response ready
 scope="$(runtime_sql -qAt <<'SQL'
WITH fixture AS (
 SELECT t.id,u.id AS actor
 FROM public.tenants t
 JOIN public.tenant_members tm ON tm.tenant_id=t.id AND tm.is_active AND tm.role='owner'
 JOIN public.users u ON u.id=tm.user_id AND u.email='cba-correction-race-maker@example.invalid'
 WHERE t.slug='cba-correction-race-fixture'
), fresh_site AS (
 INSERT INTO public.sites(tenant_id,name,code,status)
 SELECT id,'CB-A finance replay isolated site','CBA-FK-REPLAY-'||id,'active' FROM fixture
 RETURNING id,tenant_id
)
SELECT f.id,s.id,f.actor FROM fixture f JOIN fresh_site s ON s.tenant_id=f.id;
SQL
 )"
 [[ "$scope" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|[1-9][0-9]*$ ]]
 IFS='|' read -r tenant site actor <<<"$scope"
 # Never open or edit an existing settlement. The correction fixture's old
 # site has a locked settlement and rejects changes to account links.
 [[ "$(runtime_sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.financial_settlements WHERE tenant_id=$tenant AND site_id=$site);" </dev/null)" == t ]]
 local ids
 ids="$(runtime_sql -qAt <<SQL
WITH inserted AS (
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES ($tenant,'CB-A replay source','cash',50,'#64748b',true),
        ($tenant,'CB-A replay destination','cash',0,'#64748b',true)
 RETURNING id,name
)
SELECT id FROM inserted ORDER BY CASE name WHEN 'CB-A replay source' THEN 1 ELSE 2 END;
SQL
 )"
 local -a accounts
 readarray -t accounts <<<"$ids"
 [[ "${#accounts[@]}" == 2 && "${accounts[0]}" =~ ^[1-9][0-9]*$ && "${accounts[1]}" =~ ^[1-9][0-9]*$ ]]
 cash="${accounts[0]}" wallet="${accounts[1]}"
 runtime_sql -q -c "INSERT INTO public.company_account_sites(tenant_id,account_id,site_id) VALUES($tenant,$cash,$site),($tenant,$wallet,$site);" </dev/null
 echo 'PR359_CBA_FINANCE_FK_FIXTURE_READY fresh_site=true existing_settlements_untouched=true'
 transfer="SELECT from_transaction_id::text||'|'||to_transaction_id::text||'|'||replayed::text FROM public.powerhub_transfer_company_accounts_idempotent($tenant,$site,$actor,$cash,$wallet,3,'CB-A FK replay transfer','cba00000-0000-4000-8000-000000000961');"
 expense="SELECT expense_id::text||'|'||transaction_id::text||'|'||replayed::text FROM public.powerhub_create_expense_classified_idempotent($tenant,$site,$actor,NULL,$cash,'other','CB-A FK replay expense',4,'CBA-FK-REPLAY-EXPENSE','cba00000-0000-4000-8000-000000000962','non_operating');"
 t_expected="$(runtime_sql -qAt -c "SET ROLE service_role; $transfer" </dev/null)"
 e_expected="$(runtime_sql -qAt -c "SET ROLE service_role; $expense" </dev/null)"
 [[ "$t_expected" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|false$ && "$e_expected" =~ ^[1-9][0-9]*\|[1-9][0-9]*\|false$ ]]
 local debit credit exp tx ignored
 IFS='|' read -r debit credit ignored <<<"$t_expected"
 IFS='|' read -r exp tx ignored <<<"$e_expected"
 local holder=''
 trap 'if [[ -n "$holder" ]]; then kill "$holder" 2>/dev/null || :; wait "$holder" 2>/dev/null || :; fi' EXIT
 coproc FK_HOLDER { runtime_sql -qAt; }
 holder="$FK_HOLDER_PID"
 local fk_in="${FK_HOLDER[1]}" fk_out="${FK_HOLDER[0]}"
 cat >&"$fk_in" <<SQL
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='12s';
DO \$hold\$
DECLARE n bigint;
BEGIN
 PERFORM 1 FROM public.expenses WHERE tenant_id=$tenant AND id=$exp FOR UPDATE;
 GET DIAGNOSTICS n=ROW_COUNT;
 IF n<>1 THEN RAISE EXCEPTION 'expense FK parent holder mismatch'; END IF;
 PERFORM 1 FROM public.account_transactions WHERE tenant_id=$tenant
 AND id IN($debit,$credit,$tx) ORDER BY id FOR UPDATE;
 GET DIAGNOSTICS n=ROW_COUNT;
 IF n<>3 THEN RAISE EXCEPTION 'account transaction FK parent holder mismatch'; END IF;
END \$hold\$;
SELECT 'FK_PARENTS_HELD';
SQL
 IFS= read -r -t 8 ready <&"$fk_out"
 [[ "$ready" == FK_PARENTS_HELD ]]
 response="$(printf '%s\n' "SET lock_timeout='1500ms';" "SET statement_timeout='5s';" 'SET ROLE service_role;' "$transfer" "$expense" | runtime_sql -qAt)"
 [[ "$response" == "${t_expected%false}true"$'\n'"${e_expected%false}true" ]]
 printf '%s\n' 'ROLLBACK;' '\q' >&"$fk_in"
 wait "$holder"
 holder=''
 [[ "$(runtime_sql -qAt -c "SELECT
   (SELECT count(*) FROM public.account_transactions WHERE tenant_id=$tenant AND account_id IN($cash,$wallet))=3
   AND (SELECT count(*) FROM public.expenses WHERE tenant_id=$tenant AND company_account_id IN($cash,$wallet))=1
   AND EXISTS(SELECT 1 FROM public.company_account_movement_operations WHERE tenant_id=$tenant
     AND operation_key='cba00000-0000-4000-8000-000000000961' AND (primary_transaction_id,counterpart_transaction_id)=($debit,$credit))
   AND EXISTS(SELECT 1 FROM public.powerhub_expense_offline_operation_results WHERE tenant_id=$tenant
     AND operation_key='cba00000-0000-4000-8000-000000000962' AND (expense_id,transaction_id)=($exp,$tx));" </dev/null)" == t ]]
 echo 'PR359_COMPANY_TRANSFER_OFFLINE_EXPENSE_FK_PARENT_REPLAY_PASS parents=4 unchanged_ids=true postings=3 expenses=1'
)
