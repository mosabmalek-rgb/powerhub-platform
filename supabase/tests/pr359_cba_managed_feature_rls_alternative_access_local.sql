-- Separate semantic RLS-only body; the exact alternative and repaired-peer privacy
-- fixture must already be in one uncommitted, disposable transaction.
DO $managed_setup$
DECLARE tenant bigint; package text; actor bigint; conv bigint; msg bigint; object_path text; orphan_path text;
 own_subject constant uuid:='bcb00000-0000-4000-8000-000000000722'; foreign_subject constant uuid:='bcb00000-0000-4000-8000-000000000723';
BEGIN
 IF current_database()<>'pr359_cba_repaired_package_peer' OR current_user<>'postgres' OR session_user<>current_user OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle' OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR (SELECT count(*) FROM pg_policy WHERE polrelid IN ('storage.objects'::regclass,'realtime.messages'::regclass))<>11 OR (SELECT count(*) FROM storage.buckets WHERE id='powerhub-private' AND NOT public)<>1 OR EXISTS(SELECT FROM storage.objects)
 THEN RAISE EXCEPTION 'CB_A_MANAGED_ACCESS_DISPOSABLE_SCOPE'; END IF;
 SELECT t.id,t.package_code INTO STRICT tenant,package FROM public.tenants t WHERE t.slug='cba-chat-privacy-fixture';
 SELECT u.id INTO STRICT actor FROM public.users u WHERE u.auth_user_id=own_subject AND u.role='user' AND u.platform_role IS NULL;
 SELECT c.id INTO STRICT conv FROM public.chat_conversations c WHERE c.tenant_id=tenant AND c.created_by_user_id=actor AND c.conversation_type='support';
 SELECT m.id INTO STRICT msg FROM public.chat_messages m WHERE m.conversation_id=conv AND m.tenant_id=tenant AND m.visibility='public' AND m.body='synthetic-public-body';
 IF (SELECT count(*) FROM realtime.messages WHERE topic='chat:conversation:'||conv::text AND private AND extension='broadcast')<>3 THEN RAISE EXCEPTION 'CB_A_MANAGED_ACCESS_FIXTURE_REALTIME_ROWS';END IF;
 INSERT INTO public.tenant_subscriptions(tenant_id,package_code,status,billing_cycle,started_at,ends_at,auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
 VALUES(tenant,package,'active','monthly',now()-interval '1 day',now()+interval '20 days',false,0,NULL,false,NULL);
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit) VALUES(tenant,'support_chat','enabled','unlimited',NULL);
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status) VALUES(tenant,actor,'owner',true,'active');
 INSERT INTO public.chat_participants(conversation_id,tenant_id,user_id,participant_role) VALUES(conv,tenant,actor,'owner');
 INSERT INTO auth.users(id,email,aud,role) VALUES(foreign_subject,'cba-managed-storage-outsider@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,account_status) VALUES(foreign_subject,'Synthetic managed-policy outsider','cba-managed-storage-outsider@example.invalid','user','active');
 object_path:=format('chat/%s/%s/%s/cba-managed-probe.pdf',tenant,conv,msg);
 orphan_path:=format('chat/%s/%s/%s/cba-managed-orphan.pdf',tenant,conv,msg);
 INSERT INTO public.chat_message_attachments(tenant_id,conversation_id,message_id,storage_bucket,storage_path,original_name,mime_type,size_bytes,created_by_user_id)
 VALUES(tenant,conv,msg,'powerhub-private',object_path,'cba-managed-probe.pdf','application/pdf',1,actor);
 INSERT INTO storage.objects(bucket_id,name) VALUES('powerhub-private',object_path),('powerhub-private',orphan_path);
 PERFORM set_config('powerhub.cba_managed_owner',own_subject::text,true); PERFORM set_config('powerhub.cba_managed_foreign',foreign_subject::text,true); PERFORM set_config('powerhub.cba_managed_topic','chat:conversation:'||conv::text,true); PERFORM set_config('powerhub.cba_managed_conv',conv::text,true); PERFORM set_config('powerhub.cba_managed_tenant',tenant::text,true); PERFORM set_config('powerhub.cba_managed_path',object_path,true); PERFORM set_config('powerhub.cba_managed_orphan',orphan_path,true);
END $managed_setup$;
SET LOCAL ROLE authenticated;
DO $managed_auth$
DECLARE path text:=current_setting('powerhub.cba_managed_path'); orphan text:=current_setting('powerhub.cba_managed_orphan'); room text:=current_setting('powerhub.cba_managed_topic');affected bigint;
BEGIN
 IF current_user<>'authenticated' OR NOT row_security_active('storage.objects'::regclass) OR NOT row_security_active('realtime.messages'::regclass) OR EXISTS(SELECT FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE']) p(priv) WHERE NOT has_table_privilege(current_user,'storage.objects',p.priv)) THEN RAISE EXCEPTION 'CB_A_MANAGED_ACCESS_RLS_NOT_ACTIVE'; END IF;
 PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',current_setting('powerhub.cba_managed_owner'),'role','authenticated')::text,true);
 IF NOT private.chat_rls_can_select_conversation(current_setting('powerhub.cba_managed_conv')::bigint,current_setting('powerhub.cba_managed_tenant')::bigint) THEN RAISE EXCEPTION 'CB_A_MANAGED_ACCESS_OWNER_FIXTURE_INVALID'; END IF;
 IF (SELECT count(*) FROM storage.objects o WHERE o.bucket_id='powerhub-private' AND o.name=path)<>1
 OR EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='powerhub-private' AND o.name=orphan)
 OR (SELECT count(*) FROM realtime.messages m WHERE m.topic=room AND m.private AND m.extension='broadcast')<>3
 OR EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic='chat:support:queue')
 THEN RAISE EXCEPTION 'CB_A_MANAGED_ACCESS_OWNER_RLS_BOUNDARY'; END IF;
 BEGIN
  INSERT INTO storage.objects(bucket_id,name) VALUES('powerhub-private',path||'.denied');
  RAISE EXCEPTION 'CB_A_RLS_ONLY_STORAGE_INSERT_ALLOWED';
 EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM NOT LIKE 'new row violates row-level security policy%' THEN RAISE; END IF;
 END;
 UPDATE storage.objects o SET name=o.name WHERE o.bucket_id='powerhub-private' AND o.name=path;
 GET DIAGNOSTICS affected=ROW_COUNT;IF affected<>0 THEN RAISE EXCEPTION 'CB_A_RLS_ONLY_STORAGE_UPDATE_ALLOWED';END IF;
 DELETE FROM storage.objects o WHERE o.bucket_id='powerhub-private' AND o.name=path;
 GET DIAGNOSTICS affected=ROW_COUNT;IF affected<>0 THEN RAISE EXCEPTION 'CB_A_RLS_ONLY_STORAGE_DELETE_ALLOWED';END IF;
 PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',current_setting('powerhub.cba_managed_foreign'),'role','authenticated')::text,true);
 IF private.chat_rls_can_select_conversation(current_setting('powerhub.cba_managed_conv')::bigint,current_setting('powerhub.cba_managed_tenant')::bigint) OR EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='powerhub-private' AND o.name IN(path,orphan)) OR EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic IN(room,'chat:support:queue')) THEN RAISE EXCEPTION 'CB_A_MANAGED_ACCESS_FOREIGN_RLS_BOUNDARY';END IF;
END $managed_auth$;
RESET ROLE;
SET LOCAL ROLE anon;
DO $managed_anon$
DECLARE path text:=current_setting('powerhub.cba_managed_path'); affected bigint;
BEGIN
 PERFORM set_config('request.jwt.claims','{"role":"anon"}',true);
 IF current_user<>'anon' OR NOT row_security_active('storage.objects'::regclass) OR NOT row_security_active('realtime.messages'::regclass)
 OR EXISTS(SELECT FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE']) p(priv) WHERE NOT has_table_privilege(current_user,'storage.objects',p.priv)) THEN RAISE EXCEPTION 'CB_A_RLS_ONLY_ANON_CONTEXT'; END IF;
 IF EXISTS(SELECT 1 FROM storage.objects o WHERE o.bucket_id='powerhub-private' AND o.name=path)
 OR EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic=current_setting('powerhub.cba_managed_topic')) THEN RAISE EXCEPTION 'CB_A_RLS_ONLY_ANON_READ_ALLOWED'; END IF;
 BEGIN
  INSERT INTO storage.objects(bucket_id,name) VALUES('powerhub-private',path||'.anon-denied');
  RAISE EXCEPTION 'CB_A_RLS_ONLY_ANON_INSERT_ALLOWED';
 EXCEPTION WHEN insufficient_privilege THEN IF SQLERRM NOT LIKE 'new row violates row-level security policy%' THEN RAISE; END IF;
 END;
 UPDATE storage.objects o SET name=o.name WHERE o.bucket_id='powerhub-private' AND o.name=path;
 GET DIAGNOSTICS affected=ROW_COUNT;IF affected<>0 THEN RAISE EXCEPTION 'CB_A_RLS_ONLY_ANON_UPDATE_ALLOWED';END IF;
 DELETE FROM storage.objects o WHERE o.bucket_id='powerhub-private' AND o.name=path;
 GET DIAGNOSTICS affected=ROW_COUNT;IF affected<>0 THEN RAISE EXCEPTION 'CB_A_RLS_ONLY_ANON_DELETE_ALLOWED';END IF;
END $managed_anon$;
RESET ROLE;
SET LOCAL ROLE service_role;
DO $managed_service$
BEGIN
 PERFORM set_config('request.jwt.claims','{"role":"service_role"}',true);
 IF current_user<>'service_role' OR row_security_active('storage.objects'::regclass) OR NOT EXISTS(SELECT FROM pg_roles WHERE rolname=current_user AND rolbypassrls)
 OR EXISTS(SELECT FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE']) p(priv) WHERE NOT has_table_privilege(current_user,'storage.objects',p.priv))
 OR (SELECT count(*) FROM storage.objects WHERE bucket_id='powerhub-private' AND name IN(current_setting('powerhub.cba_managed_path'),current_setting('powerhub.cba_managed_orphan')))<>2
 THEN RAISE EXCEPTION 'CB_A_RLS_ONLY_SERVICE_PATH_CHANGED'; END IF;
END $managed_service$;
RESET ROLE;
DO $managed_final$
BEGIN
 IF (SELECT count(*) FROM storage.objects WHERE bucket_id='powerhub-private')<>2 OR EXISTS(SELECT FROM storage.objects WHERE name LIKE '%cba-managed-probe.pdf.denied' OR name LIKE '%cba-managed-probe.pdf.anon-denied') THEN RAISE EXCEPTION 'CB_A_MANAGED_STORAGE_DENIAL_CHANGED_METADATA'; END IF;
END $managed_final$;
