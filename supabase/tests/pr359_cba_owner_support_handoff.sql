-- Browser-facing public RPCs and table RLS, using synthetic JWT claims on the
-- independently restored, parked disposable clone. No AI or external sends.
BEGIN;
SET LOCAL statement_timeout='10s';
DO $setup$
DECLARE tenant bigint; owner_subject uuid; agent_subject uuid:=gen_random_uuid(); outsider_subject uuid:=gen_random_uuid();
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 THEN RAISE EXCEPTION 'CB_A_SUPPORT_SMOKE_DISPOSABLE_ONLY'; END IF;
 SELECT id INTO STRICT tenant FROM public.tenants WHERE slug='cba-correction-race-fixture';
 SELECT auth_user_id INTO STRICT owner_subject FROM public.users WHERE email='cba-correction-race-maker@example.invalid';
 INSERT INTO auth.users(id,email,aud,role) VALUES
 (agent_subject,'cba-synthetic-support-operator@example.invalid','authenticated','authenticated'),
 (outsider_subject,'cba-synthetic-support-outsider@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(auth_user_id,name,email,role,platform_role,account_status) VALUES
 (agent_subject,'Synthetic CB-A operator','cba-synthetic-support-operator@example.invalid','admin','platform_support','active'),
 (outsider_subject,'Synthetic CB-A nonparticipant','cba-synthetic-support-outsider@example.invalid','user',NULL,'active')
 ON CONFLICT(auth_user_id) DO UPDATE SET role=excluded.role,platform_role=excluded.platform_role,account_status=excluded.account_status;
 INSERT INTO public.tenant_feature_controls(tenant_id,feature_key,status,limit_mode,manual_limit)
 VALUES(tenant,'support_chat','enabled','unlimited',NULL);
 PERFORM set_config('powerhub.cba_support_tenant',tenant::text,true);
 PERFORM set_config('powerhub.cba_support_owner',owner_subject::text,true);
 PERFORM set_config('powerhub.cba_support_agent',agent_subject::text,true);
 PERFORM set_config('powerhub.cba_support_outsider',outsider_subject::text,true);
END
$setup$;
-- CBA_SUPPORT_INBOX_REPAIR_IN_TRANSACTION
SET LOCAL ROLE authenticated;
DO $round_trip$
DECLARE tenant bigint:=current_setting('powerhub.cba_support_tenant')::bigint;
 owner_subject text:=current_setting('powerhub.cba_support_owner');
 agent_subject text:=current_setting('powerhub.cba_support_agent');
 outsider_subject text:=current_setting('powerhub.cba_support_outsider');
 ticket public.chat_conversations; customer_message public.chat_messages; note public.chat_messages; reply public.chat_messages; same_reply public.chat_messages;
 reply_key uuid:=gen_random_uuid();
BEGIN
 PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',owner_subject,'role','authenticated')::text,true);
 BEGIN
  PERFORM public.chat_support_queue(p_search=>'cba-synthetic-support-handoff');
  RAISE EXCEPTION 'CB_A_SUPPORT_OWNER_QUEUE_LEAK';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM<>'FORBIDDEN' THEN RAISE; END IF;
 END;
 ticket:=public.chat_create_conversation(tenant,'support','cba-synthetic-support-handoff','normal');
 IF ticket.id IS NULL OR ticket.tenant_id IS DISTINCT FROM tenant OR ticket.status IS DISTINCT FROM 'SUPPORT_PENDING'
 THEN RAISE EXCEPTION 'CB_A_SUPPORT_OWNER_CREATE'; END IF;
 customer_message:=public.chat_send_message(ticket.id,'Synthetic customer question',gen_random_uuid(),NULL);
 IF customer_message.id IS NULL OR customer_message.visibility IS DISTINCT FROM 'public'
 THEN RAISE EXCEPTION 'CB_A_SUPPORT_OWNER_MESSAGE'; END IF;
 PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',outsider_subject,'role','authenticated')::text,true);
 IF EXISTS(SELECT 1 FROM public.chat_messages WHERE conversation_id=ticket.id) THEN RAISE EXCEPTION 'CB_A_SUPPORT_OUTSIDER_VISIBLE'; END IF;
 BEGIN
  PERFORM public.chat_send_message(ticket.id,'Denied synthetic outsider',gen_random_uuid(),NULL);
  RAISE EXCEPTION 'CB_A_SUPPORT_OUTSIDER_WRITE';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM<>'FORBIDDEN' THEN RAISE; END IF;
 END;
 PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',agent_subject,'role','authenticated')::text,true);
 IF (SELECT count(*) FROM public.chat_support_queue(p_search=>'cba-synthetic-support-handoff') q
  WHERE q.conversation_id=ticket.id AND q.tenant_id=tenant AND q.status='SUPPORT_PENDING' AND q.first_response_at IS NULL)<>1
 THEN RAISE EXCEPTION 'CB_A_SUPPORT_QUEUE_NOT_VISIBLE'; END IF;
 IF (SELECT count(*) FROM public.chat_inbox_notifications WHERE message_id=customer_message.id AND conversation_id=ticket.id)<>1
 THEN RAISE EXCEPTION 'CB_A_SUPPORT_OPERATOR_INBOX'; END IF;
 note:=public.chat_send_internal_note(ticket.id,'Synthetic internal note',gen_random_uuid());
 reply:=public.chat_send_message(ticket.id,'Synthetic support answer',reply_key,customer_message.id);
 same_reply:=public.chat_send_message(ticket.id,'Synthetic support answer',reply_key,customer_message.id);
 IF note.id IS NULL OR note.visibility IS DISTINCT FROM 'internal' OR reply.id IS NULL
 OR reply.visibility IS DISTINCT FROM 'public' OR same_reply.id IS DISTINCT FROM reply.id
 OR (SELECT count(*) FROM public.chat_support_queue(p_search=>'cba-synthetic-support-handoff') q
  WHERE q.conversation_id=ticket.id AND q.status='SUPPORT_ACTIVE' AND q.first_response_at=reply.created_at)<>1
 THEN RAISE EXCEPTION 'CB_A_SUPPORT_OPERATOR_REPLY_OR_REPLAY'; END IF;
 PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',owner_subject,'role','authenticated')::text,true);
 IF EXISTS(SELECT 1 FROM public.chat_messages WHERE id=note.id)
 OR (SELECT count(*) FROM public.chat_messages WHERE conversation_id=ticket.id AND id IN (customer_message.id,reply.id))<>2
 OR (SELECT count(*) FROM public.chat_messages WHERE conversation_id=ticket.id)<>2
 OR (SELECT count(*) FROM public.chat_inbox_notifications WHERE message_id=reply.id AND conversation_id=ticket.id)<>1
 OR EXISTS(SELECT 1 FROM public.chat_inbox_notifications WHERE message_id=note.id AND conversation_id=ticket.id)
 THEN RAISE EXCEPTION 'CB_A_SUPPORT_OWNER_VISIBILITY'; END IF;
 RAISE NOTICE 'PR359_CBA_SYNTHETIC_OWNER_SUPPORT_REPLY_PASS customer=true operator_queue=true first_response=true reply_replay=true internal_note_hidden=true outsider_denied=true hosted=false';
END
$round_trip$;
ROLLBACK;
