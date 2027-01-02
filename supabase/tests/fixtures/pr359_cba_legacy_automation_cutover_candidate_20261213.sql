-- Disposable clean-baseline candidate only. Do not run on a hosted project.
-- Keep historical RPC identities and metadata; retire their executable entry
-- points after the clean-start boundary. This is not a live producer drain.
BEGIN;
DO $cutover$
DECLARE signature text; fn regprocedure; prior_meta jsonb; next_meta jsonb;
 old_body text; old_def text; blocked_body text := $body$
BEGIN
 RAISE EXCEPTION 'AUTOMATION_LEGACY_PRODUCER_RETIRED' USING ERRCODE='55000';
END;
$body$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable legacy cutover only'; END IF;
 IF EXISTS(SELECT 1 FROM public.powerhub_message_automation_runs WHERE status='processing')
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PRODUCER_DRAIN_REQUIRED'; END IF;
 -- Clean-start cutover cannot silently carry historical automatic messages.
 -- Preserve them for explicit disposition rather than deleting, replaying,
 -- or treating old operation keys as proof of V2 identity.
 IF EXISTS(SELECT 1 FROM public.notification_messages m
  WHERE m.automation_id IS NOT NULL AND m.event_type IS DISTINCT FROM 'invoice_issued')
 THEN RAISE EXCEPTION 'CB_A_LEGACY_MESSAGE_DISPOSITION_REQUIRED'; END IF;
 FOREACH signature IN ARRAY ARRAY[
 'public.powerhub_claim_unified_automation_run(bigint,bigint,bigint,text)',
 'public.powerhub_touch_unified_automation_run(bigint,bigint,text)',
 'public.powerhub_finish_unified_automation_run(bigint,bigint,text,text,integer,integer,integer,integer,text)'
 ] LOOP
  fn:=to_regprocedure(signature);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_LEGACY_PRODUCER_MISSING: %',signature; END IF;
  SELECT to_jsonb(p)-'prosrc',p.prosrc,pg_get_functiondef(p.oid)
   INTO STRICT prior_meta,old_body,old_def FROM pg_proc p WHERE p.oid=fn;
  IF (SELECT l.lanname FROM pg_proc p JOIN pg_language l ON l.oid=p.prolang WHERE p.oid=fn)<>'plpgsql'
     OR NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE')
     OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
      WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
     OR old_body IS NULL OR length(old_body)=0
     OR (length(old_def)-length(replace(old_def,old_body,'')))/length(old_body)<>1
  THEN RAISE EXCEPTION 'CB_A_LEGACY_PRODUCER_METADATA_OR_BODY_DRIFT: %',signature; END IF;
  EXECUTE replace(old_def,old_body,blocked_body);
  SELECT to_jsonb(p)-'prosrc' INTO STRICT next_meta FROM pg_proc p WHERE p.oid=fn AND p.prosrc=blocked_body;
  IF next_meta IS DISTINCT FROM prior_meta
  THEN RAISE EXCEPTION 'CB_A_LEGACY_PRODUCER_METADATA_CHANGED: %',signature; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_LEGACY_AUTOMATION_RPC_FENCE_INSTALLED contracts=3; disposable clean baseline only';
END $cutover$;

-- Fence direct automatic-message inserts as well as the retired run RPCs.
-- This is a clean-baseline compatibility gate, not an authorization boundary
-- against a compromised service-role credential. Manual and invoice-issued
-- producers keep their existing independent contracts.
ALTER TABLE public.notification_messages ADD COLUMN producer_attempt_id uuid;

CREATE FUNCTION public.powerhub_guard_unified_automation_insert_cba()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER
SET search_path=pg_catalog,public,pg_temp AS $guard$
DECLARE a public.powerhub_message_automations%ROWTYPE; occurrence text; expected_key text;
 old_protected boolean; new_protected boolean;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;
 IF TG_OP='UPDATE' THEN
  IF NEW.producer_attempt_id IS DISTINCT FROM OLD.producer_attempt_id
  THEN RAISE EXCEPTION 'AUTOMATION_PRODUCER_PROVENANCE_IMMUTABLE' USING ERRCODE='55000'; END IF;
  -- Updating a manual or invoice row must not introduce, remove, or rewrite
  -- the producer identity that the INSERT fence established. Delivery-only
  -- updates and ordinary payload fields remain available to existing workers.
  old_protected:=OLD.automation_id IS NOT NULL OR OLD.producer_attempt_id IS NOT NULL
    OR coalesce(OLD.operation_key,'') LIKE 'automation:%';
  new_protected:=NEW.automation_id IS NOT NULL OR NEW.producer_attempt_id IS NOT NULL
    OR coalesce(NEW.operation_key,'') LIKE 'automation:%';
  IF (old_protected OR new_protected) AND (
    NEW.tenant_id IS DISTINCT FROM OLD.tenant_id OR NEW.automation_id IS DISTINCT FROM OLD.automation_id
    OR NEW.event_type IS DISTINCT FROM OLD.event_type OR NEW.operation_key IS DISTINCT FROM OLD.operation_key
    OR NEW.channel IS DISTINCT FROM OLD.channel OR NEW.template_id IS DISTINCT FROM OLD.template_id
    OR (NEW.payload->'occurrenceKey') IS DISTINCT FROM (OLD.payload->'occurrenceKey')
    OR (NEW.payload->'automationId') IS DISTINCT FROM (OLD.payload->'automationId')
    OR (NEW.payload->'operationKey') IS DISTINCT FROM (OLD.payload->'operationKey'))
  THEN RAISE EXCEPTION 'AUTOMATION_PRODUCER_IDENTITY_IMMUTABLE' USING ERRCODE='55000'; END IF;
  -- V2 provenance also binds the destination and source. Preserve existing
  -- nullable FK/unconfirmed-payment behavior, but never permit reassignment
  -- to a different non-null source (including reattachment after detachment).
  IF OLD.producer_attempt_id IS NOT NULL AND (
     NEW.recipient IS DISTINCT FROM OLD.recipient
     OR (NEW.subscriber_id IS NOT NULL AND NEW.subscriber_id IS DISTINCT FROM OLD.subscriber_id)
     OR (NEW.invoice_id IS NOT NULL AND NEW.invoice_id IS DISTINCT FROM OLD.invoice_id)
     OR (NEW.payment_id IS NOT NULL AND NEW.payment_id IS DISTINCT FROM OLD.payment_id)
     OR NEW.send_type IS DISTINCT FROM OLD.send_type
     OR NEW.schedule_type IS DISTINCT FROM OLD.schedule_type)
  THEN RAISE EXCEPTION 'AUTOMATION_PRODUCER_SOURCE_IMMUTABLE' USING ERRCODE='55000'; END IF;
  RETURN NEW;
 END IF;
 IF NEW.event_type='invoice_issued' THEN
  IF NEW.producer_attempt_id IS NOT NULL OR (NEW.automation_id IS NOT NULL AND NOT EXISTS(
    SELECT 1 FROM public.powerhub_message_automations x WHERE x.id=NEW.automation_id
     AND x.tenant_id=NEW.tenant_id AND x.event_type='invoice_issued')) THEN
   RAISE EXCEPTION 'AUTOMATION_INVOICE_PRODUCER_SCOPE_MISMATCH' USING ERRCODE='55000';
  END IF;
  RETURN NEW;
 END IF;
 IF NEW.automation_id IS NULL AND coalesce(NEW.operation_key,'') NOT LIKE 'automation:%' THEN
  IF NEW.producer_attempt_id IS NOT NULL THEN
   RAISE EXCEPTION 'AUTOMATION_ATTEMPT_WITHOUT_AUTOMATION' USING ERRCODE='55000';
  END IF;
  RETURN NEW;
 END IF;
 IF NEW.automation_id IS NULL OR NEW.producer_attempt_id IS NULL
    OR jsonb_typeof(NEW.payload->'occurrenceKey') IS DISTINCT FROM 'string'
    OR coalesce(btrim(NEW.payload->>'occurrenceKey'),'')=''
    OR NEW.payload->>'automationId' IS DISTINCT FROM NEW.automation_id::text
    OR NEW.payload->>'operationKey' IS DISTINCT FROM NEW.operation_key
 THEN RAISE EXCEPTION 'AUTOMATION_LEGACY_DIRECT_INSERT_RETIRED' USING ERRCODE='55000'; END IF;
 SELECT * INTO a FROM public.powerhub_message_automations x
 WHERE x.id=NEW.automation_id AND x.tenant_id=NEW.tenant_id;
 IF NOT FOUND OR a.event_type='invoice_issued'
    OR NEW.event_type IS DISTINCT FROM (CASE WHEN a.event_type='subscriber_created' THEN 'subscriber_reference' ELSE a.event_type END)
    OR NEW.template_id IS DISTINCT FROM a.template_id
    OR NEW.channel IS DISTINCT FROM 'sms' OR NEW.status IS DISTINCT FROM 'pending'
    OR NOT EXISTS(SELECT 1 FROM public.subscribers s WHERE s.id=NEW.subscriber_id
       AND s.tenant_id=NEW.tenant_id AND s.site_id=a.site_id)
 THEN RAISE EXCEPTION 'AUTOMATION_DIRECT_INSERT_SCOPE_MISMATCH' USING ERRCODE='55000'; END IF;
 occurrence:=NEW.payload->>'occurrenceKey';
 PERFORM public.powerhub_require_automation_attempt_v2(NEW.tenant_id,a.site_id,a.id,occurrence,NEW.producer_attempt_id);
 -- An active attempt alone is not evidence of a valid source or operation.
 -- Mirror the queue's canonical key and source constraints for direct inserts.
 IF a.event_type='payment_received' THEN
  IF NEW.payment_id IS NULL THEN
   RAISE EXCEPTION 'AUTOMATION_DIRECT_PAYMENT_SOURCE_MISMATCH' USING ERRCODE='55000';
  END IF;
  expected_key:=format('automation:%s:payment:%s',a.id,NEW.payment_id);
 ELSIF a.event_type='invoice_overdue' THEN
  IF NEW.invoice_id IS NULL THEN
   RAISE EXCEPTION 'AUTOMATION_DIRECT_INVOICE_SOURCE_MISMATCH' USING ERRCODE='55000';
  END IF;
  expected_key:=format('automation:%s:invoice:%s:%s',a.id,NEW.invoice_id,
   CASE WHEN a.send_type='automatic' AND a.schedule_type='none' THEN 'eligible' ELSE occurrence END);
 ELSIF a.event_type='service_alert' THEN
  expected_key:=format('automation:%s:subscriber:%s:occurrence:%s',a.id,NEW.subscriber_id,occurrence);
 ELSIF a.event_type='subscriber_created' THEN
  expected_key:=format('automation:%s:subscriber:%s',a.id,NEW.subscriber_id);
 ELSE
  RAISE EXCEPTION 'AUTOMATION_DIRECT_EVENT_UNSUPPORTED' USING ERRCODE='55000';
 END IF;
 IF NEW.operation_key IS DISTINCT FROM expected_key
    OR jsonb_typeof(NEW.payload->'renderedText') IS DISTINCT FROM 'string'
    OR NEW.send_type IS DISTINCT FROM a.send_type OR NEW.schedule_type IS DISTINCT FROM a.schedule_type
    OR a.send_type NOT IN ('automatic','scheduled')
    OR (a.event_type<>'payment_received' AND NEW.payment_id IS NOT NULL)
    OR (a.event_type IN ('subscriber_created','service_alert') AND NEW.invoice_id IS NOT NULL)
    OR NOT EXISTS(SELECT 1 FROM public.powerhub_message_templates t WHERE t.id=a.template_id
     AND t.tenant_id=NEW.tenant_id AND t.is_active AND t.channel='sms')
    OR NOT EXISTS(SELECT 1 FROM public.subscribers s WHERE s.id=NEW.subscriber_id
     AND s.tenant_id=NEW.tenant_id AND s.site_id=a.site_id
     AND coalesce(s.phone,'') IS NOT DISTINCT FROM NEW.recipient)
 THEN RAISE EXCEPTION 'AUTOMATION_DIRECT_OPERATION_MISMATCH' USING ERRCODE='55000'; END IF;
 IF NEW.invoice_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.invoices i
  WHERE i.id=NEW.invoice_id AND i.tenant_id=NEW.tenant_id AND i.site_id=a.site_id
   AND i.subscriber_id=NEW.subscriber_id)
 THEN RAISE EXCEPTION 'AUTOMATION_DIRECT_INVOICE_SOURCE_MISMATCH' USING ERRCODE='55000'; END IF;
 -- The source can settle after its reminder was selected by the runner.
 -- Recheck underneath the invoice lock before a new queue record is visible.
 -- Applicable to both direct writes and the canonical page writer's insert.
 IF a.event_type='invoice_overdue' THEN
  PERFORM 1 FROM public.invoices i
   WHERE i.id=NEW.invoice_id AND i.tenant_id=NEW.tenant_id AND i.site_id=a.site_id
     AND i.subscriber_id=NEW.subscriber_id AND i.status IN ('issued','partially_paid','overdue')
     AND i.balance_due>0 AND i.due_date<=statement_timestamp() FOR SHARE OF i;
  IF NOT FOUND THEN
   RAISE EXCEPTION 'OVERDUE_INVOICE_NO_LONGER_ELIGIBLE' USING ERRCODE='55000';
  END IF;
 END IF;
 IF a.event_type='payment_received' THEN
  PERFORM 1 FROM public.payments p JOIN public.powerhub_payment_completion_targets_v2 t
   ON t.payment_id=p.id AND t.tenant_id=p.tenant_id AND t.site_id=p.site_id AND t.automation_id=a.id
   WHERE p.id=NEW.payment_id AND p.tenant_id=NEW.tenant_id AND p.site_id=a.site_id
    AND p.subscriber_id=NEW.subscriber_id AND p.invoice_id IS NOT DISTINCT FROM NEW.invoice_id
    AND p.status='completed' AND p.payment_purpose IS DISTINCT FROM 'security_deposit_refund' FOR SHARE OF p;
  IF NOT FOUND THEN RAISE EXCEPTION 'AUTOMATION_DIRECT_PAYMENT_SOURCE_MISMATCH' USING ERRCODE='55000'; END IF;
 END IF;
 RETURN NEW;
END $guard$;
REVOKE ALL ON FUNCTION public.powerhub_guard_unified_automation_insert_cba() FROM PUBLIC,anon,authenticated,service_role;
-- Trigger runs as the existing writer; no SECURITY DEFINER or privilege elevation.
CREATE TRIGGER powerhub_guard_unified_automation_insert_cba
BEFORE INSERT OR UPDATE OF producer_attempt_id,tenant_id,automation_id,event_type,operation_key,channel,template_id,payload,recipient,subscriber_id,invoice_id,payment_id,send_type,schedule_type ON public.notification_messages FOR EACH ROW
EXECUTE FUNCTION public.powerhub_guard_unified_automation_insert_cba();

DO $queue_provenance$
DECLARE fn oid:=to_regprocedure('public.powerhub_queue_automation_page_v2(bigint,bigint,bigint,text,uuid,bigint,jsonb)');
 original text; expected text; prior_meta jsonb; next_meta jsonb;
 replay_anchor text := 'IF m.subscriber_id IS DISTINCT FROM v_sub OR m.invoice_id IS DISTINCT FROM v_invoice';
 old_anchor text:=$a$scheduled_at,send_type,schedule_type,template_id,automation_id,operation_key,payload,payment_id)
  VALUES(p_tenant_id,v_sub,v_invoice,'sms',v_event,coalesce(v_phone,''),'pending',
   (r->>'scheduled_at')::timestamptz,a.send_type,a.schedule_type,a.template_id,a.id,v_key,v_payload,
   CASE WHEN a.event_type='payment_received' THEN v_payment ELSE NULL END);$a$;
 new_anchor text:=$a$scheduled_at,send_type,schedule_type,template_id,automation_id,operation_key,payload,payment_id,producer_attempt_id)
  VALUES(p_tenant_id,v_sub,v_invoice,'sms',v_event,coalesce(v_phone,''),'pending',
   (r->>'scheduled_at')::timestamptz,a.send_type,a.schedule_type,a.template_id,a.id,v_key,v_payload,
   CASE WHEN a.event_type='payment_received' THEN v_payment ELSE NULL END,p_attempt_id);$a$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable queue provenance only'; END IF;
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT prior_meta,original FROM pg_proc p WHERE p.oid=fn;
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_QUEUE_PRODUCER_PROVENANCE_ANCHOR_DRIFT'; END IF;
 IF (length(original)-length(replace(original,replay_anchor,'')))/length(replay_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_QUEUE_REPLAY_PROVENANCE_ANCHOR_DRIFT'; END IF;
 expected:=replace(replace(original,old_anchor,new_anchor),replay_anchor,
   replace(replay_anchor,'IF m.subscriber_id','IF m.producer_attempt_id IS NULL OR m.subscriber_id'));
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT next_meta FROM pg_proc p WHERE p.oid=fn;
 IF prior_meta IS DISTINCT FROM next_meta OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_QUEUE_PRODUCER_PROVENANCE_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_DIRECT_AUTOMATION_INSERT_FENCE_INSTALL_PASS; original queue ACL and identity retained; no live cutover';
END $queue_provenance$;

-- The database page readers must apply the same policy as server read-back:
-- an unfenced historical row cannot hide work from a later occurrence.
DO $page_provenance$
DECLARE signature text; fn oid; original text; expected text; before_meta jsonb; after_meta jsonb;
 anchor text:='AND m.id>0';
 replacement text:='AND m.producer_attempt_id IS NOT NULL AND m.id>0';
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable page provenance only'; END IF;
 FOREACH signature IN ARRAY ARRAY[
  'public.powerhub_payment_completion_page_v2(bigint,bigint,bigint,text,bigint)',
  'public.powerhub_subscriber_creation_page_v2(bigint,bigint,bigint,text,timestamptz,bigint)'
 ] LOOP
  fn:=to_regprocedure(signature);
  SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_meta,original FROM pg_proc p WHERE p.oid=fn;
  IF (length(original)-length(replace(original,anchor,'')))/length(anchor)<>1
    OR position(replacement IN original)>0
  THEN RAISE EXCEPTION 'CB_A_PAGE_REPLAY_PROVENANCE_ANCHOR_DRIFT: %',signature; END IF;
  expected:=replace(original,anchor,replacement);
  EXECUTE expected;
  SELECT to_jsonb(p)-'prosrc' INTO STRICT after_meta FROM pg_proc p WHERE p.oid=fn;
  IF before_meta IS DISTINCT FROM after_meta OR pg_get_functiondef(fn) IS DISTINCT FROM expected
  THEN RAISE EXCEPTION 'CB_A_PAGE_REPLAY_PROVENANCE_METADATA_DRIFT: %',signature; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_DATABASE_AUTOMATION_REPLAY_FENCE_INSTALL_PASS; two page readers plus queue; ACL unchanged';
END $page_provenance$;
COMMIT;
