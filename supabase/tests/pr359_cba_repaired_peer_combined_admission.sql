-- Candidate combined admission, only within a rollback on the exact repaired
-- disposable package (optional committed preparation, never activation).
-- NOT a deployable migration or real provider attestation.
\i supabase/tests/pr359_cba_repaired_peer_prepare_kernel.sql
\if :{?cba_commit_preparation}
  COMMIT;
  \echo PR359_CBA_COMBINED_PREPARATION_COMMITTED_DISPOSABLE
  \quit
\endif

-- Flip only the finance row through the fixture owner. Deliberately give
-- queue an approved row linked to a different package; offline stays closed.
UPDATE cba_combined_admission_probe.decision SET approved=true WHERE lane='finance';
UPDATE cba_combined_admission_probe.decision SET approved=true,repaired_sha=repeat('e',64) WHERE lane='queue';
SET LOCAL ROLE service_role;
DO $isolation$
BEGIN
 IF NOT cba_combined_admission_probe.admits('finance') OR cba_combined_admission_probe.admits('queue')
 OR cba_combined_admission_probe.admits('offline')
 THEN RAISE EXCEPTION 'CB_A_COMBINED_CROSS_LANE_OR_WRONG_DIGEST_ADMISSION'; END IF;
END $isolation$;
RESET ROLE;
UPDATE cba_combined_admission_probe.decision SET approved=false WHERE lane='finance';
SET LOCAL ROLE service_role;
DO $revocation$
BEGIN
 IF cba_combined_admission_probe.admits('finance') THEN RAISE EXCEPTION 'CB_A_COMBINED_REVOKED_LANE_ADMITTED'; END IF;
END $revocation$;
RESET ROLE;
ROLLBACK;
DO $rolled_back$
BEGIN
 IF to_regnamespace('cba_combined_admission_probe') IS NOT NULL OR EXISTS(SELECT FROM public.notification_messages)
 OR EXISTS(SELECT FROM powerhub_private.cba_offline_reading_device_fences)
 OR EXISTS(SELECT FROM public.payments)
 THEN RAISE EXCEPTION 'CB_A_COMBINED_PROBE_PERSISTED'; END IF;
END $rolled_back$;
\echo PR359_CBA_REPAIRED_PEER_COMBINED_ADMISSION_PASS default_denied=12 lane_isolated=true wrong_package_denied=true revoked_denied=true acl_preserved=true rolled_back=true hosted=false
