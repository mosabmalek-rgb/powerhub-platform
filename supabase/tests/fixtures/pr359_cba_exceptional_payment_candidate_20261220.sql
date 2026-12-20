-- Candidate only: the payment path already serializes on its scoped row.
-- Do not change invoice/expense lock order or bypass settlement checks.
BEGIN;
DO $exceptional$
DECLARE
  edit oid:=to_regprocedure('public.powerhub_exceptional_locked_edit(bigint,bigint,bigint,text,bigint,text,text,text,timestamptz,text)');
  old_lock constant text:='  perform pg_advisory_xact_lock(p_entity_id);';
  old_update constant text:='update public.payments set reference_no=p_reference_no, updated_at=now() where id=p_entity_id';
  scoped_row constant text:='from public.payments p where p.id=p_entity_id and p.tenant_id=p_tenant_id and p.site_id=p_site_id for update;';
  source text; patched text; metadata jsonb;
BEGIN
  IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
     OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
  THEN RAISE EXCEPTION 'CB_A_EXCEPTIONAL_PAYMENT_DISPOSABLE_ONLY'; END IF;
  SELECT pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc' INTO STRICT source,metadata
  FROM pg_catalog.pg_proc p WHERE p.oid=edit;
  IF (length(source)-length(replace(source,old_lock,'')))/length(old_lock)<>1
     OR (length(source)-length(replace(source,old_update,'')))/length(old_update)<>1
     OR strpos(source,scoped_row)<=strpos(source,old_lock)
     OR strpos(source,'EXCEPTIONAL_EDIT_NOT_LOCKED')<=strpos(source,scoped_row)
     OR strpos(source,old_update)<=strpos(source,'EXCEPTIONAL_EDIT_NOT_LOCKED')
     OR EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.payments'::regclass AND attname='updated_at' AND NOT attisdropped)
     OR NOT EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.payments'::regclass AND attname='reference_no' AND NOT attisdropped)
  THEN RAISE EXCEPTION 'CB_A_EXCEPTIONAL_PAYMENT_SOURCE_DRIFT'; END IF;
  patched:=replace(replace(source,old_lock,
    '  if p_entity_type is distinct from ''payment'' then'||chr(10)||'    perform pg_advisory_xact_lock(p_entity_id);'||chr(10)||'  end if;'),
    old_update,'update public.payments set reference_no=p_reference_no where id=p_entity_id and tenant_id=p_tenant_id and site_id=p_site_id');
  EXECUTE patched;
  IF pg_get_functiondef(edit) IS DISTINCT FROM patched OR
     (SELECT to_jsonb(p)-'prosrc' FROM pg_proc p WHERE p.oid=edit) IS DISTINCT FROM metadata
  THEN RAISE EXCEPTION 'CB_A_EXCEPTIONAL_PAYMENT_METADATA_DRIFT'; END IF;
  RAISE NOTICE 'PR359_CBA_EXCEPTIONAL_PAYMENT_CANDIDATE_PASS other_entity_lock_paths_unchanged=true routine_metadata_unchanged=true';
END $exceptional$;
COMMIT;
