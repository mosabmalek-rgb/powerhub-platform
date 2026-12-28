import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const gate=readFileSync(new URL('./pr359-cba-a2-handoff-catalog-gate.sql',import.meta.url),'utf8');
const payment='powerhub_capture_payment_completion_v2';
const queue='powerhub_guard_unified_automation_insert_cba';
// Extract only the two reviewed definitions. These are never invoked here.
function extractDefinition(path,name){
 const value=readFileSync(new URL(path,import.meta.url),'utf8');
 const begin=value.indexOf(`CREATE FUNCTION public.${name}()`);
 const delimiter=/ AS (\$\w+\$)/.exec(value.slice(begin));
 if(begin<0||!delimiter) throw new Error('Missing fixture routine definition');
 const close=value.indexOf(delimiter[1]+';',begin+delimiter.index+delimiter[0].length);
 if(close<0) throw new Error('Missing fixture routine terminator');
 return value.slice(begin,close+delimiter[1].length+1);
}
const paymentDef=extractDefinition('../docs/security/pr359-cb-a-runtime-integration-draft-20261207.sql',payment);
const queueDef=extractDefinition('../supabase/tests/fixtures/pr359_cba_legacy_automation_cutover_candidate_20261213.sql',queue);
const columns='automation_id,channel,event_type,invoice_id,operation_key,payload,payment_id,producer_attempt_id,recipient,schedule_type,send_type,subscriber_id,template_id,tenant_id';
const fn=(name,definer=false)=>`CREATE OR REPLACE FUNCTION public.${name}() RETURNS trigger LANGUAGE plpgsql SECURITY ${definer?'DEFINER':'INVOKER'} AS $$ BEGIN RETURN NEW; END $$;`;
const create=(name,attachment,relation)=>`CREATE TRIGGER ${name} ${attachment} ON public.${relation} FOR EACH ROW EXECUTE FUNCTION public.${name}();`;
const paymentTrigger=create(payment,'AFTER INSERT OR UPDATE OF status','payments');
const queueTrigger=create(queue,'BEFORE INSERT OR UPDATE OF '+columns,'notification_messages');
const check=(change='')=>`BEGIN; ${change} ${gate} ROLLBACK;`;
export const cases={
 seed:`CREATE TABLE public.payments(status text); CREATE TABLE public.powerhub_message_automations(id bigint); CREATE TABLE public.notification_messages(${columns.split(',').map(c=>c+' text').join(',')});`,
 dormant:check(),
 hooks:paymentDef+queueDef+paymentTrigger+queueTrigger,
 attached:check(),
 disabled:check(`ALTER TABLE public.payments DISABLE TRIGGER ${payment};`),
  always:check(`ALTER TABLE public.payments ENABLE ALWAYS TRIGGER ${payment};`),
 duplicate:check(`CREATE TRIGGER cba_duplicate_payment AFTER INSERT ON public.payments FOR EACH ROW EXECUTE FUNCTION public.${payment}();`),
 extraTable:check(`CREATE TRIGGER cba_extra_queue BEFORE INSERT ON public.payments FOR EACH ROW EXECUTE FUNCTION public.${queue}();`),
 replica:check(`ALTER TABLE public.payments ENABLE REPLICA TRIGGER ${payment};`),
 truncated:check(`DROP TRIGGER ${queue} ON public.notification_messages; ${create(queue,'BEFORE INSERT OR UPDATE OF tenant_id','notification_messages')}`),
 wrongBody:check(`CREATE OR REPLACE FUNCTION public.${queue}() RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,public,pg_temp AS $$ BEGIN RETURN NEW; END $$;`),
 elevated:check(fn(queue,true)),
};
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href) {
 if(!Object.hasOwn(cases,process.argv[2])) throw new Error('Unknown A2 handoff catalog fixture');
 process.stdout.write(cases[process.argv[2]]+'\n');
}
