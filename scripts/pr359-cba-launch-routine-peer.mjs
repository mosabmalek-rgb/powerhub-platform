import assert from "node:assert/strict";
import {createHash} from "node:crypto";
const sha=x=>createHash("sha256").update(x).digest("hex");
const digest=/^[a-f0-9]{64}$/;
// Read-only join of existing independently restored peer and checked-in fixture kernel.
// No SQL execution, prepared routine admission, connection, or activation authority.
export function classifyLaunchRoutinePeer(kernel,original,repaired,deltas,repairedDump){
 const section=(from,to)=>{assert.equal(kernel.split(from).length,2);const s=kernel.indexOf(from)+from.length,e=kernel.indexOf(to,s);assert.ok(e>s);return kernel.slice(s,e);};
 const pins=[...section("DO $overlay$","END $overlay$;").matchAll(/\('public\.([^']+)'::regprocedure,'([a-f0-9]{64})','(finance|offline|queue)'\)/g)].map(([,identity,raw,lane])=>({identity,raw,lane}));
 const writers=[...section("DO $finance_writers$","END $finance_writers$;").matchAll(/\('public\.([^']+)'::regprocedure,'([a-f0-9]{64})',/g)].map(([,identity,raw])=>({identity,raw,lane:"finance"}));
 assert.equal(pins.length,12);assert.equal(writers.length,3);
 const all=[...pins,...writers];assert.equal(new Set(all.map(r=>r.identity)).size,15);
 for(const [lane,n] of [["finance",13],["offline",1],["queue",1]])assert.equal(all.filter(r=>r.lane===lane).length,n);
 const map=catalog=>{const rows=catalog.objects.filter(o=>o.schema==="public"&&o.kind==="function");const m=new Map(rows.map(o=>[o.id,o]));assert.equal(m.size,rows.length,"duplicate function identity");return m;};
 const before=map(original),after=map(repaired),delta=new Map(deltas.map(d=>[d.identity,d]));
 assert.equal(delta.size,deltas.length,"duplicate repair identity");
 const adjacent=new Map(repaired.archivedAlgorithmRootDependencies.map(r=>[r.identity,r]));
 assert.equal(adjacent.size,repaired.archivedAlgorithmRootDependencies.length,"duplicate root adjacency");
 const headers=[...repairedDump.matchAll(/^-- Name: (.+); Type: ([^;]+); Schema: ([^;]+); Owner: (.+)$/gm)];
 const routines=all.map(({identity,raw,lane})=>{
  const a=before.get(identity),b=after.get(identity);assert.ok(a&&b,"missing scoped identity");
  const {definition_sha256:old,...am}=a,{definition_sha256:next,...bm}=b;
  assert.deepEqual(am,bm,"scoped ACL or metadata drift");
  assert.match(old,digest);assert.match(next,digest);
  if(old!==next)assert.deepEqual(delta.get(identity),{identity,before:old,after:next},"unreviewed scoped definition change");
  else assert.equal(delta.has(identity),false,"unexpected scoped delta");
  assert.equal(b.owner,"postgres");assert.equal(b.anon_execute,false);assert.equal(b.authenticated_execute,false);
  assert.equal(b.acl_grants.some(g=>g[1]==="service_role"&&g[2]==="EXECUTE"),lane!=="queue");
  assert.match(b.acl_sha256,digest);assert.match(b.normalized_acl_sha256,digest);
  const root=identity.split("(")[0];
  const overloads=[...after.keys()].filter(k=>k.startsWith(root+"("));
  const matching=headers.map((m,i)=>({m,end:headers[i+1]?.index??repairedDump.length})).filter(({m})=>m[2]==="FUNCTION"&&m[3]==="public"&&m[1].startsWith(root+"("));
  // Only a unique known family permits raw-body comparison. Do not infer overload resolution.
  assert.deepEqual(overloads,[identity],"ambiguous scoped overload");
  assert.equal(matching.length,1,"missing or ambiguous scoped dump");
  const [{m,end}]=matching;assert.equal(m[4],"postgres");
  const body=[...repairedDump.slice(m.index,end).matchAll(/\bAS (\$[a-zA-Z_0-9]*\$)([\s\S]*?)\1;/g)];
  assert.equal(body.length,1,"unrecognized scoped body");assert.equal(sha(body[0][2]),raw,"actual peer raw body differs from reviewed fixture anchor");
  const arc=adjacent.get(identity);
  let adjacency={classification:"missing_catalog_adjacency"};
  if(arc){
   assert.equal(arc.kind,"function");
   for(const k of ["incoming_edges","outgoing_edges","managed_incoming","managed_outgoing","unidentified_incoming","unidentified_outgoing"])assert.ok(Number.isSafeInteger(arc[k])&&arc[k]>=0);
   for(const k of ["incoming_sha256","outgoing_sha256"])assert.match(arc[k],digest);
   adjacency={classification:"catalog_adjacency_counts_only",incoming:arc.incoming_edges,outgoing:arc.outgoing_edges,managedIncoming:arc.managed_incoming,managedOutgoing:arc.managed_outgoing,unidentifiedIncoming:arc.unidentified_incoming,unidentifiedOutgoing:arc.unidentified_outgoing,incomingDigest:arc.incoming_sha256,outgoingDigest:arc.outgoing_sha256};
  }
  return {identity,lane,originalDefinition:old,restoredDefinition:next,restoredRawBodySha256:raw,aclSha256:b.acl_sha256,normalizedAclSha256:b.normalized_acl_sha256,classification:old===next?"unchanged":"reviewed_delta",adjacency,lexicalConsumersVerified:false,dynamicConsumersVerified:false};
 });
 return {scope:"15 scoped launch routines on independently restored peer only",kernelSha256:sha(kernel),routines,allSelectedBodiesMatch:true,allSelectedAclMatch:true,transitiveConsumersVerified:false,workerIsolationApproved:false,permanentRegistryBound:false,activationAuthorized:false,hostedInstallAuthorized:false,releaseAuthorized:false};
}
