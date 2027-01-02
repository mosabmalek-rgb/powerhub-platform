import { pathToFileURL } from 'node:url';
import { readFileSync } from 'node:fs';
import { cases as a2 } from './pr359-cba-a2-inert-staging-foundation.fixture.mjs';
import { cases as deposit, depositParentSeed, combinedDepositStorage, noDepositStorage } from './pr359-cba-deposit-storage.fixture.mjs';
import { captureManagedPolicies, assertManagedPoliciesUnchanged } from './pr359-cba-staging-policy-atomic.mjs';

const sql=name=>readFileSync(new URL(name,import.meta.url),'utf8');
const a2Storage=sql('./pr359-cba-a2-inert-staging-foundation.sql');
const a4Storage=sql('./pr359-cba-a4-inert-staging-storage.sql');

const online=`
CREATE SCHEMA powerhub_private AUTHORIZATION postgres;
REVOKE ALL ON SCHEMA powerhub_private FROM PUBLIC;
GRANT USAGE ON SCHEMA powerhub_private TO authenticated, service_role;
CREATE TABLE public.powerhub_user_device_locks(
 user_id uuid PRIMARY KEY, device_id uuid NOT NULL, locked_until timestamptz NOT NULL, last_seen_at timestamptz NOT NULL);
ALTER TABLE public.powerhub_user_device_locks ENABLE ROW LEVEL SECURITY;
INSERT INTO public.powerhub_user_device_locks VALUES(
 '00000000-0000-4000-8000-000000000001','00000000-0000-4000-8000-000000000002',
 '2026-12-25 20:00:00Z','2026-12-25 19:45:00Z');
`;
const batch=(prior='',after='')=>`BEGIN; ${captureManagedPolicies} ${a2Storage} ${prior} ${a4Storage} ${after} ${assertManagedPoliciesUnchanged} COMMIT;`;
// Fixture only. This packet is never emitted as a deployable Staging bundle.
// Acquire the common installer lock before taking catalog snapshots or DDL.
const installLock="SELECT pg_catalog.pg_advisory_xact_lock(735130358,34821);";
const serialize=`
SET LOCAL statement_timeout='15s';
SET LOCAL lock_timeout='2s';
DO $serialize$
BEGIN
 IF current_database()<>'ph_a2_a4_staging_test' OR current_user<>'postgres'
     OR pg_is_in_recovery() OR NOT EXISTS(
       SELECT FROM public.powerhub_user_device_locks
        WHERE user_id='00000000-0000-4000-8000-000000000001'
          AND device_id='00000000-0000-4000-8000-000000000002'
     )
 THEN RAISE EXCEPTION 'POWERHUB_CBA_STORAGE_SERIALIZE_FIXTURE_ONLY'; END IF;
 IF NOT pg_catalog.pg_try_advisory_xact_lock(735130358,34821)
 THEN RAISE EXCEPTION 'POWERHUB_CBA_STORAGE_INSTALLER_BUSY'; END IF;
END $serialize$;
`;
const serialized=(before='',after='')=>`BEGIN; ${serialize}
 LOCK TABLE public.notification_messages,public.powerhub_message_automation_runs IN ACCESS EXCLUSIVE MODE NOWAIT;
 -- Preserve legacy device leases while inspecting and installing inert storage.
 -- This guard blocks lease writers but does not lock out ordinary lease readers.
 DO $lease_lock$
 BEGIN
  LOCK TABLE public.powerhub_user_device_locks IN SHARE MODE NOWAIT;
 EXCEPTION WHEN lock_not_available THEN
  RAISE EXCEPTION 'POWERHUB_CBA_STORAGE_LEGACY_LEASE_WRITER_BUSY';
 END $lease_lock$;
 ${captureManagedPolicies} ${before} ${a2Storage} ${a4Storage} ${after} ${assertManagedPoliciesUnchanged} COMMIT;`;
const serializedInstall=serialized();
const retirement=sql('./pr359-cba-staging-retire-trial-bootstrap.sql');
export function composeRetirement(syntheticDigest, forceLateFailure=false) {
 if (!/^[0-9a-f]{64}$/.test(syntheticDigest??'')) throw new Error('Invalid synthetic definition digest');
 const pins=[...retirement.matchAll(/'[0-9a-f]{64}'/g)];
 if(pins.length!==1) throw new Error('Expected exactly one retirement digest');
 return serialized(retirement.replace(pins[0][0],`'${syntheticDigest}'`),
  combinedDepositStorage+(forceLateFailure?'DROP POLICY chat_conversation_receive ON realtime.messages;':''));
}

export const cases={
 seed:a2.seed+online+depositParentSeed,
 install:batch(),
 serializedInstall,
 holdLeaseWriter: "BEGIN; SET LOCAL application_name='ph-a2-a4-lease-writer'; LOCK TABLE public.powerhub_user_device_locks IN ROW EXCLUSIVE MODE; SELECT pg_sleep(6); ROLLBACK;",
 holdLeaseReader: "BEGIN; SET LOCAL application_name='ph-a2-a4-lease-reader'; LOCK TABLE public.powerhub_user_device_locks IN ACCESS SHARE MODE; SELECT pg_sleep(6); ROLLBACK;",
 holdInstaller: "BEGIN; SET LOCAL application_name='ph-a2-a4-installer-holder'; "+installLock+" SELECT pg_sleep(8); ROLLBACK;",
 namespace:batch('GRANT CREATE ON SCHEMA powerhub_private TO authenticated;'),
 lease:batch('ALTER TABLE public.powerhub_user_device_locks ALTER COLUMN last_seen_at DROP NOT NULL;'),
 grant:batch('ALTER DEFAULT PRIVILEGES IN SCHEMA powerhub_private GRANT SELECT ON TABLES TO authenticated;'),
 partial:batch('CREATE TABLE powerhub_private.cba_offline_reading_device_fences(unexpected bigint);'),
 policy:batch('', 'DROP POLICY chat_conversation_receive ON realtime.messages;'),
 policyHelper:batch('', "CREATE OR REPLACE FUNCTION public.ph_scope(integer) RETURNS boolean LANGUAGE sql AS 'SELECT true';"),
 policyReference:batch('', 'GRANT SELECT (enabled) ON public.ph_member TO PUBLIC;'),
 breakDepositParent:deposit.removeParentKey,
 restoreDepositParent:deposit.restoreParentKey,
 verifyDeposits:deposit.verifyInstalled,
 verifyRolledBack:`SELECT
  ${noDepositStorage} AND
  to_regclass('public.powerhub_payment_completion_events_v2') IS NULL
  AND to_regclass('public.powerhub_payment_completion_targets_v2') IS NULL
  AND to_regclass('powerhub_private.cba_offline_reading_device_fences') IS NULL
  AND NOT EXISTS(SELECT FROM pg_attribute WHERE attrelid='public.notification_messages'::regclass
    AND attname IN ('payment_id','producer_attempt_id') AND NOT attisdropped);`,
 verifyOffline:`SELECT
  (SELECT count(*)=1 AND bool_and(device_id='00000000-0000-4000-8000-000000000002'
    AND locked_until='2026-12-25 20:00:00Z'::timestamptz) FROM public.powerhub_user_device_locks)
  AND NOT EXISTS(SELECT FROM powerhub_private.cba_offline_reading_device_fences)
  AND to_regprocedure('public.powerhub_cba_reserve_offline_reading_device(uuid,uuid,timestamptz,timestamptz)') IS NULL
  AND NOT (SELECT has_table_privilege('authenticated','powerhub_private.cba_offline_reading_device_fences','SELECT'))
  AND NOT (SELECT has_table_privilege('service_role','powerhub_private.cba_offline_reading_device_fences','INSERT'));`,
 verifyA2:a2.verifyInstalled,
};
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
 if (process.argv[2]==='composeRetirement' || process.argv[2]==='composeRetirementLateFailure') {
  process.stdout.write(composeRetirement(process.argv[3],process.argv[2]==='composeRetirementLateFailure')+'\n');
 } else {
 if (!Object.hasOwn(cases,process.argv[2])) throw new Error('Unknown combined Staging rehearsal fixture');
 process.stdout.write(cases[process.argv[2]]+'\n');
 }
}
