-- Actual installed draft RPCs, service_role context, no business writes.
-- Invalid-input paths must fail before any write; this is not positive
-- business acceptance or proof of all payment writer roles.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $guard$ BEGIN IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable role check only'; END IF; END $guard$;
SET LOCAL ROLE service_role;
DO $verify$
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'CB_A_SERVICE_ROLE_NOT_ACTIVE'; END IF;
 IF EXISTS(SELECT 1 FROM public.powerhub_payment_completion_page_v2(0,0,0,'cba-invalid-cursor',-1))
 THEN RAISE EXCEPTION 'CB_A_NEGATIVE_CURSOR_RETURNED_ROWS'; END IF;
 BEGIN
  PERFORM public.powerhub_claim_unified_automation_run_v2(0,0,0,'cba-invalid-attempt',NULL::uuid);
  RAISE EXCEPTION 'CB_A_INVALID_ATTEMPT_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'INVALID_AUTOMATION_ATTEMPT' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.powerhub_queue_automation_page_v2(0,0,0,'cba-invalid-page',NULL::uuid,0,'{}'::jsonb);
  RAISE EXCEPTION 'CB_A_INVALID_PAGE_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'INVALID_AUTOMATION_PAGE' THEN RAISE; END IF; END;
 BEGIN
  PERFORM public.powerhub_finish_unified_automation_run_v2(0,0,0,'cba-invalid-finish',NULL::uuid,'invalid',0,0,0,0,NULL);
  RAISE EXCEPTION 'CB_A_INVALID_FINISH_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN IF SQLERRM<>'INVALID_AUTOMATION_RUN_RESULT' THEN RAISE; END IF; END;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_SERVICE_ROLE_NEGATIVE_PATHS_PASS';
END $verify$;
RESET ROLE;
ROLLBACK;
