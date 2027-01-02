-- Disposable only. Check exact six A1 writer identities and effective ACLs.
-- The digest covers ownership, security mode, configuration and normalized
-- explicit/default ACL; it intentionally excludes the patched function body.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $guard$ BEGIN IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable writer check only'; END IF; END $guard$;
DO $verify$
DECLARE signature text; fn regprocedure;
BEGIN
 FOREACH signature IN ARRAY ARRAY[
  'public.powerhub_create_subscriber(bigint,bigint,bigint,text,text,text,text,text,uuid,integer)',
  'public.powerhub_create_subscriber_with_offline_number(bigint,bigint,bigint,uuid,uuid,text,text,text,text,text,text,uuid)',
  'public.powerhub_create_subscriber_with_opening_reading(bigint,bigint,bigint,text,text,text,text,text,uuid,integer,numeric,timestamptz,text,text,boolean)',
  'public.powerhub_create_subscriber_with_security_deposit(bigint,bigint,bigint,text,text,text,text,text,uuid,integer,numeric,timestamptz,text,text,boolean,uuid,uuid,text,numeric,bigint,text,text,text,uuid)',
  'public.powerhub_change_subscriber_lifecycle(bigint,bigint,bigint,bigint,text,uuid)',
  'public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)'
 ] LOOP
  fn:=to_regprocedure(signature);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_WRITER_MISSING: %',signature; END IF;
  IF NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE')
     OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
               WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_WRITER_ACL: %',signature; END IF;
 END LOOP;
END $verify$;
WITH expected(signature) AS (VALUES
 ('public.powerhub_create_subscriber(bigint,bigint,bigint,text,text,text,text,text,uuid,integer)'),
 ('public.powerhub_create_subscriber_with_offline_number(bigint,bigint,bigint,uuid,uuid,text,text,text,text,text,text,uuid)'),
 ('public.powerhub_create_subscriber_with_opening_reading(bigint,bigint,bigint,text,text,text,text,text,uuid,integer,numeric,timestamptz,text,text,boolean)'),
 ('public.powerhub_create_subscriber_with_security_deposit(bigint,bigint,bigint,text,text,text,text,text,uuid,integer,numeric,timestamptz,text,text,boolean,uuid,uuid,text,numeric,bigint,text,text,text,uuid)'),
 ('public.powerhub_change_subscriber_lifecycle(bigint,bigint,bigint,bigint,text,uuid)'),
 ('public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)')
), fingerprints AS (
 SELECT e.signature,p.proowner,p.prosecdef,p.proconfig,
        (SELECT jsonb_agg(to_jsonb(a) ORDER BY a.grantee,a.grantor,a.privilege_type,a.is_grantable)
         FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a) AS acl
 FROM expected e JOIN pg_proc p ON p.oid=to_regprocedure(e.signature)
)
SELECT md5(jsonb_agg(to_jsonb(fingerprints) ORDER BY signature)::text) FROM fingerprints;
ROLLBACK;
