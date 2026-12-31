-- Dedicated, fresh repaired default-postgres test only. Auth identities must
-- have been created by the actual isolated GoTrue service; no direct writes
-- to managed Auth or Storage metadata. No production or release authority.
BEGIN;
SET LOCAL lock_timeout='5s'; SET LOCAL statement_timeout='20s';
CREATE TEMP TABLE cba_storage_api_subjects ON COMMIT DROP AS
 SELECT :'owner_uuid'::uuid AS owner_id, :'foreign_uuid'::uuid AS foreign_id;
DO $scope$
DECLARE own uuid; outsider uuid; package text; actor bigint; tenant bigint; conv bigint; msg bigint;
BEGIN
 SELECT owner_id,foreign_id INTO STRICT own,outsider FROM pg_temp.cba_storage_api_subjects;
 IF own=outsider OR current_database()<>'postgres' OR inet_server_addr() IS NOT NULL
 OR current_user<>'postgres' OR session_user<>current_user OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR EXISTS(SELECT FROM public.tenants) OR EXISTS(SELECT FROM public.users)
 OR EXISTS(SELECT FROM storage.objects) OR EXISTS(SELECT FROM public.chat_conversations)
 OR (SELECT count(*) FROM storage.buckets WHERE id='powerhub-private' AND NOT public)<>1
 OR (SELECT count(*) FROM pg_policy WHERE polrelid IN ('storage.objects'::regclass,'realtime.messages'::regclass))<>11
 OR (SELECT count(*) FROM auth.users)<>2
 OR NOT EXISTS(SELECT FROM auth.users WHERE id=own AND email='cba-storage-api-owner@example.invalid' AND role='authenticated')
 OR NOT EXISTS(SELECT FROM auth.users WHERE id=outsider AND email='cba-storage-api-outsider@example.invalid' AND role='authenticated')
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_STORAGE_API_FIXTURE_SCOPE';END IF;
 SELECT p->>'code' INTO STRICT package FROM public.platform_settings s
 CROSS JOIN LATERAL jsonb_array_elements(s.value->'packages') p
 WHERE s.setting_key='subscription_package_catalog' AND s.is_enabled
 AND coalesce((p->>'active')::boolean,true) AND public.powerhub_catalog_package(p->>'code') IS NOT NULL
 ORDER BY 1 LIMIT 1;
 IF (SELECT count(*) FROM public.package_feature_policies p WHERE p.package_code=package
  AND p.feature_key='support_chat' AND p.policy='addon' AND p.limit_mode='unlimited'
  AND p.default_limit IS NULL AND p.source='catalog')<>1 THEN
 RAISE EXCEPTION 'CB_A_REPAIRED_STORAGE_API_ENTITLEMENT_SOURCE';END IF;
 INSERT INTO public.tenants(name,slug,status,package_code)
 VALUES('CB-A disposable Storage API','cba-repaired-storage-api-fixture','active',package) RETURNING id INTO tenant;
 INSERT INTO public.users(auth_user_id,name,email,role,account_status)
 VALUES(own,'Synthetic Storage owner','cba-storage-api-owner@example.invalid','user','active') RETURNING id INTO actor;
 INSERT INTO public.users(auth_user_id,name,email,role,account_status)
 VALUES(outsider,'Synthetic Storage outsider','cba-storage-api-outsider@example.invalid','user','active');
 INSERT INTO public.tenant_subscriptions(tenant_id,package_code,status,billing_cycle,started_at,ends_at,auto_renew,renewal_count,trial_duration_days,trial_enabled,trial_ends_at)
 VALUES(tenant,package,'active','monthly',now()-interval '1 day',now()+interval '20 days',false,0,NULL,false,NULL);
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
 VALUES(tenant,'support_chat','enabled','unlimited',NULL);
 IF (SELECT count(*) FROM public.powerhub_resolve_tenant_feature_policy(tenant,'support_chat') q
 WHERE q.package_code=package AND q.package_policy='addon' AND q.eligible AND q.enabled AND q.control_status='enabled'
 AND q.effective_limit_mode='unlimited' AND q.effective_limit IS NULL)<>1 THEN
 RAISE EXCEPTION 'CB_A_REPAIRED_STORAGE_API_ENTITLEMENT_INVALID';END IF;
 INSERT INTO public.tenant_members(tenant_id,user_id,role,is_active,membership_status)
 VALUES(tenant,actor,'owner',true,'active');
 INSERT INTO public.chat_conversations(tenant_id,conversation_type,created_by_user_id,subject,status)
 VALUES(tenant,'support',actor,'Disposable Storage API topic','SUPPORT_PENDING') RETURNING id INTO conv;
 INSERT INTO public.chat_participants(conversation_id,tenant_id,user_id,participant_role)
 VALUES(conv,tenant,actor,'owner');
 INSERT INTO public.chat_messages(tenant_id,conversation_id,sender_type,message_type,visibility,body)
 VALUES(tenant,conv,'system','system','public','synthetic-public-body') RETURNING id INTO msg;
END $scope$;
COMMIT;
SELECT jsonb_build_object('tenant',t.id,'conversation',c.id,'message',m.id,'actor',u.id)
 FROM public.tenants t JOIN public.chat_conversations c ON c.tenant_id=t.id
 JOIN public.chat_messages m ON m.conversation_id=c.id AND m.tenant_id=t.id
 JOIN public.users u ON u.id=c.created_by_user_id
 WHERE t.slug='cba-repaired-storage-api-fixture'
 AND u.email='cba-storage-api-owner@example.invalid' AND m.body='synthetic-public-body';
