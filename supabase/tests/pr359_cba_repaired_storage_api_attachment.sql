-- Dedicated synthetic app attachment; the actual bytes already arrived via
-- normal Storage API. Never insert or delete Storage metadata directly.
BEGIN;
SET LOCAL lock_timeout='5s'; SET LOCAL statement_timeout='20s';
CREATE TEMP TABLE cba_storage_api_attachment_input ON COMMIT DROP AS
 SELECT :'tenant'::bigint AS tenant_id,:'conversation'::bigint AS conversation_id,
 :'message'::bigint AS message_id,:'actor'::bigint AS actor_id,:'path'::text AS object_path,:'size'::bigint AS byte_size;
DO $scope$
DECLARE i record;
BEGIN
 SELECT * INTO STRICT i FROM pg_temp.cba_storage_api_attachment_input;
 IF current_database()<>'postgres' OR inet_server_addr() IS NOT NULL OR current_user<>'postgres'
 OR session_user<>current_user OR pg_is_in_recovery() OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR i.byte_size<=0 OR i.byte_size>1024
 OR i.object_path !~ ('^chat/'||i.tenant_id||'/'||i.conversation_id||'/'||i.message_id||'/synthetic_[0-9a-f]{8}[.]png$')
 OR (SELECT count(*) FROM public.tenants)<>1 OR (SELECT count(*) FROM public.chat_conversations)<>1
 OR (SELECT count(*) FROM public.chat_messages)<>1 OR EXISTS(SELECT FROM public.chat_message_attachments)
 OR (SELECT count(*) FROM storage.objects)<>1
 OR NOT EXISTS(SELECT FROM storage.objects o WHERE o.bucket_id='powerhub-private' AND o.name=i.object_path)
 OR NOT EXISTS(SELECT FROM public.chat_conversations c JOIN public.tenants t ON t.id=c.tenant_id
   JOIN public.chat_messages m ON m.conversation_id=c.id AND m.tenant_id=t.id
   JOIN public.users u ON u.id=c.created_by_user_id
   WHERE t.id=i.tenant_id AND t.slug='cba-repaired-storage-api-fixture'
   AND c.id=i.conversation_id AND m.id=i.message_id AND m.visibility='public' AND u.id=i.actor_id
   AND u.email='cba-storage-api-owner@example.invalid')
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_STORAGE_API_ATTACHMENT_SCOPE';END IF;
 INSERT INTO public.chat_message_attachments(tenant_id,conversation_id,message_id,storage_bucket,storage_path,original_name,mime_type,size_bytes,created_by_user_id)
 VALUES(i.tenant_id,i.conversation_id,i.message_id,'powerhub-private',i.object_path,'synthetic.png','image/png',i.byte_size,i.actor_id);
END $scope$;
COMMIT;
SELECT 'CB_A_REPAIRED_STORAGE_API_ATTACHMENT_COMMITTED';
