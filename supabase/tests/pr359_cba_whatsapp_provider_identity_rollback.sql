-- Non-authorizing experiment on the restored callback fixture. No provider request.
BEGIN;
SET LOCAL lock_timeout='2s';
SELECT set_config('cba.test.whatsapp_provider_identity_fixture', :'callback_row', true);
DO $control$
DECLARE
 existing public.notification_messages%ROWTYPE;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_WHATSAPP_PROVIDER_IDENTITY_DISPOSABLE_ONLY'; END IF;
 SELECT * INTO STRICT existing FROM public.notification_messages
 WHERE id=current_setting('cba.test.whatsapp_provider_identity_fixture')::bigint
   AND provider_message_id='cba-lane-parent-row-20261225' AND channel='whatsapp' AND status='submitted';
 -- A duplicate is reachable in the current schema. Roll back the control only.
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,site_id,channel,event_type,recipient,status,provider_message_id)
  VALUES(existing.tenant_id,existing.site_id,'whatsapp','manual','fixture-only','submitted',existing.provider_message_id);
  RAISE EXCEPTION USING ERRCODE='CBP01', MESSAGE='rollback control duplicate';
 EXCEPTION WHEN SQLSTATE 'CBP01' THEN NULL;
 END;
END $control$;
CREATE UNIQUE INDEX cba_whatsapp_provider_identity_rollback_idx
ON public.notification_messages(tenant_id,provider_message_id)
WHERE channel='whatsapp' AND provider_message_id IS NOT NULL;
DO $alternate_scope$
DECLARE existing public.notification_messages%ROWTYPE;
BEGIN
 SELECT * INTO STRICT existing FROM public.notification_messages
 WHERE id=current_setting('cba.test.whatsapp_provider_identity_fixture')::bigint;
 INSERT INTO public.tenants(id,name,slug,package_code)
 SELECT 80100000000000,'CB-A WhatsApp Identity','cba-wa-identity-alternate',package_code
 FROM public.tenants WHERE id=existing.tenant_id;
 INSERT INTO public.sites(id,tenant_id,name,code)
 VALUES(80100000000001,80100000000000,'CB-A WhatsApp Identity','cba-wa-identity');
END $alternate_scope$;
SET LOCAL ROLE service_role;
DO $exercise$
DECLARE existing public.notification_messages%ROWTYPE;
 affected bigint; violated text;
BEGIN
 SELECT * INTO STRICT existing FROM public.notification_messages
 WHERE id=current_setting('cba.test.whatsapp_provider_identity_fixture')::bigint;
 BEGIN
  INSERT INTO public.notification_messages(tenant_id,site_id,channel,event_type,recipient,status,provider_message_id)
  VALUES(existing.tenant_id,existing.site_id,'whatsapp','manual','fixture-only','submitted',existing.provider_message_id);
  RAISE EXCEPTION 'CB_A_WHATSAPP_PROVIDER_IDENTITY_DUPLICATE_WAS_STORED';
 EXCEPTION WHEN unique_violation THEN
  GET STACKED DIAGNOSTICS violated = CONSTRAINT_NAME;
  IF violated IS DISTINCT FROM 'cba_whatsapp_provider_identity_rollback_idx' THEN RAISE; END IF;
 END;
 INSERT INTO public.notification_messages(tenant_id,site_id,channel,event_type,recipient,status,provider_message_id)
 VALUES(80100000000000,80100000000001,'whatsapp','manual','fixture-only','submitted',existing.provider_message_id),
       (existing.tenant_id,existing.site_id,'sms','manual','fixture-only','submitted',existing.provider_message_id),
       (existing.tenant_id,existing.site_id,'whatsapp','manual','fixture-only','pending',NULL),
       (existing.tenant_id,existing.site_id,'whatsapp','manual','fixture-only','pending',NULL);
 UPDATE public.notification_messages SET status='delivered'
 WHERE tenant_id=existing.tenant_id AND channel='whatsapp'
 AND provider_message_id=existing.provider_message_id AND status IN ('pending','processing','submitted','failed');
 GET DIAGNOSTICS affected=ROW_COUNT;
 IF affected<>1 OR (SELECT count(*) FROM public.notification_messages
   WHERE provider_message_id=existing.provider_message_id AND status='submitted'
     AND (tenant_id=80100000000000 OR channel='sms'))<>2
 THEN RAISE EXCEPTION 'CB_A_WHATSAPP_PROVIDER_IDENTITY_WRONG_STATUS_SCOPE'; END IF;
END $exercise$;
ROLLBACK;
DO $rolled_back$
BEGIN
 IF to_regclass('public.cba_whatsapp_provider_identity_rollback_idx') IS NOT NULL
    OR EXISTS(SELECT FROM public.tenants WHERE id=80100000000000)
    OR (SELECT count(*) FROM public.notification_messages
        WHERE provider_message_id='cba-lane-parent-row-20261225' AND status='submitted' AND channel='whatsapp')<>1
 THEN RAISE EXCEPTION 'CB_A_WHATSAPP_PROVIDER_IDENTITY_ROLLBACK_FAILED'; END IF;
 RAISE NOTICE 'PR359_CBA_WHATSAPP_PROVIDER_IDENTITY_ROLLBACK_PASS; duplicate rejected; other tenant and SMS unchanged; no provider';
END $rolled_back$;
