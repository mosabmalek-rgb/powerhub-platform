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
const appKinds=["SEQUENCES","FUNCTIONS","TABLES"];
const appDefault=(kind,role)=>"ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON "+kind+" TO "+role+";";
const requiredAppDefaults=appKinds.flatMap(kind=>["postgres","service_role"].map(role=>appDefault(kind,role))).sort();
const optionalAppDefaults=appKinds.flatMap(kind=>["anon","authenticated"].map(role=>appDefault(kind,role)));
function applicationDefaultPlan(bytes,baseline){
  const collect=b=>b.toString("utf8").split("\n").filter(line=>/^ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public\b/.test(line));
  const expected=collect(bytes).sort(), existing=collect(baseline);
  assert.deepEqual(expected,requiredAppDefaults,"application creation defaults changed");
  assert.equal(new Set(existing).size,existing.length,"duplicate baseline application default");
  assert.ok(requiredAppDefaults.every(line=>existing.includes(line)),"baseline lacks expected application default");
  assert.ok(existing.every(line=>requiredAppDefaults.includes(line)||optionalAppDefaults.includes(line)),"unexpected baseline application default");
  // pg_dump object ACL commands describe changes from PostgreSQL built-in
  // defaults, not from the final per-schema default ACL of this database.
  // Remove only verified per-schema application defaults before creation.
  // The original dump restores the exact source defaults at its end.
  // This runs on a fresh, disposable stack; never change managed defaults.
  const revocations=existing.map(line=>line.replace(" GRANT ALL ON "," REVOKE ALL ON ").replace(" TO "," FROM "));
  return {expected,revocations};
}
// A schema-filtered dump omits global defaults. Restore only this verified,
// restrictive postgres-owned prerequisite, not arbitrary catalog-derived SQL.
export function globalFunctionDefaultPlan(source,baseline){
  const collect=c=>{
    assert.ok(Array.isArray(c.creationDefaults),"creation-default evidence required");
    return c.creationDefaults.filter(d=>d.role==="postgres"&&d.scope==="<global>");
  };
  const expected={role:"postgres",scope:"<global>",objectType:"f",grants:[
    {grantor:"postgres",grantee:"postgres",privilege:"EXECUTE",grantable:false}
  ]};
  assert.deepEqual(collect(source),[expected],"unexpected source global default");
  const existing=collect(baseline);
  // Require the independently observed fresh provider baseline. Do not
  // grant privileges to manufacture a different baseline. Apply the source's
  // restrictive global default only after the dump creates its objects.
  assert.deepEqual(existing,[],"unexpected baseline global default");
  return ["ALTER DEFAULT PRIVILEGES FOR ROLE postgres REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC;"];
}
// The original 20260920170000 migration uses BETWEEN. pg_dump's expanded
// pair of AND comparisons is flattened on parse, changing the raw dump even
// though pg_get_constraintdef(..., true) is unchanged. Reconstitute only the
// exact reviewed expression in the disposable import, never in the source.
const announcementCheck="    CONSTRAINT platform_announcements_audience_roles_check CHECK ((((cardinality(audience_roles) >= 1) AND (cardinality(audience_roles) <= 7)) AND (audience_roles <@ ARRAY['all'::text, 'owner'::text, 'manager'::text, 'accountant'::text, 'collector'::text, 'technician'::text, 'viewer'::text, 'platform_owner'::text, 'platform_admin'::text, 'finance_admin'::text]) AND ((('all'::text = ANY (audience_roles)) AND (cardinality(audience_roles) = 1)) OR (NOT ('all'::text = ANY (audience_roles)))))),";
export function preserveReviewedTableRepresentation(lines,sourceCatalog){
 const exactIndex=(needle,label)=>{
   const matches=lines.flatMap((line,i)=>line===needle?[i]:[]);
   assert.equal(matches.length,1,label);
   return matches[0];
 };
 const tableBounds=name=>{
   const start=exactIndex("CREATE TABLE "+name+" (","reviewed table header changed");
   const end=lines.indexOf(");",start+1);
   assert.ok(end>start,"reviewed table body missing");
   return {start,end};
 };
 if(lines.includes("CREATE TABLE public.platform_announcements (")){
   const {start,end}=tableBounds("public.platform_announcements");
   const i=exactIndex(announcementCheck,"reviewed announcement check changed");
   assert.ok(i>start&&i<end,"announcement constraint outside its table");
   lines[i]=announcementCheck.replace(
     "((cardinality(audience_roles) >= 1) AND (cardinality(audience_roles) <= 7))",
     "(cardinality(audience_roles) BETWEEN 1 AND 7)");
 }
 // pg_dump omits dropped physical slots. These two exact layouts were
 // verified from the original catalog and the historical plan removal.
 // Reproduce the gap with a temporary, dependency-free placeholder only
 // inside creation of an empty table. Drop immediately, before any data
 // or dependent object exists. No historical business column is invented.
 const layouts=[
   {name:"public.tenant_subscriptions",slot:3},
   {name:"public.tenants",slot:5}
 ];
 for(const {name,slot} of layouts){
   if(!lines.includes("CREATE TABLE "+name+" ("))continue;
   const matches=(sourceCatalog.reviewedColumnLayouts??[]).filter(o=>o.schema==="public"&&o.kind==="relation"&&o.id===name+"#r");
   assert.equal(matches.length,1,"reviewed physical slot evidence required");
   const slots=matches[0].slots;
   assert.ok(Array.isArray(slots)&&slots.length>slot,"invalid reviewed slots");
   for(const [i,s] of slots.entries()){
     assert.equal(s.number,i+1,"unexpected physical slot number");
     assert.equal(s.dropped,i+1===slot,"unexpected dropped slot");
     assert.ok(s.dropped?s.name===null:/^[a-z_][a-z0-9_]*$/.test(s.name),"unexpected column name");
   }
   const {start,end}=tableBounds(name);
   const live=slots.filter(s=>!s.dropped).map(s=>s.name);
   const body=lines.slice(start+1,end);
   const observed=body.filter(l=>!l.startsWith("    CONSTRAINT ")).map(l=>{
     const m=/^    ([a-z_][a-z0-9_]*) /.exec(l);
     assert.ok(m,"unexpected reviewed table definition");
     return m[1];
   });
   assert.deepEqual(observed,live,"reviewed live column order changed");
   const placeholder="__cba_restore_dropped_slot";
   assert.ok(!live.includes(placeholder));
   lines.splice(end+1,0,"ALTER TABLE ONLY "+name+" DROP COLUMN "+placeholder+";");
   lines.splice(start+slot,0,"    "+placeholder+" boolean,");
 }
 return lines;
}
// Only source-observed owner-only ACLs may be made explicit. No new role,
// grant option, or effective privilege is introduced. Never modify a managed
// role. The original raw hashes and strict post-import gate remain in force.
const ownerOnlyRelations=[
 ["private.chat_rate_limit_buckets","r"],
 ["private.http_rate_limit_buckets","r"],
 ["private.platform_admin_search_metrics_daily","r"],
 ["private.platform_capability_policies","r"],
 ["private.platform_tenant_search_metrics_daily","r"],
 ["private.powerhub_storage_image_retention_claims","r"],
 ["public.generator_fuel_alert_setting_operations_id_seq","S"],
 ["public.generator_fuel_alert_settings_id_seq","S"],
 ["public.powerhub_fuel_alert_dispatches_id_seq","S"]
];
export function reviewedOwnerAclPlan(sourceCatalog,lines){
 const plan=[];
 for(const [name,kind] of ownerOnlyRelations){
   const ddl=kind==="S"?"CREATE SEQUENCE ":"CREATE TABLE ";
   const prefix=ddl+name+(kind==="S"?"":" (");
   // pg_dump emits an identity-owned sequence as an ALTER TABLE identity
   // clause rather than CREATE SEQUENCE. Match the exact reviewed parent
   // and column; a reference alone is not creation evidence.
   const parent=kind==="S"?name.slice(0,-"_id_seq".length):null;
   const standalone=lines.flatMap((l,i)=>(kind==="S"?l===prefix||l.startsWith(prefix+" "):l===prefix)?[i]:[]);
   const identity=kind==="S"?lines.flatMap((l,i)=>l==="    SEQUENCE NAME "+name&&
     lines[i-1]==="ALTER TABLE "+parent+" ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY ("?[i]:[]):[];
   const evidence=[...standalone,...identity];
   const sourcePresent=(sourceCatalog.objects??[]).some(o=>o.id===name+"#"+kind&&o.kind==="relation");
   if(!evidence.length&&!sourcePresent)continue;
   assert.equal(evidence.length,1,"reviewed owner ACL creation evidence changed");
   const [schema,relname]=name.split(".");
   const matches=(sourceCatalog.objects??[]).filter(o=>o.schema===schema&&o.kind==="relation"&&o.id===name+"#"+kind);
   assert.equal(matches.length,1,"reviewed owner ACL evidence required");
   const o=matches[0];
   assert.equal(o.owner,"postgres");
   assert.equal(o.extension_name,"");
   assert.equal(o.relkind,kind);
   assert.equal(o.acl_is_null,false);
   const privileges=kind==="S"?["SELECT","UPDATE","USAGE"]:["DELETE","INSERT","MAINTAIN","REFERENCES","SELECT","TRIGGER","TRUNCATE","UPDATE"];
   assert.deepEqual(o.acl_grants,privileges.map(p=>["postgres","postgres",p,false]),"reviewed owner-only ACL changed");
   assert.equal(o.acl_sha256,kind==="S"?"4122d7a674a03821a0bb7eeac2f5a9d39469dc13a324ec8b5cd0ac0231f13d16":"d51696be62bea2471822f7114b081fc4989012a076cf2721dc1bf1139b89773d","reviewed raw owner ACL changed");
   plan.push("GRANT ALL PRIVILEGES ON "+(kind==="S"?"SEQUENCE ":"TABLE ")+name+" TO postgres;");
 }
 return plan;
}
export function prepareIndependentRestore(bytes,baseline,sourceCatalog,baselineCatalog){
  const globalPlan=globalFunctionDefaultPlan(sourceCatalog,baselineCatalog);
  const sourceDefaults=managedDefaults(bytes);
  const appPlan=applicationDefaultPlan(bytes,baseline);
  const baselineDefaults=managedDefaults(baseline);
  assert.deepEqual(sourceDefaults,baselineDefaults,"managed default ACL parity required");
  const lines=bytes.toString("utf8").split("\n");
  const ownerAclPlan=reviewedOwnerAclPlan(sourceCatalog,lines);
  preserveReviewedTableRepresentation(lines,sourceCatalog);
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
  const ownerIndex=lines.indexOf("ALTER SCHEMA public OWNER TO pg_database_owner;");
  assert.ok(ownerIndex>publicCreates[0] && ownerIndex<50);
  const footer=lines.flatMap((line,i)=>line==="-- PostgreSQL database dump complete"?[i]:[]);
  assert.equal(footer.length,1,"unexpected dump completion marker");
  const lastAppDefault=Math.max(...appPlan.expected.map(line=>lines.indexOf(line)));
  assert.ok(lastAppDefault>ownerIndex && lastAppDefault<footer[0]-1,"unexpected application default placement");
  // Put the schema-filtered, restrictive global default after all source
  // object ACL statements; leave pg_dump's original application defaults.
  lines.splice(footer[0]-1,0,...ownerAclPlan,...globalPlan,"");
  lines.splice(ownerIndex+1,0,...appPlan.revocations);
  return Buffer.from(lines.join("\n"),"utf8");
}
if(process.argv[1] && import.meta.url===pathToFileURL(resolve(process.argv[1])).href){
  assert.equal(process.argv.length,7,"input, fresh baseline dump, two catalog files and new output required");
  const readJson=path=>JSON.parse(readFileSync(path,"utf8"));
  writeFileSync(process.argv[6],prepareIndependentRestore(readFileSync(process.argv[2]),readFileSync(process.argv[3]),readJson(process.argv[4]),readJson(process.argv[5])),{flag:"wx"});
  console.log("PR359_CBA_INDEPENDENT_RESTORE_MANAGED_DEFAULT_ACL_PARITY_PASS count=12; no managed ACL changes");
  console.log("PR359_CBA_INDEPENDENT_RESTORE_APPLICATION_DEFAULT_PLAN_READY; built-in creation defaults, exact source defaults restored at tail");
  console.log("PR359_CBA_INDEPENDENT_RESTORE_GLOBAL_FUNCTION_DEFAULT_PLAN_READY; no grant expansion");
}
