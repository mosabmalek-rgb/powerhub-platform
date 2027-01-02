-- Exact disposable-only mobile approval guard. Preserve the trigger and ACL.
DO $mobile_approval_patch$
DECLARE
 fn constant oid:='public.powerhub_enforce_single_reading_per_cycle()'::regprocedure::oid;
 body text;ddl text;target text;expected text;metadata jsonb;before_trigger jsonb;
 declaration constant text:=E'  v_conflicting_reading_id bigint;\n';
 extra_declaration constant text:=E'  v_mobile_audit_count bigint;\n  v_mobile_audit_matches boolean;\n  v_previous_value numeric;\n';
 anchor constant text:=E'\n  return new;\nend;\n';
 guard constant text:=$guard$
  -- Mobile pending rows retain the basis captured at creation/edit. Approval
  -- must not bless stale consumption after a different cycle was approved.
  -- The subscriber row lock above serializes approvals and field insertion.
  IF TG_OP = 'UPDATE' AND old.status = 'pending_review' AND new.status = 'approved' THEN
    SELECT count(*), coalesce(bool_and(a.user_id = old.entered_by_user_id
      AND a.after_data->>'clientOperationId' = old.client_operation_id), false)
    INTO v_mobile_audit_count, v_mobile_audit_matches
    FROM public.audit_logs a
    WHERE a.tenant_id = old.tenant_id AND a.entity_type = 'meter_reading'
      AND a.entity_id = old.id::text AND a.action = 'mobile_create';
    IF v_mobile_audit_count > 0 THEN
      IF current_setting('transaction_isolation') IS DISTINCT FROM 'read committed' THEN
        RAISE EXCEPTION 'MOBILE_READING_CHRONOLOGY_ISOLATION_REQUIRED' USING ERRCODE='25001';
      END IF;
      IF v_mobile_audit_count <> 1 OR v_mobile_audit_matches IS DISTINCT FROM true
        OR new.tenant_id IS DISTINCT FROM old.tenant_id OR new.subscriber_id IS DISTINCT FROM old.subscriber_id
        OR new.client_operation_id IS DISTINCT FROM old.client_operation_id
        OR new.entered_by_user_id IS DISTINCT FROM old.entered_by_user_id
      THEN RAISE EXCEPTION 'MOBILE_READING_PROVENANCE_UNVERIFIED' USING ERRCODE='P0001'; END IF;
      IF EXISTS (SELECT 1 FROM public.meter_readings r
        WHERE r.tenant_id = new.tenant_id AND r.subscriber_id = new.subscriber_id
          AND r.id IS DISTINCT FROM new.id AND r.status = 'approved' AND r.reading_at > new.reading_at)
      THEN RAISE EXCEPTION 'MOBILE_READING_OUT_OF_ORDER' USING ERRCODE='P0001'; END IF;
      SELECT r.reading_value INTO v_previous_value
      FROM public.meter_readings r
      WHERE r.tenant_id = new.tenant_id AND r.subscriber_id = new.subscriber_id
        AND r.id IS DISTINCT FROM new.id AND r.status = 'approved'
      ORDER BY r.reading_at DESC, r.id DESC LIMIT 1;
      IF new.previous_reading_value IS DISTINCT FROM nullif(coalesce(v_previous_value,0),0)
      THEN RAISE EXCEPTION 'MOBILE_READING_STALE_BASELINE' USING ERRCODE='P0001'; END IF;
    END IF;
  END IF;
$guard$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres' OR session_user<>'postgres'
 OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery() OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle' OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 THEN RAISE EXCEPTION 'CB_A_MOBILE_APPROVAL_CHRONOLOGY_DISPOSABLE_ONLY';END IF;
 SELECT p.prosrc,pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc' INTO STRICT body,ddl,metadata FROM pg_proc p WHERE p.oid=fn AND p.prosecdef AND p.proowner='postgres'::regrole;
 SELECT to_jsonb(t) INTO STRICT before_trigger FROM pg_trigger t WHERE t.tgfoid=fn AND t.tgrelid='public.meter_readings'::regclass AND t.tgname='powerhub_enforce_single_reading_per_cycle' AND t.tgenabled='O' AND NOT t.tgisinternal;
 IF encode(sha256(convert_to(body,'UTF8')),'hex')<>'01265c5346308f9e55640e1f916db1bab773539159832a5160c40c54c613b69c'
 OR cardinality(string_to_array(body,declaration))<>2 OR cardinality(string_to_array(body,anchor))<>2
 OR strpos(body,'for update;')=0 OR strpos(body,'for update;')>=strpos(body,anchor)
 OR NOT has_function_privilege('service_role',fn,'EXECUTE') OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR (SELECT count(*) FROM pg_trigger WHERE tgfoid=fn)<>1 THEN RAISE EXCEPTION 'CB_A_MOBILE_APPROVAL_CHRONOLOGY_SOURCE_DRIFT';END IF;
 target:=replace(replace(body,declaration,declaration||extra_declaration),anchor,guard||anchor);
 IF encode(sha256(convert_to(target,'UTF8')),'hex')<>'42ed6a36712c0c64c2b0d876a69390b50acd138763211ee0c33dca09e3b2f3b4' OR cardinality(string_to_array(ddl,body))<>2 THEN RAISE EXCEPTION 'CB_A_MOBILE_APPROVAL_CHRONOLOGY_TARGET_DRIFT';END IF;
 expected:=replace(ddl,body,target);EXECUTE expected;
 IF NOT EXISTS(SELECT FROM pg_proc p WHERE p.oid=fn AND p.prosrc=target AND (to_jsonb(p)-'prosrc')=metadata) OR pg_get_functiondef(fn) IS DISTINCT FROM expected OR (SELECT to_jsonb(t) FROM pg_trigger t WHERE t.tgfoid=fn) IS DISTINCT FROM before_trigger THEN RAISE EXCEPTION 'CB_A_MOBILE_APPROVAL_CHRONOLOGY_METADATA_DRIFT';END IF;
 RAISE NOTICE 'PR359_CBA_MOBILE_APPROVAL_CHRONOLOGY_CANDIDATE_APPLIED exact_source=true unchanged_trigger_metadata=true disposable_only=true';
END $mobile_approval_patch$;
