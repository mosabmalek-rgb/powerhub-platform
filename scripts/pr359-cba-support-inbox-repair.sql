-- Narrow repair candidate for the archived chat inbox trigger. It names the
-- scalar output explicitly; it does not alter recipients, policies, or grants.
DO $support_inbox_repair$
DECLARE target regprocedure:='private.chat_create_inbox_notification_for_message()'::regprocedure;
 provider regprocedure:='private.chat_support_user_ids()'::regprocedure;
 body text; definition text; before_metadata jsonb; corrected text;
 old_source constant text:='FROM private.chat_support_user_ids() AS support_user';
 new_source constant text:='FROM private.chat_support_user_ids() AS support_user(id)';
BEGIN
 -- Reject drift before changing the routine, including on an exact replay.
 -- pg_trigger type 5 is AFTER INSERT FOR EACH ROW.
 IF (SELECT count(*) FROM pg_trigger WHERE tgfoid=target::oid)<>1 OR NOT EXISTS(
  SELECT 1 FROM pg_trigger
  WHERE tgfoid=target::oid AND tgrelid='public.chat_messages'::regclass
   AND tgname='chat_create_inbox_notification_after_message'
   AND tgtype=5 AND tgenabled='O' AND NOT tgisinternal
   AND tgconstraint=0 AND tgnargs=0 AND tgqual IS NULL
   AND tgoldtable IS NULL AND tgnewtable IS NULL
 ) THEN RAISE EXCEPTION 'CB_A_SUPPORT_INBOX_TRIGGER_BINDING_DRIFT'; END IF;
 IF has_function_privilege('anon',target::oid,'EXECUTE')
  OR has_function_privilege('authenticated',target::oid,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_SUPPORT_INBOX_BROWSER_ACL_DRIFT'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=provider::oid AND proretset AND prorettype='bigint'::regtype)
 THEN RAISE EXCEPTION 'CB_A_SUPPORT_INBOX_RECIPIENT_CONTRACT_DRIFT'; END IF;
 SELECT p.prosrc,pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc'
 INTO STRICT body,definition,before_metadata
 FROM pg_proc p WHERE p.oid=target::oid AND p.prosecdef AND p.prorettype='trigger'::regtype;
 IF cardinality(string_to_array(body,new_source))=2 THEN
  -- Idempotency is exact: the rest of the original body must still match.
  IF encode(sha256(convert_to(replace(body,new_source,old_source),'UTF8')),'hex')
    <>'a983fbae21a5238bf6e75cbe26dc270679c3716ada07ed60b53fc7eddb96dc04'
  THEN RAISE EXCEPTION 'CB_A_SUPPORT_INBOX_SOURCE_DRIFT'; END IF;
  RETURN;
 END IF;
 IF encode(sha256(convert_to(body,'UTF8')),'hex')
    <>'a983fbae21a5238bf6e75cbe26dc270679c3716ada07ed60b53fc7eddb96dc04'
 OR cardinality(string_to_array(body,old_source))<>2
 THEN RAISE EXCEPTION 'CB_A_SUPPORT_INBOX_SOURCE_DRIFT'; END IF;
 corrected:=replace(body,old_source,new_source);
 EXECUTE replace(definition,old_source,new_source);
 IF NOT EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid=target::oid
  AND p.prosrc=corrected AND (to_jsonb(p)-'prosrc')=before_metadata)
 THEN RAISE EXCEPTION 'CB_A_SUPPORT_INBOX_ACL_OR_DEFINITION_DRIFT'; END IF;
END
$support_inbox_repair$;
