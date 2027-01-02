-- Separate RLS-only candidate; never substitutes for the strict ACL proof.
DO $proof$
DECLARE actual_count int;
BEGIN
 IF EXISTS(SELECT FROM cba_managed_before b JOIN pg_class c ON c.oid=b.oid WHERE (c.relowner,c.relrowsecurity,c.relforcerowsecurity) IS DISTINCT FROM (b.relowner,b.relrowsecurity,b.relforcerowsecurity)
   OR c.relacl IS DISTINCT FROM b.relacl
   OR (has_table_privilege('service_role',c.oid,'SELECT'),has_table_privilege('service_role',c.oid,'INSERT'),has_table_privilege('service_role',c.oid,'UPDATE'),has_table_privilege('service_role',c.oid,'DELETE')) IS DISTINCT FROM (b.service_select,b.service_insert,b.service_update,b.service_delete))
 THEN RAISE EXCEPTION 'CB_A_MANAGED_FEATURE_PROVIDER_METADATA_DRIFT'; END IF;
 -- The provider's raw ACL is intentionally unchanged in this distinct
 -- experiment. RLS does not constrain table-level operations, so explicitly
 -- require the exact browser role and non-DML privilege boundary.
 IF EXISTS(SELECT FROM pg_roles r WHERE r.rolname IN ('anon','authenticated') AND (r.rolcanlogin OR r.rolsuper OR r.rolbypassrls))
 OR NOT EXISTS(SELECT FROM pg_roles r WHERE r.rolname='service_role' AND r.rolbypassrls AND NOT r.rolsuper)
 OR EXISTS(SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace CROSS JOIN pg_roles r CROSS JOIN unnest(ARRAY['TRUNCATE','TRIGGER','REFERENCES','MAINTAIN']) p(priv) WHERE n.nspname='storage' AND c.relname IN ('objects','buckets','buckets_analytics') AND r.rolname IN ('anon','authenticated') AND (NOT c.relrowsecurity OR has_table_privilege(r.oid,c.oid,p.priv)))
 OR EXISTS(SELECT FROM pg_roles r CROSS JOIN unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE']) p(priv) WHERE r.rolname IN ('anon','authenticated') AND NOT has_table_privilege(r.oid,'storage.objects',p.priv))
 OR EXISTS(SELECT FROM pg_policy WHERE polrelid IN (SELECT c.oid FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='storage' AND c.relname IN ('buckets','buckets_analytics')) AND (0=ANY(polroles) OR 'anon'::regrole::oid=ANY(polroles) OR 'authenticated'::regrole::oid=ANY(polroles)))
 THEN RAISE EXCEPTION 'CB_A_STORAGE_RLS_ALTERNATIVE_ROLE_OR_GRANT_DRIFT'; END IF;
 IF (SELECT count(*) FROM pg_policy WHERE polrelid IN ('storage.objects'::regclass,'realtime.messages'::regclass))<>11
 OR EXISTS(SELECT FROM (VALUES
 ('storage.objects'::regclass,'chat_storage_select_conversation_access','r'),
 ('realtime.messages'::regclass,'chat_conversation_receive','r'),
 ('realtime.messages'::regclass,'chat_conversation_send','a'),
 ('realtime.messages'::regclass,'chat_support_receive_conversation','r'),
 ('realtime.messages'::regclass,'chat_support_send_conversation','a'),
 ('realtime.messages'::regclass,'chat_user_notification_receive','r'),
 ('realtime.messages'::regclass,'powerhub_delta_revision_receive','r')) AS e(rel,policy,cmd)
 WHERE NOT EXISTS(SELECT FROM pg_policy p WHERE p.polrelid=e.rel AND p.polname=e.policy AND p.polcmd::text=e.cmd AND p.polpermissive AND p.polroles=ARRAY['authenticated'::regrole::oid]
 AND CASE WHEN e.cmd='r' THEN p.polqual IS NOT NULL AND p.polwithcheck IS NULL ELSE p.polqual IS NULL AND p.polwithcheck IS NOT NULL END))
 THEN RAISE EXCEPTION 'CB_A_MANAGED_FEATURE_POLICY_SHAPE_DRIFT'; END IF;
 IF EXISTS(SELECT FROM (VALUES
 ('cba_storage_anon_select_deny','r',ARRAY['anon']::text[],'false'::text,NULL::text),
 ('cba_storage_browser_insert_deny','a',ARRAY['anon','authenticated']::text[],NULL::text,'false'::text),
 ('cba_storage_browser_update_deny','w',ARRAY['anon','authenticated']::text[],'false'::text,'false'::text),
 ('cba_storage_browser_delete_deny','d',ARRAY['anon','authenticated']::text[],'false'::text,NULL::text))
 AS e(policy,cmd,roles,qual,check_expr)
 WHERE NOT EXISTS(SELECT FROM pg_policy p WHERE p.polrelid='storage.objects'::regclass AND p.polname=e.policy AND p.polcmd::text=e.cmd AND NOT p.polpermissive
 AND (SELECT array_agg(pg_get_userbyid(x)::text ORDER BY pg_get_userbyid(x)::text) FROM unnest(p.polroles) x)=e.roles
 AND pg_get_expr(p.polqual,p.polrelid) IS NOT DISTINCT FROM e.qual
 AND pg_get_expr(p.polwithcheck,p.polrelid) IS NOT DISTINCT FROM e.check_expr))
 THEN RAISE EXCEPTION 'CB_A_STORAGE_RLS_ALTERNATIVE_POLICY_DRIFT'; END IF;
 -- Resolve policy identities through their actual relation OID, not the
 -- nullable schema field returned for pg_policy/pg_trigger identities.
 WITH expected(rel,policy,routine) AS (VALUES
  ('storage.objects'::regclass,'chat_storage_select_conversation_access','private.chat_rls_can_select_conversation(bigint,bigint)'::regprocedure),
  ('realtime.messages'::regclass,'chat_conversation_receive','private.chat_rls_can_select_conversation(bigint,bigint)'::regprocedure),
  ('realtime.messages'::regclass,'chat_conversation_receive','powerhub_private.current_user_id()'::regprocedure),
  ('realtime.messages'::regclass,'chat_conversation_receive','private.powerhub_has_platform_capability(text)'::regprocedure),
  ('realtime.messages'::regclass,'chat_conversation_send','private.chat_rls_can_select_conversation(bigint,bigint)'::regprocedure),
  ('realtime.messages'::regclass,'chat_conversation_send','powerhub_private.current_user_id()'::regprocedure),
  ('realtime.messages'::regclass,'chat_conversation_send','private.powerhub_has_platform_capability(text)'::regprocedure),
  ('realtime.messages'::regclass,'chat_support_receive_conversation','private.powerhub_has_platform_capability(text)'::regprocedure),
  ('realtime.messages'::regclass,'chat_support_send_conversation','private.powerhub_has_platform_capability(text)'::regprocedure),
  ('realtime.messages'::regclass,'chat_user_notification_receive','private.chat_rls_can_select_conversation(bigint,bigint)'::regprocedure),
  ('realtime.messages'::regclass,'chat_user_notification_receive','powerhub_private.current_user_id()'::regprocedure),
  ('realtime.messages'::regclass,'powerhub_delta_revision_receive','private.powerhub_realtime_can_read_delta_topic(bigint,bigint,boolean)'::regprocedure))
 SELECT count(*) INTO actual_count FROM expected e WHERE EXISTS(SELECT FROM pg_policy p JOIN pg_depend d ON d.classid='pg_policy'::regclass AND d.objid=p.oid AND d.refclassid='pg_proc'::regclass WHERE p.polrelid=e.rel AND p.polname=e.policy AND d.refobjid=e.routine);
 IF actual_count<>12 THEN RAISE EXCEPTION 'CB_A_MANAGED_FEATURE_POLICY_DEPENDENCY_DRIFT: %',actual_count;END IF;
 IF (SELECT count(*) FROM storage.buckets WHERE id='powerhub-private' AND name='powerhub-private' AND public=false AND file_size_limit=10485760 AND allowed_mime_types=ARRAY['image/jpeg','image/png','image/webp','application/pdf']::text[])<>1
 OR EXISTS(SELECT FROM storage.objects)
 OR EXISTS(SELECT FROM pg_trigger WHERE tgrelid='auth.users'::regclass AND tgname='on_auth_user_created_powerhub')
 THEN RAISE EXCEPTION 'CB_A_MANAGED_FEATURE_BUCKET_OR_AUTH_TRIGGER_DRIFT'; END IF;
END $proof$;
ROLLBACK;
DO $after$
BEGIN
 IF EXISTS(SELECT FROM storage.buckets) OR EXISTS(SELECT FROM storage.objects) OR EXISTS(SELECT FROM pg_policy WHERE polrelid IN ('storage.objects'::regclass,'realtime.messages'::regclass))
 OR EXISTS(SELECT FROM auth.users WHERE id='bcb00000-0000-4000-8000-000000000724'::uuid)
 OR EXISTS(SELECT FROM public.users WHERE auth_user_id='bcb00000-0000-4000-8000-000000000724'::uuid)
 THEN RAISE EXCEPTION 'CB_A_MANAGED_FEATURE_ROLLBACK_DRIFT'; END IF;
END $after$;
\echo PR359_CBA_MANAGED_FEATURE_RLS_ALTERNATIVE_ROLLBACK_PASS policies=11 dependencies=12 private_bucket_metadata=true provider_acl_unchanged=true historical_acl_matched=false semantic_acceptance=false no_objects=true hosted=false
