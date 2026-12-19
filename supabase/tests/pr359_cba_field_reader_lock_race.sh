#!/usr/bin/env bash
# Dedicated CI database only. Race the real membership trigger with the
# explicit-time reconciliation used by expiry; no fixture-only writer.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${PGHOST:-}" == 127.0.0.1 && "${PGPORT:-}" == 5432 && "$#" == 0 ]] || exit 2
sql(){ stdbuf -oL psql -X -w -qAt -d field_reading_distribution_test -v ON_ERROR_STOP=1; }
work="$(mktemp -d)"
holder= membership= expiry=
cleanup(){
 for pid in "$holder" "$membership" "$expiry"; do
  [[ -z "$pid" ]] || { kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; }
 done
 rm -rf "$work"
}
trap cleanup EXIT
sql <<'SQL'
DO $guard$
BEGIN
 IF current_database()<>'field_reading_distribution_test' OR current_user<>'postgres'
 OR to_regprocedure('public.powerhub_reconcile_field_reader_selection_at(bigint,bigint,bigint,timestamptz)') IS NULL
 OR to_regprocedure('public.powerhub_reconcile_expired_field_readers(timestamptz,integer)') IS NULL
 OR EXISTS(SELECT 1 FROM public.tenants WHERE id IN (710,720,740)) THEN
  RAISE EXCEPTION 'CB_A_FIELD_READER_RACE_DISPOSABLE_ONLY';
 END IF;
END $guard$;
BEGIN;
INSERT INTO public.tenants VALUES (710),(720);
INSERT INTO public.sites(id,tenant_id) VALUES (711,710),(712,710),(721,720);
INSERT INTO public.users(id) VALUES (731),(732),(733);
INSERT INTO public.tenant_members(tenant_id,user_id,role,expires_at)
VALUES (710,731,'member',NULL),(710,732,'member',now()+interval '1 day'),(710,733,'member',NULL),
       (720,731,'member',NULL),(720,733,'member',NULL);
INSERT INTO public.staff_profiles(tenant_id,site_id,user_id,role)
VALUES (710,NULL,731,'technician'),(710,NULL,732,'technician'),(710,NULL,733,'technician'),
       (720,NULL,731,'technician'),(720,NULL,733,'technician');
-- Insert higher site first so incidental heap order is not the contract.
INSERT INTO public.field_reading_distribution_settings(tenant_id,site_id,is_enabled,reader_user_ids)
VALUES (710,712,true,ARRAY[731,732,733]),(710,711,true,ARRAY[731,732,733]),
       (720,721,true,ARRAY[731,733]);
INSERT INTO public.subscribers(id,tenant_id,site_id) VALUES (751,710,711),(752,710,712),(753,720,721);
UPDATE public.subscribers SET assigned_reader_user_id=731 WHERE id IN (751,752,753);
COMMIT;
SQL
coproc HOLD { sql > "$work/hold.out" 2> "$work/hold.err"; }
holder="$HOLD_PID"
hold_in="${HOLD[1]}"
printf '%s\n' "SET application_name='cba_field_lower_site';" 'BEGIN;' \
 "SET LOCAL idle_in_transaction_session_timeout='45s';" \
 'SELECT site_id FROM public.field_reading_distribution_settings WHERE tenant_id=710 AND site_id=711 FOR UPDATE;' >&"$hold_in"
await_blockers(){
 local peers="$1" observed
 for ((i=0; i<100; i++)); do
  observed="$(sql <<'SQL'
SELECT count(*) FROM pg_stat_activity writer
WHERE writer.datname=current_database() AND writer.wait_event_type='Lock'
 AND writer.application_name IN ('cba_field_membership','cba_field_expiry')
 AND EXISTS (SELECT 1 FROM pg_stat_activity blocker
   WHERE blocker.datname=current_database() AND blocker.pid=ANY(pg_blocking_pids(writer.pid))
    AND blocker.application_name IN ('cba_field_lower_site','cba_field_membership'));
SQL
)"
  [[ "$observed" != "$peers" ]] || return 0
  sleep 0.1
 done
 cat "$work"/*.err >&2
 echo "CB_A_FIELD_READER_LOCK_WAIT_NOT_OBSERVED expected=$peers" >&2
 return 1
}
for ((i=0; i<100; i++)); do
 grep -qx 711 "$work/hold.out" 2>/dev/null && break
 sleep 0.1
done
grep -qx 711 "$work/hold.out"
sql > "$work/membership.out" 2> "$work/membership.err" <<'SQL' &
SET application_name='cba_field_membership';
SET statement_timeout='30s';
UPDATE public.tenant_members SET is_active=false WHERE tenant_id=710 AND user_id=731;
SQL
membership="$!"
await_blockers 1
sql > "$work/expiry.out" 2> "$work/expiry.err" <<'SQL' &
SET application_name='cba_field_expiry';
SET statement_timeout='30s';
SET ROLE service_role;
SELECT public.powerhub_reconcile_field_reader_selection_at(710,732,NULL,now()+interval '2 days');
SQL
expiry="$!"
await_blockers 2
# Both paths are paused at the lower site; neither may have touched the
# higher site's settings row. NOWAIT makes the negative condition explicit.
[[ "$(sql <<'SQL'
BEGIN;
SELECT site_id FROM public.field_reading_distribution_settings WHERE tenant_id=710 AND site_id=712 FOR UPDATE NOWAIT;
ROLLBACK;
SQL
)" == 712 ]]
printf '%s\n' 'ROLLBACK;' '\q' >&"$hold_in"
wait "$holder"; holder=
if ! wait "$membership"; then cat "$work/membership.err" >&2; exit 1; fi
membership=
if ! wait "$expiry"; then cat "$work/expiry.err" >&2; exit 1; fi
expiry=
sql <<'SQL'
DO $proof$
BEGIN
 IF (SELECT count(*) FROM public.field_reading_distribution_settings
       WHERE tenant_id=710 AND NOT is_enabled AND reader_user_ids='{}')<>2
 OR EXISTS(SELECT 1 FROM public.subscribers WHERE id IN (751,752) AND assigned_reader_user_id IS NOT NULL)
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=710 AND site_id IN (711,712)
       AND action='remove_ineligible_reader' AND entity_type='field_reading_distribution')<>2
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=710 AND site_id IN (711,712)
       AND action='auto_disable_no_active_readers' AND entity_type='field_reading_distribution')<>2
 OR NOT EXISTS(SELECT 1 FROM public.field_reading_distribution_settings
       WHERE tenant_id=720 AND site_id=721 AND is_enabled AND reader_user_ids=ARRAY[731,733]::bigint[])
 OR (SELECT assigned_reader_user_id FROM public.subscribers WHERE id=753) IS DISTINCT FROM 731::bigint
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=720)
 THEN RAISE EXCEPTION 'CB_A_FIELD_READER_RACE_EFFECT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_FIELD_READER_OVERLAP_ORDER_PASS; two paths wait before higher site; two sites reconciled; four audits; other tenant unchanged';
END $proof$;
SQL

# Repeat at the scheduled entrypoint with an inverted reader/site mapping.
# In the former reader-first batch, the worker would lock 742, then block on
# 741. The NOWAIT check detects that inversion independently of audit order.
sql <<'SQL'
BEGIN;
INSERT INTO public.tenants VALUES (740);
INSERT INTO public.sites(id,tenant_id) VALUES (742,740),(741,740);
INSERT INTO public.users(id) VALUES (761),(762),(763),(764);
INSERT INTO public.tenant_members(tenant_id,user_id,role,expires_at)
VALUES (740,761,'member',now()+interval '1 day'),(740,762,'member',now()+interval '1 day'),
       (740,763,'member',NULL),(740,764,'member',NULL);
INSERT INTO public.staff_profiles(tenant_id,user_id,role)
VALUES (740,761,'technician'),(740,762,'technician'),(740,763,'technician'),(740,764,'technician');
INSERT INTO public.field_reading_distribution_settings(tenant_id,site_id,is_enabled,reader_user_ids)
VALUES (740,742,true,ARRAY[761,763,764]),(740,741,true,ARRAY[762,763,764]);
COMMIT;
SQL
coproc HOLD_BATCH { sql > "$work/batch-hold.out" 2> "$work/batch-hold.err"; }
holder="$HOLD_BATCH_PID"
hold_in="${HOLD_BATCH[1]}"
printf '%s\n' "SET application_name='cba_field_lower_site';" 'BEGIN;' \
 "SET LOCAL idle_in_transaction_session_timeout='45s';" \
 'SELECT site_id FROM public.field_reading_distribution_settings WHERE tenant_id=740 AND site_id=741 FOR UPDATE;' >&"$hold_in"
for ((i=0; i<100; i++)); do
 grep -qx 741 "$work/batch-hold.out" 2>/dev/null && break
 sleep 0.1
done
grep -qx 741 "$work/batch-hold.out"
sql > "$work/batch.out" 2> "$work/batch.err" <<'SQL' &
SET application_name='cba_field_expiry';
SET statement_timeout='30s';
SET ROLE service_role;
SELECT public.powerhub_reconcile_expired_field_readers(now()+interval '2 days',2);
SQL
expiry="$!"
await_blockers 1
[[ "$(sql <<'SQL'
BEGIN;
SELECT site_id FROM public.field_reading_distribution_settings WHERE tenant_id=740 AND site_id=742 FOR UPDATE NOWAIT;
ROLLBACK;
SQL
)" == 742 ]]
printf '%s\n' 'ROLLBACK;' '\q' >&"$hold_in"
wait "$holder"; holder=
if ! wait "$expiry"; then cat "$work/batch.err" >&2; exit 1; fi
expiry=
grep -qx 2 "$work/batch.out"
sql <<'SQL'
DO $proof$
BEGIN
 IF (SELECT array_agg(site_id ORDER BY id) FROM public.audit_logs WHERE tenant_id=740
       AND action='remove_ineligible_reader') IS DISTINCT FROM ARRAY[741,742]::bigint[]
 OR (SELECT count(*) FROM public.field_reading_distribution_settings WHERE tenant_id=740
       AND is_enabled AND reader_user_ids=ARRAY[763,764]::bigint[])<>2
 THEN RAISE EXCEPTION 'CB_A_FIELD_EXPIRY_BATCH_LOCK_EFFECT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_FIELD_EXPIRY_BATCH_LOCK_WAIT_PASS; scheduled entrypoint waited before higher site; ordered committed effects';
END $proof$;
SQL
