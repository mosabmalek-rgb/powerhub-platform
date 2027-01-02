-- Catalog-only parity probe. It does not invoke writers, recommend a rank,
-- or authorize installation. Reuse exactly this query on all three targets.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='2s';
SET LOCAL statement_timeout='15s';
WITH cohort(name) AS (
 VALUES ('expenses'),('payroll_runs'),('payroll_items'),('supplier_purchase_returns'),
 ('supplier_purchases'),('supplier_purchase_receipts'),('inventory_stock_movements'),
 ('inventory_stocktakes'),('inventory_stock_transfers'),('generator_fuel_events'),
 ('account_transactions'),('company_accounts'),('financial_gl_entries'),('financial_gl_lines')
), routines(name) AS (
 VALUES ('powerhub_pay_payroll'),('powerhub_approve_payroll'),
 ('powerhub_inventory_receive_purchase'),('powerhub_inventory_purchase_auto_receive'),
 ('powerhub_inventory_post_stocktake'),('powerhub_inventory_record_fuel_fill'),
 ('powerhub_financial_accrual_guard_source_write'),('powerhub_financial_accrual_guard_d4_sources'),
 ('powerhub_guard_locked_financial_settlement'),('powerhub_inventory_correct_stock_movement')
), relations AS (
 SELECT name,to_regclass(format('%I.%I','public',name)) AS oid FROM cohort
), cohort_fk AS (
 SELECT c.* FROM pg_constraint c WHERE c.contype='f' AND (
   c.conrelid IN (SELECT oid FROM relations) OR c.confrelid IN (SELECT oid FROM relations))
), adjacent AS (
 SELECT DISTINCT endpoint.oid
 FROM cohort_fk c CROSS JOIN LATERAL (VALUES(c.conrelid),(c.confrelid)) endpoint(oid)
 WHERE NOT EXISTS (SELECT 1 FROM relations r WHERE r.oid=endpoint.oid)
), facts(kind,identity,detail) AS (
 SELECT 'relation',name,jsonb_build_object('present',oid IS NOT NULL) FROM relations
 UNION ALL
 SELECT 'routine',r.name||'('||pg_get_function_identity_arguments(p.oid)||')',
  jsonb_build_object('digest',encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex'))
 FROM routines r JOIN pg_proc p ON p.proname=r.name AND p.pronamespace='public'::regnamespace
 WHERE p.prokind='f'
 UNION ALL
 SELECT 'missing_routine',r.name,'{}'::jsonb FROM routines r
 WHERE NOT EXISTS(SELECT 1 FROM pg_proc p WHERE p.pronamespace='public'::regnamespace AND p.proname=r.name AND p.prokind='f')
 UNION ALL
 SELECT 'trigger',r.name||'.'||t.tgname,
  jsonb_build_object('enabled',t.tgenabled,'definition',pg_get_triggerdef(t.oid,false),
   'handlerDigest',encode(sha256(convert_to(pg_get_functiondef(t.tgfoid),'UTF8')),'hex'))
 FROM relations r JOIN pg_trigger t ON t.tgrelid=r.oid WHERE NOT t.tgisinternal
 UNION ALL
 SELECT 'trigger_detail',r.name||'.'||t.tgname,
  jsonb_build_array(t.tgfoid::regprocedure::text,t.tgenabled::text,t.tgtype,
   encode(sha256(convert_to(pg_get_triggerdef(t.oid,false),'UTF8')),'hex'),
   encode(sha256(convert_to(pg_get_functiondef(t.tgfoid),'UTF8')),'hex'))
 FROM relations r JOIN pg_trigger t ON t.tgrelid=r.oid WHERE NOT t.tgisinternal
 UNION ALL
 SELECT CASE WHEN c.conrelid IN (SELECT oid FROM relations) THEN 'foreign_key'
             ELSE 'incoming_external_foreign_key' END,
  c.conrelid::regclass::text||'.'||c.conname,
  jsonb_build_object('parent',c.confrelid::regclass::text,'definition',pg_get_constraintdef(c.oid,false),
   'validated',c.convalidated,'implementation',
   (SELECT jsonb_agg(x.edge ORDER BY x.edge::text COLLATE "C") FROM (
      SELECT jsonb_build_array(t.tgrelid::regclass::text,t.tgfoid::regprocedure::text,
        t.tgtype,t.tgenabled,t.tgdeferrable,t.tginitdeferred) AS edge
      FROM pg_trigger t WHERE t.tgconstraint=c.oid AND t.tgisinternal
    ) x))
 FROM cohort_fk c
 UNION ALL
 SELECT 'adjacent_relation_triggers',a.oid::regclass::text,
   coalesce((SELECT jsonb_agg(jsonb_build_array(t.tgname,t.tgfoid::regprocedure::text,
      t.tgenabled::text,t.tgtype,
      encode(sha256(convert_to(pg_get_triggerdef(t.oid,false),'UTF8')),'hex'),
      encode(sha256(convert_to(pg_get_functiondef(t.tgfoid),'UTF8')),'hex'))
     ORDER BY t.tgname COLLATE "C") FROM pg_trigger t
     WHERE t.tgrelid=a.oid AND NOT t.tgisinternal),'[]'::jsonb)
 FROM adjacent a
), report AS (
 SELECT kind,identity,detail FROM facts
 UNION ALL SELECT 'routine_detail',identity,detail FROM facts WHERE kind='routine'
 UNION ALL
 SELECT CASE WHEN f.kind='foreign_key' THEN 'local_fk_detail' ELSE 'incoming_fk_detail' END,f.identity,
   jsonb_build_array(f.detail->>'parent',c.confupdtype::text,c.confdeltype::text,
      c.condeferrable,c.condeferred,c.convalidated,
      encode(sha256(convert_to(f.detail::text,'UTF8')),'hex'))
 FROM facts f JOIN pg_constraint c
   ON f.identity=c.conrelid::regclass::text||'.'||c.conname AND c.contype='f'
 WHERE f.kind IN ('foreign_key','incoming_external_foreign_key')
)
SELECT kind,count(*) AS objects,
 encode(sha256(convert_to(jsonb_agg(jsonb_build_array(identity,detail)
   ORDER BY identity COLLATE "C",detail::text COLLATE "C")::text,'UTF8')),'hex') AS digest,
 CASE WHEN kind='routine_detail' THEN
   jsonb_agg(jsonb_build_array(identity,detail->>'digest') ORDER BY identity COLLATE "C")
 WHEN kind IN ('incoming_fk_detail','local_fk_detail','trigger_detail','adjacent_relation_triggers') THEN
   jsonb_agg(jsonb_build_array(identity,detail) ORDER BY identity COLLATE "C")
 ELSE jsonb_agg(identity ORDER BY identity COLLATE "C") FILTER (
   WHERE kind='missing_routine' OR (kind='relation' AND detail->>'present'='false')) END AS detail
FROM report GROUP BY kind ORDER BY kind;
ROLLBACK;
