-- Catalog-only structural observation. Does not authorize a restore, an
-- application/DB pairing, a webhook delivery, or a hosted rollout.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path=pg_catalog;
SET LOCAL lock_timeout='2s';
SET LOCAL statement_timeout='15s';
WITH relation_expected(name) AS (
 VALUES ('public.powerhub_payment_completion_events_v2'),
        ('public.powerhub_payment_completion_targets_v2'),
        ('public.notification_messages'),
        ('public.financial_gl_entries'),
        ('public.financial_gl_lines'),
        ('powerhub_private.cba_offline_reading_device_fences')
), routine_expected(signature) AS (
 VALUES ('public.powerhub_cba_reserve_offline_reading_device(uuid,uuid,timestamptz,timestamptz)'),
        ('public.powerhub_http_rate_limit_consume(text,text,integer,integer)'),
        ('public.powerhub_guard_locked_financial_settlement()')
), relation_status AS (
 SELECT e.name,coalesce(c.relkind IN ('r','p'),false) AS present,
        coalesce(c.relrowsecurity,false) AS rls
 FROM relation_expected e LEFT JOIN pg_class c ON c.oid=to_regclass(e.name)
), routine_status AS (
 SELECT e.signature,p.oid IS NOT NULL AS present,coalesce(p.prosecdef,false) AS security_definer,
        CASE WHEN p.oid IS NOT NULL THEN
         encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex') END AS definition_sha256,
        CASE WHEN p.oid IS NOT NULL THEN encode(sha256(convert_to(p.prosrc,'UTF8')),'hex') END AS body_sha256,
        (SELECT coalesce(jsonb_object_agg(r.rolname,has_function_privilege(r.oid,p.oid,'EXECUTE')),'{}'::jsonb)
         FROM pg_roles r WHERE r.rolname IN ('service_role','anon','authenticated') AND p.oid IS NOT NULL) AS execute_roles
 FROM routine_expected e LEFT JOIN pg_proc p ON p.oid=to_regprocedure(e.signature)
), producer_column AS (
 SELECT EXISTS(SELECT 1 FROM pg_attribute a
    WHERE a.attrelid=to_regclass('public.notification_messages') AND a.attname='producer_attempt_id'
      AND a.attnum>0 AND NOT a.attisdropped AND a.atttypid='uuid'::regtype) AS exact_type
), extensions AS (
 SELECT e.extname,e.extversion,n.nspname AS extension_schema
 FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace
 WHERE e.extname IN ('pg_net','pg_cron','pg_trgm','pgcrypto','uuid-ossp','supabase_vault')
), managed_realtime AS (
 SELECT count(*) AS overloads,
   jsonb_agg(encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex')
     ORDER BY pg_get_function_identity_arguments(p.oid) COLLATE "C") AS definition_sha256
 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname='realtime' AND p.proname='broadcast_changes' AND p.prokind='f'
), effective_role AS (
 SELECT r.rolsuper,r.rolbypassrls,r.rolname='postgres' AND session_user=current_user AS direct_postgres
 FROM pg_roles r WHERE r.rolname=current_user
)
SELECT jsonb_build_object(
 'format','powerhub-cba-target-catalog-readiness-v2',
 'serverVersionNum',current_setting('server_version_num')::integer,
 'snapshotReadOnly',current_setting('transaction_read_only')::boolean,
 'catalogInputsPresent',(SELECT bool_and(present) FROM relation_status)
   AND (SELECT bool_and(present) FROM routine_status) AND producer_column.exact_type,
 'producerAttemptUuidPresent',producer_column.exact_type,
 'relations',(SELECT jsonb_object_agg(name,jsonb_build_object('present',present,'rls',rls)) FROM relation_status),
 'routines',(SELECT jsonb_object_agg(signature,jsonb_build_object('present',present,
       'securityDefiner',security_definer,'definitionSha256',definition_sha256,
       'bodySha256',body_sha256,'executeRoles',execute_roles)) FROM routine_status),
 'extensions',coalesce((SELECT jsonb_object_agg(extname,extversion) FROM extensions),'{}'::jsonb),
 'extensionSchemas',coalesce((SELECT jsonb_object_agg(extname,extension_schema) FROM extensions),'{}'::jsonb),
 'managedRealtime',to_jsonb(managed_realtime),
 'session',jsonb_build_object('directPostgres',effective_role.direct_postgres,
     'superuser',effective_role.rolsuper,'bypassRls',effective_role.rolbypassrls,
     'cronLauncherOff',coalesce(current_setting('cron.launch_active_jobs',true)='off',false),
     'cronLauncherSettingObserved',coalesce(current_setting('cron.launch_active_jobs',true) IN ('on','off'),false)),
 'appDatabasePairingVerified',false,'hostedCompatibilityApproved',false,'restoreOrReleaseAuthorized',false
)::text
FROM producer_column CROSS JOIN managed_realtime CROSS JOIN effective_role;
ROLLBACK;
