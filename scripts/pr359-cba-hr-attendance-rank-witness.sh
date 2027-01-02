#!/usr/bin/env bash
# Single-holder rank observation, not a deadlock reproduction. This fixture
# never connects to hosted databases or changes an application migration.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 ]]
[[ "${PGHOST:-}" == 127.0.0.1 && "${PGPORT:-}" == 5432 && "${PGUSER:-}" == postgres ]]
sql() { psql -X -w -qAt -d hr_delta_sync_test -v ON_ERROR_STOP=1 "$@"; }
[[ "$(sql -c "SELECT current_database()='hr_delta_sync_test' AND current_user='postgres' AND session_user=current_user AND NOT pg_is_in_recovery() AND (SELECT count(*) FROM sites WHERE tenant_id=10 AND id IN(100,200))=2")" == t ]]
# Refuse a drifted trigger implementation or attachment. Preserve its ACL and
# owner exactly; the replacement below is committed only in the disposable DB.
[[ "$(sql -c "SELECT count(*) FROM pg_trigger WHERE tgrelid='public.employee_attendance'::regclass AND tgfoid='public.powerhub_capture_hr_attendance_delta_sync_change()'::regprocedure AND tgname='powerhub_delta_hr_attendance' AND tgenabled='O' AND NOT tgisinternal")" == 1 ]]
[[ "$(sql -c "SELECT md5(prosrc)='5bf94775dbc842372facccf9663aaecd' FROM pg_proc WHERE oid='public.powerhub_capture_hr_attendance_delta_sync_change()'::regprocedure")" == t ]]
work="$(mktemp -d)"
holder_pid='' worker_pid='' row=''
sql -c "SELECT pg_get_functiondef('public.powerhub_capture_hr_attendance_delta_sync_change()'::regprocedure)" >"$work/original.sql"
printf ';\n' >>"$work/original.sql"
original="$(sql -c "SELECT md5(prosrc)||'|'||proowner||'|'||proacl::text FROM pg_proc WHERE oid='public.powerhub_capture_hr_attendance_delta_sync_change()'::regprocedure")"
restore() {
  : >"$work/release"
  [[ -z "$holder_pid" ]] || wait "$holder_pid" || :
  [[ -z "$worker_pid" ]] || wait "$worker_pid" || :
  sql -f "$work/original.sql" >/dev/null || :
  if [[ "$row" =~ ^[1-9][0-9]*$ ]]; then
    sql -c "DELETE FROM public.employee_attendance WHERE id=$row" >/dev/null || :
  fi
  rm -rf "$work"
}
trap restore EXIT
row="$(sql -c "INSERT INTO public.employee_attendance(tenant_id,employee_id,site_id,work_date,regular_hours) SELECT 10,id,200,date '2199-01-02',1 FROM public.employees WHERE tenant_id=10 AND site_id IS NULL AND full_name='Shared employee renamed' RETURNING id")"
[[ "$row" =~ ^[1-9][0-9]*$ ]]
observe_rank() {
  local source="$1" dest="$2" expected="$3" phase="$4" ready=false answer=''
  [[ "$source" == 100 || "$source" == 200 ]]
  [[ "$dest" == 100 || "$dest" == 200 ]]
  [[ "$source" != "$dest" && "$(sql -c "SELECT site_id FROM public.employee_attendance WHERE id=$row")" == "$source" ]]
  rm -f "$work/release"
  (
    cat <<'SQL'
BEGIN;
SET LOCAL application_name='cba-hr-rank-holder';
SET LOCAL statement_timeout='8s';
SET LOCAL idle_in_transaction_session_timeout='15s';
SELECT pg_advisory_xact_lock(hashtextextended('10:200:hr_attendance',0));
SQL
    for _ in {1..100}; do [[ ! -e "$work/release" ]] || break; sleep 0.1; done
    printf 'ROLLBACK;\n'
  ) | sql >"$work/holder.log" 2>&1 &
  holder_pid=$!
  for _ in {1..50}; do
    if [[ "$(sql -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity a JOIN pg_locks l ON a.pid=l.pid WHERE a.datname=current_database() AND a.application_name='cba-hr-rank-holder' AND l.locktype='advisory' AND l.granted AND a.state='idle in transaction')")" == t ]]; then ready=true; break; fi
    sleep 0.1
  done
  [[ "$ready" == true ]]
  (
    sql <<SQL
BEGIN;
SET LOCAL application_name='cba-hr-rank-worker';
SET LOCAL statement_timeout='12s';
UPDATE public.employee_attendance SET site_id=$dest WHERE id=$row;
ROLLBACK;
SQL
  ) >"$work/worker.log" 2>&1 &
  worker_pid=$!
  for _ in {1..50}; do
    answer="$(sql -c "WITH wanted AS(SELECT hashtextextended('10:100:hr_attendance',0) lo,hashtextextended('10:200:hr_attendance',0) hi), worker AS(SELECT pid FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba-hr-rank-worker') SELECT CASE WHEN EXISTS(SELECT 1 FROM worker w JOIN pg_locks l ON l.pid=w.pid CROSS JOIN wanted k WHERE l.locktype='advisory' AND NOT l.granted AND l.objsubid=1 AND l.classid::bigint=((k.hi>>32)&4294967295) AND l.objid::bigint=(k.hi&4294967295)) THEN CASE WHEN EXISTS(SELECT 1 FROM worker w JOIN pg_locks l ON l.pid=w.pid CROSS JOIN wanted k WHERE l.locktype='advisory' AND l.granted AND l.objsubid=1 AND l.classid::bigint=((k.lo>>32)&4294967295) AND l.objid::bigint=(k.lo&4294967295)) THEN 'lower-held' ELSE 'lower-not-held' END ELSE 'not-observed' END")"
    [[ "$answer" == not-observed ]] || break
    sleep 0.1
  done
  : >"$work/release"
  wait "$holder_pid"; holder_pid=''
  wait "$worker_pid"; worker_pid=''
  [[ "$answer" == "$expected" && "$(sql -c "SELECT site_id FROM public.employee_attendance WHERE id=$row")" == "$source" ]]
  printf 'PR359_CBA_HR_ATTENDANCE_RANK_OBSERVED phase=%s old_site=%s new_site=%s lower_key=%s rolled_back=true global_order_approved=false\n' "$phase" "$source" "$dest" "$answer"
}
# On the historical order, moving from higher to lower waits on the higher
# scope first. Only a single wait is measured; no competing writer or deadlock.
observe_rank 200 100 lower-not-held historical
sql <<'SQL'
CREATE OR REPLACE FUNCTION public.powerhub_capture_hr_attendance_delta_sync_change()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,public,pg_temp
AS $candidate$
BEGIN
  IF TG_OP='DELETE' THEN
    PERFORM public.powerhub_refresh_hr_attendance_delta_scope(OLD.tenant_id,OLD.site_id);
    RETURN OLD;
  END IF;
  IF TG_OP='UPDATE' AND (OLD.tenant_id IS DISTINCT FROM NEW.tenant_id OR OLD.site_id IS DISTINCT FROM NEW.site_id) THEN
    IF (OLD.tenant_id,OLD.site_id)<(NEW.tenant_id,NEW.site_id) THEN
      PERFORM public.powerhub_refresh_hr_attendance_delta_scope(OLD.tenant_id,OLD.site_id);
      PERFORM public.powerhub_refresh_hr_attendance_delta_scope(NEW.tenant_id,NEW.site_id);
    ELSE
      PERFORM public.powerhub_refresh_hr_attendance_delta_scope(NEW.tenant_id,NEW.site_id);
      PERFORM public.powerhub_refresh_hr_attendance_delta_scope(OLD.tenant_id,OLD.site_id);
    END IF;
  ELSE
    PERFORM public.powerhub_refresh_hr_attendance_delta_scope(NEW.tenant_id,NEW.site_id);
  END IF;
  RETURN NEW;
END
$candidate$;
SQL
# CREATE OR REPLACE must preserve the exact ACL and owner; body intentionally differs.
candidate="$(sql -c "SELECT md5(prosrc)||'|'||proowner||'|'||proacl::text FROM pg_proc WHERE oid='public.powerhub_capture_hr_attendance_delta_sync_change()'::regprocedure")"
[[ "${original#*|}" == "${candidate#*|}" && "$original" != "$candidate" ]]
observe_rank 200 100 lower-held candidate
# Verify committed source movement and both Delta projections on the candidate.
sql -c "UPDATE public.employee_attendance SET site_id=100 WHERE id=$row"
[[ "$(sql -c "SELECT NOT EXISTS(SELECT 1 FROM jsonb_array_elements(public.powerhub_get_hr_sync_snapshot(10,200,'hr_attendance')->'rows') v WHERE v->'attendance'->>'id'='$row') AND EXISTS(SELECT 1 FROM jsonb_array_elements(public.powerhub_get_hr_sync_snapshot(10,100,'hr_attendance')->'rows') v WHERE v->'attendance'->>'id'='$row')")" == t ]]
observe_rank 100 200 lower-held candidate
sql -f "$work/original.sql" >/dev/null
[[ "$(sql -c "SELECT md5(prosrc)||'|'||proowner||'|'||proacl::text FROM pg_proc WHERE oid='public.powerhub_capture_hr_attendance_delta_sync_change()'::regprocedure")" == "$original" ]]
sql -c "DELETE FROM public.employee_attendance WHERE id=$row" >/dev/null
row=''
echo 'PR359_CBA_HR_ATTENDANCE_SCOPE_RANK_CANDIDATE_PASS historical_reverse_order_observed=true candidate_both_directions_ordered=true delta_projection_preserved=true exact_trigger_restored=true hosted=false global_order_approved=false release_authorized=false'
