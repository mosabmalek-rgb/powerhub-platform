import assert from "node:assert/strict";
import {readFileSync,writeFileSync} from "node:fs";
import {join,resolve} from "node:path";
import {pathToFileURL} from "node:url";
import {createHash} from "node:crypto";
import {composePackageRepairs} from "./pr359-cba-compose-package-repairs.mjs";
import {schemaComparisonDigest} from "./pr359-cba-compare-schema-packages.mjs";
import {classifyLaunchRoutinePeer} from "./pr359-cba-launch-routine-peer.mjs";

const hash=x=>createHash("sha256").update(x).digest("hex");
const identity=o=>JSON.stringify([o.schema,o.kind,o.id]);
export const paymentReceiptRepairDefinitionPins=Object.freeze({identity:"powerhub_queue_payment_sms(bigint,bigint,bigint,text,bigint,bigint,text,text)",before:"08c3aae09140f570361bd26979c8b214dbaaf551738ee7ac65601c36c625e43b",after:"e4b2f535bdc2190b883c2df17904b970bee0ae5a4a9972f7205e49d114c0afdf"});
export const maintenanceRepairDefinitionPins=Object.freeze({"identity":"powerhub_maintenance_transition_work_order(bigint,bigint,bigint,bigint,text,text,numeric,integer,numeric,numeric,text,text)","before":"9d5f2f29f61c255751d3c06e491065b56c65e43d1ff715cdecb69b32372a76ed","after":"93533732e26a85a37fb0cfcf0a9b33ee8cf0c6d12c7f74e872f85dbb55dd88b6"});
export const staffResetBeginRepairDefinitionPins=Object.freeze({identity:"powerhub_staff_reset_password_begin(bigint,bigint,bigint,bigint)",before:"a228b54155526c7c8aac20ce04a51ec767cf2e0c8eac1044e6b76dd664794f45",after:"4d22c7d2b1555fa85fb39063fe3884e5bf5b7b50cf9804bb55d29f663f5e60c7"});
const assertExactDefinitionPins=(identity,before,after)=>{
 if(identity===paymentReceiptRepairDefinitionPins.identity){
  assert.equal(before,paymentReceiptRepairDefinitionPins.before,"receipt repair original definition fingerprint mismatch");
  assert.equal(after,paymentReceiptRepairDefinitionPins.after,"receipt repair corrected definition fingerprint mismatch");
 }
 if(identity===staffResetBeginRepairDefinitionPins.identity){
  assert.equal(before,staffResetBeginRepairDefinitionPins.before,"staff reset begin original definition fingerprint mismatch");
  assert.equal(after,staffResetBeginRepairDefinitionPins.after,"staff reset begin corrected definition fingerprint mismatch");
 }
 if(identity===maintenanceRepairDefinitionPins.identity){
  assert.equal(before,maintenanceRepairDefinitionPins.before,"maintenance repair original definition fingerprint mismatch");
  assert.equal(after,maintenanceRepairDefinitionPins.after,"maintenance repair corrected definition fingerprint mismatch");
 }
};
const family=o=>o.kind==="function" && (
 (o.schema==="public"&&["powerhub_save_tenant_tweetsms_account(bigint,bigint,text,text,text,text,integer,boolean)","powerhub_record_tenant_tweetsms_test(bigint,bigint,timestamp with time zone,boolean,integer,text)","powerhub_mark_sms_provider_request_started(bigint,bigint,integer)","powerhub_resolve_sms_needs_review(bigint,bigint,text,text)","powerhub_claim_sms_notification(bigint,bigint)",paymentReceiptRepairDefinitionPins.identity,maintenanceRepairDefinitionPins.identity,staffResetBeginRepairDefinitionPins.identity,"powerhub_finalize_expired_subscriber_purge(bigint)","powerhub_create_payment(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid)","powerhub_create_payment_with_discount(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid,numeric,text)","powerhub_refund_subscriber_security_deposit(bigint,bigint,bigint,bigint,numeric,text,bigint,text,text,uuid,boolean)","powerhub_mobile_create_field_reading(bigint,bigint,bigint,bigint,uuid,timestamp with time zone,numeric,text,text,text,text,boolean,boolean,text,double precision,double precision)","powerhub_enforce_single_reading_per_cycle()"].includes(o.id)) ||
 (o.schema==="private"&&["private.chat_create_inbox_notification_for_message()","private.chat_broadcast_message_event()","private.chat_broadcast_receipt_event()"].includes(o.id)) ||
 (o.schema==="public"&&o.id.startsWith("powerhub_admin_complete_generator_owner_provisioning(") &&
 [20,21].includes(o.id.split(",").length)));

// An independently restored table gets a newly allocated, internally owned
// TOAST table name. Keep all edges and verify the original PostgreSQL bytes
// against their raw digest before canonicalizing that one physical identity.
export function catalogGraph(catalog){
 const {objects,incomingRelationEdgePayloads,archivedAlgorithmRootDependencies,...unchanged}=catalog;
 const roots=new Map(archivedAlgorithmRootDependencies.map(r=>[r.identity,r]));
 assert.equal(roots.size,archivedAlgorithmRootDependencies.length,"duplicate catalog root");
 const payloads=new Map();
 for (const {identity,payload} of incomingRelationEdgePayloads){
  const root=roots.get(identity);
  assert.ok(root?.kind==="relation"&&!payloads.has(identity),"unexpected incoming edge payload");
  assert.equal(hash(payload),root.incoming_sha256,"unverifiable raw incoming edge digest");
  const lines=payload.split("\n");
  assert.equal(lines.length,root.incoming_edges,"incomplete raw incoming edges");
  let toast=0;
  const normalized=lines.map(line=>{
   const edge=JSON.parse(line);
   if(edge.peer_catalog!=="pg_class"||edge.peer_type!=="toast table"||
     edge.peer_schema!=="pg_toast"||edge.dependency!=="i"||
     edge.peer_subid!==0||edge.root_subid!==0||
     !/^pg_toast\.pg_toast_[1-9][0-9]*$/.test(edge.peer_identity))return line;
   toast++;
   return line.replace(JSON.stringify(edge.peer_identity),'"<parent-owned-toast>"');
  });
  assert.ok(toast<=1,"ambiguous parent-owned TOAST edges");
  payloads.set(identity,normalized.sort().join("\n"));
 }
 for(const root of roots.values()){
  if(root.kind==="relation")assert.equal(payloads.has(root.identity),root.incoming_edges>0,"missing relation edge evidence");
 }
 return {...unchanged,
  incomingRelationEdgePayloads:[...payloads],
  archivedAlgorithmRootDependencies:[...roots.values()].map(r=>payloads.has(r.identity)
   ?{...r,incoming_sha256:hash(payloads.get(r.identity))}:r)};
}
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
   assertExactDefinitionPins(prior.id,before,after);
   assert.ok(JSON.stringify(metaBefore)===JSON.stringify(metaAfter),"repair changed function metadata");
   deltas.push({identity:prior.id,before,after});
  }else assert.ok(JSON.stringify(prior)===JSON.stringify(observed),"unrelated catalog identity changed");
 }
 assert.equal(expected.size,0,"missing repaired identity");
 assert.equal(deltas.length,19,"expected exactly nineteen verified definition deltas");
 const oldGraph=catalogGraph(original),newGraph=catalogGraph(repaired);
 assert.deepEqual(Object.keys(oldGraph).sort(),Object.keys(newGraph).sort(),"catalog graph field coverage drift");
 for(const [field,value] of Object.entries(oldGraph))
  assert.equal(hash(JSON.stringify(value)),hash(JSON.stringify(newGraph[field])),"catalog graph/metadata drift: "+field);
 return deltas;
}


// Supplemental observed writer-root census. The established lock probe covers
// a narrower ten-family list; this inventory is not an executable call graph.
// Exact overload identities are reported, never inferred from a bare name.
export const supplementalWriterRoots=Object.freeze([
 "powerhub_inventory_transfer_stock","powerhub_inventory_return_to_supplier",
 "powerhub_financial_gl_post_source","powerhub_maintenance_add_part",
 "powerhub_inventory_record_stock_movement","powerhub_maintenance_transition_work_order"
]);
export function classifySupplementalWriterRoots(original,repaired,deltas){
 const roots=new Set(supplementalWriterRoots), digest=/^[a-f0-9]{64}$/;
 const selected=catalog=>{
  const map=new Map();
  for(const o of catalog.objects){
   if(o.schema!=="public"||o.kind!=="function")continue;
   const root=String(o.id).split("(")[0];
   if(!roots.has(root))continue;
   assert.match(o.id,/^[a-z0-9_]+\([^\n]*\)$/,"unclassified supplemental signature");
   assert.ok(!map.has(o.id),"ambiguous supplemental signature");
   assert.match(o.definition_sha256,digest,"unclassified supplemental definition");
   assert.ok(typeof o.owner==="string"&&o.owner.length&&Array.isArray(o.acl_grants),"unclassified supplemental metadata");
   map.set(o.id,o);
  }
  return map;
 };
 const old=selected(original),next=selected(repaired);
 assert.deepEqual([...old.keys()].sort(),[...next.keys()].sort(),"supplemental routine identity frontier drift");
 const known=new Map(deltas.map(d=>[d.identity,d]));
 assert.equal(known.size,deltas.length,"ambiguous repair delta");
 const routines=[...old].sort(([a],[b])=>a.localeCompare(b)).map(([id,before])=>{
  const after=next.get(id), delta=known.get(id);
  const {definition_sha256:b,...bm}=before,{definition_sha256:a,...am}=after;
  assert.deepEqual(bm,am,"supplemental routine metadata drift");
  if(b!==a)assert.deepEqual(delta,{identity:id,before:b,after:a},"unclassified supplemental body change");
  else assert.equal(delta,undefined,"unexpected supplemental repair delta");
  return {identity:id,before:b,after:a,aclMetadataSha256:hash(JSON.stringify({owner:before.owner,acl_grants:before.acl_grants})),
   classification:b===a?"installed_definition_unchanged":"installed_reviewed_definition_delta",
   installedTransitiveConsumersVerified:false};
 });
 const missing=supplementalWriterRoots.filter(root=>!routines.some(r=>r.identity.startsWith(root+"(")));
 return {scope:"supplemental selected restored writer roots only",
  roots:supplementalWriterRoots.length,routines,missing,allSelectedRootsPresent:missing.length===0,
  globalCallerClosureApproved:false,globalLockOrderApproved:false,hostedCompatibilityApproved:false,releaseAuthorized:false};
}


// Installed peer evidence for the two exact source-bound internal edges.
// pg_depend reports catalog dependencies, not every PL/pgSQL body consumer.
const supplementalInternalEdges=Object.freeze([
 ["powerhub_create_subscriber_with_security_deposit","powerhub_record_security_deposit_receipt",1],
 ["powerhub_financial_gl_correction_readiness","powerhub_financial_gl_reversal_source_proof",2]
]);

// For the mismatch only, classify lexical occurrence locations, not SQL
// control-flow or execution. Do not log body text or argument values.
export function classifyInternalCallSites(body,target){
 assert.match(target,/^[a-z0-9_]+$/);
 const sites=[...body.matchAll(new RegExp("\\bpublic\\."+target+"\\s*\\(","g"))];
 const mask=Array.from({length:body.length},()=>"code");
 const mark=(a,b,kind)=>{for(let i=a;i<b;i++)mask[i]=kind;};
 let i=0, complete=true;
 while(i<body.length){
  const start=i;
  if(body.startsWith("--",i)){
   const end=body.indexOf("\n",i+2);i=end<0?body.length:end;mark(start,i,"line_comment");
  }else if(body.startsWith("/*",i)){
   i+=2;let depth=1;
   while(i<body.length&&depth){if(body.startsWith("/*",i)){depth++;i+=2;}
    else if(body.startsWith("*/",i)){depth--;i+=2;}else i++;}
   if(depth)complete=false;mark(start,i,"block_comment");
  }else if(body[i]==="'"||body[i]==='"'){
   const q=body[i++];let closed=false;
   while(i<body.length){
    if(body[i]===q){if(body[i+1]===q){i+=2;continue;}i++;closed=true;break;}
    if(q==="'"&&body[i]==="\\"){
     // Unknown quote mode: retain an unresolved diagnosis instead of deciding.
     complete=false;
    }
    i++;
   }
   if(!closed)complete=false;mark(start,i,q==="'"?"string_literal":"quoted_identifier");
  }else if(body[i]==="$"){
   const tag=/^\$[a-zA-Z_][a-zA-Z0-9_]*\$|^\$\$/.exec(body.slice(i));
   if(!tag){i++;continue;}
   const end=body.indexOf(tag[0],i+tag[0].length);
   if(end<0){complete=false;i=body.length;}else i=end+tag[0].length;
   mark(start,i,"dollar_literal");
  }else i++;
 }
 return {lexicalMaskComplete:complete,sites:sites.map((m,index)=>{
  const a=m.index,b=a+m[0].length,kinds=new Set(mask.slice(a,b));
  const context=kinds.size===1?[...kinds][0]:"mixed_or_unknown";
  const prefix=body.slice(Math.max(0,a-160),a);
  const keyword=context==="code"?/\b(from|perform|select|join|call|into)\s*$/i.exec(prefix)?.[1]?.toLowerCase()??"other":"not_code";
  return {ordinal:index+1,line:body.slice(0,a).split("\n").length,context:complete?context:"unresolved_quote_mode",
   precedingKeyword:keyword,precedingFragmentSha256:hash(prefix),bodyControlFlowVerified:false};
 })};
}


// Reviewed exact restored body (the historical migration contains one call).
// The archived definition has a separate existing-operation branch, whose
// return exits before the fresh creation path. This is source-path evidence,
// not proof of all execution paths, transaction boundaries or global order.
export function classifyPinnedDepositReceiptPaths(body){
 if(hash(body)!=="81bfc26ad97f1ff0a3c4749e10898acf4b54e1ea4f2d49846cac6f9cc97c07ce")return null;
 const lines=body.split("\n");
 assert.equal(lines[38].trim().toLowerCase(),"if found then");
 assert.equal(lines[64].trim().toLowerCase(),"return;");
 assert.equal(lines[65].trim().toLowerCase(),"end if;");
 assert.match(lines[62].trim().toLowerCase(),/^return query\b/);
 assert.equal(hash(lines.slice(38,66).join("\n")),"ed494a1879f902cbc62ebc9f316cac36c247c2254044b8d5fe072c551bc97a6c");
 assert.equal(hash(lines.slice(55,59).join("\n")),"83e66c02b3530b585857f988e4691c8d0d145a6727791c189d3ba7781fddf474");
 assert.equal(hash(lines.slice(96,101).join("\n")),"709722cb2bd0378db47721c3ea45f72f6fb9360839d1aba778d3661e68449b97");
 const operationLookup=lines.slice(36,39).join("\n");
 assert.match(operationLookup,/public\.offline_sync_operations/);
 assert.match(operationLookup,/\bp_client_operation_id\b/);
 const scope=lines.slice(39,49).join("\n");
 for(const parameter of ["p_tenant_id","p_site_id","p_user_id"])assert.ok(scope.includes(parameter));
 const calls=[...body.matchAll(/\bpublic\.powerhub_record_security_deposit_receipt\s*\(([^)]*)\)/g)];
 assert.equal(calls.length,2);
 const [a,b]=calls.map(m=>m[1].replace(/\s+/g,"").split(","));
 assert.equal(a.length,10);assert.equal(b.length,10);
 assert.deepEqual(a.slice(0,3),["p_tenant_id","p_site_id","p_user_id"]);
 assert.equal(a[3],"v_original.entity_id");assert.equal(b[3],"v_subscriber_id");
 assert.deepEqual(a.filter((_,i)=>i!==3),b.filter((_,i)=>i!==3));
 assert.equal(a[9],"p_security_deposit_operation_id");
 assert.deepEqual(classifyInternalCallSites(body,"powerhub_record_security_deposit_receipt").sites.map(s=>[s.line,s.context,s.precedingKeyword]),[[56,"code","from"],[98,"code","from"]]);
 return {historicalSourceExpectedCalls:1,installedCallSites:2,
  existingOperationReceiptLine:56,existingOperationReturnLine:65,freshReceiptLine:98,
  exactBodyPinned:true,existingOperationBranchExitBeforeFreshPath:true,sameScopeAndReceiptOperationKey:true,
  distinctSubscriberSourceExpressions:true,sourcePathClassification:"pinned_existing_operation_and_fresh_paths",
  runtimeMutualExclusionVerified:false,globalCallerClosureApproved:false,globalLockOrderApproved:false};
}

export function classifySupplementalInternalEdges(catalog,repairedDump){
 assert.equal(typeof repairedDump,"string");
 const funcs=catalog.objects.filter(o=>o.schema==="public"&&o.kind==="function");
 const headers=[...repairedDump.matchAll(/^-- Name: (.+); Type: ([^;]+); Schema: ([^;]+); Owner: (.+)$/gm)];
 const adjacency=new Map(catalog.archivedAlgorithmRootDependencies.map(o=>[o.identity,o]));
 assert.equal(adjacency.size,catalog.archivedAlgorithmRootDependencies.length,"duplicate installed adjacency");
 const byRoot=root=>funcs.filter(o=>o.id.startsWith(root+"("));
 const observed=supplementalWriterRoots.flatMap(root=>byRoot(root).map(r=>{
  const edge=adjacency.get(r.id);
  if(!edge)return {identity:r.id,classification:"missing_catalog_adjacency",transitiveConsumersVerified:false};
  assert.equal(edge.kind,"function","wrong root adjacency kind");
  for(const k of ["incoming_edges","outgoing_edges","managed_incoming","managed_outgoing","unidentified_incoming","unidentified_outgoing"])
   assert.ok(Number.isSafeInteger(edge[k])&&edge[k]>=0,"invalid root adjacency count");
  for(const k of ["incoming_sha256","outgoing_sha256"])assert.match(edge[k],/^[a-f0-9]{64}$/);
  return {identity:r.id,incoming:edge.incoming_edges,outgoing:edge.outgoing_edges,
   managedIncoming:edge.managed_incoming,managedOutgoing:edge.managed_outgoing,
   unidentifiedIncoming:edge.unidentified_incoming,unidentifiedOutgoing:edge.unidentified_outgoing,
   incomingDigest:edge.incoming_sha256,outgoingDigest:edge.outgoing_sha256,
   classification:"catalog_adjacency_counts_only",transitiveConsumersVerified:false};
 }));
 const edges=supplementalInternalEdges.map(([caller,target,expectedCalls])=>{
  const callers=byRoot(caller),targets=byRoot(target);
  const rows=headers.map((m,i)=>({m,end:headers[i+1]?.index??repairedDump.length}))
   .filter(({m})=>m[2]==="FUNCTION"&&m[3]==="public"&&m[1].startsWith(caller+"("));
  const base={caller,target,expectedCalls,callerOverloads:callers.length,targetOverloads:targets.length,dumpSections:rows.length,
   dynamicConsumersVerified:false,executionVerified:false};
  if(callers.length!==1||rows.length!==1||targets.length!==1)return {...base,classification:"missing_or_ambiguous_installed_family"};
  const {m,end}=rows[0],section=repairedDump.slice(m.index+m[0].length,end);
  const create=section.indexOf("\nCREATE FUNCTION public."+caller+"(");
  if(create<0)return {...base,classification:"unrecognized_dump_declaration"};
  const body=/\bAS (\$[a-zA-Z0-9_]*\$)([\s\S]*?)\1;/.exec(section.slice(create));
  if(!body)return {...base,classification:"unrecognized_dump_body"};
  const count=[...body[2].matchAll(new RegExp("\\bpublic\\."+target+"\\s*\\(","g"))].length;
  const pathClassification=caller==="powerhub_create_subscriber_with_security_deposit"&&target==="powerhub_record_security_deposit_receipt"&&count===2?classifyPinnedDepositReceiptPaths(body[2]):null;
  for(const r of [...callers,...targets])assert.match(r.definition_sha256,/^[a-f0-9]{64}$/);
  return {...base,callerIdentity:callers[0].id,targetIdentity:targets[0].id,
   callerDefinition:callers[0].definition_sha256,targetDefinition:targets[0].definition_sha256,
   callerBodySha256:hash(body[2]),lexicalCallCount:count,
   ...(count!==expectedCalls?{mismatchDiagnosis:classifyInternalCallSites(body[2],target)}:{}),
   ...(pathClassification?{pathClassification}:{}),
   classification:count===expectedCalls?"installed_lexical_count_matches_source_review":pathClassification?"installed_historical_count_diff_pinned_paths":"installed_lexical_count_requires_review"};
 });
 return {scope:"restored catalog adjacency and pg_dump lexical internal edges only",observed,edges,
  allSourceBoundLexicalCountsMatch:edges.every(e=>e.classification==="installed_lexical_count_matches_source_review"),
  allSelectedInstalledEdgeSourcePathsClassified:edges.every(e=>["installed_lexical_count_matches_source_review","installed_historical_count_diff_pinned_paths"].includes(e.classification)),
  globalCallerClosureApproved:false,globalLockOrderApproved:false,externalConsumersVerified:false,releaseAuthorized:false};
}

// Recompose the exact reviewed draft from the archived import and validate the
// independently observed peer receipt. Do not expose executable draft SQL.
export function verifyRepairedPackageReceipt(revision,archive,catalog,receipt) {
 assert.match(revision,/^[a-f0-9]{40}$/);
 const {draftSql,...source}=composePackageRepairs(archive,hash(archive));
 assert.equal(hash(draftSql),source.draftSha256);
 const expected={...source,revision,format:"powerhub-cba-package-repair-disposable-restore-v1",
  disposableRestoreVerified:true,catalogDefinitionDeltas:receipt.catalogDefinitionDeltas,
  otherCatalogUnchanged:true,physicalToastNamesNormalized:true,ddlParityWithExpectedRepair:true,
  providerPrerequisitesUnchanged:true,
  emptyTables:catalog.objects.filter(o=>o.kind==="relation"&&["r","p"].includes(o.relkind)&&!o.extension_name).length,
  hostedInstallAuthorized:false,releaseAuthorized:false};
 assert.deepEqual(receipt,expected,"repaired peer receipt differs from exact archive composition");
 const expectedRoots=catalog.objects.filter(family);
 assert.equal(expectedRoots.length,source.changes.length);
 const roots=new Map(expectedRoots.map(o=>[o.id,o.definition_sha256]));
 for(const delta of receipt.catalogDefinitionDeltas){
  const {identity,before,after}=delta;
  assert.deepEqual(Object.keys(delta).sort(),["after","before","identity"]);
  assert.ok(roots.has(identity),"unexpected or duplicate repaired receipt identity");
  assert.equal(before,roots.get(identity),"repaired peer original catalog digest mismatch");
  assert.match(before,/^[a-f0-9]{64}$/);assert.match(after,/^[a-f0-9]{64}$/);
  assert.notEqual(before,after);
  assertExactDefinitionPins(identity,before,after);
  roots.delete(identity);
 }
 assert.equal(roots.size,0,"missing repaired peer receipt identity");
 assert.ok(receipt.emptyTables>0);
 assert.equal(receipt.remainingFixtureOnlyRoutines,12);
 return {scope:"reproducible repaired draft with independent disposable peer evidence",
  revision,archivedImportSha256:source.inputSha256,repairedDraftSha256:source.draftSha256,
  repairCount:source.changes.length,remainingFixtureOnlyRoutines:source.remainingFixtureOnlyRoutines,
  emptyTables:receipt.emptyTables,disposableRestoreVerified:true,
  archiveIsUnrepaired:true,hostedInstallAuthorized:false,releaseAuthorized:false};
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
 const revision=process.env.GITHUB_SHA;
 assert.match(revision??"",/^[a-f0-9]{40}$/);
 const evidence={...source,revision,format:"powerhub-cba-package-repair-disposable-restore-v1",disposableRestoreVerified:true,
  catalogDefinitionDeltas:deltas,otherCatalogUnchanged:true,physicalToastNamesNormalized:true,ddlParityWithExpectedRepair:true,providerPrerequisitesUnchanged:true,
  emptyTables,hostedInstallAuthorized:false,releaseAuthorized:false};
 verifyRepairedPackageReceipt(revision,archive,original,evidence);
 writeFileSync(out,JSON.stringify(evidence)+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_REPAIRED_PAYMENT_RECEIPT_DEFINITION_PASS full_catalog_pins=true metadata_unchanged=true mounted_approval_verified=false provider_traffic_verified=false hosted=false release_authorized=false");
 console.log("PR359_CBA_REPAIRED_MAINTENANCE_DEFINITION_PASS full_catalog_pins=true metadata_unchanged=true mounted_transition_verified=false hosted=false release_authorized=false");
 console.log("PR359_CBA_SUPPLEMENTAL_WRITER_ROOT_FINGERPRINTS "+JSON.stringify(classifySupplementalWriterRoots(original,repaired,deltas)));
 console.log("PR359_CBA_SUPPLEMENTAL_INTERNAL_EDGE_CLASSIFICATION "+JSON.stringify(classifySupplementalInternalEdges(repaired,bytes("repaired-peer-dump.sql").toString("utf8"))));
 console.log("PR359_CBA_LAUNCH_ROUTINE_PEER_CLASSIFICATION "+JSON.stringify(classifyLaunchRoutinePeer(readFileSync(new URL("../supabase/tests/pr359_cba_repaired_peer_prepare_kernel.sql",import.meta.url),"utf8"),original,repaired,deltas,bytes("repaired-peer-dump.sql").toString("utf8"))));
 console.log("PR359_CBA_REPAIRED_PACKAGE_PEER_PASS deltas=19 ddl_acl_graph_unchanged=true physical_toast_names_normalized=true hosted=false empty_tables="+emptyTables);
}
