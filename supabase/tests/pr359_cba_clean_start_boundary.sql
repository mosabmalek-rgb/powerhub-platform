-- Read-only clean-start boundary for the disposable historical candidate.
-- No deletion, historical backfill, deployment or authorization.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
-- This does not bypass row security: a query that would be filtered errors.
SET LOCAL row_security=off;
SELECT set_config('powerhub.cba_expected_correction_tables', :'cba_expected_correction_tables', true);
DO $clean_start$
DECLARE relation_name text; installed_count integer:=0; populated boolean;
 managed_relation regclass; seed_relation record; seed_count bigint; seed_inventory jsonb:='[]'::jsonb;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN
  RAISE EXCEPTION 'disposable clean-start boundary only';
 END IF;
 IF current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' THEN
  RAISE EXCEPTION 'CB_A_CLEAN_START_CRON_LAUNCHER_NOT_DISABLED';
 END IF;
 -- Managed tables are intentionally outside the application-schema row census.
 -- A launch copy must not carry trial sessions/tokens, identity providers or files.
 -- The synthetic local seed may create an Auth account but no login/identity rows.
 FOREACH relation_name IN ARRAY ARRAY['auth.sessions','auth.refresh_tokens','auth.identities','storage.objects'] LOOP
  managed_relation:=to_regclass(relation_name);
  IF managed_relation IS NULL OR NOT has_table_privilege(managed_relation,'SELECT')
    OR row_security_active(managed_relation)
  THEN RAISE EXCEPTION 'CB_A_CLEAN_START_MANAGED_STATE_UNVERIFIED: %',relation_name; END IF;
  EXECUTE format('SELECT EXISTS(SELECT 1 FROM %s)',managed_relation) INTO populated;
  IF populated THEN RAISE EXCEPTION 'CB_A_CLEAN_START_MANAGED_ROWS_PRESENT: %',relation_name; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_CLEAN_START_MANAGED_STATE_EMPTY_PASS; sessions=0; refresh_tokens=0; identities=0; objects=0; disposable_only=true';
 IF EXISTS(SELECT 1 FROM public.subscribers)
 OR EXISTS(SELECT 1 FROM public.meter_readings)
 OR EXISTS(SELECT 1 FROM public.invoices)
 OR EXISTS(SELECT 1 FROM public.payments)
 OR EXISTS(SELECT 1 FROM public.account_transactions)
 OR EXISTS(SELECT 1 FROM public.offline_sync_operations)
 OR EXISTS(SELECT 1 FROM public.notification_messages)
 OR EXISTS(SELECT 1 FROM public.messaging_schedule_runs)
 OR EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs)
 OR EXISTS(SELECT 1 FROM public.tenant_messaging_configurations)
 OR EXISTS(SELECT 1 FROM public.powerhub_message_automations)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_events_v2)
 OR EXISTS(SELECT 1 FROM public.powerhub_payment_completion_targets_v2)
 OR EXISTS(SELECT 1 FROM public.invoice_lines)
 OR EXISTS(SELECT 1 FROM public.invoice_share_links)
 OR EXISTS(SELECT 1 FROM public.payment_documentation_requests)
 OR EXISTS(SELECT 1 FROM public.subscriber_balance_ledger)
 OR EXISTS(SELECT 1 FROM public.company_account_movement_operations)
 OR EXISTS(SELECT 1 FROM public.financial_supplier_payment_corrections)
 OR EXISTS(SELECT 1 FROM public.supplier_payments)
 OR EXISTS(SELECT 1 FROM public.supplier_payment_allocations)
 OR EXISTS(SELECT 1 FROM public.powerhub_message_campaigns)
 OR EXISTS(SELECT 1 FROM public.powerhub_message_campaign_recipients)
 OR EXISTS(SELECT 1 FROM public.powerhub_user_notifications)
 OR EXISTS(SELECT 1 FROM public.mobile_subscriber_change_log)
 OR EXISTS(SELECT 1 FROM public.inventory_stock_movements)
 OR EXISTS(SELECT 1 FROM public.inventory_stock_transfers)
 OR EXISTS(SELECT 1 FROM public.inventory_stocktake_lines)
 OR EXISTS(SELECT 1 FROM public.inventory_stocktakes)
 OR EXISTS(SELECT 1 FROM public.powerhub_inventory_stocktake_count_operations)
 OR EXISTS(SELECT 1 FROM public.generator_fuel_events)
 OR EXISTS(SELECT 1 FROM public.generator_fuel_readings)
 OR EXISTS(SELECT 1 FROM public.generator_maintenance_audit_events)
 OR EXISTS(SELECT 1 FROM public.generator_maintenance_work_orders)
 OR EXISTS(SELECT 1 FROM public.generator_maintenance_work_order_parts)
 OR EXISTS(SELECT 1 FROM public.payroll_runs)
 OR EXISTS(SELECT 1 FROM public.payroll_items)
 OR EXISTS(SELECT 1 FROM public.employee_adjustment_repayments)
 OR EXISTS(SELECT 1 FROM public.employee_adjustments)
 OR EXISTS(SELECT 1 FROM public.employee_attendance)
 OR EXISTS(SELECT 1 FROM public.financial_gl_entries)
 OR EXISTS(SELECT 1 FROM public.financial_gl_lines)
 OR EXISTS(SELECT 1 FROM public.financial_gl_opening_batches)
 OR EXISTS(SELECT 1 FROM public.financial_gl_opening_lines)
 OR EXISTS(SELECT 1 FROM public.financial_gl_opening_evidence)
 OR EXISTS(SELECT 1 FROM public.financial_gl_opening_document_custody)
 OR EXISTS(SELECT 1 FROM public.financial_accrual_journals)
 OR EXISTS(SELECT 1 FROM public.financial_settlements)
 OR EXISTS(SELECT 1 FROM public.supplier_ledger_entries)
 OR EXISTS(SELECT 1 FROM public.powerhub_offline_number_claims)
 OR EXISTS(SELECT 1 FROM public.powerhub_offline_number_grants)
 OR EXISTS(SELECT 1 FROM public.powerhub_quota_alerts)
 THEN RAISE EXCEPTION 'CB_A_CLEAN_START_BUSINESS_OR_QUEUE_ROWS_PRESENT'; END IF;
 -- The active SMS queue is notification_messages (required above).
 -- Some historical inventories include this separate archived relation.
 -- Report absence explicitly; if installed, require zero rows as well.
 IF to_regclass('public.sms_dispatch_queue') IS NULL THEN
  RAISE NOTICE 'PR359_CBA_LEGACY_SMS_DISPATCH_BOUNDARY_PASS; archive=absent';
 ELSE
  EXECUTE 'SELECT EXISTS(SELECT 1 FROM public.sms_dispatch_queue)' INTO populated;
  IF populated THEN RAISE EXCEPTION 'CB_A_CLEAN_START_LEGACY_SMS_DISPATCH_ROWS_PRESENT'; END IF;
  RAISE NOTICE 'PR359_CBA_LEGACY_SMS_DISPATCH_BOUNDARY_PASS; archive=installed_empty';
 END IF;
 IF to_regclass('powerhub_private.cba_offline_reading_device_fences') IS NOT NULL THEN
  EXECUTE 'SELECT EXISTS(SELECT 1 FROM powerhub_private.cba_offline_reading_device_fences)' INTO populated;
  IF populated THEN RAISE EXCEPTION 'CB_A_CLEAN_START_OFFLINE_FENCE_ROWS_PRESENT'; END IF;
 END IF;
 -- Before candidate installation none of the correction tables exist.
 -- After the rollback-only positive suite all five must exist and be empty.
 FOREACH relation_name IN ARRAY ARRAY[
  'financial_deposit_receipt_corrections_cba','financial_deposit_refund_recoveries_cba',
  'financial_deposit_application_corrections_cba','financial_deposit_application_lot_restorations_cba',
  'financial_deposit_application_executions_cba'
 ] LOOP
  IF to_regclass('public.'||relation_name) IS NOT NULL THEN
   installed_count:=installed_count+1;
   EXECUTE format('SELECT EXISTS(SELECT 1 FROM public.%I)',relation_name) INTO populated;
   IF populated THEN RAISE EXCEPTION 'CB_A_CLEAN_START_CORRECTION_ROWS_PRESENT: %',relation_name; END IF;
  END IF;
 END LOOP;
 IF installed_count IS DISTINCT FROM current_setting('powerhub.cba_expected_correction_tables')::integer THEN
  RAISE EXCEPTION 'CB_A_CLEAN_START_CORRECTION_SCHEMA_COUNT_MISMATCH: %',installed_count;
 END IF;
 RAISE NOTICE 'PR359_CBA_CLEAN_START_CORRECTION_BOUNDARY_PASS; installed and empty=%',installed_count;
 RAISE NOTICE 'PR359_CBA_CLEAN_START_DISPATCH_ISOLATION_PASS; cron_launcher=off; tenant_provider_configs=0; automations=0; hosted_egress_verified=false';
 RAISE NOTICE 'PR359_CBA_CLEAN_START_BOUNDARY_PASS; 52 empty required business, queue and dispatch configuration relations; disposable only';
 -- Before any candidate fixture, enumerate all actual populated application
 -- relations, not just the known package and feature seed projection.
 -- Only relation identities and counts are emitted. No data or identity copy.
 IF current_setting('powerhub.cba_expected_correction_tables')::integer=0 THEN
  FOR seed_relation IN
   SELECT n.nspname,c.relname FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
   WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p')
     AND NOT c.relispartition
   ORDER BY n.nspname,c.relname
  LOOP
   EXECUTE format('SELECT count(*) FROM %I.%I',seed_relation.nspname,seed_relation.relname) INTO seed_count;
   IF seed_count>0 THEN
    seed_inventory:=seed_inventory||jsonb_build_array(jsonb_build_object('schema',seed_relation.nspname,
      'table',seed_relation.relname,'rows',seed_count));
   END IF;
  END LOOP;
  RAISE NOTICE 'PR359_CBA_MIGRATION_SEED_POPULATED_RELATIONS %',seed_inventory;
  -- Fail closed if raw migration replay unexpectedly carries other data, or
  -- drops/duplicates rows in the exact baseline seed relation inventory.
  -- This compares identities and counts only, never row contents.
  IF seed_inventory IS DISTINCT FROM '[{"schema":"private","table":"chat_ai_settings","rows":1},{"schema":"private","table":"platform_capability_policies","rows":1},{"schema":"public","table":"chat_support_categories","rows":8},{"schema":"public","table":"chat_support_quick_replies","rows":5},{"schema":"public","table":"chat_support_settings","rows":1},{"schema":"public","table":"chat_support_sla_policies","rows":4},{"schema":"public","table":"chat_support_tags","rows":6},{"schema":"public","table":"feature_catalog","rows":17},{"schema":"public","table":"package_feature_policies","rows":100},{"schema":"public","table":"platform_settings","rows":4},{"schema":"public","table":"platform_sms_plans","rows":4}]'::jsonb THEN
   RAISE EXCEPTION 'CB_A_CLEAN_START_MIGRATION_SEED_INVENTORY_MISMATCH';
  END IF;
  -- Expose only names/types of remaining global settings, never their values,
  -- message contents or actor IDs. This binds the next disposition to actual keys.
  RAISE NOTICE 'PR359_CBA_PLATFORM_SETTING_KEY_INVENTORY %',
   (SELECT jsonb_agg(jsonb_build_object('key',setting_key,'valueType',jsonb_typeof(value))
    ORDER BY setting_key) FROM public.platform_settings);
 END IF;
END $clean_start$;
ROLLBACK;
