import {test} from "node:test";
import assert from "node:assert/strict";
import {spawnSync} from "node:child_process";
import {existsSync,mkdtempSync,readFileSync,rmSync,writeFileSync} from "node:fs";
import {tmpdir} from "node:os";
import {join} from "node:path";
import {compareRestoreMetadata,classifyObjectParity,summarizeGrantDifferences,summarizeReviewedColumnLayouts,summarizeDumpSections,compareManagedRootEdges} from "./pr359-cba-restore-parity.mjs";
const fn={schema:"public",kind:"function",id:"sample()",anon_execute:false,acl_sha256:"a"};
const relation={schema:"private",kind:"relation",id:"private.t#r",rls:true};
const defaults={role:"postgres",scope:"<global>",objectType:"f",grants:[]};
const source={schemas:["public","private"],objects:[fn,relation],creationDefaults:[defaults]};
test("reports creation-default differences even if all final objects match",()=>{
 const baseline={...source,creationDefaults:[]};
 const r=compareRestoreMetadata(source,baseline,source);
 assert.equal(r.metadataEqual,true);assert.equal(r.baselineDefaults.equal,false);assert.equal(r.objects.exact,2);
});
test("rejects privilege drift, missing identities and final default drift",()=>{
 const restored={...source,objects:[{...fn,anon_execute:true,acl_sha256:"b"}],creationDefaults:[{...defaults,grants:["different"]}]};
 const r=compareRestoreMetadata(source,source,restored);
 assert.equal(r.metadataEqual,false);assert.equal(r.objects.exact,0);assert.equal(r.objects.byField.anon_execute,1);assert.equal(r.objects.missing.length,1);
 assert.equal(r.restoredDefaults.byField.grants,1);assert.equal(r.releaseAuthorized,false);
 assert.throws(()=>compareRestoreMetadata(source,source,{...source,objects:[fn,fn]}),/duplicate/);
});

test("distinguishes normalized ACL parity from strict raw parity without authorizing",()=>{
 const a={...fn,normalized_acl_sha256:"a".repeat(64),acl_is_null:true};
 const b={...a,acl_sha256:"different raw representation",acl_is_null:false};
 const c={...b,normalized_acl_sha256:"b".repeat(64)};
 assert.deepEqual(classifyObjectParity([a],[b]),{matched:1,strictEqual:0,normalizedOnly:1,substantiveOrUnresolved:0});
 assert.equal(classifyObjectParity([a],[c]).substantiveOrUnresolved,1);
 assert.equal(classifyObjectParity([a],[{...b,anon_execute:true}]).substantiveOrUnresolved,1);
 assert.equal(classifyObjectParity([fn],[{...fn,acl_sha256:"other"}]).substantiveOrUnresolved,1);
 const x={...source,objects:[a]},y={...source,objects:[b]};
 assert.equal(compareRestoreMetadata(x,x,y).metadataEqual,false);
 assert.equal(compareRestoreMetadata(x,x,y).releaseAuthorized,false);
 const rel={...relation,acl_sha256:"a",catalog_structure_sha256:"b",normalized_acl_sha256:"c".repeat(64),normalized_catalog_structure_sha256:"d".repeat(64)};
 assert.equal(classifyObjectParity([rel],[{...rel,catalog_structure_sha256:"e"}]).normalizedOnly,1);
 assert.equal(classifyObjectParity([rel],[{...rel,normalized_catalog_structure_sha256:"e".repeat(64)}]).substantiveOrUnresolved,1);
});

test("counts grant differences with direction and grant option, without authorizing",()=>{
 const row={...fn,acl_grants:[["owner","role","EXECUTE",false]]};
 const after={...row,acl_grants:[["owner","role","EXECUTE",true]]};
 const result=summarizeGrantDifferences([row],[after]);
 assert.equal(result.different,1);assert.equal(result.missingTuples,1);assert.equal(result.extraTuples,1);
 assert.deepEqual(result.byPrivilege,{"function:EXECUTE:not_grantable":{missing:1,extra:0},"function:EXECUTE:grantable":{missing:0,extra:1}});
 assert.equal(summarizeGrantDifferences([row],[row]).equal,1);
 assert.equal(summarizeGrantDifferences([fn],[row]).missingEvidence,1);
 assert.throws(()=>summarizeGrantDifferences([row],[{...row,acl_grants:[...row.acl_grants,...row.acl_grants]}]),/duplicate/);
});

test("classifies only reviewed dropped-slot compaction with unchanged ordered live names",()=>{
 const row={schema:"public",kind:"relation",id:"public.tenants#r",slots:[
  {number:1,name:"id",dropped:false},{number:2,name:null,dropped:true},{number:3,name:"name",dropped:false}]};
 const restored={...row,slots:[{number:1,name:"id",dropped:false},{number:2,name:"name",dropped:false}]};
 assert.equal(summarizeReviewedColumnLayouts([row],[restored])[0].reviewedCompaction,true);
 assert.equal(summarizeReviewedColumnLayouts([row],[row])[0].physicalEqual,true);
 const drift={...restored,slots:[{number:1,name:"name",dropped:false},{number:2,name:"id",dropped:false}]};
 assert.equal(summarizeReviewedColumnLayouts([row],[drift])[0].reviewedCompaction,false);
 const obj={...relation,schema:"public",id:row.id,acl_sha256:"a",catalog_structure_sha256:"b",
   normalized_acl_sha256:"c".repeat(64),normalized_catalog_structure_sha256:"d".repeat(64)};
 const next={...obj,catalog_structure_sha256:"e"};
 const src={...source,objects:[obj],reviewedColumnLayouts:[row]};
 const good={...src,objects:[next],reviewedColumnLayouts:[restored]};
 const bad={...good,reviewedColumnLayouts:[drift]};
 assert.equal(compareRestoreMetadata(src,src,good).objectParityClassification.normalizedOnly,1);
 assert.equal(compareRestoreMetadata(src,src,good).metadataEqual,false);
 assert.equal(compareRestoreMetadata(src,src,bad).objectParityClassification.substantiveOrUnresolved,1);
 assert.equal(compareRestoreMetadata(src,src,bad).releaseAuthorized,false);
});

test("dump section evidence reports changed, missing, extra and order without accepting drift",()=>{
 const section=(name,type,body)=>["--","-- Name: "+name+"; Type: "+type+"; Schema: public; Owner: postgres","--","",body,"",""];
 const table=section("sample","TABLE","CREATE TABLE public.sample (id bigint);");
 const acl=section("sample","ACL","GRANT SELECT ON public.sample TO reader;");
 const index=section("sample_idx","INDEX","CREATE INDEX sample_idx ON public.sample(id);");
 const dump=(key,sections)=>Buffer.from(["--","-- PostgreSQL database dump","--","","\\restrict "+key,"",...sections.flat(),"--","-- PostgreSQL database dump complete","--","","\\unrestrict "+key,""].join("\n"));
 const first=dump("abc",[table,acl,index]);
 const identical=dump("def",[table,acl,index]);
 assert.equal(summarizeDumpSections(first,identical).dumpEqual,true);
 assert.equal(summarizeDumpSections(first,identical).exact,5);
 const altered=dump("ghi",[index,section("sample","TABLE","CREATE TABLE public.sample (id text);"),section("other","TABLE","CREATE TABLE public.other (id bigint);")]);
 const r=summarizeDumpSections(first,altered);
 assert.equal(r.dumpEqual,false);
 assert.equal(r.commonOrderEqual,false);
 assert.deepEqual([r.changed,r.missing,r.extra],[1,1,1]);
 assert.deepEqual(r.byType.TABLE,{changed:1,missing:0,extra:1});
 assert.equal(r.byType.ACL.missing,1);
 assert.equal(r.releaseAuthorized,false);
 assert.ok(!JSON.stringify(r).includes("CREATE TABLE"));
});
test("missing reviewed physical-layout evidence cannot classify an unresolved relation as normalized-only",()=>{
 const a={...relation,schema:"public",id:"public.tenants#r",acl_sha256:"a",
   catalog_structure_sha256:"b",normalized_acl_sha256:"c".repeat(64),
   normalized_catalog_structure_sha256:"d".repeat(64)};
 const src={...source,objects:[a]};
 const dst={...src,objects:[{...a,catalog_structure_sha256:"e"}]};
 const r=compareRestoreMetadata(src,src,dst);
 assert.equal(r.objectParityClassification.normalizedOnly,0);
 assert.equal(r.objectParityClassification.substantiveOrUnresolved,1);
 assert.equal(r.metadataEqual,false);
});

test("managed root dependency parity rejects missing, substituted and duplicate edges",()=>{
 const edge={identity:fn.id,direction:"outgoing",peerSchema:"auth",peer:{peer_schema:"auth",peer_identity:"auth.users",peer_catalog:"pg_class",peer_type:"table",peer_subid:0,root_subid:0,dependency:"n"},multiplicity:1};
 const cat=(edges)=>({...source,archivedAlgorithmRootDependencies:[{identity:fn.id,managed_incoming:0,managed_outgoing:edges.reduce((s,e)=>s+e.multiplicity,0)},{identity:relation.id,managed_incoming:0,managed_outgoing:0}],managedRootDependencyEdges:edges});
 const a=cat([edge]),b=cat([{...edge,peer:{...edge.peer,peer_identity:"auth.sessions"}}]);
 assert.equal(compareManagedRootEdges(a,a).equal,true);
 assert.equal(compareManagedRootEdges(a,cat([])).equal,false);
 assert.deepEqual([compareManagedRootEdges(a,b).missing.length,compareManagedRootEdges(a,b).extra.length],[1,1]);
 assert.equal(compareManagedRootEdges(a,cat([{...edge,multiplicity:2}])).equal,false);
 assert.throws(()=>compareManagedRootEdges(a,cat([edge,edge])),/duplicate managed edge/);
 assert.throws(()=>compareManagedRootEdges(a,{...a,managedRootDependencyEdges:[]}),/adjacency count mismatch/);
 assert.equal(compareManagedRootEdges(a,a).providerSchemaOwnershipApproved,false);
});

test("restored target evidence is cleaned without removing unexpected files",t=>{
 const restoreSource=readFileSync(new URL("./pr359-cba-independent-restore.sh",import.meta.url),"utf8");
 const traps=restoreSource.split("\n").filter(line=>line.startsWith("trap 'rm -f -- ")&&line.endsWith("' EXIT"));
 assert.equal(traps.length,1);
 const owned=["restored-lock-cohort.txt","restored-target-catalog-readiness.json"];
 for(const extra of [false,true]){
  const work=mkdtempSync(join(tmpdir(),"cba-restore-cleanup-test-"));
  t.after(()=>rmSync(work,{recursive:true,force:true}));
  for(const file of owned)writeFileSync(join(work,file),"fixture");
  if(extra)writeFileSync(join(work,"unexpected"),"preserve");
  const result=spawnSync("bash",["-ec",traps[0]],{env:{PATH:process.env.PATH,work},encoding:"utf8"});
  assert.ifError(result.error);
  assert.equal(result.status,extra?1:0,result.stderr);
  assert.equal(existsSync(work),extra);
  assert.equal(existsSync(join(work,"unexpected")),extra);
  assert.ok(owned.every(file=>!existsSync(join(work,file))));
 }
});
