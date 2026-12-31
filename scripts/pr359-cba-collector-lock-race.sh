#!/usr/bin/env bash
# Normal cashier workflow on the disposable restored schema. The current
# fixture lives only in this clone, which the caller drops. Test standard
# receipt commit/rollback and a discounted collection before close.
cba_collector_lock_race() (
  set -euo pipefail
  revision="$(git rev-parse HEAD)"
  [[ "$revision" =~ ^[0-9a-f]{40}$ ]]
  [[ "$kind" == historical-candidate && "$clone" == pr359_runtime_integration_test ]]
  [[ "$GITHUB_ACTIONS" == true && "$GITHUB_REF" == refs/heads/test/cba-runtime-integration-20261207 ]]
  work="$(mktemp -d)"
  writer= closer= raw_holder=; observed_lock_witnesses=()
  stocktakeTransferBothStartOrders=false receiptModesBothStockKeysBeforePeriod=false
  fuelStockBothStartOrders=false fuelMaintenanceMonthBeforeGenerator=false
  measuredFuelExactReplayAndClosedPeriodDenied=false
  trap ': >"$work/abort"; for lane in fuel-month fuel-generator; do if [[ -d "$work/$lane" ]]; then : >"$work/$lane/abort"; fi; done; for pid in "$writer" "$closer" "$raw_holder"; do if [[ -n "$pid" ]]; then wait "$pid" || :; fi; done; rm -rf "$work"' EXIT
  [[ "$(sql -qAt -c "SELECT current_database()='pr359_runtime_integration_test' AND current_user='postgres' AND current_setting('cron.launch_active_jobs',true)='off' AND NOT pg_is_in_recovery()" </dev/null)" == t ]]
  # Fail loudly if the restored package lacks any packaged inventory rank change.
  # This block is read-only; the same imported routines drive all races below.
  sql -qAt >&2 <<'SQL'
BEGIN READ ONLY;
DO $packaged_inventory_rank$
DECLARE
 m regprocedure := 'public.powerhub_inventory_receive_purchase(bigint,bigint,bigint,bigint,date,text,text,jsonb)'::regprocedure;
 a regprocedure := 'public.powerhub_inventory_purchase_auto_receive(bigint,bigint,bigint,bigint,bigint,text,date,date,integer,text,text,text,bigint,date,text,text,date,text,jsonb)'::regprocedure;
 s regprocedure := 'public.powerhub_inventory_post_stocktake(bigint,bigint,bigint,bigint)'::regprocedure;
 f regprocedure := 'public.powerhub_inventory_record_fuel_fill(bigint,bigint,bigint,bigint,bigint,bigint,bigint,numeric,timestamp with time zone,numeric,numeric,numeric,text,text,text)'::regprocedure;
 msrc text; asrc text; ssrc text; fsrc text;
BEGIN
 SELECT prosrc INTO STRICT msrc FROM pg_proc WHERE oid=m AND NOT prosecdef;
 SELECT prosrc INTO STRICT asrc FROM pg_proc WHERE oid=a AND NOT prosecdef;
 SELECT prosrc INTO STRICT ssrc FROM pg_proc WHERE oid=s AND NOT prosecdef;
 SELECT prosrc INTO STRICT fsrc FROM pg_proc WHERE oid=f AND prosecdef;
 IF strpos(msrc,'powerhub:purchase-receipt-branch:') NOT BETWEEN 1 AND strpos(msrc,':receipt:')-1
    OR strpos(asrc,'powerhub:purchase-receipt-branch:') NOT BETWEEN 1 AND strpos(asrc,'powerhub:auto-receive:')-1
    OR strpos(asrc,':inventory-stock:') NOT BETWEEN 1 AND strpos(asrc,'FROM public.powerhub_inventory_create_walk_in_immediate_purchase')-1
    OR strpos(ssrc,':inventory-stock:') NOT BETWEEN 1 AND strpos(ssrc,'v_stocktake.warehouse_id for update')-1
    OR strpos(ssrc,'v_stocktake.warehouse_id for update') NOT BETWEEN 1 AND strpos(ssrc,'if not public.powerhub_inventory_stocktake_snapshot_is_current')-1
    OR strpos(fsrc,':inventory-stock:') NOT BETWEEN 1 AND strpos(fsrc,'powerhub:accrual-period:')-1
    OR strpos(fsrc,'powerhub:accrual-period:') NOT BETWEEN 1 AND strpos(fsrc,'g.id=p_generator_id for update')-1
    OR strpos(fsrc,'g.id=p_generator_id for update') NOT BETWEEN 1 AND strpos(fsrc,'insert into public.inventory_stock_movements')-1
    OR EXISTS(SELECT 1 FROM unnest(ARRAY[m,a,s,f]) AS rpc(routine)
       WHERE NOT has_function_privilege('service_role',rpc.routine,'EXECUTE')
          OR has_function_privilege('anon',rpc.routine,'EXECUTE')
          OR has_function_privilege('authenticated',rpc.routine,'EXECUTE'))
 THEN RAISE EXCEPTION 'CB_A_PACKAGED_INVENTORY_RANK_OR_ACL_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_PACKAGED_INVENTORY_RANK_INSTALLED_PASS no_test_redefinition=true global_order_approved=false';
END
$packaged_inventory_rank$;
COMMIT;
SQL
  # Bind the HTTPS receiver's status-only write to the installed catalog.
  # Synthetic rows are rolled back; no automation/provider worker is invoked.
  sql -qAt >&2 <<'SQL'
BEGIN;
DO $whatsapp_catalog$
DECLARE
 limiter regprocedure := 'public.powerhub_http_rate_limit_consume(text,text,integer,integer)'::regprocedure;
 messages regclass := 'public.notification_messages'::regclass;
 status_att smallint;
 effective oid[];
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_WEBHOOK_FIXTURE_DATABASE_INVALID'; END IF;
 IF NOT has_function_privilege('service_role',limiter,'EXECUTE')
    OR has_function_privilege('anon',limiter,'EXECUTE')
    OR has_function_privilege('authenticated',limiter,'EXECUTE')
    OR NOT has_column_privilege('service_role',messages,'status','UPDATE')
    OR NOT has_column_privilege('service_role',messages,'status','SELECT')
    OR NOT has_column_privilege('service_role',messages,'provider_message_id','SELECT')
    OR NOT has_column_privilege('service_role',messages,'channel','SELECT')
    OR NOT has_column_privilege('service_role',messages,'tenant_id','SELECT')
 THEN RAISE EXCEPTION 'CB_A_WEBHOOK_SERVICE_PRIVILEGE_DRIFT'; END IF;
 SELECT attnum INTO STRICT status_att FROM pg_attribute
 WHERE attrelid=messages AND attname='status' AND NOT attisdropped;
 SELECT array_agg(t.tgfoid::regprocedure::oid ORDER BY t.tgname)
 INTO effective FROM pg_trigger t
 WHERE t.tgrelid=messages AND t.tgenabled IN ('O','A') AND NOT t.tgisinternal
   AND (t.tgtype & 16)=16 AND (t.tgattr::text='' OR status_att=ANY(t.tgattr::smallint[]));
 IF effective IS DISTINCT FROM ARRAY['public.powerhub_set_updated_at()'::regprocedure::oid,
   'public.powerhub_sync_sms_lease()'::regprocedure::oid]
 THEN RAISE EXCEPTION 'CB_A_WEBHOOK_STATUS_TRIGGER_DRIFT: %',effective; END IF;
 -- Status isn't a referenced FK key: status-only updates must not need
 -- outgoing parent checks or incoming FK actions for key changes.
 IF EXISTS(SELECT 1 FROM pg_constraint c WHERE c.contype='f'
  AND ((c.conrelid=messages AND status_att=ANY(c.conkey))
    OR (c.confrelid=messages AND status_att=ANY(c.confkey))))
 THEN RAISE EXCEPTION 'CB_A_WEBHOOK_STATUS_FK_DRIFT'; END IF;
END $whatsapp_catalog$;
SET LOCAL ROLE service_role;
DO $whatsapp_rows$
DECLARE
 own bigint; other bigint; affected integer;
 primary_msg bigint; sms_msg bigint; sibling_msg bigint;
BEGIN
 SELECT id INTO STRICT own FROM public.tenants WHERE slug='cba-a2-vis-fixture';
 SELECT id INTO STRICT other FROM public.tenants WHERE slug='cba-correction-race-fixture';
 IF NOT public.powerhub_http_rate_limit_consume(repeat('d',64),'whatsapp-webhook-delivery-ip',300,300)
 THEN RAISE EXCEPTION 'CB_A_WEBHOOK_LIMITER_FIXTURE_DENIED'; END IF;
 INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient,status,provider_message_id)
 VALUES(own,'whatsapp','manual','fixture-only','submitted','cba-status-receipt-id') RETURNING id INTO primary_msg;
 INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient,status,provider_message_id)
 VALUES(own,'sms','manual','fixture-only','submitted','cba-status-receipt-id') RETURNING id INTO sms_msg;
 INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient,status,provider_message_id)
 VALUES(other,'whatsapp','manual','fixture-only','submitted','cba-status-receipt-id') RETURNING id INTO sibling_msg;
 UPDATE public.notification_messages SET status='delivered'
 WHERE tenant_id=own AND channel='whatsapp' AND provider_message_id='cba-status-receipt-id'
 AND status IN ('pending','processing','submitted','failed');
 GET DIAGNOSTICS affected=ROW_COUNT;
 IF affected<>1 OR (SELECT status FROM public.notification_messages WHERE id=primary_msg) IS DISTINCT FROM 'delivered'
    OR (SELECT count(*) FROM public.notification_messages WHERE id IN (sms_msg,sibling_msg) AND status='submitted')<>2
 THEN RAISE EXCEPTION 'CB_A_WEBHOOK_FIXTURE_STATUS_SCOPE_DRIFT'; END IF;
 UPDATE public.notification_messages SET status='submitted'
 WHERE tenant_id=own AND channel='whatsapp' AND provider_message_id='cba-status-receipt-id'
 AND status IN ('pending','processing');
 GET DIAGNOSTICS affected=ROW_COUNT;
 IF affected<>0 OR (SELECT status FROM public.notification_messages WHERE id=primary_msg) IS DISTINCT FROM 'delivered'
    OR EXISTS(SELECT 1 FROM public.notification_messages WHERE id=primary_msg AND (lease_until IS NOT NULL OR claimed_by IS NOT NULL))
 THEN RAISE EXCEPTION 'CB_A_WEBHOOK_STALE_STATUS_OR_SMS_LEASE_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_WHATSAPP_STATUS_PREDICATE_PASS stale_update_zero=true whatsapp_sms_lease_untouched=true';
END $whatsapp_rows$;
ROLLBACK;
DO $whatsapp_rollback$
BEGIN
 IF EXISTS(SELECT 1 FROM public.notification_messages WHERE provider_message_id='cba-status-receipt-id')
  OR EXISTS(SELECT 1 FROM private.http_rate_limit_buckets WHERE key_hash=repeat('d',64))
 THEN RAISE EXCEPTION 'CB_A_WEBHOOK_FIXTURE_ROLLBACK_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_WHATSAPP_STATUS_DB_BOUNDARY_PASS no_real_provider=true external_subscription_verified=false';
END $whatsapp_rollback$;
SQL
  # Check the installed candidate, not merely latest migration files.
  # Read-only observation is fail-closed on a missing overload/attachment
  # or a novel lock order, and does not execute an offensive workload.
  sql -qAt >&2 <<'SQL'
BEGIN READ ONLY;
DO $installed_finance$
DECLARE
 edge record; routine regprocedure; body text; used text[]; anchor text; pos integer;
BEGIN
 FOR edge IN SELECT * FROM (VALUES
  ('public.powerhub_create_expense_with_account(bigint,bigint,bigint,bigint,bigint,text,text,numeric,text)',
   ARRAY['from public.company_accounts','for update;','insert into public.expenses','insert into public.account_transactions']),
  ('public.powerhub_inventory_return_to_supplier(bigint,bigint,bigint,bigint,date,text,text,text,jsonb,numeric,bigint)',
   ARRAY['if v_refund_amount>0 then','from public.company_accounts ca','for update;',':inventory-stock:','perform pg_advisory_xact_lock(hashtextextended(','powerhub:accrual-period:','insert into public.supplier_purchase_returns','insert into public.inventory_stock_movements','v_return.returned_at,p_user_id']),
  ('public.powerhub_pay_payroll(bigint,bigint,bigint,bigint,bigint)',
   ARRAY['from public.payroll_runs','for update;','from public.company_accounts','for update;','for v_candidate_month in','order by months.month_key','powerhub:accrual-period:','insert into public.expenses','insert into public.account_transactions','update public.payroll_runs set status=']),
  ('public.powerhub_inventory_record_stock_movement(bigint,bigint,bigint,bigint,bigint,text,numeric,numeric,bigint,text,text,text)',
   ARRAY[':inventory-stock:','insert into public.inventory_stock_movements']),
  ('public.powerhub_financial_accrual_period_lock(bigint,bigint,text,bigint)',
   ARRAY['powerhub:accrual-period:','from public.financial_accrual_period_reviews','for update;']),
  ('public.powerhub_financial_supplier_payment_correction_approve_post(bigint,bigint,bigint,bigint)',
   ARRAY['v_current_period:=to_char(clock_timestamp() at time zone ''asia/gaza''',
    'powerhub:supplier-correction:','id=p_correction_id for update;','if c.status=''posted'' then',
    'from public.supplier_payments x','for share nowait;',
    'from public.company_accounts a','for share nowait;','b416_posted_replay_source_busy',
    'powerhub:accrual-period:','powerhub:gl-site:','b416_correction_state_invalid',
    'from public.supplier_payments','and site_id=p_site_id for update;',
    'from public.company_accounts','where id=p.company_account_id and tenant_id=p_tenant_id for update;',
    'powerhub:accrual-period:','powerhub:gl-site:','v_info:=public.powerhub_financial_supplier_payment_correction_readiness(',
    'b416_correction_period_changed_while_waiting','insert into public.account_transactions'])
 ) AS e(signature,anchors) LOOP
  routine:=to_regprocedure(edge.signature);
  IF routine IS NULL THEN RAISE EXCEPTION 'CB_A_INSTALLED_FINANCE_LOCK_ROUTINE_MISSING: %',edge.signature; END IF;
  body:=lower(pg_get_functiondef(routine));
  FOREACH anchor IN ARRAY edge.anchors LOOP
   pos:=strpos(body,anchor);
   IF pos=0 THEN
    RAISE EXCEPTION 'CB_A_INSTALLED_FINANCE_LOCK_EDGE_DRIFT: % (% after %)',edge.signature,anchor,used;
   END IF;
   body:=substr(body,pos+length(anchor));
   used:=array_append(used,anchor);
  END LOOP;
  used:=ARRAY[]::text[];
 END LOOP;
 FOR edge IN SELECT * FROM (VALUES
  ('expenses','d3_accrual_expense_source_guard','powerhub_financial_accrual_guard_source_write','powerhub:accrual-period:'),
  ('expenses','zz_powerhub_financial_settlement_source_write_guard','powerhub_guard_financial_settlement_source_write','powerhub-financial-settlement-site:'),
  ('inventory_stock_movements','d4_accrual_inventory_movements_guard','powerhub_financial_accrual_guard_d4_sources','powerhub:accrual-period:'),
  ('payroll_runs','d4_accrual_payroll_runs_guard','powerhub_financial_accrual_guard_d4_sources','powerhub:accrual-period:'),
  ('account_transactions','zz_powerhub_financial_settlement_source_write_guard','powerhub_guard_financial_settlement_source_write','powerhub-financial-settlement-site:'),
  ('supplier_purchase_returns','zz_powerhub_financial_settlement_source_write_guard','powerhub_guard_financial_settlement_source_write','powerhub-financial-settlement-site:')
 ) AS e(relation_name,trigger_name,routine_name,lock_prefix) LOOP
  IF NOT EXISTS (
   SELECT 1 FROM pg_trigger t
   WHERE t.tgrelid=to_regclass('public.'||edge.relation_name) AND t.tgname=edge.trigger_name
     AND NOT t.tgisinternal AND t.tgenabled='O' AND t.tgtype=31
     AND t.tgfoid=to_regprocedure('public.'||edge.routine_name||'()')
     AND strpos(pg_get_functiondef(t.tgfoid),edge.lock_prefix)>0
  ) THEN RAISE EXCEPTION 'CB_A_INSTALLED_FINANCE_LOCK_TRIGGER_DRIFT: %.%',edge.relation_name,edge.trigger_name; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_INSTALLED_FINANCE_LOCK_EDGES_PASS routines=6 before_row_guards=6 supplier_correction_account_before_period_candidate=true known_conflicts_retained=true global_lock_order_approved=false';
END $installed_finance$;
-- Include incoming as well as outgoing references. Row writers may enter
-- this cohort through referential actions even when they never call an RPC.
DO $installed_finance_fk$
DECLARE
 cohort regclass[] := ARRAY[
  'public.expenses'::regclass,'public.inventory_stock_movements'::regclass,
  'public.payroll_runs'::regclass,'public.account_transactions'::regclass,
  'public.supplier_purchase_returns'::regclass,'public.company_accounts'::regclass,
  'public.financial_supplier_payment_corrections'::regclass,'public.supplier_payments'::regclass
 ];
 required record; edge record; edges integer := 0;
BEGIN
 FOR required IN SELECT * FROM (VALUES
  ('public.account_transactions'::regclass,'account_id','public.company_accounts'::regclass),
  ('public.payroll_runs'::regclass,'paid_from_account_id','public.company_accounts'::regclass),
  ('public.inventory_stock_movements'::regclass,'warehouse_id','public.inventory_warehouses'::regclass),
  ('public.payroll_items'::regclass,'payroll_run_id','public.payroll_runs'::regclass),
  ('public.financial_supplier_payment_corrections'::regclass,'payment_id','public.supplier_payments'::regclass),
  ('public.financial_supplier_payment_corrections'::regclass,'original_gl_entry_id','public.financial_gl_entries'::regclass)
 ) AS r(child_table,child_column,parent_table) LOOP
  IF NOT EXISTS (
   SELECT 1 FROM pg_constraint c
   JOIN pg_attribute a ON a.attrelid=c.conrelid AND a.attnum=ANY(c.conkey)
   WHERE c.contype='f' AND c.convalidated AND c.conrelid=required.child_table
     AND c.confrelid=required.parent_table AND a.attname=required.child_column
     AND EXISTS (SELECT 1 FROM pg_trigger t WHERE t.tgconstraint=c.oid
       AND t.tgrelid=c.conrelid AND t.tgisinternal AND t.tgenabled IN ('O','A')
       AND (t.tgtype & 4)=4)
  ) THEN
   RAISE EXCEPTION 'CB_A_INSTALLED_FINANCE_FK_ANCHOR_MISSING: %.% -> %',
    required.child_table,required.child_column,required.parent_table;
  END IF;
 END LOOP;
 FOR edge IN
  SELECT c.conrelid::regclass AS child_table,c.confrelid::regclass AS parent_table,
    c.conname AS constraint_name,pg_get_constraintdef(c.oid) AS definition,
    c.convalidated AS validated,
    (SELECT jsonb_agg(jsonb_build_array(t.tgrelid::regclass::text,t.tgfoid::regprocedure::text,
       t.tgtype,t.tgenabled,t.tgdeferrable,t.tginitdeferred)
       ORDER BY t.tgrelid::regclass::text COLLATE "C",t.tgfoid::regprocedure::text COLLATE "C",t.tgtype,t.tgenabled,t.tgdeferrable,t.tginitdeferred)
     FROM pg_trigger t WHERE t.tgconstraint=c.oid AND t.tgisinternal) AS ri
  FROM pg_constraint c WHERE c.contype='f'
   AND (c.conrelid=ANY(cohort) OR c.confrelid=ANY(cohort))
  ORDER BY c.conrelid::regclass::text COLLATE "C",c.conname COLLATE "C"
 LOOP
  edges := edges+1;
  RAISE NOTICE 'PR359_CBA_INSTALLED_FINANCE_FK_EDGE %',row_to_json(edge);
 END LOOP;
 RAISE NOTICE 'PR359_CBA_INSTALLED_FINANCE_FK_INVENTORY_PASS edges=% runtime_lock_order_proven=false',edges;
END $installed_finance_fk$;
-- Numeric identifiers share the one-bigint advisory namespace. Report
-- installed direct call sites rather than treating "account", "tenant" and
-- "invoice" as distinct lock resources just because the variables differ.
-- Unresolved expressions are not cleared by this bounded classifier.
DO $advisory_namespace$
DECLARE
 inventory jsonb; domains integer; unresolved integer;
 reversal regprocedure;
 supplier regprocedure := to_regprocedure(
  'public.powerhub_inventory_return_to_supplier(bigint,bigint,bigint,bigint,date,text,text,text,jsonb,numeric,bigint)');
 direct_key_pattern constant text :=
  '\mpg_advisory_xact_lock[[:space:]]*\([[:space:]]*([a-z_][a-z_0-9]*(?:\.[a-z_][a-z_0-9]*)?)[[:space:]]*(?:::[[:space:]]*bigint[[:space:]]*)?\)';
BEGIN
 IF (regexp_match('pg_advisory_xact_lock( p_refund_company_account_id::bigint );',
      direct_key_pattern,'i'))[1] IS DISTINCT FROM 'p_refund_company_account_id'
    OR regexp_match('pg_advisory_xact_lock(1,2);',direct_key_pattern,'i') IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_ADVISORY_NAMESPACE_CLASSIFIER_DRIFT'; END IF;
 WITH bodies AS MATERIALIZED (
  SELECT p.oid::regprocedure::text AS routine,p.prosrc
  FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
  JOIN pg_language l ON l.oid=p.prolang
  WHERE n.nspname IN ('public','powerhub_private') AND p.prokind='f'
    AND l.lanname IN ('sql','plpgsql') AND strpos(lower(p.prosrc),'pg_advisory_xact_lock')>0
 ), direct AS (
  SELECT DISTINCT b.routine, lower(x.m[1]) AS operand
  FROM bodies b CROSS JOIN LATERAL regexp_matches(b.prosrc,direct_key_pattern,'gi') AS x(m)
 ), classified AS (
  SELECT d.routine,d.operand,CASE
     WHEN d.routine='powerhub_refresh_hr_employee_directory_delta_scope(bigint,bigint)'
       AND d.operand='v_lock_key' AND strpos(
         regexp_replace(lower(b.prosrc),'[[:space:]]+','','g'),
         $$v_lock_key:=hashtextextended(p_tenant_id::text||':'||p_site_id::text||':hr_employee_directory',0);performpg_advisory_xact_lock(v_lock_key);$$)>0
       THEN 'hashed_hr_employee_directory'
     WHEN d.routine='powerhub_refresh_hr_attendance_delta_scope(bigint,bigint)'
       AND d.operand='v_lock_key' AND strpos(
         regexp_replace(lower(b.prosrc),'[[:space:]]+','','g'),
         $$v_lock_key:=hashtextextended(p_tenant_id::text||':'||p_site_id::text||':hr_attendance',0);performpg_advisory_xact_lock(v_lock_key);$$)>0
       THEN 'hashed_hr_attendance'
     WHEN operand ~ '(^|[_.])account_id$' THEN 'account'
     WHEN operand ~ '(^|[_.])tenant_id$' THEN 'tenant'
     WHEN operand ~ '(^|[_.])invoice_id$' THEN 'invoice'
     WHEN operand ~ '(^|[_.])site_id$' THEN 'site'
     ELSE 'unclassified' END AS domain
  FROM direct d JOIN bodies b ON b.routine=d.routine
 )
 SELECT coalesce(jsonb_agg(jsonb_build_array(routine,operand,domain)
       ORDER BY routine COLLATE "C",operand COLLATE "C"),'[]'::jsonb),
       count(DISTINCT domain) FILTER (WHERE domain<>'unclassified'),
       count(*) FILTER (WHERE domain='unclassified')
 INTO inventory,domains,unresolved FROM classified;
 -- The restored overlay replaces the supplier's raw key with the scoped
 -- company_accounts row lock (verified in the installed-finance check above).
 IF supplier IS NULL OR inventory @> jsonb_build_array(jsonb_build_array(
    supplier::text,'p_refund_company_account_id','account'))
 THEN RAISE EXCEPTION 'CB_A_ADVISORY_NAMESPACE_SCOPED_SUPPLIER_DRIFT'; END IF;
 FOR reversal IN SELECT to_regprocedure(sig) FROM (VALUES
   ('public.powerhub_inventory_reverse_supplier_payment(bigint,bigint,bigint,bigint,text)'),
   ('public.powerhub_inventory_reverse_supplier_payment_flexible(bigint,bigint,bigint,bigint,text)')
 ) AS expected(sig) LOOP
  IF reversal IS NULL OR inventory @> jsonb_build_array(jsonb_build_array(
     reversal::text,'v_payment.company_account_id','account'))
  THEN RAISE EXCEPTION 'CB_A_ADVISORY_NAMESPACE_SCOPED_REVERSAL_DRIFT'; END IF;
 END LOOP;
 -- These are operand origins, not disjoint PostgreSQL lock namespaces.
 -- Fail closed on missing reviewed call sites or newly unresolved direct operands.
 IF unresolved<>0 OR EXISTS(SELECT 1 FROM pg_proc p
   WHERE p.oid IN (to_regprocedure('public.powerhub_enforce_single_reading_per_cycle()'),
     to_regprocedure('public.powerhub_exceptional_locked_edit(bigint,bigint,bigint,text,bigint,text,text,text,timestamptz,text)'))
     AND strpos(lower(p.prosrc),'pg_advisory_')>0)
   OR NOT inventory @> '[
   ["powerhub_refresh_hr_employee_directory_delta_scope(bigint,bigint)","v_lock_key","hashed_hr_employee_directory"],
   ["powerhub_refresh_hr_attendance_delta_scope(bigint,bigint)","v_lock_key","hashed_hr_attendance"]
 ]'::jsonb THEN
  RAISE EXCEPTION 'CB_A_ADVISORY_NAMESPACE_REVIEW_DRIFT: %',inventory;
 END IF;
 RAISE NOTICE 'PR359_CBA_ADVISORY_NAMESPACE_INVENTORY known_domains=% unclassified_operands=% calls=% global_order_approved=false',
    domains,unresolved,inventory;
END $advisory_namespace$;
-- The callback uses the service-only limiter, then updates notification_messages.
-- Catalog assertions are not evidence of a live subscription or delivery.
DO $callback_boundary$
DECLARE
 limiter regprocedure := to_regprocedure('public.powerhub_http_rate_limit_consume(text,text,integer,integer)');
 expected text;
 edge record;
 edges integer := 0;
BEGIN
 IF limiter IS NULL OR NOT has_function_privilege('service_role',limiter,'EXECUTE')
    OR has_function_privilege('anon',limiter,'EXECUTE')
    OR has_function_privilege('authenticated',limiter,'EXECUTE')
    OR NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=limiter AND prosecdef AND prorettype='boolean'::regtype)
 THEN RAISE EXCEPTION 'CB_A_CALLBACK_LIMITER_CONTRACT_DRIFT'; END IF;
 FOREACH expected IN ARRAY ARRAY['notification_messages_set_updated_at','notification_messages_sms_lease_trigger'] LOOP
   IF NOT EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.notification_messages'::regclass
      AND tgname=expected AND NOT tgisinternal AND tgenabled IN ('O','A') AND (tgtype & 19)=19)
   THEN RAISE EXCEPTION 'CB_A_CALLBACK_UPDATE_TRIGGER_MISSING: %',expected; END IF;
 END LOOP;
 FOR edge IN
   SELECT tgname,tgfoid::regprocedure AS handler,tgenabled,tgisinternal,
          encode(sha256(convert_to(pg_get_triggerdef(oid,false),'UTF8')),'hex') AS definition_sha256
   FROM pg_trigger WHERE tgrelid='public.notification_messages'::regclass AND (tgtype & 16)=16
   ORDER BY tgname COLLATE "C"
 LOOP
   edges := edges+1;
   RAISE NOTICE 'PR359_CBA_CALLBACK_UPDATE_EDGE %',row_to_json(edge);
 END LOOP;
 RAISE NOTICE 'PR359_CBA_CALLBACK_CATALOG_PASS trigger_edges=% live_provider_verified=false',edges;
END $callback_boundary$;
ROLLBACK;
SQL
  # Exercise the same psql stream an operator uses, against the already
  # committed A2 fixture, with both diagnostics in one read-only snapshot.
  handoff_scope="$(sql -qAt <<'SQL'
SELECT a.tenant_id,a.site_id,a.id
FROM public.powerhub_message_automations a
JOIN public.tenants t ON t.id=a.tenant_id
WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment';
SQL
)"
  [[ "$handoff_scope" =~ ^[1-9][0-9]*[|][1-9][0-9]*[|][1-9][0-9]*$ ]]
  IFS='|' read -r handoff_tenant handoff_site handoff_automation <<<"$handoff_scope"
  bash scripts/pr359-cba-a2-handoff-snapshot.sh |
   sql -qAt -v cba_legacy_tenant_id="$handoff_tenant" -v cba_legacy_site_id="$handoff_site" \
    -v cba_legacy_automation_id="$handoff_automation" -v cba_preflight_tenant_id=-1 \
    -v cba_legacy_start_utc='2001-01-01T00:00:00Z' -v cba_legacy_end_utc='2001-01-01T00:00:01Z' |
   awk -F'|' -v tenant="$handoff_tenant" -v site="$handoff_site" -v automation="$handoff_automation" '
    NR==1 {if(NF!=4 || $1 !~ /[+]00$/ || $2!="repeatable read" || $3!="t" || $4!="f") bad=1; next}
    NF==13 {if($1!=tenant || $13!="f") bad=1; v2++; next}
    NF==9 {if($1!=tenant || $2!=site || $3!=automation || $4!=0 || $5!=0 || $6!=0 || $7!=0 ||
            $8!="NO_EVENT_GAP_OBSERVED_IN_SUPPLIED_WINDOW" || $9!="f") bad=1; legacy++; next}
    {bad=1}
    END {exit (bad || v2<1 || legacy!=1)}'
  echo 'PR359_CBA_A2_SHARED_READ_ONLY_HANDOFF_SNAPSHOT_PASS same_tenant=true both_diagnostics=true cutover_authorized=false' >&2
  if { printf 'SET ROLE authenticated;\n'; bash scripts/pr359-cba-a2-handoff-snapshot.sh; } |
   sql -qAt -v cba_legacy_tenant_id="$handoff_tenant" -v cba_legacy_site_id="$handoff_site" \
    -v cba_legacy_automation_id="$handoff_automation" \
    -v cba_legacy_start_utc='2001-01-01T00:00:00Z' -v cba_legacy_end_utc='2001-01-01T00:00:01Z' \
    >"$work/handoff-denied-out" 2>"$work/handoff-denied-err"; then
    echo 'Row-filtered report unexpectedly succeeded' >&2; exit 1
  fi
  [[ ! -s "$work/handoff-denied-out" ]]
  grep -q 'CB_A_A2_SNAPSHOT_REPORTING_VISIBILITY_REQUIRED' "$work/handoff-denied-err"
  echo 'PR359_CBA_A2_FILTERED_REPORT_DENIED_PASS no_partial_report=true cutover_authorized=false' >&2
  # The separate pre-V2 inventory covers the whole environment; a scoped
  # operator must not receive misleading zero counts from that path either.
  if { printf 'SET ROLE authenticated;\n'; cat scripts/pr359-cba-a2-hosted-legacy-preflight.sql; } |
   sql -qAt >"$work/legacy-preflight-denied-out" 2>"$work/legacy-preflight-denied-err"; then
    echo 'Scoped pre-V2 inventory unexpectedly succeeded' >&2; exit 1
  fi
  [[ ! -s "$work/legacy-preflight-denied-out" ]]
  grep -q 'CB_A_A2_LEGACY_REPORT_FULL_VISIBILITY_REQUIRED' "$work/legacy-preflight-denied-err"
  echo 'PR359_CBA_A2_LEGACY_PREFLIGHT_FILTERED_DENIED_PASS no_partial_report=true no_hosted_connection=true cutover_authorized=false' >&2
  # Reuse the accepted fixture under a disjoint tenant and user. No queue
  # worker or provider is started; the standard receipt only commits data.
  sed -e 's/cba-a2-vis-fixture/cba-collector-race-fixture/g' \
      -e 's/cba-a2-vis@example.invalid/cba-collector-race@example.invalid/g' \
      supabase/tests/pr359_cba_composed_payment_visibility_fixture.sql | sql >"$work/seed" 2>&1 || { cat "$work/seed" >&2; exit 1; }
  for scenario in COMMIT ROLLBACK DISCOUNT; do
    rm -f "$work/release"
    discounted=false
    phone=0000000122
    case "$scenario" in
      COMMIT) outcome=COMMIT; expected_cash=17; expected_payments=1 ;;
      ROLLBACK) outcome=ROLLBACK; expected_cash=5; expected_payments=0 ;;
      DISCOUNT) outcome=COMMIT; expected_cash=17; expected_payments=1; discounted=true; phone=0000000123 ;;
    esac
    scope="$(sql -qAt -v phone="$phone" -v discounted="$discounted" <<'SQL'
SET ROLE service_role;
SELECT t.id AS tenant,s.id AS site,u.id AS actor,a.id AS account,b.id AS subscriber
FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
JOIN public.company_accounts a ON a.tenant_id=t.id AND a.name='CB-A receipt cash'
JOIN public.subscribers b ON b.tenant_id=t.id AND b.site_id=s.id AND b.phone=:'phone'
JOIN public.users u ON u.email='cba-collector-race@example.invalid'
WHERE t.slug='cba-collector-race-fixture' \gset
SELECT session_id FROM public.powerhub_open_collector_session(:tenant,:site,:actor,5,'Disposable collector concurrency') \gset
\if :discounted
INSERT INTO public.invoices(tenant_id,site_id,subscriber_id,invoice_no,billing_period,due_date,
  previous_reading,current_reading,consumption_kwh,price_per_kwh,total_amount,paid_amount,balance_due,status,created_by_user_id)
VALUES(:tenant,:site,:subscriber,'CBA-COLLECTOR-RACE-INVOICE',to_char(now(),'YYYY-MM'),
  now()+interval '10 days',0,14,14,1,14,0,14,'issued',:actor)
RETURNING id AS invoice_id \gset
\else
\set invoice_id 0
\endif
SELECT :tenant,:site,:actor,:account,:subscriber,:session_id,:invoice_id;
SQL
    )"
    [[ "$scope" =~ ^[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+\|[0-9]+$ ]]
    IFS='|' read -r tenant site actor account subscriber session_id invoice_id <<<"$scope"
    if [[ "$discounted" == true ]]; then
      # An unrelated legacy lock can use the same numeric ID. Verify that
      # the payment finishes its SQL while the unrelated key is still held.
      cba_hold_until_observed "$work" ROLLBACK >"$work/raw-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='24s';
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_invoice_raw_lock_holder';
SELECT pg_advisory_xact_lock($invoice_id::bigint);
SQL
      raw_holder=$!
      holder_ready=false
      for _ in $(seq 1 55); do
        if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity a JOIN pg_locks l ON l.pid=a.pid
          WHERE a.datname=current_database() AND a.application_name='cba_invoice_raw_lock_holder'
            AND a.state='idle in transaction' AND a.wait_event='ClientRead' AND l.locktype='advisory' AND l.granted)" </dev/null)" == t ]]; then
          holder_ready=true; break
        fi
        kill -0 "$raw_holder" 2>/dev/null || break
        sleep 0.1
      done
      [[ "$holder_ready" == true ]] || { cat "$work/raw-holder" >&2; exit 1; }
    fi
    cba_hold_until_observed "$work" "$outcome" >"$work/writer" 2>&1 <<SQL &
\set discounted $discounted
BEGIN;
SET LOCAL statement_timeout='28s';
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_collector_receipt';
\if :discounted
SELECT payment_id FROM public.powerhub_create_payment_with_discount($tenant,$site,$actor,$subscriber,$invoice_id,
 'CBA-COLLECTOR-RACE-DISCOUNT',12,'cash',$account,NULL,NULL,NULL,NULL,NULL,$session_id,gen_random_uuid(),2,'Disposable collector discount');
\else
SELECT payment_id FROM public.powerhub_create_payment($tenant,$site,$actor,$subscriber,NULL,
 'CBA-COLLECTOR-RACE-$scenario',12,'cash',$account,NULL,NULL,NULL,NULL,NULL,$session_id,gen_random_uuid());
\endif
SQL
    writer=$!
    ready=false
    for _ in $(seq 1 55); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='cba_collector_receipt' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$ready" == true ]] || { cat "$work/writer" >&2; exit 1; }
    if [[ "$discounted" == true ]]; then
      [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity a JOIN pg_locks l ON l.pid=a.pid
        WHERE a.datname=current_database() AND a.application_name='cba_invoice_raw_lock_holder'
          AND a.state='idle in transaction' AND a.wait_event='ClientRead' AND l.locktype='advisory' AND l.granted)" </dev/null)" == t ]]
      echo 'PR359_CBA_RESTORED_INVOICE_PAYMENT_RAW_KEY_INDEPENDENT_PASS; discounted receipt completed while unrelated bigint key remained held' >&2
    fi
    sql -qAt >"$work/closer" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='28s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_collector_close';
SELECT expected_cash=$expected_cash AND variance_amount=0 FROM public.powerhub_close_collector_session(
 $tenant,$site,$actor,$session_id,$expected_cash,NULL,false);
COMMIT;
SQL
    closer=$!
    blocked=false
    for _ in $(seq 1 55); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity c JOIN pg_stat_activity w
        ON w.pid=ANY(pg_blocking_pids(c.pid))
        WHERE c.datname=current_database() AND w.datname=current_database()
          AND c.application_name='cba_collector_close' AND w.application_name='cba_collector_receipt'
          AND c.wait_event_type='Lock')" </dev/null)" == t ]]; then blocked=true; break; fi
      kill -0 "$closer" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$blocked" == true ]] || { echo 'Collector close was not observed waiting on the receipt' >&2; cat "$work/closer" >&2; exit 1; }
    : >"$work/release"
    wait "$writer" || { cat "$work/writer" >&2; exit 1; }; writer=
    [[ "$(cat "$work/writer")" =~ ^[1-9][0-9]*$ ]] || { cat "$work/writer" >&2; exit 1; }
    wait "$closer" || { cat "$work/closer" >&2; exit 1; }; closer=
    [[ "$(cat "$work/closer")" == t ]]
    [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM public.collector_sessions
       WHERE id=$session_id AND tenant_id=$tenant AND site_id=$site AND status='closed'
         AND expected_cash=$expected_cash AND declared_cash=$expected_cash AND variance_amount=0)
       AND (SELECT count(*) FROM public.payments WHERE tenant_id=$tenant AND site_id=$site
         AND collector_session_id=$session_id)=$expected_payments
       AND (SELECT count(*) FROM public.payments WHERE tenant_id=$tenant AND site_id=$site
         AND collector_session_id=$session_id AND status='completed' AND amount=12)=$expected_payments
       AND NOT EXISTS(SELECT 1 FROM public.notification_messages WHERE tenant_id=$tenant)" </dev/null)" == t ]]
    if [[ "$discounted" == true ]]; then
      wait "$raw_holder" || { cat "$work/raw-holder" >&2; exit 1; }; raw_holder=
      [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM public.invoices WHERE id=$invoice_id
         AND tenant_id=$tenant AND site_id=$site AND subscriber_id=$subscriber AND status='paid'
         AND total_amount=12 AND paid_amount=12 AND discount_amount=2 AND balance_due=0)
         AND (SELECT count(*) FROM public.billing_adjustments WHERE tenant_id=$tenant AND site_id=$site
           AND invoice_id=$invoice_id AND adjustment_type='manual_collection_discount' AND amount=2 AND state='applied')=1" </dev/null)" == t ]]
      echo 'PR359_CBA_RESTORED_COLLECTOR_DISCOUNT_ORDER_PASS; one cash receipt; one discount; zero invoice balance; close includes cash only' >&2
    elif [[ "$outcome" == COMMIT ]]; then
      echo 'PR359_CBA_RESTORED_COLLECTOR_COMMIT_ORDER_PASS; normal receipt committed first; one payment; close includes receipt; no messages' >&2
    else
      echo 'PR359_CBA_RESTORED_COLLECTOR_ROLLBACK_ORDER_PASS; close waited for receipt rollback; zero persisted payments; opening cash only; no messages' >&2
    fi
  done
  # Use the existing disposable subscriber scope for the reading writer cohort.
  reading_id="$(sql -qAt -c "INSERT INTO public.meter_readings
     (tenant_id,subscriber_id,reading_at,reading_value,status,entered_by_user_id)
     VALUES($tenant,$subscriber,now(),50,'pending_review',$actor) RETURNING id" </dev/null)"
  [[ "$reading_id" =~ ^[1-9][0-9]*$ ]]
  rm -f "$work/release"
  cba_hold_until_observed "$work" ROLLBACK >"$work/reading-raw-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_reading_raw_holder';
SET LOCAL statement_timeout='16s';
SELECT pg_advisory_xact_lock($reading_id::bigint);
SQL
  raw_holder=$!
  holder_sql="SELECT EXISTS(SELECT 1 FROM pg_stat_activity a JOIN pg_locks l ON l.pid=a.pid
    WHERE a.datname=current_database() AND a.application_name='cba_reading_raw_holder'
    AND a.state='idle in transaction' AND a.wait_event='ClientRead' AND l.locktype='advisory' AND l.granted AND l.objsubid=1
    AND l.classid::bigint=($reading_id::bigint>>32) AND l.objid::bigint=($reading_id::bigint & 4294967295))"
  holder_ready=false
  for _ in $(seq 1 40); do
    if [[ "$(sql -qAt -c "$holder_sql" </dev/null)" == t ]]; then holder_ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$holder_ready" == true ]]
  cba_hold_until_observed "$work" COMMIT >"$work/reading-editor" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_reading_editor';
SET LOCAL lock_timeout='2s';
SELECT edit.updated_at IS NOT NULL FROM public.powerhub_update_pending_reading(
  $tenant,$site,$actor,$reading_id,1,51,now(),'disposable reading contention') AS edit;
SQL
  writer=$!
  ready=false
  for _ in $(seq 1 40); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
      AND application_name='cba_reading_editor' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
    kill -0 "$writer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$ready" == true ]] || { cat "$work/reading-editor" >&2; exit 1; }
  [[ "$(sql -qAt -c "$holder_sql" </dev/null)" == t ]]
  sql -qAt >"$work/reading-approval" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_reading_approval';
SET LOCAL statement_timeout='18s';
SELECT * FROM public.powerhub_approve_reading($tenant,$site,$actor,$reading_id,1);
COMMIT;
SQL
  closer=$!
  blocked=false
  for _ in $(seq 1 40); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity c JOIN pg_stat_activity e
      ON e.pid=ANY(pg_blocking_pids(c.pid)) WHERE c.datname=current_database() AND e.datname=current_database()
      AND c.application_name='cba_reading_approval' AND e.application_name='cba_reading_editor'
      AND c.wait_event_type='Lock' AND c.wait_event <> 'advisory')" </dev/null)" == t ]]; then blocked=true; break; fi
    kill -0 "$closer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/reading-approval" >&2; exit 1; }
  : >"$work/release"
  wait "$writer" || { cat "$work/reading-editor" >&2; exit 1; }; writer=
  grep -qx t "$work/reading-editor"
  if wait "$closer"; then echo 'Stale reading approval unexpectedly committed' >&2; exit 1; fi
  closer=
  grep -q 'READING_VERSION_CONFLICT' "$work/reading-approval"
  wait "$raw_holder"; raw_holder=
  [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM public.meter_readings WHERE id=$reading_id
    AND tenant_id=$tenant AND status='pending_review' AND reading_value=51 AND version_no=2)
    AND NOT EXISTS(SELECT 1 FROM public.invoices WHERE reading_id=$reading_id)
    AND (SELECT count(*) FROM public.audit_logs WHERE tenant_id=$tenant AND site_id=$site
      AND entity_type='meter_reading' AND entity_id='$reading_id' AND action='update_pending')=1
    AND NOT EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=$tenant AND site_id=$site
      AND entity_type='meter_reading' AND entity_id='$reading_id' AND action='approve')" </dev/null)" == t ]]
  echo 'PR359_CBA_RESTORED_READING_ROW_LOCK_PASS; edit independent of equal bigint key; conflicting approval waits then rejects stale version; no invoice' >&2
  # Each holder owns only one resource and rolls back. Both reading paths
  # must reject a duplicate without touching an unrelated equal numeric key.
  reading_stamp="$(sql -qAt -c "SELECT reading_at FROM public.meter_readings WHERE id=$reading_id AND tenant_id=$tenant" </dev/null)"
  [[ "$reading_stamp" =~ ^[0-9][0-9:\ +.\-]*$ ]]
  reading_order_op="cba00000-0000-4000-8000-000000000089"
  for scenario in raw:rpc raw:direct row:rpc row:direct; do
    lock_kind=${scenario%:*}; direction=${scenario#*:}
    if [[ "$lock_kind" == raw ]]; then
      hold_statement="SELECT pg_advisory_xact_lock($subscriber::bigint)"
    else
      hold_statement="SELECT id FROM public.subscribers WHERE id=$subscriber AND tenant_id=$tenant AND site_id=$site FOR UPDATE"
    fi
    rm -f "$work/release"
    cba_hold_until_observed "$work" ROLLBACK >"$work/reading-order-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_reading_order_holder';
SET LOCAL statement_timeout='16s';
$hold_statement;
SQL
    raw_holder=$!
    ready=false
    for _ in $(seq 1 40); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_reading_order_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep .1
    done
    [[ "$ready" == true ]] || { cat "$work/reading-order-holder" >&2; exit 1; }
    if [[ "$direction" == rpc ]]; then
      attempt_statement="SELECT * FROM public.powerhub_create_reading($tenant,$site,$actor,$subscriber,'$reading_order_op'::uuid,'$reading_stamp'::timestamptz,1000000,'manual',NULL,NULL,'disposable cycle guard',false,false,true)"
    else
      attempt_statement="INSERT INTO public.meter_readings(tenant_id,subscriber_id,reading_at,reading_value,status,entered_by_user_id,client_operation_id) VALUES($tenant,$subscriber,'$reading_stamp'::timestamptz,1000000,'pending_review',$actor,'$reading_order_op')"
    fi
    sql -qAt >"$work/reading-order-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_reading_order_writer';
SET LOCAL lock_timeout='$( [[ "$lock_kind" == raw ]] && echo 2s || echo 12s )';
SET LOCAL statement_timeout='16s';
$attempt_statement;
ROLLBACK;
SQL
    writer=$!
    if [[ "$lock_kind" == row ]]; then
      blocked=false
      for _ in $(seq 1 40); do
        if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity a JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(a.pid)) WHERE a.datname=current_database() AND h.datname=current_database() AND a.application_name='cba_reading_order_writer' AND h.application_name='cba_reading_order_holder' AND a.wait_event_type='Lock' AND a.wait_event<>'advisory' AND NOT EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=a.pid AND l.locktype='advisory' AND l.objsubid=1 AND l.classid::bigint=($subscriber::bigint>>32) AND l.objid::bigint=($subscriber::bigint & 4294967295)))" </dev/null)" == t ]]; then blocked=true; break; fi
        kill -0 "$writer" 2>/dev/null || break
        sleep .1
      done
      [[ "$blocked" == true ]] || { cat "$work/reading-order-writer" >&2; exit 1; }
    fi
    if [[ "$lock_kind" == row ]]; then : >"$work/release"; fi
    if wait "$writer"; then echo 'Duplicate reading unexpectedly accepted' >&2; exit 1; fi
    writer=
    grep -q 'READING_ALREADY_EXISTS_IN_CYCLE' "$work/reading-order-writer"
    if [[ "$lock_kind" == raw ]]; then
      [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_reading_order_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]
    fi
    if [[ "$lock_kind" == raw ]]; then : >"$work/release"; fi
    wait "$raw_holder"; raw_holder=
    [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.meter_readings WHERE tenant_id=$tenant AND subscriber_id=$subscriber AND client_operation_id='$reading_order_op') AND NOT EXISTS(SELECT 1 FROM public.invoices WHERE reading_id=$reading_id)" </dev/null)" == t ]]
  done
  echo 'PR359_CBA_RESTORED_READING_COMMON_SCOPED_ROW_PASS; both writers ignore equal raw key, reject duplicate and wait on scoped subscriber row; global order false' >&2
  # An existing duplicate is not enough: start with fresh subscribers and
  # observe an uncommitted first reading from BOTH normal writer directions.
  reading_pair_statement() {
    local path="$1" op="$2"
    if [[ "$path" == rpc ]]; then
      printf "SELECT reading_id,replayed FROM public.powerhub_create_reading(%s,%s,%s,%s,'%s'::uuid,'%s'::timestamptz,50,'manual',NULL,NULL,'disposable first reading',false,false,true)" \
        "$tenant" "$site" "$actor" "$fresh_subscriber" "$op" "$reading_stamp"
    else
      printf "INSERT INTO public.meter_readings(tenant_id,subscriber_id,reading_at,reading_value,status,entered_by_user_id,client_operation_id) VALUES(%s,%s,'%s'::timestamptz,50,'pending_review',%s,'%s') RETURNING id,false" \
        "$tenant" "$fresh_subscriber" "$reading_stamp" "$actor" "$op"
    fi
  }
  first_case=0
  for direction in rpc direct; do
    if [[ "$direction" == rpc ]]; then competitor=direct; else competitor=rpc; fi
    for outcome in COMMIT ROLLBACK; do
      first_case=$((first_case+1))
      first_phone="$(printf '00000901%02d' "$first_case")"
      fresh_subscriber="$(sql -qAt -c "SET ROLE service_role; SELECT subscriber_id FROM public.powerhub_create_subscriber(
        $tenant,$site,$actor,'CB-A first reading $first_case','$first_phone',NULL,NULL,'residential',gen_random_uuid(),9999)" </dev/null)"
      [[ "$fresh_subscriber" =~ ^[1-9][0-9]*$ ]]
      [[ "$(sql -qAt -c "SELECT count(*) FROM public.meter_readings WHERE subscriber_id=$fresh_subscriber AND tenant_id=$tenant" </dev/null)" == 0 ]]
      first_op="$(printf 'cba00000-0000-4000-8000-%012d' "$((920+2*first_case))")"
      second_op="$(printf 'cba00000-0000-4000-8000-%012d' "$((921+2*first_case))")"
      first_write="$(reading_pair_statement "$direction" "$first_op")"
      second_write="$(reading_pair_statement "$competitor" "$second_op")"
      rm -f "$work/release"
      cba_hold_until_observed "$work" "$outcome" >"$work/reading-first" 2>&1 <<SQL &
BEGIN ISOLATION LEVEL READ COMMITTED;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_first_reading_holder';
SET LOCAL statement_timeout='16s';
$first_write;
SQL
      raw_holder=$!
      ready=false
      for _ in $(seq 1 40); do
        if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_first_reading_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
        kill -0 "$raw_holder" 2>/dev/null || break
        sleep .1
      done
      [[ "$ready" == true ]] || { cat "$work/reading-first" >&2; exit 1; }
      [[ "$(sql -qAt -c "SELECT count(*) FROM public.meter_readings WHERE subscriber_id=$fresh_subscriber AND tenant_id=$tenant" </dev/null)" == 0 ]]
      sql -qAt >"$work/reading-competitor" 2>&1 <<SQL &
BEGIN ISOLATION LEVEL READ COMMITTED;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_first_reading_competitor';
SET LOCAL lock_timeout='12s';
SET LOCAL statement_timeout='16s';
$second_write;
COMMIT;
SQL
      writer=$!
      blocked=false
      for _ in $(seq 1 40); do
        if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity a JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(a.pid)) WHERE a.datname=current_database() AND h.datname=current_database() AND a.application_name='cba_first_reading_competitor' AND h.application_name='cba_first_reading_holder' AND a.wait_event_type='Lock' AND a.wait_event<>'advisory')" </dev/null)" == t ]]; then blocked=true; break; fi
        kill -0 "$writer" 2>/dev/null || break
        sleep .1
      done
      [[ "$blocked" == true ]] || { cat "$work/reading-competitor" >&2; exit 1; }
      : >"$work/release"
      wait "$raw_holder" || { cat "$work/reading-first" >&2; exit 1; }; raw_holder=
      grep -Eq '^[1-9][0-9]*[|]f$' "$work/reading-first"
      if [[ "$outcome" == COMMIT ]]; then
        if wait "$writer"; then echo 'Competing first reading committed after the holder committed' >&2; exit 1; fi
        grep -q 'READING_ALREADY_EXISTS_IN_CYCLE' "$work/reading-competitor"
        winner_op="$first_op"; winner_id="$(awk -F'|' '/^[1-9][0-9]*[|]f$/{print $1}' "$work/reading-first")"
      else
        wait "$writer" || { cat "$work/reading-competitor" >&2; exit 1; }
        grep -Eq '^[1-9][0-9]*[|]f$' "$work/reading-competitor"
        winner_op="$second_op"; winner_id="$(awk -F'|' '/^[1-9][0-9]*[|]f$/{print $1}' "$work/reading-competitor")"
      fi
      writer=
      [[ "$winner_id" =~ ^[1-9][0-9]*$ ]]
      replay_statement="$(reading_pair_statement rpc "$winner_op")"
      [[ "$(sql -qAt -c "SET ROLE service_role; $replay_statement" </dev/null)" == "$winner_id|t" ]]
      [[ "$(sql -qAt -c "SELECT (SELECT count(*) FROM public.meter_readings WHERE subscriber_id=$fresh_subscriber AND tenant_id=$tenant)=1 AND EXISTS(SELECT 1 FROM public.meter_readings WHERE id=$winner_id AND subscriber_id=$fresh_subscriber AND tenant_id=$tenant AND client_operation_id='$winner_op' AND status='pending_review') AND NOT EXISTS(SELECT 1 FROM public.invoices WHERE subscriber_id=$fresh_subscriber AND tenant_id=$tenant)" </dev/null)" == t ]]
    done
  done
  echo 'PR359_CBA_RESTORED_FIRST_READING_RACE_PASS directions=2 outcomes=2 isolation=read_committed exact_blocker=true only_one_reading=true replay_same_id=true invoices=0 global_order_approved=false' >&2
  # This subscriber has both payments and readings. Its metadata update must
  # not wait on an unrelated bigint lock. An ineligible purge must do nothing.
  initial_version="$(sql -qAt -c "SELECT updated_at FROM public.subscribers
    WHERE id=$subscriber AND tenant_id=$tenant AND site_id=$site" </dev/null)"
  [[ -n "$initial_version" ]]
  rm -f "$work/release"
  cba_hold_until_observed "$work" ROLLBACK >"$work/subscriber-raw-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_subscriber_raw_holder';
SET LOCAL statement_timeout='18s';
SELECT pg_advisory_xact_lock($subscriber::bigint);
SQL
  raw_holder=$!
  holder_sql="SELECT EXISTS(SELECT 1 FROM pg_stat_activity a JOIN pg_locks l ON l.pid=a.pid
    WHERE a.datname=current_database() AND a.application_name='cba_subscriber_raw_holder'
    AND a.state='idle in transaction' AND a.wait_event='ClientRead' AND l.locktype='advisory' AND l.granted AND l.objsubid=1
    AND l.classid::bigint=($subscriber::bigint>>32) AND l.objid::bigint=($subscriber::bigint & 4294967295))"
  holder_ready=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "$holder_sql" </dev/null)" == t ]]; then holder_ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$holder_ready" == true ]]
  cba_hold_until_observed "$work" COMMIT -v version="$initial_version" >"$work/subscriber-editor" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_subscriber_editor';
SET LOCAL lock_timeout='2s';
SELECT NOT public.powerhub_finalize_expired_subscriber_purge($subscriber);
SELECT NOT edit.replayed FROM public.powerhub_update_subscriber(
  $tenant,$site,$actor,$subscriber,'CB-A subscriber lock edit','0000000123',NULL,
  'residential','active',:'version',gen_random_uuid()) AS edit;
SQL
  writer=$!
  ready=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
       AND application_name='cba_subscriber_editor' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then
      ready=true; break
    fi
    kill -0 "$writer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$ready" == true ]] || { cat "$work/subscriber-editor" >&2; exit 1; }
  [[ "$(sql -qAt -c "$holder_sql" </dev/null)" == t ]]
  sql -qAt -v version="$initial_version" >"$work/subscriber-stale" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_subscriber_stale';
SET LOCAL statement_timeout='18s';
SELECT * FROM public.powerhub_update_subscriber(
  $tenant,$site,$actor,$subscriber,'CB-A stale edit','0000000123',NULL,
  'residential','active',:'version',gen_random_uuid());
COMMIT;
SQL
  closer=$!
  blocked=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity c JOIN pg_stat_activity e
      ON e.pid=ANY(pg_blocking_pids(c.pid)) WHERE c.datname=current_database() AND e.datname=current_database()
      AND c.application_name='cba_subscriber_stale' AND e.application_name='cba_subscriber_editor'
      AND c.wait_event_type='Lock' AND c.wait_event <> 'advisory')" </dev/null)" == t ]]; then blocked=true; break; fi
    kill -0 "$closer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/subscriber-stale" >&2; exit 1; }
  : >"$work/release"
  wait "$writer" || { cat "$work/subscriber-editor" >&2; exit 1; }; writer=
  [[ "$(grep -cx t "$work/subscriber-editor")" == 2 ]]
  if wait "$closer"; then echo 'Stale subscriber update unexpectedly committed' >&2; exit 1; fi
  closer=
  grep -q 'SUBSCRIBER_VERSION_CONFLICT' "$work/subscriber-stale"
  wait "$raw_holder"; raw_holder=
  [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM public.subscribers WHERE id=$subscriber
    AND tenant_id=$tenant AND site_id=$site AND full_name='CB-A subscriber lock edit' AND archived_at IS NULL)
    AND (SELECT count(*) FROM public.audit_logs WHERE tenant_id=$tenant AND site_id=$site
      AND entity_type='subscriber' AND entity_id='$subscriber' AND action='update')=1
    AND EXISTS(SELECT 1 FROM public.meter_readings WHERE id=$reading_id AND subscriber_id=$subscriber)
    AND EXISTS(SELECT 1 FROM public.invoices WHERE id=$invoice_id AND subscriber_id=$subscriber)" </dev/null)" == t ]]
  echo 'PR359_CBA_RESTORED_SUBSCRIBER_ROW_LOCK_PASS; edit independent of equal bigint key; concurrent stale update rejected; ineligible purge left data intact' >&2
  # The existing fixture account is disposable; no provider or worker runs.
  movement_key="$(sql -qAt -c 'SELECT gen_random_uuid()' </dev/null)"
  [[ "$movement_key" =~ ^[0-9a-f-]{36}$ ]]
  rm -f "$work/release"
  cba_hold_until_observed "$work" ROLLBACK >"$work/account-raw" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_account_raw_holder';
SET LOCAL statement_timeout='18s';
SELECT pg_advisory_xact_lock($account::bigint);
SQL
  raw_holder=$!
  holder_sql="SELECT EXISTS(SELECT 1 FROM pg_stat_activity a JOIN pg_locks l ON l.pid=a.pid
    WHERE a.datname=current_database() AND a.application_name='cba_account_raw_holder'
    AND a.state='idle in transaction' AND a.wait_event='ClientRead' AND l.locktype='advisory' AND l.granted AND l.objsubid=1
    AND l.classid::bigint=($account::bigint>>32) AND l.objid::bigint=($account::bigint & 4294967295))"
  holder_ready=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "$holder_sql" </dev/null)" == t ]]; then holder_ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$holder_ready" == true ]]
  cba_hold_until_observed "$work" COMMIT >"$work/account-movement" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_account_movement';
SET LOCAL lock_timeout='2s';
SELECT transaction_id, replayed FROM public.powerhub_add_account_movement_idempotent(
    $tenant,$site,$actor,$account,'deposit',6,'Disposable account contention','CBA-ACCOUNT-LOCK-COMMIT','$movement_key');
SQL
  writer=$!
  ready=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
       AND application_name='cba_account_movement' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
    kill -0 "$writer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$ready" == true ]] || { cat "$work/account-movement" >&2; exit 1; }
  [[ "$(sql -qAt -c "$holder_sql" </dev/null)" == t ]]
  sql -qAt >"$work/account-concurrent" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_account_concurrent';
SET LOCAL statement_timeout='18s';
SELECT transaction_id>0 AND NOT replayed FROM public.powerhub_add_account_movement_idempotent(
    $tenant,$site,$actor,$account,'deposit',8,'Disposable rollback contender','CBA-ACCOUNT-LOCK-ROLLBACK',gen_random_uuid());
ROLLBACK;
SQL
  closer=$!
  blocked=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity c JOIN pg_stat_activity e
      ON e.pid=ANY(pg_blocking_pids(c.pid)) WHERE c.datname=current_database() AND e.datname=current_database()
      AND c.application_name='cba_account_concurrent' AND e.application_name='cba_account_movement'
      AND c.wait_event_type='Lock' AND c.wait_event <> 'advisory')" </dev/null)" == t ]]; then blocked=true; break; fi
    kill -0 "$closer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/account-concurrent" >&2; exit 1; }
  : >"$work/release"
  wait "$writer" || { cat "$work/account-movement" >&2; exit 1; }; writer=
  wait "$closer" || { cat "$work/account-concurrent" >&2; exit 1; }; closer=
  grep -qx t "$work/account-concurrent"
  first_movement="$(grep -E '^[1-9][0-9]*[|]f$' "$work/account-movement" | cut -d'|' -f1)"
  [[ "$first_movement" =~ ^[1-9][0-9]*$ ]]
  wait "$raw_holder"; raw_holder=
  [[ "$(sql -qAt <<SQL
SET ROLE service_role;
SELECT transaction_id=$first_movement AND replayed FROM public.powerhub_add_account_movement_idempotent(
    $tenant,$site,$actor,$account,'deposit',6,'Disposable account contention','CBA-ACCOUNT-LOCK-COMMIT','$movement_key');
SELECT (SELECT count(*) FROM public.account_transactions WHERE tenant_id=$tenant AND account_id=$account
    AND reference_no='CBA-ACCOUNT-LOCK-COMMIT' AND amount=6)=1
    AND NOT EXISTS(SELECT 1 FROM public.account_transactions WHERE tenant_id=$tenant AND account_id=$account
    AND reference_no='CBA-ACCOUNT-LOCK-ROLLBACK');
SQL
)" == $'t\nt' ]]
  echo 'PR359_CBA_RESTORED_ACCOUNT_ROW_LOCK_PASS; independent of equal bigint key; distinct operation waits on account row; rollback absent; exact replay deduplicates' >&2
  # The real account-sites writer must serialize the parent before
  # replacing the scoped child links. Roll back the attempted update.
  rm -f "$work/release"
  cba_hold_until_observed "$work" ROLLBACK >"$work/account-site-child-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL application_name='cba_account_site_child';
SET LOCAL idle_in_transaction_session_timeout='35s';
SELECT id FROM public.company_account_sites WHERE tenant_id=$tenant
 AND account_id=$account AND site_id=$site FOR UPDATE;
SQL
  raw_holder=$!
  ready=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
       AND application_name='cba_account_site_child' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$ready" == true ]] || { cat "$work/account-site-child-holder" >&2; exit 1; }
  link_before="$(sql -qAt -c "SELECT id FROM public.company_account_sites WHERE tenant_id=$tenant AND account_id=$account AND site_id=$site" </dev/null)"
  [[ "$link_before" =~ ^[1-9][0-9]*$ ]]
  sql -qAt >"$work/account-site-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_account_site_writer';
SET LOCAL statement_timeout='20s';
SELECT account_id FROM public.powerhub_update_company_account_sites($tenant,$site,$actor,$account,ARRAY[$site::bigint]);
ROLLBACK;
SQL
  writer=$!
  blocked=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity w
      JOIN pg_stat_activity b ON b.pid=ANY(pg_blocking_pids(w.pid))
      WHERE w.datname=current_database() AND b.datname=current_database()
       AND w.application_name='cba_account_site_writer' AND b.application_name='cba_account_site_child'
       AND w.wait_event_type='Lock' AND w.wait_event<>'advisory')" </dev/null)" == t ]]; then blocked=true; break; fi
    kill -0 "$writer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/account-site-writer" >&2; exit 1; }
  if sql -qAt -v VERBOSITY=verbose -c "SELECT id FROM public.company_accounts
    WHERE tenant_id=$tenant AND id=$account FOR UPDATE NOWAIT" </dev/null >"$work/account-site-parent-probe" 2>&1; then
    echo 'CB_A_ACCOUNT_SITE_WRITER_CHILD_BEFORE_PARENT' >&2; exit 1
  fi
  grep -Eq 'ERROR: +55P03:' "$work/account-site-parent-probe" ||
    { cat "$work/account-site-parent-probe" >&2; exit 1; }
  : >"$work/release"
  wait "$raw_holder" || { cat "$work/account-site-child-holder" >&2; exit 1; }; raw_holder=
  wait "$writer" || { cat "$work/account-site-writer" >&2; exit 1; }; writer=
  grep -Fxq "$link_before" "$work/account-site-child-holder"
  grep -Fxq "$account" "$work/account-site-writer"
  [[ "$(sql -qAt -c "SELECT id FROM public.company_account_sites
    WHERE tenant_id=$tenant AND account_id=$account AND site_id=$site" </dev/null)" == "$link_before" ]]
  accountBeforeSiteLinkAndRollback=true
  observed_lock_witnesses+=("account_parent_before_site_link")
  echo 'PR359_CBA_RESTORED_ACCOUNT_SITE_PARENT_BEFORE_LINK_PASS exact_blocker=true parent_already_held=true rollback_preserved_link=true' >&2
  # Destination has the lower ID. Hold its physical row and equal raw key,
  # then observe the transfer wait without already holding the source row.
  high_account="$(sql -qAt -c "SELECT id FROM public.company_accounts
    WHERE tenant_id=$tenant AND name='CB-A visibility second cash'" </dev/null)"
  [[ "$high_account" =~ ^[1-9][0-9]*$ && "$high_account" -gt "$account" ]]
  transfer_key="$(sql -qAt -c 'SELECT gen_random_uuid()' </dev/null)"
  [[ "$transfer_key" =~ ^[0-9a-f-]{36}$ ]]
  sql -qAt -c "UPDATE public.company_accounts SET opening_balance=20
    WHERE id=$high_account AND tenant_id=$tenant" </dev/null
  rm -f "$work/release"
  cba_hold_until_observed "$work" "ROLLBACK" >"$work/transfer-low" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL statement_timeout='22s';
SELECT pg_advisory_xact_lock($account::bigint);
SELECT id FROM public.company_accounts WHERE id=$account AND tenant_id=$tenant FOR UPDATE;
SET LOCAL application_name='cba_transfer_low_holder';
SQL
  raw_holder=$!
  holder_ready=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
       AND application_name='cba_transfer_low_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$holder_ready" == true ]] || { cat "$work/transfer-low" >&2; exit 1; }
  sql -qAt >"$work/transfer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_transfer_reverse';
SET LOCAL statement_timeout='26s';
SELECT from_transaction_id,to_transaction_id,replayed FROM public.powerhub_transfer_company_accounts_idempotent(
    $tenant,$site,$actor,$high_account,$account,4,'Disposable reverse transfer','$transfer_key');
COMMIT;
SQL
  writer=$!
  blocked=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity c JOIN pg_stat_activity e
      ON e.pid=ANY(pg_blocking_pids(c.pid)) WHERE c.datname=current_database() AND e.datname=current_database()
      AND c.application_name='cba_transfer_reverse' AND e.application_name='cba_transfer_low_holder'
      AND c.wait_event_type='Lock' AND c.wait_event <> 'advisory')" </dev/null)" == t ]]; then blocked=true; break; fi
    kill -0 "$writer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/transfer" >&2; exit 1; }
  [[ "$(sql -qAt -c "SELECT id FROM public.company_accounts
    WHERE id=$high_account AND tenant_id=$tenant FOR UPDATE NOWAIT" </dev/null)" == "$high_account" ]]
  : >"$work/release"
  wait "$raw_holder"; raw_holder=
  wait "$writer" || { cat "$work/transfer" >&2; exit 1; }; writer=
  transfer_ids="$(grep -E '^[1-9][0-9]*[|][1-9][0-9]*[|]f$' "$work/transfer")"
  IFS='|' read -r tx_out tx_in replayed <<<"$transfer_ids"
  [[ "$tx_out" != "$tx_in" && "$replayed" == f ]]
  [[ "$(sql -qAt <<SQL
SET ROLE service_role;
SELECT from_transaction_id=$tx_out AND to_transaction_id=$tx_in AND replayed
  FROM public.powerhub_transfer_company_accounts_idempotent(
    $tenant,$site,$actor,$high_account,$account,4,'Disposable reverse transfer','$transfer_key');
SELECT (SELECT count(*) FROM public.account_transactions WHERE tenant_id=$tenant AND site_id=$site
    AND description='Disposable reverse transfer')=2
    AND EXISTS(SELECT 1 FROM public.account_transactions WHERE id=$tx_out AND tenant_id=$tenant
      AND account_id=$high_account AND related_account_id=$account AND amount=4 AND transaction_type='transfer_out')
    AND EXISTS(SELECT 1 FROM public.account_transactions WHERE id=$tx_in AND tenant_id=$tenant
      AND account_id=$account AND related_account_id=$high_account AND amount=4 AND transaction_type='transfer_in');
SQL
)" == $'t\nt' ]]
  echo 'PR359_CBA_RESTORED_ACCOUNT_TRANSFER_ROW_ORDER_PASS; high-to-low transfer waits on lower row before touching higher row; paired entries; replay deduplicates' >&2
  # Planning the legitimate GL pair must take the same low-to-high
  # account order even though the transfer source has the higher ID.
  rm -f "$work/release"
  cba_hold_until_observed "$work" "ROLLBACK" >"$work/gl-pair-account-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL statement_timeout='22s';
SELECT id FROM public.company_accounts WHERE id=$account AND tenant_id=$tenant FOR UPDATE;
SET LOCAL application_name='cba_gl_pair_low_holder';
SQL
  raw_holder=$!
  holder_ready=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
       AND application_name='cba_gl_pair_low_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$holder_ready" == true ]] || { cat "$work/gl-pair-account-holder" >&2; exit 1; }
  sql -qAt >"$work/gl-pair-plan" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_gl_pair_plan';
SET LOCAL statement_timeout='26s';
SELECT public.powerhub_financial_gl_source_plan($tenant,$site,'account_movement',$tx_out)->>'sourceFingerprint';
ROLLBACK;
SQL
  writer=$!
  blocked=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity c JOIN pg_stat_activity e
      ON e.pid=ANY(pg_blocking_pids(c.pid)) WHERE c.datname=current_database() AND e.datname=current_database()
      AND c.application_name='cba_gl_pair_plan' AND e.application_name='cba_gl_pair_low_holder'
      AND c.wait_event_type='Lock' AND c.wait_event <> 'advisory')" </dev/null)" == t ]]; then blocked=true; break; fi
    kill -0 "$writer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/gl-pair-plan" >&2; exit 1; }
  [[ "$(sql -qAt -c "SELECT id FROM public.company_accounts
    WHERE id=$high_account AND tenant_id=$tenant FOR UPDATE NOWAIT" </dev/null)" == "$high_account" ]]
  : >"$work/release"
  wait "$raw_holder" || { cat "$work/gl-pair-account-holder" >&2; exit 1; }; raw_holder=
  wait "$writer" || { cat "$work/gl-pair-plan" >&2; exit 1; }; writer=
  gl_pair_fingerprint="$(grep -E '^[a-f0-9]{64}$' "$work/gl-pair-plan")"
  [[ "$(sql -qAt <<SQL
SET ROLE service_role;
SELECT public.powerhub_financial_gl_source_plan($tenant,$site,'account_movement',$tx_out)->>'sourceFingerprint';
SQL
)" == "$gl_pair_fingerprint" ]]
  echo 'PR359_CBA_RESTORED_GL_TRANSFER_SHARE_ORDER_PASS; lower account waits first; higher row remains available; plan fingerprint stable' >&2
  # Exercise the actual reverse-direction transfer on the restored
  # candidate. Its two settlement scopes must be acquired in site order.
  inter_scope="$(sql -qAt <<SQL
WITH sibling AS (
 INSERT INTO public.sites(tenant_id,name,code,status)
 VALUES($tenant,'Disposable transfer sibling','CBA-LOCK-PAIR-$tenant','active') RETURNING id
), cash AS (
 INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES($tenant,'Disposable sibling cash','cash',20,'#64748b',true) RETURNING id
), linked AS (
 INSERT INTO public.company_account_sites(tenant_id,account_id,site_id)
 SELECT $tenant,cash.id,sibling.id FROM cash,sibling RETURNING account_id,site_id
)
SELECT site_id,account_id FROM linked;
SQL
)"
  [[ "$inter_scope" =~ ^[1-9][0-9]*[|][1-9][0-9]*$ ]]
  IFS='|' read -r sibling_site sibling_account <<<"$inter_scope"
  [[ "$sibling_site" -gt "$site" ]]
  inter_key="$(sql -qAt -c 'SELECT gen_random_uuid()' </dev/null)"
  [[ "$inter_key" =~ ^[0-9a-f-]{36}$ ]]
  rm -f "$work/release"
  cba_hold_until_observed "$work" "ROLLBACK" >"$work/inter-site-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL statement_timeout='24s';
SELECT pg_advisory_xact_lock(hashtextextended('powerhub-financial-settlement-site:$tenant:$site',0));
SET LOCAL application_name='cba_inter_site_lower';
SQL
  raw_holder=$!
  holder_ready=false
  for _ in $(seq 1 55); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity
      WHERE datname=current_database() AND application_name='cba_inter_site_lower' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$holder_ready" == true ]] || { cat "$work/inter-site-holder" >&2; exit 1; }
  sql -qAt >"$work/inter-site-transfer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_inter_site_reverse';
SET LOCAL statement_timeout='26s';
SELECT public.powerhub_transfer_company_accounts_inter_site_idempotent(
 $tenant,$sibling_site,$site,$actor,$sibling_account,$account,3,'Disposable reverse inter-site transfer','$inter_key');
COMMIT;
SQL
  writer=$!
  blocked=false
  for _ in $(seq 1 55); do
    if [[ "$(sql -qAt <<SQL
WITH scope_keys AS (
 SELECT hashtextextended('powerhub-financial-settlement-site:$tenant:$site',0) AS low,
        hashtextextended('powerhub-financial-settlement-site:$tenant:$sibling_site',0) AS high
)
SELECT EXISTS (
 SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 JOIN pg_locks l ON l.pid=w.pid CROSS JOIN scope_keys k
 WHERE w.datname=current_database() AND h.datname=current_database()
   AND w.application_name='cba_inter_site_reverse' AND h.application_name='cba_inter_site_lower'
   AND l.locktype='advisory' AND l.objsubid=1 AND NOT l.granted
   AND l.classid::bigint=((k.low>>32)&4294967295) AND l.objid::bigint=(k.low&4294967295)
   AND NOT EXISTS (SELECT 1 FROM pg_locks held WHERE held.pid=w.pid AND held.locktype='advisory'
     AND held.objsubid=1 AND held.granted AND held.classid::bigint=((k.high>>32)&4294967295)
     AND held.objid::bigint=(k.high&4294967295))
);
SQL
)" == t ]]; then blocked=true; break; fi
    kill -0 "$writer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/inter-site-transfer" >&2; exit 1; }
  : >"$work/release"
  wait "$raw_holder"; raw_holder=
  wait "$writer" || { cat "$work/inter-site-transfer" >&2; exit 1; }; writer=
  [[ "$(sql -qAt <<SQL
SET ROLE service_role;
WITH replay AS (
 SELECT public.powerhub_transfer_company_accounts_inter_site_idempotent(
  $tenant,$sibling_site,$site,$actor,$sibling_account,$account,3,'Disposable reverse inter-site transfer','$inter_key') AS result
)
SELECT result->>'alreadyCreated'='true'
 AND (SELECT count(*) FROM public.account_transactions WHERE tenant_id=$tenant AND description='Disposable reverse inter-site transfer')=2
 AND EXISTS(SELECT 1 FROM public.account_transactions a WHERE a.id=(result->>'sourceId')::bigint
  AND a.tenant_id=$tenant AND a.account_id=$sibling_account AND a.site_id=$sibling_site AND a.transaction_type='transfer_out' AND amount=3)
 AND EXISTS(SELECT 1 FROM public.account_transactions a WHERE a.id=(result->>'counterpartId')::bigint
  AND a.tenant_id=$tenant AND a.account_id=$account AND a.site_id=$site AND a.transaction_type='transfer_in' AND amount=3)
FROM replay;
SQL
)" == t ]]
  echo 'PR359_CBA_RESTORED_INTER_SITE_SETTLEMENT_ORDER_PASS; exact lower scope waited first; two branch entries; exact replay' >&2
  # The calendar holder never touches the financial account. While the
  # real writer is waiting on that exact calendar key, identify it as the
  # blocker of an exact account-row probe. The probe never commits.
  prove_account_held_at_calendar_wait() {
    local writer_app="$1" observed=false
    [[ -z "$closer" && -n "$writer" && -n "$raw_holder" ]]
    sql -qAt >"$work/account-calendar-probe" 2>&1 <<SQL &
BEGIN;
SET LOCAL application_name='cba_account_calendar_probe';
SET LOCAL statement_timeout='17s';
SELECT id FROM public.company_accounts WHERE tenant_id=$tenant AND id=$account FOR UPDATE;
ROLLBACK;
SQL
    closer=$!
    for _ in $(seq 1 40); do
      if [[ "$(sql -qAt <<SQL
SELECT EXISTS (
 SELECT 1 FROM pg_stat_activity probe
 JOIN pg_stat_activity blocked_writer ON blocked_writer.pid=ANY(pg_blocking_pids(probe.pid))
 WHERE probe.datname=current_database() AND blocked_writer.datname=current_database()
 AND probe.application_name='cba_account_calendar_probe'
 AND probe.wait_event_type='Lock' AND probe.wait_event IN ('transactionid','tuple')
 AND blocked_writer.application_name='$writer_app'
 AND blocked_writer.wait_event_type='Lock' AND blocked_writer.wait_event='advisory'
);
SQL
)" == t ]]; then observed=true; break; fi
      kill -0 "$closer" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$observed" == true ]] || { cat "$work/account-calendar-probe" >&2; echo "CB_A_CALENDAR_WRITER_ACCOUNT_ROW_NOT_HELD ($writer_app)" >&2; exit 1; }
  }
  finish_account_calendar_probe() {
    wait "$closer" || { cat "$work/account-calendar-probe" >&2; exit 1; }; closer=
    [[ "$(cat "$work/account-calendar-probe")" == "$account" ]]
  }
  # Observe a real expense posting against a one-way calendar lock.
  # The holder never takes source/row/settlement locks. Roll back the first
  # expense, then prove exact committed replay and its matched withdrawal.
  expense_key="$(sql -qAt -c 'SELECT gen_random_uuid()' </dev/null)"
  [[ "$expense_key" =~ ^[0-9a-f-]{36}$ ]]
  expense_call="SELECT expense_id,transaction_id FROM public.powerhub_create_expense_with_account_idempotent(
    $tenant,$site,$actor,NULL,$account,'other','Disposable expense calendar',1,'CBA-EXP-CALENDAR','$expense_key')"
  rm -f "$work/release"
  cba_hold_until_observed "$work" "ROLLBACK" >"$work/expense-period-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL statement_timeout='20s';
SELECT pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:$tenant:$site:'||
 to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM'),0));
SET LOCAL application_name='cba_expense_period_holder';
SQL
  raw_holder=$!
  holder_ready=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
      AND application_name='cba_expense_period_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$holder_ready" == true ]] || { cat "$work/expense-period-holder" >&2; exit 1; }
  sql -qAt >"$work/expense-rollback" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='21s';
SET LOCAL application_name='cba_expense_period_writer';
$expense_call;
ROLLBACK;
SQL
  writer=$!
  blocked=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt <<SQL
SELECT EXISTS(
 SELECT 1 FROM pg_stat_activity w
 JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 JOIN pg_locks l ON l.pid=w.pid
 CROSS JOIN LATERAL (SELECT hashtextextended('powerhub:accrual-period:$tenant:$site:'||
    to_char(w.xact_start AT TIME ZONE 'Asia/Gaza','YYYY-MM'),0) AS key) k
 WHERE w.datname=current_database() AND h.datname=current_database()
   AND w.application_name='cba_expense_period_writer' AND h.application_name='cba_expense_period_holder'
   AND l.locktype='advisory' AND NOT l.granted AND l.objsubid=1
   AND l.classid::bigint=((k.key>>32)&4294967295) AND l.objid::bigint=(k.key&4294967295));
SQL
)" == t ]]; then blocked=true; break; fi
    kill -0 "$writer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/expense-rollback" >&2; exit 1; }
  prove_account_held_at_calendar_wait cba_expense_period_writer
  : >"$work/release"
  wait "$raw_holder"; raw_holder=
  wait "$writer" || { cat "$work/expense-rollback" >&2; exit 1; }; writer=
  finish_account_calendar_probe
  expenseAccountBeforeCalendar=true
  [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.powerhub_expense_offline_operation_results
     WHERE tenant_id=$tenant AND operation_key='$expense_key')
     AND NOT EXISTS(SELECT 1 FROM public.expenses
       WHERE tenant_id=$tenant AND site_id=$site AND reference_no='CBA-EXP-CALENDAR')
     AND NOT EXISTS(SELECT 1 FROM public.account_transactions
       WHERE tenant_id=$tenant AND account_id=$account AND reference_no='CBA-EXP-CALENDAR')" </dev/null)" == t ]]
  # PostgreSQL RI checks request a parent key-share lock. Compare a
  # compatible non-key holder with an exclusive holder of the same actor.
  # The two cases use the same normal expense RPC and operation key.
  [[ "$(sql -qAt -c "SELECT EXISTS(
    SELECT 1 FROM pg_constraint c JOIN pg_attribute a
      ON a.attrelid=c.conrelid AND ARRAY[a.attnum]=c.conkey
    JOIN pg_trigger t ON t.tgconstraint=c.oid AND t.tgrelid=c.conrelid
    WHERE c.contype='f' AND c.convalidated AND NOT c.condeferrable
      AND c.conrelid='public.expenses'::regclass AND c.confrelid='public.users'::regclass
      AND a.attname='created_by_user_id' AND t.tgisinternal AND t.tgenabled='O'
      AND (t.tgtype & 4)=4)" </dev/null)" == t ]]
  expense_cursor() {
    sql -qAt -c "SELECT COALESCE((SELECT last_cursor FROM public.powerhub_sync_scope_state
      WHERE tenant_id=$tenant AND site_id=$site AND entity_type='expenses'),0)" </dev/null
  }
  expense_cursor_before="$(expense_cursor)"
  for actor_mode in compatible exclusive; do
    actor_lock="FOR UPDATE"
    actor_timeout="12s"
    if [[ "$actor_mode" == compatible ]]; then actor_lock="FOR NO KEY UPDATE"; actor_timeout="2s"; fi
    rm -f "$work/release"
    cba_hold_until_observed "$work" "ROLLBACK" >"$work/expense-fk-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL statement_timeout='15s';
SELECT id FROM public.users WHERE id=$actor $actor_lock;
SET LOCAL application_name='cba_expense_actor_holder';
SQL
    raw_holder=$!
    expense_actor_holder_ready() {
      [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='cba_expense_actor_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]
    }
    holder_ready=false
    for _ in $(seq 1 45); do
      if expense_actor_holder_ready; then holder_ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep .1
    done
    [[ "$holder_ready" == true ]] || { cat "$work/expense-fk-holder" >&2; exit 1; }
    sql -qAt >"$work/expense-fk-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_expense_actor_writer';
SET LOCAL lock_timeout='$actor_timeout';
SET LOCAL statement_timeout='15s';
$expense_call;
ROLLBACK;
SQL
    writer=$!
    if [[ "$actor_mode" == compatible ]]; then
      wait "$writer" || { cat "$work/expense-fk-writer" >&2; exit 1; }; writer=
      expense_actor_holder_ready
    else
      blocked=false
      for _ in $(seq 1 45); do
        if [[ "$(sql -qAt <<SQL
SELECT EXISTS(
 SELECT 1 FROM pg_stat_activity w
 JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 WHERE w.datname=current_database() AND h.datname=current_database()
   AND w.application_name='cba_expense_actor_writer' AND h.application_name='cba_expense_actor_holder'
   AND w.wait_event_type='Lock' AND w.wait_event IN ('transactionid','tuple') AND h.state='idle in transaction' AND h.wait_event='ClientRead'
   AND NOT EXISTS (
    SELECT 1 FROM (VALUES
     (hashtextextended('powerhub:accrual-period:$tenant:$site:'||to_char(w.xact_start AT TIME ZONE 'Asia/Gaza','YYYY-MM'),0)),
     (hashtextextended('powerhub-financial-settlement-site:$tenant:$site',0))
    ) AS required(key)
    WHERE NOT EXISTS (SELECT 1 FROM pg_locks l
      WHERE l.pid=w.pid AND l.granted AND l.locktype='advisory' AND l.objsubid=1
      AND l.classid::bigint=((required.key>>32)&4294967295) AND l.objid::bigint=(required.key&4294967295))
   )
);
SQL
)" == t ]]; then blocked=true; break; fi
        kill -0 "$writer" 2>/dev/null || break
        sleep .1
      done
      [[ "$blocked" == true ]] || { cat "$work/expense-fk-holder" "$work/expense-fk-writer" >&2; echo CB_A_EXPENSE_ACTOR_FK_ORDER_NOT_OBSERVED >&2; exit 1; }
    fi
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/expense-fk-holder" >&2; exit 1; }; raw_holder=
    [[ "$(head -n1 "$work/expense-fk-holder")" == "$actor" ]]
    if [[ -n "$writer" ]]; then
      wait "$writer" || { cat "$work/expense-fk-writer" >&2; exit 1; }; writer=
    fi
    [[ "$(cat "$work/expense-fk-writer")" =~ ^[1-9][0-9]*[|][1-9][0-9]*$ ]]
    [[ "$(expense_cursor)" == "$expense_cursor_before" ]]
    [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.expenses
       WHERE tenant_id=$tenant AND site_id=$site AND reference_no='CBA-EXP-CALENDAR')
       AND NOT EXISTS(SELECT 1 FROM public.account_transactions
       WHERE tenant_id=$tenant AND account_id=$account AND reference_no='CBA-EXP-CALENDAR')
       AND NOT EXISTS(SELECT 1 FROM public.powerhub_expense_offline_operation_results
       WHERE tenant_id=$tenant AND operation_key='$expense_key')" </dev/null)" == t ]]
  done
  expense_first="$(sql -qAt -c "SET ROLE service_role; $expense_call" </dev/null)"
  [[ "$expense_first" =~ ^[1-9][0-9]*[|][1-9][0-9]*$ ]]
  [[ "$(sql -qAt -c "SET ROLE service_role; $expense_call" </dev/null)" == "$expense_first" ]]
  [[ "$(sql -qAt <<SQL
SELECT (SELECT count(*) FROM public.expenses WHERE tenant_id=$tenant AND site_id=$site AND reference_no='CBA-EXP-CALENDAR')=1
 AND (SELECT count(*) FROM public.account_transactions WHERE tenant_id=$tenant AND account_id=$account AND reference_no='CBA-EXP-CALENDAR')=1
 AND EXISTS (
 SELECT 1 FROM public.powerhub_expense_offline_operation_results o
 JOIN public.expenses e ON e.id=o.expense_id AND e.tenant_id=o.tenant_id AND e.site_id=o.site_id
 JOIN public.account_transactions a ON a.id=o.transaction_id AND a.tenant_id=e.tenant_id
      AND a.site_id=e.site_id AND a.related_expense_id=e.id
 WHERE o.tenant_id=$tenant AND o.site_id=$site AND o.user_id=$actor AND o.operation_key='$expense_key'
   AND e.company_account_id=$account AND a.account_id=$account
   AND a.transaction_type='withdrawal' AND e.amount=1 AND a.amount=e.amount);
SQL
)" == t ]]
  [[ "$(expense_cursor)" == "$((expense_cursor_before+1))" ]]
  [[ "$(sql -qAt -c "SELECT count(*)=1 FROM public.powerhub_sync_changes
    WHERE tenant_id=$tenant AND site_id=$site AND entity_type='expenses' AND change_type='upsert'
      AND entity_id='${expense_first%|*}' AND cursor=$((expense_cursor_before+1))" </dev/null)" == t ]]
  echo 'PR359_CBA_RESTORED_EXPENSE_ACTOR_FK_ORDER_PASS compatible_no_key_update=true exact_exclusive_holder=true calendar_and_settlement_held=true rollback_no_posting_or_delta=true committed_retry_one_delta=true global_order_approved=false' >&2
  echo 'PR359_CBA_RESTORED_EXPENSE_CALENDAR_BOUNDARY_PASS; actual expense RPC waits on exact period key; rollback removes both rows; committed replay one scoped withdrawal; global order remains false' >&2
  # Cross-cohort ordinary workload: finish a normal issue, then let a
  # refund-return wait on that item until the issue commits (or rolls back).
  # The holder performs no additional writes after the waiter starts.
  for stock_outcome in COMMIT ROLLBACK; do
    stock_case="${stock_outcome,,}"
    stock_scope="$(sql -qAt <<SQL
BEGIN;
SET LOCAL ROLE service_role;
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
 VALUES($tenant,'CBA-RACE-$stock_case','Disposable return item','other','piece',0,$actor) RETURNING id AS item_id \gset
INSERT INTO public.inventory_warehouses(tenant_id,site_id,code,name,created_by_user_id)
 VALUES($tenant,$site,'CBA-STOCK-$stock_case','Disposable return warehouse',$actor) RETURNING id AS warehouse_id \gset
INSERT INTO public.suppliers(tenant_id,supplier_code,name,default_payment_terms_days,created_by_user_id)
 VALUES($tenant,'CBA-SUP-$stock_case','Disposable return supplier',30,$actor) RETURNING id AS supplier_id \gset
SELECT purchase_id FROM public.powerhub_inventory_create_purchase(
 $tenant,$site,$actor,:supplier_id,:warehouse_id,'CBA-RET-$stock_case',current_date,NULL,30,NULL,NULL,
 'cba-stock-return:purchase:$stock_case',jsonb_build_array(jsonb_build_object('item_id',:item_id,
 'quantity',8,'unit','piece','units_to_base_factor',1,'unit_price',2,'discount_amount',0,'tax_amount',0))) \gset
SELECT id AS line_id FROM public.supplier_purchase_lines WHERE tenant_id=$tenant AND purchase_id=:purchase_id \gset
SELECT purchase_id AS confirmed_id FROM public.powerhub_inventory_confirm_purchase($tenant,$site,$actor,:purchase_id) \gset
SELECT receipt_id FROM public.powerhub_inventory_receive_purchase(
 $tenant,$site,$actor,:purchase_id,current_date,'cba-stock-return:receipt:$stock_case',NULL,
 jsonb_build_array(jsonb_build_object('purchase_line_id',:line_id,'quantity',8))) \gset
SELECT :warehouse_id,:item_id,:purchase_id,:line_id,current_date;
COMMIT;
SQL
)"
    [[ "$stock_scope" =~ ^[1-9][0-9]*[|][1-9][0-9]*[|][1-9][0-9]*[|][1-9][0-9]*[|][0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]
    IFS='|' read -r stock_warehouse stock_item stock_purchase stock_line stock_date <<<"$stock_scope"
    stock_issue="SELECT movement_id FROM public.powerhub_inventory_record_stock_movement(
      $tenant,$site,$actor,$stock_warehouse,$stock_item,'issue',2,NULL,NULL,
      'CBA-RETURN-ISSUE-$stock_case',NULL,'cba-stock-return:issue:$stock_case')"
    stock_return="SELECT return_id,replayed FROM public.powerhub_inventory_return_to_supplier(
      $tenant,$site,$actor,$stock_purchase,'$stock_date','cba-stock-return:return:$stock_case','Disposable stock return',NULL,
      jsonb_build_array(jsonb_build_object('purchase_line_id',$stock_line,'quantity',1)),1,$account)"
    rm -f "$work/release"
    cba_hold_until_observed "$work" "$stock_outcome" >"$work/stock-issue-$stock_case" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='23s';
$stock_issue;
SET LOCAL application_name='cba_return_stock_holder';
SQL
    raw_holder=$!
    holder_ready=false
    for _ in $(seq 1 45); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='cba_return_stock_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$holder_ready" == true ]] || { cat "$work/stock-issue-$stock_case" >&2; exit 1; }
    sql -qAt >"$work/stock-return-$stock_case" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_return_stock_writer';
SET LOCAL statement_timeout='23s';
$stock_return;
COMMIT;
SQL
    writer=$!
    blocked=false
    for _ in $(seq 1 45); do
      if [[ "$(sql -qAt <<SQL
WITH key AS (SELECT hashtextextended('$tenant:inventory-stock:$stock_warehouse:$stock_item',0) AS k)
SELECT EXISTS(SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 JOIN pg_locks l ON l.pid=w.pid CROSS JOIN key
 WHERE w.datname=current_database() AND h.datname=current_database()
  AND w.application_name='cba_return_stock_writer' AND h.application_name='cba_return_stock_holder'
  AND l.locktype='advisory' AND l.objsubid=1 AND NOT l.granted
  AND l.classid::bigint=((k>>32)&4294967295) AND l.objid::bigint=(k&4294967295));
SQL
)" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$blocked" == true ]] || { cat "$work/stock-return-$stock_case" >&2; exit 1; }
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/stock-issue-$stock_case" >&2; exit 1; }; raw_holder=
    wait "$writer" || { cat "$work/stock-return-$stock_case" >&2; exit 1; }; writer=
    returned="$(grep -E '^[1-9][0-9]*[|]f$' "$work/stock-return-$stock_case")"
    [[ "$(sql -qAt -c "SET ROLE service_role; $stock_return" </dev/null)" == "${returned%|f}|t" ]]
    expected_stock=7; expected_issue_rows=0
    if [[ "$stock_outcome" == COMMIT ]]; then expected_stock=5; expected_issue_rows=1; fi
    [[ "$(sql -qAt <<SQL
SELECT sum(CASE WHEN movement_type='purchase_receipt' THEN quantity ELSE -quantity END)=$expected_stock
 AND sum(CASE WHEN movement_type='purchase_receipt' THEN total_cost_amount ELSE -total_cost_amount END)=2*$expected_stock
 AND count(*) FILTER(WHERE operation_key='cba-stock-return:issue:$stock_case')=$expected_issue_rows
 AND count(*) FILTER(WHERE movement_type='supplier_return')=1
 AND (SELECT count(*) FROM public.account_transactions WHERE tenant_id=$tenant AND site_id=$site
   AND account_id=$account AND related_supplier_return_id=${returned%|f} AND transaction_type='deposit' AND amount=1)=1
 AND (SELECT count(*) FROM public.supplier_ledger_entries WHERE tenant_id=$tenant AND site_id=$site
   AND supplier_return_id=${returned%|f} AND entry_type IN('supplier_return','credit_note'))=2
FROM public.inventory_stock_movements
WHERE tenant_id=$tenant AND site_id=$site AND warehouse_id=$stock_warehouse AND item_id=$stock_item;
SQL
)" == t ]]
  done
  echo 'PR359_CBA_RESTORED_STOCK_SUPPLIER_RETURN_BOUNDARY_PASS; ordinary issue commit and rollback; actual same stock key wait; quantity and cost parity; one refund and exact return replay; global order false' >&2
  # Observe the fresh return waiting for exactly its stock movement's D4
  # month without acquiring the settlement-site key. The already committed
  # return still replays while that same month is held by another backend.
  calendar_return="${stock_return/cba-stock-return:return:$stock_case/cba-stock-return:calendar}"
  [[ "$calendar_return" != "$stock_return" ]]
  rm -f "$work/release"
  cba_hold_until_observed "$work" "ROLLBACK" >"$work/supplier-period-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL statement_timeout='22s';
SELECT pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:$tenant:$site:'||
 to_char((now() AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM'),0));
SET LOCAL application_name='cba_supplier_period_holder';
SQL
  raw_holder=$!
  holder_ready=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
      AND application_name='cba_supplier_period_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$holder_ready" == true ]] || { cat "$work/supplier-period-holder" >&2; exit 1; }
  [[ "$(sql -qAt <<SQL
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL lock_timeout='2s';
$stock_return;
ROLLBACK;
SQL
)" == "${returned%|f}|t" ]]
  sql -qAt >"$work/supplier-before-settlement" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_supplier_period_writer';
SET LOCAL statement_timeout='22s';
$calendar_return;
ROLLBACK;
SQL
  writer=$!
  blocked=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt <<SQL
SELECT EXISTS (
 SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 JOIN pg_locks l ON l.pid=w.pid
 CROSS JOIN LATERAL (
   SELECT hashtextextended('powerhub:accrual-period:$tenant:$site:'||
     to_char((w.xact_start AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM'),0) AS period_key,
     hashtextextended('powerhub-financial-settlement-site:$tenant:$site',0) AS settlement_key
 ) k
 WHERE w.datname=current_database() AND h.datname=current_database()
   AND w.application_name='cba_supplier_period_writer' AND h.application_name='cba_supplier_period_holder'
   AND l.locktype='advisory' AND l.objsubid=1 AND NOT l.granted
   AND l.classid::bigint=((k.period_key>>32)&4294967295) AND l.objid::bigint=(k.period_key&4294967295)
   AND NOT EXISTS (SELECT 1 FROM pg_locks held WHERE held.pid=w.pid AND held.locktype='advisory'
      AND held.objsubid=1 AND held.granted AND held.classid::bigint=((k.settlement_key>>32)&4294967295)
      AND held.objid::bigint=(k.settlement_key&4294967295))
);
SQL
)" == t ]]; then blocked=true; break; fi
    kill -0 "$writer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/supplier-before-settlement" >&2; exit 1; }
  prove_account_held_at_calendar_wait cba_supplier_period_writer
  : >"$work/release"
  wait "$raw_holder" || { cat "$work/supplier-period-holder" >&2; exit 1; }; raw_holder=
  wait "$writer" || { cat "$work/supplier-before-settlement" >&2; exit 1; }; writer=
  finish_account_calendar_probe
  supplierRefundAccountBeforeCalendar=true
  [[ "$(cat "$work/supplier-before-settlement")" =~ ^[1-9][0-9]*[|]f$ ]]
  [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.supplier_purchase_returns
    WHERE tenant_id=$tenant AND site_id=$site AND operation_key='cba-stock-return:calendar')
    AND (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site
    AND warehouse_id=$stock_warehouse AND item_id=$stock_item AND movement_type='supplier_return')=1" </dev/null)" == t ]]
  echo 'PR359_CBA_RESTORED_SUPPLIER_CALENDAR_BEFORE_SETTLEMENT_PASS; exact month wait before site key, replay untouched, rollback clean; global order false' >&2
  observed_lock_witnesses+=("supplier_calendar_before_settlement")
  # Use the two received purchases above to exercise both installed overloads.
  # First isolate the obsolete equal-number mutex; then prove the real account
  # row still serializes each write. Keep all activity in this disposable clone.
  for reversal_arm in regular flexible; do
    reversal_rpc=powerhub_inventory_reverse_supplier_payment
    reversal_purchase='CBA-RET-commit'
    if [[ "$reversal_arm" == flexible ]]; then
      reversal_rpc=powerhub_inventory_reverse_supplier_payment_flexible
      reversal_purchase='CBA-RET-rollback'
    fi
    reversal_payment="$(sql -qAt <<SQL
SET ROLE service_role;
SELECT id AS purchase_id FROM public.supplier_purchases
WHERE tenant_id=$tenant AND site_id=$site AND supplier_invoice_no='$reversal_purchase' \gset
SELECT payment_id FROM public.powerhub_inventory_record_supplier_payment(
  $tenant,$site,$actor,:purchase_id,$account,1,current_date,
  'CBA-REV-PAY-$reversal_arm','Disposable reversal payment','cba-rev:pay:$reversal_arm');
SQL
)"
    [[ "$reversal_payment" =~ ^[1-9][0-9]*$ ]]
    reversal_call="SELECT payment_id,status,replayed FROM public.$reversal_rpc(
      $tenant,$site,$actor,$reversal_payment,'Disposable contention reversal')"
    for reversal_lock in raw row; do
      if [[ "$reversal_lock" == raw ]]; then
        reversal_hold="SELECT pg_advisory_xact_lock($account::bigint)"
      else
        reversal_hold="SELECT id FROM public.company_accounts WHERE id=$account AND tenant_id=$tenant FOR UPDATE"
      fi
      rm -f "$work/release"
      cba_hold_until_observed "$work" "ROLLBACK" >"$work/reversal-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL statement_timeout='20s';
$reversal_hold;
SET LOCAL application_name='cba_reversal_account_holder';
SQL
      raw_holder=$!
      holder_ready=false
      for _ in $(seq 1 40); do
        if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity
          WHERE datname=current_database() AND application_name='cba_reversal_account_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
        kill -0 "$raw_holder" 2>/dev/null || break
        sleep 0.1
      done
      [[ "$holder_ready" == true ]] || { cat "$work/reversal-holder" >&2; exit 1; }
      if [[ "$reversal_lock" == raw ]]; then
        [[ "$(sql -qAt <<SQL
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL lock_timeout='2s';
$reversal_call;
ROLLBACK;
SQL
)" == "$reversal_payment|reversed|f" ]]
        [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
          AND application_name='cba_reversal_account_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]
        [[ "$(sql -qAt -c "SELECT status='posted' AND NOT EXISTS(SELECT 1 FROM public.account_transactions
          WHERE tenant_id=$tenant AND account_id=$account AND reference_no='REV-SUPPLIER-PAYMENT-$reversal_payment')
          AND NOT EXISTS(SELECT 1 FROM public.supplier_ledger_entries WHERE tenant_id=$tenant AND site_id=$site
          AND supplier_payment_id=$reversal_payment AND entry_type='reversal')
          FROM public.supplier_payments WHERE tenant_id=$tenant AND site_id=$site AND id=$reversal_payment" </dev/null)" == t ]]
      else
        sql -qAt >"$work/reversal-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_reversal_account_writer';
SET LOCAL statement_timeout='20s';
$reversal_call;
COMMIT;
SQL
        writer=$!
        blocked=false
        for _ in $(seq 1 40); do
          if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity w
            JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
            JOIN pg_locks l ON l.pid=w.pid AND NOT l.granted AND l.locktype='transactionid'
            JOIN pg_locks held ON held.pid=h.pid AND held.granted AND held.transactionid=l.transactionid
            WHERE w.datname=current_database() AND h.datname=current_database()
              AND w.application_name='cba_reversal_account_writer' AND h.application_name='cba_reversal_account_holder')" </dev/null)" == t ]]; then blocked=true; break; fi
          kill -0 "$writer" 2>/dev/null || break
          sleep 0.1
        done
        [[ "$blocked" == true ]] || { cat "$work/reversal-writer" >&2; exit 1; }
      fi
      : >"$work/release"
      wait "$raw_holder" || { cat "$work/reversal-holder" >&2; exit 1; }; raw_holder=
      if [[ "$reversal_lock" == row ]]; then
        wait "$writer" || { cat "$work/reversal-writer" >&2; exit 1; }; writer=
        [[ "$(cat "$work/reversal-writer")" == "$reversal_payment|reversed|f" ]]
      fi
    done
    [[ "$(sql -qAt -c "SET ROLE service_role; $reversal_call" </dev/null)" == "$reversal_payment|reversed|t" ]]
    [[ "$(sql -qAt <<SQL
SELECT (SELECT count(*) FROM public.account_transactions WHERE tenant_id=$tenant AND account_id=$account
 AND reference_no='REV-SUPPLIER-PAYMENT-$reversal_payment' AND transaction_type='deposit' AND amount=1)=1
 AND (SELECT count(*) FROM public.supplier_ledger_entries WHERE tenant_id=$tenant AND site_id=$site
 AND supplier_payment_id=$reversal_payment AND entry_type='reversal' AND credit_amount=1)=1;
SQL
)" == t ]]
  done
  echo 'PR359_CBA_RESTORED_SUPPLIER_REVERSAL_ACCOUNT_BOUNDARY_PASS; both entrypoints ignore obsolete equal key, wait on scoped row, roll back cleanly, and replay once; global order false' >&2
  # Exercise the real B416 workflow against an ordinary expense on the same
  # account. Establish its original GL evidence through public business RPCs,
  # with a separate test approver and no preregistered opening exemption.
  correction_scope="$(sql -qAt <<SQL
BEGIN;
WITH u AS (
 INSERT INTO auth.users(id,email,aud,role)
 VALUES(gen_random_uuid(),'cba-b416-checker@example.invalid','authenticated','authenticated')
 RETURNING id,email
)
INSERT INTO public.users(auth_user_id,email,name,role,account_status)
SELECT id,email,'Disposable B416 checker','user','active' FROM u RETURNING id AS checker \gset
INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
VALUES($tenant,:checker,'owner',true,'active');
SET LOCAL ROLE service_role;
SELECT id AS purchase FROM public.supplier_purchases
 WHERE tenant_id=$tenant AND site_id=$site AND supplier_invoice_no='CBA-RET-rollback' \gset
SELECT id AS purchase_ledger FROM public.supplier_ledger_entries
 WHERE tenant_id=$tenant AND site_id=$site AND purchase_id=:purchase AND entry_type='purchase' \gset
SELECT (public.powerhub_financial_gl_opening_create(
 $tenant,$site,$actor,(CURRENT_DATE-interval '1 month')::date,
 'CBA-B416-TEST-OPENING','Documented synthetic opening for restored CI only',
 'cba-b416-restored-opening','[{"accountCode":"1010","side":"debit","amount":500,"evidenceReference":"CI-CASH"},{"accountCode":"3100","side":"credit","amount":500,"evidenceReference":"CI-EQUITY"}]'::jsonb
 )->>'openingId')::bigint AS opening \gset
SELECT (public.powerhub_financial_gl_opening_post($tenant,$site,:opening,:checker)->>'entryId')::bigint AS opening_entry \gset
-- B416 dates are synthetic and scoped to this freshly created collector tenant.
-- Use the same Gaza business date as the purchase GL source plan. UTC may
-- still be in the prior period; retain actual posting and every GL guard.
\warn PR359_CBA_B416_PURCHASE_OBSERVATION_BEGIN
SELECT jsonb_build_object('database_current_date',CURRENT_DATE,'utc_date',(now() AT TIME ZONE 'UTC')::date,'gaza_date',(now() AT TIME ZONE 'Asia/Gaza')::date,
 'purchase_ledger_dates',(SELECT jsonb_object_agg(key,value) FROM jsonb_each(to_jsonb(l)) WHERE key ~* '(date|period|created_at|posted_at)'),
 'purchase_plan_dates',(SELECT jsonb_object_agg(key,value) FROM jsonb_each(public.powerhub_financial_gl_source_plan($tenant,$site,'supplier_ledger',:purchase_ledger)::jsonb) WHERE key ~* '(date|period|created_at|posted_at)')) AS b416_purchase_dates
 FROM public.supplier_ledger_entries l WHERE l.tenant_id=$tenant AND l.site_id=$site AND l.id=:purchase_ledger \gset
\warn PR359_CBA_B416_PURCHASE_DATE_OBSERVED :b416_purchase_dates
SELECT (public.powerhub_financial_gl_post_source($tenant,$site,'supplier_ledger',:purchase_ledger,:checker)->>'entryId')::bigint AS purchase_entry \gset
SELECT payment_id FROM public.powerhub_inventory_record_supplier_payment(
 $tenant,$site,$actor,:purchase,$account,1,(now() AT TIME ZONE 'Asia/Gaza')::date,'CBA-B416-PAY','Disposable B416 original payment',
 'cba-b416-restored-original') \gset
SELECT id AS payment_ledger FROM public.supplier_ledger_entries WHERE tenant_id=$tenant
 AND site_id=$site AND supplier_payment_id=:payment_id AND entry_type='payment' \gset
\warn PR359_CBA_B416_PAYMENT_OBSERVATION_BEGIN
SELECT jsonb_build_object(
 'purchase_posted_dates',(SELECT jsonb_object_agg(x.key,x.value) FROM public.financial_gl_entries e CROSS JOIN LATERAL jsonb_each(to_jsonb(e)) x WHERE e.tenant_id=$tenant AND e.site_id=$site AND e.id=:purchase_entry AND x.key ~* '(date|period|created_at|posted_at)'),
 'purchase_posted_totals',(SELECT jsonb_agg(jsonb_build_object('account',x.account_code,'side',x.side,'amount',x.total) ORDER BY x.account_code,x.side) FROM (
   SELECT l.account_code,l.side,sum(l.amount) AS total FROM public.financial_gl_lines l WHERE l.tenant_id=$tenant AND l.site_id=$site AND l.entry_id=:purchase_entry GROUP BY l.account_code,l.side) x),
 'payment_ledger_dates',(SELECT jsonb_object_agg(x.key,x.value) FROM public.supplier_ledger_entries l CROSS JOIN LATERAL jsonb_each(to_jsonb(l)) x WHERE l.tenant_id=$tenant AND l.site_id=$site AND l.id=:payment_ledger AND x.key ~* '(date|period|created_at|posted_at)'),
 'payment_plan_dates',(SELECT jsonb_object_agg(key,value) FROM jsonb_each(public.powerhub_financial_gl_source_plan($tenant,$site,'supplier_ledger',:payment_ledger)::jsonb) WHERE key ~* '(date|period|created_at|posted_at)')) AS b416_payment_dates \gset
\warn PR359_CBA_B416_PAYMENT_DATE_OBSERVED :b416_payment_dates
SELECT (public.powerhub_financial_gl_post_source($tenant,$site,'supplier_ledger',:payment_ledger,:checker)->>'entryId')::bigint AS original_entry \gset
SELECT (public.powerhub_financial_supplier_payment_correction_request(
 $tenant,$site,:payment_id,$actor,'Disposable restored B416 boundary test','cba-b416-restored-request'
 )->>'correctionId')::bigint AS correction \gset
SELECT :checker,:payment_id,:original_entry,:correction;
COMMIT;
SQL
)"
  [[ "$correction_scope" =~ ^[1-9][0-9]*[|][1-9][0-9]*[|][1-9][0-9]*[|][1-9][0-9]*$ ]]
  IFS='|' read -r b416_checker b416_payment b416_original b416_id <<<"$correction_scope"
  b416_approve="SELECT result->>'entryId',result->>'status',result->>'alreadyPosted'
    FROM public.powerhub_financial_supplier_payment_correction_approve_post($tenant,$site,$b416_id,$b416_checker) AS t(result)"
  b416_expense_key="$(sql -qAt -c 'SELECT gen_random_uuid()' </dev/null)"
  [[ "$b416_expense_key" =~ ^[0-9a-f-]{36}$ ]]
  rm -f "$work/release"
  cba_hold_until_observed "$work" COMMIT >"$work/b416-expense" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_b416_expense_holder';
SET LOCAL statement_timeout='25s';
SELECT expense_id FROM public.powerhub_create_expense_with_account_idempotent(
 $tenant,$site,$actor,NULL,$account,'other','Disposable expense before B416',1,'CBA-B416-EXP','$b416_expense_key');
SQL
  raw_holder=$!
  holder_ready=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='cba_b416_expense_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$holder_ready" == true ]] || { cat "$work/b416-expense" >&2; exit 1; }
  sql -qAt >"$work/b416-approve" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_b416_approver';
SET LOCAL statement_timeout='25s';
$b416_approve;
ROLLBACK;
SQL
  writer=$!
  blocked=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt <<SQL
SELECT EXISTS (
 SELECT 1 FROM pg_stat_activity w
 JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 JOIN pg_locks waiting ON waiting.pid=w.pid AND NOT waiting.granted
    AND waiting.locktype IN ('transactionid','tuple')
 WHERE w.datname=current_database() AND h.datname=current_database()
  AND w.application_name='cba_b416_approver' AND h.application_name='cba_b416_expense_holder'
  AND NOT EXISTS(
   SELECT 1 FROM pg_locks l
   CROSS JOIN LATERAL (VALUES
      (hashtextextended('powerhub:accrual-period:$tenant:$site:'||
       to_char(w.xact_start AT TIME ZONE 'Asia/Gaza','YYYY-MM'),0)),
      (hashtextextended('powerhub:gl-site:$tenant:$site',0))
   ) k(key) WHERE l.pid=w.pid AND l.locktype='advisory' AND l.objsubid=1
     AND l.classid::bigint=((k.key>>32)&4294967295) AND l.objid::bigint=(k.key&4294967295)
  )
);
SQL
)" == t ]]; then blocked=true; break; fi
    kill -0 "$writer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/b416-expense" "$work/b416-approve" >&2; exit 1; }
  : >"$work/release"
  wait "$raw_holder" || { cat "$work/b416-expense" >&2; exit 1; }; raw_holder=
  wait "$writer" || { cat "$work/b416-approve" >&2; exit 1; }; writer=
  [[ "$(cat "$work/b416-approve")" =~ ^[1-9][0-9]*[|]posted[|]false$ ]]
  [[ "$(sql -qAt <<SQL
SELECT EXISTS(SELECT 1 FROM public.financial_supplier_payment_corrections
 WHERE tenant_id=$tenant AND site_id=$site AND id=$b416_id AND status='pending_review')
 AND EXISTS(SELECT 1 FROM public.supplier_payments WHERE tenant_id=$tenant
  AND site_id=$site AND id=$b416_payment AND status='posted')
 AND NOT EXISTS(SELECT 1 FROM public.financial_gl_entries WHERE tenant_id=$tenant
  AND site_id=$site AND reverses_entry_id=$b416_original)
 AND NOT EXISTS(SELECT 1 FROM public.account_transactions WHERE tenant_id=$tenant
  AND site_id=$site AND reference_no='REV-SUPPLIER-PAYMENT-'||$b416_payment AND transaction_type='deposit')
 AND NOT EXISTS(SELECT 1 FROM public.supplier_ledger_entries WHERE tenant_id=$tenant
  AND site_id=$site AND supplier_payment_id=$b416_payment AND entry_type='reversal');
SQL
)" == t ]]
  b416_committed="$(sql -qAt -c "SET ROLE service_role; $b416_approve" </dev/null)"
  [[ "$b416_committed" =~ ^[1-9][0-9]*[|]posted[|]false$ ]]
  # A posted replay may need the source-backed proof, but it must not
  # wait on the live row queue or report a permanent conflict for contention.
  for replay_holder_kind in supplier_payment company_account; do
    if [[ "$replay_holder_kind" == supplier_payment ]]; then
      replay_holder_id="$b416_payment"
      replay_holder_sql="SELECT id FROM public.supplier_payments WHERE tenant_id=$tenant AND site_id=$site AND id=$b416_payment FOR UPDATE"
    else
      replay_holder_id="$account"
      replay_holder_sql="SELECT id FROM public.company_accounts WHERE tenant_id=$tenant AND id=$account FOR UPDATE"
    fi
    rm -f "$work/release"
    cba_hold_until_observed "$work" ROLLBACK >"$work/b416-replay-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_b416_replay_holder';
SET LOCAL statement_timeout='12s';
$replay_holder_sql;
SQL
    raw_holder=$!
    holder_ready=false
    for _ in $(seq 1 45); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
          AND application_name='cba_b416_replay_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$holder_ready" == true ]] || { cat "$work/b416-replay-holder" >&2; exit 1; }
    if sql -qAt -v VERBOSITY=verbose -c "SET ROLE service_role; SET lock_timeout='2s'; SET statement_timeout='12s'; $b416_approve" </dev/null >"$work/b416-replay-busy" 2>&1; then
      echo 'CB_A_B416_POSTED_REPLAY_UNEXPECTED_SUCCESS_WITH_LOCKED_SOURCE' >&2; exit 1
    fi
    grep -Eq 'ERROR: +40001: B416_POSTED_REPLAY_SOURCE_BUSY' "$work/b416-replay-busy" ||
      { cat "$work/b416-replay-busy" >&2; exit 1; }
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/b416-replay-holder" >&2; exit 1; }; raw_holder=
    [[ "$(awk '/^[1-9][0-9]*$/' "$work/b416-replay-holder")" == "$replay_holder_id" ]]
  done
  [[ "$(sql -qAt -c "SET ROLE service_role; $b416_approve" </dev/null)" == "${b416_committed%|false}|true" ]]
  [[ "$(sql -qAt <<SQL
SELECT public.powerhub_financial_supplier_payment_correction_proof($tenant,$site,$b416_payment)='SOURCE_BACKED_REVERSAL_VALID'
 AND (SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=$tenant
  AND site_id=$site AND reverses_entry_id=$b416_original)=1
 AND (SELECT count(*) FROM public.account_transactions WHERE tenant_id=$tenant
  AND site_id=$site AND account_id=$account AND reference_no='REV-SUPPLIER-PAYMENT-'||$b416_payment
  AND transaction_type='deposit' AND amount=1)=1
 AND (SELECT count(*) FROM public.supplier_ledger_entries WHERE tenant_id=$tenant
  AND site_id=$site AND supplier_payment_id=$b416_payment AND entry_type='reversal' AND credit_amount=1)=1;
SQL
)" == t ]]
  echo 'PR359_CBA_RESTORED_B416_EXPENSE_ORDER_PASS; legitimate expense blocks correction before month/site keys; rollback clean and exact approval replay' >&2
  echo 'PR359_CBA_RESTORED_B416_POSTED_REPLAY_LOCKED_PARENTS_PASS retryable_source_and_account_busy=true exact_entry_after_release=true duplicate_posting=false' >&2
  # The transfer planner does not exercise the inter-site posting routine.
  # The holder touches just the lower account; it never requests another lock.
  gl_inter_source="$(sql -qAt -c "SELECT primary_transaction_id
    FROM public.company_account_movement_operations WHERE tenant_id=$tenant AND operation_key='$inter_key'" </dev/null)"
  [[ "$gl_inter_source" =~ ^[1-9][0-9]*$ && "$b416_checker" != "$actor" ]]
  rm -f "$work/release"
  cba_hold_until_observed "$work" ROLLBACK >"$work/gl-inter-account-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL statement_timeout='22s';
SELECT id FROM public.company_accounts WHERE tenant_id=$tenant AND id=$account FOR UPDATE;
SET LOCAL application_name='cba_gl_inter_low_holder';
SQL
  raw_holder=$!
  holder_ready=false
  for _ in $(seq 1 50); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
      AND application_name='cba_gl_inter_low_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$holder_ready" == true ]] || { cat "$work/gl-inter-account-holder" >&2; exit 1; }
  sql -qAt >"$work/gl-inter-posting" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_gl_inter_posting';
SET LOCAL statement_timeout='26s';
SELECT public.powerhub_financial_gl_post_inter_site_source(
 $tenant,$sibling_site,$gl_inter_source,$b416_checker) AS result \gset gl_inter_first_
SELECT public.powerhub_financial_gl_post_inter_site_source(
 $tenant,$sibling_site,$gl_inter_source,$b416_checker) AS result \gset gl_inter_replay_
WITH proof AS (SELECT :'gl_inter_first_result'::jsonb first_result, :'gl_inter_replay_result'::jsonb replay_result)
SELECT first_result->>'sourceId'='$gl_inter_source' AND first_result->>'alreadyPosted'='false'
 AND replay_result=(first_result||'{"alreadyPosted":true}'::jsonb)
 AND (SELECT count(*) FROM public.financial_gl_entries
  WHERE tenant_id=$tenant AND operation_key IN ('gl:inter-site:out:$inter_key','gl:inter-site:in:$inter_key'))=2
 AND (SELECT count(*) FROM public.financial_gl_lines
  WHERE tenant_id=$tenant AND entry_id IN ((first_result->>'fromEntryId')::bigint,(first_result->>'toEntryId')::bigint)
    AND amount=3)=4
FROM proof;
ROLLBACK;
SQL
  writer=$!
  blocked=false
  for _ in $(seq 1 50); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h
      ON h.pid=ANY(pg_blocking_pids(w.pid)) WHERE w.datname=current_database() AND h.datname=current_database()
      AND w.application_name='cba_gl_inter_posting' AND h.application_name='cba_gl_inter_low_holder'
      AND w.wait_event_type='Lock' AND w.wait_event <> 'advisory')" </dev/null)" == t ]]; then blocked=true; break; fi
    kill -0 "$writer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/gl-inter-posting" >&2; exit 1; }
  [[ "$(sql -qAt -c "SELECT id FROM public.company_accounts
    WHERE tenant_id=$tenant AND id=$sibling_account FOR UPDATE NOWAIT" </dev/null)" == "$sibling_account" ]]
  : >"$work/release"
  wait "$raw_holder" || { cat "$work/gl-inter-account-holder" >&2; exit 1; }; raw_holder=
  wait "$writer" || { cat "$work/gl-inter-posting" >&2; exit 1; }; writer=
  [[ "$(cat "$work/gl-inter-posting")" == t ]]
  [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.financial_gl_entries WHERE tenant_id=$tenant
    AND operation_key IN ('gl:inter-site:out:$inter_key','gl:inter-site:in:$inter_key'))" </dev/null)" == t ]]
  interSiteGlAccountOrderAndReplay=true
  echo 'PR359_CBA_RESTORED_INTER_SITE_GL_ACCOUNT_ORDER_PASS actual_posting=true lower_account_first=true higher_account_free=true exact_replay=true rollback_clean=true global_order_approved=false' >&2
  # Use two actual business operations on the same pair of accounts. Posting
  # targets an earlier transfer, so no source-operation row is shared.
  pair_key="$(sql -qAt -c 'SELECT gen_random_uuid()' </dev/null)"
  [[ "$pair_key" =~ ^[0-9a-f-]{36}$ ]]
  pair_transfer="SELECT public.powerhub_transfer_company_accounts_inter_site_idempotent(
   $tenant,$sibling_site,$site,$actor,$sibling_account,$account,1,'Disposable paired contention','$pair_key')->>'alreadyCreated'"
  pair_posting="SELECT public.powerhub_financial_gl_post_inter_site_source(
   $tenant,$sibling_site,$gl_inter_source,$b416_checker)->>'alreadyPosted'"
  # Share the low account and its site/month with a real expense. Earlier
  # posting-only proof already checks which account row is acquired first.
  expense_pair_key="$(sql -qAt -c 'SELECT gen_random_uuid()' </dev/null)"
  [[ "$expense_pair_key" =~ ^[0-9a-f-]{36}$ ]]
  pair_expense="SELECT expense_id FROM public.powerhub_create_expense_with_account_idempotent(
   $tenant,$site,$actor,NULL,$account,'other','Disposable GL expense contention',1,'CBA-INTER-GL-EXP','$expense_pair_key')
   \gset inter_expense_
SELECT EXISTS(SELECT 1 FROM public.expenses e
 JOIN public.account_transactions t ON t.id=$gl_inter_source AND t.tenant_id=e.tenant_id
 WHERE e.id=:inter_expense_expense_id AND e.site_id=$site AND e.company_account_id=$account
   AND to_char(e.occurred_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')=to_char(t.occurred_at AT TIME ZONE 'Asia/Gaza','YYYY-MM'))"
  for holder_lane in transfer posting expense posting_for_expense; do
    hold_expected=false
    wait_expected=false
    case "$holder_lane" in
      transfer) hold_call="$pair_transfer"; wait_call="$pair_posting";;
      posting) hold_call="$pair_posting"; wait_call="$pair_transfer";;
      expense) hold_call="$pair_expense"; wait_call="$pair_posting"; hold_expected=t;;
      posting_for_expense) hold_call="$pair_posting"; wait_call="$pair_expense"; wait_expected=t;;
    esac
    rm -f "$work/release"
    cba_hold_until_observed "$work" ROLLBACK >"$work/inter-business-holder-$holder_lane" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL statement_timeout='22s';
$hold_call;
SET LOCAL application_name='cba_inter_business_holder';
SQL
    raw_holder=$!
    holder_ready=false
    for _ in $(seq 1 50); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='cba_inter_business_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$holder_ready" == true ]] || { cat "$work/inter-business-holder-$holder_lane" >&2; exit 1; }
    sql -qAt >"$work/inter-business-waiter-$holder_lane" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='26s';
SET LOCAL application_name='cba_inter_business_waiter';
$wait_call;
ROLLBACK;
SQL
    writer=$!
    blocked=false
    for _ in $(seq 1 50); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h
        ON h.pid=ANY(pg_blocking_pids(w.pid)) WHERE w.datname=current_database() AND h.datname=current_database()
        AND w.application_name='cba_inter_business_waiter' AND h.application_name='cba_inter_business_holder'
        AND w.wait_event_type='Lock' AND w.wait_event <> 'advisory')" </dev/null)" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$blocked" == true ]] || { cat "$work/inter-business-waiter-$holder_lane" >&2; exit 1; }
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/inter-business-holder-$holder_lane" >&2; exit 1; }; raw_holder=
    wait "$writer" || { cat "$work/inter-business-waiter-$holder_lane" >&2; exit 1; }; writer=
    grep -Fxq "$hold_expected" "$work/inter-business-holder-$holder_lane"
    grep -Fxq "$wait_expected" "$work/inter-business-waiter-$holder_lane"
    [[ "$(sql -qAt <<SQL
SELECT NOT EXISTS(SELECT 1 FROM public.company_account_movement_operations WHERE tenant_id=$tenant AND operation_key='$pair_key')
 AND NOT EXISTS(SELECT 1 FROM public.account_transactions WHERE tenant_id=$tenant
    AND (description='Disposable paired contention' OR reference_no='CBA-INTER-GL-EXP'))
 AND NOT EXISTS(SELECT 1 FROM public.expenses WHERE tenant_id=$tenant AND reference_no='CBA-INTER-GL-EXP')
 AND NOT EXISTS(SELECT 1 FROM public.financial_gl_entries WHERE tenant_id=$tenant
  AND operation_key IN ('gl:inter-site:out:$inter_key','gl:inter-site:in:$inter_key'));
SQL
)" == t ]]
  done
  interSiteTransferAndGlBothStartOrders=true
  echo 'PR359_CBA_RESTORED_INTER_SITE_TRANSFER_GL_PAIR_PASS both_start_orders=true exact_business_blocker=true both_rolled_back=true no_global_acceptance=true' >&2
  interSiteGlExpenseBothStartOrders=true
  echo 'PR359_CBA_RESTORED_INTER_SITE_GL_EXPENSE_PAIR_PASS both_start_orders=true shared_account_site_period=true exact_business_blocker=true both_rolled_back=true no_global_acceptance=true' >&2
  # Use the real inter-site posting routine, but hold only one of the exact
  # D6 period keys at a time. The scoped proof does not close an actual period.
  gl_period="$(sql -qAt -c "SELECT to_char(occurred_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')
    FROM public.account_transactions WHERE tenant_id=$tenant AND id=$gl_inter_source" </dev/null)"
  [[ "$gl_period" =~ ^[0-9]{4}-[0-9]{2}$ ]]
  gl_low_site=$site; gl_high_site=$sibling_site
  if (( gl_low_site > gl_high_site )); then gl_low_site=$sibling_site; gl_high_site=$site; fi
  [[ "$gl_low_site" != "$gl_high_site" ]]
  for period_site in "$gl_low_site" "$gl_high_site"; do
    rm -f "$work/release"
    cba_hold_until_observed "$work" ROLLBACK >"$work/gl-d6-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL statement_timeout='22s';
SELECT pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:$tenant:$period_site:$gl_period',0));
SET LOCAL application_name='cba_gl_d6_period_holder';
SQL
    raw_holder=$!
    holder_ready=false
    for _ in $(seq 1 50); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
       AND application_name='cba_gl_d6_period_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$holder_ready" == true ]] || { cat "$work/gl-d6-holder" >&2; exit 1; }
    sql -qAt >"$work/gl-d6-waiter" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='26s';
SET LOCAL application_name='cba_gl_d6_posting_waiter';
$pair_posting;
ROLLBACK;
SQL
    writer=$!
    blocked=false
    for _ in $(seq 1 50); do
      if [[ "$(sql -qAt -c "WITH observed_keys AS (
       SELECT 'period_wait' AS kind, hashtextextended('powerhub:accrual-period:$tenant:$period_site:$gl_period',0) AS key
       UNION ALL SELECT 'period_low', hashtextextended('powerhub:accrual-period:$tenant:$gl_low_site:$gl_period',0)
       UNION ALL SELECT 'period_high',hashtextextended('powerhub:accrual-period:$tenant:$gl_high_site:$gl_period',0)
       UNION ALL SELECT 'gl_low',hashtextextended('powerhub:gl-site:$tenant:$gl_low_site',0)
       UNION ALL SELECT 'gl_high',hashtextextended('powerhub:gl-site:$tenant:$gl_high_site',0)
      ), observed AS (
       SELECT k.kind,l.granted FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
       JOIN pg_locks l ON l.pid=w.pid AND l.locktype='advisory' AND l.objsubid=1
       JOIN observed_keys k ON l.classid::bigint=((k.key>>32)&4294967295) AND l.objid::bigint=(k.key&4294967295)
       WHERE w.datname=current_database() AND w.wait_event='advisory'
        AND w.application_name='cba_gl_d6_posting_waiter' AND h.application_name='cba_gl_d6_period_holder'
      ) SELECT EXISTS(SELECT 1 FROM observed WHERE kind='period_wait' AND NOT granted)
        AND EXISTS(SELECT 1 FROM observed WHERE kind='period_low' AND granted)=($period_site=$gl_high_site)
        AND NOT EXISTS(SELECT 1 FROM observed WHERE kind IN ('period_high','gl_low','gl_high') AND granted)" </dev/null)" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$blocked" == true ]] || { cat "$work/gl-d6-holder" "$work/gl-d6-waiter" >&2; exit 1; }
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/gl-d6-holder" >&2; exit 1; }; raw_holder=
    wait "$writer" || { cat "$work/gl-d6-waiter" >&2; exit 1; }; writer=
    [[ "$(cat "$work/gl-d6-waiter")" == false ]]
    [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.financial_gl_entries WHERE tenant_id=$tenant
      AND operation_key IN ('gl:inter-site:out:$inter_key','gl:inter-site:in:$inter_key'))" </dev/null)" == t ]]
  done
  interSiteGlBothCloseKeysBeforeGlSites=true
  echo 'PR359_CBA_RESTORED_INTER_SITE_GL_BOTH_CLOSE_KEYS_PASS exact_keys=true ascending_sites=true before_gl_site=true rolled_back=true actual_period_close=false global_order_approved=false' >&2
  # B310 source creation takes both calendar keys before either settlement
  # key. Hold one exact key at a time; this does not close the current month.
  transfer_period="$(sql -qAt -c "SELECT to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM')" </dev/null)"
  [[ "$transfer_period" =~ ^[0-9]{4}-[0-9]{2}$ ]]
  calendar_transfer_key="$(sql -qAt -c 'SELECT gen_random_uuid()' </dev/null)"
  [[ "$calendar_transfer_key" =~ ^[0-9a-f-]{36}$ ]]
  calendar_transfer="SELECT public.powerhub_transfer_company_accounts_inter_site_idempotent(
   $tenant,$sibling_site,$site,$actor,$sibling_account,$account,1,
   'CBA calendar transfer $calendar_transfer_key','$calendar_transfer_key')->>'alreadyCreated'"
  for period_site in "$gl_low_site" "$gl_high_site"; do
    rm -f "$work/release"
    cba_hold_until_observed "$work" ROLLBACK >"$work/transfer-calendar-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL statement_timeout='22s';
SELECT pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:$tenant:$period_site:$transfer_period',0));
SET LOCAL application_name='cba_inter_transfer_calendar_holder';
SQL
    raw_holder=$!
    holder_ready=false
    for _ in $(seq 1 50); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
       AND application_name='cba_inter_transfer_calendar_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$holder_ready" == true ]] || { cat "$work/transfer-calendar-holder" >&2; exit 1; }
    sql -qAt >"$work/transfer-calendar-waiter" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='26s';
SET LOCAL application_name='cba_inter_transfer_calendar_waiter';
$calendar_transfer;
ROLLBACK;
SQL
    writer=$!
    blocked=false
    for _ in $(seq 1 50); do
      if [[ "$(sql -qAt -c "WITH observed_keys AS (
       SELECT 'period_wait' AS kind, hashtextextended('powerhub:accrual-period:$tenant:$period_site:$transfer_period',0) AS key
       UNION ALL SELECT 'period_low', hashtextextended('powerhub:accrual-period:$tenant:$gl_low_site:$transfer_period',0)
       UNION ALL SELECT 'period_high',hashtextextended('powerhub:accrual-period:$tenant:$gl_high_site:$transfer_period',0)
       UNION ALL SELECT 'settlement_low',hashtextextended('powerhub-financial-settlement-site:$tenant:$gl_low_site',0)
       UNION ALL SELECT 'settlement_high',hashtextextended('powerhub-financial-settlement-site:$tenant:$gl_high_site',0)
      ), observed AS (
       SELECT k.kind,l.granted FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
       JOIN pg_locks l ON l.pid=w.pid AND l.locktype='advisory' AND l.objsubid=1
       JOIN observed_keys k ON l.classid::bigint=((k.key>>32)&4294967295) AND l.objid::bigint=(k.key&4294967295)
       WHERE w.datname=current_database() AND w.wait_event='advisory'
        AND w.application_name='cba_inter_transfer_calendar_waiter' AND h.application_name='cba_inter_transfer_calendar_holder'
      ) SELECT EXISTS(SELECT 1 FROM observed WHERE kind='period_wait' AND NOT granted)
        AND EXISTS(SELECT 1 FROM observed WHERE kind='period_low' AND granted)=($period_site=$gl_high_site)
        AND NOT EXISTS(SELECT 1 FROM observed WHERE kind IN ('period_high','settlement_low','settlement_high') AND granted)" </dev/null)" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$blocked" == true ]] || { cat "$work/transfer-calendar-holder" "$work/transfer-calendar-waiter" >&2; exit 1; }
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/transfer-calendar-holder" >&2; exit 1; }; raw_holder=
    wait "$writer" || { cat "$work/transfer-calendar-waiter" >&2; exit 1; }; writer=
    [[ "$(cat "$work/transfer-calendar-waiter")" == false ]]
    [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.company_account_movement_operations
      WHERE tenant_id=$tenant AND operation_key='$calendar_transfer_key')
      AND NOT EXISTS(SELECT 1 FROM public.account_transactions WHERE tenant_id=$tenant
        AND description='CBA calendar transfer $calendar_transfer_key')" </dev/null)" == t ]]
  done
  interSiteTransferCalendarBeforeSettlement=true
  echo 'PR359_CBA_RESTORED_INTER_SITE_TRANSFER_CALENDAR_KEYS_PASS exact_keys=true ascending_sites=true before_settlement=true rolled_back=true actual_period_close=false global_order_approved=false' >&2
  # Real D6 waits for B310, then refuses the still-open current Gaza month.
  current_close_draft="$(sql -qAt <<SQL
SET ROLE service_role;
SELECT public.powerhub_financial_accrual_period_save_review(
 $tenant,$sibling_site,'$transfer_period',$actor,jsonb_build_object(
 'unbilled_service','No billable activity in disposable month',
 'invoice_cutoff','No invoices in disposable month',
 'supplier_reconciliation','No supplier activity in disposable month',
 'inventory_reconciliation','No stock activity in disposable month',
 'payroll_reconciliation','No payroll in disposable month',
 'depreciation_register','No assets in disposable month',
 'provision_assessment','No provisions in disposable month',
 'tax_reconciliation','No tax activity in disposable month'));
SQL
)"
  [[ "$current_close_draft" =~ ^[1-9][0-9]*$ ]]
  rm -f "$work/release"
  cba_hold_until_observed "$work" ROLLBACK >"$work/transfer-first-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL statement_timeout='22s';
$calendar_transfer;
SET LOCAL application_name='cba_transfer_first_holder';
SQL
  raw_holder=$!
  holder_ready=false
  for _ in $(seq 1 50); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
     AND application_name='cba_transfer_first_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$holder_ready" == true ]] || { cat "$work/transfer-first-holder" >&2; exit 1; }
  sql -qAt >"$work/transfer-first-waiter" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='26s';
SET LOCAL application_name='cba_transfer_first_close_waiter';
DO \$proof\$
BEGIN
 PERFORM public.powerhub_financial_accrual_period_lock(
   $tenant,$sibling_site,'$transfer_period',$b416_checker);
 RAISE EXCEPTION 'Expected D6 to reject the current month';
EXCEPTION WHEN SQLSTATE '22023' THEN
 IF SQLERRM <> 'ACCRUAL_PERIOD_NOT_FINISHED' THEN RAISE; END IF;
END
\$proof\$;
SELECT 'ACCRUAL_PERIOD_NOT_FINISHED';
ROLLBACK;
SQL
  closer=$!
  blocked=false
  for _ in $(seq 1 50); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity w
     JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
     JOIN pg_locks l ON l.pid=w.pid AND l.locktype='advisory' AND l.objsubid=1
     CROSS JOIN LATERAL (SELECT hashtextextended('powerhub:accrual-period:$tenant:$sibling_site:$transfer_period',0) AS k) a
     WHERE w.datname=current_database() AND w.wait_event='advisory'
       AND w.application_name='cba_transfer_first_close_waiter' AND h.application_name='cba_transfer_first_holder'
       AND NOT l.granted AND l.classid::bigint=((a.k>>32)&4294967295) AND l.objid::bigint=(a.k&4294967295))" </dev/null)" == t ]]; then blocked=true; break; fi
    kill -0 "$closer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/transfer-first-holder" "$work/transfer-first-waiter" >&2; exit 1; }
  : >"$work/release"
  wait "$raw_holder" || { cat "$work/transfer-first-holder" >&2; exit 1; }; raw_holder=
  wait "$closer" || { cat "$work/transfer-first-waiter" >&2; exit 1; }; closer=
  [[ "$(cat "$work/transfer-first-holder")" == false ]]
  [[ "$(cat "$work/transfer-first-waiter")" == ACCRUAL_PERIOD_NOT_FINISHED ]]
  [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM public.financial_accrual_period_reviews
       WHERE id=$current_close_draft AND tenant_id=$tenant AND site_id=$sibling_site
       AND period='$transfer_period' AND status='draft')
       AND NOT EXISTS(SELECT 1 FROM public.company_account_movement_operations
       WHERE tenant_id=$tenant AND operation_key='$calendar_transfer_key')
       AND NOT EXISTS(SELECT 1 FROM public.account_transactions WHERE tenant_id=$tenant
       AND description='CBA calendar transfer $calendar_transfer_key')" </dev/null)" == t ]]
  currentCloseWaitsOnInterSiteTransferThenRejects=true
  echo 'PR359_CBA_RESTORED_CURRENT_CLOSE_WAITS_ON_TRANSFER_PASS exact_blocker=true close_rejected=true transfer_rolled_back=true global_order_approved=false' >&2
  # Real D6 transaction versus the real B381 writer on an untouched historical
  # lane. Copy only the already validated transfer contract into new synthetic
  # rows; never retime existing rows or disable INSERT triggers.
  close_period="$(sql -qAt -c "SELECT to_char((now() AT TIME ZONE 'Asia/Gaza') - interval '6 months','YYYY-MM')" </dev/null)"
  [[ "$close_period" =~ ^[0-9]{4}-[0-9]{2}$ ]]
  close_key="$(sql -qAt -c 'SELECT gen_random_uuid()' </dev/null)"
  [[ "$close_key" =~ ^[0-9a-f-]{36}$ ]]
  close_source="$(sql -qAt <<SQL
SET ROLE service_role;
WITH original AS (
 SELECT * FROM public.company_account_movement_operations
 WHERE tenant_id=$tenant AND operation_key='$inter_key'
), dated_out AS (
 INSERT INTO public.account_transactions(tenant_id,account_id,site_id,related_account_id,
   transaction_type,amount,description,created_by_user_id,occurred_at)
 SELECT t.tenant_id,t.account_id,t.site_id,t.related_account_id,t.transaction_type,
   t.amount,t.description,t.created_by_user_id,'$close_period-15 12:00'::timestamp AT TIME ZONE 'Asia/Gaza'
 FROM original o JOIN public.account_transactions t ON t.id=o.primary_transaction_id AND t.tenant_id=o.tenant_id
 RETURNING id
), dated_in AS (
 INSERT INTO public.account_transactions(tenant_id,account_id,site_id,related_account_id,
   transaction_type,amount,description,created_by_user_id,occurred_at)
 SELECT t.tenant_id,t.account_id,t.site_id,t.related_account_id,t.transaction_type,
   t.amount,t.description,t.created_by_user_id,'$close_period-15 12:00'::timestamp AT TIME ZONE 'Asia/Gaza'
 FROM original o JOIN public.account_transactions t ON t.id=o.counterpart_transaction_id AND t.tenant_id=o.tenant_id
 RETURNING id
)
INSERT INTO public.company_account_movement_operations(tenant_id,operation_key,site_id,
 created_by_user_id,operation_type,payload_hash,primary_transaction_id,counterpart_transaction_id)
SELECT o.tenant_id,'$close_key',o.site_id,o.created_by_user_id,o.operation_type,o.payload_hash,x.id,y.id
FROM original o CROSS JOIN dated_out x CROSS JOIN dated_in y RETURNING primary_transaction_id;
SQL
)"
  [[ "$close_source" =~ ^[1-9][0-9]*$ && "$close_source" != "$gl_inter_source" ]]
  close_draft="$(sql -qAt <<SQL
SET ROLE service_role;
SELECT public.powerhub_financial_accrual_period_save_review(
 $tenant,$sibling_site,'$close_period',$actor,jsonb_build_object(
 'unbilled_service','No billable activity in disposable month',
 'invoice_cutoff','No invoices in disposable month',
 'supplier_reconciliation','No supplier activity in disposable month',
 'inventory_reconciliation','No stock activity in disposable month',
 'payroll_reconciliation','No payroll in disposable month',
 'depreciation_register','No assets in disposable month',
 'provision_assessment','No provisions in disposable month',
 'tax_reconciliation','No tax activity in disposable month'));
SQL
)"
  [[ "$close_draft" =~ ^[1-9][0-9]*$ ]]
  # The reverse direction must wait on the same physical key before D6 can close.
  rm -f "$work/release"
  cba_hold_until_observed "$work" ROLLBACK >"$work/gl-post-first-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL statement_timeout='22s';
SELECT public.powerhub_financial_gl_post_inter_site_source(
 $tenant,$sibling_site,$close_source,$b416_checker)->>'alreadyPosted';
SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=$tenant
 AND operation_key IN ('gl:inter-site:out:$close_key','gl:inter-site:in:$close_key');
SET LOCAL application_name='cba_gl_post_first_holder';
SQL
  raw_holder=$!
  holder_ready=false
  for _ in $(seq 1 50); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
     AND application_name='cba_gl_post_first_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$holder_ready" == true ]] || { cat "$work/gl-post-first-holder" >&2; exit 1; }
  sql -qAt >"$work/gl-post-first-waiter" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='26s';
SET LOCAL application_name='cba_gl_post_first_close_waiter';
SELECT public.powerhub_financial_accrual_period_lock(
 $tenant,$sibling_site,'$close_period',$b416_checker)->>'status';
ROLLBACK;
SQL
  closer=$!
  blocked=false
  for _ in $(seq 1 50); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity w
     JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
     JOIN pg_locks l ON l.pid=w.pid AND l.locktype='advisory' AND l.objsubid=1
     CROSS JOIN LATERAL (SELECT hashtextextended('powerhub:accrual-period:$tenant:$sibling_site:$close_period',0) AS k) a
     WHERE w.datname=current_database() AND w.wait_event='advisory'
       AND w.application_name='cba_gl_post_first_close_waiter' AND h.application_name='cba_gl_post_first_holder'
       AND NOT l.granted AND l.classid::bigint=((a.k>>32)&4294967295) AND l.objid::bigint=(a.k&4294967295))" </dev/null)" == t ]]; then blocked=true; break; fi
    kill -0 "$closer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/gl-post-first-holder" "$work/gl-post-first-waiter" >&2; exit 1; }
  : >"$work/release"
  wait "$raw_holder" || { cat "$work/gl-post-first-holder" >&2; exit 1; }; raw_holder=
  wait "$closer" || { cat "$work/gl-post-first-waiter" >&2; exit 1; }; closer=
  [[ "$(cat "$work/gl-post-first-holder")" == $'false\n2' ]]
  [[ "$(cat "$work/gl-post-first-waiter")" == locked ]]
  [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM public.financial_accrual_period_reviews
       WHERE id=$close_draft AND tenant_id=$tenant AND site_id=$sibling_site
       AND period='$close_period' AND status='draft')
       AND NOT EXISTS(SELECT 1 FROM public.financial_gl_entries WHERE tenant_id=$tenant
       AND operation_key IN ('gl:inter-site:out:$close_key','gl:inter-site:in:$close_key'))" </dev/null)" == t ]]
  echo 'PR359_CBA_RESTORED_ACTUAL_CLOSE_WAITS_ON_INTER_SITE_GL_PASS exact_blocker=true both_rolled_back=true global_order_approved=false' >&2
  for outcome in ROLLBACK COMMIT; do
    rm -f "$work/release"
    cba_hold_until_observed "$work" "$outcome" >"$work/gl-close-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL statement_timeout='22s';
SELECT public.powerhub_financial_accrual_period_lock(
 $tenant,$sibling_site,'$close_period',$b416_checker)->>'status';
SET LOCAL application_name='cba_gl_actual_close_holder';
SQL
    raw_holder=$!
    holder_ready=false
    for _ in $(seq 1 50); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
       AND application_name='cba_gl_actual_close_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$holder_ready" == true ]] || { cat "$work/gl-close-holder" >&2; exit 1; }
    sql -qAt >"$work/gl-close-waiter" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='26s';
SET LOCAL application_name='cba_gl_actual_close_waiter';
SELECT public.powerhub_financial_gl_post_inter_site_source(
 $tenant,$sibling_site,$close_source,$b416_checker)->>'alreadyPosted';
SELECT count(*) FROM public.financial_gl_entries WHERE tenant_id=$tenant
 AND operation_key IN ('gl:inter-site:out:$close_key','gl:inter-site:in:$close_key');
ROLLBACK;
SQL
    writer=$!
    blocked=false
    for _ in $(seq 1 50); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity w
       JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
       JOIN pg_locks l ON l.pid=w.pid AND l.locktype='advisory' AND l.objsubid=1
       CROSS JOIN LATERAL (SELECT hashtextextended('powerhub:accrual-period:$tenant:$sibling_site:$close_period',0) AS k) a
       WHERE w.datname=current_database() AND w.wait_event='advisory'
         AND w.application_name='cba_gl_actual_close_waiter' AND h.application_name='cba_gl_actual_close_holder'
         AND NOT l.granted AND l.classid::bigint=((a.k>>32)&4294967295) AND l.objid::bigint=(a.k&4294967295))" </dev/null)" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$blocked" == true ]] || { cat "$work/gl-close-holder" "$work/gl-close-waiter" >&2; exit 1; }
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/gl-close-holder" >&2; exit 1; }; raw_holder=
    [[ "$(grep -cx locked "$work/gl-close-holder")" == 1 ]]
    if [[ "$outcome" == ROLLBACK ]]; then
      wait "$writer" || { cat "$work/gl-close-waiter" >&2; exit 1; }; writer=
      [[ "$(cat "$work/gl-close-waiter")" == $'false\n2' ]]
      close_status=draft
    else
      if wait "$writer"; then cat "$work/gl-close-waiter" >&2; exit 1; fi
      writer=
      grep -q 'ERROR: *GL_B38_PERIOD_LOCKED' "$work/gl-close-waiter"
      close_status=locked
    fi
    [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM public.financial_accrual_period_reviews
       WHERE id=$close_draft AND tenant_id=$tenant AND site_id=$sibling_site
       AND period='$close_period' AND status='$close_status')
       AND NOT EXISTS(SELECT 1 FROM public.financial_gl_entries WHERE tenant_id=$tenant
       AND operation_key IN ('gl:inter-site:out:$close_key','gl:inter-site:in:$close_key'))" </dev/null)" == t ]]
  done
  interSiteGlAgainstActualMonthClose=true
  echo 'PR359_CBA_RESTORED_INTER_SITE_GL_ACTUAL_CLOSE_PASS exact_blocker=true rollback_allows_two_entries=true commit_denies=true global_order_approved=false' >&2
  # D6 holds a calendar key while building a snapshot. Check whether an
  # active account row associated with that exact site is a reverse edge,
  # without treating a positive result as a proof about every close path.
  d6_account_independent_cases=0
  for d6_months_back in 2 3; do
    d6_expected_expense=0
    d6_month="$(sql -qAt -c "SELECT to_char((now() AT TIME ZONE 'Asia/Gaza') - make_interval(months => $d6_months_back),'YYYY-MM')" </dev/null)"
    [[ "$d6_month" =~ ^[0-9]{4}-[0-9]{2}$ ]]
    if [[ "$d6_months_back" == 3 ]]; then
      # A dated, linked fixture on a fresh site in this disposable restore.
      # Normal INSERT triggers stay enabled; no historical operation is altered.
      d6_expected_expense=7.25
      d6_expense="$(sql -qAt <<SQL
SET ROLE service_role;
INSERT INTO public.expenses(
 tenant_id,site_id,company_account_id,category,description,amount,
 expense_classification,occurred_at,reference_no,created_by_user_id
) VALUES($tenant,$sibling_site,$sibling_account,'other','Disposable historical expense',
 $d6_expected_expense,'operating',('$d6_month-15 12:00'::timestamp AT TIME ZONE 'Asia/Gaza'),
 'CBA-D6-HISTORICAL-EXP',$actor) RETURNING id;
SQL
)"
      [[ "$d6_expense" =~ ^[1-9][0-9]*$ ]]
    fi
    d6_draft="$(sql -qAt <<SQL
SET ROLE service_role;
SELECT public.powerhub_financial_accrual_period_save_review(
 $tenant,$sibling_site,'$d6_month',$actor,jsonb_build_object(
 'unbilled_service','Verified no billable activity in disposable month',
 'invoice_cutoff','Verified no invoices in disposable month',
 'supplier_reconciliation','Verified no supplier activity in disposable month',
 'inventory_reconciliation','Verified no stock activity in disposable month',
 'payroll_reconciliation','Verified no payroll in disposable month',
 'depreciation_register','Verified no assets in disposable month',
 'provision_assessment','Verified no provisions in disposable month',
 'tax_reconciliation','Verified no tax activity in disposable month'));
SQL
)"
    [[ "$d6_draft" =~ ^[1-9][0-9]*$ ]]
    rm -f "$work/release"
    cba_hold_until_observed "$work" ROLLBACK >"$work/d6-account-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_d6_account_holder';
SET LOCAL statement_timeout='25s';
SELECT a.id FROM public.company_accounts a JOIN public.company_account_sites s
 ON s.tenant_id=a.tenant_id AND s.account_id=a.id
 WHERE a.tenant_id=$tenant AND a.id=$sibling_account AND s.site_id=$sibling_site FOR UPDATE OF a;
SQL
    raw_holder=$!
    holder_ready=false
    for _ in $(seq 1 45); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='cba_d6_account_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$holder_ready" == true ]] || { cat "$work/d6-account-holder" >&2; exit 1; }
    d6_closed="$(sql -qAt <<SQL
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL lock_timeout='2s';
SELECT result->>'id',result->>'status',result->>'alreadyLocked',result->>'sourceFingerprint'
FROM public.powerhub_financial_accrual_period_lock($tenant,$sibling_site,'$d6_month',$b416_checker) AS t(result);
-- The RPC stays under service_role; use the disposable observer role only
-- for cross-session wait-event visibility, with the same transaction locks.
RESET ROLE;
SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
    AND application_name='cba_d6_account_holder' AND state='idle in transaction' AND wait_event='ClientRead'),
 EXISTS(SELECT 1 FROM pg_locks l CROSS JOIN LATERAL
    (SELECT hashtextextended('powerhub:accrual-period:$tenant:$sibling_site:$d6_month',0)) k(key)
    WHERE l.pid=pg_backend_pid() AND l.locktype='advisory' AND l.granted AND l.objsubid=1
     AND l.classid::bigint=((k.key>>32)&4294967295) AND l.objid::bigint=(k.key&4294967295));
COMMIT;
SQL
)"
    if ! [[ "${d6_closed%$'\n'*}" =~ ^[1-9][0-9]*[|]locked[|]false[|][a-f0-9]{32}$ &&
         "${d6_closed##*$'\n'}" == 't|t' && "${d6_closed%%|*}" == "$d6_draft" ]]; then
      printf 'CB_A_D6_CLOSE_OBSERVATION_MISMATCH: %q\n' "$d6_closed" >&2
      cat "$work/d6-account-holder" >&2
      exit 1
    fi
    d6_fingerprint="$(printf '%s\n' "$d6_closed" | sed -n '1s/.*|//p')"
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/d6-account-holder" >&2; exit 1; }; raw_holder=
    [[ "$(grep -E '^[1-9][0-9]*$' "$work/d6-account-holder")" == "$sibling_account" ]]
    [[ "$(sql -qAt <<SQL
SET ROLE service_role;
SELECT (public.powerhub_financial_accrual_period_lock($tenant,$sibling_site,'$d6_month',$b416_checker)->>'alreadyLocked')='true'
 AND (public.powerhub_financial_accrual_period_review_status($tenant,$sibling_site,'$d6_month')->>'sourceFingerprint')='$d6_fingerprint'
 AND (public.powerhub_financial_accrual_period_review_status($tenant,$sibling_site,'$d6_month')->>'driftDetected')='false'
 AND EXISTS(SELECT 1 FROM public.financial_accrual_period_reviews
 WHERE tenant_id=$tenant AND site_id=$sibling_site AND period='$d6_month' AND id=$d6_draft
    AND prepared_by_user_id=$actor AND locked_by_user_id=$b416_checker AND status='locked'
    AND (locked_snapshot->>'operatingDirectExpenses')::numeric=$d6_expected_expense);
SQL
)" == t ]]
    d6_account_independent_cases=$((d6_account_independent_cases+1))
    if [[ "$d6_months_back" == 2 ]]; then
      echo 'PR359_CBA_RESTORED_D6_CLOSE_ACCOUNT_INDEPENDENT_PASS; completed empty scoped period while account row held; canonical month key and exact locked replay' >&2
    else
      echo 'PR359_CBA_RESTORED_D6_POPULATED_CLOSE_ACCOUNT_INDEPENDENT_PASS; recognized expense preserved while account row held; stable snapshot and replay' >&2
    fi
  done
  # Two legitimate opposite transfers in one site. Prove the reverse
  # request waits on the lower parsed warehouse ID (not request direction).
  warehouse_scope="$(sql -qAt <<SQL
BEGIN;
SET LOCAL ROLE service_role;
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
 VALUES($tenant,'CBA-RANK-WITNESS','Disposable transfer item','other','piece',0,$actor) RETURNING id AS item_id \gset
INSERT INTO public.inventory_warehouses(tenant_id,site_id,code,name,created_by_user_id)
 VALUES($tenant,$site,'CBA-RANK-LOW','Disposable transfer first warehouse',$actor) RETURNING id AS low_id \gset
INSERT INTO public.inventory_warehouses(tenant_id,site_id,code,name,created_by_user_id)
 VALUES($tenant,$site,'CBA-RANK-HIGH','Disposable transfer second warehouse',$actor) RETURNING id AS high_id \gset
SELECT movement_id FROM public.powerhub_inventory_record_stock_movement(
 $tenant,$site,$actor,:low_id,:item_id,'adjustment_in',10,2,NULL,'CBA-RANK-SEED-LOW','Disposable valuation seed','cba-rank:seed:low') \gset
SELECT movement_id FROM public.powerhub_inventory_record_stock_movement(
 $tenant,$site,$actor,:high_id,:item_id,'adjustment_in',10,2,NULL,'CBA-RANK-SEED-HIGH','Disposable valuation seed','cba-rank:seed:high') \gset
SELECT :item_id,:low_id,:high_id;
COMMIT;
SQL
)"
  [[ "$warehouse_scope" =~ ^[1-9][0-9]*[|][1-9][0-9]*[|][1-9][0-9]*$ ]]
  IFS='|' read -r warehouse_item warehouse_low warehouse_high <<<"$warehouse_scope"
  (( warehouse_low<warehouse_high ))
  warehouse_delta_cursor() {
    sql -qAt -c "SELECT last_cursor FROM public.powerhub_sync_scope_state
      WHERE tenant_id=$tenant AND site_id=$site AND entity_type='inventory_stock_movements'" </dev/null
  }
  warehouse_delta_before="$(warehouse_delta_cursor)"
  [[ "$warehouse_delta_before" =~ ^[1-9][0-9]*$ ]]
  warehouse_forward="SELECT transfer_id FROM public.powerhub_inventory_transfer_stock(
    $tenant,$site,$actor,$warehouse_item,$warehouse_low,$warehouse_high,3,'cba-rank:forward')"
  warehouse_reverse="SELECT transfer_id,replayed FROM public.powerhub_inventory_transfer_stock(
    $tenant,$site,$actor,$warehouse_item,$warehouse_high,$warehouse_low,2,'cba-rank:reverse')"
  rm -f "$work/release"
  cba_hold_until_observed "$work" COMMIT >"$work/warehouse-forward" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_warehouse_rank_forward';
$warehouse_forward;
SQL
  raw_holder=$!
  holder_ready=false
  for n in {1..70}; do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_warehouse_rank_forward' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$holder_ready" == true ]] || { cat "$work/warehouse-forward" >&2; exit 1; }
  # A separate connection must not see either cursor allocation or
  # journal rows while the real transfer is holding its transaction.
  [[ "$(sql -qAt <<SQL
SELECT coalesce(max(cursor),0)=$warehouse_delta_before
 AND NOT EXISTS (SELECT 1 FROM public.inventory_stock_transfers
   WHERE tenant_id=$tenant AND site_id=$site AND operation_key='cba-rank:forward')
FROM public.powerhub_sync_changes
WHERE tenant_id=$tenant AND site_id=$site AND entity_type='inventory_stock_movements';
SQL
)" == t && "$(warehouse_delta_cursor)" == "$warehouse_delta_before" ]]
  sql -qAt >"$work/warehouse-reverse" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_warehouse_rank_reverse';
SET LOCAL lock_timeout='12s';
$warehouse_reverse;
COMMIT;
SQL
  writer=$!
  blocked=false
  for n in {1..60}; do
    if [[ "$(sql -qAt <<SQL
WITH keys AS (
 SELECT hashtextextended('$tenant:inventory-stock:$warehouse_low:$warehouse_item',0) AS lower_key,
        hashtextextended('$tenant:inventory-stock:$warehouse_high:$warehouse_item',0) AS higher_key
)
SELECT EXISTS (
 SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 JOIN pg_locks l ON l.pid=w.pid CROSS JOIN keys k
 WHERE w.datname=current_database() AND h.datname=current_database()
 AND w.application_name='cba_warehouse_rank_reverse' AND h.application_name='cba_warehouse_rank_forward'
 AND k.lower_key<>k.higher_key AND l.locktype='advisory' AND l.objsubid=1 AND NOT l.granted
 AND l.classid::bigint=((k.lower_key>>32)&4294967295) AND l.objid::bigint=(k.lower_key&4294967295)
 AND NOT EXISTS(SELECT 1 FROM pg_locks u WHERE u.pid=w.pid AND u.locktype='advisory' AND u.objsubid=1
   AND u.granted AND u.classid::bigint=((k.higher_key>>32)&4294967295)
   AND u.objid::bigint=(k.higher_key&4294967295)));
SQL
)" == t ]]; then blocked=true; break; fi
    kill -0 "$writer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/warehouse-reverse" >&2; exit 1; }
  : >"$work/release"
  wait "$raw_holder" || { cat "$work/warehouse-forward" >&2; exit 1; }; raw_holder=
  wait "$writer" || { cat "$work/warehouse-reverse" >&2; exit 1; }; writer=
  warehouse_reverse_row="$(grep -E '^[1-9][0-9]*[|]f$' "$work/warehouse-reverse")"
  [[ "$(sql -qAt -c "SET ROLE service_role; $warehouse_reverse" </dev/null)" == "${warehouse_reverse_row%|f}|t" ]]
  [[ "$(sql -qAt <<SQL
WITH balances AS (
 SELECT warehouse_id,
  sum(CASE WHEN movement_type='adjustment_in' THEN quantity ELSE -quantity END) AS qty,
  sum(CASE WHEN movement_type='adjustment_in' THEN total_cost_amount ELSE -total_cost_amount END) AS valuation
 FROM public.inventory_stock_movements
 WHERE tenant_id=$tenant AND site_id=$site AND item_id=$warehouse_item
 GROUP BY warehouse_id
), transfers AS (
 SELECT t.id FROM public.inventory_stock_transfers t
 JOIN public.inventory_stock_movements o ON o.id=t.source_movement_id AND o.tenant_id=t.tenant_id
  AND o.site_id=t.site_id AND o.warehouse_id=t.source_warehouse_id AND o.item_id=t.item_id
  AND o.movement_type='issue' AND o.quantity=t.quantity AND o.total_cost_amount=t.total_cost_amount
 JOIN public.inventory_stock_movements i ON i.id=t.destination_movement_id AND i.tenant_id=t.tenant_id
  AND i.site_id=t.site_id AND i.warehouse_id=t.destination_warehouse_id AND i.item_id=t.item_id
  AND i.movement_type='adjustment_in' AND i.quantity=t.quantity AND i.total_cost_amount=t.total_cost_amount
 WHERE t.tenant_id=$tenant AND t.site_id=$site AND t.item_id=$warehouse_item
 AND ((t.operation_key='cba-rank:forward' AND t.quantity=3 AND t.source_warehouse_id=$warehouse_low
       AND t.destination_warehouse_id=$warehouse_high AND t.total_cost_amount=6)
   OR (t.operation_key='cba-rank:reverse' AND t.quantity=2 AND t.source_warehouse_id=$warehouse_high
       AND t.destination_warehouse_id=$warehouse_low AND t.total_cost_amount=4))
)
SELECT (SELECT count(*) FROM balances)=2 AND (SELECT count(*) FROM transfers)=2
 AND EXISTS(SELECT 1 FROM balances WHERE warehouse_id=$warehouse_low AND qty=9 AND valuation=18)
 AND EXISTS(SELECT 1 FROM balances WHERE warehouse_id=$warehouse_high AND qty=11 AND valuation=22);
SQL
)" == t ]]
  warehouse_rollback_row="$(sql -qAt <<SQL
BEGIN;
SET LOCAL ROLE service_role;
SELECT transfer_id,replayed FROM public.powerhub_inventory_transfer_stock(
 $tenant,$site,$actor,$warehouse_item,$warehouse_low,$warehouse_high,1,'cba-rank:rolled-back');
ROLLBACK;
SQL
)"
  [[ "$warehouse_rollback_row" =~ ^[1-9][0-9]*[|]f$ ]]
  [[ "$(warehouse_delta_cursor)" == "$((warehouse_delta_before+4))" ]]
  [[ "$(sql -qAt <<SQL
WITH expected AS (
 SELECT x.movement_id,x.rank FROM public.inventory_stock_transfers t
 CROSS JOIN LATERAL (VALUES
   (t.source_movement_id,CASE WHEN t.operation_key='cba-rank:forward' THEN 1 ELSE 3 END),
   (t.destination_movement_id,CASE WHEN t.operation_key='cba-rank:forward' THEN 2 ELSE 4 END)
 ) x(movement_id,rank)
 WHERE t.tenant_id=$tenant AND t.site_id=$site AND t.item_id=$warehouse_item
   AND t.operation_key IN ('cba-rank:forward','cba-rank:reverse')
), actual AS (
 SELECT cursor,entity_id,change_type,row_data FROM public.powerhub_sync_changes
 WHERE tenant_id=$tenant AND site_id=$site AND entity_type='inventory_stock_movements'
   AND cursor>$warehouse_delta_before
)
SELECT (SELECT count(*) FROM expected)=4 AND (SELECT count(*) FROM actual)=4
 AND (SELECT count(*) FROM expected e JOIN actual a
   ON a.cursor=$warehouse_delta_before+e.rank AND a.entity_id=e.movement_id::text
   AND a.change_type='upsert' AND a.row_data->>'id'=e.movement_id::text
   AND a.row_data->>'item_id'='$warehouse_item')=4
 AND NOT EXISTS(SELECT 1 FROM public.inventory_stock_transfers
   WHERE tenant_id=$tenant AND site_id=$site AND operation_key='cba-rank:rolled-back');
SQL
)" == t ]]
  echo 'PR359_CBA_RESTORED_WAREHOUSE_TRANSFER_DELTA_PASS; uncommitted transfer invisible; four ordered movement upserts; replay and full rollback preserve cursor; global order false' >&2
  echo 'PR359_CBA_RESTORED_WAREHOUSE_TRANSFER_ORDER_PASS; reverse waits on lower canonical stock key; no higher key granted first; exact quantity and valuation; paired transfer rows and replay; global order false' >&2
  # Isolate the FK parent and Delta scope as distinct downstream resources.
  # Each observer takes exactly one row lock and performs no writes.
  downstream_before="$(warehouse_delta_cursor)"
  downstream_op="SELECT transfer_id,replayed FROM public.powerhub_inventory_transfer_stock(
   $tenant,$site,$actor,$warehouse_item,$warehouse_low,$warehouse_high,1,'cba-rank:downstream')"
  # The item FK is distinct from both warehouse FKs: the inventory
  # classification trigger itself can later need an accrual month. Bind
  # the real header/child relationships before observing the row boundary.
  [[ "$(sql -qAt <<'SQL'
SELECT count(*)=2
FROM pg_constraint c
WHERE c.contype='f' AND c.convalidated AND NOT c.condeferrable
 AND c.confrelid='public.inventory_items'::regclass
 AND (c.conrelid,c.conname::text) IN (
   ('public.inventory_stock_transfers'::regclass,'inventory_stock_transfers_item_fk'),
   ('public.inventory_stock_movements'::regclass,'inventory_stock_movements_item_tenant_fk')
 )
 AND pg_get_constraintdef(c.oid) ~ '^FOREIGN KEY [(]tenant_id, item_id[)] REFERENCES (public[.])?inventory_items[(]tenant_id, id[)]'
 AND EXISTS(SELECT 1 FROM pg_trigger t WHERE t.tgconstraint=c.oid AND t.tgrelid=c.conrelid
   AND t.tgisinternal AND t.tgenabled='O' AND (t.tgtype & 4)=4);
SQL
)" == t ]]
  [[ "$(sql -qAt <<'SQL'
SELECT count(*)=3
FROM pg_constraint c
JOIN (VALUES
 ('public.inventory_stock_transfers'::regclass,'inventory_stock_transfers_source_warehouse_fk','source_warehouse_id'),
 ('public.inventory_stock_transfers'::regclass,'inventory_stock_transfers_destination_warehouse_fk','destination_warehouse_id'),
 ('public.inventory_stock_movements'::regclass,'inventory_stock_movements_warehouse_tenant_fk','warehouse_id')
) AS expected(child,name,column_name)
 ON c.conrelid=expected.child AND c.conname::text=expected.name
WHERE c.contype='f' AND c.convalidated AND NOT c.condeferrable
 AND c.confrelid='public.inventory_warehouses'::regclass
 AND pg_get_constraintdef(c.oid) ~ (
  '^FOREIGN KEY [(]tenant_id, '||expected.column_name||
  '[)] REFERENCES (public[.])?inventory_warehouses[(]tenant_id, id[)] ON DELETE RESTRICT$'
 )
 AND EXISTS(SELECT 1 FROM pg_trigger t WHERE t.tgconstraint=c.oid AND t.tgrelid=c.conrelid
   AND t.tgisinternal AND t.tgenabled='O' AND (t.tgtype & 4)=4);
SQL
)" == t ]]
  warehouse_fk_edges=()
  # Observe the three parents while the same transfer is waiting at Delta.
  # An available row is a valid observation, not a reason to guess its rank.
  warehouse_parent_lock_state() {
    local observed
    observed="$(sql -qAt -v ON_ERROR_STOP=1 2>&1 <<SQL
BEGIN;
SET LOCAL statement_timeout='3s';
DO \$parent_state\$
DECLARE lo text; hi text; item text;
BEGIN
 BEGIN
  PERFORM id FROM public.inventory_warehouses
    WHERE tenant_id=$tenant AND site_id=$site AND id=$warehouse_low FOR UPDATE NOWAIT;
  IF NOT FOUND THEN RAISE EXCEPTION 'missing source warehouse in collector probe'; END IF;
  lo:='free';
 EXCEPTION WHEN lock_not_available THEN lo:='held'; END;
 BEGIN
  PERFORM id FROM public.inventory_warehouses
    WHERE tenant_id=$tenant AND site_id=$site AND id=$warehouse_high FOR UPDATE NOWAIT;
  IF NOT FOUND THEN RAISE EXCEPTION 'missing destination warehouse in collector probe'; END IF;
  hi:='free';
 EXCEPTION WHEN lock_not_available THEN hi:='held'; END;
 BEGIN
  PERFORM id FROM public.inventory_items
    WHERE tenant_id=$tenant AND id=$warehouse_item FOR UPDATE NOWAIT;
  IF NOT FOUND THEN RAISE EXCEPTION 'missing stock item in collector probe'; END IF;
  item:='free';
 EXCEPTION WHEN lock_not_available THEN item:='held'; END;
 RAISE NOTICE 'cba_parent_state=%,%,%',lo,hi,item;
END \$parent_state\$;
ROLLBACK;
SQL
)" || { printf '%s\n' "$observed" >&2; return 1; }
    printf '%s\n' "$observed" | awk '/NOTICE: *cba_parent_state=/{sub(/^.*NOTICE: *cba_parent_state=/,""); print}'
  }
  [[ "$(warehouse_parent_lock_state)" == free,free,free ]]
  warehouse_parents_at_delta=
  for edge in fk destination_fk item_fk delta; do
    case "$edge" in
      item_fk) downstream_lock="SELECT id FROM public.inventory_items
          WHERE tenant_id=$tenant AND id=$warehouse_item FOR UPDATE"
          downstream_expected="$warehouse_item" ;;
      fk) downstream_lock="SELECT id FROM public.inventory_warehouses
          WHERE tenant_id=$tenant AND site_id=$site AND id=$warehouse_low FOR UPDATE"
          downstream_expected="$warehouse_low" ;;
      destination_fk) downstream_lock="SELECT id FROM public.inventory_warehouses
          WHERE tenant_id=$tenant AND site_id=$site AND id=$warehouse_high FOR UPDATE"
          downstream_expected="$warehouse_high" ;;
      delta) downstream_lock="SELECT last_cursor FROM public.powerhub_sync_scope_state
          WHERE tenant_id=$tenant AND site_id=$site AND entity_type='inventory_stock_movements' FOR UPDATE"
          downstream_expected="$downstream_before" ;;
    esac
    rm -f "$work/release"
    cba_hold_until_observed "$work" ROLLBACK >"$work/downstream-$edge-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_stock_${edge}_holder';
SET LOCAL statement_timeout='20s';
$downstream_lock;
SQL
    raw_holder=$!
    holder_ready=false
    for _ in $(seq 1 45); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity
        WHERE datname=current_database() AND application_name='cba_stock_${edge}_holder'
        AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$holder_ready" == true ]] || { cat "$work/downstream-$edge-holder" >&2; exit 1; }
    sql -qAt >"$work/downstream-$edge-transfer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_stock_${edge}_transfer';
SET LOCAL lock_timeout='12s';
$downstream_op;
ROLLBACK;
SQL
    writer=$!
    blocked=false
    for _ in $(seq 1 45); do
      if [[ "$(sql -qAt <<SQL
WITH required AS (
 SELECT hashtextextended('$tenant:inventory-stock:'||warehouse_id||':$warehouse_item',0) AS key
 FROM (VALUES ($warehouse_low),($warehouse_high)) AS pair(warehouse_id)
)
SELECT EXISTS(
 SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 JOIN pg_locks waiter ON waiter.pid=w.pid AND NOT waiter.granted AND waiter.locktype IN ('transactionid','tuple')
 WHERE w.datname=current_database() AND h.datname=current_database()
  AND w.application_name='cba_stock_${edge}_transfer' AND h.application_name='cba_stock_${edge}_holder'
  AND (SELECT count(DISTINCT l.classid::text||':'||l.objid::text) FROM pg_locks l JOIN required r
    ON l.classid::bigint=((r.key>>32)&4294967295) AND l.objid::bigint=(r.key&4294967295)
    WHERE l.pid=w.pid AND l.locktype='advisory' AND l.granted AND l.objsubid=1)=2
);
SQL
)" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$blocked" == true ]] || { cat "$work/downstream-$edge-holder" "$work/downstream-$edge-transfer" >&2; exit 1; }
    if [[ "$edge" == delta ]]; then
      warehouse_parents_at_delta="$(warehouse_parent_lock_state)"
      [[ "$warehouse_parents_at_delta" =~ ^(held|free),(held|free),(held|free)$ ]]
      [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity w
        JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
        WHERE w.datname=current_database() AND h.datname=current_database()
          AND w.application_name='cba_stock_delta_transfer' AND h.application_name='cba_stock_delta_holder')" </dev/null)" == t ]]
    fi
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/downstream-$edge-holder" >&2; exit 1; }; raw_holder=
    wait "$writer" || { cat "$work/downstream-$edge-transfer" >&2; exit 1; }; writer=
    [[ "$(grep -E '^[1-9][0-9]*$' "$work/downstream-$edge-holder")" == "$downstream_expected" ]]
    [[ "$(cat "$work/downstream-$edge-transfer")" =~ ^[1-9][0-9]*[|]f$ ]]
    [[ "$(warehouse_delta_cursor)" == "$downstream_before" ]]
    [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.inventory_stock_transfers
      WHERE tenant_id=$tenant AND site_id=$site AND operation_key='cba-rank:downstream')" </dev/null)" == t ]]
    echo "PR359_CBA_RESTORED_STOCK_DOWNSTREAM_WAIT_PASS edge=$edge; exact holder blocked real transfer after both stock keys; rollback left cursor intact" >&2
    case "$edge" in
      fk|destination_fk|item_fk) warehouse_fk_edges+=("\"$edge\"") ;;
    esac
  done
  [[ "$(warehouse_parent_lock_state)" == free,free,free ]]
  [[ "$warehouse_parents_at_delta" == held,held,held ]]
  IFS=, read -r held_source held_destination held_item <<<"$warehouse_parents_at_delta"
  echo "PR359_CBA_RESTORED_STOCK_PARENT_UNION_AT_DELTA_PASS source=$held_source destination=$held_destination item=$held_item both_stock_keys=true rollback=true global_order_approved=false" >&2
  observed_lock_witnesses+=("transfer_parents_at_stock_delta")
  downstream_committed="$(sql -qAt -c "SET ROLE service_role; $downstream_op" </dev/null)"
  [[ "$downstream_committed" =~ ^[1-9][0-9]*[|]f$ ]]
  [[ "$(sql -qAt -c "SET ROLE service_role; $downstream_op" </dev/null)" == "${downstream_committed%|f}|t" ]]
  [[ "$(warehouse_delta_cursor)" == "$((downstream_before+2))" ]]
  [[ "$(sql -qAt <<SQL
SELECT count(*)=2 AND min(c.cursor)=$downstream_before+1 AND max(c.cursor)=$downstream_before+2
FROM public.inventory_stock_transfers t
JOIN public.powerhub_sync_changes c ON c.tenant_id=t.tenant_id AND c.site_id=t.site_id
 AND c.entity_type='inventory_stock_movements' AND c.change_type='upsert'
 AND ((c.entity_id=t.source_movement_id::text AND c.cursor=$downstream_before+1)
   OR (c.entity_id=t.destination_movement_id::text AND c.cursor=$downstream_before+2))
WHERE t.tenant_id=$tenant AND t.site_id=$site AND t.operation_key='cba-rank:downstream';
SQL
)" == t ]]
  echo 'PR359_CBA_RESTORED_STOCK_DOWNSTREAM_RETRY_PASS; exactly two ordered journal rows after all rolled-back probes; global order false' >&2
  # Ordinary approval and payout use different operation keys but serialize
  # on the same payroll run row. The approver makes no further writes while
  # payout waits. Use completed months distinct from the cash posting month.
  payroll_scope="$(sql -qAt <<SQL
BEGIN;
SELECT id AS reviewer FROM public.users
 WHERE email='cba-settlement-race-reviewer@example.invalid' AND account_status='active' \gset
INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
 VALUES($tenant,:reviewer,'member',true,'active');
INSERT INTO public.employees(tenant_id,site_id,full_name,job_title,employment_status,contract_type,base_wage)
 VALUES($tenant,$site,'Disposable payroll employee','worker','active','monthly',1) RETURNING id AS employee \gset
SELECT :reviewer,:employee;
COMMIT;
SQL
)"
  [[ "$payroll_scope" =~ ^[1-9][0-9]*[|][1-9][0-9]*$ ]]
  IFS='|' read -r payroll_reviewer payroll_employee <<<"$payroll_scope"
  [[ "$payroll_reviewer" != "$actor" ]]
  # A real employee rename changes both projections. With only the
  # attendance key held, the rename must reach it after the directory key.
  hr_attendance="$(sql -qAt <<SQL
SET ROLE service_role;
INSERT INTO public.employee_attendance(
 tenant_id,employee_id,site_id,work_date,regular_hours,overtime_hours,absent_days,created_by_user_id
) VALUES($tenant,$payroll_employee,$site,(now() AT TIME ZONE 'Asia/Gaza')::date,8,0,0,$actor)
RETURNING id;
SQL
)"
  [[ "$hr_attendance" =~ ^[1-9][0-9]*$ ]]
  hr_scope_cursors() {
    sql -qAt -c "SELECT max(last_cursor) FILTER(WHERE entity_type='hr_employee_directory'),
      max(last_cursor) FILTER(WHERE entity_type='hr_attendance')
      FROM public.powerhub_sync_scope_state WHERE tenant_id=$tenant AND site_id=$site" </dev/null
  }
  hr_before="$(hr_scope_cursors)"
  [[ "$hr_before" =~ ^[1-9][0-9]*[|][1-9][0-9]*$ ]]
  IFS='|' read -r hr_directory_before hr_attendance_before <<<"$hr_before"
  hr_rename="UPDATE public.employees SET full_name='Disposable payroll employee renamed'
    WHERE tenant_id=$tenant AND site_id=$site AND id=$payroll_employee RETURNING id"
  rm -f "$work/release"
  cba_hold_until_observed "$work" ROLLBACK >"$work/hr-attendance-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_hr_attendance_holder';
SET LOCAL statement_timeout='20s';
SELECT pg_advisory_xact_lock(hashtextextended('$tenant:$site:hr_attendance',0));
SQL
  raw_holder=$!
  holder_ready=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity
      WHERE datname=current_database() AND application_name='cba_hr_attendance_holder'
      AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$holder_ready" == true ]] || { cat "$work/hr-attendance-holder" >&2; exit 1; }
  sql -qAt >"$work/hr-directory-rename" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_hr_directory_rename';
SET LOCAL lock_timeout='12s';
$hr_rename;
ROLLBACK;
SQL
  writer=$!
  blocked=false
  for _ in $(seq 1 45); do
    if [[ "$(sql -qAt <<SQL
WITH keys AS (
 SELECT hashtextextended('$tenant:$site:hr_attendance',0) AS a,
        hashtextextended('$tenant:$site:hr_employee_directory',0) AS d
)
SELECT EXISTS(
 SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 JOIN pg_locks waiting ON waiting.pid=w.pid AND waiting.locktype='advisory'
  AND waiting.objsubid=1 AND NOT waiting.granted
 JOIN pg_locks directory ON directory.pid=w.pid AND directory.locktype='advisory'
  AND directory.objsubid=1 AND directory.granted
 CROSS JOIN keys k
 WHERE w.datname=current_database() AND h.datname=current_database()
 AND w.application_name='cba_hr_directory_rename' AND h.application_name='cba_hr_attendance_holder'
 AND k.a<>k.d
 AND waiting.classid::bigint=((k.a>>32)&4294967295) AND waiting.objid::bigint=(k.a&4294967295)
 AND directory.classid::bigint=((k.d>>32)&4294967295) AND directory.objid::bigint=(k.d&4294967295));
SQL
)" == t ]]; then blocked=true; break; fi
    kill -0 "$writer" 2>/dev/null || break
    sleep 0.1
  done
  [[ "$blocked" == true ]] || { cat "$work/hr-attendance-holder" "$work/hr-directory-rename" >&2; exit 1; }
  [[ "$(hr_scope_cursors)" == "$hr_before" ]]
  : >"$work/release"
  wait "$raw_holder" || { cat "$work/hr-attendance-holder" >&2; exit 1; }; raw_holder=
  wait "$writer" || { cat "$work/hr-directory-rename" >&2; exit 1; }; writer=
  [[ "$(cat "$work/hr-directory-rename")" == "$payroll_employee" && "$(hr_scope_cursors)" == "$hr_before" ]]
  [[ "$(sql -qAt -c "SELECT full_name FROM public.employees WHERE tenant_id=$tenant
    AND site_id=$site AND id=$payroll_employee" </dev/null)" == 'Disposable payroll employee' ]]
  [[ "$(sql -qAt -c "SET ROLE service_role; $hr_rename" </dev/null)" == "$payroll_employee" ]]
  [[ "$(hr_scope_cursors)" == "$((hr_directory_before+1))|$((hr_attendance_before+1))" ]]
  [[ "$(sql -qAt <<SQL
SELECT
 (SELECT count(*) FROM public.powerhub_sync_changes
  WHERE tenant_id=$tenant AND site_id=$site AND entity_type='hr_employee_directory'
   AND entity_id='$payroll_employee' AND cursor=$hr_directory_before+1 AND change_type='upsert'
   AND row_data->>'full_name'='Disposable payroll employee renamed')=1
 AND
 (SELECT count(*) FROM public.powerhub_sync_changes
  WHERE tenant_id=$tenant AND site_id=$site AND entity_type='hr_attendance'
   AND entity_id='$hr_attendance' AND cursor=$hr_attendance_before+1 AND change_type='upsert'
   AND row_data->'employee'->>'full_name'='Disposable payroll employee renamed'
   AND (row_data->'attendance'->>'regular_hours')::numeric=8)=1;
SQL
)" == t ]]
  echo 'PR359_CBA_RESTORED_HR_DIRECTORY_BEFORE_ATTENDANCE_PASS; directory key granted before exact attendance wait; rollback invisible; one committed journal row per feed; global order false' >&2
  # The actual draft writer must wait for the lower tenant-wide employee
  # key even when the UI submits two employee IDs in descending order.
  team_pair="$(sql -qAt <<SQL
WITH seeded AS (
 INSERT INTO public.employees(tenant_id,site_id,full_name,job_title,employment_status,contract_type,base_wage)
 VALUES($tenant,NULL,'Disposable draft rank one','worker','active','monthly',2),
       ($tenant,NULL,'Disposable draft rank two','worker','active','monthly',3)
 RETURNING id
) SELECT min(id),max(id) FROM seeded;
SQL
)"
  [[ "$team_pair" =~ ^[1-9][0-9]*[|][1-9][0-9]*$ ]]
  IFS='|' read -r team_lo team_hi <<<"$team_pair"
  [[ "$team_hi" -gt "$team_lo" ]]
  rank_month="$(sql -qAt -c "SELECT to_char((now() AT TIME ZONE 'Asia/Gaza')-interval '5 months','YYYY-MM')" </dev/null)"
  [[ "$rank_month" =~ ^[0-9]{4}-[0-9]{2}$ ]]
  low_payroll_key="hashtextextended('$tenant:employee-payroll:$team_lo',0)"
  high_payroll_key="hashtextextended('$tenant:employee-payroll:$team_hi',0)"
  for item_order in "$team_hi,$team_lo" "$team_lo,$team_hi"; do
    rm -f "$work/release"
    cba_hold_until_observed "$work" ROLLBACK >"$work/draft-rank-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL application_name='cba_draft_rank_holder';
SET LOCAL idle_in_transaction_session_timeout='35s';
SELECT pg_advisory_xact_lock($low_payroll_key);
SQL
    raw_holder=$!; ready=false
    for _ in $(seq 1 50); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='cba_draft_rank_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep .1
    done
    [[ "$ready" == true ]] || { cat "$work/draft-rank-holder" >&2; exit 1; }
    sql -qAt >"$work/draft-rank-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_draft_rank_writer';
SET LOCAL statement_timeout='22s';
SELECT payroll_run_id,total_net FROM public.powerhub_create_payroll_draft($tenant,$site,$actor,'$rank_month',
 (SELECT jsonb_agg(jsonb_build_object('employee_id',v.id,'extra_amount',0,'advance_deduction',0,
    'other_deduction',0) ORDER BY v.ord) FROM unnest(ARRAY[$item_order]::bigint[]) WITH ORDINALITY AS v(id,ord)));
ROLLBACK;
SQL
    writer=$!; blocked=false
    for _ in $(seq 1 50); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h
        ON h.pid=ANY(pg_blocking_pids(w.pid)) JOIN pg_locks l ON l.pid=w.pid AND l.locktype='advisory'
        AND l.objsubid=1 AND NOT l.granted
        AND l.classid::bigint=(($low_payroll_key>>32)&4294967295)
        AND l.objid::bigint=($low_payroll_key&4294967295)
        WHERE w.datname=current_database() AND h.datname=current_database()
          AND w.application_name='cba_draft_rank_writer' AND h.application_name='cba_draft_rank_holder')" </dev/null)" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep .1
    done
    [[ "$blocked" == true ]] || { cat "$work/draft-rank-holder" "$work/draft-rank-writer" >&2; exit 1; }
    [[ "$(sql -qAt -c "SELECT pg_try_advisory_xact_lock($high_payroll_key)" </dev/null)" == t ]]
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/draft-rank-holder" >&2; exit 1; }; raw_holder=
    wait "$writer" || { cat "$work/draft-rank-writer" >&2; exit 1; }; writer=
    grep -Eq '^[1-9][0-9]*[|]5([.]00)?$' "$work/draft-rank-writer"
    [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.payroll_runs
      WHERE tenant_id=$tenant AND site_id=$site AND period='$rank_month')
      AND NOT EXISTS(SELECT 1 FROM public.payroll_items WHERE employee_id IN ($team_lo,$team_hi))" </dev/null)" == t ]]
  done
  echo 'PR359_CBA_RESTORED_PAYROLL_DRAFT_EMPLOYEE_PREFIX_PASS both_input_orders=true exact_lower_key=true higher_key_free=true rollback_clean=true global_order_approved=false' >&2
  for payroll_outcome in COMMIT ROLLBACK; do
    payroll_case="${payroll_outcome,,}"; payroll_offset=2
    [[ "$payroll_outcome" == COMMIT ]] || payroll_offset=3
    payroll_run="$(sql -qAt <<SQL
SET ROLE service_role;
SELECT payroll_run_id FROM public.powerhub_create_payroll_draft($tenant,$site,$actor,
 to_char((now() AT TIME ZONE 'Asia/Gaza')-make_interval(months=>$payroll_offset),'YYYY-MM'),
 jsonb_build_array(jsonb_build_object('employee_id',$payroll_employee,'extra_amount',0,
 'advance_deduction',0,'other_deduction',0,'notes',null)));
SQL
)"
    [[ "$payroll_run" =~ ^[1-9][0-9]*$ ]]
    payroll_approve="SELECT payroll_run_id FROM public.powerhub_approve_payroll($tenant,$site,$payroll_reviewer,$payroll_run)"
    payroll_pay="SELECT payroll_run_id,expense_id,transaction_id FROM public.powerhub_pay_payroll($tenant,$site,$actor,$payroll_run,$account)"
    rm -f "$work/release"
    cba_hold_until_observed "$work" "$payroll_outcome" >"$work/payroll-approve-$payroll_case" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_payroll_approver';
SET LOCAL statement_timeout='22s';
$payroll_approve;
SQL
    raw_holder=$!
    holder_ready=false
    for _ in $(seq 1 45); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
       AND application_name='cba_payroll_approver' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$holder_ready" == true ]] || { cat "$work/payroll-approve-$payroll_case" >&2; exit 1; }
    sql -qAt >"$work/payroll-pay-$payroll_case" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_payroll_payout';
SET LOCAL statement_timeout='22s';
$payroll_pay;
COMMIT;
SQL
    writer=$!
    blocked=false
    for _ in $(seq 1 45); do
      if [[ "$(sql -qAt <<'SQL'
SELECT EXISTS(SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 JOIN pg_locks l ON l.pid=w.pid AND l.locktype='transactionid' AND NOT l.granted
 JOIN pg_locks owned ON owned.pid=h.pid AND owned.locktype='transactionid'
     AND owned.transactionid=l.transactionid AND owned.granted
 WHERE w.datname=current_database() AND h.datname=current_database()
   AND w.application_name='cba_payroll_payout' AND h.application_name='cba_payroll_approver');
SQL
)" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep 0.1
    done
    [[ "$blocked" == true ]] || { cat "$work/payroll-pay-$payroll_case" >&2; exit 1; }
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/payroll-approve-$payroll_case" >&2; exit 1; }; raw_holder=
    if [[ "$payroll_outcome" == ROLLBACK ]]; then
      if wait "$writer"; then echo 'Payout incorrectly accepted an unapproved payroll run' >&2; exit 1; fi
      writer=
      grep -q 'PAYROLL_RUN_NOT_APPROVED' "$work/payroll-pay-$payroll_case"
      [[ "$(sql -qAt <<SQL
SELECT EXISTS(SELECT 1 FROM public.payroll_runs WHERE tenant_id=$tenant AND site_id=$site AND id=$payroll_run AND status='draft')
 AND NOT EXISTS(SELECT 1 FROM public.expenses WHERE tenant_id=$tenant AND site_id=$site AND reference_no='PAYROLL-$payroll_run')
 AND NOT EXISTS(SELECT 1 FROM public.account_transactions WHERE tenant_id=$tenant AND site_id=$site AND reference_no='PAYROLL-$payroll_run')
 AND NOT EXISTS(SELECT 1 FROM public.audit_logs WHERE tenant_id=$tenant AND site_id=$site AND entity_type='payroll_run'
   AND entity_id='$payroll_run' AND action IN ('approve','pay'));
SQL
)" == t ]]
      [[ "$(sql -qAt -c "SET ROLE service_role; $payroll_approve" </dev/null)" == "$payroll_run" ]]
      # Original month is older than cash posting. Observe the original
      # month before either current month or settlement key is acquired.
      rm -f "$work/release"
      cba_hold_until_observed "$work" ROLLBACK >"$work/payroll-period-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_payroll_original_holder';
SET LOCAL statement_timeout='22s';
SELECT pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:$tenant:$site:'||period,0))
 FROM public.payroll_runs WHERE id=$payroll_run AND tenant_id=$tenant AND site_id=$site;
SQL
      raw_holder=$!
      holder_ready=false
      for _ in $(seq 1 45); do
        if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
          AND application_name='cba_payroll_original_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then holder_ready=true; break; fi
        kill -0 "$raw_holder" 2>/dev/null || break
        sleep 0.1
      done
      [[ "$holder_ready" == true ]] || { cat "$work/payroll-period-holder" >&2; exit 1; }
      sql -qAt >"$work/payroll-period-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_payroll_original_writer';
SET LOCAL statement_timeout='22s';
$payroll_pay;
ROLLBACK;
SQL
      writer=$!
      blocked=false
      for _ in $(seq 1 45); do
        if [[ "$(sql -qAt <<SQL
SELECT EXISTS(
 SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 JOIN pg_locks l ON l.pid=w.pid
 JOIN public.payroll_runs pr ON pr.id=$payroll_run AND pr.tenant_id=$tenant AND pr.site_id=$site
 CROSS JOIN LATERAL (
   SELECT hashtextextended('powerhub:accrual-period:$tenant:$site:'||pr.period,0) AS original_key,
          hashtextextended('powerhub:accrual-period:$tenant:$site:'||
            to_char((w.xact_start AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM'),0) AS current_key,
          hashtextextended('powerhub-financial-settlement-site:$tenant:$site',0) AS settlement_key
 ) k
 WHERE w.datname=current_database() AND h.datname=current_database()
   AND w.application_name='cba_payroll_original_writer' AND h.application_name='cba_payroll_original_holder'
   AND l.locktype='advisory' AND l.objsubid=1 AND NOT l.granted
   AND l.classid::bigint=((k.original_key>>32)&4294967295) AND l.objid::bigint=(k.original_key&4294967295)
   AND NOT EXISTS (SELECT 1 FROM pg_locks held CROSS JOIN LATERAL
      unnest(ARRAY[k.current_key,k.settlement_key]) x(key)
      WHERE held.pid=w.pid AND held.locktype='advisory' AND held.objsubid=1 AND held.granted
        AND held.classid::bigint=((x.key>>32)&4294967295) AND held.objid::bigint=(x.key&4294967295))
);
SQL
)" == t ]]; then blocked=true; break; fi
        kill -0 "$writer" 2>/dev/null || break
        sleep 0.1
      done
      [[ "$blocked" == true ]] || { cat "$work/payroll-period-writer" >&2; exit 1; }
      prove_account_held_at_calendar_wait cba_payroll_original_writer
      : >"$work/release"
      wait "$raw_holder" || { cat "$work/payroll-period-holder" >&2; exit 1; }; raw_holder=
      wait "$writer" || { cat "$work/payroll-period-writer" >&2; exit 1; }; writer=
      finish_account_calendar_probe
      payrollAccountBeforeHistoricalCalendar=true
      grep -Eq "^$payroll_run[|][1-9][0-9]*[|][1-9][0-9]*$" "$work/payroll-period-writer"
      [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM public.payroll_runs WHERE id=$payroll_run
        AND tenant_id=$tenant AND site_id=$site AND status='approved')
        AND NOT EXISTS(SELECT 1 FROM public.expenses WHERE tenant_id=$tenant AND site_id=$site AND reference_no='PAYROLL-$payroll_run')
        AND NOT EXISTS(SELECT 1 FROM public.account_transactions WHERE tenant_id=$tenant AND site_id=$site AND reference_no='PAYROLL-$payroll_run')" </dev/null)" == t ]]
      echo 'PR359_CBA_RESTORED_PAYROLL_MONTHS_BEFORE_SETTLEMENT_PASS; historical month first, rollback leaves approval, existing commit/duplicate checks follow; global order false' >&2
      observed_lock_witnesses+=("payroll_calendar_before_settlement")
      sql -qAt -c "SET ROLE service_role; $payroll_pay" </dev/null >"$work/payroll-pay-$payroll_case"
    else
      wait "$writer" || { cat "$work/payroll-pay-$payroll_case" >&2; exit 1; }; writer=
    fi
    grep -Eq "^$payroll_run[|][1-9][0-9]*[|][1-9][0-9]*$" "$work/payroll-pay-$payroll_case"
    [[ "$(sql -qAt -c "SET ROLE service_role; $payroll_approve" </dev/null)" == "$payroll_run" ]]
    # Approval supports replay; payout deliberately rejects an already-paid run.
    if sql -qAt -c "SET ROLE service_role; $payroll_pay" </dev/null >"$work/payroll-duplicate" 2>&1; then
      echo 'Payout unexpectedly accepted an already-paid payroll run' >&2; exit 1
    fi
    grep -q 'PAYROLL_RUN_NOT_APPROVED' "$work/payroll-duplicate"
    [[ "$(sql -qAt <<SQL
SELECT count(*)=1
 AND (SELECT count(*) FROM public.expenses WHERE tenant_id=$tenant AND site_id=$site AND reference_no='PAYROLL-$payroll_run')=1
 AND (SELECT count(*) FROM public.account_transactions WHERE tenant_id=$tenant AND site_id=$site AND reference_no='PAYROLL-$payroll_run')=1
 AND (SELECT count(*) FROM public.audit_logs WHERE tenant_id=$tenant AND site_id=$site AND entity_type='payroll_run' AND entity_id='$payroll_run' AND action='approve')=1
 AND (SELECT count(*) FROM public.audit_logs WHERE tenant_id=$tenant AND site_id=$site AND entity_type='payroll_run' AND entity_id='$payroll_run' AND action='pay')=1
FROM public.payroll_runs p
JOIN public.expenses e ON e.tenant_id=p.tenant_id AND e.site_id=p.site_id AND e.reference_no='PAYROLL-$payroll_run'
JOIN public.account_transactions a ON a.tenant_id=p.tenant_id AND a.site_id=p.site_id AND a.related_expense_id=e.id
WHERE p.tenant_id=$tenant AND p.site_id=$site AND p.id=$payroll_run AND p.status='paid'
 AND p.approved_by_user_id=$payroll_reviewer AND p.paid_from_account_id=$account
 AND p.period<>to_char(p.paid_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')
 AND e.amount=1 AND a.account_id=$account AND a.amount=e.amount AND a.transaction_type='withdrawal';
SQL
)" == t ]]
  done
  echo 'PR359_CBA_RESTORED_PAYROLL_APPROVAL_PAYOUT_BOUNDARY_PASS; same run wait; rolled-back approval leaves no payout; one linked past-period payout after approval; approval replay and duplicate payout refusal; global order false' >&2
  # Observe the patched writer under a single adjustment lock; do not
  # induce a deadlock. The same cash account must remain independently free.
  advance_scope="$(sql -qAt <<SQL
BEGIN;
INSERT INTO public.company_accounts(tenant_id,name,account_type,opening_balance,color,is_active)
 VALUES($tenant,'Disposable payroll advance account','cash',100,'#64748b',true) RETURNING id AS cash_id \gset
SET LOCAL ROLE service_role;
-- The allocation guard requires both the real cash withdrawal and the
-- adjustment's disbursement date to precede the payroll period cutoff.
SELECT date_trunc('month',(now() AT TIME ZONE 'Asia/Gaza')-interval '4 months')::date AS issue_date \gset
SELECT adjustment_id FROM public.powerhub_issue_employee_advance($tenant,$site,$actor,$payroll_employee,
 'employee_loan',5,0.25,:cash_id,:'issue_date'::date,'Disposable advance witness','cba-payroll-advance:issue') \gset
SELECT payroll_run_id AS run_id FROM public.powerhub_create_payroll_draft($tenant,$site,$actor,
 to_char(:'issue_date'::date,'YYYY-MM'),
 jsonb_build_array(jsonb_build_object('employee_id',$payroll_employee,'extra_amount',0,
 'advance_deduction',0,'other_deduction',0,'notes',null))) \gset
SELECT payroll_run_id AS approved_run FROM public.powerhub_approve_payroll($tenant,$site,$payroll_reviewer,:run_id) \gset
SELECT :cash_id,:adjustment_id,:approved_run;
COMMIT;
SQL
)"
  [[ "$advance_scope" =~ ^[1-9][0-9]*[|][1-9][0-9]*[|][1-9][0-9]*$ ]]
  IFS='|' read -r advance_cash advance_id advance_run <<<"$advance_scope"
  advance_pay="SELECT payroll_run_id,expense_id,transaction_id FROM public.powerhub_pay_payroll($tenant,$site,$actor,$advance_run,$advance_cash)"
  advance_repay="SELECT repayment_id,replayed FROM public.powerhub_repay_employee_advance($tenant,$site,$actor,$advance_id,$advance_cash,1,current_date,NULL,NULL,'cba-payroll-advance:cash')"
  [[ "$(sql -qAt -c "SELECT count(*)=1 AND sum(amount)=0.25 FROM public.payroll_adjustment_allocations
    WHERE payroll_run_id=$advance_run AND adjustment_id=$advance_id" </dev/null)" == t ]]
  # Lock each child independently. The authorized payout must take the
  # payroll run first and wait on its exact allocation/adjustment before cash.
  for payroll_child in allocation adjustment; do
    case "$payroll_child" in
      allocation) child_lock="SELECT a.id FROM public.payroll_adjustment_allocations a
        JOIN public.payroll_runs p ON p.id=a.payroll_run_id
        WHERE p.tenant_id=$tenant AND p.site_id=$site AND p.id=$advance_run
          AND a.adjustment_id=$advance_id FOR UPDATE OF a";;
      adjustment) child_lock="SELECT id FROM public.employee_adjustments
        WHERE tenant_id=$tenant AND site_id=$site AND id=$advance_id FOR UPDATE";;
    esac
    rm -f "$work/release"
    cba_hold_until_observed "$work" ROLLBACK >"$work/payroll-advance-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_payroll_advance_holder';
$child_lock;
SQL
    raw_holder=$!
    ready=false
    for _ in $(seq 1 50); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='cba_payroll_advance_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep .1
    done
    [[ "$ready" == true ]] || { cat "$work/payroll-advance-holder" >&2; exit 1; }
    sql -qAt >"$work/payroll-advance-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL application_name='cba_payroll_advance_payout';
SET LOCAL statement_timeout='22s';
$advance_pay;
ROLLBACK;
SQL
    writer=$!
    blocked=false
    for _ in $(seq 1 50); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity w
        JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
        JOIN pg_locks l ON l.pid=w.pid AND l.locktype='transactionid' AND NOT l.granted
        JOIN pg_locks b ON b.pid=h.pid AND b.locktype=l.locktype AND b.transactionid=l.transactionid AND b.granted
        WHERE w.datname=current_database() AND h.datname=current_database()
        AND w.application_name='cba_payroll_advance_payout' AND h.application_name='cba_payroll_advance_holder')" </dev/null)" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep .1
    done
    [[ "$blocked" == true ]] || { cat "$work/payroll-advance-holder" "$work/payroll-advance-writer" >&2; exit 1; }
    [[ "$(sql -qAt -c "BEGIN; SELECT id FROM public.company_accounts
      WHERE tenant_id=$tenant AND id=$advance_cash FOR UPDATE NOWAIT; ROLLBACK;" </dev/null)" == "$advance_cash" ]]
    if sql -qAt -c "\set VERBOSITY verbose" -c "BEGIN; SELECT id FROM public.payroll_runs
      WHERE tenant_id=$tenant AND site_id=$site AND id=$advance_run FOR UPDATE NOWAIT; ROLLBACK;" </dev/null >"$work/payroll-parent-nowait" 2>&1; then
      echo "Payout did not hold its parent run before waiting on $payroll_child" >&2
      exit 1
    fi
    grep -q '55P03' "$work/payroll-parent-nowait"
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/payroll-advance-holder" >&2; exit 1; }; raw_holder=
    wait "$writer" || { cat "$work/payroll-advance-writer" >&2; exit 1; }; writer=
    grep -Eq "^$advance_run[|][1-9][0-9]*[|][1-9][0-9]*$" "$work/payroll-advance-writer"
    [[ "$(sql -qAt -c "SELECT
      (SELECT status='approved' FROM public.payroll_runs WHERE tenant_id=$tenant AND site_id=$site AND id=$advance_run)
      AND (SELECT count(*)=1 AND sum(amount)=0.25 FROM public.payroll_adjustment_allocations
        WHERE payroll_run_id=$advance_run AND adjustment_id=$advance_id)
      AND (SELECT remaining_amount=5 FROM public.employee_adjustments WHERE tenant_id=$tenant AND site_id=$site AND id=$advance_id)
      AND NOT EXISTS(SELECT 1 FROM public.employee_adjustment_repayments WHERE tenant_id=$tenant AND adjustment_id=$advance_id)
      AND NOT EXISTS(SELECT 1 FROM public.account_transactions WHERE tenant_id=$tenant AND reference_no='PAYROLL-$advance_run')
      AND NOT EXISTS(SELECT 1 FROM public.expenses WHERE tenant_id=$tenant AND reference_no='PAYROLL-$advance_run')" </dev/null)" == t ]]
  done
  advance_repaid="$(sql -qAt -c "SET ROLE service_role; $advance_repay" </dev/null)"
  [[ "$advance_repaid" =~ ^[1-9][0-9]*[|]f$ ]]
  [[ "$(sql -qAt -c "SET ROLE service_role; $advance_pay" </dev/null)" =~ ^$advance_run[|][1-9][0-9]*[|][1-9][0-9]*$ ]]
  [[ "$(sql -qAt -c "SET ROLE service_role; $advance_repay" </dev/null)" == "${advance_repaid%|f}|t" ]]
  [[ "$(sql -qAt -c "SELECT
    (SELECT remaining_amount=3.75 FROM public.employee_adjustments WHERE tenant_id=$tenant AND site_id=$site AND id=$advance_id)
    AND (SELECT count(*)=2 AND sum(amount)=1.25 FROM public.employee_adjustment_repayments
      WHERE tenant_id=$tenant AND site_id=$site AND adjustment_id=$advance_id
      AND ((payroll_run_id=$advance_run AND repayment_method='payroll' AND amount=0.25)
        OR (operation_key='cba-payroll-advance:cash' AND amount=1 AND company_account_id=$advance_cash)))
    AND (SELECT count(*)=1 AND sum(amount)=0.75 FROM public.account_transactions
      WHERE tenant_id=$tenant AND account_id=$advance_cash AND reference_no='PAYROLL-$advance_run')" </dev/null)" == t ]]
  payrollRunBeforeAllocationAndCash=true
  echo 'PR359_CBA_RESTORED_PAYROLL_RUN_BEFORE_ALLOCATION_PASS exact_blocker=true parent_already_held=true account_free=true rollback_preserved_allocation=true global_order_approved=false' >&2
  echo 'PR359_CBA_RESTORED_PAYROLL_ADVANCE_BEFORE_ACCOUNT_PASS exact_row_wait=true account_free=true rollback_clean=true cash_replay=true reconciled=true global_order_approved=false' >&2
  # A two-line receipt in reverse item order must wait on the lower stock
  # key first, without holding the higher key, month or receipt Delta cursor.
  # Once the stock keys are free, both must be granted before Delta can block.
  receipt_scope="$(sql -qAt <<SQL
BEGIN;
SET LOCAL ROLE service_role;
INSERT INTO public.inventory_warehouses(tenant_id,site_id,code,name,created_by_user_id)
 VALUES($tenant,$site,'CBA-RECEIPT-PAIR','Disposable receipt warehouse',$actor) RETURNING id AS warehouse_id \gset
INSERT INTO public.suppliers(tenant_id,supplier_code,name,default_payment_terms_days,created_by_user_id)
 VALUES($tenant,'CBA-RECEIPT-PAIR','Disposable receipt supplier',30,$actor) RETURNING id AS supplier_id \gset
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
 VALUES($tenant,'CBA-RECEIPT-LOW','Receipt low','other','piece',0,$actor) RETURNING id AS lo \gset
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
 VALUES($tenant,'CBA-RECEIPT-HIGH','Receipt high','other','piece',0,$actor) RETURNING id AS hi \gset
SELECT purchase_id FROM public.powerhub_inventory_create_purchase(
 $tenant,$site,$actor,:supplier_id,:warehouse_id,'CBA-RECEIPT-PAIR',current_date,NULL,30,NULL,NULL,
 'cba-receipt-pair:purchase',jsonb_build_array(
   jsonb_build_object('item_id',:hi,'quantity',2,'unit','piece','units_to_base_factor',1,'unit_price',3,'discount_amount',0,'tax_amount',0),
   jsonb_build_object('item_id',:lo,'quantity',2,'unit','piece','units_to_base_factor',1,'unit_price',2,'discount_amount',0,'tax_amount',0))) \gset
SELECT purchase_id AS confirmed_id FROM public.powerhub_inventory_confirm_purchase($tenant,$site,$actor,:purchase_id) \gset
SELECT :warehouse_id,:purchase_id,:lo,:hi,
 (SELECT id FROM public.supplier_purchase_lines WHERE tenant_id=$tenant AND purchase_id=:purchase_id AND item_id=:lo),
 (SELECT id FROM public.supplier_purchase_lines WHERE tenant_id=$tenant AND purchase_id=:purchase_id AND item_id=:hi),
 current_date;
COMMIT;
SQL
)"
  [[ "$receipt_scope" =~ ^([1-9][0-9]*[|]){6}[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]
  IFS='|' read -r receipt_wh receipt_purchase receipt_lo receipt_hi receipt_lo_line receipt_hi_line receipt_date <<<"$receipt_scope"
  [[ "$receipt_lo" -lt "$receipt_hi" && "$receipt_hi_line" -lt "$receipt_lo_line" ]]
  receipt_call="SELECT receipt_id,replayed FROM public.powerhub_inventory_receive_purchase(
    $tenant,$site,$actor,$receipt_purchase,'$receipt_date','cba-receipt-pair:receive',NULL,
    jsonb_build_array(jsonb_build_object('purchase_line_id',$receipt_hi_line,'quantity',1),
                      jsonb_build_object('purchase_line_id',$receipt_lo_line,'quantity',2)))"
  receipt_snapshot() {
    sql -qAt -c "SELECT
      (SELECT count(*) FROM public.supplier_purchase_receipts WHERE tenant_id=$tenant AND purchase_id=$receipt_purchase),
      (SELECT count(*) FROM public.supplier_purchase_receipt_lines WHERE tenant_id=$tenant AND purchase_id=$receipt_purchase),
      (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND purchase_id=$receipt_purchase),
      (SELECT coalesce(sum(received_quantity),0) FROM public.supplier_purchase_lines WHERE tenant_id=$tenant AND purchase_id=$receipt_purchase),
      (SELECT last_cursor FROM public.powerhub_sync_scope_state WHERE tenant_id=$tenant AND site_id=$site AND entity_type='inventory_purchase_receipt_headers'),
      (SELECT last_cursor FROM public.powerhub_sync_scope_state WHERE tenant_id=$tenant AND site_id=$site AND entity_type='inventory_stock_movements')" </dev/null
  }
  receipt_before="$(receipt_snapshot)"
  [[ "$receipt_before" =~ ^0[|]0[|]0[|]0(\.000)?[|][0-9]+[|][0-9]+$ ]]
  for receipt_edge in purchase_line stock delta; do
    rm -f "$work/release"
    if [[ "$receipt_edge" == purchase_line ]]; then
      receipt_hold="SELECT id FROM public.supplier_purchase_lines WHERE tenant_id=$tenant
                    AND purchase_id=$receipt_purchase AND id=$receipt_hi_line FOR UPDATE;"
    elif [[ "$receipt_edge" == stock ]]; then
      receipt_hold="SELECT pg_advisory_xact_lock(hashtextextended('$tenant:inventory-stock:$receipt_wh:$receipt_lo',0));"
    else
      receipt_hold="SELECT last_cursor FROM public.powerhub_sync_scope_state WHERE tenant_id=$tenant AND site_id=$site
                    AND entity_type='inventory_purchase_receipt_headers' FOR UPDATE;"
    fi
    cba_hold_until_observed "$work" ROLLBACK >"$work/receipt-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL statement_timeout='15s';
SET LOCAL idle_in_transaction_session_timeout='35s';
$receipt_hold
SET LOCAL application_name='cba_receipt_pair_holder';
SQL
    raw_holder=$!
    ready=false
    for _ in $(seq 1 65); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='cba_receipt_pair_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep .1
    done
    [[ "$ready" == true ]] || { cat "$work/receipt-holder" >&2; exit 1; }
    sql -qAt >"$work/receipt-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL application_name='cba_receipt_pair_writer';
$receipt_call;
ROLLBACK;
SQL
    writer=$!
    blocked=false
    for _ in $(seq 1 65); do
      receipt_probe="$(sql -qAt <<SQL
WITH k AS (
 SELECT hashtextextended('$tenant:inventory-stock:$receipt_wh:$receipt_lo',0) lo,
        hashtextextended('$tenant:inventory-stock:$receipt_wh:$receipt_hi',0) hi,
        hashtextextended('powerhub:accrual-period:$tenant:$site:'||
          to_char((now() AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM'),0) AS accrual_month_key
), a AS (
 SELECT w.pid FROM pg_stat_activity w
 JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 WHERE w.datname=current_database() AND h.datname=current_database()
   AND w.wait_event_type='Lock' AND w.application_name='cba_receipt_pair_writer'
   AND h.application_name='cba_receipt_pair_holder'
), scope_locks AS (
 SELECT l.granted,((l.classid::bigint<<32)|l.objid::bigint) key
 FROM a JOIN pg_locks l ON l.pid=a.pid WHERE l.locktype='advisory' AND l.objsubid=1
)
SELECT EXISTS(SELECT 1 FROM a) AND k.lo<>k.hi AND
 CASE '$receipt_edge' WHEN 'purchase_line' THEN
  NOT EXISTS(SELECT 1 FROM scope_locks WHERE key IN (k.lo,k.hi,k.accrual_month_key))
 WHEN 'stock' THEN
  EXISTS(SELECT 1 FROM scope_locks WHERE key=k.lo AND NOT granted)
  AND NOT EXISTS(SELECT 1 FROM scope_locks WHERE key IN (k.hi,k.accrual_month_key) AND granted)
 ELSE (SELECT count(*) FROM scope_locks WHERE key IN (k.lo,k.hi) AND granted)=2 END
FROM k;
SQL
)" || { echo "CB_A_RECEIPT_PAIR_PROBE_FAILED:$receipt_edge" >&2; exit 1; }
      if [[ "$receipt_probe" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep .1
    done
    [[ "$blocked" == true ]] || { cat "$work/receipt-writer" >&2; echo "CB_A_RECEIPT_PAIR_NOT_OBSERVED:$receipt_edge" >&2; exit 1; }
    if [[ "$receipt_edge" != delta ]]; then
      [[ "$(sql -qAt -c "BEGIN; SELECT count(*) FROM (SELECT 1 FROM public.powerhub_sync_scope_state
        WHERE tenant_id=$tenant AND site_id=$site AND entity_type='inventory_purchase_receipt_headers'
        FOR UPDATE NOWAIT) x; ROLLBACK;" </dev/null)" == 1 ]]
    fi
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/receipt-holder" >&2; exit 1; }; raw_holder=
    wait "$writer" || { cat "$work/receipt-writer" >&2; exit 1; }; writer=
    grep -Eq '^[1-9][0-9]*[|]f$' "$work/receipt-writer"
    [[ "$(receipt_snapshot)" == "$receipt_before" ]]
  done
  receipt_posted="$(sql -qAt -c "SET ROLE service_role; $receipt_call" </dev/null)"
  [[ "$receipt_posted" =~ ^[1-9][0-9]*[|]f$ ]]
  receipt_after="$(receipt_snapshot)"
  [[ "$receipt_after" =~ ^1[|]2[|]2[|]3(\.000)?[|][0-9]+[|][0-9]+$ ]]
  [[ "$(sql -qAt -c "SELECT count(*)=2 AND sum(quantity)=3 AND sum(total_cost_amount)=7
    FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site
      AND purchase_id=$receipt_purchase AND movement_type='purchase_receipt'" </dev/null)" == t ]]
  [[ "$(sql -qAt -c "SELECT count(*)=2 AND count(DISTINCT l.purchase_line_id)=2
    AND count(DISTINCT l.stock_movement_id)=2 AND bool_and(
      l.purchase_line_id IN ($receipt_lo_line,$receipt_hi_line) AND m.item_id=p.item_id
      AND l.quantity=m.quantity AND l.quantity=CASE WHEN p.id=$receipt_lo_line THEN 2 ELSE 1 END)
    FROM public.supplier_purchase_receipt_lines l
    JOIN public.supplier_purchase_lines p ON (p.tenant_id,p.id,p.purchase_id)=(l.tenant_id,l.purchase_line_id,l.purchase_id)
    JOIN public.inventory_stock_movements m ON (m.tenant_id,m.id,m.purchase_id)=(l.tenant_id,l.stock_movement_id,l.purchase_id)
    WHERE l.tenant_id=$tenant AND l.purchase_id=$receipt_purchase AND l.receipt_id=${receipt_posted%|f}" </dev/null)" == t ]]
  [[ "$(sql -qAt -c "SET ROLE service_role; $receipt_call" </dev/null)" == "${receipt_posted%|f}|t" ]]
  [[ "$(receipt_snapshot)" == "$receipt_after" ]]
  echo 'PR359_CBA_RESTORED_RECEIPT_STOCK_BEFORE_DELTA_PASS reversed_lines=true lower_key_first=true both_keys_before_delta=true rollback_clean=true posted_quantity=3 posted_cost=7 exact_replay=true global_order_approved=false' >&2
  observed_lock_witnesses+=("receipt_stocks_before_receipt_delta")
  echo 'PR359_CBA_RESTORED_RECEIPT_PURCHASE_LINE_BEFORE_STOCK_PASS two_fk_children=true rollback_clean=true exact_replay=true global_order_approved=false' >&2
  observed_lock_witnesses+=("manual_receipt_lines_before_stock")
  # Archived contrary-order controls ran before promotion: independent
  # 50675436139/156370487465 and 50676142248/156372489399.
  # This restore tests the packaged definitions directly, without rewriting
  # the three writer routines at runtime.
  purchase_cursor="SELECT last_cursor FROM public.powerhub_sync_scope_state
      WHERE tenant_id=$tenant AND site_id=$site AND entity_type='inventory_purchase_headers'"
  auto_supplier="$(sql -qAt -c "SELECT supplier_id FROM public.supplier_purchases
    WHERE tenant_id=$tenant AND site_id=$site AND id=$receipt_purchase" </dev/null)"
  [[ "$auto_supplier" =~ ^[1-9][0-9]*$ ]]
  # Hold the exact cash row. The real batch writer must already hold its
  # supplier in a mode compatible with the single writer's FK KEY SHARE.
  local supplier_test_account supplier_batch_call supplier_single_call supplier_batch_first supplier_single_first
  supplier_test_account="$(sql -qAt -c "INSERT INTO public.company_accounts
    (tenant_id,name,account_type,opening_balance,color,is_active)
    VALUES($tenant,'Disposable supplier lock test cash','cash',30,'#64748b',true) RETURNING id" </dev/null)"
  [[ "$supplier_test_account" =~ ^[1-9][0-9]*$ ]]
  supplier_batch_call="SELECT payment_id,replayed FROM public.powerhub_inventory_record_supplier_payment_batch(
    $tenant,$site,$actor,$auto_supplier,$supplier_test_account,2,'$receipt_date',NULL,NULL,'cba-supplier-rank:batch',
    jsonb_build_array(jsonb_build_object('purchase_id',$receipt_purchase,'amount',2)))"
  supplier_single_call="SELECT payment_id,replayed FROM public.powerhub_inventory_record_supplier_payment(
    $tenant,$site,$actor,$receipt_purchase,$supplier_test_account,1,'$receipt_date',NULL,NULL,'cba-supplier-rank:single')"
  rm -f "$work/release"
  cba_hold_until_observed "$work" ROLLBACK >"$work/supplier-rank-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_supplier_rank_cash';
SELECT id FROM public.company_accounts WHERE tenant_id=$tenant AND id=$supplier_test_account FOR UPDATE;
SQL
  raw_holder=$!
  ready=false
  for _ in $(seq 1 50); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
      AND application_name='cba_supplier_rank_cash' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep .1
  done
  [[ "$ready" == true ]] || { cat "$work/supplier-rank-holder" >&2; exit 1; }
  sql -qAt >"$work/supplier-rank-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='22s';
SET LOCAL application_name='cba_supplier_rank_batch';
$supplier_batch_call;
ROLLBACK;
SQL
  writer=$!
  blocked=false
  for _ in $(seq 1 50); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity w
      JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
      JOIN pg_locks l ON l.pid=w.pid AND l.locktype='transactionid' AND NOT l.granted
      JOIN pg_locks b ON b.pid=h.pid AND b.locktype=l.locktype AND b.transactionid=l.transactionid AND b.granted
      WHERE w.datname=current_database() AND h.datname=current_database()
      AND w.application_name='cba_supplier_rank_batch' AND h.application_name='cba_supplier_rank_cash')" </dev/null)" == t ]]; then blocked=true; break; fi
    kill -0 "$writer" 2>/dev/null || break
    sleep .1
  done
  [[ "$blocked" == true ]] || { cat "$work/supplier-rank-holder" "$work/supplier-rank-writer" >&2; exit 1; }
  [[ "$(sql -qAt -c "BEGIN; SELECT id FROM public.suppliers
    WHERE tenant_id=$tenant AND id=$auto_supplier FOR KEY SHARE NOWAIT; ROLLBACK;" </dev/null)" == "$auto_supplier" ]]
  sql -qAt <<SQL
DO \$probe\$
BEGIN
 PERFORM 1 FROM public.suppliers WHERE tenant_id=$tenant AND id=$auto_supplier FOR NO KEY UPDATE NOWAIT;
 RAISE EXCEPTION 'CB_A_SUPPLIER_BATCH_DID_NOT_SERIALIZE_SUPPLIER_MUTATION';
EXCEPTION WHEN lock_not_available THEN NULL;
END \$probe\$;
SQL
  : >"$work/release"
  wait "$raw_holder" || { cat "$work/supplier-rank-holder" >&2; exit 1; }; raw_holder=
  wait "$writer" || { cat "$work/supplier-rank-writer" >&2; exit 1; }; writer=
  grep -Eq '^[1-9][0-9]*[|]f$' "$work/supplier-rank-writer"
  [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.supplier_payments
    WHERE tenant_id=$tenant AND site_id=$site AND company_account_id=$supplier_test_account)
    AND NOT EXISTS(SELECT 1 FROM public.account_transactions
    WHERE tenant_id=$tenant AND site_id=$site AND account_id=$supplier_test_account)" </dev/null)" == t ]]
  supplier_single_first="$(sql -qAt -c "SET ROLE service_role; $supplier_single_call" </dev/null)"
  supplier_batch_first="$(sql -qAt -c "SET ROLE service_role; $supplier_batch_call" </dev/null)"
  [[ "$supplier_single_first" =~ ^[1-9][0-9]*[|]f$ && "$supplier_batch_first" =~ ^[1-9][0-9]*[|]f$ ]]
  [[ "${supplier_single_first%|f}" != "${supplier_batch_first%|f}" ]]
  [[ "$(sql -qAt -c "SET ROLE service_role; $supplier_single_call" </dev/null)" == "${supplier_single_first%|f}|t" ]]
  [[ "$(sql -qAt -c "SET ROLE service_role; $supplier_batch_call" </dev/null)" == "${supplier_batch_first%|f}|t" ]]
  [[ "$(sql -qAt -c "SELECT count(*)=2 AND count(DISTINCT p.id)=2 AND sum(p.amount)=3
      AND bool_and(a.amount=p.amount AND t.amount=p.amount AND t.transaction_type='withdrawal'
       AND t.related_supplier_payment_id=p.id AND t.account_id=p.company_account_id)
    FROM public.supplier_payments p
    JOIN public.supplier_payment_allocations a ON a.tenant_id=p.tenant_id AND a.payment_id=p.id
    JOIN public.account_transactions t ON t.tenant_id=p.tenant_id AND t.site_id=p.site_id AND t.id=p.account_transaction_id
    WHERE p.tenant_id=$tenant AND p.site_id=$site AND p.supplier_id=$auto_supplier
      AND p.company_account_id=$supplier_test_account AND a.purchase_id=$receipt_purchase
      AND p.operation_key IN ('cba-supplier-rank:single','cba-supplier-rank:batch')
    HAVING (SELECT count(*) FROM public.account_transactions
      WHERE tenant_id=$tenant AND site_id=$site AND account_id=$supplier_test_account)=2" </dev/null)" == t ]]
  echo 'PR359_CBA_RESTORED_SUPPLIER_BATCH_FK_LOCK_PASS exact_account_wait=true fk_share_free=true supplier_mutation_serialized=true rollback_clean=true single_batch_replay=true global_order_approved=false' >&2
  auto_key='cba-receipt-pair:auto-counterexample'
  auto_call="SELECT purchase_id,receipt_id,replayed FROM public.powerhub_inventory_purchase_auto_receive(
    $tenant,$site,$actor,$auto_supplier,$receipt_wh,'CBA-AUTO-CURSOR-PAIR','$receipt_date',NULL,30,
    'deferred',NULL,NULL,NULL,NULL,NULL,NULL,'$receipt_date','$auto_key',jsonb_build_array(
      jsonb_build_object('item_id',$receipt_hi,'quantity',1,'unit','piece','units_to_base_factor',1,'unit_price',3,'discount_amount',0,'tax_amount',0),
      jsonb_build_object('item_id',$receipt_lo,'quantity',1,'unit','piece','units_to_base_factor',1,'unit_price',2,'discount_amount',0,'tax_amount',0)))"
  manual_followup="SELECT receipt_id,replayed FROM public.powerhub_inventory_receive_purchase(
    $tenant,$site,$actor,$receipt_purchase,'$receipt_date','cba-receipt-pair:followup',NULL,
    jsonb_build_array(jsonb_build_object('purchase_line_id',$receipt_hi_line,'quantity',1)))"
  cursor_before="$(sql -qAt -c "$purchase_cursor" </dev/null)"
  [[ "$cursor_before" =~ ^[0-9]+$ ]]
  immediate_account="$(sql -qAt -c "INSERT INTO public.company_accounts
    (tenant_id,name,account_type,opening_balance,color,is_active)
    VALUES($tenant,'Disposable receipt lane immediate cash','cash',22,'#64748b',true) RETURNING id" </dev/null)"
  [[ "$immediate_account" =~ ^[1-9][0-9]*$ ]]
  lane_payment_state() {
    sql -qAt -c "SELECT
      (SELECT count(*) FROM public.supplier_payments WHERE tenant_id=$tenant AND site_id=$site AND company_account_id=$immediate_account),
      (SELECT count(*) FROM public.account_transactions WHERE tenant_id=$tenant AND site_id=$site AND account_id=$immediate_account)" </dev/null
  }
  immediate_receipt_call() {
    local supplier="$1" flavor="$2"
    printf '%s' "SELECT purchase_id,receipt_id,replayed FROM public.powerhub_inventory_purchase_auto_receive(
      $tenant,$site,$actor,$supplier,$receipt_wh,'CBA-AUTO-LANE-$flavor','$receipt_date','$receipt_date',0,
      'immediate',NULL,NULL,$immediate_account,'$receipt_date','CBA-AUTO-LANE-PAY-$flavor',NULL,
      '$receipt_date','cba-receipt-lane:$flavor',jsonb_build_array(
        jsonb_build_object('item_id',$receipt_hi,'quantity',1,'unit','piece','units_to_base_factor',1,'unit_price',3,'discount_amount',0,'tax_amount',0),
        jsonb_build_object('item_id',$receipt_lo,'quantity',1,'unit','piece','units_to_base_factor',1,'unit_price',2,'discount_amount',0,'tax_amount',0)))"
  }
  registered_immediate_call="$(immediate_receipt_call "$auto_supplier" registered)"
  walkin_immediate_call="$(immediate_receipt_call NULL walkin)"
  # Separate exact account/stock probe. Hold only the cash row while a fresh
  # real purchase runs, and observe both stock keys on that very waiter.
  # An isolated contrary-order witness is not a concurrent deadlock test.
  for cash_mode in registered walkin; do
    case "$cash_mode" in
      registered) cash_receipt="$registered_immediate_call" ;;
      walkin) cash_receipt="$walkin_immediate_call" ;;
    esac
    rm -f "$work/release"
    cba_hold_until_observed "$work" ROLLBACK >"$work/immediate-cash-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL idle_in_transaction_session_timeout='35s';
SET LOCAL application_name='cba_immediate_cash_holder';
SELECT id FROM public.company_accounts WHERE tenant_id=$tenant AND id=$immediate_account FOR UPDATE;
SQL
    raw_holder=$!
    ready=false
    for _ in $(seq 1 60); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
          AND application_name='cba_immediate_cash_holder' AND state='idle in transaction'
          AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep .1
    done
    [[ "$ready" == true ]] || { cat "$work/immediate-cash-holder" >&2; exit 1; }
    sql -qAt >"$work/immediate-cash-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL application_name='cba_immediate_cash_writer';
$cash_receipt;
ROLLBACK;
SQL
    writer=$!
    observed=
    for _ in $(seq 1 60); do
      observed="$(sql -qAt <<SQL
WITH keys AS (
 SELECT hashtextextended('$tenant:inventory-stock:$receipt_wh:'||x.id,0) AS key
 FROM (VALUES ($receipt_lo),($receipt_hi)) x(id)
)
SELECT count(DISTINCT k.key)
 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 JOIN pg_locks pending ON pending.pid=w.pid AND NOT pending.granted
      AND pending.locktype IN ('transactionid','tuple')
 LEFT JOIN pg_locks held ON held.pid=w.pid AND held.granted AND held.locktype='advisory' AND held.objsubid=1
 LEFT JOIN keys k ON held.classid::bigint=((k.key>>32)&4294967295) AND held.objid::bigint=(k.key&4294967295)
 WHERE w.datname=current_database() AND h.datname=current_database()
  AND w.application_name='cba_immediate_cash_writer' AND h.application_name='cba_immediate_cash_holder'
 GROUP BY w.pid;
SQL
)"
      [[ "$observed" =~ ^[012]$ ]] && break
      kill -0 "$writer" 2>/dev/null || break
      sleep .1
    done
    [[ "$observed" == 0 ]] || { cat "$work/immediate-cash-holder" "$work/immediate-cash-writer" >&2; echo "CB_A_IMMEDIATE_RECEIPT_WAIT_BEFORE_STOCK_DRIFT:$cash_mode:$observed" >&2; exit 1; }
    # The raw payment key must be held before the account-row wait; otherwise
    # a later upgrade would invert the standard account-movement sequence.
    [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity w
      JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
      JOIN pg_locks l ON l.pid=w.pid AND l.granted AND l.locktype='advisory' AND l.objsubid=1
      WHERE w.datname=current_database() AND h.datname=current_database()
        AND w.application_name='cba_immediate_cash_writer' AND h.application_name='cba_immediate_cash_holder'
        AND l.classid::bigint=(($immediate_account::bigint>>32)&4294967295)
        AND l.objid::bigint=($immediate_account::bigint&4294967295))" </dev/null)" == t ]]
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/immediate-cash-holder" >&2; exit 1; }; raw_holder=
    wait "$writer" || { cat "$work/immediate-cash-writer" >&2; exit 1; }; writer=
    [[ "$(grep -E '^[1-9][0-9]*$' "$work/immediate-cash-holder")" == "$immediate_account" ]]
    [[ "$(cat "$work/immediate-cash-writer")" =~ ^[1-9][0-9]*[|][1-9][0-9]*[|]f$ ]]
    [[ "$(receipt_snapshot)" == "$receipt_after" && "$(sql -qAt -c "$purchase_cursor" </dev/null)" == "$cursor_before" ]]
    [[ "$(lane_payment_state)" == '0|0' ]]
    [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.supplier_purchases
      WHERE tenant_id=$tenant AND site_id=$site AND operation_key='cba-receipt-lane:$cash_mode')" </dev/null)" == t ]]
    echo "PR359_CBA_IMMEDIATE_RECEIPT_CASH_BEFORE_STOCK_PASS mode=$cash_mode raw_cash_key=true stock_keys_held=$observed rollback=true global_order_approved=false" >&2
    observed_lock_witnesses+=("${cash_mode}_immediate_cash_before_stocks")
  done
  # Ordinary expense and immediate receipt share an actual cash account.
  # Exercise both writer start orders without assuming a universal lock rank.
  pair_expense_cursor_before="$(expense_cursor)"
  for expense_receipt_mode in registered walkin; do
    case "$expense_receipt_mode" in
      registered) pair_receipt="$registered_immediate_call" ;;
      walkin) pair_receipt="$walkin_immediate_call" ;;
    esac
    pair_expense_key="$(sql -qAt -c 'SELECT gen_random_uuid()' </dev/null)"
    [[ "$pair_expense_key" =~ ^[0-9a-f-]{36}$ ]]
    pair_expense="SELECT expense_id,transaction_id FROM public.powerhub_create_expense_with_account_idempotent(
      $tenant,$site,$actor,NULL,$immediate_account,'other','Disposable expense receipt pair',1,'CBA-EXP-RECEIPT-PAIR','$pair_expense_key')"
    for pair_holder in expense receipt; do
      if [[ "$pair_holder" == expense ]]; then
        pair_first="$pair_expense"; pair_second="$pair_receipt"
      else
        pair_first="$pair_receipt"; pair_second="$pair_expense"
      fi
      rm -f "$work/release"
      cba_hold_until_observed "$work" ROLLBACK >"$work/expense-receipt-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL idle_in_transaction_session_timeout='35s';
$pair_first;
SET LOCAL application_name='cba_expense_receipt_holder';
SQL
      raw_holder=$!
      ready=false
      for _ in $(seq 1 60); do
        if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
          AND application_name='cba_expense_receipt_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
        kill -0 "$raw_holder" 2>/dev/null || break
        sleep .1
      done
      [[ "$ready" == true ]] || { cat "$work/expense-receipt-holder" >&2; exit 1; }
      if sql -qAt -c '\set VERBOSITY verbose' -c "BEGIN; SELECT id FROM public.company_accounts WHERE tenant_id=$tenant AND id=$immediate_account FOR UPDATE NOWAIT; ROLLBACK;" </dev/null >"$work/expense-receipt-account-nowait" 2>&1; then
        echo 'CB_A_EXPENSE_RECEIPT_HOLDER_ACCOUNT_FREE' >&2; exit 1
      fi
      grep -q '55P03' "$work/expense-receipt-account-nowait"
      sql -qAt >"$work/expense-receipt-waiter" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL application_name='cba_expense_receipt_waiter';
$pair_second;
ROLLBACK;
SQL
      writer=$!
      blocked=false
      for _ in $(seq 1 60); do
        pair_probe="$(sql -qAt <<SQL
WITH keys AS (
 SELECT hashtextextended('$tenant:inventory-stock:$receipt_wh:'||x.id,0) AS key
 FROM (VALUES ($receipt_lo),($receipt_hi)) x(id)
)
SELECT EXISTS(SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 JOIN pg_locks l ON l.pid=w.pid AND l.locktype='transactionid' AND NOT l.granted
 JOIN pg_locks b ON b.pid=h.pid AND b.locktype=l.locktype AND b.transactionid=l.transactionid AND b.granted
 WHERE w.datname=current_database() AND h.datname=current_database()
 AND w.application_name='cba_expense_receipt_waiter' AND h.application_name='cba_expense_receipt_holder'
 AND EXISTS(SELECT 1 FROM pg_locks g WHERE g.pid=w.pid AND g.granted AND g.locktype='advisory' AND g.objsubid=1
   AND g.classid::bigint=(($immediate_account::bigint>>32)&4294967295) AND g.objid::bigint=($immediate_account::bigint&4294967295))=('$pair_holder'='expense')
 AND NOT EXISTS(SELECT 1 FROM pg_locks g JOIN keys k ON g.classid::bigint=((k.key>>32)&4294967295) AND g.objid::bigint=(k.key&4294967295)
   WHERE g.pid=w.pid AND g.granted AND g.locktype='advisory' AND g.objsubid=1));
SQL
)"
        if [[ "$pair_probe" == t ]]; then blocked=true; break; fi
        kill -0 "$writer" 2>/dev/null || break
        sleep .1
      done
      [[ "$blocked" == true ]] || { cat "$work/expense-receipt-holder" "$work/expense-receipt-waiter" >&2; echo "CB_A_EXPENSE_RECEIPT_PAIR_NOT_OBSERVED:$expense_receipt_mode:$pair_holder" >&2; exit 1; }
      : >"$work/release"
      wait "$raw_holder" || { cat "$work/expense-receipt-holder" >&2; exit 1; }; raw_holder=
      wait "$writer" || { cat "$work/expense-receipt-waiter" >&2; exit 1; }; writer=
      if [[ "$pair_holder" == expense ]]; then
        grep -Eq '^[1-9][0-9]*[|][1-9][0-9]*$' "$work/expense-receipt-holder"
        grep -Eq '^[1-9][0-9]*[|][1-9][0-9]*[|]f$' "$work/expense-receipt-waiter"
      else
        grep -Eq '^[1-9][0-9]*[|][1-9][0-9]*[|]f$' "$work/expense-receipt-holder"
        grep -Eq '^[1-9][0-9]*[|][1-9][0-9]*$' "$work/expense-receipt-waiter"
      fi
      [[ "$(receipt_snapshot)" == "$receipt_after" && "$(sql -qAt -c "$purchase_cursor" </dev/null)" == "$cursor_before" && "$(lane_payment_state)" == '0|0' && "$(expense_cursor)" == "$pair_expense_cursor_before" ]]
      [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.expenses WHERE tenant_id=$tenant AND site_id=$site AND reference_no='CBA-EXP-RECEIPT-PAIR')
        AND NOT EXISTS(SELECT 1 FROM public.powerhub_expense_offline_operation_results WHERE tenant_id=$tenant AND operation_key='$pair_expense_key')
        AND NOT EXISTS(SELECT 1 FROM public.supplier_purchases WHERE tenant_id=$tenant AND site_id=$site AND operation_key='cba-receipt-lane:$expense_receipt_mode')" </dev/null)" == t ]]
    done
  done
  immediateReceiptExpenseBothStartOrders=true
  echo 'PR359_CBA_RESTORED_IMMEDIATE_RECEIPT_EXPENSE_PAIR_PASS registered_and_walkin=true both_start_orders=true exact_account_wait=true reverse_raw_key_absent=true before_stock=true rollback_clean=true global_order_approved=false' >&2
  for lane_case in deferred registered walkin; do
    case "$lane_case" in
      deferred) mode_auto_call="$auto_call"; mode_operation_key="$auto_key" ;;
      registered) mode_auto_call="$registered_immediate_call"; mode_operation_key='cba-receipt-lane:registered' ;;
      walkin) mode_auto_call="$walkin_immediate_call"; mode_operation_key='cba-receipt-lane:walkin' ;;
    esac
    for lane_holder in automatic manual; do
      rm -f "$work/release"
      if [[ "$lane_holder" == automatic ]]; then
        lane_first="$mode_auto_call"; lane_second="$manual_followup"; lane_mode=ShareLock
      else
        lane_first="$manual_followup"; lane_second="$mode_auto_call"; lane_mode=ExclusiveLock
      fi
      cba_hold_until_observed "$work" ROLLBACK >"$work/receipt-lane-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL idle_in_transaction_session_timeout='35s';
$lane_first;
SET LOCAL application_name='cba_receipt_lane_holder';
SQL
      raw_holder=$!
      ready=false
      for _ in $(seq 1 65); do
        lane_ready="$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity
          WHERE datname=current_database() AND application_name='cba_receipt_lane_holder'
          AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)"
        if [[ "$lane_ready" == t ]]; then ready=true; break; fi
        kill -0 "$raw_holder" 2>/dev/null || break
        sleep .1
      done
      [[ "$ready" == true ]] || { cat "$work/receipt-lane-holder" >&2; exit 1; }
      sql -qAt >"$work/receipt-lane-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL application_name='cba_receipt_lane_writer';
$lane_second;
ROLLBACK;
SQL
      writer=$!
      blocked=false
      for _ in $(seq 1 65); do
        lane_probe="$(sql -qAt <<SQL
WITH keys AS (
 SELECT hashtextextended('powerhub:purchase-receipt-branch:$tenant:$site',0) AS lane
)
SELECT EXISTS (
 SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 JOIN pg_locks l ON l.pid=w.pid CROSS JOIN keys k
 WHERE w.datname=current_database() AND h.datname=current_database()
  AND w.application_name='cba_receipt_lane_writer' AND h.application_name='cba_receipt_lane_holder'
  AND w.wait_event_type='Lock' AND w.wait_event='advisory' AND l.locktype='advisory'
  AND l.objsubid=1 AND l.mode='$lane_mode' AND NOT l.granted
  AND ((l.classid::bigint<<32)|l.objid::bigint)=k.lane
  AND NOT EXISTS (SELECT 1 FROM pg_locks taken WHERE taken.pid=w.pid AND taken.locktype='advisory' AND taken.granted)
);
SQL
)" || { echo "CB_A_RECEIPT_BRANCH_LANE_PROBE_FAILED:$lane_holder" >&2; exit 1; }
        if [[ "$lane_probe" == t ]]; then blocked=true; break; fi
        kill -0 "$writer" 2>/dev/null || break
        sleep .1
      done
      [[ "$blocked" == true ]] || { cat "$work/receipt-lane-holder" "$work/receipt-lane-writer" >&2; echo "CB_A_RECEIPT_BRANCH_LANE_NOT_OBSERVED:$lane_holder" >&2; exit 1; }
      # Both writers are active here; another branch's otherwise identical
      # advisory namespace must remain independent.
      [[ "$(sql -qAt -c "SELECT $sibling_site<>$site AND pg_try_advisory_xact_lock(
        hashtextextended('powerhub:purchase-receipt-branch:$tenant:$sibling_site',0))" </dev/null)" == t ]]
      : >"$work/release"
      wait "$raw_holder" || { cat "$work/receipt-lane-holder" >&2; exit 1; }; raw_holder=
      wait "$writer" || { cat "$work/receipt-lane-writer" >&2; exit 1; }; writer=
      grep -Eq '^[1-9][0-9]*([|][1-9][0-9]*)?[|]f$' "$work/receipt-lane-holder"
      grep -Eq '^[1-9][0-9]*([|][1-9][0-9]*)?[|]f$' "$work/receipt-lane-writer"
      [[ "$(receipt_snapshot)" == "$receipt_after" && "$(sql -qAt -c "$purchase_cursor" </dev/null)" == "$cursor_before" ]]
      [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.supplier_purchases
        WHERE tenant_id=$tenant AND site_id=$site AND operation_key='$mode_operation_key')" </dev/null)" == t ]]
      [[ "$(lane_payment_state)" == '0|0' ]]
    done
  done
  lane_manual="$(sql -qAt -c "SET ROLE service_role; $manual_followup" </dev/null)"
  lane_auto="$(sql -qAt -c "SET ROLE service_role; $auto_call" </dev/null)"
  [[ "$lane_manual" =~ ^[1-9][0-9]*[|]f$ && "$lane_auto" =~ ^[1-9][0-9]*[|][1-9][0-9]*[|]f$ ]]
  auto_purchase_id="${lane_auto%%|*}"
  [[ "$(sql -qAt <<SQL
SELECT (SELECT count(*) FROM public.supplier_purchase_receipts WHERE tenant_id=$tenant AND site_id=$site AND purchase_id=$auto_purchase_id)=1
 AND (SELECT count(*) FROM public.supplier_purchase_receipts WHERE tenant_id=$tenant AND site_id=$site AND purchase_id=$receipt_purchase)=2
 AND (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site AND purchase_id=$auto_purchase_id)=2
 AND (SELECT sum(total_cost_amount) FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site AND purchase_id=$auto_purchase_id)=5
 AND (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site AND purchase_id=$receipt_purchase)=3
 AND (SELECT sum(total_cost_amount) FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site AND purchase_id=$receipt_purchase)=10;
SQL
)" == t ]]
  lane_committed="$(receipt_snapshot)"
  lane_cursor="$(sql -qAt -c "$purchase_cursor" </dev/null)"
  [[ "$(sql -qAt -c "SET ROLE service_role; $manual_followup" </dev/null)" == "${lane_manual%|f}|t" ]]
  [[ "$(sql -qAt -c "SET ROLE service_role; $auto_call" </dev/null)" == "${lane_auto%|f}|t" ]]
  [[ "$(receipt_snapshot)" == "$lane_committed" && "$(sql -qAt -c "$purchase_cursor" </dev/null)" == "$lane_cursor" ]]
  for lane_case in registered walkin; do
    if [[ "$lane_case" == registered ]]; then mode_auto_call="$registered_immediate_call"; else mode_auto_call="$walkin_immediate_call"; fi
    immediate_first="$(sql -qAt -c "SET ROLE service_role; $mode_auto_call" </dev/null)"
    [[ "$immediate_first" =~ ^[1-9][0-9]*[|][1-9][0-9]*[|]f$ ]]
    immediate_purchase="${immediate_first%%|*}"
    [[ "$(sql -qAt <<SQL
SELECT (SELECT count(*) FROM public.supplier_purchase_receipts WHERE tenant_id=$tenant AND site_id=$site AND purchase_id=$immediate_purchase)=1
 AND (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site AND purchase_id=$immediate_purchase)=2
 AND (SELECT sum(total_cost_amount) FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site AND purchase_id=$immediate_purchase)=5
 AND (SELECT count(*) FROM public.supplier_payment_allocations a
   JOIN public.supplier_payments p ON p.id=a.payment_id AND p.tenant_id=a.tenant_id
   JOIN public.account_transactions t ON t.id=p.account_transaction_id AND t.tenant_id=p.tenant_id
   WHERE a.tenant_id=$tenant AND a.purchase_id=$immediate_purchase AND a.amount=5
     AND p.company_account_id=$immediate_account AND p.site_id=$site AND p.status='posted'
     AND t.site_id=$site AND t.account_id=$immediate_account AND t.transaction_type='withdrawal' AND t.amount=5
     AND t.related_supplier_payment_id=p.id)=1;
SQL
)" == t ]]
    immediate_snapshot="$(receipt_snapshot)"
    immediate_cursor="$(sql -qAt -c "$purchase_cursor" </dev/null)"
    immediate_payment="$(lane_payment_state)"
    [[ "$(sql -qAt -c "SET ROLE service_role; $mode_auto_call" </dev/null)" == "${immediate_first%|f}|t" ]]
    [[ "$(receipt_snapshot)" == "$immediate_snapshot" && "$(lane_payment_state)" == "$immediate_payment" &&
       "$(sql -qAt -c "$purchase_cursor" </dev/null)" == "$immediate_cursor" ]]
  done
  [[ "$(lane_payment_state)" == '2|2' ]]
  echo 'PR359_CBA_RESTORED_RECEIPT_BRANCH_LANE_PASS auto_manual_pair=true both_directions=true rollbacks_clean=true other_branch_independent=true exact_replay=true immediate_modes_tested=true six_observed_waits=true two_exact_withdrawals=true global_order_approved=false' >&2
  # Both real writers must acquire the same stock key before their
  # conflicting warehouse/FK work. Exercise the packaged stocktake body.
  prepare_cba_transfer_count() {
    local phase="$1"
    sql -qAt <<SQL
BEGIN;
SET LOCAL ROLE service_role;
SELECT stocktake_id AS fixture_id FROM public.powerhub_inventory_create_stocktake(
 $tenant,$site,$actor,$warehouse_low,'Verify stocktake and transfer lock order',
 'Disposable paired lock fixture','cba-stocktake-transfer:count:$phase') \gset
WITH lines AS MATERIALIZED (
 SELECT item_id,system_quantity,system_unit_cost FROM public.inventory_stocktake_lines
 WHERE tenant_id=$tenant AND stocktake_id=:fixture_id ORDER BY item_id
)
SELECT count(*) AS counted FROM lines l
 CROSS JOIN LATERAL public.powerhub_inventory_record_stocktake_count(
   $tenant,$site,$actor,:fixture_id,l.item_id,
   l.system_quantity+CASE WHEN l.item_id=$warehouse_item THEN 1 ELSE 0 END,
   l.system_unit_cost,'Disposable observed count','cba-stocktake-transfer:line:$phase:'||l.item_id) r \gset
SELECT stocktake_id FROM public.powerhub_inventory_submit_stocktake($tenant,$site,$actor,:fixture_id)
 WHERE status='submitted' AND variance_count=1 AND NOT replayed AND :counted>0
 AND EXISTS(SELECT 1 FROM public.inventory_stocktake_lines l WHERE l.tenant_id=$tenant
   AND l.stocktake_id=:fixture_id AND l.item_id=$warehouse_item AND l.system_quantity>=1);
COMMIT;
SQL
  }
  warehouse_row="SELECT id FROM public.inventory_warehouses
    WHERE tenant_id=$tenant AND site_id=$site AND id=$warehouse_low"
  stocktake_edge_snapshot() {
    sql -qAt -c "SELECT (SELECT status FROM public.inventory_stocktakes WHERE tenant_id=$tenant AND id=$stocktake_id),
       (SELECT count(*) FROM public.inventory_stock_movements
         WHERE tenant_id=$tenant AND operation_key='stocktake:$stocktake_id:item:$warehouse_item'),
       (SELECT count(*) FROM public.inventory_stock_transfers
         WHERE tenant_id=$tenant AND site_id=$site AND operation_key='$stocktake_transfer_key')" </dev/null
  }
  # Real writer vs writer, in both start orders. Roll back the holder so
  # only the waiter can commit; additionally verify stale stock is refused.
  for ranked_stocktake_first in transfer post; do
    stocktake_id="$(prepare_cba_transfer_count "$ranked_stocktake_first")"
    [[ "$stocktake_id" =~ ^[1-9][0-9]*$ ]]
    stocktake_transfer_key="cba-stocktake-transfer:$ranked_stocktake_first"
    stocktake_transfer_call="SELECT transfer_id,replayed FROM public.powerhub_inventory_transfer_stock(
     $tenant,$site,$actor,$warehouse_item,$warehouse_low,$warehouse_high,1,'$stocktake_transfer_key')"
    stocktake_post_call="SELECT status,posted_movement_count,replayed
     FROM public.powerhub_inventory_post_stocktake($tenant,$site,$actor,$stocktake_id)"
    if [[ "$ranked_stocktake_first" == transfer ]]; then
      ranked_first="$stocktake_transfer_call"; ranked_second="$stocktake_post_call"
    else
      ranked_first="$stocktake_post_call"; ranked_second="$stocktake_transfer_call"
    fi
    ranked_cursor="$(warehouse_delta_cursor)"
    [[ "$(stocktake_edge_snapshot)" == 'submitted|0|0' ]]
    rm -f "$work/release"
    cba_hold_until_observed "$work" ROLLBACK >"$work/stocktake-ranked-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='15s';
SET LOCAL idle_in_transaction_session_timeout='35s';
$ranked_first;
SET LOCAL application_name='cba_stocktake_ranked_holder';
SQL
    raw_holder=$!
    ready=false
    for _ in $(seq 1 65); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity
        WHERE datname=current_database() AND application_name='cba_stocktake_ranked_holder'
          AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep .1
    done
    [[ "$ready" == true ]] || { cat "$work/stocktake-ranked-holder" >&2; exit 1; }
    sql -qAt >"$work/stocktake-ranked-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL application_name='cba_stocktake_ranked_writer';
$ranked_second;
COMMIT;
SQL
    writer=$!
    blocked=false
    for _ in $(seq 1 65); do
      ranked_probe="$(sql -qAt <<SQL
SELECT EXISTS(SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 JOIN pg_locks l ON l.pid=w.pid
 WHERE w.datname=current_database() AND h.datname=current_database()
   AND w.application_name='cba_stocktake_ranked_writer' AND h.application_name='cba_stocktake_ranked_holder'
   AND l.locktype='advisory' AND l.objsubid=1 AND NOT l.granted
   AND ((l.classid::bigint<<32)|l.objid::bigint)=hashtextextended('$tenant:inventory-stock:$warehouse_low:$warehouse_item',0));
SQL
)" || { echo "CB_A_STOCKTAKE_RANKED_PAIR_PROBE_FAILED:$ranked_stocktake_first" >&2; exit 1; }
      if [[ "$ranked_probe" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep .1
    done
    [[ "$blocked" == true ]] || { cat "$work/stocktake-ranked-writer" >&2; echo "CB_A_STOCKTAKE_RANKED_PAIR_WAIT_MISSING:$ranked_stocktake_first" >&2; exit 1; }
    if [[ "$ranked_stocktake_first" == transfer ]]; then
      # Transfer owns only a warehouse FK key-share lock; a waiting stocktake
      # must not yet take the conflicting warehouse lock.
      [[ "$(sql -qAt -c "BEGIN; $warehouse_row FOR KEY SHARE NOWAIT; ROLLBACK;" </dev/null)" == "$warehouse_low" ]]
    fi
    [[ "$(stocktake_edge_snapshot)" == 'submitted|0|0' && "$(warehouse_delta_cursor)" == "$ranked_cursor" ]]
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/stocktake-ranked-holder" >&2; exit 1; }; raw_holder=
    wait "$writer" || { cat "$work/stocktake-ranked-writer" >&2; exit 1; }; writer=
    if [[ "$ranked_stocktake_first" == transfer ]]; then
      grep -q '^posted|1|f$' "$work/stocktake-ranked-writer"
      [[ "$(sql -qAt -c "SET ROLE service_role; $stocktake_post_call" </dev/null)" == 'posted|1|t' ]]
      [[ "$(stocktake_edge_snapshot)" == 'posted|1|0' && "$(warehouse_delta_cursor)" == "$((ranked_cursor+1))" ]]
    else
      ranked_transfer="$(grep -E '^[1-9][0-9]*[|]f$' "$work/stocktake-ranked-writer")"
      [[ "$(sql -qAt -c "SET ROLE service_role; $stocktake_transfer_call" </dev/null)" == "${ranked_transfer%|f}|t" ]]
      if sql -qAt -c "SET ROLE service_role; $stocktake_post_call" </dev/null >"$work/stocktake-ranked-stale" 2>&1; then
        echo 'CB_A_STOCKTAKE_RANKED_ACCEPTED_STALE_SNAPSHOT' >&2; exit 1
      fi
      grep -q 'STOCKTAKE_STOCK_CHANGED_DURING_COUNT' "$work/stocktake-ranked-stale"
      [[ "$(stocktake_edge_snapshot)" == 'submitted|0|1' && "$(warehouse_delta_cursor)" == "$((ranked_cursor+2))" ]]
    fi
  done
  echo 'PR359_CBA_RESTORED_STOCKTAKE_TRANSFER_STOCK_RANK_PASS installed_candidate=true real_writer_pair=true both_start_orders=true same_wait_key=true warehouse_guard_preserved=true rollback_clean=true replay=true stale_denied=true global_order_approved=false' >&2
  stocktakeTransferBothStartOrders=true
  # Actual receipt-vs-transfer races now run on the packaged stock-first
  # definition in all payment modes, not a runtime test redefinition.
  receipt_gaza_date="$(sql -qAt -c "SELECT (now() AT TIME ZONE 'Asia/Gaza')::date" </dev/null)"
  [[ "$receipt_gaza_date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && "$receipt_wh" -gt "$warehouse_low" ]]
  receipt_gaza_month="${receipt_gaza_date%-*}"
  receipt_invoice_tuple="'CBA-AUTO-CURSOR-PAIR','$receipt_date'"
  receipt_historical_date="$(sql -qAt -c "SELECT (date_trunc('month', '$receipt_gaza_date'::date)-interval '1 month')::date" </dev/null)"
  [[ "$receipt_historical_date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && "${receipt_historical_date%-*}" != "$receipt_gaza_month" ]]
  for rank_scenario in current historical registered walkin; do
    case "$rank_scenario" in
      current|historical)
        rank_invoice_date="$receipt_gaza_date"
        if [[ "$rank_scenario" == historical ]]; then rank_invoice_date="$receipt_historical_date"; fi
        rank_purchase_key="cba-receipt-stock-rank:$rank_scenario"
        rank_call="${auto_call/"$receipt_invoice_tuple"/"'CBA-AUTO-RANK-$rank_scenario','$rank_invoice_date'"}"
        rank_call="${rank_call/"$auto_key"/"$rank_purchase_key"}"
        rank_immediate=false ;;
      registered|walkin)
        rank_invoice_date="$receipt_date"
        rank_supplier="$auto_supplier"
        if [[ "$rank_scenario" == walkin ]]; then rank_supplier=NULL; fi
        rank_call="$(immediate_receipt_call "$rank_supplier" "rank-$rank_scenario")"
        rank_purchase_key="cba-receipt-lane:rank-$rank_scenario"
        rank_immediate=true ;;
    esac
    rank_invoice_month="${rank_invoice_date%-*}"
    rank_probe_transfer="cba-receipt-rank:probe:$rank_scenario"
    rank_payment_before="$(lane_payment_state)"
    rank_stock_before="$(warehouse_delta_cursor)"
    rank_purchase_before="$(sql -qAt -c "$purchase_cursor" </dev/null)"
    rank_transfer_call="SELECT transfer_id,replayed FROM public.powerhub_inventory_transfer_stock(
          $tenant,$site,$actor,$receipt_lo,$receipt_wh,$warehouse_low,1,'$rank_probe_transfer')"
    for rank_edge in low_stock invoice_period reverse_transfer; do
      rm -f "$work/release"
      rank_writer_call="$rank_call"
      case "$rank_edge" in
        low_stock)
          # Actual transfer holds the shared stock key and then current period.
          rank_hold="$rank_transfer_call;" ;;
        invoice_period)
          rank_hold="SELECT pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:$tenant:$site:$rank_invoice_month',0));" ;;
        reverse_transfer)
          # Reverse the actual writers: the transfer must hold the lower
          # warehouse key, wait on the receipt's shared item key, and not
          # acquire either month while waiting. No committed fixture effects.
          rank_hold="$rank_call;"
          rank_writer_call="$rank_transfer_call" ;;
      esac
      cba_hold_until_observed "$work" ROLLBACK >"$work/receipt-rank-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='15s';
SET LOCAL idle_in_transaction_session_timeout='35s';
$rank_hold
SET LOCAL application_name='cba_receipt_rank_holder';
SQL
      raw_holder=$!
      ready=false
      for _ in $(seq 1 65); do
        if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity
          WHERE datname=current_database() AND application_name='cba_receipt_rank_holder'
          AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
        kill -0 "$raw_holder" 2>/dev/null || break
        sleep .1
      done
      [[ "$ready" == true ]] || { cat "$work/receipt-rank-holder" >&2; exit 1; }
      sql -qAt >"$work/receipt-rank-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL application_name='cba_receipt_rank_writer';
$rank_writer_call;
ROLLBACK;
SQL
      writer=$!
      blocked=false
      for _ in $(seq 1 65); do
        rank_probe="$(sql -qAt <<SQL
WITH keys AS (
 SELECT hashtextextended('$tenant:inventory-stock:$receipt_wh:$receipt_lo',0) AS low_key,
        hashtextextended('$tenant:inventory-stock:$receipt_wh:$receipt_hi',0) AS high_key,
        hashtextextended('$tenant:inventory-stock:$warehouse_low:$receipt_lo',0) AS lower_warehouse_key,
        hashtextextended('powerhub:accrual-period:$tenant:$site:$rank_invoice_month',0) AS invoice_key,
        hashtextextended('powerhub:accrual-period:$tenant:$site:$receipt_gaza_month',0) AS movement_key
), contenders AS (
 SELECT w.pid waiter,h.pid holder FROM pg_stat_activity w
 JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 WHERE w.datname=current_database() AND h.datname=current_database()
   AND w.application_name='cba_receipt_rank_writer' AND h.application_name='cba_receipt_rank_holder'
   AND w.wait_event_type='Lock'
), observed AS (
 SELECT l.pid=c.waiter AS waiter,l.granted,((l.classid::bigint<<32)|l.objid::bigint) AS key
 FROM contenders c JOIN pg_locks l ON l.pid IN (c.waiter,c.holder)
 WHERE l.locktype='advisory' AND l.objsubid=1
)
SELECT CASE '$rank_edge' WHEN 'low_stock' THEN
 EXISTS(SELECT 1 FROM observed WHERE waiter AND key=low_key AND NOT granted)
 AND NOT EXISTS(SELECT 1 FROM observed WHERE waiter AND key IN (high_key,invoice_key,movement_key) AND granted)
 WHEN 'invoice_period' THEN EXISTS(SELECT 1 FROM observed WHERE waiter AND key=invoice_key AND NOT granted)
 AND (SELECT count(*) FROM observed WHERE waiter AND key IN (low_key,high_key) AND granted)=2
 WHEN 'reverse_transfer' THEN
 low_key<>lower_warehouse_key AND low_key<>high_key
 AND EXISTS(SELECT 1 FROM observed WHERE waiter AND key=low_key AND NOT granted)
 AND EXISTS(SELECT 1 FROM observed WHERE waiter AND key=lower_warehouse_key AND granted)
 AND (SELECT count(*) FROM observed WHERE NOT waiter AND key IN (low_key,high_key) AND granted)=2
 AND NOT EXISTS(SELECT 1 FROM observed WHERE waiter AND key IN (invoice_key,movement_key) AND granted)
 ELSE false END FROM keys;
SQL
)" || { echo "CB_A_RECEIPT_RANK_PROBE_FAILED:$rank_scenario:$rank_edge" >&2; exit 1; }
        if [[ "$rank_probe" == t ]]; then blocked=true; break; fi
        kill -0 "$writer" 2>/dev/null || break
        sleep .1
      done
      [[ "$blocked" == true ]] || { cat "$work/receipt-rank-writer" >&2; echo "CB_A_RECEIPT_RANK_NOT_OBSERVED:$rank_scenario:$rank_edge" >&2; exit 1; }
      if [[ "$rank_edge" == reverse_transfer ]]; then
        # The receipt already holds its own cursor; the separate observer
        # must see the old committed value until that holder is rolled back.
        [[ "$(sql -qAt -c "$purchase_cursor" </dev/null)" == "$rank_purchase_before" ]]
      else
        [[ "$(sql -qAt -c "BEGIN; $purchase_cursor FOR UPDATE NOWAIT; ROLLBACK;" </dev/null)" == "$rank_purchase_before" ]]
      fi
      : >"$work/release"
      wait "$raw_holder" || { cat "$work/receipt-rank-holder" >&2; exit 1; }; raw_holder=
      wait "$writer" || { cat "$work/receipt-rank-writer" >&2; exit 1; }; writer=
      if [[ "$rank_edge" == reverse_transfer ]]; then
        grep -Eq '^[1-9][0-9]*[|][1-9][0-9]*[|]f$' "$work/receipt-rank-holder"
        grep -Eq '^[1-9][0-9]*[|]f$' "$work/receipt-rank-writer"
      else
        grep -Eq '^[1-9][0-9]*[|][1-9][0-9]*[|]f$' "$work/receipt-rank-writer"
        if [[ "$rank_edge" == low_stock ]]; then
          grep -Eq '^[1-9][0-9]*[|]f$' "$work/receipt-rank-holder"
        fi
      fi
      [[ "$(warehouse_delta_cursor)" == "$rank_stock_before" && "$(lane_payment_state)" == "$rank_payment_before" &&
         "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.inventory_stock_transfers
           WHERE tenant_id=$tenant AND site_id=$site AND operation_key='$rank_probe_transfer')" </dev/null)" == t &&
         "$(sql -qAt -c "$purchase_cursor" </dev/null)" == "$rank_purchase_before" &&
         "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM public.supplier_purchases
           WHERE tenant_id=$tenant AND site_id=$site AND operation_key='$rank_purchase_key')" </dev/null)" == t ]]
    done
    rank_posted="$(sql -qAt -c "SET ROLE service_role; $rank_call" </dev/null)"
    [[ "$rank_posted" =~ ^[1-9][0-9]*[|][1-9][0-9]*[|]f$ ]]
    rank_purchase_id="${rank_posted%%|*}"
    [[ "$(sql -qAt <<SQL
SELECT (SELECT count(*) FROM public.supplier_purchase_receipts WHERE tenant_id=$tenant AND site_id=$site AND purchase_id=$rank_purchase_id)=1
 AND (SELECT count(*)=2 AND sum(total_cost_amount)=5
  FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site AND purchase_id=$rank_purchase_id);
SQL
)" == t ]]
    rank_payment_after="$(lane_payment_state)"
    if [[ "$rank_immediate" == true ]]; then
      IFS='|' read -r rank_payments_before rank_withdrawals_before <<<"$rank_payment_before"
      [[ "$rank_payment_after" == "$((rank_payments_before+1))|$((rank_withdrawals_before+1))" ]]
      [[ "$(sql -qAt <<SQL
SELECT count(*)=1 FROM public.supplier_payment_allocations a
 JOIN public.supplier_payments p ON p.id=a.payment_id AND p.tenant_id=a.tenant_id
 JOIN public.account_transactions t ON t.id=p.account_transaction_id AND t.tenant_id=p.tenant_id
WHERE a.tenant_id=$tenant AND a.purchase_id=$rank_purchase_id AND a.amount=5
 AND p.company_account_id=$immediate_account AND p.site_id=$site AND p.status='posted'
 AND t.site_id=$site AND t.account_id=$immediate_account AND t.transaction_type='withdrawal' AND t.amount=5
 AND t.related_supplier_payment_id=p.id;
SQL
)" == t ]]
    else
      [[ "$rank_payment_after" == "$rank_payment_before" ]]
    fi
    rank_stock_after="$(warehouse_delta_cursor)"
    rank_purchase_after="$(sql -qAt -c "$purchase_cursor" </dev/null)"
    [[ "$(sql -qAt -c "SET ROLE service_role; $rank_call" </dev/null)" == "${rank_posted%|f}|t" &&
       "$(warehouse_delta_cursor)" == "$rank_stock_after" && "$(lane_payment_state)" == "$rank_payment_after" &&
       "$(sql -qAt -c "$purchase_cursor" </dev/null)" == "$rank_purchase_after" ]]
  done
  echo 'PR359_CBA_RESTORED_RECEIPT_ALL_MODES_STOCK_RANK_PASS installed_candidate=true current_and_historical_invoice=true both_stock_keys_before_period=true real_transfer_holder=true no_early_purchase_cursor=true rollback_clean=true exact_replay=true immediate_registered_and_walkin=true one_withdrawal_each=true global_order_approved=false' >&2
  observed_lock_witnesses+=("receipt_stocks_before_month")
  receiptModesBothStockKeysBeforePeriod=true
  receiptModesTransferBothStartOrders=true
  echo 'PR359_CBA_RESTORED_RECEIPT_TRANSFER_BOTH_ORDERS_PASS four_modes=true exact_shared_stock_wait=true reverse_lower_warehouse_held=true before_month=true clean_rollback=true global_order_approved=false' >&2
  # A stock transfer exercises current-period posting; now pair the same
  # installed receipt writer with the real accrual close of its invoice
  # month, while its stock would post in a different (current Gaza) month.
  for close_pair_first in period_close receipt; do
    if [[ "$close_pair_first" == period_close ]]; then close_pair_offset=28; else close_pair_offset=29; fi
    close_pair_date="$(sql -qAt -c "SELECT (date_trunc('month', '$receipt_gaza_date'::date)-make_interval(months=>$close_pair_offset))::date" </dev/null)"
    close_pair_month="${close_pair_date%-*}"
    [[ "$close_pair_date" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ && "$close_pair_month" != "$receipt_gaza_month" ]]
    close_pair_draft="$(sql -qAt <<SQL
SET ROLE service_role;
SELECT public.powerhub_financial_accrual_period_save_review(
 $tenant,$site,'$close_pair_month',$actor,jsonb_build_object(
 'unbilled_service','Disposable historical period without billable activity',
 'invoice_cutoff','Verified no invoices for this disposable historical month',
 'supplier_reconciliation','Verified no unposted supplier balances in this fixture',
 'inventory_reconciliation','Verified movement month remains outside this fixture period',
 'payroll_reconciliation','Verified no payroll in this disposable scope',
 'depreciation_register','Verified no assets for this disposable scope',
 'provision_assessment','Verified no provisions for this disposable scope',
 'tax_reconciliation','Verified no tax activity in this disposable scope'));
SQL
)"
    [[ "$close_pair_draft" =~ ^[1-9][0-9]*$ ]]
    close_pair_purchase_key="cba-auto-d6:$close_pair_first"
    close_pair_receipt="${auto_call/"$receipt_invoice_tuple"/"'CBA-AUTO-D6-$close_pair_first','$close_pair_date'"}"
    close_pair_receipt="${close_pair_receipt/"$auto_key"/"$close_pair_purchase_key"}"
    close_pair_close="SELECT result->>'id',result->>'status',result->>'alreadyLocked',result->>'sourceFingerprint'
      FROM public.powerhub_financial_accrual_period_lock($tenant,$site,'$close_pair_month',$b416_checker) AS t(result)"
    if [[ "$close_pair_first" == period_close ]]; then
      close_pair_holder="$close_pair_close"; close_pair_writer="$close_pair_receipt"
    else
      close_pair_holder="$close_pair_receipt"; close_pair_writer="$close_pair_close"
    fi
    close_pair_stock_before="$(warehouse_delta_cursor)"
    close_pair_cursor_before="$(sql -qAt -c "$purchase_cursor" </dev/null)"
    close_pair_visible() {
      sql -qAt -c "SELECT r.status,(SELECT count(*) FROM public.supplier_purchases
        WHERE tenant_id=$tenant AND site_id=$site AND operation_key='$close_pair_purchase_key')
        FROM public.financial_accrual_period_reviews r WHERE r.tenant_id=$tenant
        AND r.site_id=$site AND r.id=$close_pair_draft AND r.period='$close_pair_month'" </dev/null
    }
    [[ "$(close_pair_visible)" == 'draft|0' ]]
    rm -f "$work/release"
    cba_hold_until_observed "$work" ROLLBACK >"$work/receipt-d6-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL idle_in_transaction_session_timeout='35s';
$close_pair_holder;
SET LOCAL application_name='cba_receipt_d6_holder';
SQL
    raw_holder=$!
    ready=false
    for _ in $(seq 1 65); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity
        WHERE datname=current_database() AND application_name='cba_receipt_d6_holder'
         AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep .1
    done
    [[ "$ready" == true ]] || { cat "$work/receipt-d6-holder" >&2; echo "CB_A_RECEIPT_D6_HOLDER_FAILED:$close_pair_first" >&2; exit 1; }
    sql -qAt >"$work/receipt-d6-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='25s';
SET LOCAL application_name='cba_receipt_d6_writer';
$close_pair_writer;
COMMIT;
SQL
    writer=$!
    blocked=false
    for _ in $(seq 1 65); do
      close_pair_probe="$(sql -qAt <<SQL
WITH lock_keys AS (
 SELECT hashtextextended('powerhub:accrual-period:$tenant:$site:$close_pair_month',0) invoice_key,
        hashtextextended('powerhub:accrual-period:$tenant:$site:$receipt_gaza_month',0) movement_key,
        hashtextextended('$tenant:inventory-stock:$receipt_wh:$receipt_lo',0) lo,
        hashtextextended('$tenant:inventory-stock:$receipt_wh:$receipt_hi',0) hi
), contenders AS (
 SELECT w.pid waiter,h.pid holder FROM pg_stat_activity w
 JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 WHERE w.datname=current_database() AND h.datname=current_database()
  AND w.application_name='cba_receipt_d6_writer' AND h.application_name='cba_receipt_d6_holder'
  AND w.wait_event_type='Lock'
), observed AS (
 SELECT c.waiter,c.holder,l.pid,l.granted,((l.classid::bigint<<32)|l.objid::bigint) key
 FROM contenders c JOIN pg_locks l ON l.pid IN (c.waiter,c.holder)
 WHERE l.locktype='advisory' AND l.objsubid=1
)
SELECT invoice_key<>movement_key AND lo<>hi
 AND EXISTS(SELECT 1 FROM observed WHERE pid=waiter AND key=invoice_key AND NOT granted)
 AND EXISTS(SELECT 1 FROM observed WHERE pid=holder AND key=invoice_key AND granted)
 AND CASE '$close_pair_first' WHEN 'period_close' THEN
  (SELECT count(*) FROM observed WHERE pid=waiter AND key IN (lo,hi) AND granted)=2
  AND NOT EXISTS(SELECT 1 FROM observed WHERE pid=waiter AND key=movement_key AND granted)
  AND NOT EXISTS(SELECT 1 FROM observed WHERE pid=holder AND key IN (lo,hi) AND granted)
 ELSE
  (SELECT count(*) FROM observed WHERE pid=holder AND key IN (lo,hi,movement_key) AND granted)=3
  AND NOT EXISTS(SELECT 1 FROM observed WHERE pid=waiter AND key IN (lo,hi) AND granted)
 END FROM lock_keys;
SQL
)" || { echo "CB_A_RECEIPT_D6_PROBE_FAILED:$close_pair_first" >&2; exit 1; }
      if [[ "$close_pair_probe" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep .1
    done
    [[ "$blocked" == true ]] || { cat "$work/receipt-d6-writer" >&2; echo "CB_A_RECEIPT_D6_WAIT_MISSING:$close_pair_first" >&2; exit 1; }
    [[ "$(close_pair_visible)" == 'draft|0' && "$(warehouse_delta_cursor)" == "$close_pair_stock_before" &&
       "$(sql -qAt -c "$purchase_cursor" </dev/null)" == "$close_pair_cursor_before" ]]
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/receipt-d6-holder" >&2; exit 1; }; raw_holder=
    wait "$writer" || { cat "$work/receipt-d6-writer" >&2; exit 1; }; writer=
    if [[ "$close_pair_first" == period_close ]]; then
      grep -Eq "^$close_pair_draft[|]locked[|]false[|][0-9a-f]{32}$" "$work/receipt-d6-holder"
      close_pair_posted="$(grep -E '^[1-9][0-9]*[|][1-9][0-9]*[|]f$' "$work/receipt-d6-writer")"
      close_pair_purchase_id="${close_pair_posted%%|*}"
      [[ "$(close_pair_visible)" == 'draft|1' && "$(warehouse_delta_cursor)" == "$((close_pair_stock_before+2))" ]]
      [[ "$(sql -qAt -c "SELECT count(*)=2 AND sum(total_cost_amount)=5 FROM public.inventory_stock_movements
          WHERE tenant_id=$tenant AND site_id=$site AND purchase_id=$close_pair_purchase_id
            AND to_char(occurred_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')='$receipt_gaza_month'" </dev/null)" == t ]]
      [[ "$(sql -qAt -c "SET ROLE service_role; $close_pair_receipt" </dev/null)" == "${close_pair_posted%|f}|t" &&
         "$(close_pair_visible)" == 'draft|1' && "$(warehouse_delta_cursor)" == "$((close_pair_stock_before+2))" ]]
    else
      grep -Eq '^[1-9][0-9]*[|][1-9][0-9]*[|]f$' "$work/receipt-d6-holder"
      grep -Eq "^$close_pair_draft[|]locked[|]false[|][0-9a-f]{32}$" "$work/receipt-d6-writer"
      close_pair_fp="$(sed -n '1s/.*|//p' "$work/receipt-d6-writer")"
      [[ "$(sql -qAt <<SQL
SET ROLE service_role;
SELECT (public.powerhub_financial_accrual_period_lock($tenant,$site,'$close_pair_month',$b416_checker)->>'alreadyLocked')='true'
 AND (public.powerhub_financial_accrual_period_review_status($tenant,$site,'$close_pair_month')->>'sourceFingerprint')='$close_pair_fp'
 AND (public.powerhub_financial_accrual_period_review_status($tenant,$site,'$close_pair_month')->>'driftDetected')='false';
SQL
)" == t ]]
      if sql -qAt -c "SET ROLE service_role; $close_pair_receipt" </dev/null >"$work/receipt-d6-closed" 2>&1; then
        echo 'CB_A_RECEIPT_D6_CLOSED_INVOICE_WRITTEN' >&2; exit 1
      fi
      grep -q 'D4_ACCRUAL_SOURCE_PERIOD_LOCKED' "$work/receipt-d6-closed"
      [[ "$(close_pair_visible)" == 'locked|0' && "$(warehouse_delta_cursor)" == "$close_pair_stock_before" &&
         "$(sql -qAt -c "$purchase_cursor" </dev/null)" == "$close_pair_cursor_before" ]]
    fi
  done
  echo 'PR359_CBA_RESTORED_AUTO_RECEIPT_D6_CLOSE_PAIR_PASS real_writer_pair=true both_start_orders=true historic_invoice_current_movement=true exact_invoice_period_wait=true clean_rollback=true stable_replay=true closed_period_enforced=true global_order_approved=false' >&2
  # The original opposite first waits are retained in run 50744395741.
  # On this packaged candidate both actual writers must reach stock first.
  fuel_pair_seed="$(sql -qAt <<SQL
BEGIN;
INSERT INTO public.generators(tenant_id,site_id,code,name,rated_capacity_kw,fuel_type,operating_hours)
 VALUES($tenant,$site,'CBA-FUEL-RANK','Disposable restored fuel rank',1,'diesel',0) RETURNING id AS generator_id \gset
INSERT INTO public.inventory_warehouses(tenant_id,site_id,code,name,location_type,generator_id,created_by_user_id)
 VALUES($tenant,$site,'CBA-FUEL-RANK','Disposable fuel rank tank','generator_fuel_tank',:generator_id,$actor)
 RETURNING id AS tank_id \gset
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
 VALUES($tenant,'CBA-FUEL-RANK','Disposable fuel rank','fuel','liter',0,$actor) RETURNING id AS item_id \gset
SET LOCAL ROLE service_role;
SELECT movement_id FROM public.powerhub_inventory_record_stock_movement(
 $tenant,$site,$actor,$receipt_wh,:item_id,'adjustment_in',10,2,null,'Fuel rank','Disposable initial fuel','cba-fuel-rank-seed') \gset
COMMIT;
SELECT :generator_id,:tank_id,:item_id, to_char(clock_timestamp() AT TIME ZONE 'UTC','YYYY-MM-DD"T"HH24:MI:SS.US"Z"');
SQL
)"
  IFS='|' read -r fuel_gen fuel_tank fuel_item fuel_time <<<"$fuel_pair_seed"
  for id in "$fuel_gen" "$fuel_tank" "$fuel_item"; do [[ "$id" =~ ^[1-9][0-9]*$ ]]; done
  [[ "$fuel_time" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{6}Z$ ]]
  for fuel_first in issue fill; do
    issue_key="cba-fuel-rank-issue-$fuel_first"
    fill_key="cba-fuel-rank-fill-$fuel_first"
    issue_call="SELECT movement_id,replayed FROM public.powerhub_inventory_record_stock_movement(
      $tenant,$site,$actor,$receipt_wh,$fuel_item,'fuel_consumption',1,null,$fuel_gen,'Stock rank',null,'$issue_key')"
    fill_call="SELECT fuel_event_id,replayed FROM public.powerhub_inventory_record_fuel_fill(
      $tenant,$site,$actor,$fuel_gen,$fuel_item,$receipt_wh,$fuel_tank,1,'$fuel_time',null,null,null,'Fuel rank',null,'$fill_key')"
    if [[ "$fuel_first" == issue ]]; then
      fuel_holder="$issue_call"; fuel_writer="$fill_call"; committed_key="fuel-fill:$fill_key:issue"; aborted_key="$issue_key"
    else
      fuel_holder="$fill_call"; fuel_writer="$issue_call"; committed_key="$issue_key"; aborted_key="fuel-fill:$fill_key:issue"
    fi
    rm -f "$work/release"
    cba_hold_until_observed "$work" ROLLBACK >"$work/fuel-rank-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL application_name='cba_fuel_rank_holder';
$fuel_holder;
SQL
    raw_holder=$!
    ready=false
    for _ in $(seq 1 65); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='cba_fuel_rank_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep .1
    done
    [[ "$ready" == true ]] || { cat "$work/fuel-rank-holder" >&2; exit 1; }
    sql -qAt >"$work/fuel-rank-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL application_name='cba_fuel_rank_writer';
$fuel_writer;
COMMIT;
SQL
    writer=$!
    blocked=false
    for _ in $(seq 1 65); do
      probe="$(sql -qAt <<SQL
WITH pair AS (
 SELECT w.pid AS waiter,h.pid AS holder FROM pg_stat_activity w
 JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 WHERE w.datname=current_database() AND h.datname=current_database()
 AND w.application_name='cba_fuel_rank_writer' AND h.application_name='cba_fuel_rank_holder'
), stock AS (SELECT hashtextextended('$tenant:inventory-stock:$receipt_wh:$fuel_item',0) AS k)
SELECT EXISTS(SELECT 1 FROM pair p CROSS JOIN stock s
 JOIN pg_locks h ON h.locktype='advisory' AND h.objsubid=1 AND h.granted
  AND h.classid::bigint=((s.k>>32)&4294967295) AND h.objid::bigint=(s.k&4294967295)
 WHERE h.pid=p.holder
 AND EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=p.waiter AND l.locktype='advisory'
   AND l.objsubid=1 AND l.classid=h.classid AND l.objid=h.objid AND NOT l.granted));
SQL
)"
      if [[ "$probe" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep .1
    done
    [[ "$blocked" == true ]] || { cat "$work/fuel-rank-writer" >&2; echo "CBA_FUEL_RANK_WAIT_MISSING:$fuel_first" >&2; exit 1; }
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/fuel-rank-holder" >&2; exit 1; }; raw_holder=''
    wait "$writer" || { cat "$work/fuel-rank-writer" >&2; exit 1; }; writer=''
    committed="$(cat "$work/fuel-rank-writer")"
    [[ "$committed" =~ ^[1-9][0-9]*\|f$ ]]
    [[ "$(sql -qAt -c "SET ROLE service_role; $fuel_writer" </dev/null)" == "${committed%|f}|t" ]]
    [[ "$(sql -qAt -c "SELECT count(*) FILTER(WHERE operation_key='$committed_key')=1
     AND count(*) FILTER(WHERE operation_key='$aborted_key')=0
     FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site AND item_id=$fuel_item" </dev/null)" == t ]]
  done
  echo 'PR359_CBA_RESTORED_FUEL_STOCK_RANK_PASS installed_candidate=true exact_stock_wait=true both_start_orders=true clean_rollback=true replay=true global_order_approved=false' >&2
  fuelStockBothStartOrders=true
  # Different items do not share a stock lock. Pair actual fill and
  # maintenance-part calls against the same generator and local month.
  # Run both orders after the candidate fix; 50771566326 recorded the original split.
  maint_seed="$(sql -qAt <<SQL
BEGIN;
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
 VALUES($tenant,'CBA-MAINT-RANK','Disposable maintenance filter','filter','piece',0,$actor)
 RETURNING id AS part_item \gset
SET LOCAL ROLE service_role;
SELECT movement_id FROM public.powerhub_inventory_record_stock_movement(
 $tenant,$site,$actor,$receipt_wh,:part_item,'adjustment_in',10,3,null,'Maintenance rank','Disposable test stock for a real maintenance issue','cba-maint-rank-seed') \gset
SELECT work_order_id FROM public.powerhub_maintenance_create_work_order(
 $tenant,$site,$actor,$fuel_gen,null,'repair','normal','Disposable maintenance rank',null,null,null,null,'cba-maint-rank-order') \gset
COMMIT;
SELECT :part_item,:work_order_id,to_char('$fuel_time'::timestamptz AT TIME ZONE 'Asia/Gaza','YYYY-MM');
SQL
)"
  IFS='|' read -r part_item maint_order maint_month <<<"$maint_seed"
  [[ "$part_item" =~ ^[1-9][0-9]*$ && "$maint_order" =~ ^[1-9][0-9]*$ && "$maint_month" =~ ^[0-9]{4}-[0-9]{2}$ && "$part_item" != "$fuel_item" ]]
  for fuel_first in maintenance fill; do
    maint_key="cba-maint-rank-part-$fuel_first"
    fill_key="cba-maint-rank-fill-$fuel_first"
    part_call="SELECT part_id,replayed FROM public.powerhub_maintenance_add_part(
      $tenant,$site,$actor,$maint_order,$part_item,$receipt_wh,1,null,'$maint_key')"
    fill_call="SELECT fuel_event_id,replayed FROM public.powerhub_inventory_record_fuel_fill(
      $tenant,$site,$actor,$fuel_gen,$fuel_item,$receipt_wh,$fuel_tank,1,'$fuel_time',null,null,null,'Maintenance rank',null,'$fill_key')"
    if [[ "$fuel_first" == maintenance ]]; then
      fuel_holder="$part_call"; fuel_writer="$fill_call"; waiter_item="$fuel_item"
    else
      fuel_holder="$fill_call"; fuel_writer="$part_call"; waiter_item="$part_item"
    fi
    rm -f "$work/release"
    month_dir="$work/fuel-month"; gen_dir="$work/fuel-generator"
    mkdir -p "$month_dir" "$gen_dir"
    rm -f "$month_dir/release" "$gen_dir/release"
    cba_fuel_rank_wait() {
      local clause="$1" attempt
      for attempt in $(seq 1 65); do
        [[ "$(sql -qAt -c "SELECT ($clause)" </dev/null)" != t ]] || return 0
        sleep .1
      done
      cat "$work/month-only-holder" "$work/month-only-writer" "$work/month-generator-holder" >&2 || :
      return 1
    }
    cba_hold_until_observed "$month_dir" ROLLBACK >"$work/month-only-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL application_name='cba_fuel_month_only';
SELECT pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:$tenant:$site:$maint_month',0));
SQL
    raw_holder=$!
    cba_fuel_rank_wait "EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_fuel_month_only' AND state='idle in transaction' AND wait_event='ClientRead')"
    sql -qAt >"$work/month-only-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='30s';
SET LOCAL application_name='cba_fuel_month_writer';
$fuel_writer;
ROLLBACK;
SQL
    writer=$!
    cba_fuel_rank_wait "EXISTS(SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
      WHERE w.datname=current_database() AND h.datname=current_database() AND w.application_name='cba_fuel_month_writer'
      AND h.application_name='cba_fuel_month_only' AND w.wait_event_type='Lock' AND w.wait_event='advisory')"
    # NOWAIT conflicts with previously acquired row locks, including ones
    # that are not represented as granted tuple entries in pg_locks.
    cba_hold_until_observed "$gen_dir" ROLLBACK >"$work/month-generator-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL application_name='cba_fuel_generator_observer';
SELECT id FROM public.generators WHERE tenant_id=$tenant AND site_id=$site AND id=$fuel_gen FOR UPDATE NOWAIT \gset
SQL
    closer=$!
    cba_fuel_rank_wait "EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database() AND application_name='cba_fuel_generator_observer' AND state='idle in transaction' AND wait_event='ClientRead')"
    : >"$month_dir/release"
    wait "$raw_holder"; raw_holder=
    cba_fuel_rank_wait "EXISTS(SELECT 1 FROM pg_stat_activity w JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
      WHERE w.datname=current_database() AND h.datname=current_database() AND w.application_name='cba_fuel_month_writer'
      AND h.application_name='cba_fuel_generator_observer' AND w.wait_event_type='Lock' AND w.wait_event IN ('transactionid','tuple'))"
    : >"$gen_dir/release"
    wait "$closer"; closer=
    wait "$writer"; writer=
    [[ "$(cat "$work/month-only-writer")" =~ ^[1-9][0-9]*[|]f$ ]]
    echo "PR359_CBA_FUEL_GENERATOR_ROW_AFTER_MONTH_PASS paired_holder=$fuel_first free_during_month_wait=true exact_row_wait_after_month_release=true rollback=true" >&2
    cba_hold_until_observed "$work" ROLLBACK >"$work/maint-rank-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL application_name='cba_maint_rank_holder';
$fuel_holder;
SQL
    raw_holder=$!
    ready=false
    for _ in $(seq 1 65); do
      if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
        AND application_name='cba_maint_rank_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
      kill -0 "$raw_holder" 2>/dev/null || break
      sleep .1
    done
    [[ "$ready" == true ]] || { cat "$work/maint-rank-holder" >&2; exit 1; }
    sql -qAt >"$work/maint-rank-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL application_name='cba_maint_rank_writer';
$fuel_writer;
COMMIT;
SQL
    writer=$!
    blocked=false
    for _ in $(seq 1 65); do
      probe="$(sql -qAt <<SQL
WITH pair AS (
 SELECT w.pid AS waiter,h.pid AS holder FROM pg_stat_activity w
 JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 WHERE w.datname=current_database() AND h.datname=current_database()
 AND w.application_name='cba_maint_rank_writer' AND h.application_name='cba_maint_rank_holder'
), keys AS (
 SELECT hashtextextended('powerhub:accrual-period:$tenant:$site:$maint_month',0) AS month,
        hashtextextended('$tenant:inventory-stock:$receipt_wh:$waiter_item',0) AS stock
)
SELECT EXISTS(SELECT 1 FROM pair p CROSS JOIN keys k
 WHERE EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=p.waiter AND l.locktype='advisory'
   AND l.objsubid=1 AND NOT l.granted AND l.classid::bigint=((k.month>>32)&4294967295)
   AND l.objid::bigint=(k.month&4294967295))
 AND EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=p.waiter AND l.locktype='advisory'
   AND l.objsubid=1 AND l.granted AND l.classid::bigint=((k.stock>>32)&4294967295)
   AND l.objid::bigint=(k.stock&4294967295))
 AND EXISTS(SELECT 1 FROM pg_locks l WHERE l.pid=p.holder AND l.locktype='advisory'
   AND l.objsubid=1 AND l.granted AND l.classid::bigint=((k.month>>32)&4294967295)
   AND l.objid::bigint=(k.month&4294967295)));
SQL
)"
      if [[ "$probe" == t ]]; then blocked=true; break; fi
      kill -0 "$writer" 2>/dev/null || break
      sleep .1
    done
    [[ "$blocked" == true ]] || { cat "$work/maint-rank-writer" >&2; echo "CBA_MAINT_RANK_WAIT_MISSING:$fuel_first" >&2; exit 1; }
    : >"$work/release"
    wait "$raw_holder" || { cat "$work/maint-rank-holder" >&2; exit 1; }; raw_holder=''
    wait "$writer" || { cat "$work/maint-rank-writer" >&2; exit 1; }; writer=''
    committed="$(cat "$work/maint-rank-writer")"
    [[ "$committed" =~ ^[1-9][0-9]*\|f$ ]]
    [[ "$(sql -qAt -c "SET ROLE service_role; $fuel_writer" </dev/null)" == "${committed%|f}|t" ]]
    [[ "$(sql -qAt -c "SELECT
       (SELECT count(*) FROM public.generator_maintenance_work_order_parts
        WHERE tenant_id=$tenant AND work_order_id=$maint_order AND operation_key='$maint_key')=CASE '$fuel_first' WHEN 'fill' THEN 1 ELSE 0 END
       AND (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site
        AND generator_id=$fuel_gen AND operation_key IN ('fuel-fill:$fill_key:issue','maint-part:$tenant:'||md5('$maint_key')))=1
       AND EXISTS (SELECT 1 FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site
        AND generator_id=$fuel_gen AND item_id=$waiter_item AND operation_key=CASE '$fuel_first' WHEN 'fill'
        THEN 'maint-part:$tenant:'||md5('$maint_key') ELSE 'fuel-fill:$fill_key:issue' END);" </dev/null)" == t ]]
  done
  echo 'PR359_CBA_RESTORED_FUEL_MAINT_RANK_PASS different_items=true exact_month_wait=true both_start_orders=true no_early_generator_wait=true clean_rollback=true replay=true global_order_approved=false' >&2
  fuelMaintenanceMonthBeforeGenerator=true
  observed_lock_witnesses+=("fuel_maintenance_month_before_generator")
  # Same restored RPC, now with its three derived readings. A real D6
  # close from above must reject a historical write with no partial effects.
  measured_key='cba-fuel-rank-measured'
  historic_key='cba-fuel-rank-closed'
  measured_call="SELECT fuel_event_id,replayed FROM public.powerhub_inventory_record_fuel_fill(
     $tenant,$site,$actor,$fuel_gen,$fuel_item,$receipt_wh,$fuel_tank,1,'$fuel_time',2,3,10,'Measured fuel rank',null,'$measured_key')"
  closed_fuel_call="SELECT fuel_event_id FROM public.powerhub_inventory_record_fuel_fill(
     $tenant,$site,$actor,$fuel_gen,$fuel_item,$receipt_wh,$fuel_tank,1,
     ('$close_pair_month-15 12:00:00'::timestamp AT TIME ZONE 'Asia/Gaza'),2,3,10,'Closed fuel rank',null,'$historic_key')"
  if sql -qAt -c "SET ROLE service_role; $closed_fuel_call" </dev/null >"$work/fuel-rank-closed" 2>&1; then
    echo 'CB_A_FUEL_RANK_CLOSED_PERIOD_WAS_WRITABLE' >&2; exit 1
  fi
  grep -q 'D4_ACCRUAL_SOURCE_PERIOD_LOCKED' "$work/fuel-rank-closed"
  measured_out="$(sql -qAt -c "SET ROLE service_role; $measured_call" </dev/null)"
  [[ "$measured_out" =~ ^[1-9][0-9]*\|f$ ]]
  [[ "$(sql -qAt -c "SET ROLE service_role; $measured_call" </dev/null)" == "${measured_out%|f}|t" ]]
  [[ "$(sql -qAt -c "SELECT
    (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=$tenant AND site_id=$site
      AND generator_id=$fuel_gen AND operation_key IN ('$measured_key','$historic_key') AND id=${measured_out%|f})=1
    AND (SELECT count(*) FROM public.generator_fuel_events WHERE tenant_id=$tenant AND generator_id=$fuel_gen
      AND operation_key='$historic_key')=0
    AND (SELECT count(*) FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site
      AND generator_id=$fuel_gen AND operation_key='fuel-fill:$measured_key:issue' AND quantity=1)=1
    AND NOT EXISTS(SELECT 1 FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND generator_id=$fuel_gen
      AND operation_key='fuel-fill:$historic_key:issue')
    AND (SELECT count(*) FROM public.generator_fuel_readings WHERE tenant_id=$tenant AND site_id=$site
      AND generator_id=$fuel_gen AND ((operation_key='$measured_key:level-before' AND reading_value=2)
       OR (operation_key='$measured_key:level-after' AND reading_value=3)
       OR (operation_key='$measured_key:operating-hours' AND reading_value=10)))=3
    AND NOT EXISTS(SELECT 1 FROM public.generator_fuel_readings WHERE tenant_id=$tenant AND generator_id=$fuel_gen
      AND operation_key LIKE '$historic_key:%')
    AND EXISTS(SELECT 1 FROM public.generators WHERE tenant_id=$tenant AND site_id=$site AND id=$fuel_gen
      AND fuel_level_liters=3 AND operating_hours=10);" </dev/null)" == t ]]
  echo 'PR359_CBA_RESTORED_MEASURED_FUEL_D6_GUARD_PASS actual_close=true closed_historical_rejected=true three_exact_readings=true exact_replay=true global_order_approved=false' >&2
  measuredFuelExactReplayAndClosedPeriodDenied=true
  # Exercise the installed correction RPC, whose reversal and replacement both
  # affect the period of the original movement as well as their posting month.
  correction_scope="$(sql -qAt <<SQL
BEGIN;
INSERT INTO public.inventory_items(tenant_id,sku,name,category,base_unit,reorder_point,created_by_user_id)
 VALUES($tenant,'CBA-CORR-RANK','Disposable historical correction','filter','piece',0,$actor)
 RETURNING id AS item_id \gset
INSERT INTO public.inventory_stock_movements(tenant_id,site_id,warehouse_id,item_id,movement_type,
 quantity,unit_cost,total_cost_amount,notes,operation_key,occurred_at,created_by_user_id)
 VALUES($tenant,$site,$receipt_wh,:item_id,'adjustment_in',4,2,8,
 'Disposable historical stock seed','cba-corr-d6-original',
 (date_trunc('month', now() AT TIME ZONE 'Asia/Gaza') - interval '34 months' + interval '14 days') AT TIME ZONE 'Asia/Gaza',$actor)
 RETURNING id AS source_id,to_char(occurred_at AT TIME ZONE 'Asia/Gaza','YYYY-MM') AS original_month \gset
COMMIT;
SELECT :item_id,:source_id,:'original_month';
SQL
)"
  IFS='|' read -r correction_item correction_source correction_month <<<"$correction_scope"
  [[ "$correction_item" =~ ^[1-9][0-9]*$ && "$correction_source" =~ ^[1-9][0-9]*$ &&
     "$correction_month" =~ ^[0-9]{4}-[0-9]{2}$ && "$correction_month" < "$receipt_gaza_month" ]]
  correction_draft="$(sql -qAt <<SQL
SET ROLE service_role;
SELECT public.powerhub_financial_accrual_period_save_review(
 $tenant,$site,'$correction_month',$actor,jsonb_build_object(
 'unbilled_service','No billable activity in this disposable month',
 'invoice_cutoff','No invoices in this disposable month',
 'supplier_reconciliation','No supplier balances in this fixture',
 'inventory_reconciliation','Verified four stock units at two each',
 'payroll_reconciliation','No payroll in this fixture',
 'depreciation_register','No assets in this fixture',
 'provision_assessment','No provisions in this fixture',
 'tax_reconciliation','No tax activity in this fixture'));
SQL
)"
  [[ "$correction_draft" =~ ^[1-9][0-9]*$ ]]
  correction_call="SELECT original_movement_id,reversal_movement_id,replacement_movement_id,replayed
    FROM public.powerhub_inventory_correct_stock_movement($tenant,$site,$actor,$correction_source,3,2,
     'CBA-CORR-D6','Disposable rank correction','Verified historical adjustment','cba-corr-d6')"
  # Reverse start direction. The real correction writes but rolls back; the
  # concurrent historical close must wait on that exact period, not a row or
  # the current posting period. Roll the close back too and reuse the fixture.
  rm -f "$work/release"
  cba_hold_until_observed "$work" ROLLBACK >"$work/correction-d6-reverse-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL idle_in_transaction_session_timeout='35s';
$correction_call;
SET LOCAL application_name='cba_stock_correction_d6_reverse_holder';
SQL
  raw_holder=$!
  ready=false
  for _ in $(seq 1 65); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
      AND application_name='cba_stock_correction_d6_reverse_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep .1
  done
  [[ "$ready" == true ]] || { cat "$work/correction-d6-reverse-holder" >&2; exit 1; }
  sql -qAt >"$work/correction-d6-reverse-closer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='25s';
SET LOCAL application_name='cba_stock_correction_d6_reverse_closer';
SELECT (r->>'status') || '|' || (r->>'alreadyLocked') || '|' || (r->>'id')
  FROM public.powerhub_financial_accrual_period_lock(
    $tenant,$site,'$correction_month',$b416_checker) AS t(r);
ROLLBACK;
SQL
  closer=$!
  blocked=false
  for _ in $(seq 1 65); do
    probe="$(sql -qAt <<SQL
WITH pair AS (
 SELECT w.pid AS waiter,h.pid AS holder FROM pg_stat_activity w
 JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 WHERE w.datname=current_database() AND h.datname=current_database()
 AND w.application_name='cba_stock_correction_d6_reverse_closer'
 AND h.application_name='cba_stock_correction_d6_reverse_holder'
), actual AS (
 SELECT pid,granted,((classid::bigint<<32)|objid::bigint) AS k
 FROM pg_locks WHERE locktype='advisory' AND objsubid=1
 AND pid IN (SELECT waiter FROM pair UNION SELECT holder FROM pair)
), keys AS (
 SELECT hashtextextended('powerhub:accrual-period:$tenant:$site:$correction_month',0) AS historical,
        hashtextextended('powerhub:accrual-period:$tenant:$site:$receipt_gaza_month',0) AS posting,
        hashtextextended('$tenant:inventory-stock:$receipt_wh:$correction_item',0) AS stock
)
SELECT EXISTS(SELECT 1 FROM pair p CROSS JOIN keys k
 WHERE cardinality(pg_blocking_pids(p.waiter))=1
 AND EXISTS (SELECT 1 FROM actual a WHERE a.pid=p.holder AND a.k=k.historical AND a.granted)
 AND EXISTS (SELECT 1 FROM actual a WHERE a.pid=p.holder AND a.k=k.posting AND a.granted)
 AND EXISTS (SELECT 1 FROM actual a WHERE a.pid=p.holder AND a.k=k.stock AND a.granted)
 AND EXISTS (SELECT 1 FROM actual a WHERE a.pid=p.waiter AND a.k=k.historical AND NOT a.granted)
 AND NOT EXISTS (SELECT 1 FROM actual a WHERE a.pid=p.waiter AND a.k IN(k.stock,k.posting)));
SQL
)"
    if [[ "$probe" == t ]]; then blocked=true; break; fi
    kill -0 "$closer" 2>/dev/null || break
    sleep .1
  done
  [[ "$blocked" == true ]] || { cat "$work/correction-d6-reverse-closer" >&2; echo 'CB_A_D6_STOCK_CORRECTION_EXACT_WAIT_MISSING' >&2; exit 1; }
  : >"$work/release"
  wait "$raw_holder" || { cat "$work/correction-d6-reverse-holder" >&2; exit 1; }; raw_holder=''
  wait "$closer" || { cat "$work/correction-d6-reverse-closer" >&2; exit 1; }; closer=''
  [[ "$(cat "$work/correction-d6-reverse-holder")" =~ ^$correction_source[|][1-9][0-9]*[|][1-9][0-9]*[|]f$ ]]
  grep -Fxq "locked|false|$correction_draft" "$work/correction-d6-reverse-closer"
  [[ "$(sql -qAt <<SQL
SELECT EXISTS(SELECT 1 FROM public.financial_accrual_period_reviews WHERE tenant_id=$tenant AND site_id=$site
  AND id=$correction_draft AND period='$correction_month' AND status='draft' AND locked_at IS NULL)
 AND count(*)=1 AND count(*) FILTER(WHERE id=$correction_source AND quantity=4 AND total_cost_amount=8)=1
FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site AND item_id=$correction_item;
SQL
)" == t ]]
  historicalCloseWaitsOnCorrectionAndBothRollBack=true
  echo 'PR359_CBA_RESTORED_D6_CORRECTION_REVERSE_RANK_PASS real_correction=true exact_historical_wait=true no_partial_effects=true global_order_approved=false' >&2
  rm -f "$work/release"
  cba_hold_until_observed "$work" ROLLBACK >"$work/correction-d6-holder" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='20s';
SET LOCAL idle_in_transaction_session_timeout='35s';
SELECT r->>'status' FROM public.powerhub_financial_accrual_period_lock(
  $tenant,$site,'$correction_month',$b416_checker) AS t(r);
SET LOCAL application_name='cba_stock_correction_d6_holder';
SQL
  raw_holder=$!
  ready=false
  for _ in $(seq 1 65); do
    if [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_stat_activity WHERE datname=current_database()
      AND application_name='cba_stock_correction_d6_holder' AND state='idle in transaction' AND wait_event='ClientRead')" </dev/null)" == t ]]; then ready=true; break; fi
    kill -0 "$raw_holder" 2>/dev/null || break
    sleep .1
  done
  [[ "$ready" == true ]] || { cat "$work/correction-d6-holder" >&2; exit 1; }
  sql -qAt >"$work/correction-d6-writer" 2>&1 <<SQL &
BEGIN;
SET LOCAL ROLE service_role;
SET LOCAL statement_timeout='25s';
SET LOCAL application_name='cba_stock_correction_d6_writer';
$correction_call;
COMMIT;
SQL
  writer=$!
  blocked=false
  for _ in $(seq 1 65); do
    probe="$(sql -qAt <<SQL
WITH pair AS (
 SELECT w.pid AS waiter,h.pid AS holder FROM pg_stat_activity w
 JOIN pg_stat_activity h ON h.pid=ANY(pg_blocking_pids(w.pid))
 WHERE w.datname=current_database() AND h.datname=current_database()
 AND w.application_name='cba_stock_correction_d6_writer' AND h.application_name='cba_stock_correction_d6_holder'
), actual AS (
 SELECT pid,granted,((classid::bigint<<32)|objid::bigint) AS k
 FROM pg_locks WHERE locktype='advisory' AND objsubid=1
 AND pid IN (SELECT waiter FROM pair UNION SELECT holder FROM pair)
), keys AS (
 SELECT hashtextextended('powerhub:accrual-period:$tenant:$site:$correction_month',0) AS historical,
        hashtextextended('powerhub:accrual-period:$tenant:$site:$receipt_gaza_month',0) AS posting,
        hashtextextended('$tenant:inventory-stock:$receipt_wh:$correction_item',0) AS stock
)
SELECT EXISTS(SELECT 1 FROM pair p CROSS JOIN keys k
 WHERE EXISTS (SELECT 1 FROM actual a WHERE a.pid=p.holder AND a.k=k.historical AND a.granted)
 AND EXISTS (SELECT 1 FROM actual a WHERE a.pid=p.waiter AND a.k=k.historical AND NOT a.granted)
 AND EXISTS (SELECT 1 FROM actual a WHERE a.pid=p.waiter AND a.k=k.stock AND a.granted)
 AND NOT EXISTS (SELECT 1 FROM actual a WHERE a.pid=p.waiter AND a.k=k.posting AND a.granted));
SQL
)"
    if [[ "$probe" == t ]]; then blocked=true; break; fi
    kill -0 "$writer" 2>/dev/null || break
    sleep .1
  done
  [[ "$blocked" == true ]] || { cat "$work/correction-d6-writer" >&2; echo 'CB_A_STOCK_CORRECTION_D6_EXACT_WAIT_MISSING' >&2; exit 1; }
  : >"$work/release"
  wait "$raw_holder" || { cat "$work/correction-d6-holder" >&2; exit 1; }; raw_holder=''
  wait "$writer" || { cat "$work/correction-d6-writer" >&2; exit 1; }; writer=''
  grep -qx locked "$work/correction-d6-holder"
  correction_out="$(cat "$work/correction-d6-writer")"
  [[ "$correction_out" =~ ^$correction_source[|][1-9][0-9]*[|][1-9][0-9]*[|]f$ ]]
  [[ "$(sql -qAt -c "SET ROLE service_role; $correction_call" </dev/null)" == "${correction_out%|f}|t" ]]
  [[ "$(sql -qAt <<SQL
SELECT (SELECT status FROM public.financial_accrual_period_reviews WHERE tenant_id=$tenant AND site_id=$site
  AND id=$correction_draft AND period='$correction_month')='draft'
 AND count(*)=3
 AND count(*) FILTER(WHERE reversal_of_movement_id=$correction_source AND quantity=4 AND total_cost_amount=8
   AND to_char(occurred_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')='$receipt_gaza_month')=1
 AND count(*) FILTER(WHERE corrects_movement_id=$correction_source AND quantity=3 AND total_cost_amount=6
   AND to_char(occurred_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')='$receipt_gaza_month')=1
FROM public.inventory_stock_movements WHERE tenant_id=$tenant AND site_id=$site AND item_id=$correction_item;
SQL
)" == t ]]
  stockCorrectionBeforeHistoricalCloseAndExactReplay=true
  echo 'PR359_CBA_RESTORED_CORRECTION_D6_RANK_PASS real_close=true historical_before_posting=true stock_precedes_historical=true rollback_and_exact_replay=true global_order_approved=false' >&2
  # Pure forward contract for the eventual cohort: plan exact scopes
  # without taking any advisory lock or wiring a persistent writer to it.
  if ! sql -qAt -v planner_tenant="$tenant" -v planner_site="$site" >"$work/combined-period-plan" 2>&1 <<'SQL'
BEGIN;
CREATE TEMP TABLE cba_calendar_plan_fixture(tenant_id bigint,site_id bigint);
INSERT INTO cba_calendar_plan_fixture VALUES(:planner_tenant,:planner_site);
CREATE FUNCTION pg_temp.cba_calendar_plan(
 p_tenant bigint,p_site bigint,p_authorized_sites bigint[],p_source text,
 p_posted_at timestamptz,p_payroll_period text DEFAULT NULL,p_return_date date DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path=pg_catalog,public,pg_temp AS $plan$
DECLARE
 v_month text; v_keys jsonb;
BEGIN
 -- Site list is supplied by the authorized caller, not by a client payload.
 -- The planner also checks the concrete tenant/site against current catalog
 -- state; locking writers must revalidate row scope after their actual locks.
 IF p_tenant IS NULL OR p_tenant<=0 OR p_site IS NULL OR p_site<=0
    OR cardinality(p_authorized_sites) NOT BETWEEN 1 AND 64
    OR (p_site=ANY(p_authorized_sites)) IS DISTINCT FROM true
    OR NOT EXISTS(SELECT 1 FROM public.sites s
      WHERE s.tenant_id=p_tenant AND s.id=p_site AND s.status<>'archived') THEN
  RAISE EXCEPTION 'CBA_CALENDAR_PLAN_SCOPE' USING ERRCODE='42501';
 END IF;
 IF p_source IS NULL OR p_source NOT IN ('expense','supplier-return','payroll')
    OR p_posted_at IS NULL OR NOT isfinite(p_posted_at)
    OR p_posted_at < timestamptz '0001-01-02 00:00:00+00'
    OR p_posted_at >= timestamptz '9999-12-31 00:00:00+00'
    OR (p_source='payroll' AND (p_payroll_period IS NULL OR
         p_payroll_period !~ '^[0-9]{4}-(0[1-9]|1[0-2])$' OR left(p_payroll_period,4)='0000'))
    OR (p_source<>'payroll' AND p_payroll_period IS NOT NULL)
    OR (p_source='supplier-return' AND (p_return_date IS NULL OR NOT isfinite(p_return_date)
         OR p_return_date < date '0001-01-01' OR p_return_date >= date '10000-01-01'))
    OR (p_source<>'supplier-return' AND p_return_date IS NOT NULL) THEN
  RAISE EXCEPTION 'CBA_CALENDAR_PLAN_DATE_OR_SOURCE' USING ERRCODE='22023';
 END IF;
 -- D3 uses expense.occurred_at; D4 uses return stock occurred_at
 -- copied from returned_at, or payroll_runs.period. Payroll also writes
 -- a D3 expense using the actual posting timestamp.
 v_month:=to_char((p_posted_at AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM');
 SELECT jsonb_agg(jsonb_build_object('tenantId',p_tenant,'siteId',p_site,
     'period',m.period,'key',hashtextextended('powerhub:accrual-period:'||
       p_tenant||':'||p_site||':'||m.period,0)) ORDER BY m.period)
 INTO v_keys FROM (
   SELECT DISTINCT period FROM unnest(ARRAY[v_month,p_payroll_period]) AS x(period)
    WHERE period IS NOT NULL
 ) m;
 -- Settlement's posted supplier return uses its UTC return_date instead of
 -- treating that business date as the stock movement's accrual month.
 RETURN jsonb_build_object('accrualScopes',v_keys,'supplierSettlementDate',p_return_date);
END $plan$;
DO $test$
DECLARE
 f record; outcome jsonb; locks_before bigint; bad record; rejected boolean;
BEGIN
 SELECT * INTO STRICT f FROM cba_calendar_plan_fixture;
 SELECT count(*) INTO locks_before FROM pg_locks WHERE pid=pg_backend_pid() AND locktype='advisory';
 outcome:=pg_temp.cba_calendar_plan(f.tenant_id,f.site_id,ARRAY[f.site_id],'expense','2026-01-31 21:59:59+00');
 IF outcome #>> '{accrualScopes,0,period}' IS DISTINCT FROM '2026-01' OR
    (outcome #>> '{accrualScopes,0,key}')::bigint IS DISTINCT FROM
       hashtextextended('powerhub:accrual-period:'||f.tenant_id||':'||f.site_id||':2026-01',0) THEN
  RAISE EXCEPTION 'CBA_CALENDAR_PLAN_PRE_MIDNIGHT_MISMATCH';
 END IF;
 outcome:=pg_temp.cba_calendar_plan(f.tenant_id,f.site_id,ARRAY[f.site_id],
   'supplier-return','2026-01-31 22:00:00+00',NULL,'2026-01-30');
 IF outcome #>> '{accrualScopes,0,period}' IS DISTINCT FROM '2026-02' OR
    outcome->>'supplierSettlementDate' IS DISTINCT FROM '2026-01-30' THEN
  RAISE EXCEPTION 'CBA_CALENDAR_PLAN_STOCK_SETTLEMENT_DATE_CONFLATION';
 END IF;
 outcome:=pg_temp.cba_calendar_plan(f.tenant_id,f.site_id,ARRAY[f.site_id],
   'payroll','2026-01-31 22:00:00+00','2025-12');
 IF (SELECT array_agg(a.value->>'period' ORDER BY a.ordinality)
     FROM jsonb_array_elements(outcome->'accrualScopes') WITH ORDINALITY a(value,ordinality))
      IS DISTINCT FROM ARRAY['2025-12','2026-02'] THEN
  RAISE EXCEPTION 'CBA_CALENDAR_PLAN_PAYROLL_SPLIT_PERIOD_MISMATCH';
 END IF;
 outcome:=pg_temp.cba_calendar_plan(f.tenant_id,f.site_id,ARRAY[f.site_id],
   'payroll','2026-01-31 22:00:00+00','2026-02');
 IF jsonb_array_length(outcome->'accrualScopes')<>1 THEN
  RAISE EXCEPTION 'CBA_CALENDAR_PLAN_DUPLICATE_PERIOD';
 END IF;
 FOR bad IN SELECT * FROM (VALUES
  (f.tenant_id,f.site_id,ARRAY[]::bigint[],'expense','2026-01-31 22:00:00+00'::timestamptz,NULL::text,NULL::date,'42501'),
  (f.tenant_id+1,f.site_id,ARRAY[f.site_id],'expense','2026-01-31 22:00:00+00',NULL,NULL,'42501'),
  (f.tenant_id,f.site_id,ARRAY[f.site_id],'unknown','2026-01-31 22:00:00+00',NULL,NULL,'22023'),
  (f.tenant_id,f.site_id,ARRAY[f.site_id],'expense','infinity',NULL,NULL,'22023'),
  (f.tenant_id,f.site_id,ARRAY[f.site_id],'payroll','2026-01-31 22:00:00+00','0000-01',NULL,'22023'),
  (f.tenant_id,f.site_id,ARRAY[f.site_id],'supplier-return','2026-01-31 22:00:00+00',NULL,NULL,'22023')
 ) AS x(tenant_id,site_id,scope,source,at,period,return_date,error_code) LOOP
  rejected:=false;
  BEGIN
   PERFORM pg_temp.cba_calendar_plan(bad.tenant_id,bad.site_id,bad.scope,bad.source,bad.at,bad.period,bad.return_date);
  EXCEPTION WHEN OTHERS THEN
   IF SQLSTATE IS DISTINCT FROM bad.error_code THEN RAISE; END IF;
   rejected:=true;
  END;
  IF NOT rejected THEN RAISE EXCEPTION 'CBA_CALENDAR_PLAN_UNVALIDATED_INPUT'; END IF;
 END LOOP;
 IF (SELECT count(*) FROM pg_locks WHERE pid=pg_backend_pid() AND locktype='advisory')<>locks_before THEN
  RAISE EXCEPTION 'CBA_CALENDAR_PLAN_ACQUIRED_LOCK';
 END IF;
 RAISE NOTICE 'PR359_CBA_FINANCE_CALENDAR_PLAN_PASS; exact Gaza boundary; distinct settlement date; sorted deduplicated payroll periods; fail-closed scope; no new locks or installed writer changes';
END $test$;
-- Compare a statement-wide stock period plan to the exact keys derived by
-- the installed D4 trigger. Only temporary rows are written; source IDs
-- refer to genuine movements committed earlier in the disposable clone.
CREATE TEMP TABLE inventory_stock_movements(
 tenant_id bigint NOT NULL,site_id bigint NOT NULL,occurred_at timestamptz NOT NULL,
 reversal_of_movement_id bigint,corrects_movement_id bigint,source_issue_movement_id bigint
);
CREATE TRIGGER cba_d4_stock_scope_probe BEFORE INSERT ON pg_temp.inventory_stock_movements
 FOR EACH ROW EXECUTE FUNCTION public.powerhub_financial_accrual_guard_d4_sources();
CREATE FUNCTION pg_temp.cba_stock_period_plan(p_tenant bigint,p_site bigint,
 p_rows pg_temp.inventory_stock_movements[])
RETURNS TABLE(period text,lock_key bigint) LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path=pg_catalog,public,pg_temp AS $stock_plan$
DECLARE r pg_temp.inventory_stock_movements; ref_id bigint; origin timestamptz;
 months text[]:=ARRAY[]::text[];
BEGIN
 IF p_tenant IS NULL OR p_site IS NULL OR cardinality(p_rows) IS NULL
    OR cardinality(p_rows) NOT BETWEEN 1 AND 128 THEN
  RAISE EXCEPTION 'CBA_STOCK_PLAN_INVALID_BATCH' USING ERRCODE='22023';
 END IF;
 FOREACH r IN ARRAY p_rows LOOP
  IF r.tenant_id IS DISTINCT FROM p_tenant OR r.site_id IS DISTINCT FROM p_site
     OR r.occurred_at IS NULL OR NOT isfinite(r.occurred_at) THEN
   RAISE EXCEPTION 'CBA_STOCK_PLAN_INVALID_ROW' USING ERRCODE='42501';
  END IF;
  months:=array_append(months,to_char((r.occurred_at AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM'));
  FOREACH ref_id IN ARRAY ARRAY[r.reversal_of_movement_id,r.corrects_movement_id,r.source_issue_movement_id] LOOP
   IF ref_id IS NULL THEN CONTINUE; END IF;
   SELECT m.occurred_at INTO origin FROM public.inventory_stock_movements m
   WHERE m.id=ref_id AND m.tenant_id=p_tenant AND m.site_id=p_site;
   IF NOT FOUND THEN RAISE EXCEPTION 'CBA_STOCK_PLAN_INVALID_REFERENCE' USING ERRCODE='42501'; END IF;
   months:=array_append(months,to_char((origin AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM'));
  END LOOP;
 END LOOP;
 RETURN QUERY SELECT m.month,hashtextextended('powerhub:accrual-period:'||p_tenant||':'||p_site||':'||m.month,0)
 FROM (SELECT DISTINCT x.month FROM unnest(months) AS x(month)) m ORDER BY m.month;
END $stock_plan$;
SAVEPOINT stock_scope_observation;
DO $stock_proof$
DECLARE f record; origin_id bigint; origin_month text; actual_months text[]; keys bigint[];
 rows pg_temp.inventory_stock_movements[]; missing_rejected boolean:=false;
BEGIN
 SELECT * INTO STRICT f FROM cba_calendar_plan_fixture;
 SELECT m.id,to_char((m.occurred_at AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM')
 INTO STRICT origin_id,origin_month
 FROM public.inventory_stock_movements m WHERE m.tenant_id=f.tenant_id AND m.site_id=f.site_id
 ORDER BY m.id LIMIT 1;
 IF origin_month IN ('2024-01','2024-03') THEN RAISE EXCEPTION 'CBA_STOCK_PLAN_FIXTURE_OVERLAP'; END IF;
 rows:=ARRAY[
  ROW(f.tenant_id,f.site_id,'2024-03-10T10:00:00Z'::timestamptz,origin_id,NULL,origin_id)::pg_temp.inventory_stock_movements,
  ROW(f.tenant_id,f.site_id,'2024-01-10T10:00:00Z'::timestamptz,NULL,origin_id,NULL)::pg_temp.inventory_stock_movements
 ];
 SELECT array_agg(p.period ORDER BY p.ordinality),array_agg(p.lock_key ORDER BY p.ordinality) INTO actual_months,keys
 FROM pg_temp.cba_stock_period_plan(f.tenant_id,f.site_id,rows) WITH ORDINALITY p;
 IF actual_months IS DISTINCT FROM (SELECT array_agg(x ORDER BY x) FROM unnest(ARRAY['2024-01','2024-03',origin_month]) x)
    OR EXISTS(SELECT 1 FROM pg_locks WHERE pid=pg_backend_pid() AND locktype='advisory')
 THEN RAISE EXCEPTION 'CBA_STOCK_PLAN_UNSORTED_OR_ACQUIRED_LOCK'; END IF;
 IF (SELECT array_agg(p.lock_key ORDER BY p.ordinality)
     FROM pg_temp.cba_stock_period_plan(f.tenant_id,f.site_id,ARRAY[rows[2],rows[1]]) WITH ORDINALITY p)
    IS DISTINCT FROM keys
 THEN RAISE EXCEPTION 'CBA_STOCK_PLAN_CHANGED_WITH_ROW_ORDER'; END IF;
 BEGIN
  PERFORM pg_temp.cba_stock_period_plan(f.tenant_id,f.site_id,ARRAY[
   ROW(f.tenant_id,f.site_id,'2024-01-10T10:00:00Z'::timestamptz,-1,NULL,NULL)::pg_temp.inventory_stock_movements]);
 EXCEPTION WHEN insufficient_privilege THEN missing_rejected:=true;
 END;
 IF NOT missing_rejected THEN RAISE EXCEPTION 'CBA_STOCK_PLAN_ACCEPTED_MISSING_ORIGIN'; END IF;
 INSERT INTO pg_temp.inventory_stock_movements SELECT * FROM unnest(rows);
 IF (SELECT count(*) FROM pg_locks WHERE pid=pg_backend_pid() AND locktype='advisory' AND granted)<>cardinality(keys)
    OR EXISTS(SELECT 1 FROM unnest(keys) AS p(k) WHERE NOT EXISTS(
      SELECT 1 FROM pg_locks l WHERE l.pid=pg_backend_pid() AND l.locktype='advisory' AND l.granted AND l.objsubid=1
       AND l.classid::bigint=((p.k>>32)&4294967295) AND l.objid::bigint=(p.k&4294967295)))
 THEN RAISE EXCEPTION 'CBA_STOCK_PLAN_INSTALLED_TRIGGER_KEYS_DIFFER'; END IF;
 RAISE NOTICE 'PR359_CBA_STOCK_PERIOD_UNION_PASS sorted_scopes=3 historical_refs=true installed_keys_match=true global_order_approved=false';
END $stock_proof$;
ROLLBACK TO SAVEPOINT stock_scope_observation;
RELEASE SAVEPOINT stock_scope_observation;
-- Union the full transaction before any write. These rows are internal
-- source metadata, not client payloads; settlement dates stay separate.
CREATE TYPE pg_temp.cba_financial_source AS (
 source_kind text, posted_at timestamptz, payroll_period text, return_date date
);
CREATE FUNCTION pg_temp.cba_financial_period_union(
 p_tenant bigint,p_site bigint,p_authorized_sites bigint[],
 p_sources pg_temp.cba_financial_source[],p_stock pg_temp.inventory_stock_movements[]
) RETURNS TABLE(period text,lock_key bigint) LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path=pg_catalog,public,pg_temp AS $combined_plan$
BEGIN
 IF cardinality(p_sources) IS NULL OR cardinality(p_sources) NOT BETWEEN 1 AND 128
    OR cardinality(p_stock) IS NULL OR cardinality(p_stock) NOT BETWEEN 1 AND 128 THEN
  RAISE EXCEPTION 'CBA_COMBINED_PLAN_INVALID_BATCH' USING ERRCODE='22023';
 END IF;
 RETURN QUERY
 SELECT DISTINCT scopes.month,scopes.key FROM (
  SELECT j.value->>'period' AS month,(j.value->>'key')::bigint AS key
  FROM unnest(p_sources) AS s
  CROSS JOIN LATERAL jsonb_array_elements(pg_temp.cba_calendar_plan(
   p_tenant,p_site,p_authorized_sites,s.source_kind,s.posted_at,s.payroll_period,s.return_date)->'accrualScopes') AS j(value)
  UNION ALL
  SELECT k.period,k.lock_key
  FROM pg_temp.cba_stock_period_plan(p_tenant,p_site,p_stock) k
 ) scopes ORDER BY scopes.month,scopes.key;
END $combined_plan$;
-- Attach the exact restored guard functions to disposable source rows.
-- This compares key sets only; it does not change production writers.
CREATE TEMP TABLE expenses(tenant_id bigint,site_id bigint,occurred_at timestamptz);
CREATE TEMP TABLE payroll_runs(tenant_id bigint,site_id bigint,period text);
CREATE TRIGGER cba_d3_expense_scope_probe BEFORE INSERT ON pg_temp.expenses
 FOR EACH ROW EXECUTE FUNCTION public.powerhub_financial_accrual_guard_source_write();
CREATE TRIGGER cba_d4_payroll_scope_probe BEFORE INSERT ON pg_temp.payroll_runs
 FOR EACH ROW EXECUTE FUNCTION public.powerhub_financial_accrual_guard_d4_sources();
DO $combined_proof$
DECLARE
 f record; stock pg_temp.inventory_stock_movements[]; finance pg_temp.cba_financial_source[];
 origin_id bigint; origin_month text; actual text[]; expected text[]; keys bigint[]; expected_keys bigint[];
 reverse_periods text[]; reverse_keys bigint[]; locks_before bigint; denied boolean:=false;
BEGIN
 SELECT * INTO STRICT f FROM cba_calendar_plan_fixture;
 SELECT m.id,to_char((m.occurred_at AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM') INTO STRICT origin_id,origin_month
 FROM public.inventory_stock_movements m WHERE m.tenant_id=f.tenant_id AND m.site_id=f.site_id ORDER BY m.id LIMIT 1;
 SELECT count(*) INTO locks_before FROM pg_locks WHERE pid=pg_backend_pid() AND locktype='advisory';
 finance:=ARRAY[
  ROW('expense','2026-01-31 22:00:00+00'::timestamptz,NULL,NULL)::pg_temp.cba_financial_source,
  ROW('payroll','2026-01-31 22:00:00+00'::timestamptz,'2025-12',NULL)::pg_temp.cba_financial_source,
  ROW('supplier-return','2026-01-31 22:00:00+00'::timestamptz,NULL,'2024-02-01')::pg_temp.cba_financial_source
 ];
 stock:=ARRAY[
  ROW(f.tenant_id,f.site_id,'2026-02-04 10:00:00+00'::timestamptz,NULL,NULL,origin_id)::pg_temp.inventory_stock_movements,
  ROW(f.tenant_id,f.site_id,'2024-01-10 10:00:00+00'::timestamptz,origin_id,NULL,NULL)::pg_temp.inventory_stock_movements
 ];
 SELECT array_agg(DISTINCT m ORDER BY m) INTO expected FROM unnest(ARRAY['2024-01','2025-12','2026-02',origin_month]) AS x(m);
 SELECT array_agg(p.period ORDER BY p.ordinality),array_agg(p.lock_key ORDER BY p.ordinality) INTO actual,keys
 FROM pg_temp.cba_financial_period_union(f.tenant_id,f.site_id,ARRAY[f.site_id],finance,stock) WITH ORDINALITY p;
 SELECT array_agg(hashtextextended('powerhub:accrual-period:'||f.tenant_id||':'||f.site_id||':'||m,0)
                   ORDER BY ordinality) INTO expected_keys
 FROM unnest(expected) WITH ORDINALITY AS months(m,ordinality);
 SELECT array_agg(p.period ORDER BY p.ordinality),array_agg(p.lock_key ORDER BY p.ordinality)
 INTO reverse_periods,reverse_keys
 FROM pg_temp.cba_financial_period_union(
   f.tenant_id,f.site_id,ARRAY[f.site_id],ARRAY[finance[3],finance[2],finance[1]],ARRAY[stock[2],stock[1]]) WITH ORDINALITY p;
 IF actual IS DISTINCT FROM expected OR keys IS DISTINCT FROM expected_keys
    OR reverse_periods IS DISTINCT FROM expected OR reverse_keys IS DISTINCT FROM expected_keys
 THEN RAISE EXCEPTION 'CBA_COMBINED_PLAN_KEYS_NOT_CANONICAL'; END IF;
 BEGIN
  PERFORM * FROM pg_temp.cba_financial_period_union(f.tenant_id,f.site_id,ARRAY[f.site_id],finance,ARRAY[stock[1],
    ROW(f.tenant_id,f.site_id,'2024-01-10 10:00:00+00'::timestamptz,origin_id,NULL,-1)::pg_temp.inventory_stock_movements]);
 EXCEPTION WHEN insufficient_privilege THEN denied:=true;
 END;
 IF NOT denied OR locks_before<>0 OR (SELECT count(*) FROM pg_locks WHERE pid=pg_backend_pid() AND locktype='advisory')<>locks_before
 THEN RAISE EXCEPTION 'CBA_COMBINED_PLAN_PARTIAL_OR_ACQUIRED_LOCK'; END IF;
 RAISE NOTICE 'PR359_CBA_COMBINED_PERIOD_UNION_PASS order_independent=true historical_reference=true settlement_date_separate=true no_new_locks=true global_order_approved=false';
 INSERT INTO pg_temp.expenses VALUES(f.tenant_id,f.site_id,'2026-01-31 22:00:00+00'::timestamptz);
 INSERT INTO pg_temp.payroll_runs VALUES(f.tenant_id,f.site_id,'2025-12');
 INSERT INTO pg_temp.inventory_stock_movements SELECT * FROM unnest(stock);
 IF (SELECT count(*) FROM pg_locks WHERE pid=pg_backend_pid() AND locktype='advisory' AND granted)<>cardinality(keys)
    OR EXISTS(SELECT 1 FROM unnest(keys) AS p(k) WHERE NOT EXISTS(
      SELECT 1 FROM pg_locks l WHERE l.pid=pg_backend_pid() AND l.locktype='advisory' AND l.granted AND l.objsubid=1
       AND l.classid::bigint=((p.k>>32)&4294967295) AND l.objid::bigint=(p.k&4294967295)))
 THEN RAISE EXCEPTION 'CBA_COMBINED_PLAN_RESTORED_GUARD_KEYS_DIFFER'; END IF;
 RAISE NOTICE 'PR359_CBA_COMBINED_RESTORED_GUARD_KEYS_PASS expense=true payroll=true historical_stock=true exact_key_set=true temporary_only=true global_order_approved=false';

END $combined_proof$;
ROLLBACK;
SQL
  then
   cat "$work/combined-period-plan" >&2
   exit 1
  fi
  cat "$work/combined-period-plan" >&2
  grep -q 'NOTICE:  PR359_CBA_COMBINED_PERIOD_UNION_PASS order_independent=true historical_reference=true settlement_date_separate=true no_new_locks=true global_order_approved=false$' "$work/combined-period-plan"
  grep -q 'NOTICE:  PR359_CBA_COMBINED_RESTORED_GUARD_KEYS_PASS expense=true payroll=true historical_stock=true exact_key_set=true temporary_only=true global_order_approved=false$' "$work/combined-period-plan"
  restoredGuardPeriodKeysMatchCombinedPlan=true
  [[ "${stocktakeTransferBothStartOrders:-false}" == true ]]
  [[ "${receiptModesBothStockKeysBeforePeriod:-false}" == true ]]
  [[ "${immediateReceiptExpenseBothStartOrders:-false}" == true ]]
  [[ "${receiptModesTransferBothStartOrders:-false}" == true ]]
  [[ "${fuelStockBothStartOrders:-false}" == true ]]
  [[ "${fuelMaintenanceMonthBeforeGenerator:-false}" == true ]]
  [[ "${measuredFuelExactReplayAndClosedPeriodDenied:-false}" == true ]]
  [[ "${stockCorrectionBeforeHistoricalCloseAndExactReplay:-false}" == true ]]
  [[ "${historicalCloseWaitsOnCorrectionAndBothRollBack:-false}" == true ]]
  [[ "${accountBeforeSiteLinkAndRollback:-false}" == true ]]
  [[ "${payrollRunBeforeAllocationAndCash:-false}" == true ]]
  [[ "${interSiteGlAccountOrderAndReplay:-false}" == true ]]
  [[ "${interSiteTransferAndGlBothStartOrders:-false}" == true ]]
  [[ "${interSiteGlExpenseBothStartOrders:-false}" == true ]]
  [[ "${interSiteGlAgainstActualMonthClose:-false}" == true ]]
  [[ "${interSiteTransferCalendarBeforeSettlement:-false}" == true ]]
  [[ "${interSiteGlBothCloseKeysBeforeGlSites:-false}" == true ]]
  [[ "${currentCloseWaitsOnInterSiteTransferThenRejects:-false}" == true ]]
  [[ "${d6_account_independent_cases:-0}" == 2 ]]
  [[ "${payrollAccountBeforeHistoricalCalendar:-false}" == true ]]
  [[ "${supplierRefundAccountBeforeCalendar:-false}" == true ]]
  [[ "${expenseAccountBeforeCalendar:-false}" == true ]]
  witness_json="$(printf '"%s",' "${observed_lock_witnesses[@]}")"
  witness_json="${witness_json%,}"
  warehouse_fk_json="$(IFS=,; echo "${warehouse_fk_edges[*]}")"
  [[ "$warehouse_fk_json" == '"fk","destination_fk","item_fk"' ]]
  printf '{"format":"powerhub-cba-local-collector-race-v17","revision":"%s","scope":"independent disposable restore only","closeWaitObservedInAllCases":true,"committedReceipt":{"payments":1,"closingCash":17},"rolledBackReceipt":{"payments":0,"closingCash":5},"discountedReceipt":{"payments":1,"closingCash":17,"appliedDiscount":2,"invoiceBalance":0},"openingCash":5,"notificationsQueued":0,"d6AccountIndependenceCases":%s,"orderedLockWitnesses":[%s],"warehouseForeignKeyObservedEdges":[%s],"stockParentsHeldAtDelta":{"source":"%s","destination":"%s","item":"%s"},"scopedLockChecks":{"expenseAccountBeforeCalendar":true,"supplierRefundAccountBeforeCalendar":true,"payrollAccountBeforeHistoricalCalendar":true,"discountedInvoiceIndependentOfRawKey":true,"readingStaleApprovalRejected":true,"subscriberStaleEditRejected":true,"accountRollbackAndExactReplay":true,"accountBeforeSiteLinkAndRollback":%s,"payrollRunBeforeAllocationAndCash":%s,"transferLowerRowFirstAndExactReplay":true,"interSiteSettlementLowerScopeFirstAndExactReplay":true,"interSiteGlAccountOrderAndReplay":true,"interSiteTransferAndGlBothStartOrders":true,"interSiteGlExpenseBothStartOrders":true,"interSiteGlAgainstActualMonthClose":true,"interSiteTransferCalendarBeforeSettlement":true,"interSiteGlBothCloseKeysBeforeGlSites":true,"currentCloseWaitsOnInterSiteTransferThenRejects":true,"stocktakeTransferBothStartOrders":true,"receiptModesBothStockKeysBeforePeriod":true,"immediateReceiptExpenseBothStartOrders":true,"receiptModesTransferBothStartOrders":true,"fuelStockBothStartOrders":true,"fuelMaintenanceMonthBeforeGenerator":true,"measuredFuelExactReplayAndClosedPeriodDenied":true,"restoredGuardPeriodKeysMatchCombinedPlan":%s,"stockCorrectionBeforeHistoricalCloseAndExactReplay":%s,"historicalCloseWaitsOnCorrectionAndBothRollBack":%s},"globalLockOrderApproved":false,"releaseAuthorized":false}\n' "$revision" "$d6_account_independent_cases" "$witness_json" "$warehouse_fk_json" "$held_source" "$held_destination" "$held_item" "$accountBeforeSiteLinkAndRollback" "$payrollRunBeforeAllocationAndCash" "$restoredGuardPeriodKeysMatchCombinedPlan" "$stockCorrectionBeforeHistoricalCloseAndExactReplay" "$historicalCloseWaitsOnCorrectionAndBothRollBack"
)
