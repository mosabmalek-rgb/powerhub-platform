-- Candidate-only restoration of restrictive Staging ACL verified 2026-12-17.
-- No new grants, owner changes or RLS changes.
BEGIN;
DO $guard$ BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres' THEN
  RAISE EXCEPTION 'CB-A ACL correction requires disposable composition clone';
 END IF;
END $guard$;
REVOKE ALL PRIVILEGES ON TABLE public.invoice_share_links,
 public.messaging_schedule_runs,
 public.notification_messages,
 public.platform_settings,
 public.platform_sms_fallback_providers,
 public.platform_tweetsms_accounts,
 public.platform_tweetsms_balance_alerts,
 public.tenant_invoice_message_templates,
 public.tenant_payment_receipt_message_templates,
 public.tenant_tweetsms_accounts FROM PUBLIC, anon, authenticated;
REVOKE ALL PRIVILEGES ON FUNCTION public.powerhub_create_generator(bigint,bigint,bigint,text,text,text,numeric,text,text) FROM PUBLIC, anon, authenticated;
REVOKE ALL PRIVILEGES ON FUNCTION public.powerhub_update_generator(bigint,bigint,bigint,bigint,text,numeric,numeric,numeric,text,timestamp with time zone,text) FROM PUBLIC, anon, authenticated;
-- The adopted five-field staff lifecycle remains intact; only remove
-- unnecessary owner execution. The historical three-field body is not restored.
SET LOCAL search_path TO pg_catalog, public;
DO $staff_guard$
DECLARE p oid:=to_regprocedure('public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamp with time zone,timestamp with time zone,boolean)');
BEGIN
 IF p IS NULL OR NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid=p AND prosecdef
  AND pg_get_userbyid(proowner)='postgres'
  AND encode(extensions.digest(pg_get_functiondef(oid),'sha256'),'hex')='262e639512c987fb458c4f9a02bbd99400098c50cec05857c97d12533160852d')
 THEN RAISE EXCEPTION 'CB-A staff status source changed; review required'; END IF;
END $staff_guard$;
ALTER FUNCTION public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamp with time zone,timestamp with time zone,boolean) SECURITY INVOKER;
COMMIT;
