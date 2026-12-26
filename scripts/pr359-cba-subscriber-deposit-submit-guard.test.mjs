import assert from "node:assert/strict";
import test from "node:test";
import { createSubscriberDepositSubmitGuard } from "../client/src/lib/subscriber-deposit-submit-guard.ts";
const original={fullName:"fixture",siteId:11,securityDepositAmount:25,securityDepositCompanyAccountId:2,
 openingReadingImageData:"aW1hZ2U=",clientOperationId:"op-1",securityDepositOperationId:"dep-1",securityDepositPaymentNo:"DEP-1"};
const changedIds={...original,clientOperationId:"op-2",securityDepositOperationId:"dep-2",securityDepositPaymentNo:"DEP-2"};

test("an uncertain result blocks changed financial and subscriber input, and exact retries use the first IDs",()=>{
 const guard=createSubscriberDepositSubmitGuard();
 const a=guard.begin("owner:tenant:site",original);assert.equal(a.blocked,false);
 assert.equal(guard.begin("owner:tenant:site",original).blocked,true);
 a.settle(new Error("connection closed before response"));
 assert.equal(guard.pending("owner:tenant:site"),true);
 for(const patch of [{securityDepositAmount:26},{securityDepositCompanyAccountId:3},{securityDepositAmount:undefined},
 {fullName:"different"},{openingReadingImageData:"ZGlmZmVyZW50"}]){
   assert.equal(guard.begin("owner:tenant:site",{...changedIds,...patch}).blocked,true);
 }
 const retry=guard.begin("owner:tenant:site",changedIds);assert.equal(retry.blocked,false);
 assert.deepEqual(retry.draft,original);
 retry.settle({data:{code:"FORBIDDEN"}});
 assert.equal(guard.pending("owner:tenant:site"),true);
 const final=guard.begin("owner:tenant:site",changedIds);
 final.settle();assert.equal(guard.pending("owner:tenant:site"),false);
});

test("a first definitive rejection clears the attempt and a different scope cannot recover someone else's draft",()=>{
 const guard=createSubscriberDepositSubmitGuard();
 const a=guard.begin("owner:A:11",original);
 const b=guard.begin("owner:B:11",changedIds);
 assert.deepEqual(b.draft,changedIds);
 a.settle({data:{code:"BAD_REQUEST"}});
 assert.equal(guard.pending("owner:A:11"),false);
 assert.equal(guard.pending("owner:B:11"),true);
 const next=guard.begin("owner:A:11",{...changedIds,securityDepositAmount:99});
 assert.equal(next.blocked,false);
 assert.equal(next.draft.securityDepositAmount,99);
});

test("a repeated settlement from a prior send cannot clear or unlock its pending retry",()=>{
 const scope="owner:tenant:site";
 const guard=createSubscriberDepositSubmitGuard();
 const first=guard.begin(scope,original);
 first.settle(new Error("transport lost"));
 const retry=guard.begin(scope,changedIds);
 assert.equal(retry.blocked,false);
 first.settle();
 assert.equal(guard.pending(scope),true);
 assert.equal(guard.begin(scope,changedIds).blocked,true);
 retry.settle();
 assert.equal(guard.pending(scope),false);
});

test("mutation input edits do not rewrite the retained amount or operation IDs",()=>{
 const scope="owner:tenant:site";
 const guard=createSubscriberDepositSubmitGuard();
 const first=guard.begin(scope,original);
 first.draft.securityDepositAmount=99;
 first.draft.securityDepositOperationId="changed-by-caller";
 first.settle(new Error("transport lost"));
 assert.equal(guard.begin(scope,{...changedIds,securityDepositAmount:99}).blocked,true);
 const retry=guard.begin(scope,changedIds);
 assert.equal(retry.blocked,false);
 assert.deepEqual(retry.draft,original);
 retry.settle();
});
