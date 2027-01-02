import {createHash} from "node:crypto";
import {readFileSync} from "node:fs";
import {pathToFileURL} from "node:url";

const section = /^-- Name: (.+); Type: ([^;]+); Schema: ([^;]+); Owner:.*$/gm;
const fixtureDatabase = /'(?:pr359_runtime_integration_test|field_reading_distribution_test|ph_cba_epoch_fixture|ph_whatsapp_custody_fixture)'/i;
const identifier = '(?:"(?:[^"]|"")+"|[a-z_][a-z0-9_$]*)';
const triggerBinding = new RegExp('^CREATE (?:OR REPLACE )?(?:CONSTRAINT )?TRIGGER ('+
 identifier+')[ \t][^;]+?\\bON[ \t\\r\\n]+('+identifier+')\\.('+identifier+
 ')[ \t\\r\\n]+[^;]*?\\bEXECUTE[ \t\\r\\n]+(?:FUNCTION|PROCEDURE)[ \t\\r\\n]+('+
 identifier+')\\.('+identifier+')\\(', 'im');
const unquote = name => name.startsWith('"') ? name.slice(1,-1).replaceAll('""','"') : name.toLowerCase();
const key = (schema,name) => JSON.stringify([schema,name]);
const disposableError = /\bRAISE\s+EXCEPTION\s+'([A-Z0-9_]+DISPOSABLE_ONLY)'/gi;

// A bounded review queue, not dependency or lock-order proof. pg_dump omits
// many PL/pgSQL execution dependencies from its catalog graph. Match names
// conservatively across schemas/overloads rather than silently treating a
// reference as absent. Dynamic assembly, external callers and SQL comments can
// yield omissions or false positives; this output never signs off on them.
function routineName(object) {
 const name=object.name.slice(0,object.name.indexOf("("));
 return new RegExp("^"+identifier+"$","i").test(name)?unquote(name):null;
}
function staticConsumerFrontiers(routines, blocked) {
 const names=new Set(), seen=new Set(blocked);
 for(const r of routines) if(seen.has(r.schema+"."+r.name) && routineName(r)) names.add(routineName(r).toLowerCase());
 const inventory=routines.map(r=>({
  identity:r.schema+"."+r.name,name:routineName(r),
  // Skip CREATE's declaration; it is not a call. A malformed or missing
  // declaration remains conservatively scannable.
  references:new Set([...r.text.replace(/^[\t ]*CREATE (?:OR REPLACE )?(?:FUNCTION|PROCEDURE)[\t ]+[^\r\n]+/im,"")
   .matchAll(new RegExp("("+identifier+")\\s*\\(","gi"))].map(m=>unquote(m[1]).toLowerCase()))
 }));
 const frontiers=[];
 while(names.size) {
  const next=new Set(), members=[];
  for(const r of inventory) {
   if(seen.has(r.identity)) continue;
   const matches=[...names].filter(name=>r.references.has(name)).sort();
   if(!matches.length) continue;
   seen.add(r.identity);
   members.push({identity:r.identity,matchedRoutineNames:matches});
   if(r.name) next.add(r.name.toLowerCase());
  }
  if(!members.length) break;
  frontiers.push(members.sort((a,b)=>a.identity<b.identity?-1:a.identity>b.identity?1:0));
  names.clear();
  for(const name of next) names.add(name);
 }
 return frontiers;
}

const supportHandler="chat_create_inbox_notification_for_message";
const supportBinding="chat_create_inbox_notification_after_message";
const supportRecipientOld="FROM private.chat_support_user_ids() AS support_user";
const supportRecipientNew=supportRecipientOld+"(id)";
const archivedSupportBody="a983fbae21a5238bf6e75cbe26dc270679c3716ada07ed60b53fc7eddb96dc04";

function supportInboxAudit(routines, bindings, sql) {
 const fn=routines.filter(r=>r.type==="FUNCTION"&&r.schema==="private"&&r.name===supportHandler+"()");
 const helper=routines.filter(r=>r.type==="FUNCTION"&&r.schema==="private"&&r.name==="chat_support_user_ids()");
 const matching=bindings.filter(t=>t.handlerSchema==="private"&&t.handlerName===supportHandler);
 const body=fn[0]?.text.match(/\bAS (\$[a-zA-Z0-9_]*\$)([\s\S]*?)\1;/)?.[2]??null;
 const exactBody=body!==null&&createHash("sha256").update(body.replace(supportRecipientNew,supportRecipientOld)).digest("hex")===archivedSupportBody;
 const scalarHelper=helper.length===1&&/^CREATE FUNCTION private\.chat_support_user_ids\(\) RETURNS SETOF bigint\s*$/m.test(helper[0].text);
 const attachedOnce=matching.length===1&&matching[0].name===supportBinding&&
  matching[0].tableSchema==="public"&&matching[0].tableName==="chat_messages";
 const exactEvent=/^CREATE TRIGGER chat_create_inbox_notification_after_message AFTER INSERT ON public\.chat_messages FOR EACH ROW EXECUTE FUNCTION private\.chat_create_inbox_notification_for_message\(\);$/m.test(sql);
 const nondefaultMode=/^ALTER TABLE (?:ONLY )?public\.chat_messages (?:DISABLE|ENABLE (?:REPLICA|ALWAYS)) TRIGGER chat_create_inbox_notification_after_message;/m.test(sql);
 const shapeVerified=fn.length===1&&exactBody&&scalarHelper&&attachedOnce&&exactEvent&&!nondefaultMode;
 const aliasVerified=shapeVerified&&body.includes(supportRecipientNew);
 return {shapeVerified,scalarHelper,attachedOnce,aliasVerified,hostedVerified:false,
  result:!shapeVerified?"SUPPORT_INBOX_SOURCE_UNVERIFIED":
   aliasVerified?"SUPPORT_INBOX_CORRECTED_IN_IMPORT":"SUPPORT_INBOX_REPAIR_REQUIRED"};
}

// Static admission evidence for a verified pg_dump import; never an installer.
export function inspectHostedImport(sql) {
 const headers = [...sql.matchAll(section)];
 const sections = headers.map((h, i)=>({
  name: h[1], type:h[2], schema:h[3], text:sql.slice(h.index+h[0].length, headers[i+1]?.index)
 }));
 const routines=sections.filter(e=>e.type==="FUNCTION"||e.type==="PROCEDURE");
 if (!routines.length) throw new Error("no pg_dump routine inventory detected");
 const isolated = routines.flatMap(r=>{
  const body=r.text.split(/^--\s*$/m).join("\n");
  const hasFixtureDatabase=fixtureDatabase.test(body);
  const errors=[...body.matchAll(disposableError)].map(x=>x[1]);
  return hasFixtureDatabase||errors.length?[{identity:r.schema+"."+r.name,hasFixtureDatabase,errors:[...new Set(errors)]}]:[];
 });
 const isolatedIdentities=new Set(isolated.map(r=>r.identity));
 // PostgreSQL triggers call their trigger function without SQL arguments.
 const fixtureHandlers=new Set(routines.filter(r=>r.type==="FUNCTION" && r.name.endsWith("()") && isolatedIdentities.has(r.schema+"."+r.name))
  .map(r=>key(r.schema,unquote(r.name.slice(0,r.name.indexOf("("))))));
 const triggers=sections.filter(e=>e.type==="TRIGGER");
 const directFixtureTriggerBindings=[];
 const bindings=[];
 let unclassifiedTriggerCount=0;
 for(const trigger of triggers){
  const m=trigger.text.match(triggerBinding);
  if(!m){unclassifiedTriggerCount++;continue;}
  const [name,tableSchema,tableName,handlerSchema,handlerName]=m.slice(1).map(unquote);
  const binding={name,tableSchema,tableName,handlerSchema,handlerName};
  bindings.push(binding);
  if(fixtureHandlers.has(key(handlerSchema,handlerName))) directFixtureTriggerBindings.push(binding);
 }
 return {format:"powerhub-cba-hosted-import-audit-v2",routineCount:routines.length,
  triggerCount:triggers.length,unclassifiedTriggerCount,directFixtureTriggerBindings,
  staticRoutineConsumerFrontiers:staticConsumerFrontiers(routines,isolatedIdentities),
  supportInbox:supportInboxAudit(routines,bindings,sql),
  transitiveConsumersVerified:false,
  isolatedRoutineCount:isolated.length,isolatedRoutines:isolated,
  disposableGuardsAbsent:isolated.length===0, hostedInstallApproved:false};
}

if (process.argv[1] && import.meta.url===pathToFileURL(process.argv[1]).href) {
 try {
  if (process.argv.length!==3) throw new Error("usage: node pr359-cba-audit-hosted-import.mjs verified-import.sql");
  const result=inspectHostedImport(readFileSync(process.argv[2],"utf8"));
  console.log(JSON.stringify(result,null,2));
  if (!result.disposableGuardsAbsent||result.unclassifiedTriggerCount||!result.supportInbox.aliasVerified) process.exitCode=2;
 } catch(e) {
  console.error(e.message);
  process.exitCode=1;
 }
}
