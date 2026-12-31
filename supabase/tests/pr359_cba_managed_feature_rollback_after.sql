DO $proof$
DECLARE actual_count int;
BEGIN
 IF EXISTS(SELECT FROM cba_managed_before b JOIN pg_class c ON c.oid=b.oid WHERE (c.relowner,c.relrowsecurity,c.relforcerowsecurity) IS DISTINCT FROM (b.relowner,b.relrowsecurity,b.relforcerowsecurity)
   OR (c.oid<>'storage.objects'::regclass AND c.relacl IS DISTINCT FROM b.relacl)
   OR (has_table_privilege('service_role',c.oid,'SELECT'),has_table_privilege('service_role',c.oid,'INSERT'),has_table_privilege('service_role',c.oid,'UPDATE'),has_table_privilege('service_role',c.oid,'DELETE')) IS DISTINCT FROM (b.service_select,b.service_insert,b.service_update,b.service_delete))
 THEN RAISE EXCEPTION 'CB_A_MANAGED_FEATURE_PROVIDER_METADATA_DRIFT'; END IF;
 IF EXISTS(SELECT FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE']) p(priv) WHERE has_table_privilege('anon','storage.objects',p.priv))
 OR NOT has_table_privilege('authenticated','storage.objects','SELECT')
 OR EXISTS(SELECT FROM unnest(ARRAY['INSERT','UPDATE','DELETE']) p(priv) WHERE has_table_privilege('authenticated','storage.objects',p.priv))
 THEN RAISE EXCEPTION 'CB_A_MANAGED_FEATURE_STORAGE_ACL_REVIEW_REQUIRED'; END IF;
 IF (SELECT count(*) FROM pg_policy WHERE polrelid IN ('storage.objects'::regclass,'realtime.messages'::regclass))<>7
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
 THEN RAISE EXCEPTION 'CB_A_MANAGED_FEATURE_ROLLBACK_DRIFT'; END IF;
END $after$;
\echo PR359_CBA_MANAGED_FEATURE_SOURCE_ROLLBACK_PASS policies=7 dependencies=12 private_bucket_metadata=true storage_acl_exact=true no_objects=true hosted=false
