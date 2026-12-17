// Report source-bound ownership candidates and the unresolved frontier.
// This verifies coverage and retention policy; it does not confer ownership.
import assert from "node:assert/strict";

const key=r=>JSON.stringify([r.schema,r.kind,r.id]);
function indexed(rows){
 const out=new Map();
 for(const r of rows){
  assert.ok([r.schema,r.kind,r.id].every(v=>typeof v==="string"&&v.length>0),"invalid ownership identity");
  const k=key(r);
  assert.ok(!out.has(k),"duplicate ownership identity: "+k);
  out.set(k,r);
 }
 return out;
}
const flagKeys=["ownershipApproved","dependencyClosureApproved","retirementApproved"];
const sortByKey=(a,b)=>key(a)<key(b)?-1:key(a)>key(b)?1:0;

export function verifyOwnershipBoundary(catalog, comparison, disposition, revision){
 assert.match(revision,/^[a-f0-9]{40}$/);
 assert.equal(comparison.revision,revision);
 assert.equal(disposition.revision,revision);
 for(const flag of ["ownershipApproved","appOwnedApproved","dependencyClosureApproved","releaseAuthorized"])
  assert.equal(disposition[flag],false,flag);
 assert.equal(comparison.ownershipApproved,false);
 assert.equal(comparison.releaseAuthorized,false);
 assert.deepEqual(disposition.destructiveAllowlist,[]);
 const byRoot=indexed(catalog.objects), historical=indexed(comparison.historicalOnly);
 const reviewed=indexed(comparison.combinedFrontier.review);
 const rows=indexed(disposition.rows);
 assert.equal(rows.size,byRoot.size+historical.size);
 assert.equal(byRoot.size,comparison.counts.candidate);
 assert.equal(historical.size,comparison.counts.historicalOnly);
 assert.equal(reviewed.size,comparison.combinedFrontier.counts.total);
 const classes={}, frontierClasses={}, reviewerQueue=[];
 const direct=new Map(),child=new Map();
 for(const [groups,byIdentity] of [[catalog.managedRootDependencyEdges,direct],[catalog.managedChildDependencyEdges,child]]){
  for(const edge of groups){
   const list=byIdentity.get(edge.identity)??[];
   list.push(edge);byIdentity.set(edge.identity,list);
  }
 }
 const lexical=new Map();
 assert.deepEqual(disposition.unboundManagedSections,[]);
 for(const section of disposition.managedSections){
  assert.ok(typeof section.root==="string"&&section.root.length>0,"unbound managed source section");
  const sections=lexical.get(section.root)??[];
  sections.push(section);lexical.set(section.root,sections);
 }
 const seen=new Set();
 for(const [k,row] of rows){
  for(const flag of flagKeys)assert.equal(row[flag],false,flag+": "+k);
  const root=byRoot.get(k), absent=historical.get(k), review=reviewed.get(k);
  assert.ok(Boolean(root)!==Boolean(absent),"unknown or ambiguous disposition: "+k);
  let expected;
  if(root){
   assert.ok(!seen.has(root.id),"ambiguous managed root: "+root.id);
   seen.add(root.id);
   assert.equal(row.owner,root.owner,"candidate catalog owner mismatch: "+k);
   assert.equal(row.extension,root.extension_name,"candidate catalog extension mismatch: "+k);
   const edges=direct.get(root.id)??[], children=child.get(root.id)??[];
   assert.deepEqual(row.managedCatalogDependencyEdges,edges,"managed root edge coverage: "+k);
   assert.deepEqual(row.managedChildDependencyEdges,children,"managed child edge coverage: "+k);
   assert.equal(row.managedCatalogEdgeGroups,edges.length);
   assert.deepEqual(row.managedSourceSections,lexical.get(root.id)??[],"managed lexical section coverage: "+k);
   expected=root.extension_name?"MANAGED_OWNED_PROTECTED":
    row.managedSourceSections.length||edges.length||children.length?"SHARED_DEPENDENCY_CANDIDATE":"APP_OWNED_CANDIDATE";
   assert.equal(row.disposition,review?"RETAIN_CANDIDATE_REVIEW_DELTA":"RETAIN_CANDIDATE_NO_OBSERVED_DELTA");
   assert.deepEqual(row.metadataFields,review?.metadataFields??[]);
   assert.deepEqual(row.dependencyFields,review?.dependencyFields??[]);
  } else {
   expected="HISTORICAL_PROTECTED";
   assert.equal(row.stagingSourceArchived,true);
   assert.equal(review?.category,"historical_only");
  }
  assert.equal(row.classification,expected,"ownership classification mismatch: "+k);
  assert.equal(row.frontier,review?.category??null,"ownership frontier mismatch: "+k);
  classes[expected]=(classes[expected]??0)+1;
  if(review){
   frontierClasses[expected]=(frontierClasses[expected]??0)+1;
   reviewerQueue.push({schema:row.schema,kind:row.kind,id:row.id,classification:expected,delta:review.category,
    metadataFields:review.metadataFields??[],dependencyFields:review.dependencyFields??[]});
  }
 }
 for(const id of [...direct.keys(),...child.keys(),...lexical.keys()])assert.ok(seen.has(id),"unbound managed dependency: "+id);
 assert.equal(reviewerQueue.length,reviewed.size);
 assert.deepEqual(disposition.counts.classification,classes);
 assert.deepEqual(disposition.counts.frontierClassification,frontierClasses);
 for(const [k,v] of Object.entries({total:rows.size,candidate:byRoot.size,historicalProtected:historical.size,frontier:reviewed.size}))
  assert.equal(disposition.counts[k],v,k);
 return {catalogCoverageVerified:true,classificationCounts:classes,unresolvedFrontierCount:reviewerQueue.length,
  unresolvedFrontierByClass:frontierClasses,unresolvedFrontier:reviewerQueue.sort(sortByKey),
  ownershipApproved:false,dependencyClosureApproved:false,retirementApproved:false};
}
