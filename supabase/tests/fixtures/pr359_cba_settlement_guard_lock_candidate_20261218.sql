-- Disposable composition only. This changes one advisory-lock namespace,
-- not the source-fingerprint lock, trigger timing, status checks, or ACLs.
BEGIN;
DO $guard_namespace$
DECLARE
  routine oid:=to_regprocedure('public.powerhub_guard_locked_financial_settlement()');
  original text;
  expected text;
  metadata_before jsonb;
  metadata_after jsonb;
  old_lock text:='PERFORM pg_advisory_xact_lock(NEW.site_id);';
  new_lock text:=$n$PERFORM pg_catalog.pg_advisory_xact_lock(
      ((NEW.site_id >> 32) - 2147483648)::integer,
      ((NEW.site_id & 4294967295) - 2147483648)::integer);$n$;
BEGIN
  IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
     OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
     OR pg_is_in_recovery() THEN
    RAISE EXCEPTION 'CB_A_SETTLEMENT_NAMESPACE_DISPOSABLE_ONLY';
  END IF;
  -- The restored application scan found the existing two-int first
  -- arguments to be tenant IDs or this one constant hash. Refuse to
  -- allocate the negative-first lane if that constant ever changes sign.
  IF pg_catalog.hashtext('powerhub:field_users')<0
     OR EXISTS (SELECT 1 FROM public.tenants WHERE id<=0)
     OR EXISTS (SELECT 1 FROM public.sites WHERE id<=0) THEN
    RAISE EXCEPTION 'CB_A_SETTLEMENT_NAMESPACE_KEY_DOMAIN_DRIFT';
  END IF;
  IF routine IS NULL OR (SELECT count(*) FROM pg_catalog.pg_trigger
      WHERE tgfoid=routine AND NOT tgisinternal)<>1 OR NOT EXISTS(
    SELECT 1 FROM pg_catalog.pg_trigger
     WHERE tgfoid=routine AND tgrelid='public.financial_settlements'::regclass
       AND tgname='trg_powerhub_guard_locked_financial_settlement'
       AND tgtype=31 AND tgenabled='O' AND NOT tgisinternal
  ) THEN RAISE EXCEPTION 'CB_A_SETTLEMENT_NAMESPACE_TRIGGER_DRIFT'; END IF;
  SELECT pg_get_functiondef(oid),to_jsonb(p)-'prosrc' INTO STRICT original,metadata_before
    FROM pg_catalog.pg_proc p WHERE oid=routine;
  IF (length(original)-length(replace(original,old_lock,'')))/length(old_lock)<>1
     OR strpos(original,new_lock)>0 THEN
    RAISE EXCEPTION 'CB_A_SETTLEMENT_NAMESPACE_SOURCE_DRIFT';
  END IF;
  -- Positive bigint site IDs map without truncation into the negative-first
  -- two-int lane. PostgreSQL separates all two-int keys from bigint keys.
  expected:=replace(original,old_lock,new_lock);
  EXECUTE expected;
  SELECT to_jsonb(p)-'prosrc' INTO STRICT metadata_after FROM pg_catalog.pg_proc p WHERE oid=routine;
  IF metadata_after IS DISTINCT FROM metadata_before OR pg_get_functiondef(routine) IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'CB_A_SETTLEMENT_NAMESPACE_METADATA_DRIFT';
  END IF;
  RAISE NOTICE 'PR359_CBA_SETTLEMENT_GUARD_NAMESPACE_INSTALL_PASS; one trigger attachment; no privilege changes';
END;
$guard_namespace$;
COMMIT;
