-- Synthetic pre-capture payment, in the local disposable restore only.
BEGIN;
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_LEGACY_WINDOW_DISPOSABLE_ONLY'; END IF;
END $guard$;
SELECT t.id AS cba_legacy_tenant_id,s.id AS cba_legacy_site_id,a.id AS cba_legacy_automation_id,
  (SELECT id FROM public.users WHERE email='cba-a2-vis@example.invalid') AS legacy_actor,
  (SELECT id FROM public.company_accounts WHERE tenant_id=t.id AND name='CB-A receipt cash') AS legacy_account,
  (SELECT id FROM public.subscribers WHERE tenant_id=t.id AND site_id=s.id AND phone='0000000122') AS legacy_subscriber
FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
WHERE t.slug='cba-a2-vis-fixture' AND a.name='CB-A automatic payment' \gset
ALTER TABLE public.payments DISABLE TRIGGER powerhub_capture_payment_completion_v2;
SELECT payment_id AS legacy_payment
FROM public.powerhub_create_payment(:cba_legacy_tenant_id,:cba_legacy_site_id,:legacy_actor,:legacy_subscriber,
 NULL,'CBA-LEGACY-PAYMENT-WINDOW',4,'cash',:legacy_account,NULL,NULL,NULL,NULL,NULL,NULL,gen_random_uuid()) \gset
ALTER TABLE public.payments ENABLE TRIGGER powerhub_capture_payment_completion_v2;
UPDATE public.payments SET created_at='2001-01-01T00:00:00Z' WHERE id=:legacy_payment;
\set cba_legacy_start_utc '2001-01-01T00:00:00Z'
\set cba_legacy_end_utc '2001-01-01T00:00:01Z'
CREATE TEMP VIEW legacy_gap AS
-- @CBA_LEGACY_PAYMENT_WINDOW_QUERY@
\set cba_legacy_start_utc '2000-12-31T23:59:59Z'
\set cba_legacy_end_utc '2001-01-01T00:00:00Z'
CREATE TEMP VIEW legacy_upper_excluded AS
-- @CBA_LEGACY_PAYMENT_WINDOW_QUERY@
\set cba_legacy_start_utc '2001-01-01T00:00:00Z'
\set cba_legacy_end_utc '2001-01-01T00:00:00Z'
CREATE TEMP VIEW legacy_empty_window AS
-- @CBA_LEGACY_PAYMENT_WINDOW_QUERY@
\set cba_legacy_end_utc '2001-02-30T00:00:01Z'
CREATE TEMP VIEW legacy_invalid_window AS
-- @CBA_LEGACY_PAYMENT_WINDOW_QUERY@
\set cba_legacy_end_utc '2001-01-01T00:00:01Z'
\set cba_legacy_site_id -1
CREATE TEMP VIEW legacy_wrong_scope AS
-- @CBA_LEGACY_PAYMENT_WINDOW_QUERY@
DO $proof$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_gap WHERE missing_event=1 AND exact_legacy_terminal_evidence=0
   AND disposition='LEGACY_PAYMENT_SOURCE_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 OR NOT EXISTS (SELECT 1 FROM legacy_upper_excluded WHERE missing_event=0
   AND disposition='NO_EVENT_GAP_OBSERVED_IN_SUPPLIED_WINDOW' AND NOT cutover_authorized)
 OR NOT EXISTS (SELECT 1 FROM legacy_empty_window WHERE missing_event=0
   AND disposition='LEGACY_PAYMENT_WINDOW_UNVERIFIED' AND NOT cutover_authorized)
 OR NOT EXISTS (SELECT 1 FROM legacy_invalid_window WHERE missing_event=0
   AND disposition='LEGACY_PAYMENT_WINDOW_UNVERIFIED' AND NOT cutover_authorized)
 OR NOT EXISTS (SELECT 1 FROM legacy_wrong_scope WHERE missing_event=0
   AND disposition='LEGACY_PAYMENT_SCOPE_UNVERIFIED' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_WINDOW_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_LEGACY_PAYMENT_WINDOW_PASS source_gap=true upper_excluded=true empty_and_invalid_denied=true scope_mismatch_denied=true cutover_authorized=false';
END $proof$;
ROLLBACK;
