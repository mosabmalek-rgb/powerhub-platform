#!/usr/bin/env bash
# Disposable CI fixture only. Actual issue-based fuel fill RPCs, no injected SQLSTATE.
set -euo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${PGPASSWORD:-}" == postgres && "$#" == 0 ]] || exit 2
db=maintenance_phase_c_test
tmp="$(mktemp -d)"
a_pid=''; b_pid=''
cleanup() {
  for pid in "$a_pid" "$b_pid"; do
    if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fi
  done
  rm -rf "$tmp"
}
trap cleanup EXIT
run_sql() {
  psql -X -w -qAt -h 127.0.0.1 -p 5432 -U postgres -d "$db" -v ON_ERROR_STOP=1 -v VERBOSITY=verbose
}
run_sql <<'SQL' > "$tmp/seed"
DO $guard$
BEGIN
 IF current_database()<>'maintenance_phase_c_test'
 OR to_regprocedure('public.powerhub_inventory_record_fuel_fill(bigint,bigint,bigint,bigint,bigint,bigint,bigint,numeric,timestamptz,numeric,numeric,numeric,text,text,text)') IS NULL
 OR EXISTS(SELECT 1 FROM public.generators WHERE id IN (31001,31002))
 OR EXISTS(SELECT 1 FROM public.inventory_items WHERE tenant_id=10 AND sku='PR359-FUEL-DEADLOCK')
 THEN RAISE EXCEPTION 'PR359_REAL_FUEL_DISPOSABLE_FIXTURE_REQUIRED'; END IF;
END $guard$;
INSERT INTO public.generators(id,tenant_id,site_id,name,fuel_type,operating_hours)
VALUES (31001,10,100,'Fuel deadlock A','diesel',0),(31002,10,100,'Fuel deadlock B','diesel',0);
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
VALUES(10,'PR359-FUEL-DEADLOCK','Fuel deadlock fixture','fuel','liter',0,1) RETURNING id \gset
SELECT movement_id FROM public.powerhub_inventory_record_stock_movement(10,100,1,1,:id,'adjustment_in',10,8.00,null,'PR359-FUEL-DEADLOCK','Disposable stock','pr359-fuel-deadlock-seed') \gset
INSERT INTO public.inventory_warehouses(tenant_id,site_id,code,name,location_type,generator_id,created_by_user_id)
VALUES(10,100,'PR359-FUEL-DL-A','Fuel tank A','generator_fuel_tank',31001,1) RETURNING id AS tank_a \gset
INSERT INTO public.inventory_warehouses(tenant_id,site_id,code,name,location_type,generator_id,created_by_user_id)
VALUES(10,100,'PR359-FUEL-DL-B','Fuel tank B','generator_fuel_tank',31002,1) RETURNING id AS tank_b \gset
SELECT :id, :tank_a, :tank_b, to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"');
SQL
IFS='|' read -r item tank_a tank_b occurred < "$tmp/seed"
for value in "$item" "$tank_a" "$tank_b"; do [[ "$value" =~ ^[1-9][0-9]*$ ]] || exit 2; done
[[ "$occurred" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{6}Z$ ]] || exit 2
a1="SELECT 'A1' FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31001,$item,1,$tank_a,1,'$occurred'::timestamptz,null,null,null,'A1',null,'pr359-fuel-deadlock-a1');"
a2="SELECT 'A2' FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31002,$item,1,$tank_b,1,'$occurred'::timestamptz,null,null,null,'A2',null,'pr359-fuel-deadlock-a2');"
b1="SELECT 'B1' FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31002,$item,1,$tank_b,1,'$occurred'::timestamptz,null,null,null,'B1',null,'pr359-fuel-deadlock-b1');"
coproc WRITER { run_sql 2>"$tmp/a.err"; }
a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
printf '%s\n' "SET application_name='pr359_real_fuel_rpc_a';" "SET statement_timeout='30s';" "SET deadlock_timeout='1s';" 'BEGIN;' "$a1" >&"$a_in"
IFS= read -r -t 20 line <&"$a_out"
[[ "$line" == A1 ]] || exit 1
{
 printf '%s\n' "SET application_name='pr359_real_fuel_rpc_b';" "SET statement_timeout='30s';" "SET deadlock_timeout='1s';" 'BEGIN;' "$b1" 'COMMIT;'
} | run_sql >"$tmp/b.out" 2>"$tmp/b.err" &
b_pid="$!"
blocked=0
for i in $(seq 1 100); do
  n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE b.datname=current_database() AND a.datname=current_database()
AND b.application_name='pr359_real_fuel_rpc_b' AND a.application_name='pr359_real_fuel_rpc_a' AND b.wait_event_type='Lock';
SQL
)"
  if [[ "$n" == 1 ]]; then blocked=1; break; fi
  sleep 0.1
done
[[ "$blocked" == 1 ]] || { cat "$tmp/b.err" >&2; exit 1; }
printf '%s\n' "$a2" 'COMMIT;' '\q' >&"$a_in"
a_status=0; b_status=0
if wait "$a_pid"; then :; else a_status=$?; fi
a_pid=''
if wait "$b_pid"; then :; else b_status=$?; fi
b_pid=''
if [[ "$a_status" != 0 && "$b_status" == 0 ]] && grep -q '40P01:' "$tmp/a.err"; then
  victim=A; expected_a=0; expected_b=1
elif [[ "$b_status" != 0 && "$a_status" == 0 ]] && grep -q '40P01:' "$tmp/b.err"; then
  victim=B; expected_a=2; expected_b=0
else
  echo "PR359_REAL_RPC_EXPECTED_DEADLOCK_MISSING A=$a_status B=$b_status" >&2
  cat "$tmp/a.err" "$tmp/b.err" >&2
  exit 1
fi
echo "PR359_REAL_FUEL_RPC_LOCK_CYCLE_CHARACTERIZED victim=$victim"
verify() {
  local a="$1" b="$2" marker="$3"
  run_sql <<SQL
DO \$verify\$
BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND fuel_item_id=$item AND operation_key IN ('pr359-fuel-deadlock-a1','pr359-fuel-deadlock-a2','pr359-fuel-deadlock-concurrent-replay'))<>$a
 OR (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND fuel_item_id=$item AND operation_key='pr359-fuel-deadlock-b1')<>$b
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$item AND movement_type='fuel_consumption')<>($a+$b)
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_event' AND action='create' AND metadata->>'operationKey' IN ('pr359-fuel-deadlock-a1','pr359-fuel-deadlock-a2','pr359-fuel-deadlock-b1','pr359-fuel-deadlock-concurrent-replay'))<>($a+$b)
 OR (SELECT coalesce(sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END),0) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$item AND warehouse_id=1)<>(10-$a-$b)
 OR (SELECT coalesce(sum(total_cost_amount),0) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND fuel_item_id=$item) IS DISTINCT FROM (8.00*($a+$b))::numeric
 OR (SELECT coalesce(sum(total_cost_amount),0) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$item AND movement_type='fuel_consumption') IS DISTINCT FROM (8.00*($a+$b))::numeric
 OR EXISTS(SELECT 1 FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id IN (31001,31002))
 OR (SELECT count(*) FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.site_id=100 AND c.entity_type='fuel_events' AND c.entity_id IN (SELECT id::text FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND fuel_item_id=$item))<>($a+$b)
 OR EXISTS(SELECT 1 FROM public.generator_fuel_events p WHERE p.tenant_id=10 AND p.site_id=100 AND p.fuel_item_id=$item
   AND (SELECT count(*) FROM public.powerhub_sync_changes c WHERE c.tenant_id=p.tenant_id AND c.site_id=p.site_id AND c.entity_type='fuel_events' AND c.entity_id=p.id::text AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_event_delta_row(p.tenant_id,p.site_id,p.id))<>1)
 THEN RAISE EXCEPTION 'PR359_REAL_FUEL_RPC_EFFECT_MISMATCH'; END IF;
END \$verify\$;
SELECT '$marker';
SQL
}
verify "$expected_a" "$expected_b" PR359_REAL_FUEL_RPC_DEADLOCK_VICTIM_ATOMIC_PASS
if [[ "$victim" == A ]]; then
  printf '%s\n' 'BEGIN;' "$a1" "$a2" 'COMMIT;' | run_sql >/dev/null
else
  printf '%s\n' 'BEGIN;' "$b1" 'COMMIT;' | run_sql >/dev/null
fi
verify 2 1 PR359_REAL_FUEL_RPC_WHOLE_TRANSACTION_RETRY_PASS
printf '%s\n' 'BEGIN;' "$a1" "$a2" "$b1" 'COMMIT;' | run_sql >/dev/null
verify 2 1 PR359_REAL_FUEL_RPC_DEADLOCK_REPLAY_PASS

# A single RPC per transaction, same exact operation key and payload.
# Observe real lock contention and require the same result identity with
# replayed=true only after the first transaction commits.
sql="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31001,$item,1,$tank_a,1,'$occurred'::timestamptz,null,null,null,'Replay',null,'pr359-fuel-deadlock-concurrent-replay');"
coproc WRITER { run_sql 2>"$tmp/replay-a.err"; }
a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
printf '%s\n' "SET application_name='pr359_fuel_replay_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$sql" >&"$a_in"
IFS= read -r -t 20 result <&"$a_out"
[[ "$result" =~ ^[1-9][0-9]*\|false$ ]] || { echo "unexpected first response: $result" >&2; exit 1; }
id="${result%%|*}"
{
 printf '%s\n' "SET application_name='pr359_fuel_replay_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$sql" 'COMMIT;'
} | run_sql >"$tmp/replay-b.out" 2>"$tmp/replay-b.err" &
b_pid="$!"
blocked=0
for i in $(seq 1 100); do
 n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE b.datname=current_database() AND a.datname=current_database()
AND b.application_name='pr359_fuel_replay_b' AND a.application_name='pr359_fuel_replay_a' AND b.wait_event_type='Lock';
SQL
)"
 if [[ "$n" == 1 ]]; then blocked=1; break; fi
 sleep 0.1
done
[[ "$blocked" == 1 ]] || { cat "$tmp/replay-b.err" >&2; exit 1; }
printf '%s\n' 'COMMIT;' '\q' >&"$a_in"
if ! wait "$a_pid"; then cat "$tmp/replay-a.err" >&2; exit 1; fi
a_pid=''
if ! wait "$b_pid"; then cat "$tmp/replay-b.err" >&2; exit 1; fi
b_pid=''
[[ "$(cat "$tmp/replay-b.out")" == "$id|true" ]] || { cat "$tmp/replay-b.out" >&2; exit 1; }
verify 3 1 PR359_REAL_FUEL_RPC_CONCURRENT_EXACT_REPLAY_PASS
# Replay once more with no concurrency and require unchanged effects.
[[ "$(printf '%s\n' "$sql" | run_sql)" == "$id|true" ]] || exit 1
verify 3 1 PR359_REAL_FUEL_RPC_CONCURRENT_REPLAY_STABLE_EFFECTS_PASS
sql="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31001,$item,1,$tank_a,1,'$occurred'::timestamptz,2,3,10,'Measured replay',null,'pr359-fuel-deadlock-measured-replay');"
coproc WRITER { run_sql 2>"$tmp/replay-a.err"; }
a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
printf '%s\n' "SET application_name='pr359_fuel_measured_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$sql" >&"$a_in"
IFS= read -r -t 20 result <&"$a_out"
[[ "$result" =~ ^[1-9][0-9]*\|false$ ]] || { echo "unexpected first response: $result" >&2; exit 1; }
id="${result%%|*}"
{
 printf '%s\n' "SET application_name='pr359_fuel_measured_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$sql" 'COMMIT;'
} | run_sql >"$tmp/replay-b.out" 2>"$tmp/replay-b.err" &
b_pid="$!"
blocked=0
for i in $(seq 1 100); do
 n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE b.datname=current_database() AND a.datname=current_database()
AND b.application_name='pr359_fuel_measured_b' AND a.application_name='pr359_fuel_measured_a' AND b.wait_event_type='Lock';
SQL
)"
 if [[ "$n" == 1 ]]; then blocked=1; break; fi
 sleep 0.1
done
[[ "$blocked" == 1 ]] || { cat "$tmp/replay-b.err" >&2; exit 1; }
printf '%s\n' 'COMMIT;' '\q' >&"$a_in"
if ! wait "$a_pid"; then cat "$tmp/replay-a.err" >&2; exit 1; fi
a_pid=''
if ! wait "$b_pid"; then cat "$tmp/replay-b.err" >&2; exit 1; fi
b_pid=''
[[ "$(cat "$tmp/replay-b.out")" == "$id|true" ]] || { cat "$tmp/replay-b.out" >&2; exit 1; }

verify_measured() {
 run_sql <<SQL
DO \$measured\$
BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND fuel_item_id=$item)<>5
 OR (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND id=$id AND operation_key='pr359-fuel-deadlock-measured-replay' AND level_before_liters=2 AND level_after_liters=3 AND operating_hours=10 AND total_cost_amount=8)<>1
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$item AND movement_type='fuel_consumption')<>5
 OR (SELECT coalesce(sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END),0) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND warehouse_id=1 AND item_id=$item)<>5
 OR (SELECT sum(total_cost_amount) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$item AND movement_type='fuel_consumption') IS DISTINCT FROM 40::numeric
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id IN (31001,31002))<>3
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31001 AND reading_type='tank_level' AND tank_warehouse_id=$tank_a AND ((operation_key='pr359-fuel-deadlock-measured-replay:level-before' AND reading_value=2) OR (operation_key='pr359-fuel-deadlock-measured-replay:level-after' AND reading_value=3)))<>2
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31001 AND reading_type='operating_hours' AND tank_warehouse_id IS NULL AND reading_value=10 AND operation_key='pr359-fuel-deadlock-measured-replay:operating-hours')<>1
 OR (SELECT count(*) FROM public.generators WHERE tenant_id=10 AND site_id=100 AND id=31001 AND operating_hours=10 AND fuel_level_liters=3)<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_event' AND action='create' AND metadata->>'operationKey'='pr359-fuel-deadlock-measured-replay')<>1
 OR (SELECT count(*) FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=100 AND entity_type='fuel_events' AND entity_id='$id' AND change_type='upsert' AND row_data=public.powerhub_project_fuel_event_delta_row(10,100,$id))<>1
 THEN RAISE EXCEPTION 'PR359_MEASURED_FUEL_REPLAY_EFFECT_MISMATCH'; END IF;
END \$measured\$;
SQL
}
verify_measured
echo PR359_REAL_FUEL_RPC_CONCURRENT_MEASURED_REPLAY_PASS
[[ "$(printf '%s\n' "$sql" | run_sql)" == "$id|true" ]] || exit 1
verify_measured
echo PR359_REAL_FUEL_RPC_MEASURED_REPLAY_STABLE_EFFECTS_PASS

echo PR359_REAL_FUEL_GLOBAL_LOCK_ORDER_APPROVED=FALSE

# Cross-producer contention: both RPCs use the same warehouse/item stock lock.
# Use a fresh fuel item so the existing measured replay assertions stay independent.
mixed_seed="$(run_sql <<'SQL'
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
VALUES(10,'PR359-FUEL-STOCK-MIXED','Fuel stock mixed fixture','fuel','liter',0,1) RETURNING id \gset
SELECT movement_id FROM public.powerhub_inventory_record_stock_movement(10,100,1,1,:id,'adjustment_in',3,8,null,'PR359-MIXED','Disposable stock','pr359-fuel-stock-mixed-seed') \gset
SELECT :id;
SQL
)"
[[ "$mixed_seed" =~ ^[1-9][0-9]*$ ]] || exit 1
mixed_fuel="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31002,$mixed_seed,1,$tank_b,2,'$occurred'::timestamptz,null,null,null,'Mixed fill',null,'pr359-fuel-stock-mixed-fill');"
mixed_out="SELECT movement_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_stock_movement(10,100,1,1,$mixed_seed,'adjustment_out',2,null,null,'PR359-MIXED','Mixed stock out','pr359-fuel-stock-mixed-out');"
mixed_pair() {
 local first="$1" second="$2" finish="$3" expected="$4" blocked=0 n status=0
 coproc WRITER { run_sql 2>"$tmp/mixed-a.err"; }
 a_pid="$WRITER_PID"
 local a_in="${WRITER[1]}" a_out="${WRITER[0]}"
 printf '%s\n' "SET application_name='pr359_mixed_stock_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$first" >&"$a_in"
 IFS= read -r -t 20 mixed_a <&"$a_out"
 [[ "$mixed_a" =~ ^[1-9][0-9]*\|false$ ]] || exit 1
 {
  printf '%s\n' "SET application_name='pr359_mixed_stock_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$second" 'COMMIT;'
 } | run_sql >"$tmp/mixed-b.out" 2>"$tmp/mixed-b.err" &
 b_pid="$!"
 for i in $(seq 1 100); do
  n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE b.datname=current_database() AND a.datname=current_database()
AND b.application_name='pr359_mixed_stock_b' AND a.application_name='pr359_mixed_stock_a'
AND b.wait_event_type='Lock' AND b.wait_event='advisory';
SQL
)"
  if [[ "$n" == 1 ]]; then blocked=1; break; fi
  sleep 0.1
 done
 [[ "$blocked" == 1 ]] || { cat "$tmp/mixed-a.err" "$tmp/mixed-b.err" >&2; exit 1; }
 printf '%s\n' "$finish;" '\q' >&"$a_in"
 if ! wait "$a_pid"; then cat "$tmp/mixed-a.err" >&2; exit 1; fi
 a_pid=''
 if wait "$b_pid"; then :; else status=$?; fi
 b_pid=''
 if [[ "$expected" == insufficient ]]; then
  [[ "$status" != 0 ]] && grep -q 'P0001:.*INSUFFICIENT_STOCK' "$tmp/mixed-b.err" || { cat "$tmp/mixed-b.err" >&2; exit 1; }
 else
  [[ "$status" == 0 ]] || { cat "$tmp/mixed-b.err" >&2; exit 1; }
  mixed_b="$(cat "$tmp/mixed-b.out")"
  [[ "$mixed_b" =~ ^[1-9][0-9]*\|false$ ]] || exit 1
 fi
}
# Stock adjustment first rolls back; waiting fill must read the restored stock.
mixed_pair "$mixed_out" "$mixed_fuel" ROLLBACK success
mixed_fuel_id="${mixed_b%%|*}"
# The committed fill leaves one litre; another two-litre adjustment must fail.
if printf '%s\n' "$mixed_out" | run_sql >"$tmp/mixed-rejected.out" 2>"$tmp/mixed-rejected.err"; then
 echo 'unexpected successful stock adjustment after fill' >&2; exit 1
fi
grep -q 'P0001:.*INSUFFICIENT_STOCK' "$tmp/mixed-rejected.err"
mixed_verify() {
 run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND fuel_item_id=$mixed_seed AND id=$mixed_fuel_id AND operation_key='pr359-fuel-stock-mixed-fill' AND total_cost_amount=16)<>1
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$mixed_seed)<>2
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$mixed_seed AND movement_type='fuel_consumption' AND quantity=2 AND total_cost_amount=16)<>1
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND warehouse_id=1 AND item_id=$mixed_seed) IS DISTINCT FROM 1::numeric
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN total_cost_amount ELSE -total_cost_amount END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND warehouse_id=1 AND item_id=$mixed_seed) IS DISTINCT FROM 8::numeric
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_event' AND action='create' AND metadata->>'operationKey'='pr359-fuel-stock-mixed-fill')<>1
 OR (SELECT count(*) FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=100 AND entity_type='fuel_events' AND entity_id='$mixed_fuel_id' AND change_type='upsert' AND row_data=public.powerhub_project_fuel_event_delta_row(10,100,$mixed_fuel_id))<>1
 THEN RAISE EXCEPTION 'mixed fuel/stock effect mismatch'; END IF;
END \$verify\$;
SQL
}
mixed_verify
echo PR359_REAL_FUEL_STOCK_SHARED_LOCK_ROLLBACK_PASS
[[ "$(printf '%s\n' "$mixed_fuel" | run_sql)" == "$mixed_fuel_id|true" ]]
mixed_verify
echo PR359_REAL_FUEL_STOCK_REPLAY_STABLE_EFFECTS_PASS

# Independent item: committed fuel fill wins over a simultaneously waiting adjustment.
mixed_seed2="$(run_sql <<'SQL'
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
VALUES(10,'PR359-FUEL-STOCK-COMMIT','Fuel stock commit fixture','fuel','liter',0,1) RETURNING id \gset
SELECT movement_id FROM public.powerhub_inventory_record_stock_movement(10,100,1,1,:id,'adjustment_in',3,8,null,'PR359-MIXED','Disposable stock','pr359-fuel-stock-commit-seed') \gset
SELECT :id;
SQL
)"
[[ "$mixed_seed2" =~ ^[1-9][0-9]*$ ]] || exit 1
mixed_fuel2="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31002,$mixed_seed2,1,$tank_b,2,'$occurred'::timestamptz,null,null,null,'Mixed fill commit',null,'pr359-fuel-stock-commit-fill');"
mixed_out2="SELECT movement_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_stock_movement(10,100,1,1,$mixed_seed2,'adjustment_out',2,null,null,'PR359-MIXED','Mixed stock out','pr359-fuel-stock-commit-out');"
mixed_pair "$mixed_fuel2" "$mixed_out2" COMMIT insufficient
mixed_fuel_id2="${mixed_a%%|*}"
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND fuel_item_id=$mixed_seed2 AND id=$mixed_fuel_id2 AND total_cost_amount=16)<>1
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$mixed_seed2)<>2
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND warehouse_id=1 AND item_id=$mixed_seed2) IS DISTINCT FROM 1::numeric
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN total_cost_amount ELSE -total_cost_amount END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND warehouse_id=1 AND item_id=$mixed_seed2) IS DISTINCT FROM 8::numeric
 OR (SELECT count(*) FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=100 AND entity_type='fuel_events' AND entity_id='$mixed_fuel_id2' AND change_type='upsert' AND row_data=public.powerhub_project_fuel_event_delta_row(10,100,$mixed_fuel_id2))<>1
 THEN RAISE EXCEPTION 'mixed committed stock contention effect mismatch'; END IF;
END \$verify\$;
SQL
echo PR359_REAL_FUEL_STOCK_CONCURRENT_OVERSPEND_REJECTED_PASS
echo PR359_REAL_FUEL_STOCK_GLOBAL_LOCK_ORDER_APPROVED=FALSE

# Multi-scope cursor ordering characterization. Both actual migration appenders
# run only in this disposable database. Use synthetic DELETE journal entries,
# never source-row deletes. Both transactions roll back in every scenario.
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'maintenance_phase_c_test'
 OR to_regprocedure('public.powerhub_append_operational_delta_sync_change(bigint,bigint,text,text,text,jsonb)') IS NULL
 OR to_regprocedure('public.powerhub_append_fuel_maintenance_delta_sync_change(bigint,bigint,text,text,text,jsonb)') IS NULL
 THEN RAISE EXCEPTION 'disposable mixed cursor fixture required'; END IF;
END $guard$;
SQL
cursor_fuel="SELECT public.powerhub_append_fuel_maintenance_delta_sync_change(10,100,'fuel_events','pr359-multi-scope-fixture','delete',NULL);"
cursor_reading="SELECT public.powerhub_append_operational_delta_sync_change(10,100,'fuel_readings','pr359-multi-scope-fixture','delete',NULL);"
cursor_fingerprint() {
 run_sql <<'SQL'
SELECT md5(COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY s.entity_type)::text FROM public.powerhub_sync_scope_state s WHERE tenant_id=10 AND site_id=100 AND entity_type IN ('fuel_events','fuel_readings')),''))||'|'||
md5(COALESCE((SELECT jsonb_agg(to_jsonb(c) ORDER BY c.entity_type,c.cursor)::text FROM public.powerhub_sync_changes c WHERE tenant_id=10 AND site_id=100 AND entity_type IN ('fuel_events','fuel_readings')),''));
SQL
}
cursor_before="$(cursor_fingerprint)"
[[ "$cursor_before" =~ ^[a-f0-9]{32}\|[a-f0-9]{32}$ ]] || exit 1
cursor_wait() {
 local n
 for i in $(seq 1 100); do
  n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE b.datname=current_database() AND a.datname=current_database()
AND b.application_name='pr359_cursor_b' AND a.application_name='pr359_cursor_a'
AND b.wait_event_type='Lock';
SQL
)"
  [[ "$n" != 1 ]] || return 0
  sleep 0.1
 done
 cat "$tmp/cursor-a.err" "$tmp/cursor-b.err" >&2
 return 1
}
cursor_pair() {
 local mode="$1" a_in a_out a_first a_second a_status=0 b_status=0
 coproc WRITER { run_sql 2>"$tmp/cursor-a.err"; }
 a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
 printf '%s\n' "SET application_name='pr359_cursor_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" "SET deadlock_timeout='1s';" 'BEGIN;' "$cursor_fuel" >&"$a_in"
 IFS= read -r -t 20 a_first <&"$a_out"
 [[ "$a_first" =~ ^[1-9][0-9]*$ ]] || exit 1
 if [[ "$mode" == reverse ]]; then
  {
   printf '%s\n' "SET application_name='pr359_cursor_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" "SET deadlock_timeout='1s';" 'BEGIN;' "$cursor_reading" "$cursor_fuel" 'ROLLBACK;'
  } | run_sql >"$tmp/cursor-b.out" 2>"$tmp/cursor-b.err" &
  b_pid="$!"
  cursor_wait
  # B already holds reading scope and waits for fuel; A now requests reading.
  printf '%s\n' "$cursor_reading" 'ROLLBACK;' '\q' >&"$a_in"
 else
  printf '%s\n' "$cursor_reading" >&"$a_in"
  IFS= read -r -t 20 a_second <&"$a_out"
  [[ "$a_second" =~ ^[1-9][0-9]*$ ]] || exit 1
  {
   printf '%s\n' "SET application_name='pr359_cursor_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" "SET deadlock_timeout='1s';" 'BEGIN;' "$cursor_fuel" "$cursor_reading" 'ROLLBACK;'
  } | run_sql >"$tmp/cursor-b.out" 2>"$tmp/cursor-b.err" &
  b_pid="$!"
  cursor_wait
  printf '%s\n' 'ROLLBACK;' '\q' >&"$a_in"
 fi
 if wait "$a_pid"; then :; else a_status=$?; fi
 a_pid=''
 if wait "$b_pid"; then :; else b_status=$?; fi
 b_pid=''
 if [[ "$mode" == reverse ]]; then
  if [[ "$a_status" != 0 && "$b_status" == 0 ]] && grep -q '40P01:' "$tmp/cursor-a.err"; then :
  elif [[ "$b_status" != 0 && "$a_status" == 0 ]] && grep -q '40P01:' "$tmp/cursor-b.err"; then :
  else
   echo "expected real multi-scope deadlock A=$a_status B=$b_status" >&2
   cat "$tmp/cursor-a.err" "$tmp/cursor-b.err" >&2
   exit 1
  fi
 else
  [[ "$a_status" == 0 && "$b_status" == 0 ]] || { cat "$tmp/cursor-a.err" "$tmp/cursor-b.err" >&2; exit 1; }
  # Both transactions roll back: B must obtain the very same next cursors.
  [[ "$(cat "$tmp/cursor-b.out")" == "$(printf '%s\n' "$a_first" "$a_second")" ]] || exit 1
 fi
 [[ "$(cursor_fingerprint)" == "$cursor_before" ]] || { echo 'multi-scope rollback leaked journal or state' >&2; exit 1; }
}
cursor_pair reverse
echo PR359_REAL_MULTI_SCOPE_CURSOR_REVERSE_ORDER_DEADLOCK_CHARACTERIZED
cursor_pair ordered
echo PR359_REAL_MULTI_SCOPE_CURSOR_ORDERED_CONTENTION_ROLLBACK_PASS
echo PR359_REAL_MULTI_SCOPE_CURSOR_GLOBAL_LOCK_ORDER_APPROVED=FALSE

# Real cross-producer test: measured fuel fill and a standalone tank reading
# for distinct generators, same operational journal scope. No artificial locks.
mixed_read_seed="$(run_sql <<'SQL'
INSERT INTO public.generators(id,tenant_id,site_id,name,fuel_type,operating_hours)
VALUES (31003,10,100,'Mixed measurement A','diesel',0),(31004,10,100,'Mixed measurement B','diesel',0);
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
VALUES(10,'PR359-FILL-READING-MIXED','Mixed measurement fuel','fuel','liter',0,1) RETURNING id \gset
SELECT movement_id FROM public.powerhub_inventory_record_stock_movement(10,100,1,1,:id,'adjustment_in',5,8,null,'PR359-MEASURE','Disposable stock','pr359-fill-reading-seed') \gset
INSERT INTO public.inventory_warehouses(tenant_id,site_id,code,name,location_type,generator_id,created_by_user_id)
VALUES(10,100,'PR359-MEASURE-A','Mixed measurement tank A','generator_fuel_tank',31003,1) RETURNING id AS tank_a \gset
INSERT INTO public.inventory_warehouses(tenant_id,site_id,code,name,location_type,generator_id,created_by_user_id)
VALUES(10,100,'PR359-MEASURE-B','Mixed measurement tank B','generator_fuel_tank',31004,1) RETURNING id AS tank_b \gset
SELECT :id,:tank_a,:tank_b;
SQL
)"
IFS='|' read -r read_item read_tank_a read_tank_b <<< "$mixed_read_seed"
for value in "$read_item" "$read_tank_a" "$read_tank_b"; do [[ "$value" =~ ^[1-9][0-9]*$ ]] || exit 1; done
read_fill="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31003,$read_item,1,$read_tank_a,1,'$occurred'::timestamptz,2,3,10,'Mixed measured fill',null,'pr359-fill-reading-mixed-fill');"
read_direct="SELECT reading_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_reading(10,100,1,31004,'tank_level',$read_tank_b,4,'$occurred'::timestamptz,'Mixed reading',null,null,null,'pr359-fill-reading-mixed-direct');"
# The existing mixed_pair waits for advisory locks only; use cursor_wait here
# because the observed shared lock can instead be a scope-state tuple/transaction.
coproc WRITER { run_sql 2>"$tmp/read-a.err"; }
a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
printf '%s\n' "SET application_name='pr359_cursor_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$read_fill" >&"$a_in"
IFS= read -r -t 20 read_first <&"$a_out"
[[ "$read_first" =~ ^[1-9][0-9]*\|false$ ]] || exit 1
read_fill_id="${read_first%%|*}"
{
 printf '%s\n' "SET application_name='pr359_cursor_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$read_direct" 'COMMIT;'
} | run_sql >"$tmp/read-b.out" 2>"$tmp/read-b.err" &
b_pid="$!"
if ! cursor_wait; then cat "$tmp/read-a.err" "$tmp/read-b.err" >&2; exit 1; fi
printf '%s\n' 'COMMIT;' '\q' >&"$a_in"
if ! wait "$a_pid"; then cat "$tmp/read-a.err" >&2; exit 1; fi
a_pid=''
if ! wait "$b_pid"; then cat "$tmp/read-b.err" >&2; exit 1; fi
b_pid=''
read_second="$(cat "$tmp/read-b.out")"
[[ "$read_second" =~ ^[1-9][0-9]*\|false$ ]] || exit 1
read_direct_id="${read_second%%|*}"
read_verify() {
 run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND generator_id=31003 AND id=$read_fill_id AND fuel_item_id=$read_item AND operation_key='pr359-fill-reading-mixed-fill' AND total_cost_amount=8)<>1
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$read_item)<>2
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND warehouse_id=1 AND item_id=$read_item) IS DISTINCT FROM 4::numeric
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31003 AND operation_key IN ('pr359-fill-reading-mixed-fill:level-before','pr359-fill-reading-mixed-fill:level-after','pr359-fill-reading-mixed-fill:operating-hours'))<>3
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31004 AND id=$read_direct_id AND operation_key='pr359-fill-reading-mixed-direct' AND tank_warehouse_id=$read_tank_b AND reading_value=4)<>1
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id IN (31003,31004))<>4
 OR NOT EXISTS(SELECT 1 FROM public.generators WHERE tenant_id=10 AND site_id=100 AND id=31003 AND operating_hours=10 AND fuel_level_liters=3)
 OR NOT EXISTS(SELECT 1 FROM public.generators WHERE tenant_id=10 AND site_id=100 AND id=31004 AND operating_hours=0 AND fuel_level_liters=4)
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_event' AND metadata->>'operationKey'='pr359-fill-reading-mixed-fill')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_reading' AND metadata->>'operationKey' IN ('pr359-fill-reading-mixed-fill:level-before','pr359-fill-reading-mixed-fill:level-after','pr359-fill-reading-mixed-fill:operating-hours','pr359-fill-reading-mixed-direct'))<>4
 OR (SELECT count(*) FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=100 AND entity_type='fuel_events' AND entity_id='$read_fill_id' AND change_type='upsert' AND row_data=public.powerhub_project_fuel_event_delta_row(10,100,$read_fill_id))<>1
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=100 AND entity_type='fuel_readings' AND entity_id='$read_direct_id' AND change_type='upsert' AND row_data=public.powerhub_project_fuel_reading_delta_row(10,100,$read_direct_id))
 OR EXISTS(SELECT 1 FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id IN (31003,31004) AND NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=r.tenant_id AND c.site_id=r.site_id AND c.entity_type='fuel_readings' AND c.entity_id=r.id::text AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_reading_delta_row(r.tenant_id,r.site_id,r.id)))
 THEN RAISE EXCEPTION 'mixed measured fill and direct reading effect mismatch'; END IF;
END \$verify\$;
SQL
}
read_verify
echo PR359_REAL_FILL_READING_CONCURRENT_COMMIT_PASS
read_after="$(cursor_fingerprint)"
[[ "$(printf '%s\n' "$read_fill" | run_sql)" == "$read_fill_id|true" ]]
[[ "$(printf '%s\n' "$read_direct" | run_sql)" == "$read_direct_id|true" ]]
read_verify
[[ "$(cursor_fingerprint)" == "$read_after" ]] || { echo 'mixed producer replay changed delta state' >&2; exit 1; }
echo PR359_REAL_FILL_READING_REPLAY_STABLE_EFFECTS_PASS
echo PR359_REAL_FILL_READING_GLOBAL_LOCK_ORDER_APPROVED=FALSE

# Candidate remedy: prelock the complete declared set of existing scope-state
# rows in a deterministic order, then allow the actual appenders to execute in
# their original business order. This is NOT a hosted function or a new migration.
# Missing scope initialization and non-cursor locks remain outside this fixture.
run_sql <<'SQL'
CREATE FUNCTION public.pr359_fixture_prelock_existing_delta_scopes(
 p_tenant bigint,p_site bigint,p_entities text[]
) RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path TO pg_catalog,public,pg_temp AS $fn$
DECLARE v_scope text; v_count integer:=0; v_expected integer;
BEGIN
 IF current_database()<>'maintenance_phase_c_test' THEN
  RAISE EXCEPTION 'disposable candidate only' USING ERRCODE='42501';
 END IF;
 IF p_tenant IS NULL OR p_tenant<=0 OR p_site IS NULL OR p_site<=0
 OR p_entities IS NULL OR cardinality(p_entities)=0
 OR array_ndims(p_entities)<>1
 OR EXISTS(SELECT 1 FROM unnest(p_entities) e WHERE e IS NULL OR btrim(e)='') THEN
  RAISE EXCEPTION 'invalid declared scope set' USING ERRCODE='22023';
 END IF;
 SELECT count(DISTINCT e) INTO v_expected FROM unnest(p_entities) e;
 FOR v_scope IN
  SELECT s.entity_type FROM public.powerhub_sync_scope_state s
   WHERE s.tenant_id=p_tenant AND s.site_id=p_site AND s.entity_type=ANY(p_entities)
   ORDER BY s.entity_type COLLATE "C" FOR UPDATE OF s
 LOOP
  v_count:=v_count+1;
 END LOOP;
 IF v_count<>v_expected THEN
  RAISE EXCEPTION 'PR359_CANDIDATE_MISSING_EXISTING_SCOPE' USING ERRCODE='22023';
 END IF;
END $fn$;
REVOKE ALL ON FUNCTION public.pr359_fixture_prelock_existing_delta_scopes(bigint,bigint,text[]) FROM PUBLIC;
DO $negative$
BEGIN
 BEGIN
  PERFORM public.pr359_fixture_prelock_existing_delta_scopes(10,100,ARRAY['fuel_events','pr359-missing-fixture-scope']);
  RAISE EXCEPTION 'missing scope accepted';
 EXCEPTION WHEN invalid_parameter_value THEN
  IF SQLERRM<>'PR359_CANDIDATE_MISSING_EXISTING_SCOPE' THEN RAISE; END IF;
 END;
END $negative$;
SQL
candidate_before="$(cursor_fingerprint)"
prelock_a="SELECT 'LOCKED' FROM public.pr359_fixture_prelock_existing_delta_scopes(10,100,ARRAY['fuel_events','fuel_readings']);"
prelock_b="SELECT 'LOCKED' FROM public.pr359_fixture_prelock_existing_delta_scopes(10,100,ARRAY['fuel_readings','fuel_events']);"
coproc WRITER { run_sql 2>"$tmp/candidate-a.err"; }
a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
printf '%s\n' "SET application_name='pr359_cursor_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$prelock_a" >&"$a_in"
IFS= read -r -t 20 candidate_locked <&"$a_out"
[[ "$candidate_locked" == LOCKED ]] || exit 1
{
 printf '%s\n' "SET application_name='pr359_cursor_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$prelock_b" "$cursor_reading" "$cursor_fuel" 'ROLLBACK;'
} | run_sql >"$tmp/candidate-b.out" 2>"$tmp/candidate-b.err" &
b_pid="$!"
if ! cursor_wait; then cat "$tmp/candidate-a.err" "$tmp/candidate-b.err" >&2; exit 1; fi
# B is blocked BEFORE it writes either journal. A can now append both scopes.
printf '%s\n' "$cursor_fuel" "$cursor_reading" >&"$a_in"
IFS= read -r -t 20 candidate_fuel <&"$a_out"
IFS= read -r -t 20 candidate_reading <&"$a_out"
[[ "$candidate_fuel" =~ ^[1-9][0-9]*$ && "$candidate_reading" =~ ^[1-9][0-9]*$ ]] || exit 1
printf '%s\n' 'ROLLBACK;' '\q' >&"$a_in"
if ! wait "$a_pid"; then cat "$tmp/candidate-a.err" >&2; exit 1; fi
a_pid=''
if ! wait "$b_pid"; then cat "$tmp/candidate-b.err" >&2; exit 1; fi
b_pid=''
[[ "$(cat "$tmp/candidate-b.out")" == "$(printf '%s\n' LOCKED "$candidate_reading" "$candidate_fuel")" ]] || exit 1
[[ "$(cursor_fingerprint)" == "$candidate_before" ]] || { echo 'candidate prelock rollback leaked journal or state' >&2; exit 1; }
echo PR359_REAL_MULTI_SCOPE_PRELOCK_REVERSE_APPEND_CANDIDATE_PASS
# Commit acceptance is distinct from rollback characterization. Use unique
# synthetic tombstones, never source deletions, and pin both cursor increments.
commit_seed="$(run_sql <<'SQL'
SELECT f.last_cursor,r.last_cursor
FROM public.powerhub_sync_scope_state f CROSS JOIN public.powerhub_sync_scope_state r
WHERE f.tenant_id=10 AND f.site_id=100 AND f.entity_type='fuel_events'
AND r.tenant_id=10 AND r.site_id=100 AND r.entity_type='fuel_readings';
SQL
)"
IFS='|' read -r commit_fuel_before commit_reading_before <<< "$commit_seed"
for c in "$commit_fuel_before" "$commit_reading_before"; do [[ "$c" =~ ^[1-9][0-9]*$ ]] || exit 1; done
commit_fuel_a="SELECT public.powerhub_append_fuel_maintenance_delta_sync_change(10,100,'fuel_events','pr359-prelock-commit-a','delete',NULL);"
commit_reading_a="SELECT public.powerhub_append_operational_delta_sync_change(10,100,'fuel_readings','pr359-prelock-commit-a','delete',NULL);"
commit_fuel_b="SELECT public.powerhub_append_fuel_maintenance_delta_sync_change(10,100,'fuel_events','pr359-prelock-commit-b','delete',NULL);"
commit_reading_b="SELECT public.powerhub_append_operational_delta_sync_change(10,100,'fuel_readings','pr359-prelock-commit-b','delete',NULL);"
coproc WRITER { run_sql 2>"$tmp/prelock-commit-a.err"; }
a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
printf '%s\n' "SET application_name='pr359_cursor_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$prelock_a" >&"$a_in"
IFS= read -r -t 20 commit_locked <&"$a_out"
[[ "$commit_locked" == LOCKED ]] || exit 1
{
 printf '%s\n' "SET application_name='pr359_cursor_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$prelock_b" "$commit_reading_b" "$commit_fuel_b" 'COMMIT;'
} | run_sql >"$tmp/prelock-commit-b.out" 2>"$tmp/prelock-commit-b.err" &
b_pid="$!"
cursor_wait
printf '%s\n' "$commit_fuel_a" "$commit_reading_a" >&"$a_in"
IFS= read -r -t 20 commit_fuel_first <&"$a_out"
IFS= read -r -t 20 commit_reading_first <&"$a_out"
[[ "$commit_fuel_first" == "$((commit_fuel_before+1))" && "$commit_reading_first" == "$((commit_reading_before+1))" ]] || exit 1
printf '%s\n' 'COMMIT;' '\q' >&"$a_in"
if ! wait "$a_pid"; then cat "$tmp/prelock-commit-a.err" >&2; exit 1; fi
a_pid=''
if ! wait "$b_pid"; then cat "$tmp/prelock-commit-b.err" >&2; exit 1; fi
b_pid=''
[[ "$(cat "$tmp/prelock-commit-b.out")" == "$(printf '%s\n' LOCKED "$((commit_reading_before+2))" "$((commit_fuel_before+2))")" ]] || exit 1
run_sql <<SQL
DO \$verify\$
BEGIN
 IF (SELECT last_cursor FROM public.powerhub_sync_scope_state WHERE tenant_id=10 AND site_id=100 AND entity_type='fuel_events') IS DISTINCT FROM ($commit_fuel_before+2)::bigint
 OR (SELECT last_cursor FROM public.powerhub_sync_scope_state WHERE tenant_id=10 AND site_id=100 AND entity_type='fuel_readings') IS DISTINCT FROM ($commit_reading_before+2)::bigint
 OR (SELECT count(*) FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=100 AND entity_type IN ('fuel_events','fuel_readings') AND entity_id IN ('pr359-prelock-commit-a','pr359-prelock-commit-b'))<>4
 OR EXISTS(
 SELECT 1 FROM (VALUES
 ('fuel_events','pr359-prelock-commit-a',($commit_fuel_before+1)::bigint),
 ('fuel_events','pr359-prelock-commit-b',($commit_fuel_before+2)::bigint),
 ('fuel_readings','pr359-prelock-commit-a',($commit_reading_before+1)::bigint),
 ('fuel_readings','pr359-prelock-commit-b',($commit_reading_before+2)::bigint)
 ) AS expected(entity_type,entity_id,cursor)
 WHERE NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c
 WHERE c.tenant_id=10 AND c.site_id=100 AND c.entity_type=expected.entity_type
 AND c.entity_id=expected.entity_id AND c.cursor=expected.cursor AND c.change_type='delete' AND c.row_data IS NULL))
 THEN RAISE EXCEPTION 'candidate committed cursor or journal mismatch'; END IF;
END \$verify\$;
SQL
echo PR359_REAL_MULTI_SCOPE_PRELOCK_REVERSE_APPEND_COMMIT_CANDIDATE_PASS
run_sql <<'SQL'
DROP FUNCTION public.pr359_fixture_prelock_existing_delta_scopes(bigint,bigint,text[]);
SQL
echo PR359_REAL_MULTI_SCOPE_PRELOCK_GLOBAL_LOCK_ORDER_APPROVED=FALSE

# Missing-scope candidate: cooperate on transaction-scoped advisory keys
# BEFORE touching scope rows. No empty scope rows or synthetic initial broadcast.
# This is a disposable protocol test, not a modification of the actual appenders.
run_sql <<'SQL'
CREATE FUNCTION public.pr359_fixture_prelock_delta_keys(p_tenant bigint,p_site bigint,p_entities text[])
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path TO pg_catalog,public,pg_temp AS $fn$
DECLARE v_key bigint;
BEGIN
 IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'disposable candidate only'; END IF;
 IF p_tenant IS NULL OR p_tenant<=0 OR p_site IS NULL OR p_site<=0
 OR p_entities IS NULL OR cardinality(p_entities)=0 OR array_ndims(p_entities)<>1
 OR EXISTS(SELECT 1 FROM unnest(p_entities) e WHERE e IS NULL OR e !~ '^maintenance_work_order_parts:[1-9][0-9]{0,15}$')
 OR NOT EXISTS(SELECT 1 FROM public.sites s WHERE s.tenant_id=p_tenant AND s.id=p_site)
 THEN RAISE EXCEPTION 'invalid candidate scope declaration' USING ERRCODE='22023'; END IF;
 -- Sort the actual lock identities, not just strings, including hash collisions.
 FOR v_key IN SELECT DISTINCT hashtextextended('pr359-fixture-delta-key:'||p_tenant||':'||p_site||':'||e,0) AS k
 FROM unnest(p_entities) e ORDER BY k
 LOOP PERFORM pg_advisory_xact_lock(v_key); END LOOP;
END $fn$;
REVOKE ALL ON FUNCTION public.pr359_fixture_prelock_delta_keys(bigint,bigint,text[]) FROM PUBLIC;
DO $guard$
BEGIN
 IF EXISTS(SELECT 1 FROM public.powerhub_sync_scope_state WHERE tenant_id=10 AND site_id=100 AND entity_type IN ('maintenance_work_order_parts:999999991','maintenance_work_order_parts:999999992'))
 OR EXISTS(SELECT 1 FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=100 AND entity_type IN ('maintenance_work_order_parts:999999991','maintenance_work_order_parts:999999992'))
 THEN RAISE EXCEPTION 'candidate requires two absent scope keys'; END IF;
 BEGIN
  PERFORM public.pr359_fixture_prelock_delta_keys(999999991,100,ARRAY['maintenance_work_order_parts:999999991']);
  RAISE EXCEPTION 'foreign tenant accepted';
 EXCEPTION WHEN invalid_parameter_value THEN NULL;
 END;
END $guard$;
SQL
new_lock_a="SELECT 'LOCKED' FROM public.pr359_fixture_prelock_delta_keys(10,100,ARRAY['maintenance_work_order_parts:999999991','maintenance_work_order_parts:999999992']);"
new_lock_b="SELECT 'LOCKED' FROM public.pr359_fixture_prelock_delta_keys(10,100,ARRAY['maintenance_work_order_parts:999999992','maintenance_work_order_parts:999999991']);"
new_a1="SELECT public.powerhub_append_fuel_maintenance_delta_sync_change(10,100,'maintenance_work_order_parts:999999991','pr359-new-scope-a','delete',NULL);"
new_a2="SELECT public.powerhub_append_fuel_maintenance_delta_sync_change(10,100,'maintenance_work_order_parts:999999992','pr359-new-scope-a','delete',NULL);"
new_b1="SELECT public.powerhub_append_fuel_maintenance_delta_sync_change(10,100,'maintenance_work_order_parts:999999992','pr359-new-scope-b','delete',NULL);"
new_b2="SELECT public.powerhub_append_fuel_maintenance_delta_sync_change(10,100,'maintenance_work_order_parts:999999991','pr359-new-scope-b','delete',NULL);"
coproc WRITER { run_sql 2>"$tmp/new-scope-a.err"; }
a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
printf '%s\n' "SET application_name='pr359_cursor_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$new_lock_a" >&"$a_in"
IFS= read -r -t 20 new_locked <&"$a_out"
[[ "$new_locked" == LOCKED ]] || exit 1
printf '%s\n' "SELECT count(*) FROM public.powerhub_sync_scope_state WHERE tenant_id=10 AND site_id=100 AND entity_type IN ('maintenance_work_order_parts:999999991','maintenance_work_order_parts:999999992');" >&"$a_in"
IFS= read -r -t 20 new_count <&"$a_out"
[[ "$new_count" == 0 ]] || exit 1
{
 printf '%s\n' "SET application_name='pr359_cursor_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$new_lock_b" "$new_b1" "$new_b2" 'COMMIT;'
} | run_sql >"$tmp/new-scope-b.out" 2>"$tmp/new-scope-b.err" &
b_pid="$!"
cursor_wait
printf '%s\n' "$new_a1" "$new_a2" >&"$a_in"
IFS= read -r -t 20 new_first <&"$a_out"
IFS= read -r -t 20 new_second <&"$a_out"
[[ "$new_first" == 1 && "$new_second" == 1 ]] || exit 1
printf '%s\n' 'ROLLBACK;' '\q' >&"$a_in"
if ! wait "$a_pid"; then cat "$tmp/new-scope-a.err" >&2; exit 1; fi
a_pid=''
if ! wait "$b_pid"; then cat "$tmp/new-scope-b.err" >&2; exit 1; fi
b_pid=''
[[ "$(cat "$tmp/new-scope-b.out")" == "$(printf '%s\n' LOCKED 1 1)" ]] || exit 1
run_sql <<'SQL'
DO $verify$
BEGIN
 IF (SELECT count(*) FROM public.powerhub_sync_scope_state WHERE tenant_id=10 AND site_id=100 AND entity_type IN ('maintenance_work_order_parts:999999991','maintenance_work_order_parts:999999992') AND last_cursor=1 AND retained_from_cursor=0)<>2
 OR (SELECT count(*) FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=100 AND entity_type IN ('maintenance_work_order_parts:999999991','maintenance_work_order_parts:999999992'))<>2
 OR (SELECT count(*) FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=100 AND entity_type IN ('maintenance_work_order_parts:999999991','maintenance_work_order_parts:999999992') AND cursor=1 AND entity_id='pr359-new-scope-b' AND change_type='delete' AND row_data IS NULL)<>2
 THEN RAISE EXCEPTION 'missing-scope rollback/commit effects mismatch'; END IF;
END $verify$;
DROP FUNCTION public.pr359_fixture_prelock_delta_keys(bigint,bigint,text[]);
SQL
echo PR359_REAL_MISSING_SCOPE_ADVISORY_PRELOCK_ROLLBACK_COMMIT_CANDIDATE_PASS
echo PR359_REAL_MISSING_SCOPE_GLOBAL_LOCK_ORDER_APPROVED=FALSE

# Explicit cooperative transaction prelude, disposable only. The business
# RPCs remain unchanged, and uncooperative callers are not certified.
run_sql <<'SQL'
CREATE FUNCTION public.pr359_fixture_prelock_fuel_rpc(p_entities text[])
RETURNS void LANGUAGE plpgsql SECURITY INVOKER SET search_path TO pg_catalog,public,pg_temp AS $fn$
DECLARE v_key bigint;
BEGIN
 IF current_database()<>'maintenance_phase_c_test' OR p_entities IS NULL
 OR cardinality(p_entities)<>2 OR NOT (p_entities @> ARRAY['fuel_events','fuel_readings']::text[])
 THEN RAISE EXCEPTION 'invalid disposable scope declaration'; END IF;
 FOR v_key IN SELECT DISTINCT hashtextextended('pr359-fixture-delta-key:10:100:'||e,0) AS k
 FROM unnest(p_entities) e ORDER BY k
 LOOP PERFORM pg_advisory_xact_lock(v_key); END LOOP;
END $fn$;
REVOKE ALL ON FUNCTION public.pr359_fixture_prelock_fuel_rpc(text[]) FROM PUBLIC;
SQL
pa="SELECT 'LOCKED' FROM public.pr359_fixture_prelock_fuel_rpc(ARRAY['fuel_events','fuel_readings']);"
pb="SELECT 'LOCKED' FROM public.pr359_fixture_prelock_fuel_rpc(ARRAY['fuel_readings','fuel_events']);"
fa="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31003,$read_item,1,$read_tank_a,1,('$occurred'::timestamptz+interval '1 second'),3,4,11,'Candidate fill A',null,'pr359-prelock-producer-fill-a');"
fb="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31003,$read_item,1,$read_tank_a,1,('$occurred'::timestamptz+interval '2 seconds'),4,5,12,'Candidate fill B',null,'pr359-prelock-producer-fill-b');"
ra="SELECT reading_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_reading(10,100,1,31004,'tank_level',$read_tank_b,5,('$occurred'::timestamptz+interval '1 second'),'Candidate reading A',null,null,null,'pr359-prelock-producer-read-a');"
rb="SELECT reading_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_reading(10,100,1,31004,'tank_level',$read_tank_b,6,('$occurred'::timestamptz+interval '2 seconds'),'Candidate reading B',null,null,null,'pr359-prelock-producer-read-b');"
coproc WRITER { run_sql 2>"$tmp/producer-a.err"; }
a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
printf '%s\n' "SET application_name='pr359_cursor_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$pa" >&"$a_in"
IFS= read -r -t 20 locked <&"$a_out"
[[ "$locked" == LOCKED ]] || exit 1
{
 printf '%s\n' "SET application_name='pr359_cursor_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$pb" "$rb" "$fb" 'COMMIT;'
} | run_sql >"$tmp/producer-b.out" 2>"$tmp/producer-b.err" &
b_pid="$!"
cursor_wait
printf '%s\n' "$fa" "$ra" >&"$a_in"
IFS= read -r -t 20 first_fill <&"$a_out"
IFS= read -r -t 20 first_read <&"$a_out"
[[ "$first_fill" =~ ^[1-9][0-9]*\|false$ && "$first_read" =~ ^[1-9][0-9]*\|false$ ]] || exit 1
printf '%s\n' 'COMMIT;' '\q' >&"$a_in"
if ! wait "$a_pid"; then cat "$tmp/producer-a.err" >&2; exit 1; fi
a_pid=''
if ! wait "$b_pid"; then cat "$tmp/producer-b.err" >&2; exit 1; fi
b_pid=''
mapfile -t producer_b <"$tmp/producer-b.out"
[[ "${#producer_b[@]}" == 3 && "${producer_b[0]}" == LOCKED && "${producer_b[1]}" =~ ^[1-9][0-9]*\|false$ && "${producer_b[2]}" =~ ^[1-9][0-9]*\|false$ ]] || exit 1
producer_verify() {
 run_sql <<SQL
DO \$verify\$
BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND generator_id=31003 AND fuel_item_id=$read_item AND operation_key IN ('pr359-prelock-producer-fill-a','pr359-prelock-producer-fill-b') AND total_cost_amount=8)<>2
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$read_item)<>4
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND warehouse_id=1 AND item_id=$read_item) IS DISTINCT FROM 2::numeric
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31003 AND operation_key LIKE 'pr359-prelock-producer-fill-%')<>6
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31004 AND tank_warehouse_id=$read_tank_b AND operation_key IN ('pr359-prelock-producer-read-a','pr359-prelock-producer-read-b'))<>2
 OR NOT EXISTS(SELECT 1 FROM public.generators WHERE id=31003 AND tenant_id=10 AND site_id=100 AND operating_hours=12 AND fuel_level_liters=5)
 OR NOT EXISTS(SELECT 1 FROM public.generators WHERE id=31004 AND tenant_id=10 AND site_id=100 AND fuel_level_liters=6)
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_event' AND metadata->>'operationKey' IN ('pr359-prelock-producer-fill-a','pr359-prelock-producer-fill-b'))<>2
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_reading' AND metadata->>'operationKey' LIKE 'pr359-prelock-producer-%')<>8
 OR EXISTS(SELECT 1 FROM public.generator_fuel_events e WHERE e.tenant_id=10 AND e.site_id=100 AND e.operation_key IN ('pr359-prelock-producer-fill-a','pr359-prelock-producer-fill-b') AND NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=e.tenant_id AND c.site_id=e.site_id AND c.entity_type='fuel_events' AND c.entity_id=e.id::text AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_event_delta_row(e.tenant_id,e.site_id,e.id)))
 OR EXISTS(SELECT 1 FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100 AND r.operation_key LIKE 'pr359-prelock-producer-%' AND NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=r.tenant_id AND c.site_id=r.site_id AND c.entity_type='fuel_readings' AND c.entity_id=r.id::text AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_reading_delta_row(r.tenant_id,r.site_id,r.id)))
 THEN RAISE EXCEPTION 'candidate real producer effects mismatch'; END IF;
END \$verify\$;
SQL
}
producer_verify
echo PR359_REAL_RPC_ADVISORY_PRELOCK_REVERSE_BUSINESS_COMMIT_CANDIDATE_PASS
producer_after="$(cursor_fingerprint)"
[[ "$(printf '%s\n' "$fa" | run_sql)" == "${first_fill%|false}|true" ]]
[[ "$(printf '%s\n' "$ra" | run_sql)" == "${first_read%|false}|true" ]]
[[ "$(printf '%s\n' "$rb" | run_sql)" == "${producer_b[1]%|false}|true" ]]
[[ "$(printf '%s\n' "$fb" | run_sql)" == "${producer_b[2]%|false}|true" ]]
producer_verify
[[ "$(cursor_fingerprint)" == "$producer_after" ]] || exit 1
echo PR359_REAL_RPC_ADVISORY_PRELOCK_EXACT_REPLAY_CANDIDATE_PASS
run_sql <<'SQL'
DROP FUNCTION public.pr359_fixture_prelock_fuel_rpc(text[]);
SQL
echo PR359_REAL_RPC_ADVISORY_PRELOCK_GLOBAL_LOCK_ORDER_APPROVED=FALSE

# Derived reading key inversion: a fixture-only generator row prelude makes the
# ordering deterministic, then both contenders call unchanged real RPCs.
# Both transactions must roll back (one 40P01 victim, one explicit rollback).
derived_seed="$(run_sql <<'SQL'
INSERT INTO public.generators(id,tenant_id,site_id,name,fuel_type,operating_hours)
VALUES(31005,10,100,'Derived key race fixture','diesel',0);
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
VALUES(10,'PR359-DERIVED-KEY','Derived key fuel fixture','fuel','liter',0,1) RETURNING id \gset
SELECT movement_id FROM public.powerhub_inventory_record_stock_movement(10,100,1,1,:id,'adjustment_in',3,8,null,'Derived fixture','Disposable derived-key stock seed','pr359-derived-key-seed') \gset
INSERT INTO public.inventory_warehouses(tenant_id,site_id,code,name,location_type,generator_id,created_by_user_id)
VALUES(10,100,'PR359-DERIVED-TANK','Derived tank','generator_fuel_tank',31005,1) RETURNING id AS derived_tank \gset
SELECT :id,:derived_tank;
SQL
)"
IFS='|' read -r derived_item derived_tank <<< "$derived_seed"
for value in "$derived_item" "$derived_tank"; do [[ "$value" =~ ^[1-9][0-9]*$ ]] || exit 1; done
derived_fill="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31005,$derived_item,1,$derived_tank,1,'$occurred'::timestamptz,1,2,null,'Derived fill',null,'pr359-derived-key-fill');"
derived_read="SELECT reading_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_reading(10,100,1,31005,'tank_level',$derived_tank,9,'$occurred'::timestamptz,'Derived direct',null,null,null,'pr359-derived-key-fill:level-before');"
derived_fingerprint() {
 run_sql <<SQL
SELECT md5(jsonb_build_array(
 (SELECT to_jsonb(g) FROM public.generators g WHERE id=31005),
 (SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) FROM public.inventory_stock_movements m WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item),
 (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.generator_fuel_events e WHERE tenant_id=10 AND site_id=100 AND generator_id=31005),
 (SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id) FROM public.generator_fuel_readings r WHERE tenant_id=10 AND site_id=100 AND generator_id=31005),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.audit_logs a WHERE tenant_id=10 AND site_id=100 AND metadata->>'operationKey' LIKE 'pr359-derived-key-%'),
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.entity_type) FROM public.powerhub_sync_scope_state s WHERE tenant_id=10 AND site_id=100),
 (SELECT jsonb_agg(to_jsonb(c) ORDER BY c.entity_type,c.cursor) FROM public.powerhub_sync_changes c WHERE tenant_id=10 AND site_id=100)
)::text);
SQL
}
derived_before="$(derived_fingerprint)"
[[ "$derived_before" =~ ^[a-f0-9]{32}$ ]]
coproc WRITER { run_sql 2>"$tmp/derived-a.err"; }
a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
printf '%s\n' "SET application_name='pr359_derived_a';" "SET statement_timeout='30s';" "SET deadlock_timeout='1s';" 'BEGIN;' "SELECT 'GENERATOR_LOCKED' FROM public.generators WHERE tenant_id=10 AND site_id=100 AND id=31005 FOR UPDATE;" >&"$a_in"
IFS= read -r -t 20 derived_locked <&"$a_out"
[[ "$derived_locked" == GENERATOR_LOCKED ]]
{
 printf '%s\n' "SET application_name='pr359_derived_b';" "SET statement_timeout='30s';" "SET deadlock_timeout='1s';" 'BEGIN;' "$derived_read" 'ROLLBACK;'
} | run_sql >"$tmp/derived-b.out" 2>"$tmp/derived-b.err" &
b_pid="$!"
blocked=0
for i in $(seq 1 100); do
 n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE b.datname=current_database() AND a.datname=current_database()
AND b.application_name='pr359_derived_b' AND a.application_name='pr359_derived_a'
AND b.wait_event_type='Lock'
AND EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=b.pid AND l.locktype='advisory' AND l.granted AND l.objsubid=1
 AND l.classid::bigint=((hashtextextended('10:fuel-reading:pr359-derived-key-fill:level-before',0)>>32)&4294967295::bigint)
 AND l.objid::bigint=(hashtextextended('10:fuel-reading:pr359-derived-key-fill:level-before',0)&4294967295::bigint));
SQL
)"
 if [[ "$n" == 1 ]]; then blocked=1; break; fi
 sleep 0.1
done
[[ "$blocked" == 1 ]] || { cat "$tmp/derived-a.err" "$tmp/derived-b.err" >&2; exit 1; }
printf '%s\n' "$derived_fill" 'ROLLBACK;' '\q' >&"$a_in"
a_status=0; b_status=0
if wait "$a_pid"; then :; else a_status=$?; fi
a_pid=''
if wait "$b_pid"; then :; else b_status=$?; fi
b_pid=''
if [[ "$a_status" != 0 && "$b_status" == 0 ]] && grep -q '40P01:' "$tmp/derived-a.err"; then :
elif [[ "$b_status" != 0 && "$a_status" == 0 ]] && grep -q '40P01:' "$tmp/derived-b.err"; then :
else
 echo "derived key expected deadlock missing A=$a_status B=$b_status" >&2
 cat "$tmp/derived-a.err" "$tmp/derived-b.err" >&2; exit 1
fi
[[ "$(derived_fingerprint)" == "$derived_before" ]] || { echo 'derived race leaked committed effects' >&2; exit 1; }
echo PR359_REAL_FUEL_DERIVED_KEY_INVERSION_ROLLBACK_CANDIDATE_PASS
derived_result="$(printf '%s\n' "$derived_fill" | run_sql)"
[[ "$derived_result" =~ ^[1-9][0-9]*\|false$ ]]
derived_id="${derived_result%%|*}"
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND generator_id=31005 AND id=$derived_id AND total_cost_amount=8)<>1
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item)<>2
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item) IS DISTINCT FROM 2::numeric
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31005 AND ((operation_key='pr359-derived-key-fill:level-before' AND reading_value=1) OR (operation_key='pr359-derived-key-fill:level-after' AND reading_value=2)))<>2
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31005)<>2
 OR NOT EXISTS(SELECT 1 FROM public.generators WHERE id=31005 AND fuel_level_liters=2)
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_event' AND metadata->>'operationKey'='pr359-derived-key-fill')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_reading' AND metadata->>'operationKey' LIKE 'pr359-derived-key-fill:%')<>2
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.site_id=100 AND c.entity_type='fuel_events' AND c.entity_id='$derived_id' AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_event_delta_row(10,100,$derived_id))
 OR EXISTS(SELECT 1 FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id=31005 AND NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=r.tenant_id AND c.site_id=r.site_id AND c.entity_type='fuel_readings' AND c.entity_id=r.id::text AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_reading_delta_row(r.tenant_id,r.site_id,r.id)))
 THEN RAISE EXCEPTION 'derived key retry effects mismatch'; END IF;
END \$verify\$;
SQL
derived_after="$(derived_fingerprint)"
[[ "$(printf '%s\n' "$derived_fill" | run_sql)" == "$derived_id|true" ]]
if printf '%s\n' "$derived_read" | run_sql >"$tmp/derived-collision.out" 2>"$tmp/derived-collision.err"; then
 echo 'conflicting direct reading key unexpectedly accepted' >&2; exit 1
fi
grep -q 'P0001:.*IDEMPOTENCY_KEY_REUSED' "$tmp/derived-collision.err"
[[ "$(derived_fingerprint)" == "$derived_after" ]] || exit 1
echo PR359_REAL_FUEL_DERIVED_KEY_RETRY_REPLAY_COLLISION_CANDIDATE_PASS
echo PR359_REAL_FUEL_DERIVED_KEY_GLOBAL_LOCK_ORDER_APPROVED=FALSE

# Candidate local fix for this specific inversion: fill predeclares its actual
# nested reading keys before taking the generator row. The existing direct
# reading RPC cooperates on these same keys without changes. Fixture only.
candidate_fill="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31005,$derived_item,1,$derived_tank,1,('$occurred'::timestamptz+interval '1 second'),2,3,null,'Derived candidate',null,'pr359-derived-key-candidate');"
candidate_read="SELECT reading_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_reading(10,100,1,31005,'tank_level',$derived_tank,9,('$occurred'::timestamptz+interval '1 second'),'Derived conflicting direct',null,null,null,'pr359-derived-key-candidate:level-before');"
candidate_prelock="SELECT 'KEYS_LOCKED' FROM (SELECT pg_advisory_xact_lock(k) FROM (SELECT DISTINCT hashtextextended('10:fuel-reading:pr359-derived-key-candidate:'||suffix,0) AS k FROM unnest(ARRAY['level-before','level-after']) AS suffix ORDER BY k) keys) locked HAVING count(*)=2;"
coproc WRITER { run_sql 2>"$tmp/derived-fix-a.err"; }
a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
printf '%s\n' "SET application_name='pr359_derived_fix_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$candidate_prelock" >&"$a_in"
IFS= read -r -t 20 candidate_locked <&"$a_out"
[[ "$candidate_locked" == KEYS_LOCKED ]]
{
 printf '%s\n' "SET application_name='pr359_derived_fix_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$candidate_read" 'COMMIT;'
} | run_sql >"$tmp/derived-fix-b.out" 2>"$tmp/derived-fix-b.err" &
b_pid="$!"
blocked=0
for i in $(seq 1 100); do
 n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE b.datname=current_database() AND a.datname=current_database()
AND b.application_name='pr359_derived_fix_b' AND a.application_name='pr359_derived_fix_a'
AND b.wait_event_type='Lock' AND b.wait_event='advisory'
AND EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=b.pid AND l.locktype='advisory' AND NOT l.granted AND l.objsubid=1
 AND l.classid::bigint=((hashtextextended('10:fuel-reading:pr359-derived-key-candidate:level-before',0)>>32)&4294967295::bigint)
 AND l.objid::bigint=(hashtextextended('10:fuel-reading:pr359-derived-key-candidate:level-before',0)&4294967295::bigint));
SQL
)"
 if [[ "$n" == 1 ]]; then blocked=1; break; fi
 sleep 0.1
done
[[ "$blocked" == 1 ]] || { cat "$tmp/derived-fix-a.err" "$tmp/derived-fix-b.err" >&2; exit 1; }
printf '%s\n' "$candidate_fill" >&"$a_in"
IFS= read -r -t 20 candidate_result <&"$a_out"
[[ "$candidate_result" =~ ^[1-9][0-9]*\|false$ ]]
printf '%s\n' 'COMMIT;' '\q' >&"$a_in"
if ! wait "$a_pid"; then cat "$tmp/derived-fix-a.err" >&2; exit 1; fi
a_pid=''
b_status=0
if wait "$b_pid"; then :; else b_status=$?; fi
b_pid=''
[[ "$b_status" != 0 ]] && grep -q 'P0001:.*IDEMPOTENCY_KEY_REUSED' "$tmp/derived-fix-b.err" || { cat "$tmp/derived-fix-b.err" >&2; exit 1; }
candidate_id="${candidate_result%%|*}"
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND generator_id=31005 AND id=$candidate_id AND total_cost_amount=8)<>1
 OR (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND generator_id=31005)<>2
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item)<>3
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item) IS DISTINCT FROM 1::numeric
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31005 AND ((operation_key='pr359-derived-key-candidate:level-before' AND reading_value=2) OR (operation_key='pr359-derived-key-candidate:level-after' AND reading_value=3)))<>2
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31005)<>4
 OR NOT EXISTS(SELECT 1 FROM public.generators WHERE id=31005 AND fuel_level_liters=3)
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_event' AND metadata->>'operationKey'='pr359-derived-key-candidate')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_reading' AND metadata->>'operationKey' LIKE 'pr359-derived-key-candidate:%')<>2
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.site_id=100 AND c.entity_type='fuel_events' AND c.entity_id='$candidate_id' AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_event_delta_row(10,100,$candidate_id))
 OR EXISTS(SELECT 1 FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id=31005 AND NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=r.tenant_id AND c.site_id=r.site_id AND c.entity_type='fuel_readings' AND c.entity_id=r.id::text AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_reading_delta_row(r.tenant_id,r.site_id,r.id)))
 THEN RAISE EXCEPTION 'derived key prelock candidate effects mismatch'; END IF;
END \$verify\$;
SQL
candidate_after="$(derived_fingerprint)"
[[ "$(printf '%s\n' "$candidate_fill" | run_sql)" == "$candidate_id|true" ]]
[[ "$(derived_fingerprint)" == "$candidate_after" ]] || exit 1
echo PR359_REAL_FUEL_DERIVED_KEY_PRELOCK_COLLISION_COMMIT_REPLAY_CANDIDATE_PASS
echo PR359_REAL_FUEL_DERIVED_KEY_PRELOCK_GLOBAL_LOCK_ORDER_APPROVED=FALSE

# Reverse schedule: direct operating-hours reading first, then measured fill
# prelocks all three derived keys. Exercise both commit-conflict and rollback.
# No change to hosted RPCs; all setup uses disposable CI data.
derived_reverse_pair() {
 local mode="$1" suffix="$2" seconds="$3" hours="$4" finish="$5"
 local key="pr359-derived-key-$suffix" direct fill prelock n blocked=0 b_status=0
 direct="SELECT reading_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_reading(10,100,1,31005,'operating_hours',null,$hours,('$occurred'::timestamptz+interval '$seconds seconds'),'Reverse direct',null,null,null,'$key:operating-hours');"
 fill="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31005,$derived_item,1,$derived_tank,1,('$occurred'::timestamptz+interval '$seconds seconds'),3,4,11,'Reverse fill',null,'$key');"
 prelock="SELECT 'KEYS_LOCKED' FROM (SELECT pg_advisory_xact_lock(k) FROM (SELECT DISTINCT hashtextextended('10:fuel-reading:$key:'||suffix,0) AS k FROM unnest(ARRAY['level-before','level-after','operating-hours']) AS suffix ORDER BY k) keys) locked HAVING count(*)=3;"
 coproc WRITER { run_sql 2>"$tmp/reverse-derived-a.err"; }
 a_pid="$WRITER_PID"
 local a_in="${WRITER[1]}" a_out="${WRITER[0]}"
 printf '%s\n' "SET application_name='pr359_reverse_derived_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$direct" >&"$a_in"
 IFS= read -r -t 20 reverse_direct_result <&"$a_out"
 [[ "$reverse_direct_result" =~ ^[1-9][0-9]*\|false$ ]]
 {
  printf '%s\n' "SET application_name='pr359_reverse_derived_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$prelock" "$fill" 'COMMIT;'
 } | run_sql >"$tmp/reverse-derived-b.out" 2>"$tmp/reverse-derived-b.err" &
 b_pid="$!"
 for i in $(seq 1 100); do
  n="$(run_sql <<SQL
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE b.datname=current_database() AND a.datname=current_database()
AND b.application_name='pr359_reverse_derived_b' AND a.application_name='pr359_reverse_derived_a'
AND b.wait_event_type='Lock' AND b.wait_event='advisory'
AND EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=b.pid AND l.locktype='advisory' AND NOT l.granted AND l.objsubid=1
 AND l.classid::bigint=((hashtextextended('10:fuel-reading:$key:operating-hours',0)>>32)&4294967295::bigint)
 AND l.objid::bigint=(hashtextextended('10:fuel-reading:$key:operating-hours',0)&4294967295::bigint));
SQL
)"
  if [[ "$n" == 1 ]]; then blocked=1; break; fi
  sleep 0.1
 done
 [[ "$blocked" == 1 ]] || { cat "$tmp/reverse-derived-a.err" "$tmp/reverse-derived-b.err" >&2; exit 1; }
 printf '%s\n' "$finish;" '\q' >&"$a_in"
 if ! wait "$a_pid"; then cat "$tmp/reverse-derived-a.err" >&2; exit 1; fi
 a_pid=''
 if wait "$b_pid"; then :; else b_status=$?; fi
 b_pid=''
 if [[ "$mode" == conflict ]]; then
  [[ "$b_status" != 0 ]] && grep -q 'P0001:.*IDEMPOTENCY_KEY_REUSED' "$tmp/reverse-derived-b.err" || { cat "$tmp/reverse-derived-b.err" >&2; exit 1; }
  [[ "$(cat "$tmp/reverse-derived-b.out")" == KEYS_LOCKED ]]
  local direct_id="${reverse_direct_result%%|*}"
  run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND generator_id=31005)<>2
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item)<>3
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31005)<>5
 OR NOT EXISTS(SELECT 1 FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND id=$direct_id AND operation_key='$key:operating-hours' AND reading_value=$hours)
 OR NOT EXISTS(SELECT 1 FROM public.generators WHERE id=31005 AND operating_hours=$hours AND fuel_level_liters=3)
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND metadata->>'operationKey' IN ('$key','$key:level-before','$key:level-after'))
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_reading' AND metadata->>'operationKey'='$key:operating-hours')<>1
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.site_id=100 AND c.entity_type='fuel_readings' AND c.entity_id='$direct_id' AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_reading_delta_row(10,100,$direct_id))
 THEN RAISE EXCEPTION 'reverse derived conflict effects mismatch'; END IF;
END \$verify\$;
SQL
  local after="$(derived_fingerprint)"
  [[ "$(printf '%s\n' "$direct" | run_sql)" == "$direct_id|true" ]]
  if printf '%s\n' "$fill" | run_sql >"$tmp/reverse-derived-retry.out" 2>"$tmp/reverse-derived-retry.err"; then exit 1; fi
  grep -q 'P0001:.*IDEMPOTENCY_KEY_REUSED' "$tmp/reverse-derived-retry.err"
  [[ "$(derived_fingerprint)" == "$after" ]]
  echo PR359_REAL_FUEL_DERIVED_KEY_PRELOCK_READING_FIRST_CONFLICT_CANDIDATE_PASS
 else
  [[ "$b_status" == 0 ]] || { cat "$tmp/reverse-derived-b.err" >&2; exit 1; }
  local out=()
  mapfile -t out <"$tmp/reverse-derived-b.out"
  [[ "${#out[@]}" == 2 && "${out[0]}" == KEYS_LOCKED && "${out[1]}" =~ ^[1-9][0-9]*\|false$ ]]
  local id="${out[1]%%|*}"
  run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND generator_id=31005 AND id=$id AND total_cost_amount=8)<>1
 OR (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND generator_id=31005)<>3
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item)<>4
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item) IS DISTINCT FROM 0::numeric
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31005)<>8
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31005 AND ((operation_key='$key:level-before' AND reading_value=3) OR (operation_key='$key:level-after' AND reading_value=4) OR (operation_key='$key:operating-hours' AND reading_value=11)))<>3
 OR NOT EXISTS(SELECT 1 FROM public.generators WHERE id=31005 AND operating_hours=11 AND fuel_level_liters=4)
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_event' AND metadata->>'operationKey'='$key')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_reading' AND metadata->>'operationKey' LIKE '$key:%')<>3
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.site_id=100 AND c.entity_type='fuel_events' AND c.entity_id='$id' AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_event_delta_row(10,100,$id))
 OR EXISTS(SELECT 1 FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100 AND r.operation_key LIKE '$key:%' AND NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=r.tenant_id AND c.site_id=r.site_id AND c.entity_type='fuel_readings' AND c.entity_id=r.id::text AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_reading_delta_row(r.tenant_id,r.site_id,r.id)))
 THEN RAISE EXCEPTION 'reverse derived rollback effects mismatch'; END IF;
END \$verify\$;
SQL
  local after="$(derived_fingerprint)"
  [[ "$(printf '%s\n' "$fill" | run_sql)" == "$id|true" ]]
  [[ "$(derived_fingerprint)" == "$after" ]]
  echo PR359_REAL_FUEL_DERIVED_KEY_PRELOCK_READING_FIRST_ROLLBACK_CANDIDATE_PASS
 fi
}
derived_reverse_pair conflict reverse-conflict 2 9 COMMIT
derived_reverse_pair rollback reverse-rollback 3 10 ROLLBACK
echo PR359_REAL_FUEL_DERIVED_KEY_REVERSE_GLOBAL_LOCK_ORDER_APPROVED=FALSE


# Actual in-function lock-order candidate. This is not a migration.
# Preserve the live fixture definition, change exactly two anchors, and restore
# after the integrated assertions so later CI jobs retain the original contract.
run_sql <<'SQL' > "$tmp/fill-original.sql"
SELECT pg_get_functiondef('public.powerhub_inventory_record_fuel_fill(bigint,bigint,bigint,bigint,bigint,bigint,bigint,numeric,timestamptz,numeric,numeric,numeric,text,text,text)'::regprocedure)||';';
SQL
fill_metadata_sql="SELECT to_jsonb(p)-'prosrc' FROM pg_proc p WHERE p.oid='public.powerhub_inventory_record_fuel_fill(bigint,bigint,bigint,bigint,bigint,bigint,bigint,numeric,timestamptz,numeric,numeric,numeric,text,text,text)'::regprocedure;"
fill_metadata_before="$(printf '%s\n' "$fill_metadata_sql" | run_sql)"
run_sql <<'SQL'
DO $candidate$
DECLARE
 def text;
 decl text := '  v_generator public.generators%rowtype;';
 old_lock text := '  perform pg_advisory_xact_lock(hashtextextended(p_tenant_id::text||'':fuel-fill:''||trim(p_operation_key),0));';
 new_lock text := $locks$  -- Candidate: take all actual operation lock IDs in one deterministic order.
  for v_prelock_key in
    select distinct hashtextextended(lock_name,0)
    from unnest(array[
      p_tenant_id::text||':fuel-fill:'||trim(p_operation_key),
      case when p_level_before_liters is not null then p_tenant_id::text||':fuel-reading:'||trim(p_operation_key)||':level-before' end,
      case when p_level_before_liters is not null then p_tenant_id::text||':fuel-reading:'||trim(p_operation_key)||':level-after' end,
      case when p_operating_hours is not null then p_tenant_id::text||':fuel-reading:'||trim(p_operation_key)||':operating-hours' end
    ]) as keys(lock_name)
    where lock_name is not null
    order by 1
  loop
    perform pg_advisory_xact_lock(v_prelock_key);
  end loop;$locks$;
BEGIN
 IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'disposable fixture only'; END IF;
 SELECT pg_get_functiondef('public.powerhub_inventory_record_fuel_fill(bigint,bigint,bigint,bigint,bigint,bigint,bigint,numeric,timestamptz,numeric,numeric,numeric,text,text,text)'::regprocedure) INTO STRICT def;
 IF (length(def)-length(replace(def,decl,'')))<>length(decl)
 OR (length(def)-length(replace(def,old_lock,'')))<>length(old_lock)
 OR strpos(def,old_lock)>=strpos(def,'for update') OR strpos(def,'for update')=0
 THEN RAISE EXCEPTION 'fuel candidate definition drift'; END IF;
 EXECUTE replace(replace(def,decl,'  v_prelock_key bigint;'||chr(10)||decl),old_lock,new_lock);
END $candidate$;
SQL
[[ "$(printf '%s\n' "$fill_metadata_sql" | run_sql)" == "$fill_metadata_before" ]]

derived_seed="$(run_sql <<'SQL'
INSERT INTO public.generators(id,tenant_id,site_id,name,fuel_type,operating_hours)
VALUES(31006,10,100,'Derived key race fixture','diesel',0);
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
VALUES(10,'PR359-INTEGRATED-KEY','Derived key fuel fixture','fuel','liter',0,1) RETURNING id \gset
SELECT movement_id FROM public.powerhub_inventory_record_stock_movement(10,100,1,1,:id,'adjustment_in',3,8,null,'Derived fixture','Disposable derived-key stock seed','pr359-integrated-key-seed') \gset
INSERT INTO public.inventory_warehouses(tenant_id,site_id,code,name,location_type,generator_id,created_by_user_id)
VALUES(10,100,'PR359-INTEGRATED-TANK','Derived tank','generator_fuel_tank',31006,1) RETURNING id AS derived_tank \gset
SELECT :id,:derived_tank;
SQL
)"
IFS='|' read -r derived_item derived_tank <<< "$derived_seed"
for value in "$derived_item" "$derived_tank"; do [[ "$value" =~ ^[1-9][0-9]*$ ]] || exit 1; done
derived_fill="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31006,$derived_item,1,$derived_tank,1,'$occurred'::timestamptz,1,2,null,'Derived fill',null,'pr359-integrated-key-fill');"
derived_read="SELECT reading_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_reading(10,100,1,31006,'tank_level',$derived_tank,9,'$occurred'::timestamptz,'Derived direct',null,null,null,'pr359-integrated-key-fill:level-before');"
derived_fingerprint() {
 run_sql <<SQL
SELECT md5(jsonb_build_array(
 (SELECT to_jsonb(g) FROM public.generators g WHERE id=31006),
 (SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) FROM public.inventory_stock_movements m WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item),
 (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.generator_fuel_events e WHERE tenant_id=10 AND site_id=100 AND generator_id=31006),
 (SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id) FROM public.generator_fuel_readings r WHERE tenant_id=10 AND site_id=100 AND generator_id=31006),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.audit_logs a WHERE tenant_id=10 AND site_id=100 AND metadata->>'operationKey' LIKE 'pr359-integrated-key-%'),
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.entity_type) FROM public.powerhub_sync_scope_state s WHERE tenant_id=10 AND site_id=100),
 (SELECT jsonb_agg(to_jsonb(c) ORDER BY c.entity_type,c.cursor) FROM public.powerhub_sync_changes c WHERE tenant_id=10 AND site_id=100)
)::text);
SQL
}
derived_result="$(printf '%s\n' "$derived_fill" | run_sql)"
[[ "$derived_result" =~ ^[1-9][0-9]*\|false$ ]]
derived_id="${derived_result%%|*}"
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND generator_id=31006 AND id=$derived_id AND total_cost_amount=8)<>1
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item)<>2
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item) IS DISTINCT FROM 2::numeric
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31006 AND ((operation_key='pr359-integrated-key-fill:level-before' AND reading_value=1) OR (operation_key='pr359-integrated-key-fill:level-after' AND reading_value=2)))<>2
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31006)<>2
 OR NOT EXISTS(SELECT 1 FROM public.generators WHERE id=31006 AND fuel_level_liters=2)
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_event' AND metadata->>'operationKey'='pr359-integrated-key-fill')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_reading' AND metadata->>'operationKey' LIKE 'pr359-integrated-key-fill:%')<>2
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.site_id=100 AND c.entity_type='fuel_events' AND c.entity_id='$derived_id' AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_event_delta_row(10,100,$derived_id))
 OR EXISTS(SELECT 1 FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id=31006 AND NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=r.tenant_id AND c.site_id=r.site_id AND c.entity_type='fuel_readings' AND c.entity_id=r.id::text AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_reading_delta_row(r.tenant_id,r.site_id,r.id)))
 THEN RAISE EXCEPTION 'derived key retry effects mismatch'; END IF;
END \$verify\$;
SQL
derived_after="$(derived_fingerprint)"
[[ "$(printf '%s\n' "$derived_fill" | run_sql)" == "$derived_id|true" ]]
if printf '%s\n' "$derived_read" | run_sql >"$tmp/derived-collision.out" 2>"$tmp/derived-collision.err"; then
 echo 'conflicting direct reading key unexpectedly accepted' >&2; exit 1
fi
grep -q 'P0001:.*IDEMPOTENCY_KEY_REUSED' "$tmp/derived-collision.err"
[[ "$(derived_fingerprint)" == "$derived_after" ]] || exit 1
candidate_fill="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31006,$derived_item,1,$derived_tank,1,('$occurred'::timestamptz+interval '1 second'),2,3,null,'Derived candidate',null,'pr359-integrated-key-candidate');"
candidate_read="SELECT reading_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_reading(10,100,1,31006,'tank_level',$derived_tank,9,('$occurred'::timestamptz+interval '1 second'),'Derived conflicting direct',null,null,null,'pr359-integrated-key-candidate:level-before');"
coproc WRITER { run_sql 2>"$tmp/derived-fix-a.err"; }
a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
printf '%s\n' "SET application_name='pr359_derived_fix_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$candidate_fill" >&"$a_in"
IFS= read -r -t 20 candidate_result <&"$a_out"
[[ "$candidate_result" =~ ^[1-9][0-9]*\|false$ ]]
{
 printf '%s\n' "SET application_name='pr359_derived_fix_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$candidate_read" 'COMMIT;'
} | run_sql >"$tmp/derived-fix-b.out" 2>"$tmp/derived-fix-b.err" &
b_pid="$!"
blocked=0
for i in $(seq 1 100); do
 n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE b.datname=current_database() AND a.datname=current_database()
AND b.application_name='pr359_derived_fix_b' AND a.application_name='pr359_derived_fix_a'
AND b.wait_event_type='Lock' AND b.wait_event='advisory'
AND EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=b.pid AND l.locktype='advisory' AND NOT l.granted AND l.objsubid=1
 AND l.classid::bigint=((hashtextextended('10:fuel-reading:pr359-integrated-key-candidate:level-before',0)>>32)&4294967295::bigint)
 AND l.objid::bigint=(hashtextextended('10:fuel-reading:pr359-integrated-key-candidate:level-before',0)&4294967295::bigint));
SQL
)"
 if [[ "$n" == 1 ]]; then blocked=1; break; fi
 sleep 0.1
done
[[ "$blocked" == 1 ]] || { cat "$tmp/derived-fix-a.err" "$tmp/derived-fix-b.err" >&2; exit 1; }
printf '%s\n' 'COMMIT;' '\q' >&"$a_in"
if ! wait "$a_pid"; then cat "$tmp/derived-fix-a.err" >&2; exit 1; fi
a_pid=''
b_status=0
if wait "$b_pid"; then :; else b_status=$?; fi
b_pid=''
[[ "$b_status" != 0 ]] && grep -q 'P0001:.*IDEMPOTENCY_KEY_REUSED' "$tmp/derived-fix-b.err" || { cat "$tmp/derived-fix-b.err" >&2; exit 1; }
candidate_id="${candidate_result%%|*}"
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND generator_id=31006 AND id=$candidate_id AND total_cost_amount=8)<>1
 OR (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND generator_id=31006)<>2
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item)<>3
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item) IS DISTINCT FROM 1::numeric
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31006 AND ((operation_key='pr359-integrated-key-candidate:level-before' AND reading_value=2) OR (operation_key='pr359-integrated-key-candidate:level-after' AND reading_value=3)))<>2
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31006)<>4
 OR NOT EXISTS(SELECT 1 FROM public.generators WHERE id=31006 AND fuel_level_liters=3)
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_event' AND metadata->>'operationKey'='pr359-integrated-key-candidate')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_reading' AND metadata->>'operationKey' LIKE 'pr359-integrated-key-candidate:%')<>2
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.site_id=100 AND c.entity_type='fuel_events' AND c.entity_id='$candidate_id' AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_event_delta_row(10,100,$candidate_id))
 OR EXISTS(SELECT 1 FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id=31006 AND NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=r.tenant_id AND c.site_id=r.site_id AND c.entity_type='fuel_readings' AND c.entity_id=r.id::text AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_reading_delta_row(r.tenant_id,r.site_id,r.id)))
 THEN RAISE EXCEPTION 'derived key prelock candidate effects mismatch'; END IF;
END \$verify\$;
SQL
candidate_after="$(derived_fingerprint)"
[[ "$(printf '%s\n' "$candidate_fill" | run_sql)" == "$candidate_id|true" ]]
[[ "$(derived_fingerprint)" == "$candidate_after" ]] || exit 1
echo PR359_REAL_FUEL_INTEGRATED_COLLISION_COMMIT_REPLAY_CANDIDATE_PASS
derived_reverse_pair() {
 local mode="$1" suffix="$2" seconds="$3" hours="$4" finish="$5"
 local key="pr359-integrated-key-$suffix" direct fill n blocked=0 b_status=0
 direct="SELECT reading_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_reading(10,100,1,31006,'operating_hours',null,$hours,('$occurred'::timestamptz+interval '$seconds seconds'),'Reverse direct',null,null,null,'$key:operating-hours');"
 fill="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31006,$derived_item,1,$derived_tank,1,('$occurred'::timestamptz+interval '$seconds seconds'),3,4,11,'Reverse fill',null,'$key');"
 coproc WRITER { run_sql 2>"$tmp/reverse-derived-a.err"; }
 a_pid="$WRITER_PID"
 local a_in="${WRITER[1]}" a_out="${WRITER[0]}"
 printf '%s\n' "SET application_name='pr359_reverse_derived_a';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$direct" >&"$a_in"
 IFS= read -r -t 20 reverse_direct_result <&"$a_out"
 [[ "$reverse_direct_result" =~ ^[1-9][0-9]*\|false$ ]]
 {
  printf '%s\n' "SET application_name='pr359_reverse_derived_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$fill" 'COMMIT;'
 } | run_sql >"$tmp/reverse-derived-b.out" 2>"$tmp/reverse-derived-b.err" &
 b_pid="$!"
 for i in $(seq 1 100); do
  n="$(run_sql <<SQL
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE b.datname=current_database() AND a.datname=current_database()
AND b.application_name='pr359_reverse_derived_b' AND a.application_name='pr359_reverse_derived_a'
AND b.wait_event_type='Lock' AND b.wait_event='advisory'
AND EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=b.pid AND l.locktype='advisory' AND NOT l.granted AND l.objsubid=1
 AND l.classid::bigint=((hashtextextended('10:fuel-reading:$key:operating-hours',0)>>32)&4294967295::bigint)
 AND l.objid::bigint=(hashtextextended('10:fuel-reading:$key:operating-hours',0)&4294967295::bigint));
SQL
)"
  if [[ "$n" == 1 ]]; then blocked=1; break; fi
  sleep 0.1
 done
 [[ "$blocked" == 1 ]] || { cat "$tmp/reverse-derived-a.err" "$tmp/reverse-derived-b.err" >&2; exit 1; }
 printf '%s\n' "$finish;" '\q' >&"$a_in"
 if ! wait "$a_pid"; then cat "$tmp/reverse-derived-a.err" >&2; exit 1; fi
 a_pid=''
 if wait "$b_pid"; then :; else b_status=$?; fi
 b_pid=''
 if [[ "$mode" == conflict ]]; then
  [[ "$b_status" != 0 ]] && grep -q 'P0001:.*IDEMPOTENCY_KEY_REUSED' "$tmp/reverse-derived-b.err" || { cat "$tmp/reverse-derived-b.err" >&2; exit 1; }
  [[ ! -s "$tmp/reverse-derived-b.out" ]]
  local direct_id="${reverse_direct_result%%|*}"
  run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND generator_id=31006)<>2
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item)<>3
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31006)<>5
 OR NOT EXISTS(SELECT 1 FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND id=$direct_id AND operation_key='$key:operating-hours' AND reading_value=$hours)
 OR NOT EXISTS(SELECT 1 FROM public.generators WHERE id=31006 AND operating_hours=$hours AND fuel_level_liters=3)
 OR EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND metadata->>'operationKey' IN ('$key','$key:level-before','$key:level-after'))
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_reading' AND metadata->>'operationKey'='$key:operating-hours')<>1
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.site_id=100 AND c.entity_type='fuel_readings' AND c.entity_id='$direct_id' AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_reading_delta_row(10,100,$direct_id))
 THEN RAISE EXCEPTION 'reverse derived conflict effects mismatch'; END IF;
END \$verify\$;
SQL
  local after="$(derived_fingerprint)"
  [[ "$(printf '%s\n' "$direct" | run_sql)" == "$direct_id|true" ]]
  if printf '%s\n' "$fill" | run_sql >"$tmp/reverse-derived-retry.out" 2>"$tmp/reverse-derived-retry.err"; then exit 1; fi
  grep -q 'P0001:.*IDEMPOTENCY_KEY_REUSED' "$tmp/reverse-derived-retry.err"
  [[ "$(derived_fingerprint)" == "$after" ]]
  echo PR359_REAL_FUEL_INTEGRATED_READING_FIRST_CONFLICT_CANDIDATE_PASS
 else
  [[ "$b_status" == 0 ]] || { cat "$tmp/reverse-derived-b.err" >&2; exit 1; }
  local out=()
  mapfile -t out <"$tmp/reverse-derived-b.out"
  [[ "${#out[@]}" == 1 && "${out[0]}" =~ ^[1-9][0-9]*\|false$ ]]
  local id="${out[0]%%|*}"
  run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND generator_id=31006 AND id=$id AND total_cost_amount=8)<>1
 OR (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND generator_id=31006)<>3
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item)<>4
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$derived_item) IS DISTINCT FROM 0::numeric
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31006)<>8
 OR (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=10 AND site_id=100 AND generator_id=31006 AND ((operation_key='$key:level-before' AND reading_value=3) OR (operation_key='$key:level-after' AND reading_value=4) OR (operation_key='$key:operating-hours' AND reading_value=11)))<>3
 OR NOT EXISTS(SELECT 1 FROM public.generators WHERE id=31006 AND operating_hours=11 AND fuel_level_liters=4)
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_event' AND metadata->>'operationKey'='$key')<>1
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_reading' AND metadata->>'operationKey' LIKE '$key:%')<>3
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.site_id=100 AND c.entity_type='fuel_events' AND c.entity_id='$id' AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_event_delta_row(10,100,$id))
 OR EXISTS(SELECT 1 FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100 AND r.operation_key LIKE '$key:%' AND NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=r.tenant_id AND c.site_id=r.site_id AND c.entity_type='fuel_readings' AND c.entity_id=r.id::text AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_reading_delta_row(r.tenant_id,r.site_id,r.id)))
 THEN RAISE EXCEPTION 'reverse derived rollback effects mismatch'; END IF;
END \$verify\$;
SQL
  local after="$(derived_fingerprint)"
  [[ "$(printf '%s\n' "$fill" | run_sql)" == "$id|true" ]]
  [[ "$(derived_fingerprint)" == "$after" ]]
  echo PR359_REAL_FUEL_INTEGRATED_READING_FIRST_ROLLBACK_CANDIDATE_PASS
 fi
}
derived_reverse_pair conflict reverse-conflict 2 9 COMMIT
derived_reverse_pair rollback reverse-rollback 3 10 ROLLBACK
echo PR359_REAL_FUEL_INTEGRATED_GLOBAL_LOCK_ORDER_APPROVED=FALSE



# Four optional reading combinations with actual advisory lock identity checks.
# No caller-side locks; all calls exercise the modified production-shaped RPC.
run_sql <<'SQL'
DO $optional$
DECLARE
 v_item_id bigint; tank_id bigint; v_case integer; v_key text;
 v_before numeric; v_after numeric; v_hours numeric; v_at timestamptz;
 v_result record; v_replay record; v_lock record; v_actual boolean;
 v_expected_readings integer; v_fingerprint jsonb; v_replayed_fingerprint jsonb;
 v_scope_site bigint; v_scope_tenant bigint; v_message text;
BEGIN
 INSERT INTO public.generators(id,tenant_id,site_id,name,fuel_type,operating_hours)
 VALUES(31007,10,100,'Optional reading lock fixture','diesel',0);
 INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
 VALUES(10,'PR359-OPTIONAL-FUEL','Optional reading fixture','fuel','liter',0,1)
 RETURNING id INTO v_item_id;
 PERFORM * FROM public.powerhub_inventory_record_stock_movement(
  10,100,1,1,v_item_id,'adjustment_in',4,8,null,'Optional fixture','Disposable optional fuel stock','pr359-optional-stock-seed');
 INSERT INTO public.inventory_warehouses(tenant_id,site_id,code,name,location_type,generator_id,created_by_user_id)
 VALUES(10,100,'PR359-OPTIONAL-TANK','Optional fuel tank','generator_fuel_tank',31007,1)
 RETURNING id INTO tank_id;
 FOR v_case IN 0..3 LOOP
  v_key := 'pr359-optional-fill-'||v_case;
  v_at := now()+v_case*interval '1 second';
  v_before := CASE WHEN (v_case & 1)=1 THEN v_case::numeric END;
  v_after := CASE WHEN (v_case & 1)=1 THEN v_case::numeric+1 END;
  v_hours := CASE WHEN (v_case & 2)=2 THEN v_case::numeric+10 END;
  v_expected_readings := (CASE WHEN v_before IS NOT NULL THEN 2 ELSE 0 END)+(CASE WHEN v_hours IS NOT NULL THEN 1 ELSE 0 END);
  SELECT * INTO STRICT v_result FROM public.powerhub_inventory_record_fuel_fill(
   10,100,1,31007,v_item_id,1,tank_id,1,v_at,v_before,v_after,v_hours,'Optional matrix',null,v_key);
  IF v_result.replayed OR v_result.total_cost_amount IS DISTINCT FROM 8::numeric OR v_result.litres IS DISTINCT FROM 1::numeric THEN
   RAISE EXCEPTION 'optional fill result mismatch case %',v_case;
  END IF;
  -- The expected identities are calculated independently from the candidate loop.
  FOR v_lock IN SELECT * FROM (VALUES
   (hashtextextended('10:fuel-fill:'||v_key,0),true),
   (hashtextextended('10:fuel-reading:'||v_key||':level-before',0),v_before IS NOT NULL),
   (hashtextextended('10:fuel-reading:'||v_key||':level-after',0),v_before IS NOT NULL),
   (hashtextextended('10:fuel-reading:'||v_key||':operating-hours',0),v_hours IS NOT NULL)
  ) AS keys(lock_id,expected) LOOP
   SELECT EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=pg_backend_pid()
    AND l.locktype='advisory' AND l.granted AND l.objsubid=1
    AND l.classid::bigint=((v_lock.lock_id>>32)&4294967295::bigint)
    AND l.objid::bigint=(v_lock.lock_id&4294967295::bigint)) INTO v_actual;
   IF v_actual IS DISTINCT FROM v_lock.expected THEN
    RAISE EXCEPTION 'optional advisory lock mismatch case %, id %',v_case,v_lock.lock_id;
   END IF;
  END LOOP;
  IF (SELECT count(*) FROM public.generator_fuel_events e WHERE e.tenant_id=10 AND e.site_id=100
       AND e.generator_id=31007 AND e.operation_key=v_key AND e.level_before_liters IS NOT DISTINCT FROM v_before
       AND e.level_after_liters IS NOT DISTINCT FROM v_after AND e.operating_hours IS NOT DISTINCT FROM v_hours)<>1
   OR (SELECT count(*) FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100
       AND r.generator_id=31007 AND r.operation_key LIKE v_key||':%')<>v_expected_readings
   OR (v_before IS NOT NULL AND (SELECT count(*) FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100
       AND r.generator_id=31007 AND ((r.operation_key=v_key||':level-before' AND r.reading_value=v_before)
       OR (r.operation_key=v_key||':level-after' AND r.reading_value=v_after)))<>2)
   OR (v_hours IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100
       AND r.generator_id=31007 AND r.operation_key=v_key||':operating-hours' AND r.reading_value=v_hours))
   OR (SELECT count(*) FROM public.inventory_stock_movements m WHERE m.tenant_id=10 AND m.site_id=100
       AND m.item_id=v_item_id AND m.operation_key='fuel-fill:'||v_key||':issue' AND m.total_cost_amount=8)<>1
   OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=10 AND a.site_id=100 AND a.entity_type='generator_fuel_event'
       AND a.metadata->>'operationKey'=v_key)<>1
   OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=10 AND a.site_id=100 AND a.entity_type='generator_fuel_reading'
       AND a.metadata->>'operationKey' LIKE v_key||':%')<>v_expected_readings
   OR NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.site_id=100
       AND c.entity_type='fuel_events' AND c.entity_id=v_result.fuel_event_id::text AND c.change_type='upsert'
       AND c.row_data=public.powerhub_project_fuel_event_delta_row(10,100,v_result.fuel_event_id))
   OR EXISTS(SELECT 1 FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100
       AND r.generator_id=31007 AND r.operation_key LIKE v_key||':%' AND NOT EXISTS(
        SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.site_id=100
        AND c.entity_type='fuel_readings' AND c.entity_id=r.id::text AND c.change_type='upsert'
        AND c.row_data=public.powerhub_project_fuel_reading_delta_row(10,100,r.id)))
   THEN RAISE EXCEPTION 'optional business effects mismatch case %',v_case;
  END IF;
  SELECT jsonb_build_array(
    (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.generator_fuel_events x WHERE x.generator_id=31007),
    (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.generator_fuel_readings x WHERE x.generator_id=31007),
    (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.inventory_stock_movements x WHERE x.tenant_id=10 AND x.item_id=v_item_id),
    (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.audit_logs x WHERE x.tenant_id=10 AND x.metadata->>'operationKey' LIKE 'pr359-optional-fill-%'),
    (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.entity_type) FROM public.powerhub_sync_scope_state x WHERE x.tenant_id=10 AND x.site_id=100),
    (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.entity_type,x.cursor) FROM public.powerhub_sync_changes x WHERE x.tenant_id=10 AND x.site_id=100)
  ) INTO v_fingerprint;
  SELECT * INTO STRICT v_replay FROM public.powerhub_inventory_record_fuel_fill(
   10,100,1,31007,v_item_id,1,tank_id,1,v_at,v_before,v_after,v_hours,'Optional matrix',null,v_key);
  IF NOT v_replay.replayed OR v_replay.fuel_event_id IS DISTINCT FROM v_result.fuel_event_id
   OR v_replay.total_cost_amount IS DISTINCT FROM v_result.total_cost_amount THEN
   RAISE EXCEPTION 'optional replay mismatch case %',v_case;
  END IF;
  BEGIN
   PERFORM * FROM public.powerhub_inventory_record_fuel_fill(
    10,100,1,31007,v_item_id,1,tank_id,2,v_at,v_before,v_after,v_hours,'Optional matrix',null,v_key);
   RAISE EXCEPTION 'optional payload collision accepted';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
   GET STACKED DIAGNOSTICS v_message=MESSAGE_TEXT;
   IF v_message<>'IDEMPOTENCY_KEY_REUSED' THEN RAISE; END IF;
  END;
  SELECT jsonb_build_array(
    (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.generator_fuel_events x WHERE x.generator_id=31007),
    (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.generator_fuel_readings x WHERE x.generator_id=31007),
    (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.inventory_stock_movements x WHERE x.tenant_id=10 AND x.item_id=v_item_id),
    (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.id) FROM public.audit_logs x WHERE x.tenant_id=10 AND x.metadata->>'operationKey' LIKE 'pr359-optional-fill-%'),
    (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.entity_type) FROM public.powerhub_sync_scope_state x WHERE x.tenant_id=10 AND x.site_id=100),
    (SELECT jsonb_agg(to_jsonb(x) ORDER BY x.entity_type,x.cursor) FROM public.powerhub_sync_changes x WHERE x.tenant_id=10 AND x.site_id=100)
  ) INTO v_replayed_fingerprint;
  IF v_fingerprint IS DISTINCT FROM v_replayed_fingerprint THEN RAISE EXCEPTION 'optional replay changed durable effects case %',v_case; END IF;
 END LOOP;
 IF (SELECT count(*) FROM public.generator_fuel_events e WHERE e.generator_id=31007)<>4
 OR (SELECT count(*) FROM public.generator_fuel_readings r WHERE r.generator_id=31007)<>6
 OR (SELECT sum(CASE WHEN m.movement_type='adjustment_in' THEN m.quantity ELSE -m.quantity END)
     FROM public.inventory_stock_movements m WHERE m.tenant_id=10 AND m.site_id=100 AND m.item_id=v_item_id) IS DISTINCT FROM 0::numeric
 OR NOT EXISTS(SELECT 1 FROM public.generators g WHERE g.id=31007 AND g.fuel_level_liters=4 AND g.operating_hours=13)
 THEN RAISE EXCEPTION 'optional aggregate effects mismatch'; END IF;
 -- A mismatched generator tenant/site must be rejected before any mutation.
 -- This is an RPC guard assertion, not full authenticated multi-tenant proof.
 FOR v_case IN 0..1 LOOP
  v_scope_tenant := CASE WHEN v_case=0 THEN 11 ELSE 10 END;
  v_scope_site := CASE WHEN v_case=0 THEN 100 ELSE 101 END;
  BEGIN
   PERFORM * FROM public.powerhub_inventory_record_fuel_fill(
    v_scope_tenant,v_scope_site,1,31007,v_item_id,1,tank_id,1,now(),null,null,null,null,null,'pr359-optional-scope-'||v_case);
   RAISE EXCEPTION 'mismatched generator scope accepted';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
   GET STACKED DIAGNOSTICS v_message=MESSAGE_TEXT;
   IF v_message<>'FUEL_GENERATOR_OUT_OF_SCOPE' THEN RAISE; END IF;
  END;
 END LOOP;
 IF EXISTS(SELECT 1 FROM public.generator_fuel_events e WHERE e.operation_key LIKE 'pr359-optional-scope-%')
 OR EXISTS(SELECT 1 FROM public.inventory_stock_movements m WHERE m.operation_key LIKE 'fuel-fill:pr359-optional-scope-%')
 OR EXISTS(SELECT 1 FROM public.audit_logs a WHERE a.metadata->>'operationKey' LIKE 'pr359-optional-scope-%')
 THEN RAISE EXCEPTION 'scope rejection leaked effects'; END IF;
END $optional$;
SQL
echo PR359_REAL_FUEL_INTEGRATED_OPTIONAL_LOCK_MATRIX_PASS
echo PR359_REAL_FUEL_INTEGRATED_SCOPE_GUARD_PASS


# Characterize committed replay waiting on a derived key, without business writes.
replay_before="$(derived_fingerprint)"
coproc WRITER { run_sql 2>"$tmp/integrated-replay-a.err"; }
a_pid="$WRITER_PID"; a_in="${WRITER[1]}"; a_out="${WRITER[0]}"
printf '%s\n' "SET application_name='pr359_integrated_replay_a';" "SET statement_timeout='30s';" 'BEGIN;' "SELECT 'DERIVED_LOCK_HELD' FROM (SELECT pg_advisory_xact_lock(hashtextextended('10:fuel-reading:pr359-integrated-key-fill:level-before',0))) q;" >&"$a_in"
IFS= read -r -t 20 replay_lock <&"$a_out"
[[ "$replay_lock" == DERIVED_LOCK_HELD ]]
{
 printf '%s\n' "SET application_name='pr359_integrated_replay_b';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$derived_fill" 'COMMIT;'
} | run_sql >"$tmp/integrated-replay-b.out" 2>"$tmp/integrated-replay-b.err" &
b_pid="$!"
blocked=0
for i in $(seq 1 100); do
 n="$(run_sql <<'SQL'
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE a.datname=current_database() AND b.datname=current_database()
 AND a.application_name='pr359_integrated_replay_a' AND b.application_name='pr359_integrated_replay_b'
 AND b.wait_event_type='Lock' AND b.wait_event='advisory'
 AND EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=b.pid AND l.locktype='advisory' AND NOT l.granted AND l.objsubid=1
 AND l.classid::bigint=((hashtextextended('10:fuel-reading:pr359-integrated-key-fill:level-before',0)>>32)&4294967295::bigint)
 AND l.objid::bigint=(hashtextextended('10:fuel-reading:pr359-integrated-key-fill:level-before',0)&4294967295::bigint));
SQL
)"
 if [[ "$n" == 1 ]]; then blocked=1; break; fi
 sleep 0.1
done
[[ "$blocked" == 1 ]] || { cat "$tmp/integrated-replay-a.err" "$tmp/integrated-replay-b.err" >&2; exit 1; }
[[ "$(derived_fingerprint)" == "$replay_before" ]]
printf '%s\n' 'ROLLBACK;' '\q' >&"$a_in"
if ! wait "$a_pid"; then cat "$tmp/integrated-replay-a.err" >&2; exit 1; fi
a_pid=''
if ! wait "$b_pid"; then cat "$tmp/integrated-replay-b.err" >&2; exit 1; fi
b_pid=''
[[ "$(cat "$tmp/integrated-replay-b.out")" == "$derived_id|true" ]]
[[ "$(derived_fingerprint)" == "$replay_before" ]]
echo PR359_REAL_FUEL_INTEGRATED_COMMITTED_REPLAY_DERIVED_WAIT_CHARACTERIZED_PASS

mixed_seed="$(run_sql <<'SQL'
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
VALUES(10,'PR359-INTEGRATED-STOCK-MIXED','Fuel stock mixed fixture','fuel','liter',0,1) RETURNING id \gset
SELECT movement_id FROM public.powerhub_inventory_record_stock_movement(10,100,1,1,:id,'adjustment_in',3,8,null,'PR359-MIXED','Disposable stock','pr359-integrated-stock-mixed-seed') \gset
SELECT :id;
SQL
)"
[[ "$mixed_seed" =~ ^[1-9][0-9]*$ ]] || exit 1
mixed_fuel="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31006,$mixed_seed,1,$derived_tank,2,('$occurred'::timestamptz+interval '12 seconds'),4,5,12,'Mixed fill',null,'pr359-integrated-stock-mixed-fill');"
mixed_out="SELECT movement_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_stock_movement(10,100,1,1,$mixed_seed,'adjustment_out',2,null,null,'PR359-MIXED','Mixed stock out','pr359-integrated-stock-mixed-out');"
# Stock adjustment first rolls back; waiting fill must read the restored stock.
mixed_pair "$mixed_out" "$mixed_fuel" ROLLBACK success
mixed_fuel_id="${mixed_b%%|*}"
# The committed fill leaves one litre; another two-litre adjustment must fail.
if printf '%s\n' "$mixed_out" | run_sql >"$tmp/mixed-rejected.out" 2>"$tmp/mixed-rejected.err"; then
 echo 'unexpected successful stock adjustment after fill' >&2; exit 1
fi
grep -q 'P0001:.*INSUFFICIENT_STOCK' "$tmp/mixed-rejected.err"
mixed_verify() {
 run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND fuel_item_id=$mixed_seed AND id=$mixed_fuel_id AND operation_key='pr359-integrated-stock-mixed-fill' AND total_cost_amount=16)<>1
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$mixed_seed)<>2
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$mixed_seed AND movement_type='fuel_consumption' AND quantity=2 AND total_cost_amount=16)<>1
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND warehouse_id=1 AND item_id=$mixed_seed) IS DISTINCT FROM 1::numeric
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN total_cost_amount ELSE -total_cost_amount END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND warehouse_id=1 AND item_id=$mixed_seed) IS DISTINCT FROM 8::numeric
 OR (SELECT count(*) FROM public.audit_logs WHERE tenant_id=10 AND site_id=100 AND entity_type='generator_fuel_event' AND action='create' AND metadata->>'operationKey'='pr359-integrated-stock-mixed-fill')<>1
 OR (SELECT count(*) FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=100 AND entity_type='fuel_events' AND entity_id='$mixed_fuel_id' AND change_type='upsert' AND row_data=public.powerhub_project_fuel_event_delta_row(10,100,$mixed_fuel_id))<>1
 THEN RAISE EXCEPTION 'mixed fuel/stock effect mismatch'; END IF;
END \$verify\$;
SQL
}
mixed_verify
echo PR359_REAL_FUEL_INTEGRATED_STOCK_SHARED_LOCK_ROLLBACK_PASS
[[ "$(printf '%s\n' "$mixed_fuel" | run_sql)" == "$mixed_fuel_id|true" ]]
mixed_verify
echo PR359_REAL_FUEL_INTEGRATED_STOCK_REPLAY_STABLE_EFFECTS_PASS

# Independent item: committed fuel fill wins over a simultaneously waiting adjustment.
mixed_seed2="$(run_sql <<'SQL'
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
VALUES(10,'PR359-INTEGRATED-STOCK-COMMIT','Fuel stock commit fixture','fuel','liter',0,1) RETURNING id \gset
SELECT movement_id FROM public.powerhub_inventory_record_stock_movement(10,100,1,1,:id,'adjustment_in',3,8,null,'PR359-MIXED','Disposable stock','pr359-integrated-stock-commit-seed') \gset
SELECT :id;
SQL
)"
[[ "$mixed_seed2" =~ ^[1-9][0-9]*$ ]] || exit 1
mixed_fuel2="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31006,$mixed_seed2,1,$derived_tank,2,('$occurred'::timestamptz+interval '13 seconds'),5,6,13,'Mixed fill commit',null,'pr359-integrated-stock-commit-fill');"
mixed_out2="SELECT movement_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_stock_movement(10,100,1,1,$mixed_seed2,'adjustment_out',2,null,null,'PR359-MIXED','Mixed stock out','pr359-integrated-stock-commit-out');"
mixed_pair "$mixed_fuel2" "$mixed_out2" COMMIT insufficient
mixed_fuel_id2="${mixed_a%%|*}"
run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=10 AND site_id=100 AND fuel_item_id=$mixed_seed2 AND id=$mixed_fuel_id2 AND total_cost_amount=16)<>1
 OR (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND item_id=$mixed_seed2)<>2
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND warehouse_id=1 AND item_id=$mixed_seed2) IS DISTINCT FROM 1::numeric
 OR (SELECT sum(CASE WHEN movement_type='adjustment_in' THEN total_cost_amount ELSE -total_cost_amount END) FROM public.inventory_stock_movements WHERE tenant_id=10 AND site_id=100 AND warehouse_id=1 AND item_id=$mixed_seed2) IS DISTINCT FROM 8::numeric
 OR (SELECT count(*) FROM public.powerhub_sync_changes WHERE tenant_id=10 AND site_id=100 AND entity_type='fuel_events' AND entity_id='$mixed_fuel_id2' AND change_type='upsert' AND row_data=public.powerhub_project_fuel_event_delta_row(10,100,$mixed_fuel_id2))<>1
 THEN RAISE EXCEPTION 'mixed committed stock contention effect mismatch'; END IF;
END \$verify\$;
SQL
echo PR359_REAL_FUEL_INTEGRATED_STOCK_CONCURRENT_OVERSPEND_REJECTED_PASS
echo PR359_REAL_FUEL_INTEGRATED_STOCK_GLOBAL_LOCK_ORDER_APPROVED=FALSE


run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id=31006
    AND ((r.operation_key='pr359-integrated-stock-mixed-fill:level-before' AND r.reading_value=4)
      OR (r.operation_key='pr359-integrated-stock-mixed-fill:level-after' AND r.reading_value=5)
      OR (r.operation_key='pr359-integrated-stock-mixed-fill:operating-hours' AND r.reading_value=12)
      OR (r.operation_key='pr359-integrated-stock-commit-fill:level-before' AND r.reading_value=5)
      OR (r.operation_key='pr359-integrated-stock-commit-fill:level-after' AND r.reading_value=6)
      OR (r.operation_key='pr359-integrated-stock-commit-fill:operating-hours' AND r.reading_value=13)))<>6
 OR NOT EXISTS(SELECT 1 FROM public.generators g WHERE g.id=31006 AND g.fuel_level_liters=6 AND g.operating_hours=13)
 OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=10 AND a.site_id=100 AND a.entity_type='generator_fuel_reading' AND a.metadata->>'operationKey' LIKE 'pr359-integrated-stock-%')<>6
 OR EXISTS(SELECT 1 FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id=31006
    AND r.operation_key LIKE 'pr359-integrated-stock-%' AND NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c
     WHERE c.tenant_id=r.tenant_id AND c.site_id=r.site_id AND c.entity_type='fuel_readings'
       AND c.entity_id=r.id::text AND c.change_type='upsert' AND c.row_data=public.powerhub_project_fuel_reading_delta_row(r.tenant_id,r.site_id,r.id)))
 THEN RAISE EXCEPTION 'integrated measured stock contention effects mismatch'; END IF;
END \$verify\$;
SQL
mixed_verify
integrated_stock_after="$(derived_fingerprint)"
[[ "$(printf '%s\n' "$mixed_fuel" | run_sql)" == "$mixed_fuel_id|true" ]]
[[ "$(printf '%s\n' "$mixed_fuel2" | run_sql)" == "$mixed_fuel_id2|true" ]]
[[ "$(derived_fingerprint)" == "$integrated_stock_after" ]]
echo PR359_REAL_FUEL_INTEGRATED_MEASURED_STOCK_DELTA_REPLAY_PASS


# Combine the actual versioned D4 guard with the actual fuel RPC candidate.
# The review table/close status writer are deliberately minimal fixture only.
# This is a source-guard concurrency proof, NOT real financial close acceptance.
run_sql <<'SQL'
DO $guard$ BEGIN
 IF current_database()<>'maintenance_phase_c_test'
 OR to_regclass('public.financial_accrual_period_reviews') IS NOT NULL
 OR to_regprocedure('public.powerhub_financial_accrual_guard_d4_sources()') IS NOT NULL
 THEN RAISE EXCEPTION 'isolated D4 composition fixture required'; END IF;
END $guard$;
CREATE TABLE public.financial_accrual_period_reviews (
 tenant_id bigint NOT NULL, site_id bigint NOT NULL, period text NOT NULL,
 status text NOT NULL, PRIMARY KEY(tenant_id,site_id,period)
);
SQL
# Extract exactly the first versioned function body; do not install unrelated payroll triggers.
sed -n '1,/^\$guard\$;/p' supabase/migrations/20261114130000_powerhub_financial_d4_operational_source_period_guard.sql >"$tmp/d4-source-guard.sql"
grep -q '^\$guard\$;$' "$tmp/d4-source-guard.sql"
run_sql <"$tmp/d4-source-guard.sql"
run_sql <<'SQL'
CREATE TRIGGER d4_accrual_inventory_movements_guard
 BEFORE INSERT OR UPDATE OR DELETE ON public.inventory_stock_movements
 FOR EACH ROW EXECUTE FUNCTION public.powerhub_financial_accrual_guard_d4_sources();
SQL
d4_item="$(run_sql <<'SQL'
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
VALUES(10,'PR359-INTEGRATED-D4','D4 fuel fixture','fuel','liter',0,1) RETURNING id \gset
SELECT movement_id FROM public.powerhub_inventory_record_stock_movement(10,100,1,1,:id,'adjustment_in',3,8,null,'D4 fixture','Disposable D4 seed','pr359-integrated-d4-seed') \gset
SELECT :id;
SQL
)"
[[ "$d4_item" =~ ^[1-9][0-9]*$ ]]
d4_at="('$occurred'::timestamptz+interval '14 seconds')"
d4_period="$(printf '%s\n' "SELECT to_char($d4_at AT TIME ZONE 'Asia/Gaza','YYYY-MM');" | run_sql)"
[[ "$d4_period" =~ ^[0-9]{4}-[0-9]{2}$ ]]
d4_fingerprint() {
 run_sql <<SQL
SELECT md5(jsonb_build_array(
 (SELECT to_jsonb(g) FROM public.generators g WHERE id=31006),
 (SELECT jsonb_agg(to_jsonb(m) ORDER BY m.id) FROM public.inventory_stock_movements m WHERE tenant_id=10 AND site_id=100 AND item_id=$d4_item),
 (SELECT jsonb_agg(to_jsonb(e) ORDER BY e.id) FROM public.generator_fuel_events e WHERE tenant_id=10 AND site_id=100 AND generator_id=31006),
 (SELECT jsonb_agg(to_jsonb(r) ORDER BY r.id) FROM public.generator_fuel_readings r WHERE tenant_id=10 AND site_id=100 AND generator_id=31006),
 (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.id) FROM public.audit_logs a WHERE tenant_id=10 AND site_id=100 AND metadata->>'operationKey' LIKE 'pr359-integrated-d4-%'),
 (SELECT jsonb_agg(to_jsonb(s) ORDER BY s.entity_type) FROM public.powerhub_sync_scope_state s WHERE tenant_id=10 AND site_id=100),
 (SELECT jsonb_agg(to_jsonb(c) ORDER BY c.entity_type,c.cursor) FROM public.powerhub_sync_changes c WHERE tenant_id=10 AND site_id=100)
)::text);
SQL
}
d4_pair() {
 local finish="$1" key="$2" fill n blocked=0 status=0
 fill="SELECT fuel_event_id::text||'|'||replayed::text FROM public.powerhub_inventory_record_fuel_fill(10,100,1,31006,$d4_item,1,$derived_tank,1,$d4_at,6,7,14,'D4 fixture',null,'$key');"
 coproc WRITER { run_sql 2>"$tmp/d4-a.err"; }
 a_pid="$WRITER_PID"
 local a_in="${WRITER[1]}" a_out="${WRITER[0]}"
 printf '%s\n' "SET application_name='pr359_d4_close_fixture';" "SET statement_timeout='30s';" 'BEGIN;' "SELECT pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:10:100:$d4_period',0));" "INSERT INTO public.financial_accrual_period_reviews VALUES(10,100,'$d4_period','locked');" "SELECT 'CLOSE_HELD';" >&"$a_in"
 IFS= read -r -t 20 n <&"$a_out"
 [[ -z "$n" ]]
 IFS= read -r -t 20 n <&"$a_out"
 [[ "$n" == CLOSE_HELD ]]
 local before="$(d4_fingerprint)"
 {
  printf '%s\n' "SET application_name='pr359_d4_fuel_candidate';" "SET statement_timeout='30s';" "SET lock_timeout='20s';" 'BEGIN;' "$fill" 'COMMIT;'
 } | run_sql >"$tmp/d4-b.out" 2>"$tmp/d4-b.err" &
 b_pid="$!"
 for i in $(seq 1 100); do
  n="$(run_sql <<SQL
SELECT count(*) FROM pg_stat_activity b JOIN pg_stat_activity a ON a.pid=ANY(pg_blocking_pids(b.pid))
WHERE a.datname=current_database() AND b.datname=current_database()
 AND a.application_name='pr359_d4_close_fixture' AND b.application_name='pr359_d4_fuel_candidate'
 AND b.wait_event_type='Lock' AND b.wait_event='advisory'
 AND EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=b.pid AND l.locktype='advisory' AND NOT l.granted AND l.objsubid=1
 AND l.classid::bigint=((hashtextextended('powerhub:accrual-period:10:100:$d4_period',0)>>32)&4294967295::bigint)
 AND l.objid::bigint=(hashtextextended('powerhub:accrual-period:10:100:$d4_period',0)&4294967295::bigint));
SQL
)"
  if [[ "$n" == 1 ]]; then blocked=1; break; fi
  sleep 0.1
 done
 [[ "$blocked" == 1 ]] || { cat "$tmp/d4-a.err" "$tmp/d4-b.err" >&2; exit 1; }
 [[ "$(d4_fingerprint)" == "$before" ]]
 printf '%s\n' "$finish;" '\q' >&"$a_in"
 if ! wait "$a_pid"; then cat "$tmp/d4-a.err" >&2; exit 1; fi
 a_pid=''
 if wait "$b_pid"; then :; else status=$?; fi
 b_pid=''
 if [[ "$finish" == COMMIT ]]; then
  [[ "$status" != 0 ]] && grep -q '22023:.*D4_ACCRUAL_SOURCE_PERIOD_LOCKED' "$tmp/d4-b.err" || { cat "$tmp/d4-b.err" >&2; exit 1; }
  [[ "$(d4_fingerprint)" == "$before" ]]
  echo PR359_REAL_FUEL_INTEGRATED_D4_GUARD_COMMIT_REJECT_PASS
 else
  [[ "$status" == 0 ]] || { cat "$tmp/d4-b.err" >&2; exit 1; }
  local result="$(cat "$tmp/d4-b.out")"
  [[ "$result" =~ ^[1-9][0-9]*\|false$ ]]
  local id="${result%%|*}"
  run_sql <<SQL
DO \$verify\$ BEGIN
 IF (SELECT count(*) FROM public.generator_fuel_events e WHERE e.id=$id AND e.tenant_id=10 AND e.site_id=100 AND e.total_cost_amount=8 AND e.operation_key='$key')<>1
 OR (SELECT count(*) FROM public.inventory_stock_movements m WHERE m.tenant_id=10 AND m.site_id=100 AND m.item_id=$d4_item)<>2
 OR (SELECT count(*) FROM public.generator_fuel_readings r WHERE r.tenant_id=10 AND r.site_id=100 AND r.generator_id=31006 AND r.operation_key LIKE '$key:%')<>3
 OR NOT EXISTS(SELECT 1 FROM public.generators g WHERE g.id=31006 AND g.fuel_level_liters=7 AND g.operating_hours=14)
 OR (SELECT count(*) FROM public.audit_logs a WHERE a.tenant_id=10 AND a.site_id=100 AND a.entity_type='generator_fuel_event' AND a.metadata->>'operationKey'='$key')<>1
 OR NOT EXISTS(SELECT 1 FROM public.powerhub_sync_changes c WHERE c.tenant_id=10 AND c.site_id=100 AND c.entity_type='fuel_events' AND c.entity_id='$id' AND c.row_data=public.powerhub_project_fuel_event_delta_row(10,100,$id))
 THEN RAISE EXCEPTION 'D4 fuel committed effects mismatch'; END IF;
END \$verify\$;
SQL
  local after="$(d4_fingerprint)"
  [[ "$(printf '%s\n' "$fill" | run_sql)" == "$id|true" ]]
  [[ "$(d4_fingerprint)" == "$after" ]]
  echo PR359_REAL_FUEL_INTEGRATED_D4_GUARD_ROLLBACK_REPLAY_PASS
 fi
}
d4_pair ROLLBACK pr359-integrated-d4-rollback
d4_pair COMMIT pr359-integrated-d4-commit
run_sql <<'SQL'
DROP TRIGGER d4_accrual_inventory_movements_guard ON public.inventory_stock_movements;
DROP FUNCTION public.powerhub_financial_accrual_guard_d4_sources();
DROP TABLE public.financial_accrual_period_reviews;
SQL
echo PR359_REAL_FUEL_FULL_FINANCIAL_CLOSE_APPROVED=FALSE

run_sql < "$tmp/fill-original.sql"
[[ "$(printf '%s\n' "$fill_metadata_sql" | run_sql)" == "$fill_metadata_before" ]]
run_sql <<'SQL' > "$tmp/fill-restored.sql"
SELECT pg_get_functiondef('public.powerhub_inventory_record_fuel_fill(bigint,bigint,bigint,bigint,bigint,bigint,bigint,numeric,timestamptz,numeric,numeric,numeric,text,text,text)'::regprocedure)||';';
SQL
cmp "$tmp/fill-original.sql" "$tmp/fill-restored.sql"
echo PR359_REAL_FUEL_INTEGRATED_DEFINITION_RESTORED_PASS

# Run independent producer fixtures only after the original fuel body is restored.
bash supabase/tests/pr359_delta_producer_concurrency.sh
