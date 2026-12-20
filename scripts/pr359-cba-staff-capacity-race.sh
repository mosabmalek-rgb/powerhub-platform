#!/usr/bin/env bash
# Exercise real restore and assignment writers in the disposable restore.
cba_staff_capacity_race() (
 set -euo pipefail
 [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]]
 [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]]
 work="$(mktemp -d)"
 holder= waiter=
 trap ': >"$work/abort"; for pid in "$holder" "$waiter"; do if [[ -n "$pid" ]]; then wait "$pid" || :; fi; done; rm -rf "$work"' EXIT
 scope="$(sql -qAt <<'SQL'
BEGIN;
DO $fixture$
DECLARE package text; t bigint; s bigint; s2 bigint; uid uuid; u bigint; i integer;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_STAFF_CAPACITY_DISPOSABLE_ONLY'; END IF;
 SELECT p.package_code INTO STRICT package FROM public.package_feature_policies p
 JOIN public.feature_catalog f ON f.feature_key=p.feature_key AND f.is_active
 WHERE p.feature_key='platform_users' AND p.policy='included' AND public.powerhub_catalog_package(p.package_code) IS NOT NULL
 ORDER BY p.package_code LIMIT 1;
 INSERT INTO public.tenants(name,slug,status,package_code) VALUES('CB-A staff capacity race','cba-staff-capacity-race','active',package) RETURNING id INTO t;
 INSERT INTO public.sites(tenant_id,name,code,status) VALUES(t,'CB-A staff capacity site','CBA-ST-'||t::text,'active') RETURNING id INTO s;
 INSERT INTO public.sites(tenant_id,name,code,status) VALUES(t,'CB-A second capacity site','CBA-ST2-'||t::text,'active') RETURNING id INTO s2;
 INSERT INTO public.tenant_subscriptions(tenant_id,package_code,status,billing_cycle,started_at,ends_at,auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
 VALUES(t,package,'active','monthly',now()-interval '1 day',now()+interval '20 days',false,0,NULL,false,NULL);
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit) VALUES(t,'platform_users','enabled','manual',1);
 IF NOT EXISTS(SELECT 1 FROM public.powerhub_resolve_tenant_feature_policy(t,'platform_users') p WHERE p.eligible AND p.enabled AND p.effective_limit=1)
 THEN RAISE EXCEPTION 'CB_A_STAFF_CAPACITY_FIXTURE_POLICY'; END IF;
 FOR i IN 0..2 LOOP
  uid:=gen_random_uuid();
  INSERT INTO auth.users(id,email,aud,role) VALUES(uid,'cba-staff-capacity-'||i||'@example.invalid','authenticated','authenticated');
  INSERT INTO public.users(auth_user_id,email,name,role,account_status)
   VALUES(uid,'cba-staff-capacity-'||i||'@example.invalid','CB-A staff capacity','user','active') ON CONFLICT(auth_user_id) DO NOTHING;
  SELECT id INTO STRICT u FROM public.users WHERE auth_user_id=uid;
  INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
   VALUES(t,u,CASE WHEN i=0 THEN 'owner' ELSE 'member' END,i=0,CASE WHEN i=0 THEN 'active' ELSE 'suspended' END);
  IF i<2 THEN
   INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role,is_active,archived_at)
    VALUES(t,s,u,CASE WHEN i=0 THEN 'owner' ELSE 'manager' END,i=0,CASE WHEN i=0 THEN NULL ELSE now() END);
  END IF;
 END LOOP;
END $fixture$;
SELECT t.id,s.id,s2.id,(SELECT id FROM public.users WHERE email='cba-staff-capacity-0@example.invalid'),
 (SELECT p.id FROM public.staff_profiles p JOIN public.users u ON u.id=p.user_id WHERE p.tenant_id=t.id AND u.email='cba-staff-capacity-1@example.invalid'),
 (SELECT id FROM public.users WHERE email='cba-staff-capacity-2@example.invalid')
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id AND s.code='CBA-ST-'||t.id::text
 JOIN public.sites s2 ON s2.tenant_id=t.id AND s2.code='CBA-ST2-'||t.id::text WHERE t.slug='cba-staff-capacity-race';
COMMIT;
SQL
 )"
 [[ "$scope" =~ ^[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+$ ]]
 IFS='|' read -r tenant site other_site actor first target <<<"$scope"
 [[ "$site" != "$other_site" ]]
 # Prove the second operation is otherwise valid with the last seat free.
 # Leave the same starting state for the committed race.
 probe="$(sql -qAt <<SQL
BEGIN;
SET LOCAL ROLE service_role;
SELECT profile_id,target_user_id FROM public.powerhub_assign_existing_staff($tenant,$other_site,$actor,$target,'manager',false);
ROLLBACK;
SQL
 )"
 [[ "$probe" =~ ^[0-9]+\|"$target"$ ]]
 cba_hold_until_observed "$work" COMMIT >"$work/holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='30s';
SET LOCAL ROLE service_role;
SET LOCAL idle_in_transaction_session_timeout='35s';
SELECT profile_id,is_active,replayed FROM public.powerhub_update_staff_profile_status($tenant,$site,$actor,$first,'restore',NULL,NULL,true);
SET LOCAL application_name='cba_staff_capacity_holder';
SQL
 holder=$!
 ready=false
 for ((i=0;i<60;i++)); do
  if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_staff_capacity_holder' AND state='idle in transaction' AND wait_event='ClientRead');" </dev/null)" == t ]]; then ready=true; break; fi
  kill -0 "$holder" 2>/dev/null || break
  sleep 0.1
 done
 [[ "$ready" == true ]] || { cat "$work/holder" >&2; exit 1; }
 sql -qAt -v VERBOSITY=verbose >"$work/waiter" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='30s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_staff_capacity_waiter';
SELECT profile_id,target_user_id FROM public.powerhub_assign_existing_staff($tenant,$other_site,$actor,$target,'manager',false);
COMMIT;
SQL
 waiter=$!
 blocked=false
 for ((i=0;i<60;i++)); do
  if [[ "$(sql -qAt -c "WITH k AS (SELECT hashtextextended('staff-assignment:$tenant',0) AS key) SELECT EXISTS(SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid)) JOIN pg_locks l ON l.pid=w.pid AND NOT l.granted AND l.locktype='advisory' CROSS JOIN k WHERE w.datname=current_database() AND h.datname=current_database() AND w.application_name='cba_staff_capacity_waiter' AND h.application_name='cba_staff_capacity_holder' AND l.objsubid=1 AND l.classid::bigint=((k.key>>32)&4294967295) AND l.objid::bigint=(k.key&4294967295));" </dev/null)" == t ]]; then blocked=true; break; fi
  kill -0 "$waiter" 2>/dev/null || break
  sleep 0.1
 done
 [[ "$blocked" == true ]] || { cat "$work/waiter" >&2; echo CB_A_STAFF_CAPACITY_EXACT_LOCK_NOT_OBSERVED >&2; exit 1; }
 : >"$work/release"
 if ! wait "$holder"; then holder=; cat "$work/holder" >&2; exit 1; fi
 holder=
 [[ "$(head -n1 "$work/holder")" == "$first|t|f" ]]
 if wait "$waiter"; then waiter=; echo CB_A_STAFF_CAPACITY_OVERBOOKED >&2; exit 1; fi
 waiter=
 grep -Eq 'ERROR: +P0001: SUBACCOUNT_LIMIT_REACHED' "$work/waiter" || { cat "$work/waiter" >&2; exit 1; }
 result="$(sql -qAt <<SQL
BEGIN;
SET LOCAL ROLE service_role;
SELECT profile_id,is_active,replayed FROM public.powerhub_update_staff_profile_status($tenant,$site,$actor,$first,'restore',NULL,NULL,true);
COMMIT;
SQL
 )"
 [[ "$result" == "$first|t|t" ]]
 [[ "$(sql -qAt -c "SELECT (SELECT count(*) FROM public.staff_profiles WHERE tenant_id=$tenant AND role='manager' AND is_active AND archived_at IS NULL)=1 AND (SELECT count(*) FROM public.tenant_members WHERE tenant_id=$tenant AND role='member' AND is_active AND membership_status='active')=1 AND (SELECT count(*) FROM public.audit_logs WHERE tenant_id=$tenant AND entity_type='staff_profile' AND action='restore')=1 AND EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=$tenant AND site_id=$site AND user_id=$actor AND entity_type='staff_profile' AND entity_id=$first::text AND action='restore') AND NOT EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=$tenant AND entity_type='staff_profile' AND action='assign_role') AND NOT EXISTS(SELECT 1 FROM public.staff_profiles WHERE tenant_id=$tenant AND user_id=$target) AND EXISTS(SELECT 1 FROM public.tenant_members WHERE tenant_id=$tenant AND user_id=$target AND NOT is_active AND membership_status='suspended');" </dev/null)" == t ]]
 printf '%s\n' '{"format":"powerhub-cba-local-staff-capacity-race-v3","distinctSites":true,"assignmentProbeRolledBack":true,"competingAssignmentDenied":true,"sharedAssignmentLockObserved":true,"successfulRestorations":1,"capacityDenied":1,"exactReplay":true,"activeSubaccounts":1,"restoreAudits":1,"globalLockOrderApproved":false}'
)
