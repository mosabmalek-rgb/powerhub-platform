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
\set cba_legacy_end_utc '9999-01-01T00:00:01Z'
CREATE TEMP VIEW legacy_future_window AS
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
 OR NOT EXISTS (SELECT 1 FROM legacy_future_window WHERE missing_event=0
   AND disposition='LEGACY_PAYMENT_WINDOW_UNVERIFIED' AND NOT cutover_authorized)
 OR NOT EXISTS (SELECT 1 FROM legacy_wrong_scope WHERE missing_event=0
   AND disposition='LEGACY_PAYMENT_SCOPE_UNVERIFIED' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_WINDOW_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_LEGACY_PAYMENT_WINDOW_PASS source_gap=true upper_excluded=true empty_and_invalid_denied=true scope_mismatch_denied=true cutover_authorized=false';
END $proof$;
\echo PR359_CBA_LEGACY_FUTURE_WINDOW_DENIED_PASS snapshot_cutoff=true cutover_authorized=false
-- Rehearse rows that predate the producer fence. These are synthetic rows
-- in the rollback-only fixture, never messages queued through the application.
SAVEPOINT legacy_message_fixture;
SELECT tenant_id AS cba_legacy_tenant_id,site_id AS cba_legacy_site_id,
       automation_id AS cba_legacy_automation_id FROM legacy_gap \gset
-- A role that can query every source can still see an RLS-filtered snapshot.
-- These temporary fixture grants only live inside the guarded rollback clone.
SAVEPOINT filtered_visibility;
GRANT SELECT ON public.powerhub_message_automations,public.payments,public.subscribers,
 public.powerhub_payment_completion_events_v2,public.powerhub_payment_completion_targets_v2,
 public.notification_messages,public.powerhub_message_automation_runs TO authenticated;
GRANT SELECT ON public.tenants,public.invoices TO authenticated;
\set cba_preflight_tenant_id :cba_legacy_tenant_id
SET LOCAL ROLE authenticated;
CREATE TEMP VIEW cutover_filtered_visibility AS
-- @CBA_REFUND_EVENT_PREFLIGHT_QUERY@
DO $filtered_cutover_visibility$
BEGIN
 IF (SELECT count(*) FROM cutover_filtered_visibility) <> 1
 OR NOT EXISTS (SELECT 1 FROM cutover_filtered_visibility
    WHERE disposition='PREFLIGHT_SOURCE_VISIBILITY_UNVERIFIED'
      AND automation_id IS NULL AND legacy_processing IS NULL
      AND legacy_processing_expired IS NULL AND legacy_terminal IS NULL
      AND v2_processing IS NULL AND v2_processing_expired IS NULL
      AND v2_processing_missing_lease IS NULL AND unfenced_messages IS NULL
      AND unfenced_provider_started IS NULL AND fenced_messages IS NULL AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_CUTOVER_PREFLIGHT_FILTERED_SNAPSHOT_FALSE_COVERAGE'; END IF;
END $filtered_cutover_visibility$;
CREATE TEMP VIEW legacy_filtered_visibility AS
-- @CBA_LEGACY_PAYMENT_WINDOW_QUERY@
DO $filtered_visibility$
BEGIN
 IF NOT row_security_active('public.payments'::regclass)
 OR NOT EXISTS (SELECT 1 FROM legacy_filtered_visibility
    WHERE disposition='LEGACY_PAYMENT_SOURCE_VISIBILITY_UNVERIFIED'
      AND missing_event IS NULL AND exact_legacy_terminal_evidence IS NULL
      AND refund_receipt_anomalies IS NULL AND ambiguous_legacy_receipts IS NULL AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_FILTERED_SNAPSHOT_FALSE_COVERAGE'; END IF;
END $filtered_visibility$;
RESET ROLE;
ROLLBACK TO SAVEPOINT filtered_visibility;
\echo PR359_CBA_LEGACY_PAYMENT_SOURCE_VISIBILITY_PASS filtered_counts_unverified=true cutover_authorized=false
ALTER TABLE public.notification_messages DISABLE TRIGGER powerhub_guard_unified_automation_insert_cba;
INSERT INTO public.notification_messages(tenant_id,subscriber_id,channel,event_type,recipient,status,
  send_type,schedule_type,template_id,automation_id,operation_key,payload,provider_message_id,created_at)
SELECT a.tenant_id,:legacy_subscriber,'sms','payment_received','0000000000','delivered',
  a.send_type,a.schedule_type,a.template_id,a.id,op,
  jsonb_build_object('operationKey',op,'automationId',a.id,'occurrenceKey','fixture-occurrence','renderedText','fixture'),
  'fixture-local-only',transaction_timestamp()
FROM public.powerhub_message_automations a
CROSS JOIN LATERAL (SELECT format('automation:%s:payment:%s',a.id,:legacy_payment) AS op) k
WHERE a.tenant_id=:cba_legacy_tenant_id AND a.site_id=:cba_legacy_site_id AND a.id=:cba_legacy_automation_id
RETURNING id AS legacy_message_id \gset
ALTER TABLE public.notification_messages ENABLE TRIGGER powerhub_guard_unified_automation_insert_cba;
-- A delivered row is still reviewable, but without its exact legacy
-- occurrence it cannot establish source provenance. Another run is not enough.
INSERT INTO public.powerhub_message_automation_runs
 (tenant_id,site_id,automation_id,occurrence_key,status,requested,queued,started_at,finished_at,lease_until)
VALUES (:cba_legacy_tenant_id,:cba_legacy_site_id,:cba_legacy_automation_id,
 'fixture-other-occurrence','completed',1,1,transaction_timestamp(),transaction_timestamp(),transaction_timestamp());
DO $terminal_without_run$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_gap WHERE missing_event=1 AND exact_legacy_terminal_evidence=0
   AND disposition='LEGACY_PAYMENT_SOURCE_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_WRONG_RUN_FALSE_RECONCILIATION'; END IF;
END $terminal_without_run$;

SAVEPOINT premature_exact_run;
INSERT INTO public.powerhub_message_automation_runs
 (tenant_id,site_id,automation_id,occurrence_key,status,requested,queued,started_at,finished_at,lease_until)
VALUES (:cba_legacy_tenant_id,:cba_legacy_site_id,:cba_legacy_automation_id,
 'fixture-occurrence','completed',1,1,'2000-12-31T23:59:58Z','2000-12-31T23:59:59Z','2000-12-31T23:59:59Z');
DO $premature_run$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_gap WHERE missing_event=1 AND exact_legacy_terminal_evidence=0
   AND disposition='LEGACY_PAYMENT_SOURCE_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_PREMATURE_RUN_FALSE_CUSTODY'; END IF;
END $premature_run$;
ROLLBACK TO SAVEPOINT premature_exact_run;
\echo PR359_CBA_LEGACY_PREMATURE_RUN_DENIED_PASS exact_occurrence_finished_before_payment=true cutover_authorized=false

SAVEPOINT unsupported_exact_run;
INSERT INTO public.powerhub_message_automation_runs
 (tenant_id,site_id,automation_id,occurrence_key,status,requested,queued,started_at,finished_at,lease_until)
VALUES (:cba_legacy_tenant_id,:cba_legacy_site_id,:cba_legacy_automation_id,
 'fixture-occurrence','skipped',0,0,transaction_timestamp(),transaction_timestamp(),transaction_timestamp());
DO $empty_run$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_gap WHERE missing_event=1 AND exact_legacy_terminal_evidence=0
   AND disposition='LEGACY_PAYMENT_SOURCE_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_EMPTY_RUN_FALSE_CUSTODY'; END IF;
END $empty_run$;
ROLLBACK TO SAVEPOINT unsupported_exact_run;
SAVEPOINT partial_failed_exact_run;
INSERT INTO public.powerhub_message_automation_runs
 (tenant_id,site_id,automation_id,occurrence_key,status,requested,queued,failed,started_at,finished_at,lease_until)
VALUES (:cba_legacy_tenant_id,:cba_legacy_site_id,:cba_legacy_automation_id,
 'fixture-occurrence','failed',2,1,1,transaction_timestamp(),transaction_timestamp(),transaction_timestamp());
DO $partial_run$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_gap WHERE missing_event=1 AND exact_legacy_terminal_evidence=1
   AND disposition='LEGACY_PAYMENT_TERMINAL_EVIDENCE_REQUIRES_REVIEW' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_PARTIAL_FAILED_RUN_EVIDENCE_LOST'; END IF;
END $partial_run$;
ROLLBACK TO SAVEPOINT partial_failed_exact_run;
\echo PR359_CBA_LEGACY_TERMINAL_RUN_CUSTODY_PASS skipped_exact_run_unverified=true finalized_partial_failed_run_review_only=true cutover_authorized=false
INSERT INTO public.powerhub_message_automation_runs
 (tenant_id,site_id,automation_id,occurrence_key,status,requested,queued,started_at,finished_at,lease_until)
VALUES (:cba_legacy_tenant_id,:cba_legacy_site_id,:cba_legacy_automation_id,
 'fixture-occurrence','completed',1,1,transaction_timestamp(),transaction_timestamp(),transaction_timestamp());
DO $terminal$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_gap WHERE missing_event=1 AND exact_legacy_terminal_evidence=1
   AND disposition='LEGACY_PAYMENT_TERMINAL_EVIDENCE_REQUIRES_REVIEW' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_TERMINAL_EVIDENCE_MISMATCH'; END IF;
END $terminal$;
\echo PR359_CBA_LEGACY_TERMINAL_RUN_SCOPE_PASS wrong_occurrence_unverified=true exact_legacy_run_required=true cutover_authorized=false
SAVEPOINT impossible_receipt_time;
UPDATE public.notification_messages SET created_at='2000-12-31T23:59:59Z' WHERE id=:legacy_message_id;
DO $receipt_before_payment$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_gap WHERE missing_event=1 AND exact_legacy_terminal_evidence=0
   AND disposition='LEGACY_PAYMENT_SOURCE_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_RECEIPT_PREDATES_PAYMENT_FALSE_CUSTODY'; END IF;
END $receipt_before_payment$;
UPDATE public.notification_messages SET created_at=transaction_timestamp()-interval '1 second' WHERE id=:legacy_message_id;
DO $receipt_before_claim$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_gap WHERE missing_event=1 AND exact_legacy_terminal_evidence=0
   AND disposition='LEGACY_PAYMENT_SOURCE_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_RECEIPT_PREDATES_RUN_FALSE_CUSTODY'; END IF;
END $receipt_before_claim$;
UPDATE public.notification_messages
 SET created_at=transaction_timestamp()+interval '1 second' WHERE id=:legacy_message_id;
DO $receipt_after_finish$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_gap WHERE missing_event=1 AND exact_legacy_terminal_evidence=0
   AND disposition='LEGACY_PAYMENT_SOURCE_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_RECEIPT_AFTER_RUN_FALSE_CUSTODY'; END IF;
END $receipt_after_finish$;
ROLLBACK TO SAVEPOINT impossible_receipt_time;
\echo PR359_CBA_LEGACY_RECEIPT_TIME_ORDER_PASS before_payment_denied=true after_run_denied=true cutover_authorized=false
\echo PR359_CBA_LEGACY_RECEIPT_BEFORE_RUN_DENIED_PASS after_payment=true before_run_claim=true cutover_authorized=false
SAVEPOINT shared_provider_receipt;
INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient,status,provider_message_id)
VALUES (:cba_legacy_tenant_id,'whatsapp','manual','fixture-only','submitted','fixture-local-only');
DO $other_channel$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_gap WHERE exact_legacy_terminal_evidence=1 AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_SMS_PROVIDER_EVIDENCE_CROSSED_CHANNEL'; END IF;
END $other_channel$;
-- A second SMS claim makes attribution uncertain even when not terminal.
INSERT INTO public.notification_messages(tenant_id,channel,event_type,recipient,status,provider_message_id)
VALUES (:cba_legacy_tenant_id,'sms','manual','fixture-only','submitted','fixture-local-only');
DO $shared_provider$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_gap WHERE missing_event=1 AND exact_legacy_terminal_evidence=0
   AND disposition='LEGACY_PAYMENT_SOURCE_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_SMS_PROVIDER_EVIDENCE_NONEXCLUSIVE'; END IF;
END $shared_provider$;
ROLLBACK TO SAVEPOINT shared_provider_receipt;
\echo PR359_CBA_LEGACY_PROVIDER_RECEIPT_COLLISION_PASS same_channel_denied=true other_channel_unaffected=true cutover_authorized=false
SAVEPOINT shadow_legacy_message;
ALTER TABLE public.notification_messages DISABLE TRIGGER powerhub_guard_unified_automation_insert_cba;
INSERT INTO public.notification_messages(tenant_id,subscriber_id,channel,event_type,recipient,status,
  send_type,schedule_type,template_id,automation_id,payload,provider_message_id)
SELECT tenant_id,subscriber_id,channel,event_type,recipient,status,
  send_type,schedule_type,template_id,automation_id,payload,'fixture-shadow-local-only'
FROM public.notification_messages WHERE id=:legacy_message_id;
ALTER TABLE public.notification_messages ENABLE TRIGGER powerhub_guard_unified_automation_insert_cba;
DO $ambiguous$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_gap WHERE missing_event=1 AND exact_legacy_terminal_evidence=0
   AND ambiguous_legacy_receipts=1 AND disposition='LEGACY_PAYMENT_DUPLICATE_RECEIPT_REQUIRES_REVIEW'
   AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_SHADOW_RECEIPT_FALSE_RECONCILIATION'; END IF;
END $ambiguous$;
ROLLBACK TO SAVEPOINT shadow_legacy_message;
DO $unambiguous_again$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_gap WHERE missing_event=1 AND exact_legacy_terminal_evidence=1
    AND ambiguous_legacy_receipts=0 AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_SHADOW_RECEIPT_ROLLBACK_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_LEGACY_PAYMENT_SHADOW_RECEIPT_PASS json_only_collision_blocks_exact_evidence=true no_provider_call=true cutover_authorized=false';
END $unambiguous_again$;
ALTER TABLE public.notification_messages DISABLE TRIGGER powerhub_guard_unified_automation_insert_cba;
UPDATE public.notification_messages
SET payload=jsonb_set(payload,'{operationKey}','"other-operation"')
WHERE id=:legacy_message_id;
ALTER TABLE public.notification_messages ENABLE TRIGGER powerhub_guard_unified_automation_insert_cba;
DO $mismatch$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_gap WHERE missing_event=1 AND exact_legacy_terminal_evidence=0
   AND disposition='LEGACY_PAYMENT_SOURCE_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_WRONG_PAYLOAD_FALSE_RECONCILIATION'; END IF;
END $mismatch$;
ROLLBACK TO SAVEPOINT legacy_message_fixture;
DO $after$
BEGIN
 IF EXISTS (SELECT 1 FROM public.notification_messages
   WHERE provider_message_id='fixture-local-only')
 OR NOT EXISTS (SELECT 1 FROM legacy_gap WHERE missing_event=1 AND exact_legacy_terminal_evidence=0
   AND disposition='LEGACY_PAYMENT_SOURCE_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_MESSAGE_FIXTURE_ROLLBACK_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_LEGACY_PAYMENT_TERMINAL_EVIDENCE_PASS exact_legacy_shape=true mismatched_payload_not_counted=true isolated_rollback=true no_provider_call=true cutover_authorized=false';
END $after$;
-- A genuine refund is not a missing receipt event. If the legacy
-- worker recorded a receipt for it, surface that as a separate anomaly.
SAVEPOINT legacy_refund_fixture;
SELECT subscriber_id AS legacy_refund_subscriber
FROM public.powerhub_create_subscriber(:cba_legacy_tenant_id,:cba_legacy_site_id,:legacy_actor,
 'CB-A legacy refund witness','0000000991',NULL,NULL,'residential',gen_random_uuid(),9999) \gset
SELECT payment_id AS legacy_deposit_payment
FROM public.powerhub_record_security_deposit_receipt(:cba_legacy_tenant_id,:cba_legacy_site_id,:legacy_actor,
 :legacy_refund_subscriber,'CBA-LEGACY-REFUND-RECEIPT',7,:legacy_account,'cash',NULL,gen_random_uuid()) \gset
SELECT payment_id AS legacy_refund_payment
FROM public.powerhub_refund_subscriber_security_deposit(
 p_tenant_id=>:cba_legacy_tenant_id,p_site_id=>:cba_legacy_site_id,p_user_id=>:legacy_actor,
 p_subscriber_id=>:legacy_refund_subscriber,p_amount=>7,p_payment_no=>'CBA-LEGACY-REFUND',
 p_company_account_id=>:legacy_account,p_payment_method=>'cash',p_reference_no=>NULL,
 p_client_operation_id=>gen_random_uuid(),p_terminate_subscription=>false) \gset
UPDATE public.payments SET created_at='2001-02-01T00:00:00Z' WHERE id=:legacy_refund_payment;
-- Model an erroneously retained historical receipt event, without a target
-- or queue message. The actual refund remains a refund and is not replayed.
\set cba_preflight_tenant_id :cba_legacy_tenant_id
CREATE TEMP VIEW cba_refund_event_preflight AS
-- @CBA_REFUND_EVENT_PREFLIGHT_QUERY@
SAVEPOINT refund_event_anomaly;
INSERT INTO public.powerhub_payment_completion_events_v2(payment_id,tenant_id,site_id)
 VALUES(:legacy_refund_payment,:cba_legacy_tenant_id,:cba_legacy_site_id);
DO $refund_event_preflight$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM cba_refund_event_preflight WHERE automation_id IS NULL
   AND disposition='PAYMENT_EVENT_SOURCE_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_MISSED_REFUND_EVENT'; END IF;
END $refund_event_preflight$;
ROLLBACK TO SAVEPOINT refund_event_anomaly;
DO $refund_event_rollback$
BEGIN
 IF EXISTS(SELECT 1 FROM cba_refund_event_preflight WHERE automation_id IS NULL
   AND disposition='PAYMENT_EVENT_SOURCE_REQUIRES_RECONCILIATION')
 THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_REFUND_EVENT_ROLLBACK_MISMATCH'; END IF;
END $refund_event_rollback$;
\echo PR359_CBA_REFUND_EVENT_REQUIRES_REVIEW_PASS targetless_refund_detected=true rollback_clean=true cutover_authorized=false

SAVEPOINT pending_event_fixture;
INSERT INTO public.payments(tenant_id,site_id,subscriber_id,payment_no,amount,payment_method,status,collected_by_user_id,paid_at,created_at,payment_purpose,invoice_applied_amount,subscriber_credit_amount)
VALUES(:cba_legacy_tenant_id,:cba_legacy_site_id,:legacy_subscriber,'CBA-LEGACY-PENDING-CAPTURE',25,'cash','pending',:legacy_actor,now(),now(),'subscriber_credit',0,25)
RETURNING id AS pending_capture_payment \gset
INSERT INTO public.powerhub_payment_completion_events_v2(payment_id,tenant_id,site_id)
VALUES(:pending_capture_payment,:cba_legacy_tenant_id,:cba_legacy_site_id);
DO $pending_event$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM cba_refund_event_preflight WHERE automation_id IS NULL
   AND disposition='PAYMENT_EVENT_SOURCE_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_MISSED_PENDING_PAYMENT_EVENT'; END IF;
END $pending_event$;
ROLLBACK TO SAVEPOINT pending_event_fixture;
DO $pending_event_rollback$
BEGIN
 IF EXISTS(SELECT 1 FROM cba_refund_event_preflight WHERE automation_id IS NULL
   AND disposition='PAYMENT_EVENT_SOURCE_REQUIRES_RECONCILIATION')
 THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_PENDING_PAYMENT_EVENT_ROLLBACK_MISMATCH'; END IF;
END $pending_event_rollback$;
\echo PR359_CBA_PENDING_PAYMENT_EVENT_PASS targetless_pending_detected=true rollback_clean=true cutover_authorized=false

-- An automation can retain its ID and branch while being repurposed.
-- That makes any retained payment target unresolved, even when disabled.
SAVEPOINT wrong_target_kind_fixture;
SELECT payment_id AS wrong_target_kind_payment
FROM public.powerhub_payment_completion_targets_v2
WHERE tenant_id=:cba_legacy_tenant_id AND site_id=:cba_legacy_site_id
 AND automation_id=:cba_legacy_automation_id
ORDER BY payment_id LIMIT 1 \gset
INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,enabled)
SELECT tenant_id,site_id,template_id,'CB-A repurposed target witness','service_alert','automatic',false
FROM public.powerhub_message_automations WHERE id=:cba_legacy_automation_id
 AND tenant_id=:cba_legacy_tenant_id AND site_id=:cba_legacy_site_id
RETURNING id AS wrong_target_kind_automation \gset
UPDATE public.powerhub_payment_completion_targets_v2 SET automation_id=:wrong_target_kind_automation
WHERE tenant_id=:cba_legacy_tenant_id AND site_id=:cba_legacy_site_id
 AND automation_id=:cba_legacy_automation_id AND payment_id=:wrong_target_kind_payment;
CREATE TEMP VIEW cba_wrong_target_kind AS
SELECT * FROM cba_refund_event_preflight WHERE automation_id=:wrong_target_kind_automation;
DO $wrong_target_kind$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM cba_wrong_target_kind
   WHERE disposition='PAYMENT_TARGET_SOURCE_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_PREFLIGHT_MISSED_REPURPOSED_PAYMENT_TARGET'; END IF;
END $wrong_target_kind$;
ROLLBACK TO SAVEPOINT wrong_target_kind_fixture;
\echo PR359_CBA_REPURPOSED_PAYMENT_TARGET_PASS retained_target_detected=true no_provider_call=true cutover_authorized=false

-- The old runs table permits a missing site. A retained completed run
-- remains unresolved if the original branch is not known.
SAVEPOINT legacy_run_branch_fixture;
INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type,enabled)
SELECT tenant_id,site_id,template_id,'CB-A branchless legacy run witness','payment_received','automatic',false
FROM public.powerhub_message_automations WHERE id=:cba_legacy_automation_id
 AND tenant_id=:cba_legacy_tenant_id AND site_id=:cba_legacy_site_id
RETURNING id AS legacy_branch_witness \gset
CREATE TEMP VIEW cba_legacy_branch_witness AS
SELECT * FROM cba_refund_event_preflight WHERE automation_id=:legacy_branch_witness;
INSERT INTO public.powerhub_message_automation_runs
 (tenant_id,site_id,automation_id,occurrence_key,status,started_at,finished_at,lease_until)
VALUES (:cba_legacy_tenant_id,:cba_legacy_site_id,:legacy_branch_witness,'fixture-exact-branch','completed',
 transaction_timestamp(),transaction_timestamp(),transaction_timestamp());
DO $scoped_run$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM cba_legacy_branch_witness
   WHERE legacy_terminal=1 AND disposition='NO_BLOCKER_OBSERVED_IN_SNAPSHOT' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_SCOPED_TERMINAL_RUN_FALSE_BLOCKER'; END IF;
END $scoped_run$;
SAVEPOINT legacy_missing_finish;
UPDATE public.powerhub_message_automation_runs SET finished_at=NULL
WHERE tenant_id=:cba_legacy_tenant_id AND site_id=:cba_legacy_site_id
  AND automation_id=:legacy_branch_witness AND occurrence_key='fixture-exact-branch';
DO $missing_finish$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM cba_legacy_branch_witness
   WHERE legacy_terminal=1 AND disposition='LEGACY_RUN_TIME_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_TERMINAL_RUN_WITHOUT_FINISH_FALSE_CLEAR'; END IF;
END $missing_finish$;
ROLLBACK TO SAVEPOINT legacy_missing_finish;
\echo PR359_CBA_LEGACY_TERMINAL_RUN_TIME_PASS missing_finish_unresolved=true cutover_authorized=false
INSERT INTO public.powerhub_message_automation_runs
 (tenant_id,site_id,automation_id,occurrence_key,status,started_at,finished_at,lease_until)
VALUES (:cba_legacy_tenant_id,NULL,:legacy_branch_witness,'fixture-missing-branch','completed',
 transaction_timestamp(),transaction_timestamp(),transaction_timestamp());
DO $unscoped_run$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM cba_legacy_branch_witness
   WHERE legacy_terminal=2 AND disposition='LEGACY_RUN_BRANCH_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_BRANCHLESS_TERMINAL_RUN_FALSE_ACCEPTANCE'; END IF;
END $unscoped_run$;
ROLLBACK TO SAVEPOINT legacy_run_branch_fixture;
\echo PR359_CBA_LEGACY_BRANCHLESS_TERMINAL_RUN_PASS matching_branch_clear=true branchless_run_unresolved=true cutover_authorized=false

\set cba_legacy_start_utc '2001-02-01T00:00:00Z'
\set cba_legacy_end_utc '2001-02-01T00:00:01Z'
CREATE TEMP VIEW legacy_refund_only AS
-- @CBA_LEGACY_PAYMENT_WINDOW_QUERY@
DO $refund_without_notification$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_refund_only WHERE missing_event=0 AND refund_receipt_anomalies=0
   AND disposition='NO_EVENT_GAP_OBSERVED_IN_SUPPLIED_WINDOW' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_REFUND_FALSE_GAP'; END IF;
END $refund_without_notification$;
ALTER TABLE public.notification_messages DISABLE TRIGGER powerhub_guard_unified_automation_insert_cba;
INSERT INTO public.notification_messages(tenant_id,subscriber_id,channel,event_type,recipient,status,
 send_type,schedule_type,template_id,automation_id,operation_key,payload)
SELECT a.tenant_id,:legacy_refund_subscriber,'sms','payment_received','0000000000','pending',
 a.send_type,a.schedule_type,a.template_id,a.id,op,
 jsonb_build_object('operationKey',op,'automationId',a.id,'occurrenceKey','fixture-refund','renderedText','fixture')
FROM public.powerhub_message_automations a
CROSS JOIN LATERAL (SELECT format('automation:%s:payment:%s',a.id,:legacy_refund_payment) AS op) k
WHERE a.tenant_id=:cba_legacy_tenant_id AND a.site_id=:cba_legacy_site_id AND a.id=:cba_legacy_automation_id
RETURNING id AS legacy_refund_message_id \gset
ALTER TABLE public.notification_messages ENABLE TRIGGER powerhub_guard_unified_automation_insert_cba;
DO $refund_with_notification$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_refund_only WHERE missing_event=0 AND exact_legacy_terminal_evidence=0
   AND refund_receipt_anomalies=1 AND disposition='LEGACY_REFUND_RECEIPT_REQUIRES_REVIEW' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_REFUND_RECEIPT_NOT_DETECTED'; END IF;
END $refund_with_notification$;
-- An older JSON-only claim remains reviewable even when the denormalized
-- automation and subscriber references are absent. A similar key is not a claim.
ALTER TABLE public.notification_messages DISABLE TRIGGER powerhub_guard_unified_automation_insert_cba;
UPDATE public.notification_messages SET operation_key=NULL,automation_id=NULL,subscriber_id=NULL
WHERE id=:legacy_refund_message_id;
DO $refund_with_json_only$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_refund_only WHERE missing_event=0 AND exact_legacy_terminal_evidence=0
   AND refund_receipt_anomalies=1 AND disposition='LEGACY_REFUND_RECEIPT_REQUIRES_REVIEW' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_REFUND_JSON_ONLY_CLAIM_NOT_DETECTED'; END IF;
END $refund_with_json_only$;
UPDATE public.notification_messages
SET payload=jsonb_set(payload,'{operationKey}',to_jsonb((payload->>'operationKey')||':other'))
WHERE id=:legacy_refund_message_id;
ALTER TABLE public.notification_messages ENABLE TRIGGER powerhub_guard_unified_automation_insert_cba;
DO $refund_with_unrelated_notification$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_refund_only WHERE missing_event=0 AND exact_legacy_terminal_evidence=0
   AND refund_receipt_anomalies=0 AND disposition='NO_EVENT_GAP_OBSERVED_IN_SUPPLIED_WINDOW' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_REFUND_UNRELATED_MESSAGE_FALSE_CLAIM'; END IF;
END $refund_with_unrelated_notification$;
ROLLBACK TO SAVEPOINT legacy_refund_fixture;
\echo PR359_CBA_LEGACY_REFUND_RECEIPT_ANOMALY_PASS refund_not_missing_event=true pending_legacy_row_detected=true json_only_claim_detected=true unrelated_key_ignored=true isolated_rollback=true no_provider_call=true cutover_authorized=false

-- A V2 event and a target for automation A do not prove coverage for B.
-- Create B after capture; do not mutate targets or disable any guard here.
SAVEPOINT legacy_target_fixture;
SELECT t.payment_id AS captured_payment
FROM public.powerhub_payment_completion_targets_v2 t
WHERE t.tenant_id=:cba_legacy_tenant_id AND t.site_id=:cba_legacy_site_id
  AND t.automation_id=:cba_legacy_automation_id
ORDER BY t.payment_id LIMIT 1 \gset
UPDATE public.payments SET created_at='2001-03-01T00:00:00Z' WHERE id=:captured_payment;
\set cba_legacy_start_utc '2001-03-01T00:00:00Z'
\set cba_legacy_end_utc '2001-03-01T00:00:01Z'
CREATE TEMP VIEW legacy_matching_target AS
-- @CBA_LEGACY_PAYMENT_WINDOW_QUERY@
INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type)
SELECT tenant_id,site_id,template_id,'CB-A legacy other scope target witness','payment_received','automatic'
FROM public.powerhub_message_automations
WHERE id=:cba_legacy_automation_id AND tenant_id=:cba_legacy_tenant_id AND site_id=:cba_legacy_site_id
RETURNING id AS cba_legacy_automation_id \gset
CREATE TEMP VIEW legacy_missing_target AS
-- @CBA_LEGACY_PAYMENT_WINDOW_QUERY@
DO $target$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_matching_target WHERE missing_event=0
     AND disposition='NO_EVENT_GAP_OBSERVED_IN_SUPPLIED_WINDOW' AND NOT cutover_authorized)
 OR NOT EXISTS (SELECT 1 FROM legacy_missing_target WHERE missing_event=0
     AND disposition='LEGACY_PAYMENT_AUTOMATION_TARGET_REQUIRES_REVIEW' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_TARGET_SCOPE_MISMATCH'; END IF;
END $target$;
-- A pre-fence claim can coexist with a matching target while the legacy
-- canonical key is present only in payload. Neither proves V2 may take over.
SAVEPOINT legacy_overlap_fixture;
SELECT automation_id AS overlap_automation FROM legacy_matching_target \gset
ALTER TABLE public.notification_messages DISABLE TRIGGER powerhub_guard_unified_automation_insert_cba;
INSERT INTO public.notification_messages(tenant_id,subscriber_id,channel,event_type,recipient,status,
 send_type,schedule_type,template_id,payload)
SELECT a.tenant_id,p.subscriber_id,'sms','payment_received','0000000000','pending',
 a.send_type,a.schedule_type,a.template_id,
 jsonb_build_object('operationKey',format('automation:%s:payment:%s',a.id,p.id))
FROM public.powerhub_message_automations a
JOIN public.payments p ON p.tenant_id=a.tenant_id AND p.site_id=a.site_id
WHERE a.tenant_id=:cba_legacy_tenant_id AND a.id=:overlap_automation AND p.id=:captured_payment
RETURNING id AS overlap_message \gset
DO $overlap$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_matching_target
   WHERE missing_event=0 AND exact_legacy_terminal_evidence=0
   AND disposition='LEGACY_PAYMENT_V2_OVERLAP_REQUIRES_RECONCILIATION' AND NOT cutover_authorized)
 OR NOT EXISTS (SELECT 1 FROM legacy_missing_target
   WHERE disposition='LEGACY_PAYMENT_AUTOMATION_TARGET_REQUIRES_REVIEW' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_TARGET_OVERLAP_NOT_SCOPED'; END IF;
END $overlap$;
UPDATE public.notification_messages SET payload=jsonb_set(payload,'{operationKey}',to_jsonb((payload->>'operationKey')||':other'))
WHERE id=:overlap_message;
ALTER TABLE public.notification_messages ENABLE TRIGGER powerhub_guard_unified_automation_insert_cba;
DO $other$
BEGIN
 IF NOT EXISTS (SELECT 1 FROM legacy_matching_target
   WHERE disposition='NO_EVENT_GAP_OBSERVED_IN_SUPPLIED_WINDOW' AND NOT cutover_authorized)
 THEN RAISE EXCEPTION 'CB_A_LEGACY_PAYMENT_OTHER_KEY_FALSE_OVERLAP'; END IF;
END $other$;
ROLLBACK TO SAVEPOINT legacy_overlap_fixture;
\echo PR359_CBA_LEGACY_PAYMENT_V2_OVERLAP_PASS matching_scope_detected=true unrelated_key_ignored=true no_provider_call=true cutover_authorized=false
ROLLBACK TO SAVEPOINT legacy_target_fixture;
\echo PR359_CBA_LEGACY_PAYMENT_AUTOMATION_TARGET_BOUNDARY_PASS event_alone_not_coverage=true other_automation_not_coverage=true no_provider_call=true cutover_authorized=false
ROLLBACK;
