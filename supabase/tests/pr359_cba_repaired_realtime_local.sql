-- Positive synthetic local Realtime source fixture, no provider messages.
-- Called only after exact dedicated repaired local project and private joins.
BEGIN;
SET LOCAL lock_timeout='5s'; SET LOCAL statement_timeout='20s';
CREATE TEMP TABLE cba_realtime_local_scope ON COMMIT DROP AS
SELECT :'tenant'::bigint AS tenant, :'conversation'::bigint AS conversation,
 :'actor'::bigint AS actor, :'original_message'::bigint AS original_message,
 :'owner_uuid'::uuid AS owner_uuid;
DO $scope$
DECLARE s record; msg bigint; receipt bigint;
BEGIN
 SELECT * INTO STRICT s FROM pg_temp.cba_realtime_local_scope;
 IF current_database()<>'postgres' OR inet_server_addr() IS NOT NULL
 OR current_user<>'postgres' OR session_user<>current_user OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR (SELECT count(*) FROM auth.users)<>2 OR (SELECT count(*) FROM public.tenants)<>1
 OR (SELECT count(*) FROM public.chat_conversations)<>1
 OR (SELECT count(*) FROM public.chat_messages)<>1
 OR (SELECT count(*) FROM public.chat_message_attachments)<>1
 OR (SELECT count(*) FROM pg_policy WHERE polrelid IN ('storage.objects'::regclass,'realtime.messages'::regclass))<>11
 OR NOT EXISTS(SELECT FROM public.tenants t JOIN public.chat_conversations c ON c.tenant_id=t.id
   JOIN public.chat_messages m ON m.conversation_id=c.id AND m.tenant_id=t.id
   JOIN public.users u ON u.id=c.created_by_user_id
   JOIN auth.users a ON a.id=u.auth_user_id
   JOIN public.chat_participants p ON p.conversation_id=c.id AND p.tenant_id=t.id AND p.user_id=u.id
   WHERE t.id=s.tenant AND t.slug='cba-repaired-storage-api-fixture'
     AND c.id=s.conversation AND m.id=s.original_message AND m.visibility='public'
     AND u.id=s.actor AND a.id=s.owner_uuid AND a.email='cba-storage-api-owner@example.invalid')
 THEN RAISE EXCEPTION 'CB_A_REALTIME_DEDICATED_SOURCE_SCOPE'; END IF;
 INSERT INTO public.chat_messages(tenant_id,conversation_id,sender_type,message_type,visibility,body)
 VALUES(s.tenant,s.conversation,'system','system','public','synthetic-realtime-committed-body') RETURNING id INTO msg;
 INSERT INTO public.chat_message_receipts(tenant_id,conversation_id,message_id,user_id,delivered_at)
 VALUES(s.tenant,s.conversation,msg,s.actor,now()) RETURNING id INTO receipt;
 UPDATE public.chat_message_receipts SET read_at=now() WHERE id=receipt AND tenant_id=s.tenant;
 INSERT INTO public.chat_inbox_notifications(tenant_id,user_id,conversation_id,message_id,notification_type,title)
 VALUES(s.tenant,s.actor,s.conversation,msg,'chat_message','synthetic-realtime-committed-notification');
END $scope$;
COMMIT;
SELECT jsonb_build_object('message',m.id,'notification',n.id)
 FROM public.chat_messages m JOIN public.chat_inbox_notifications n ON n.message_id=m.id AND n.conversation_id=m.conversation_id AND n.tenant_id=m.tenant_id
 WHERE m.tenant_id=:'tenant'::bigint AND m.conversation_id=:'conversation'::bigint AND n.user_id=:'actor'::bigint
 AND m.body='synthetic-realtime-committed-body' AND n.title='synthetic-realtime-committed-notification';
