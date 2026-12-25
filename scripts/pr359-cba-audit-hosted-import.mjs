import {readFileSync} from "node:fs";
import {pathToFileURL} from "node:url";

const section = /^-- Name: (.+); Type: ([^;]+); Schema: ([^;]+); Owner:.*$/gm;
const fixtureDatabase = /\bcurrent_database\s*\(\s*\)[^;\n]*'pr359_runtime_integration_test'/i;
const disposableError = /\bRAISE\s+EXCEPTION\s+'([A-Z0-9_]+DISPOSABLE_ONLY)'/gi;

// Static admission evidence for a verified pg_dump import; never an installer.
export function inspectHostedImport(sql) {
 const headers = [...sql.matchAll(section)];
 const routines = headers.map((h, i)=>({
  name: h[1], type:h[2], schema:h[3], text:sql.slice(h.index+h[0].length, headers[i+1]?.index)
 })).filter(e=>e.type==="FUNCTION"||e.type==="PROCEDURE");
 if (!routines.length) throw new Error("no pg_dump routine inventory detected");
 const isolated = routines.flatMap(r=>{
  const body=r.text.split(/^--\s*$/m).join("\n");
  const hasFixtureDatabase=fixtureDatabase.test(body);
  const errors=[...body.matchAll(disposableError)].map(x=>x[1]);
  return hasFixtureDatabase||errors.length?[{identity:r.schema+"."+r.name,hasFixtureDatabase,errors:[...new Set(errors)]}]:[];
 });
 return {format:"powerhub-cba-hosted-import-audit-v1",routineCount:routines.length,
  isolatedRoutineCount:isolated.length,isolatedRoutines:isolated,
  disposableGuardsAbsent:isolated.length===0, hostedInstallApproved:false};
}

if (process.argv[1] && import.meta.url===pathToFileURL(process.argv[1]).href) {
 try {
  if (process.argv.length!==3) throw new Error("usage: node pr359-cba-audit-hosted-import.mjs verified-import.sql");
  const result=inspectHostedImport(readFileSync(process.argv[2],"utf8"));
  console.log(JSON.stringify(result,null,2));
  if (!result.disposableGuardsAbsent) process.exitCode=2;
 } catch(e) {
  console.error(e.message);
  process.exitCode=1;
 }
}
