-- Disposable rehearsal only. Never run against a hosted database.
BEGIN;
DO $fixture$
BEGIN
 IF current_database()<>'ph_reuse_worker_inventory'
 OR inet_server_addr() IS DISTINCT FROM inet '127.0.0.1' THEN
  RAISE EXCEPTION 'WHATSAPP_PROVIDER_UNIQUENESS_FIXTURE_REQUIRED';
 END IF;
 IF EXISTS(SELECT FROM public.notification_messages) THEN
  RAISE EXCEPTION 'WHATSAPP_PROVIDER_UNIQUENESS_FIXTURE_REQUIRED';
 END IF;
END
$fixture$;
SET LOCAL lock_timeout='2s';
SET LOCAL statement_timeout='5s';
INSERT INTO public.notification_messages(status,tenant_id,channel,provider_message_id) VALUES
 ('sent',1,'whatsapp','exact-provider-id'),('submitted',1,'whatsapp','exact-provider-id');
DO $collision$
BEGIN
 BEGIN
  CREATE UNIQUE INDEX ph_fixture_whatsapp_provider_id_unique
   ON public.notification_messages (tenant_id,provider_message_id)
   WHERE channel='whatsapp' AND provider_message_id IS NOT NULL AND btrim(provider_message_id::text)<>'';
  RAISE EXCEPTION 'EXISTING_CORRELATION_COLLISION_ALLOWED';
 EXCEPTION WHEN unique_violation THEN NULL;
 END;
 IF to_regclass('public.ph_fixture_whatsapp_provider_id_unique') IS NOT NULL
 OR (SELECT count(*) FROM public.notification_messages)<>2 THEN
  RAISE EXCEPTION 'FAILED_INDEX_INSTALL_CHANGED_EXISTING_ROWS';
 END IF;
END
$collision$;
DELETE FROM public.notification_messages WHERE status='submitted';
CREATE UNIQUE INDEX ph_fixture_whatsapp_provider_id_unique
 ON public.notification_messages (tenant_id,provider_message_id)
 WHERE channel='whatsapp' AND provider_message_id IS NOT NULL AND btrim(provider_message_id::text)<>'';
INSERT INTO public.notification_messages(status,tenant_id,channel,provider_message_id) VALUES
 ('sent',2,'whatsapp','exact-provider-id'),('sent',1,'sms','exact-provider-id'),
 ('pending',1,'whatsapp',NULL),('pending',1,'whatsapp',NULL);
DO $scoped$
DECLARE updated_rows int;
BEGIN
 BEGIN
  INSERT INTO public.notification_messages(status,tenant_id,channel,provider_message_id)
  VALUES ('sent',1,'whatsapp','exact-provider-id');
  RAISE EXCEPTION 'NEW_CORRELATION_COLLISION_ALLOWED';
 EXCEPTION WHEN unique_violation THEN NULL;
 END;
 BEGIN
  UPDATE public.notification_messages SET provider_message_id='exact-provider-id'
  WHERE tenant_id=1 AND channel='whatsapp' AND provider_message_id IS NULL;
  RAISE EXCEPTION 'LATE_ID_ASSIGNMENT_COLLISION_ALLOWED';
 EXCEPTION WHEN unique_violation THEN NULL;
 END;
 UPDATE public.notification_messages SET status='delivered'
 WHERE tenant_id=1 AND channel='whatsapp' AND provider_message_id='exact-provider-id' AND status='sent';
 GET DIAGNOSTICS updated_rows=ROW_COUNT;
 IF updated_rows<>1 OR (SELECT count(*) FROM public.notification_messages WHERE status='sent')<>2
 OR (SELECT count(*) FROM public.notification_messages WHERE provider_message_id IS NULL)<>2 THEN
  RAISE EXCEPTION 'SCOPED_STATUS_CHANGE_MISMATCH';
 END IF;
END
$scoped$;
ROLLBACK;
DO $rolled_back$
BEGIN
 IF to_regclass('public.ph_fixture_whatsapp_provider_id_unique') IS NOT NULL
 OR EXISTS(SELECT FROM public.notification_messages) THEN
  RAISE EXCEPTION 'WHATSAPP_UNIQUENESS_FIXTURE_NOT_ROLLED_BACK';
 END IF;
END
$rolled_back$;
SELECT 'POWERHUB_WHATSAPP_PROVIDER_UNIQUENESS_PASS conflicting_existing_rows_retained=true late_assignment_denied=true scoped_callback_single_row=true hosted_install=false sends=0';
