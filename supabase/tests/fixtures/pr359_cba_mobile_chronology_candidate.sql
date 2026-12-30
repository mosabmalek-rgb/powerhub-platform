-- Exact disposable-only repair. No wider historical upload or approval policy.
DO $chronology_patch$
DECLARE
 fn constant oid:='public.powerhub_mobile_create_field_reading(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,text,double precision,double precision)'::regprocedure::oid;
 body text; ddl text; target text; expected text; metadata jsonb;
 anchor constant text:=$a$  -- Keep mobile's established same-day behavior; the shared cycle trigger
$a$;
 guard constant text:=$g$  -- A late field row cannot derive consumption from a newer approved reading.
  -- The subscriber lock is already held; approval's cycle trigger uses the
  -- same row lock. Read committed is required for a fresh post-lock snapshot.
  IF current_setting('transaction_isolation') IS DISTINCT FROM 'read committed' THEN
    RAISE EXCEPTION 'MOBILE_READING_CHRONOLOGY_ISOLATION_REQUIRED' USING ERRCODE='25001';
  END IF;
  IF EXISTS (SELECT 1 FROM public.meter_readings r
    WHERE r.tenant_id=p_tenant_id AND r.subscriber_id=p_subscriber_id
      AND r.status='approved' AND r.reading_at>p_reading_at)
  THEN RAISE EXCEPTION 'MOBILE_READING_OUT_OF_ORDER' USING ERRCODE='P0001'; END IF;

$g$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres' OR session_user<>'postgres'
 OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_DISPOSABLE_ONLY'; END IF;
 SELECT p.prosrc,pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc'
 INTO STRICT body,ddl,metadata FROM pg_proc p WHERE p.oid=fn AND p.proowner='postgres'::regrole;
 IF encode(sha256(convert_to(body,'UTF8')),'hex')<>'8d1e89f33ad5ae32980e82eb37fb5be99e661582b10ef94d0fd5823e76462804'
 OR cardinality(string_to_array(body,anchor))<>2 OR strpos(body,'for update;')=0 OR strpos(body,'for update;')>=strpos(body,anchor)
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_SOURCE_DRIFT'; END IF;
 target:=replace(body,anchor,guard||anchor);
 IF encode(sha256(convert_to(target,'UTF8')),'hex')<>'6099017262e541a609292fe9497eeac93bc8bc7435a8a40a9850d8f0486fed6f'
 OR cardinality(string_to_array(ddl,body))<>2 THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_TARGET_DRIFT'; END IF;
 expected:=replace(ddl,body,target); EXECUTE expected;
 IF NOT EXISTS(SELECT FROM pg_proc p WHERE p.oid=fn AND p.prosrc=target AND (to_jsonb(p)-'prosrc')=metadata)
 OR pg_get_functiondef(fn) IS DISTINCT FROM expected THEN RAISE EXCEPTION 'CB_A_CHRONOLOGY_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_MOBILE_CHRONOLOGY_CANDIDATE_APPLIED exact_source=true metadata_unchanged=true disposable_only=true';
END $chronology_patch$;
