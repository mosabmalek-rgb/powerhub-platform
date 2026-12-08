-- Independent A2 positive lifecycle on the installed candidate.
-- Disposable fixture only; no delivery, network, financial writes or ACL changes.
BEGIN;
DO $fixture$
DECLARE package text; tenant bigint; site bigint; template bigint;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN
  RAISE EXCEPTION 'disposable automation fixture only';
 END IF;
 IF EXISTS(SELECT 1 FROM public.tenants WHERE slug='cba-a2-run-fixture') THEN
  RAISE EXCEPTION 'CB_A_A2_FIXTURE_COLLISION';
 END IF;
 SELECT p.package_code INTO package
 FROM public.package_feature_policies p JOIN public.feature_catalog f
 ON f.feature_key=p.feature_key AND f.is_active
 WHERE p.feature_key='subscriber_management' AND p.policy='included'
 AND public.powerhub_catalog_package(p.package_code) IS NOT NULL
 ORDER BY p.package_code LIMIT 1;
 IF package IS NULL THEN RAISE EXCEPTION 'CB_A_A2_FIXTURE_PACKAGE_MISSING'; END IF;
 INSERT INTO public.tenants(name,slug,status,package_code)
 VALUES('CB-A automation fixture','cba-a2-run-fixture','active',package) RETURNING id INTO tenant;
 INSERT INTO public.sites(tenant_id,name,code,status)
 VALUES(tenant,'CB-A automation site','CBA-A2-'||tenant::text,'active') RETURNING id INTO site;
 INSERT INTO public.powerhub_message_templates(tenant_id,name,channel,event_type,body)
 VALUES(tenant,'CB-A payment template','sms','payment_received','Disposable acceptance text') RETURNING id INTO template;
 INSERT INTO public.powerhub_message_automations(tenant_id,site_id,template_id,name,event_type,send_type)
 VALUES(tenant,site,template,'CB-A automatic payment','payment_received','automatic');
END $fixture$;
SET LOCAL ROLE service_role;
DO $verify$
DECLARE tenant bigint; site bigint; automation bigint;
 attempt uuid:=gen_random_uuid(); next_attempt uuid:=gen_random_uuid();
 run_row record; run_id bigint; before_lease timestamptz;
BEGIN
 IF current_user<>'service_role' THEN RAISE EXCEPTION 'CB_A_SERVICE_ROLE_NOT_ACTIVE'; END IF;
 SELECT t.id,s.id,a.id INTO STRICT tenant,site,automation
 FROM public.tenants t JOIN public.sites s ON s.tenant_id=t.id
 JOIN public.powerhub_message_automations a ON a.tenant_id=t.id AND a.site_id=s.id
 WHERE t.slug='cba-a2-run-fixture' AND a.name='CB-A automatic payment';
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,'cba-positive-1',attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_A2_CLAIM_FAILED'; END IF;
 SELECT r.id,r.lease_until INTO STRICT run_id,before_lease
 FROM public.powerhub_message_automation_runs r
 WHERE r.tenant_id=tenant AND r.site_id=site AND r.automation_id=automation AND r.occurrence_key='cba-positive-1'
 AND r.producer_attempt_id=attempt AND r.status='processing';
 IF before_lease<=clock_timestamp() OR before_lease IS NULL
 THEN RAISE EXCEPTION 'CB_A_A2_CLAIM_LEASE_MISSING'; END IF;
 IF public.powerhub_touch_unified_automation_run_v2(tenant,site,automation,'cba-positive-1',attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_A2_TOUCH_FAILED'; END IF;
 SELECT * INTO STRICT run_row FROM public.powerhub_message_automation_runs r WHERE r.id=run_id;
 IF run_row.lease_until<before_lease OR run_row.lease_until IS NULL
 THEN RAISE EXCEPTION 'CB_A_A2_TOUCH_LEASE_MISMATCH'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,'cba-positive-1',attempt,'completed',0,0,0,0,NULL);
 SELECT * INTO STRICT run_row FROM public.powerhub_message_automation_runs r WHERE r.id=run_id;
 IF run_row.status IS DISTINCT FROM 'completed' OR run_row.finished_at IS NULL OR run_row.lease_until IS NULL
 OR run_row.lease_until>run_row.finished_at OR run_row.lease_until>clock_timestamp()
 OR ROW(run_row.requested,run_row.queued,run_row.skipped,run_row.failed) IS DISTINCT FROM ROW(0,0,0,0)
 THEN RAISE EXCEPTION 'CB_A_A2_FINISH_MISMATCH'; END IF;
 IF public.powerhub_claim_unified_automation_run_v2(tenant,site,automation,'cba-positive-2',next_attempt) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CB_A_A2_NEXT_OCCURRENCE_FAILED'; END IF;
 PERFORM public.powerhub_finish_unified_automation_run_v2(tenant,site,automation,'cba-positive-2',next_attempt,'skipped',0,0,0,0,NULL);
 IF (SELECT count(*) FROM public.powerhub_message_automation_runs r WHERE r.tenant_id=tenant AND r.site_id=site AND r.automation_id=automation AND r.status IN ('completed','skipped'))<>2
 THEN RAISE EXCEPTION 'CB_A_A2_OCCURRENCE_COUNT_MISMATCH'; END IF;
 IF EXISTS(SELECT 1 FROM public.notification_messages m WHERE m.tenant_id=tenant)
 THEN RAISE EXCEPTION 'CB_A_A2_UNEXPECTED_MESSAGE'; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_A2_POSITIVE_RUN_LIFECYCLE_PASS; sequential empty-run only';
END $verify$;
RESET ROLE;
ROLLBACK;
