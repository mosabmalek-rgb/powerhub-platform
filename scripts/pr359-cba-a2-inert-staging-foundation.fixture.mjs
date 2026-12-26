import { pathToFileURL } from 'node:url';
import { readFileSync } from 'node:fs';
import { captureManagedPolicies, assertManagedPoliciesUnchanged } from './pr359-cba-staging-policy-atomic.mjs';
import { seed as managedSeed } from './pr359-cba-staging-policy-atomic.fixture.mjs';

const patch=readFileSync(new URL('./pr359-cba-a2-inert-staging-foundation.sql',import.meta.url),'utf8');
const legacy=`
DO $roles$
BEGIN
 IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon; END IF;
 IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated; END IF;
 IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role; END IF;
 IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname='ph_a2_foundation_out_of_scope') THEN CREATE ROLE ph_a2_foundation_out_of_scope; END IF;
END
$roles$;
CREATE TABLE payments(id bigint,tenant_id bigint,site_id bigint,status text,payment_purpose text);
CREATE TABLE notification_messages(id bigint,tenant_id bigint,site_id bigint,status text);
CREATE TABLE powerhub_message_automation_runs(id bigint,tenant_id bigint,site_id bigint,status text);
CREATE TABLE powerhub_message_automations(id bigint,tenant_id bigint,site_id bigint,event_type text,
 send_type text,enabled boolean,archived_at timestamptz);
ALTER TABLE payments ENABLE ROW LEVEL SECURITY; ALTER TABLE notification_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE powerhub_message_automation_runs ENABLE ROW LEVEL SECURITY;
ALTER TABLE powerhub_message_automations ENABLE ROW LEVEL SECURITY;
INSERT INTO payments VALUES(2,1,1,'completed','invoice');
INSERT INTO notification_messages VALUES(3,1,1,'queued');
INSERT INTO powerhub_message_automation_runs VALUES(4,1,1,'completed');
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO service_role,authenticated,anon;
`;
const renamedPaymentCapture = `
CREATE FUNCTION public.ph_renamed_payment_capture() RETURNS trigger LANGUAGE plpgsql AS $body$
BEGIN
 INSERT INTO public.powerhub_payment_completion_events_v2(payment_id) VALUES(NEW.id);
 RETURN NEW;
END $body$;
CREATE TRIGGER ph_renamed_payment_capture AFTER UPDATE ON public.payments
 FOR EACH ROW EXECUTE FUNCTION public.ph_renamed_payment_capture();
`;
const batch=(first='',last='')=>`BEGIN; ${captureManagedPolicies} ${first} ${patch} ${last} ${assertManagedPoliciesUnchanged} COMMIT;`;
export const cases={
  seed:managedSeed+legacy,
  install:batch(),
  wrong:batch('ALTER TABLE payments ALTER COLUMN payment_purpose TYPE bigint USING NULL;'),
  partial:batch('ALTER TABLE notification_messages ADD COLUMN payment_id bigint;'),
  latentEnabled:batch(renamedPaymentCapture),
  latentDisabled:batch(renamedPaymentCapture+'ALTER TABLE public.payments DISABLE TRIGGER ph_renamed_payment_capture;'),
  grant:batch('ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT INSERT ON TABLES TO ph_a2_foundation_out_of_scope;'),
  policy:batch('', 'DROP POLICY chat_conversation_receive ON realtime.messages;'),
  verifyRolledBack:`SELECT to_regclass('public.powerhub_payment_completion_events_v2') IS NULL
    AND to_regclass('public.powerhub_payment_completion_targets_v2') IS NULL AND
    EXISTS(SELECT 1 FROM notification_messages WHERE id=3);`,
  verifyInstalled:`SELECT
 (SELECT count(*)=1 FROM payments) AND
 (SELECT count(*)=1 FROM notification_messages WHERE payment_id IS NULL AND producer_attempt_id IS NULL) AND
 (SELECT count(*)=1 FROM powerhub_message_automation_runs WHERE producer_attempt_id IS NULL) AND
 NOT EXISTS(SELECT FROM powerhub_payment_completion_events_v2) AND NOT EXISTS(SELECT FROM powerhub_payment_completion_targets_v2)
 AND NOT EXISTS(SELECT FROM pg_trigger WHERE tgrelid='public.payments'::regclass AND NOT tgisinternal)
 AND NOT EXISTS(
   SELECT 1 FROM unnest(ARRAY['service_role','authenticated','anon']) AS roles(role_name)
   WHERE has_table_privilege(role_name,'public.powerhub_payment_completion_targets_v2','SELECT,INSERT,UPDATE,DELETE'))
 AND NOT has_table_privilege('service_role','public.powerhub_payment_completion_events_v2','SELECT,INSERT')
 AND NOT has_table_privilege('authenticated','public.powerhub_payment_completion_events_v2','SELECT,INSERT')
 AND NOT has_table_privilege('anon','public.powerhub_payment_completion_events_v2','SELECT,INSERT') AS ok;`,
};
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  if (!Object.hasOwn(cases,process.argv[2])) throw new Error('Unknown inert A2 rehearsal fixture');
  process.stdout.write(cases[process.argv[2]]+'\n');
}
