import test from "node:test";
import assert from "node:assert/strict";
import {verifyOwnershipBoundary} from "./pr359-cba-a5-ownership-boundary.mjs";

const revision="a".repeat(40);
function fixture(){
 const [app,shared,archive]=["a","b","c"].map(id=>({schema:"public",kind:"function",id}));
 const owner={owner:"postgres",extension_name:""};
 const section={root:shared.id,schema:"public",type:"FUNCTION",managedSchemas:["auth"]};
 const edge={identity:shared.id,edge:{peerSchema:"auth"}};
 const catalog={objects:[{...app,...owner},{...shared,...owner}],managedRootDependencyEdges:[],managedChildDependencyEdges:[edge]};
 const comparison={revision,ownershipApproved:false,releaseAuthorized:false,historicalOnly:[archive],counts:{candidate:2,historicalOnly:1},
  combinedFrontier:{counts:{total:2},review:[{...shared,category:"candidate_only",metadataFields:[],dependencyFields:[]},{...archive,category:"historical_only"}]}};
 const noApproval={ownershipApproved:false,dependencyClosureApproved:false,retirementApproved:false};
 const retain={...noApproval,owner:"postgres",extension:"",managedCatalogDependencyEdges:[],managedCatalogEdgeGroups:0,metadataFields:[],dependencyFields:[]};
 const disposition={revision,...noApproval,appOwnedApproved:false,releaseAuthorized:false,destructiveAllowlist:[],unboundManagedSections:[],managedSections:[section],
  counts:{total:3,candidate:2,historicalProtected:1,frontier:2,classification:{APP_OWNED_CANDIDATE:1,SHARED_DEPENDENCY_CANDIDATE:1,HISTORICAL_PROTECTED:1},
   frontierClassification:{SHARED_DEPENDENCY_CANDIDATE:1,HISTORICAL_PROTECTED:1}},
  rows:[
   {...app,...retain,classification:"APP_OWNED_CANDIDATE",frontier:null,disposition:"RETAIN_CANDIDATE_NO_OBSERVED_DELTA",managedSourceSections:[],managedChildDependencyEdges:[]},
   {...shared,...retain,classification:"SHARED_DEPENDENCY_CANDIDATE",frontier:"candidate_only",disposition:"RETAIN_CANDIDATE_REVIEW_DELTA",managedSourceSections:[section],managedChildDependencyEdges:[edge]},
   {...archive,...noApproval,classification:"HISTORICAL_PROTECTED",frontier:"historical_only",stagingSourceArchived:true},
  ]};
 return [catalog,comparison,disposition];
}

test("inventory is complete, deterministic, and non-authorizing",()=>{
 const result=verifyOwnershipBoundary(...fixture(),revision);
 assert.deepEqual(result.unresolvedFrontier.map(r=>r.id),["b","c"]);
 assert.equal(result.unresolvedFrontierCount,2);
 assert.equal(result.ownershipApproved,false);
 assert.equal(result.retirementApproved,false);
});
test("rejects missing identities, stale evidence, unbound dependencies, and premature decisions",()=>{
 for(const mutate of [
  a=>a[1].revision="b".repeat(40), a=>a[2].rows.pop(),
  a=>a[2].rows[1].classification="APP_OWNED_CANDIDATE",
  a=>a[2].rows[1].managedChildDependencyEdges=[],
  a=>a[2].rows[1].managedSourceSections=[],
  a=>a[2].managedSections.push({root:"missing"}),
  a=>a[2].rows[0].owner="different",
  a=>a[2].rows[2].retirementApproved=true,
  a=>a[2].counts.frontierClassification.HISTORICAL_PROTECTED=0,
 ]){
  const args=fixture();mutate(args);assert.throws(()=>verifyOwnershipBoundary(...args,revision));
 }
});
