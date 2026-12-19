\set ON_ERROR_STOP on

-- Source-level PostgreSQL 17 evidence with real inventory RPCs and independent
-- backends. No production access, test-level substitute lock, or global claim.
do $boundary$
begin
  if current_database() <> 'inventory_purchase_receiving_test' then
    raise exception 'STOCKTAKE_POST_RACE_REQUIRES_DISPOSABLE_DATABASE';
  end if;
end;
$boundary$;
create extension if not exists dblink;

create function pg_temp.prepare_stocktake_post_race(p_outcome text) returns bigint
language plpgsql as $prepare$
declare
  v_warehouse bigint;
  v_stocktake bigint;
  v_diesel bigint;
  v_line record;
begin
  select id into strict v_warehouse from public.inventory_warehouses
    where tenant_id=10 and site_id=100 and code='FIXED-TANK-WF-01' and is_active;
  select id into strict v_diesel from public.inventory_items
    where tenant_id=10 and sku='DSL-01' and is_active;
  -- Other inventory contracts can exhaust this tank. Create a known opening
  -- quantity through the same real movement RPC before taking each snapshot.
  if not exists(select 1 from public.powerhub_inventory_record_stock_movement(
      10,100,1,v_warehouse,v_diesel,'adjustment_in',3,6,null,
      'RACE-PREPARE','Stock for disposable concurrency trial','stocktake-post-race:seed:'||p_outcome)
      where movement_id is not null) then
    raise exception 'STOCKTAKE_POST_RACE_SEED_FAILED';
  end if;
  select stocktake_id into strict v_stocktake
    from public.powerhub_inventory_create_stocktake(
      10,100,1,v_warehouse,'Post while stock movement is pending',
      'Disposable two-session fixture','stocktake-post-race:'||p_outcome);
  if not exists(select 1 from public.inventory_stocktake_lines
      where tenant_id=10 and stocktake_id=v_stocktake and item_id=v_diesel and system_quantity>=1) then
    raise exception 'STOCKTAKE_POST_RACE_FIXTURE_HAS_NO_ISSUABLE_STOCK';
  end if;
  for v_line in
    select item_id,system_quantity,system_unit_cost from public.inventory_stocktake_lines
      where tenant_id=10 and stocktake_id=v_stocktake order by item_id
  loop
    perform * from public.powerhub_inventory_record_stocktake_count(
      10,100,1,v_stocktake,v_line.item_id,
      v_line.system_quantity+case when v_line.item_id=v_diesel then 1 else 0 end,
      v_line.system_unit_cost,'Physically counted inventory',
      'stocktake-post-race:count:'||p_outcome||':'||v_line.item_id);
  end loop;
  if not exists(select 1 from public.powerhub_inventory_submit_stocktake(10,100,1,v_stocktake)
      where status='submitted' and variance_count=1 and not replayed) then
    raise exception 'STOCKTAKE_POST_RACE_SUBMIT_FAILED';
  end if;
  return v_stocktake;
end;
$prepare$;

create function pg_temp.run_stocktake_post_race(p_stocktake bigint,p_outcome text) returns text
language plpgsql as $run$
declare
  v_warehouse bigint;
  v_diesel bigint;
  v_writer_pid integer;
  v_poster_pid integer;
  v_writer_key text:='stocktake-post-race:issue:'||p_outcome;
  v_post_key text:='stocktake:'||p_stocktake||':item:';
  v_writer_movement bigint;
  v_waited boolean:=false;
  v_status text;
  v_count integer;
  v_replayed boolean;
  v_audit integer;
  v_post_moves integer;
  v_issues integer;
  v_conn text:='host=/var/run/postgresql dbname='||current_database()||' user='||current_user;
begin
  if p_outcome not in ('commit','rollback') then raise exception 'Invalid fixture outcome'; end if;
  select warehouse_id into strict v_warehouse from public.inventory_stocktakes
    where tenant_id=10 and site_id=100 and id=p_stocktake and status='submitted';
  select id into strict v_diesel from public.inventory_items where tenant_id=10 and sku='DSL-01';
  perform dblink_connect('stock_writer',v_conn);
  perform dblink_connect('stock_poster',v_conn);
  select pid into strict v_writer_pid from dblink('stock_writer','select pg_backend_pid()') as r(pid integer);
  select pid into strict v_poster_pid from dblink('stock_poster','select pg_backend_pid()') as r(pid integer);
  if v_writer_pid=v_poster_pid then raise exception 'Expected separate PostgreSQL backends'; end if;
  perform dblink_exec('stock_writer','begin');
  perform dblink_exec('stock_writer','set local statement_timeout = ''12s''');
  perform dblink_exec('stock_poster','set statement_timeout = ''12s''');
  select movement_id into strict v_writer_movement
    from dblink('stock_writer',format(
      'select movement_id from public.powerhub_inventory_record_stock_movement(10,100,1,%s,%s,%L,1,null,null,%L,%L,%L)',
      v_warehouse,v_diesel,'issue','RACE-ISSUE','Pending stock movement',v_writer_key)) as r(movement_id bigint);
  if v_writer_movement is null or exists(select 1 from public.inventory_stock_movements where id=v_writer_movement)
    then raise exception 'STOCKTAKE_POST_RACE_EXPECTED_UNCOMMITTED_ISSUE'; end if;
  if dblink_send_query('stock_poster',format(
      'select status,posted_movement_count,replayed from public.powerhub_inventory_post_stocktake(10,100,1,%s)',p_stocktake))<>1
    then raise exception 'STOCKTAKE_POST_RACE_DISPATCH_FAILED'; end if;
  for n in 1..100 loop
    v_waited:=v_writer_pid=any(pg_blocking_pids(v_poster_pid));
    exit when v_waited or dblink_is_busy('stock_poster')=0;
    perform pg_sleep(0.05);
  end loop;
  if not v_waited then raise exception 'STOCKTAKE_POST_RACE_DID_NOT_WAIT_FOR_REAL_STOCK_WRITER'; end if;
  perform dblink_exec('stock_writer',upper(p_outcome));

  select status,posted_movement_count,replayed into v_status,v_count,v_replayed
    from dblink_get_result('stock_poster',false) as r(status text,posted_movement_count integer,replayed boolean);
  if p_outcome='commit' then
    if found or split_part(dblink_error_message('stock_poster'),chr(10),1)
        !~ '^ERROR:[[:space:]]+STOCKTAKE_STOCK_CHANGED_DURING_COUNT[[:space:]]*$' then
      raise exception 'STOCKTAKE_POST_RACE_EXPECTED_STALE_SNAPSHOT: %',dblink_error_message('stock_poster');
    end if;
  elsif not found or (v_status,v_count,v_replayed) is distinct from ('posted'::text,1,false) then
    raise exception 'STOCKTAKE_POST_RACE_EXPECTED_POST: %',dblink_error_message('stock_poster');
  end if;
  perform dblink_disconnect('stock_writer');
  perform dblink_disconnect('stock_poster');

  select status into strict v_status from public.inventory_stocktakes where id=p_stocktake;
  select count(*) into v_audit from public.audit_logs
    where tenant_id=10 and site_id=100 and entity_type='inventory_stocktake'
      and entity_id=p_stocktake::text and action='post';
  select count(*) into v_issues from public.inventory_stock_movements where tenant_id=10 and operation_key=v_writer_key;
  select count(*) into v_post_moves from public.inventory_stock_movements
    where tenant_id=10 and operation_key=v_post_key||v_diesel and movement_type='adjustment_in' and quantity=1;
  if p_outcome='commit' then
    if (v_status,v_issues,v_post_moves,v_audit) is distinct from ('submitted'::text,1,0,0)
      or exists(select 1 from public.inventory_stocktake_lines where stocktake_id=p_stocktake and posted_movement_id is not null)
    then raise exception 'STOCKTAKE_POST_RACE_STALE_POST_SIDE_EFFECT'; end if;
    perform * from public.powerhub_inventory_cancel_stocktake(10,100,1,p_stocktake,'Cancel stale race snapshot');
  else
    if (v_status,v_issues,v_post_moves,v_audit) is distinct from ('posted'::text,0,1,1)
      or not exists(select 1 from public.powerhub_inventory_post_stocktake(10,100,1,p_stocktake)
          where status='posted' and posted_movement_count=1 and replayed)
    then raise exception 'STOCKTAKE_POST_RACE_ROLLBACK_OR_REPLAY_MISMATCH'; end if;
  end if;
  return 'PR359_CBA_STOCKTAKE_STOCK_WRITER_'||upper(p_outcome)||'_PASS';
end;
$run$;

select pg_temp.prepare_stocktake_post_race('commit') as stocktake_commit \gset
select pg_temp.run_stocktake_post_race(:stocktake_commit,'commit');
select pg_temp.prepare_stocktake_post_race('rollback') as stocktake_rollback \gset
select pg_temp.run_stocktake_post_race(:stocktake_rollback,'rollback');

-- Reverse the order: stocktake posts first in an open transaction. The issue
-- requests exactly the post-adjustment balance, so it can only proceed if it
-- waits for the poster and reads the correct committed quantity after waiting.
create function pg_temp.run_stocktake_poster_first(p_stocktake bigint,p_outcome text) returns text
language plpgsql as $reverse$
declare
  v_warehouse bigint;
  v_diesel bigint;
  v_issue_quantity numeric;
  v_writer_pid integer;
  v_poster_pid integer;
  v_writer_key text:='stocktake-poster-first:issue:'||p_outcome;
  v_post_key text;
  v_writer_movement bigint;
  v_status text;
  v_waited boolean:=false;
  v_audit integer;
  v_issues integer;
  v_adjustments integer;
  v_conn text:='host=/var/run/postgresql dbname='||current_database()||' user='||current_user;
begin
  if p_outcome not in ('commit','rollback') then raise exception 'Invalid fixture outcome'; end if;
  select st.warehouse_id,l.item_id,l.system_quantity+1
    into strict v_warehouse,v_diesel,v_issue_quantity
    from public.inventory_stocktakes st
    join public.inventory_stocktake_lines l on l.tenant_id=st.tenant_id and l.stocktake_id=st.id
    join public.inventory_items i on i.tenant_id=l.tenant_id and i.id=l.item_id and i.sku='DSL-01'
    where st.tenant_id=10 and st.site_id=100 and st.id=p_stocktake and st.status='submitted';
  v_post_key:='stocktake:'||p_stocktake||':item:'||v_diesel;

  perform dblink_connect('stock_writer',v_conn);
  perform dblink_connect('stock_poster',v_conn);
  select pid into strict v_writer_pid from dblink('stock_writer','select pg_backend_pid()') as r(pid integer);
  select pid into strict v_poster_pid from dblink('stock_poster','select pg_backend_pid()') as r(pid integer);
  if v_writer_pid=v_poster_pid then raise exception 'Expected separate PostgreSQL backends'; end if;
  perform dblink_exec('stock_poster','begin');
  perform dblink_exec('stock_poster','set local statement_timeout = ''12s''');
  perform dblink_exec('stock_writer','set statement_timeout = ''12s''');
  if not exists(select 1 from dblink('stock_poster',format(
      'select status,posted_movement_count,replayed from public.powerhub_inventory_post_stocktake(10,100,1,%s)',
      p_stocktake)) as r(status text,posted_movement_count integer,replayed boolean)
      where status='posted' and posted_movement_count=1 and not replayed)
    or exists(select 1 from public.inventory_stock_movements where tenant_id=10 and operation_key=v_post_key)
  then raise exception 'STOCKTAKE_POSTER_FIRST_EXPECTED_UNCOMMITTED_POST'; end if;
  if dblink_send_query('stock_writer',format(
      'select movement_id from public.powerhub_inventory_record_stock_movement(10,100,1,%s,%s,%L,%L,null,null,%L,%L,%L)',
      v_warehouse,v_diesel,'issue',v_issue_quantity,'POSTER-FIRST','Issue depends on committed count',v_writer_key))<>1
  then raise exception 'STOCKTAKE_POSTER_FIRST_DISPATCH_FAILED'; end if;
  for n in 1..100 loop
    v_waited:=v_poster_pid=any(pg_blocking_pids(v_writer_pid));
    exit when v_waited or dblink_is_busy('stock_writer')=0;
    perform pg_sleep(0.05);
  end loop;
  if not v_waited then raise exception 'STOCKTAKE_POSTER_FIRST_WRITER_DID_NOT_WAIT_FOR_POST'; end if;
  perform dblink_exec('stock_poster',upper(p_outcome));

  select movement_id into v_writer_movement
    from dblink_get_result('stock_writer',false) as r(movement_id bigint);
  if p_outcome='rollback' then
    if found or split_part(dblink_error_message('stock_writer'),chr(10),1)
        !~ '^ERROR:[[:space:]]+INSUFFICIENT_STOCK[[:space:]]*$' then
      raise exception 'STOCKTAKE_POSTER_FIRST_EXPECTED_INSUFFICIENT_STOCK: %',dblink_error_message('stock_writer');
    end if;
  elsif not found or v_writer_movement is null then
    raise exception 'STOCKTAKE_POSTER_FIRST_EXPECTED_ISSUE: %',dblink_error_message('stock_writer');
  end if;
  perform dblink_disconnect('stock_writer');
  perform dblink_disconnect('stock_poster');

  select status into strict v_status from public.inventory_stocktakes where id=p_stocktake;
  select count(*) into v_audit from public.audit_logs
    where tenant_id=10 and site_id=100 and entity_type='inventory_stocktake'
      and entity_id=p_stocktake::text and action='post';
  select count(*) into v_issues from public.inventory_stock_movements
    where tenant_id=10 and operation_key=v_writer_key;
  select count(*) into v_adjustments from public.inventory_stock_movements
    where tenant_id=10 and operation_key=v_post_key;
  if p_outcome='commit' then
    if (v_status,v_issues,v_adjustments,v_audit) is distinct from ('posted'::text,1,1,1)
      or not exists(select 1 from public.inventory_stock_movements
          where id=v_writer_movement and tenant_id=10 and site_id=100 and warehouse_id=v_warehouse
            and item_id=v_diesel and operation_key=v_writer_key and movement_type='issue' and quantity=v_issue_quantity)
    then raise exception 'STOCKTAKE_POSTER_FIRST_COMMIT_EFFECT_MISMATCH'; end if;
  else
    if (v_status,v_issues,v_adjustments,v_audit) is distinct from ('submitted'::text,0,0,0)
      or exists(select 1 from public.inventory_stocktake_lines where stocktake_id=p_stocktake and posted_movement_id is not null)
    then raise exception 'STOCKTAKE_POSTER_FIRST_ROLLBACK_SIDE_EFFECT'; end if;
    perform * from public.powerhub_inventory_cancel_stocktake(10,100,1,p_stocktake,'Close rolled back trial');
  end if;
  return 'PR359_CBA_STOCKTAKE_POSTER_FIRST_'||upper(p_outcome)||'_PASS';
end;
$reverse$;

select pg_temp.prepare_stocktake_post_race('poster-commit') as poster_commit \gset
select pg_temp.run_stocktake_poster_first(:poster_commit,'commit');
select pg_temp.prepare_stocktake_post_race('poster-rollback') as poster_rollback \gset
select pg_temp.run_stocktake_poster_first(:poster_rollback,'rollback');
