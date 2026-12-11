-- Fresh-stack prerequisite from Supabase Studio pinned revision
-- 390048592eb092b5616c9800a0d1cb2efd69deb2 (blob e42e7d981bf4ea45ffc11a2e96d82065a9cb13fa).
-- Never replace an existing provider function or event trigger.
DO $bootstrap$
BEGIN
 IF to_regprocedure('public.rls_auto_enable()') IS NULL
    AND NOT EXISTS(SELECT 1 FROM pg_event_trigger WHERE evtname='ensure_rls') THEN
   EXECUTE $definition$
CREATE FUNCTION public.rls_auto_enable()
RETURNS EVENT_TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog
AS $$
DECLARE
  cmd record;
  tbl name;
BEGIN
  FOR cmd IN
    SELECT *
    FROM pg_event_trigger_ddl_commands()
    WHERE command_tag IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
      AND object_type IN ('table','partitioned table')
  LOOP
     IF cmd.schema_name IS NOT NULL AND cmd.schema_name IN ('public') AND cmd.schema_name NOT IN ('pg_catalog','information_schema') AND cmd.schema_name NOT LIKE 'pg_toast%' AND cmd.schema_name NOT LIKE 'pg_temp%' THEN
      BEGIN
        SELECT c.relname INTO tbl FROM pg_catalog.pg_class c WHERE c.oid = cmd.objid;
        EXECUTE format('alter table if exists %I.%I enable row level security', cmd.schema_name, tbl);
        RAISE LOG 'rls_auto_enable: enabled RLS on %', cmd.object_identity;
      EXCEPTION
        WHEN OTHERS THEN
          RAISE LOG 'rls_auto_enable: failed to enable RLS on %', cmd.object_identity;
      END;
     ELSE
        RAISE LOG 'rls_auto_enable: skip % (either system schema or not in enforced list: %.)', cmd.object_identity, cmd.schema_name;
     END IF;
  END LOOP;
END;
$$;
$definition$;
   EXECUTE $trigger$
CREATE EVENT TRIGGER ensure_rls
ON ddl_command_end
WHEN TAG IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
EXECUTE FUNCTION public.rls_auto_enable();
$trigger$;
 END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_proc p JOIN pg_event_trigger t ON t.evtfoid=p.oid
    WHERE p.oid=to_regprocedure('public.rls_auto_enable()')
      AND p.prorettype='event_trigger'::regtype AND p.prosecdef
      AND t.evtname='ensure_rls' AND t.evtevent='ddl_command_end'
      AND t.evtenabled IN ('O','A'))
 THEN RAISE EXCEPTION 'RLS_AUTO_ENABLE_PREREQUISITE_MISMATCH'; END IF;
END $bootstrap$;
-- The event trigger runs under database ownership during DDL and must not be exposed as RPC.
revoke all on function public.rls_auto_enable() from public;
revoke all on function public.rls_auto_enable() from anon;
revoke all on function public.rls_auto_enable() from authenticated;
