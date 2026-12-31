-- Read-only on the already verified disposable peer. Metadata only:
-- no routine bodies, custody records, hosted target, or launch approvals.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout='8s';
DO $scope$
BEGIN
 IF current_database()<>'pr359_cba_repaired_package_peer' OR inet_server_addr() IS NOT NULL
 OR current_user<>'postgres' OR session_user<>current_user OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR EXISTS(SELECT FROM public.tenants) OR EXISTS(SELECT FROM auth.users)
 OR EXISTS(SELECT FROM cba_combined_admission_probe.decision WHERE approved)
 OR NOT EXISTS(SELECT FROM pg_trigger WHERE tgrelid='public.notification_messages'::regclass AND tgname='cba_combined_queue_dispatch_fence'
  AND tgfoid='cba_combined_admission_probe.guard_queue_update()'::regprocedure AND tgtype=19 AND tgenabled='O' AND NOT tgisinternal)
 THEN RAISE EXCEPTION 'CB_A_PREPARED_LANE_SCOPE_REQUIRED'; END IF;
END
$scope$;
WITH routines AS (
 SELECT format('%I.%I(%s)',n.nspname,p.proname,pg_get_function_identity_arguments(p.oid)) AS identity,
  l.lane,pg_get_userbyid(p.proowner) AS owner,p.prosecdef AS "securityDefiner",
  has_function_privilege('anon',p.oid,'EXECUTE') OR has_function_privilege('authenticated',p.oid,'EXECUTE') AS "browserExecute",
  has_function_privilege('service_role',p.oid,'EXECUTE') AS "serviceExecute",
  encode(sha256(convert_to(p.prosrc,'UTF8')),'hex') AS "bodySha256"
 FROM pg_proc p JOIN pg_namespace n ON p.pronamespace=n.oid
 CROSS JOIN (VALUES ('finance'),('offline'),('queue')) l(lane)
 WHERE n.nspname='public' AND (strpos(p.prosrc,format('cba_combined_admission_probe.admits(%L)',l.lane))>0 OR strpos(p.prosrc,format('cba_combined_admission_probe.admits_locked(%L)',l.lane))>0)
)
SELECT jsonb_build_object(
 'format','powerhub-prepared-lane-inventory-v1',
 'revision',t.revision,'draftSha256',t.repaired_sha,'schemaEpoch',t.epoch,
 'decisions',(SELECT jsonb_agg(jsonb_build_object('lane',d.lane,'approved',d.approved) ORDER BY d.lane)
   FROM cba_combined_admission_probe.decision d),
 'routines',(SELECT jsonb_agg(to_jsonb(r) ORDER BY r.identity) FROM routines r),
 'hosted',false,'activationAuthorized',false,'installAuthorized',false,'releaseAuthorized',false
)::text
FROM cba_combined_admission_probe.target t WHERE t.singleton;
ROLLBACK;
