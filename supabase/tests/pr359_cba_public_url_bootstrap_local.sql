-- Explicit environment-specific bootstrap. No real URL may be used by this
-- disposable acceptance installer; no external request or message delivery.
BEGIN;
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR pg_is_in_recovery() OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 THEN RAISE EXCEPTION 'CB_A_PUBLIC_URL_DISPOSABLE_ONLY'; END IF;
END $guard$;
SELECT set_config('powerhub.cba_public_base_url', :'cba_public_base_url', true);
DO $install$
DECLARE v text:=current_setting('powerhub.cba_public_base_url'); stored jsonb;
BEGIN
 IF v !~ '^https://[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.invalid$'
 THEN RAISE EXCEPTION 'CB_A_PUBLIC_URL_TEST_ORIGIN_REQUIRED'; END IF;
 INSERT INTO public.platform_settings(setting_key,is_enabled,value,message)
 VALUES('powerhub_public_url',true,jsonb_build_object('baseUrl',v),'Disposable environment URL; no delivery')
 ON CONFLICT(setting_key) DO NOTHING;
 SELECT to_jsonb(p) INTO STRICT stored FROM public.platform_settings p WHERE p.setting_key='powerhub_public_url';
 IF stored->'value' IS DISTINCT FROM jsonb_build_object('baseUrl',v)
 OR (stored->>'is_enabled')::boolean IS DISTINCT FROM true
 OR stored->>'message' IS DISTINCT FROM 'Disposable environment URL; no delivery'
 OR stored->>'updated_by_user_id' IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_PUBLIC_URL_BOOTSTRAP_CONFLICT'; END IF;
END $install$;
SET LOCAL ROLE service_role;
DO $runtime$
DECLARE expected text:=current_setting('powerhub.cba_public_base_url');
BEGIN
 IF public.powerhub_public_base_url() IS DISTINCT FROM expected
 OR public.powerhub_invoice_public_base_url() IS DISTINCT FROM expected
 OR public.powerhub_payment_public_base_url() IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_PUBLIC_URL_RUNTIME_MISMATCH'; END IF;
END $runtime$;
RESET ROLE;
COMMIT;
