// Prepare an ephemeral schema-only import copy. Keep the original dump intact.
// No role grants, policies, object definitions, or restriction keys are stripped.
import assert from "node:assert/strict";
import {readFileSync,writeFileSync} from "node:fs";
import {resolve} from "node:path";
import {pathToFileURL} from "node:url";
import {schemaComparisonDigest} from "./pr359-cba-compare-schema-packages.mjs";
export function prepareIndependentRestore(bytes){
  schemaComparisonDigest(bytes);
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
  return Buffer.from(lines.join("\n"),"utf8");
}
if(process.argv[1] && import.meta.url===pathToFileURL(resolve(process.argv[1])).href){
  assert.equal(process.argv.length,4,"input and new output file required");
  writeFileSync(process.argv[3],prepareIndependentRestore(readFileSync(process.argv[2])),{flag:"wx"});
}
