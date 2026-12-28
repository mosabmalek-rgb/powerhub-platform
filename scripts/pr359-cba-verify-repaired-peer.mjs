import assert from "node:assert/strict";
import {readFileSync,writeFileSync} from "node:fs";
import {join,resolve} from "node:path";
import {pathToFileURL} from "node:url";
import {createHash} from "node:crypto";
import {composePackageRepairs} from "./pr359-cba-compose-package-repairs.mjs";
import {schemaComparisonDigest} from "./pr359-cba-compare-schema-packages.mjs";

const hash=x=>createHash("sha256").update(x).digest("hex");
const identity=o=>JSON.stringify([o.schema,o.kind,o.id]);
const family=o=>o.kind==="function" && (
 (o.schema==="private"&&o.id==="private.chat_create_inbox_notification_for_message()") ||
 (o.schema==="public"&&o.id.startsWith("powerhub_admin_complete_generator_owner_provisioning(") &&
 [20,21].includes(o.id.split(",").length)));

export function verifyPeerCatalog(original,repaired) {
 const expected=new Map(original.objects.map(o=>[identity(o),o]));
 assert.equal(expected.size,original.objects.length,"duplicate archived catalog identity");
 const deltas=[];
 for(const observed of repaired.objects){
  const key=identity(observed), prior=expected.get(key);
  assert.ok(prior,"duplicate or unexpected repaired identity");
  expected.delete(key);
  if(family(prior)){
   const {definition_sha256:before,...metaBefore}=prior;
   const {definition_sha256:after,...metaAfter}=observed;
   assert.match(before,/^[a-f0-9]{64}$/);assert.match(after,/^[a-f0-9]{64}$/);
   assert.notEqual(before,after,"one approved function did not change");
   assert.ok(JSON.stringify(metaBefore)===JSON.stringify(metaAfter),"repair changed function metadata");
   deltas.push({identity:prior.id,before,after});
  }else assert.ok(JSON.stringify(prior)===JSON.stringify(observed),"unrelated catalog identity changed");
 }
 assert.equal(expected.size,0,"missing repaired identity");
 assert.equal(deltas.length,3,"expected exactly three verified definition deltas");
 const {objects:oldObjects,...oldGraph}=original;
 const {objects:newObjects,...newGraph}=repaired;
 assert.equal(hash(JSON.stringify(oldGraph)),hash(JSON.stringify(newGraph)),"catalog graph/default ACL drift");
 return deltas;
}

if(process.argv[1]&&import.meta.url===pathToFileURL(resolve(process.argv[1])).href){
 assert.equal(process.argv.length,4);
 const [work,out]=process.argv.slice(2);
 const bytes=name=>readFileSync(join(work,name));
 const json=name=>JSON.parse(bytes(name));
 const source=json("repaired-source.json");
 const archive=bytes("import.sql");
 assert.equal(hash(archive),source.inputSha256);
 const original=json("catalog.json"), repaired=json("repaired-peer-catalog.json");
 const deltas=verifyPeerCatalog(original,repaired);
 const archiveDump=bytes("restored.sql");
 const {draftSql,changes}=composePackageRepairs(archiveDump,hash(archiveDump));
 assert.deepEqual(changes,source.changes,"dump and input repairs differ");
 assert.equal(schemaComparisonDigest(bytes("repaired-peer-dump.sql")),schemaComparisonDigest(Buffer.from(draftSql)),
  "executed DDL changed beyond the exact reviewed function bodies");
 const emptyTables=Number(bytes("repaired-peer-empty.txt").toString().trim());
 assert.equal(emptyTables,repaired.objects.filter(o=>o.kind==="relation"&&["r","p"].includes(o.relkind)&&!o.extension_name).length);
 assert.ok(emptyTables>0);
 assert.equal(source.remainingFixtureOnlyRoutines,12);
 assert.equal(source.disposableRestoreVerified,false);
 const evidence={...source,format:"powerhub-cba-package-repair-disposable-restore-v1",disposableRestoreVerified:true,
  catalogDefinitionDeltas:deltas,otherCatalogUnchanged:true,ddlParityWithExpectedRepair:true,providerPrerequisitesUnchanged:true,
  emptyTables,hostedInstallAuthorized:false,releaseAuthorized:false};
 writeFileSync(out,JSON.stringify(evidence)+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_REPAIRED_PACKAGE_PEER_PASS deltas=3 ddl_acl_graph_unchanged=true hosted=false empty_tables="+emptyTables);
}
