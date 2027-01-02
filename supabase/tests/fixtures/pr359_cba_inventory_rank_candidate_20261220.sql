-- Composed CB-A candidate only, never a hosted migration.
-- Inventory receipt/stocktake ranks plus the scoped fuel/stock rank.
-- Install in the empty disposable database before extracting the catalog and schema package.
-- Preserve the original row locks, validation, ownership and role visibility.
BEGIN;
DO $receipt_branch_lane$
DECLARE
 manual regprocedure := 'public.powerhub_inventory_receive_purchase(bigint,bigint,bigint,bigint,date,text,text,jsonb)'::regprocedure;
 automatic regprocedure := 'public.powerhub_inventory_purchase_auto_receive(bigint,bigint,bigint,bigint,bigint,text,date,date,integer,text,text,text,bigint,date,text,text,date,text,jsonb)'::regprocedure;
 lane record; original text; modified text; before_meta jsonb; position_key integer; call_site_count integer;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_RECEIPT_LANE_NOT_DISPOSABLE'; END IF;
 -- Discover persistent SQL callers of the two exact entrypoints, not
 -- including the two service-only browser RPC routes already inventoried.
 SELECT count(*) INTO call_site_count
 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE p.prokind IN ('f','p') AND n.nspname NOT IN ('pg_catalog','information_schema')
  AND n.nspname NOT LIKE 'pg_temp_%' AND p.oid<>automatic
  AND p.prosrc ~* '\m(powerhub_inventory_purchase_auto_receive|powerhub_inventory_receive_purchase)[[:space:]]*\(';
 IF call_site_count<>0
 THEN RAISE EXCEPTION 'CB_A_RECEIPT_LANE_UNREVIEWED_PERSISTENT_CALLER: %',call_site_count; END IF;
 FOR lane IN SELECT * FROM (VALUES
   (manual,$m$  perform pg_advisory_xact_lock(hashtextextended(p_tenant_id::text || ':receipt:' || btrim(p_operation_key), 0));$m$,'pg_advisory_xact_lock_shared'),
   (automatic,$a$ PERFORM pg_advisory_xact_lock(hashtextextended(
   'powerhub:auto-receive:'||p_tenant_id||':'||btrim(p_operation_key),0));$a$,'pg_advisory_xact_lock')
 ) AS x(signature,anchor,locker) LOOP
   IF has_function_privilege('anon',lane.signature,'EXECUTE')
      OR has_function_privilege('authenticated',lane.signature,'EXECUTE')
      OR NOT has_function_privilege('service_role',lane.signature,'EXECUTE')
   THEN RAISE EXCEPTION 'CB_A_RECEIPT_LANE_ACL_DRIFT: %',lane.signature; END IF;
   SELECT pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc' INTO STRICT original,before_meta
     FROM pg_proc p WHERE p.oid=lane.signature AND NOT p.prosecdef;
   position_key:=strpos(original,lane.anchor);
   IF position_key=0 OR strpos(substr(original,position_key+length(lane.anchor)),lane.anchor)>0
     OR strpos(lower(substr(original,1,position_key-1)),'pg_advisory')>0
     OR strpos(lower(substr(original,1,position_key-1)),'for update')>0
     OR strpos(original,'powerhub:purchase-receipt-branch:')>0
   THEN RAISE EXCEPTION 'CB_A_RECEIPT_LANE_SOURCE_DRIFT: %',lane.signature; END IF;
   modified:=overlay(original placing format($lock$
 IF EXISTS (SELECT 1 FROM public.sites s WHERE s.id=p_site_id AND s.tenant_id=p_tenant_id) THEN
   PERFORM pg_catalog.%I(pg_catalog.hashtextextended(
      'powerhub:purchase-receipt-branch:'||p_tenant_id||':'||p_site_id,0));
 END IF;
$lock$,lane.locker) from position_key for 0);
   EXECUTE modified;
   IF (SELECT to_jsonb(p)-'prosrc' FROM pg_proc p WHERE p.oid=lane.signature) IS DISTINCT FROM before_meta
      OR pg_get_functiondef(lane.signature) IS DISTINCT FROM modified
   THEN RAISE EXCEPTION 'CB_A_RECEIPT_LANE_METADATA_DRIFT: %',lane.signature; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_RECEIPT_BRANCH_LANE_CANDIDATE_INSTALLED manual_shared=true auto_exclusive=true global_order_approved=false';
END
$receipt_branch_lane$;

DO $stocktake_rank$
DECLARE
 r regprocedure := 'public.powerhub_inventory_post_stocktake(bigint,bigint,bigint,bigint)'::regprocedure;
 original text; modified text; before_meta jsonb; warehouse_at integer; drift_at integer;
 warehouse_prefix text := $before$  select w.* into v_warehouse from public.inventory_warehouses w
  where w.tenant_id=p_tenant_id and w.site_id=p_site_id and w.id=v_stocktake.warehouse_id for update;
  if not found or not v_warehouse.is_active then raise exception 'STOCK_WAREHOUSE_INACTIVE' using errcode='P0001'; end if;
$before$;
 drift_anchor text := $after$  if not public.powerhub_inventory_stocktake_snapshot_is_current(p_tenant_id,p_site_id,p_stocktake_id) then$after$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_STOCKTAKE_RANK_NOT_DISPOSABLE'; END IF;
 SELECT pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc' INTO STRICT original,before_meta
 FROM pg_proc p WHERE p.oid=r AND NOT p.prosecdef;
 warehouse_at:=strpos(original,warehouse_prefix);
 drift_at:=strpos(original,drift_anchor);
 IF warehouse_at=0 OR drift_at<=warehouse_at+length(warehouse_prefix)
   OR strpos(substr(original,warehouse_at+length(warehouse_prefix)),warehouse_prefix)>0
   OR strpos(substr(original,drift_at+length(drift_anchor)),drift_anchor)>0
   OR strpos(substr(original,warehouse_at,drift_at-warehouse_at),'order by l.item_id')=0
   OR strpos(substr(original,warehouse_at,drift_at-warehouse_at),':inventory-stock:')=0
 THEN RAISE EXCEPTION 'CB_A_STOCKTAKE_RANK_SOURCE_DRIFT'; END IF;
 modified:=substr(original,1,warehouse_at-1)
   ||substr(original,warehouse_at+length(warehouse_prefix),drift_at-warehouse_at-length(warehouse_prefix))
   ||warehouse_prefix||chr(10)||substr(original,drift_at);
 EXECUTE modified;
 IF (SELECT to_jsonb(p)-'prosrc' FROM pg_proc p WHERE p.oid=r) IS DISTINCT FROM before_meta
   OR pg_get_functiondef(r) IS DISTINCT FROM modified
 THEN RAISE EXCEPTION 'CB_A_STOCKTAKE_RANK_METADATA_DRIFT'; END IF;
END
$stocktake_rank$;

DO $receipt_stock_rank$
DECLARE
 routine regprocedure := 'public.powerhub_inventory_purchase_auto_receive(bigint,bigint,bigint,bigint,bigint,text,date,date,integer,text,text,text,bigint,date,text,text,date,text,jsonb)'::regprocedure;
 original text; modified text; before_meta jsonb; pos integer;
 anchor text := $prefix$ IF p_supplier_id IS NULL THEN
   SELECT p.purchase_id,p.purchase_number,p.replayed$prefix$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_RECEIPT_STOCK_RANK_NOT_DISPOSABLE'; END IF;
 SELECT pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc' INTO STRICT original,before_meta
 FROM pg_proc p WHERE p.oid=routine AND NOT p.prosecdef;
 pos:=strpos(original,anchor);
 IF pos=0 OR strpos(substr(original,pos+length(anchor)),anchor)>0
    OR strpos(original,'powerhub:purchase-receipt-branch:') NOT BETWEEN 1 AND pos-1
    OR strpos(original,'powerhub:auto-receive:') NOT BETWEEN 1 AND pos-1
 THEN RAISE EXCEPTION 'CB_A_RECEIPT_STOCK_RANK_SOURCE_DRIFT'; END IF;
 modified:=overlay(original placing $new_prefix$
 IF NOT EXISTS(SELECT 1 FROM public.supplier_purchases p
      WHERE p.tenant_id=p_tenant_id AND p.operation_key=btrim(p_operation_key))
   AND (p_supplier_id IS NULL OR EXISTS(SELECT 1 FROM public.suppliers s
      WHERE s.tenant_id=p_tenant_id AND s.id=p_supplier_id AND s.is_active))
   AND (v_mode='deferred' OR EXISTS(SELECT 1 FROM public.company_accounts a
      WHERE a.tenant_id=p_tenant_id AND a.id=p_company_account_id AND a.is_active
        AND (NOT EXISTS (SELECT 1 FROM public.company_account_sites links
                    WHERE links.tenant_id=a.tenant_id AND links.account_id=a.id)
          OR EXISTS (SELECT 1 FROM public.company_account_sites links
                    WHERE links.tenant_id=a.tenant_id AND links.account_id=a.id AND links.site_id=p_site_id))))
   AND EXISTS(SELECT 1 FROM public.users u WHERE u.id=p_user_id)
 THEN
   DECLARE v_ranked_items bigint[]; v_ranked_item bigint; v_all_scoped boolean;
   BEGIN
     -- Reuse the original purchase parser. For bad input, leave the error
     -- and its precedence to that original RPC. Never lock unscoped IDs.
     BEGIN
       SELECT array_agg(DISTINCT l.item_id ORDER BY l.item_id),bool_and(i.id IS NOT NULL)
       INTO v_ranked_items,v_all_scoped
       FROM jsonb_to_recordset(p_lines) AS l(item_id bigint)
       LEFT JOIN public.inventory_items i
         ON i.tenant_id=p_tenant_id AND i.id=l.item_id AND i.is_active;
     EXCEPTION WHEN data_exception THEN
       v_all_scoped:=false;
     END;
     IF v_all_scoped IS TRUE AND v_mode='immediate' THEN
       -- Match the supplier payment and refund order: raw cash key -> cash
       -- row -> inventory stock. Do not acquire either cash lock on replay,
       -- deferred purchase, an unscoped account, or an invalid item set.
       PERFORM pg_advisory_xact_lock(p_company_account_id);
       PERFORM 1 FROM public.company_accounts a
        WHERE a.tenant_id=p_tenant_id AND a.id=p_company_account_id AND a.is_active
        FOR UPDATE;
       IF NOT FOUND OR (EXISTS (SELECT 1 FROM public.company_account_sites links
                     WHERE links.tenant_id=p_tenant_id AND links.account_id=p_company_account_id)
          AND NOT EXISTS (SELECT 1 FROM public.company_account_sites links
                     WHERE links.tenant_id=p_tenant_id AND links.account_id=p_company_account_id
                       AND links.site_id=p_site_id)) THEN
         -- Preserve the original validation and error path for changed scope.
         v_all_scoped:=false;
       END IF;
     END IF;
     IF v_all_scoped IS TRUE THEN
       FOREACH v_ranked_item IN ARRAY v_ranked_items LOOP
         PERFORM pg_advisory_xact_lock(hashtextextended(
           p_tenant_id::text||':inventory-stock:'||p_warehouse_id::text||':'||v_ranked_item::text,0));
       END LOOP;
     END IF;
   END;
 END IF;
$new_prefix$ from pos for 0);
 EXECUTE modified;
 IF (SELECT to_jsonb(p)-'prosrc' FROM pg_proc p WHERE p.oid=routine) IS DISTINCT FROM before_meta
    OR pg_get_functiondef(routine) IS DISTINCT FROM modified
 THEN RAISE EXCEPTION 'CB_A_RECEIPT_STOCK_RANK_METADATA_DRIFT'; END IF;
END
$receipt_stock_rank$;

-- Opposite first waits verified on restored 4402c9cb: an issue takes stock
-- before the generator FK; fuel fill took the generator before stock.
DO $fuel_stock_rank$
DECLARE
 r regprocedure := 'public.powerhub_inventory_record_fuel_fill(bigint,bigint,bigint,bigint,bigint,bigint,bigint,numeric,timestamp with time zone,numeric,numeric,numeric,text,text,text)'::regprocedure;
 original text; modified text; guard_source text; before_meta jsonb; row_at integer; stock_at integer;
 generator_lock text := $row$  select g.* into v_generator from public.generators g
    where g.tenant_id=p_tenant_id and g.site_id=p_site_id and g.id=p_generator_id for update;
  if not found then raise exception 'FUEL_GENERATOR_OUT_OF_SCOPE' using errcode='P0001'; end if;$row$;
 stock_lock text := $stock$  perform pg_advisory_xact_lock(hashtextextended(
    p_tenant_id::text||':inventory-stock:'||p_source_warehouse_id::text||':'||p_fuel_item_id::text,0
  ));$stock$;
 calendar_lock text := $calendar$  -- The inserted movement passes p_occurred_at unchanged to the D4 guard.
  -- Serialize before the generator; the guard still checks period status.
  if to_char((p_occurred_at at time zone 'Asia/Gaza')::date,'YYYY-MM') ~ '^[0-9]{4}-(0[1-9]|1[0-2])$'
     and left(to_char((p_occurred_at at time zone 'Asia/Gaza')::date,'YYYY-MM'),4)<>'0000' then
    perform pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:'||
      p_tenant_id::text||':'||p_site_id::text||':'||
      to_char((p_occurred_at at time zone 'Asia/Gaza')::date,'YYYY-MM'),0));
  end if;$calendar$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_FUEL_STOCK_RANK_NOT_DISPOSABLE'; END IF;
 SELECT pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc' INTO STRICT original,before_meta
 FROM pg_proc p WHERE p.oid=r AND p.prosecdef;
 SELECT g.prosrc INTO STRICT guard_source
 FROM pg_trigger t JOIN pg_proc g ON g.oid=t.tgfoid
 WHERE t.tgrelid='public.inventory_stock_movements'::regclass
 AND t.tgname='d4_accrual_inventory_movements_guard' AND t.tgenabled IN ('O','A')
 AND (t.tgtype & 7)=7
 AND g.oid='public.powerhub_financial_accrual_guard_d4_sources()'::regprocedure;
 IF strpos(guard_source,$d4$to_char(((v_row->>'occurred_at')::timestamptz AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM')$d4$)=0
    OR strpos(guard_source,$d4$'powerhub:accrual-period:'||v_scope.tenant||':'||v_scope.site||':'||v_scope.period,0$d4$)=0
    OR strpos(original,'v_movement_key,v_movement_payload_hash,p_occurred_at,p_user_id')=0
 THEN RAISE EXCEPTION 'CB_A_FUEL_STOCK_RANK_D4_SOURCE_DRIFT'; END IF;
 row_at:=strpos(original,generator_lock);
 stock_at:=strpos(original,stock_lock);
 IF row_at=0 OR stock_at<=row_at+length(generator_lock)
    OR strpos(substr(original,row_at+length(generator_lock)),generator_lock)>0
    OR strpos(substr(original,stock_at+length(stock_lock)),stock_lock)>0
    OR strpos(original,'insert into public.inventory_stock_movements')<=stock_at
    OR strpos(original,'return query select v_existing.id') NOT BETWEEN 1 AND row_at-1
 THEN RAISE EXCEPTION 'CB_A_FUEL_STOCK_RANK_SOURCE_DRIFT'; END IF;
 -- Keep early scope/error precedence, then revalidate under the original
 -- strong generator row lock after acquiring the scoped stock key.
 modified:=substr(original,1,row_at-1)
    ||replace(generator_lock,' for update;',';')
    ||substr(original,row_at+length(generator_lock),stock_at+length(stock_lock)-row_at-length(generator_lock))
    ||chr(10)||calendar_lock||chr(10)||generator_lock||substr(original,stock_at+length(stock_lock));
 EXECUTE modified;
 IF (SELECT to_jsonb(p)-'prosrc' FROM pg_proc p WHERE p.oid=r) IS DISTINCT FROM before_meta
    OR pg_get_functiondef(r) IS DISTINCT FROM modified
 THEN RAISE EXCEPTION 'CB_A_FUEL_STOCK_RANK_METADATA_DRIFT'; END IF;
END
$fuel_stock_rank$;
-- Fail the rank transaction if any of the four restored outputs differs.
DO $inventory_candidate_pins$
DECLARE expected record; installed text[];
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_INVENTORY_PIN_NOT_DISPOSABLE'; END IF;
 FOR expected IN SELECT * FROM (VALUES
   ('powerhub_inventory_post_stocktake','7f9e2b22badf84684480a70247c966e2fda42c2c9818bba0b4216c4553753eea'),
   ('powerhub_inventory_purchase_auto_receive','d7bf27c29d878123edbfc50e45bdd98cb7b655dec568596957ab96b1ac97bbfa'),
   ('powerhub_inventory_receive_purchase','71c7016760959b8770bd1a3de0584b87e6d5319e953d86615a1e5d21203f0853'),
   ('powerhub_inventory_record_fuel_fill','54e9b2441ea8f5a47ccf7f842fed10acff8db721ac9c45fe075242ecbd2d94c5')
 ) AS x(name,digest) LOOP
   SELECT array_agg(pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex'))
   INTO installed FROM pg_proc p
   WHERE p.proname=expected.name AND p.pronamespace='public'::regnamespace AND p.prokind='f';
   IF installed IS DISTINCT FROM ARRAY[expected.digest] THEN
     RAISE EXCEPTION 'CB_A_INVENTORY_CANDIDATE_DIGEST_DRIFT: %',expected.name;
   END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_INVENTORY_CANDIDATE_PINS_PASS routines=4 hosted_install_authorized=false';
END
$inventory_candidate_pins$;
COMMIT;
