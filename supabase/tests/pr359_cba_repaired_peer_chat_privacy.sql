-- Only the freshly restored peer. Verify actual provider broadcast rows,
-- not merely the browser decoder or the public table's RLS.
BEGIN;
SET LOCAL statement_timeout='15s';
DO $guard$
BEGIN
 IF current_database()<>'pr359_cba_repaired_package_peer' OR current_user<>'postgres'
 OR session_user<>'postgres' OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR EXISTS(SELECT FROM public.tenants) THEN RAISE EXCEPTION 'CB_A_CHAT_PRIVACY_DISPOSABLE_ONLY'; END IF;
END $guard$;
DO $proof$
DECLARE
 auth_id constant uuid:='bcb00000-0000-4000-8000-000000000722';
 tenant bigint; actor bigint; conv bigint; msg bigint; note bigint;
 room_topic text; staff_topic constant text:='chat:support:queue';
BEGIN
 INSERT INTO public.tenants(name,slug,status,package_code)
 VALUES('CB-A disposable chat privacy','cba-chat-privacy-fixture','active','basic') RETURNING id INTO tenant;
 INSERT INTO auth.users(id,email,aud,role)
 VALUES(auth_id,'cba-chat-privacy@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,account_status)
 VALUES(auth_id,'CB-A disposable chat user','cba-chat-privacy@example.invalid','user','active')
 ON CONFLICT(auth_user_id) DO NOTHING;
 SELECT id INTO STRICT actor FROM public.users WHERE auth_user_id=auth_id;
 INSERT INTO public.chat_support_categories(code,name) VALUES('other','Disposable privacy category');
 INSERT INTO public.chat_conversations(tenant_id,conversation_type,created_by_user_id,subject,status)
 VALUES(tenant,'support',actor,'Disposable privacy topic','SUPPORT_PENDING') RETURNING id INTO conv;
 room_topic:='chat:conversation:'||conv::text;
 IF EXISTS(SELECT 1 FROM realtime.messages WHERE topic IN (room_topic,staff_topic))
 THEN RAISE EXCEPTION 'CB_A_CHAT_TOPIC_FIXTURE_COLLISION'; END IF;
 INSERT INTO public.chat_messages(tenant_id,conversation_id,sender_type,message_type,visibility,body)
 VALUES(tenant,conv,'system','system','public','synthetic-public-body') RETURNING id INTO msg;
 INSERT INTO public.chat_messages(tenant_id,conversation_id,sender_type,message_type,visibility,body)
 VALUES(tenant,conv,'system','system','internal','synthetic-confidential-note') RETURNING id INTO note;
 INSERT INTO public.chat_message_receipts(tenant_id,conversation_id,message_id,user_id,delivered_at)
 VALUES(tenant,conv,msg,actor,now()),(tenant,conv,note,actor,now());
 UPDATE public.chat_message_receipts SET read_at=now() WHERE conversation_id=conv AND tenant_id=tenant;
 -- A no-op timestamp replay emits no extra invalidation.
 UPDATE public.chat_message_receipts SET read_at=read_at WHERE conversation_id=conv AND tenant_id=tenant;
 IF (SELECT count(*) FROM realtime.messages WHERE topic=room_topic)<>3
 OR (SELECT count(*) FROM realtime.messages WHERE topic=staff_topic)<>3
 OR EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic IN(room_topic,staff_topic)
  AND (m.private IS DISTINCT FROM true OR m.extension IS DISTINCT FROM 'broadcast'
   OR m.event NOT IN ('chat_message','chat_receipt_refresh')
   OR m.payload::text LIKE '%synthetic-%'
   OR (m.event='chat_receipt_refresh' AND
     (m.payload - 'id') IS DISTINCT FROM jsonb_build_object('conversation_id',conv))
   OR (m.event='chat_message' AND
     (m.payload - 'id' - 'created_at') IS DISTINCT FROM jsonb_build_object(
       'conversation_id',conv,'message_id',CASE WHEN m.topic=room_topic THEN msg ELSE note END))))
 OR (SELECT count(*) FROM realtime.messages WHERE topic=room_topic AND event='chat_message')<>1
 OR (SELECT count(*) FROM realtime.messages WHERE topic=staff_topic AND event='chat_message')<>1
 OR (SELECT count(*) FROM realtime.messages WHERE topic=room_topic AND event='chat_receipt_refresh')<>2
 OR (SELECT count(*) FROM realtime.messages WHERE topic=staff_topic AND event='chat_receipt_refresh')<>2
 THEN RAISE EXCEPTION 'CB_A_CHAT_REALTIME_PRIVACY_PAYLOAD_BOUNDARY'; END IF;
 RAISE NOTICE 'PR359_CBA_REPAIRED_CHAT_REALTIME_PRIVACY_PASS internal_note_staff_topic_only=true public_body_absent=true receipt_row_absent=true receipt_refresh_only=true unchanged_receipt_silent=true hosted=false';
END $proof$;
ROLLBACK;
DO $check$
BEGIN
 IF EXISTS(SELECT 1 FROM public.tenants WHERE slug='cba-chat-privacy-fixture')
 OR EXISTS(SELECT 1 FROM realtime.messages WHERE topic='chat:support:queue')
 THEN RAISE EXCEPTION 'CB_A_CHAT_REALTIME_PRIVACY_ROLLBACK'; END IF;
END $check$;
