-- Local-only semantic check. No provider DDL/grants or committed broadcast.
BEGIN;
DO $probe$
DECLARE probe_topic constant text:='cba-provider-rollback-probe-20261217';
 supplied_id constant text:='cba-supplied-id'; n integer;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR pg_is_in_recovery() THEN RAISE EXCEPTION 'CB_A_REALTIME_DISPOSABLE_ONLY'; END IF;
 IF EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic=probe_topic) THEN RAISE EXCEPTION 'CB_A_REALTIME_PROBE_COLLISION'; END IF;
 PERFORM realtime.send(jsonb_build_object('probe',1),'cba-probe-generated',probe_topic,true);
 PERFORM realtime.send(jsonb_build_object('probe',2,'id',supplied_id),'cba-probe-supplied',probe_topic,true);
 SELECT count(*) INTO n FROM realtime.messages m WHERE m.topic=probe_topic AND m.private=true AND m.extension='broadcast';
 IF n<>2 OR NOT EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic=probe_topic AND m.event='cba-probe-generated'
  AND m.payload->>'probe'='1' AND m.payload->>'id'=m.id::text)
 OR NOT EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic=probe_topic AND m.event='cba-probe-supplied'
  AND m.payload->>'probe'='2' AND m.payload->>'id'=supplied_id)
 THEN RAISE EXCEPTION 'CB_A_REALTIME_PROVIDER_PAYLOAD_CONTRACT'; END IF;
END $probe$;
-- Exercise the installed application triggers using ordinary synthetic row
-- writes. The implicit provider broadcast is visible only to this transaction.
DO $chat$
DECLARE
 auth_id constant uuid:='bcb00000-0000-4000-8000-000000000721';
 tenant bigint; actor bigint; conv bigint; msg bigint; receipt bigint; notification bigint;
 room_topic text; inbox_topic text;
BEGIN
 INSERT INTO public.tenants(name,slug,status,package_code)
 VALUES('CB-A disposable chat broadcast','cba-realtime-trigger-fixture','active','basic') RETURNING id INTO tenant;
 INSERT INTO auth.users(id,email,aud,role)
 VALUES(auth_id,'cba-realtime-trigger@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,account_status)
 VALUES(auth_id,'CB-A disposable chat user','cba-realtime-trigger@example.invalid','user','active')
 ON CONFLICT(auth_user_id) DO NOTHING;
 SELECT id INTO STRICT actor FROM public.users WHERE auth_user_id=auth_id;
 INSERT INTO public.chat_conversations(tenant_id,conversation_type,created_by_user_id,subject)
 VALUES(tenant,'assistant',actor,'Disposable realtime topic') RETURNING id INTO conv;
 room_topic:='chat:conversation:'||conv::text;
 inbox_topic:='chat:user:'||actor::text;
 IF EXISTS(SELECT 1 FROM realtime.messages WHERE topic IN (room_topic,inbox_topic))
 THEN RAISE EXCEPTION 'CB_A_CHAT_TOPIC_FIXTURE_COLLISION'; END IF;
 INSERT INTO public.chat_messages(tenant_id,conversation_id,sender_type,message_type,body)
 VALUES(tenant,conv,'system','system','Disposable realtime event') RETURNING id INTO msg;
 INSERT INTO public.chat_message_receipts(tenant_id,conversation_id,message_id,user_id,delivered_at)
 VALUES(tenant,conv,msg,actor,now()) RETURNING id INTO receipt;
 UPDATE public.chat_message_receipts SET read_at=now() WHERE id=receipt AND tenant_id=tenant;
 INSERT INTO public.chat_inbox_notifications(tenant_id,user_id,conversation_id,message_id,notification_type,title)
 VALUES(tenant,actor,conv,msg,'chat_message','Disposable realtime notification') RETURNING id INTO notification;

 IF (SELECT count(*) FROM realtime.messages m WHERE m.topic IN (room_topic,inbox_topic))<>4
  OR EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic IN (room_topic,inbox_topic) AND
    (m.private IS DISTINCT FROM true OR m.extension IS DISTINCT FROM 'broadcast' OR m.payload->>'schema' IS DISTINCT FROM 'public'))
  OR NOT EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic=room_topic AND m.event='chat_message'
    AND m.payload->>'table'='chat_messages' AND m.payload->>'operation'='INSERT'
    AND m.payload#>>'{record,id}'=msg::text AND m.payload#>>'{record,conversation_id}'=conv::text
    AND m.payload#>>'{record,created_at}' IS NOT NULL)
  OR (SELECT count(*) FROM realtime.messages m WHERE m.topic=room_topic AND m.event='chat_receipt'
    AND m.payload->>'table'='chat_message_receipts' AND m.payload->>'operation' IN ('INSERT','UPDATE')
    AND m.payload#>>'{record,id}'=receipt::text AND m.payload#>>'{record,message_id}'=msg::text
    AND m.payload#>>'{record,conversation_id}'=conv::text AND m.payload#>>'{record,user_id}'=actor::text
    AND m.payload#>>'{record,delivered_at}' IS NOT NULL)<>2
  OR (SELECT count(*) FROM realtime.messages m WHERE m.topic=room_topic AND m.event='chat_receipt'
    AND m.payload#>'{record,read_at}'='null'::jsonb)<>1
  OR (SELECT count(*) FROM realtime.messages m WHERE m.topic=room_topic AND m.event='chat_receipt'
    AND m.payload#>>'{record,read_at}' IS NOT NULL AND m.payload#>'{old_record,read_at}'='null'::jsonb)<>1
  OR NOT EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic=inbox_topic AND m.event='chat_notification'
    AND m.payload->>'table'='chat_inbox_notifications' AND m.payload->>'operation'='INSERT'
    AND m.payload#>>'{record,id}'=notification::text AND m.payload#>>'{record,user_id}'=actor::text
    AND m.payload#>>'{record,conversation_id}'=conv::text AND m.payload#>>'{record,message_id}'=msg::text
    AND m.payload#>>'{record,created_at}' IS NOT NULL)
 THEN RAISE EXCEPTION 'CB_A_REALTIME_CHAT_TRIGGER_PAYLOAD_CONTRACT'; END IF;
END $chat$;
SELECT 'chat:conversation:'||c.id AS cba_chat_topic
FROM public.chat_conversations c JOIN public.tenants t ON t.id=c.tenant_id
WHERE t.slug='cba-realtime-trigger-fixture' \gset
SELECT 'chat:user:'||u.id AS cba_inbox_topic FROM public.users u
WHERE u.auth_user_id='bcb00000-0000-4000-8000-000000000721' \gset
ROLLBACK;
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $verify$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR EXISTS(SELECT 1 FROM realtime.messages m WHERE m.topic='cba-provider-rollback-probe-20261217') THEN
  RAISE EXCEPTION 'CB_A_REALTIME_ROLLBACK_BOUNDARY'; END IF;
END $verify$;
SELECT jsonb_build_object('format','powerhub-cba-local-realtime-rollback-v2','generatedPayloadIdMatched',true,
 'suppliedPayloadIdPreserved',true,'privateBroadcastRowsObserved',2,'nestedChatBroadcastRowsObserved',4,
 'committedProbeRows',(SELECT count(*) FROM realtime.messages m WHERE m.topic IN
  ('cba-provider-rollback-probe-20261217',:'cba_chat_topic',:'cba_inbox_topic')),
 'committedChatFixtureExists',EXISTS(SELECT 1 FROM public.tenants WHERE slug='cba-realtime-trigger-fixture'),
 'hostedInvoked',false)::text;
COMMIT;
