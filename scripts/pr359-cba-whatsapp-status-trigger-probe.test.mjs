import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
// Optional disposable regression. Provide an installed @electric-sql/pglite
// entry point as an absolute path; no database URL or credentials are used.
import { isAbsolute } from 'node:path';
import { pathToFileURL } from 'node:url';
assert(process.argv[2] && isAbsolute(process.argv[2]), 'pass the absolute local PGlite entry path');
const { PGlite } = await import(pathToFileURL(process.argv[2]).href);
const pg = new PGlite();
await pg.exec(`
CREATE ROLE service_role;
CREATE TABLE public.sites(id bigint PRIMARY KEY);
CREATE TABLE public.users(id bigint PRIMARY KEY);
CREATE TABLE public.tenants(id bigint PRIMARY KEY);
CREATE TABLE public.subscribers(id bigint PRIMARY KEY);
CREATE TABLE public.invoices(id bigint PRIMARY KEY);
CREATE TABLE public.powerhub_message_automations(id bigint PRIMARY KEY);
CREATE TABLE public.powerhub_message_templates(id bigint PRIMARY KEY);
CREATE TABLE public.notification_messages(
 id bigint PRIMARY KEY,status text,tenant_id bigint,channel text,provider_message_id text,
 automation_id bigint,claimed_by bigint,invoice_id bigint,site_id bigint,subscriber_id bigint,template_id bigint,
 CONSTRAINT notification_messages_automation_fk FOREIGN KEY (automation_id) REFERENCES public.powerhub_message_automations ON DELETE SET NULL,
 CONSTRAINT notification_messages_claimed_by_fkey FOREIGN KEY (claimed_by) REFERENCES public.users ON DELETE SET NULL,
 CONSTRAINT notification_messages_invoice_id_fkey FOREIGN KEY (invoice_id) REFERENCES public.invoices ON DELETE SET NULL,
 CONSTRAINT notification_messages_site_id_fkey FOREIGN KEY (site_id) REFERENCES public.sites ON DELETE CASCADE,
 CONSTRAINT notification_messages_subscriber_id_fkey FOREIGN KEY (subscriber_id) REFERENCES public.subscribers ON DELETE SET NULL,
 CONSTRAINT notification_messages_template_fk FOREIGN KEY (template_id) REFERENCES public.powerhub_message_templates ON DELETE SET NULL,
 CONSTRAINT notification_messages_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES public.tenants ON DELETE CASCADE
);
CREATE TABLE public.powerhub_message_campaign_recipients(
 notification_id bigint,
 CONSTRAINT powerhub_message_campaign_recipients_notification_id_fkey
  FOREIGN KEY(notification_id) REFERENCES public.notification_messages ON DELETE CASCADE
);
GRANT SELECT,UPDATE(status) ON public.notification_messages TO service_role;
CREATE FUNCTION public.powerhub_set_updated_at() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN RETURN NEW; END$$;
CREATE FUNCTION public.powerhub_sync_sms_lease() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN RETURN NEW; END$$;
CREATE TRIGGER notification_messages_set_updated_at BEFORE UPDATE ON public.notification_messages FOR EACH ROW EXECUTE FUNCTION public.powerhub_set_updated_at();
CREATE TRIGGER notification_messages_sms_lease_trigger BEFORE UPDATE ON public.notification_messages FOR EACH ROW EXECUTE FUNCTION public.powerhub_sync_sms_lease();
`);
const pins = await pg.query(`SELECT proname, encode(sha256(convert_to(pg_get_functiondef(oid),'UTF8')),'hex') digest
  FROM pg_proc WHERE proname IN ('powerhub_set_updated_at','powerhub_sync_sms_lease') ORDER BY proname`);
const source = readFileSync(new URL('./pr359-cba-whatsapp-status-trigger-probe.sql', import.meta.url), 'utf8');
assert.equal((source.match(/'[a-f0-9]{64}'/g) ?? []).length, 2);
assert.equal(pins.rows.length, 2);
// Replace historical hashes only in-memory with the dedicated synthetic pins.
const query = source.replace(/'[a-f0-9]{64}'/g, () => "'" + pins.rows.shift().digest + "'");
async function check(matched, rules, plain=true, origin=true, ri=true) {
 const out=(await pg.exec(query)).flatMap(x=>x.rows)[0].jsonb_build_object;
 assert.equal(out.status_update_catalog_match,matched);
 assert.equal(out.origin_update_rules,rules);
 assert.equal(out.plain_relation_without_inheritance,plain);
 assert.equal(out.origin_session,origin);
 assert.equal(out.status_update_ri_catalog_match,ri);
 assert.equal(out.internal_update_triggers,8);
 assert.equal(out.global_lock_order_approved,false);
}
await check(true,0);
await pg.exec('CREATE RULE drift AS ON UPDATE TO public.notification_messages DO ALSO NOTHING');
await check(false,1);
await pg.exec('ALTER TABLE public.notification_messages DISABLE RULE drift');
await check(true,0);
await pg.exec('ALTER TABLE public.notification_messages ENABLE REPLICA RULE drift');
await check(true,0);
await pg.exec('ALTER TABLE public.notification_messages ENABLE ALWAYS RULE drift');
await check(false,1);
await pg.exec('DROP RULE drift ON public.notification_messages; CREATE TABLE public.child() INHERITS(public.notification_messages)');
await check(false,0,false);
await pg.exec('DROP TABLE public.child; SET session_replication_role=replica');
await check(false,0,true,false);
await pg.exec('SET session_replication_role=origin; ALTER TABLE public.notification_messages DISABLE TRIGGER notification_messages_sms_lease_trigger');
await check(false,0);
await pg.exec('ALTER TABLE public.notification_messages ENABLE TRIGGER notification_messages_sms_lease_trigger');
await check(true,0);
await pg.exec(`
 ALTER TABLE public.notification_messages DROP CONSTRAINT notification_messages_invoice_id_fkey;
 ALTER TABLE public.notification_messages ADD CONSTRAINT notification_messages_invoice_id_fkey
   FOREIGN KEY (invoice_id) REFERENCES public.invoices ON UPDATE CASCADE ON DELETE SET NULL;
`);
await check(false,0,true,true,false);
await pg.exec(`
 ALTER TABLE public.notification_messages DROP CONSTRAINT notification_messages_invoice_id_fkey;
 ALTER TABLE public.notification_messages ADD CONSTRAINT notification_messages_invoice_id_fkey
   FOREIGN KEY (invoice_id) REFERENCES public.invoices ON DELETE SET NULL;
 ALTER TABLE public.powerhub_message_campaign_recipients
   ALTER CONSTRAINT powerhub_message_campaign_recipients_notification_id_fkey DEFERRABLE INITIALLY DEFERRED;
`);
await check(false,0,true,true,false);
await pg.close();
console.log('11 local catalog cases passed');
