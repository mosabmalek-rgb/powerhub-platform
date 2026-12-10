// Exact identity comparison, not ownership or executable DDL approval.
import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { compareCatalogFingerprints } from "./pr359-cba-compare-catalog-fingerprints.mjs";
import { buildDeltaReview,reconcileOwnershipObservations,bindArchivedDependencies,bindHistoricalDisposition,compareHistoricalRootAdjacency,combinedHistoricalFrontier } from "./pr359-cba-delta-source-review.mjs";

const [input, output] = process.argv.slice(2);
assert.ok(input && output && process.argv.length === 4);
const read = path => JSON.parse(readFileSync(path, "utf8"));
const registry = read("docs/security/pr359-r4-staging-object-register-20261120.json");
const candidate = read(input);
const historicalFingerprints = read("docs/security/pr359-r4-staging-live-ownership-fingerprints-20261123.json");
assert.equal(historicalFingerprints.format,"PR359_R4_STAGING_LIVE_OWNERSHIP_FINGERPRINTS_V1");
assert.equal(historicalFingerprints.objects.length,978);
const revision = execFileSync("git", ["rev-parse", "HEAD"], {encoding:"utf8"}).trim();
assert.match(revision, /^[a-f0-9]{40}$/);
const schemas = ["powerhub_private","private","public"];
assert.deepEqual(candidate.schemas,schemas);
assert.equal(registry.objects.length,978);
assert.equal(registry.decision.app_owned_signed,false);
assert.deepEqual(registry.decision.destructive_allowlist,[]);
const key = o => JSON.stringify([o.schema,o.kind,o.id]);
function index(rows) {
  assert.ok(Array.isArray(rows));
  const result = new Map();
  for (const o of rows) {
    assert.ok(schemas.includes(o.schema));
    assert.ok(["function","relation"].includes(o.kind));
    assert.ok(typeof o.id === "string" && o.id.length > 0);
    assert.ok(!result.has(key(o)), "duplicate identity");
    result.set(key(o), {schema:o.schema,kind:o.kind,id:o.id});
  }
  return result;
}
const historical = index(registry.objects);
const observed = index(candidate.objects);
assert.ok(observed.size>0);
const matched = [...historical].filter(([k])=>observed.has(k)).map(([,o])=>o);
const historicalOnly = [...historical].filter(([k])=>!observed.has(k)).map(([,o])=>o);
const candidateOnly = [...observed].filter(([k])=>!historical.has(k)).map(([,o])=>o);
const counts = {historical:historical.size,candidate:observed.size,matched:matched.length,
 historicalOnly:historicalOnly.length,candidateOnly:candidateOnly.length};
assert.equal(counts.matched+counts.historicalOnly,counts.historical);
assert.equal(counts.matched+counts.candidateOnly,counts.candidate);
const fingerprints = compareCatalogFingerprints(historicalFingerprints.objects,candidate.objects);
assert.equal(fingerprints.summary.matched,counts.matched);
assert.deepEqual(index(historicalFingerprints.objects),historical,"historical fingerprint identities differ from register");
const sourceReview=buildDeltaReview(revision,historicalOnly,candidateOnly,fingerprints.entries);
assert.equal(sourceReview.counts.total,counts.historicalOnly+counts.candidateOnly+fingerprints.summary.changed);
const ownershipObservations=reconcileOwnershipObservations(sourceReview.review,historicalFingerprints.objects,candidate.objects);
assert.equal(ownershipObservations.counts.total,sourceReview.counts.total);
assert.equal(ownershipObservations.counts.currentDependencyEvidence,counts.candidateOnly+fingerprints.summary.changed,
 "present delta identities require direct catalog dependency evidence");
const archivedDependencyBinding=bindArchivedDependencies(sourceReview.review,
 read("docs/security/pr359-r4-staging-root-dependency-digests-20261123.json"),
 read("docs/security/pr359-cb-a-staging-sequence-ownership-20261123.json"));
assert.equal(archivedDependencyBinding.counts.archivedRootsBound,counts.historicalOnly+fingerprints.summary.changed);
const historicalDisposition=bindHistoricalDisposition(archivedDependencyBinding,
 read("docs/security/pr359-r0-staging-functions-20261119.json"),
 read("docs/security/pr359-r0-staging-relations-20261119.json"),
 read("docs/security/pr359-r0-staging-indexes-constraints-20261119.json"));
assert.equal(historicalDisposition.counts.reviewed+historicalDisposition.counts.unclassified,counts.historicalOnly);
const comparableRootAdjacency=compareHistoricalRootAdjacency(
 read("docs/security/pr359-r4-staging-root-dependency-digests-20261123.json"),
 candidate.archivedAlgorithmRootDependencies,candidate.objects,sourceReview.review);
assert.equal(comparableRootAdjacency.counts.matched,counts.matched);
assert.equal(comparableRootAdjacency.counts.historicalOnly,counts.historicalOnly);
assert.equal(comparableRootAdjacency.counts.candidateOnly,counts.candidateOnly);
assert.equal(comparableRootAdjacency.counts.deltaMatched,fingerprints.summary.changed);
const combinedFrontier=combinedHistoricalFrontier(sourceReview.review,comparableRootAdjacency,candidate.objects);
const combinedSourceReview=buildDeltaReview(revision,
 combinedFrontier.review.filter(o=>o.category==="historical_only"),
 combinedFrontier.review.filter(o=>o.category==="candidate_only"),
 combinedFrontier.review.filter(o=>o.category==="changed").map(o=>({schema:o.schema,kind:o.kind,id:o.id,changedFields:o.changedFields})));
assert.equal(combinedSourceReview.counts.total,combinedFrontier.counts.total);
const combinedOwnershipObservations=reconcileOwnershipObservations(combinedSourceReview.review,historicalFingerprints.objects,candidate.objects);
assert.equal(combinedOwnershipObservations.counts.total,combinedFrontier.counts.total);
// Account for every managed edge in the previously measured root adjacency.
const managedSchemas=new Set(["auth","storage","realtime","vault","extensions","cron","net","supabase_migrations","supabase_functions"]);
const managedRoots=new Map(candidate.archivedAlgorithmRootDependencies.map(row=>[row.identity,row]));
const managedTotals=new Map(), managedSeen=new Set(), managedBySchema={};
assert.ok(Array.isArray(candidate.managedRootDependencyEdges),"managed dependency evidence missing");
for(const row of candidate.managedRootDependencyEdges){
 assert.ok(managedRoots.has(row.identity),"unknown managed dependency root");
 assert.ok(["incoming","outgoing"].includes(row.direction)&&managedSchemas.has(row.peerSchema));
 assert.equal(row.peer.peer_schema,row.peerSchema);
 assert.ok(Number.isSafeInteger(row.multiplicity)&&row.multiplicity>0);
 const edgeKey=JSON.stringify([row.identity,row.direction,row.peerSchema,row.peer]);
 assert.ok(!managedSeen.has(edgeKey),"duplicate managed dependency edge group");managedSeen.add(edgeKey);
 const k=JSON.stringify([row.identity,row.direction]);
 managedTotals.set(k,(managedTotals.get(k)??0)+row.multiplicity);
 managedBySchema[row.peerSchema]=(managedBySchema[row.peerSchema]??0)+row.multiplicity;
}
for(const [identity,row] of managedRoots){
 for(const direction of ["incoming","outgoing"]){
  assert.equal(managedTotals.get(JSON.stringify([identity,direction]))??0,row["managed_"+direction],
   "managed dependency edge coverage mismatch");
 }
}
const managedFrontier=new Set(combinedFrontier.review.map(row=>row.id));
const managedDependencyReview={format:"powerhub-cba-managed-dependency-review-v1",
 rootsObserved:managedRoots.size,rootCountWithManagedEdges:new Set(candidate.managedRootDependencyEdges.map(row=>row.identity)).size,
 edgeCount:Object.values(managedBySchema).reduce((a,b)=>a+b,0),bySchema:managedBySchema,
 frontierRootCount:new Set(candidate.managedRootDependencyEdges.filter(row=>managedFrontier.has(row.identity)).map(row=>row.identity)).size,
 entries:candidate.managedRootDependencyEdges.map(row=>({...row,inHistoricalFrontier:managedFrontier.has(row.identity),
  disposition:"MANAGED_DEPENDENCY_REVIEW_REQUIRED",dependencyClosureApproved:false})),
 dependencyClosureApproved:false,ownershipApproved:false,releaseAuthorized:false};
const report={format:"powerhub-cba-candidate-identity-comparison-v1",revision,schemas,counts,fingerprints,sourceReview,ownershipObservations,archivedDependencyBinding,historicalDisposition,comparableRootAdjacency,combinedFrontier,combinedSourceReview,combinedOwnershipObservations,managedDependencyReview,
 matched,historicalOnly,candidateOnly,ownershipApproved:false,releaseAuthorized:false,
 scope:"Local identity and historical metadata comparison; no complete executable DDL or managed/dynamic dependency closure"};
writeFileSync(output,JSON.stringify(report,null,2)+"\n",{flag:"wx"});
console.log("PR359_CBA_CANDIDATE_IDENTITY_COMPARISON_PASS "+JSON.stringify(counts)+"; no ownership approval");
console.log("PR359_CBA_CANDIDATE_FINGERPRINT_COMPARISON_PASS "+JSON.stringify(fingerprints.summary)+"; no ownership approval");

console.log("PR359_CBA_DELTA_SOURCE_REVIEW_PASS "+JSON.stringify(sourceReview.counts)+"; no removal or ownership approval");

console.log("PR359_CBA_OWNERSHIP_OBSERVATIONS_PASS "+JSON.stringify(ownershipObservations.counts)+"; no final ownership approval");

console.log("PR359_CBA_ARCHIVED_DEPENDENCY_BINDING_PASS "+JSON.stringify(archivedDependencyBinding.counts)+"; non-authorizing historical evidence");

console.log("PR359_CBA_HISTORICAL_DISPOSITION_REGISTER_PASS "+JSON.stringify(historicalDisposition.counts)+"; protected historical decisions only");

console.log("PR359_CBA_COMPARABLE_ROOT_ADJACENCY_PASS "+JSON.stringify(comparableRootAdjacency.counts)+"; metadata comparison only");

console.log("PR359_CBA_COMBINED_HISTORICAL_FRONTIER_PASS "+JSON.stringify(combinedFrontier.counts)+"; source and ownership review coverage only");

console.log("PR359_CBA_MANAGED_DEPENDENCY_EDGE_COVERAGE_PASS "+JSON.stringify({roots:managedDependencyReview.rootsObserved,managedRoots:managedDependencyReview.rootCountWithManagedEdges,edges:managedDependencyReview.edgeCount,bySchema:managedDependencyReview.bySchema,frontierRoots:managedDependencyReview.frontierRootCount})+"; no managed dependency approval");
