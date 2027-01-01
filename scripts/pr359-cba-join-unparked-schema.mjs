// Same-revision comparison only. No SQL execution, no new normalization and
// no worker/runtime/hosted installation approval.
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {verifyPeerCatalog,verifyRepairedPackageReceipt,catalogGraph} from "./pr359-cba-verify-repaired-peer.mjs";
import {composePackageRepairs} from "./pr359-cba-compose-package-repairs.mjs";
import {schemaComparisonDigest} from "./pr359-cba-compare-schema-packages.mjs";
const hash=x=>createHash("sha256").update(x).digest("hex");
const json=(read,name)=>JSON.parse(read(name));

export function verifyCrossRestoreCatalogs(original,parkedRepaired,unparkedRepaired,expectedDeltas){
 const parked=verifyPeerCatalog(original,parkedRepaired);
 assert.deepEqual(parked,expectedDeltas,"parked catalog delta list differs");
 try{
  const joined=verifyPeerCatalog(original,unparkedRepaired);
  assert.deepEqual(joined,parked,"unparked catalog delta list differs");
  return joined;
 }catch(error){
  // Diagnostics reuse the comparator's exact TOAST-only projection, not
  // another transformation. No routine text, customer rows, or raw edge bodies.
  const a=new Map(catalogGraph(original).incomingRelationEdgePayloads);
  const b=new Map(catalogGraph(unparkedRepaired).incomingRelationEdgePayloads);
  const roots=[];
  for(const id of new Set([...a.keys(),...b.keys()])){
   const left=a.get(id),right=b.get(id);
   if(left!==right)roots.push({rootSha256:hash(id),parkedIncomingSha256:left===undefined?null:hash(left),
    unparkedIncomingSha256:right===undefined?null:hash(right),parkedEdgeCount:left===undefined?0:left.split("\n").length,
    unparkedEdgeCount:right===undefined?0:right.split("\n").length});
  }
  console.error("CBA_UNPARKED_JOIN_DENIED "+JSON.stringify({field:String(error.message).split("\n")[0],rootDiffCount:roots.length,roots:roots.slice(0,20)}));
  throw error;
 }
}
function verifyChecksumList(read,manifestName,names){
 const lines=read(manifestName).toString("utf8").trimEnd().split("\n");
 const entries=new Map();
 for(const line of lines){
  const m=/^([a-f0-9]{64})  ([a-z0-9.-]+)$/.exec(line);
  assert.ok(m&&names.includes(m[2])&&!entries.has(m[2]),"unexpected join checksum entry");
  entries.set(m[2],m[1]);
 }
 assert.equal(entries.size,names.length);
 for(const n of names)assert.equal(hash(read(n)),entries.get(n),"join checksum mismatch: "+n);
}
export function verifyUnparkedSchemaJoin(revision,readVerified,readParked,readObserved){
 assert.match(revision,/^[a-f0-9]{40}$/);
 verifyChecksumList(readParked,"SHA256SUMS",["parked-original-catalog.json","parked-repaired-catalog.json","parked-schema-join-receipt.json"]);
 verifyChecksumList(readObserved,"unparked-SHA256SUMS",["unparked-repaired-catalog.json","rollback-repaired-catalog.json","unparked-schema-proof.json"]);
 const manifest=readVerified("verified-candidate-manifest.txt").toString("utf8").trimEnd().split("\n");
 for(const line of ["commit="+revision,"independent_restore_passed=true","release_authorized=false","candidate_only=true"])assert.ok(manifest.includes(line));
 const parked=json(readParked,"parked-schema-join-receipt.json"),observed=json(readObserved,"unparked-schema-proof.json");
 const original=json(readParked,"parked-original-catalog.json"),repaired=json(readParked,"parked-repaired-catalog.json"),actual=json(readObserved,"unparked-repaired-catalog.json");
 assert.equal(parked.format,"powerhub-cba-parked-schema-join-v1");assert.equal(observed.format,"powerhub-cba-unparked-schema-observation-v1");
 assert.equal(parked.revision,revision);assert.equal(observed.revision,revision);assert.equal(parked.imageId,observed.imageId);
 const source=readVerified("application-schema.sql"),archive=readVerified("verified-import.sql"),sourceCatalog=readVerified("candidate-catalog.json"),sourceReceipt=readVerified("repaired-package-disposable-receipt.json"),pkg=hash(readVerified("source-SHA256SUMS"));
 for(const r of [parked,observed]){
  assert.equal(r.sourceApplicationSha256,hash(source));assert.equal(r.sourceCatalogSha256,hash(sourceCatalog));assert.equal(r.sourcePackageChecksumsSha256,pkg);
  assert.equal(r.emptyTables,188);assert.equal(r.hosted,false);assert.equal(r.releaseAuthorized??r.release_authorized,false);
 }
 assert.equal(parked.verifiedPackageChecksumsSha256,hash(readVerified("SHA256SUMS")));
 assert.equal(parked.independentRepairedReceiptSha256,hash(sourceReceipt));
 assert.equal(parked.originalCatalogSha256,hash(readParked("parked-original-catalog.json")));
 assert.equal(parked.repairedCatalogSha256,hash(readParked("parked-repaired-catalog.json")));
 assert.equal(observed.observedCatalogSha256,hash(readObserved("unparked-repaired-catalog.json")));
 const receipt=JSON.parse(sourceReceipt),verified=verifyRepairedPackageReceipt(revision,archive,original,receipt);
 assert.equal(parked.archiveSha256,hash(archive));assert.equal(observed.archive_sha256,parked.archiveSha256);
 assert.equal(parked.archiveSha256,verified.archivedImportSha256);assert.equal(observed.draft_sha256,parked.draftSha256);assert.equal(parked.draftSha256,verified.repairedDraftSha256);
 const expectedDump=schemaComparisonDigest(Buffer.from(composePackageRepairs(source,hash(source)).draftSql));
 assert.equal(parked.repairedDumpComparisonSha256,expectedDump);assert.equal(observed.repairedDumpComparisonSha256,expectedDump);
 for(const k of ["workerVisibleQueueAndJobsAbsent","networkInterfacesOnlyLoopback","providerHooksUnchanged","disposableClientsDrained","ordered_classes_equal","independentArchiveJoinStillRequired"])assert.equal(observed[k],true);
 for(const k of ["workerIsolationApproved","parkedGateWaived","runtimeCloneSafe","hostedInstallAuthorized","independentCatalogParityVerified","hosted_import_authorized","release_authorized"])assert.equal(observed[k],false);
 assert.deepEqual(parked.deltas,receipt.catalogDefinitionDeltas);
 const joined=verifyCrossRestoreCatalogs(original,repaired,actual,receipt.catalogDefinitionDeltas);
 assert.equal(joined.length,17);
 const rollback=observed.rollbackRehearsal,prelude=rollback.prelude;
 assert.equal(rollback.scope,"disposable-only");assert.equal(rollback.committed,false);assert.equal(rollback.hosted,false);
 assert.match(rollback.baselineBeforeSha256,/^[a-f0-9]{64}$/);assert.equal(rollback.baselineBeforeSha256,rollback.baselineAfterSha256);
 assert.equal(rollback.stagedCatalogSha256,hash(readObserved("rollback-repaired-catalog.json")));
 assert.equal(prelude.format,"powerhub-cba-disposable-rollback-prelude-v1");assert.equal(prelude.draft_sha256,parked.draftSha256);
 assert.equal(prelude.only_four_prelude_settings_changed,true);assert.equal(prelude.hosted_import_authorized,false);assert.equal(prelude.release_authorized,false);
 assert.equal(prelude.statements,observed.total_top_level_statements);
 const draft=Buffer.from(composePackageRepairs(archive,hash(archive)).draftSql).toString("utf8");
 const old="SET statement_timeout = 0;\nSET lock_timeout = 0;\nSET idle_in_transaction_session_timeout = 0;\nSET transaction_timeout = 0;\n";
 const bounded="SET statement_timeout = '120s';\nSET lock_timeout = '5s';\nSET idle_in_transaction_session_timeout = '60s';\nSET transaction_timeout = '180s';\n";
 const header=/^--\n-- PostgreSQL database dump\n--\n\n\\restrict [A-Za-z0-9]+\n\n-- Dumped from database version 17\.12\n-- Dumped by pg_dump version 17\.12\n\n/;
 const match=header.exec(draft);assert.ok(match&&draft.slice(match[0].length).startsWith(old),"reviewed rollback prelude drift");
 const staged=draft.slice(0,match[0].length)+bounded+draft.slice(match[0].length+old.length);
 assert.equal(prelude.bounded_sha256,hash(staged));
 const rollbackJoined=verifyCrossRestoreCatalogs(original,repaired,json(readObserved,"rollback-repaired-catalog.json"),receipt.catalogDefinitionDeltas);
 assert.deepEqual(rollbackJoined,joined);
 return {format:"powerhub-cba-unparked-schema-joined-proof-v1",revision,archiveSha256:parked.archiveSha256,draftSha256:parked.draftSha256,
  repairedDumpComparisonSha256:expectedDump,emptyTables:188,definitionDeltas:17,parkedCatalogParityVerified:true,rollbackRehearsalVerified:true,rollbackBaselineSha256:rollback.baselineBeforeSha256,
  hosted:false,workerIsolationApproved:false,parkedGateWaived:false,runtimeCloneSafe:false,hostedInstallAuthorized:false,releaseAuthorized:false};
}
