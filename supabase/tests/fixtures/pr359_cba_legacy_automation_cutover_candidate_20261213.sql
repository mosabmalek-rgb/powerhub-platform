-- Disposable clean-baseline candidate only. Do not run on a hosted project.
-- Keep historical RPC identities and metadata; retire their executable entry
-- points after the clean-start boundary. This is not a live producer drain.
BEGIN;
DO $cutover$
DECLARE signature text; fn regprocedure; prior_meta jsonb; next_meta jsonb;
 old_body text; old_def text; blocked_body text := $body$
BEGIN
 RAISE EXCEPTION 'AUTOMATION_LEGACY_PRODUCER_RETIRED' USING ERRCODE='55000';
END;
$body$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable legacy cutover only'; END IF;
 IF EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs WHERE status='processing')
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PRODUCER_DRAIN_REQUIRED'; END IF;
 -- Clean-start cutover cannot silently carry historical automatic messages.
 -- Preserve them for explicit disposition rather than deleting, replaying,
 -- or treating old operation keys as proof of V2 identity.
 IF EXISTS(SELECT 1 FROM public.notification_messages m
  WHERE m.automation_id IS NOT NULL AND m.event_type IS DISTINCT FROM 'invoice_issued')
 THEN RAISE EXCEPTION 'CB_A_LEGACY_MESSAGE_DISPOSITION_REQUIRED'; END IF;
 FOREACH signature IN ARRAY ARRAY[
 'public.powerhub_claim_unified_automation_run(bigint,bigint,bigint,text)',
 'public.powerhub_touch_unified_automation_run(bigint,bigint,text)',
 'public.powerhub_finish_unified_automation_run(bigint,bigint,text,text,integer,integer,integer,integer,text)'
 ] LOOP
  fn:=to_regprocedure(signature);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_LEGACY_PRODUCER_MISSING: %',signature; END IF;
  SELECT to_jsonb(p)-'prosrc',p.prosrc,pg_get_functiondef(p.oid)
   INTO STRICT prior_meta,old_body,old_def FROM pg_proc p WHERE p.oid=fn;
  IF (SELECT l.lanname FROM pg_proc p JOIN pg_language l ON l.oid=p.prolang WHERE p.oid=fn)<>'plpgsql'
     OR NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE')
     OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
      WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
     OR old_body IS NULL OR length(old_body)=0
     OR (length(old_def)-length(replace(old_def,old_body,'')))/length(old_body)<>1
  THEN RAISE EXCEPTION 'CB_A_LEGACY_PRODUCER_METADATA_OR_BODY_DRIFT: %',signature; END IF;
  EXECUTE replace(old_def,old_body,blocked_body);
  SELECT to_jsonb(p)-'prosrc' INTO STRICT next_meta FROM pg_proc p WHERE p.oid=fn AND p.prosrc=blocked_body;
  IF next_meta IS DISTINCT FROM prior_meta
  THEN RAISE EXCEPTION 'CB_A_LEGACY_PRODUCER_METADATA_CHANGED: %',signature; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_LEGACY_AUTOMATION_RPC_FENCE_INSTALLED contracts=3; disposable clean baseline only';
END $cutover$;
COMMIT;
