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
 let unclassifiedTriggerCount=0;
 for(const trigger of triggers){
  const m=trigger.text.match(triggerBinding);
  if(!m){unclassifiedTriggerCount++;continue;}
  const [name,tableSchema,tableName,handlerSchema,handlerName]=m.slice(1).map(unquote);
  if(fixtureHandlers.has(key(handlerSchema,handlerName))) directFixtureTriggerBindings.push({
   name,tableSchema,tableName,handlerSchema,handlerName
  });
 }
 return {format:"powerhub-cba-hosted-import-audit-v2",routineCount:routines.length,
  triggerCount:triggers.length,unclassifiedTriggerCount,directFixtureTriggerBindings,
  transitiveConsumersVerified:false,
  isolatedRoutineCount:isolated.length,isolatedRoutines:isolated,
  disposableGuardsAbsent:isolated.length===0, hostedInstallApproved:false};
}

if (process.argv[1] && import.meta.url===pathToFileURL(process.argv[1]).href) {
 try {
  if (process.argv.length!==3) throw new Error("usage: node pr359-cba-audit-hosted-import.mjs verified-import.sql");
  const result=inspectHostedImport(readFileSync(process.argv[2],"utf8"));
  console.log(JSON.stringify(result,null,2));
  if (!result.disposableGuardsAbsent||result.unclassifiedTriggerCount) process.exitCode=2;
 } catch(e) {
  console.error(e.message);
  process.exitCode=1;
 }
}
