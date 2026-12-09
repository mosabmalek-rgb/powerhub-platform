// Prepare an ephemeral schema-only import copy. Keep the original dump intact.
// Existing managed defaults are reconciled without changing privileges; all application ACLs, policies and restriction keys remain intact.
import assert from "node:assert/strict";
import {readFileSync,writeFileSync} from "node:fs";
import {resolve} from "node:path";
import {pathToFileURL} from "node:url";
import {schemaComparisonDigest} from "./pr359-cba-compare-schema-packages.mjs";
const expectedManagedDefaults=["SEQUENCES","FUNCTIONS","TABLES"].flatMap(kind=>
 ["postgres","anon","authenticated","service_role"].map(role=>
  "ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON "+kind+" TO "+role+";")).sort();
function managedDefaults(bytes){
 schemaComparisonDigest(bytes);
 const lines=bytes.toString("utf8").split("\n");
 const entries=lines.filter(line=>/^ALTER DEFAULT PRIVILEGES\b/.test(line)&&/\bsupabase_admin\b/.test(line));
 assert.deepEqual(entries.sort(),expectedManagedDefaults,"managed default ACL differs from reviewed prerequisites");
 return new Set(entries);
}
export function prepareIndependentRestore(bytes,baseline){
  const sourceDefaults=managedDefaults(bytes);
  const baselineDefaults=managedDefaults(baseline);
  assert.deepEqual(sourceDefaults,baselineDefaults,"managed default ACL parity required");
  const lines=bytes.toString("utf8").split("\n");
  const settings=lines.flatMap((line,i)=>line==="SET row_security = off;"?[i]:[]);
  const publicCreates=lines.flatMap((line,i)=>line==="CREATE SCHEMA public;"?[i]:[]);
  assert.equal(settings.length,1,"unexpected dump row-security setting");
  assert.equal(publicCreates.length,1,"unexpected public namespace declaration");
  assert.ok(settings[0]>4 && settings[0]<24 && publicCreates[0]>settings[0] && publicCreates[0]<50,"unexpected dump header");
  assert.ok(lines.slice(publicCreates[0]+1,publicCreates[0]+5).includes("ALTER SCHEMA public OWNER TO pg_database_owner;"),"unexpected public namespace owner");
  // The caller must independently establish that public already exists with
  // precisely this owner in a newly started disposable Supabase project.
  lines[publicCreates[0]]="CREATE SCHEMA IF NOT EXISTS public;";
  // This is schema only. Keep row security on even in the import session.
  lines[settings[0]]="SET row_security = on;";
  // Do not reissue commands for a managed role that the restoring role
  // cannot administer. Only these twelve exact, already-present statements
  // are redundant; retain line positions and require post-import dump parity.
  for(let i=0;i<lines.length;i++){
    if(sourceDefaults.has(lines[i]))lines[i]="-- verified existing managed default ACL; no change";
  }
  return Buffer.from(lines.join("\n"),"utf8");
}
if(process.argv[1] && import.meta.url===pathToFileURL(resolve(process.argv[1])).href){
  assert.equal(process.argv.length,5,"input, fresh baseline dump and new output file required");
  writeFileSync(process.argv[4],prepareIndependentRestore(readFileSync(process.argv[2]),readFileSync(process.argv[3])),{flag:"wx"});
  console.log("PR359_CBA_INDEPENDENT_RESTORE_MANAGED_DEFAULT_ACL_PARITY_PASS count=12; no managed ACL changes");
}
