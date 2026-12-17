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
COMMIT;
