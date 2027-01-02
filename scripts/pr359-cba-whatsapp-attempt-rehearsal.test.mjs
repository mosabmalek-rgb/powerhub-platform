import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import test from "node:test";
import {rehearseWhatsAppInvoice} from "./pr359-cba-whatsapp-attempt-rehearsal.mjs";

const scope="1:2", phoneNumberId="200", token="A".repeat(32);
function input(){
 return {
  route:{scope,phoneNumberId,graphVersion:"v22.0",invoiceOrigin:"https://invoice.example"},
  template:{scope,phoneNumberId,status:"APPROVED",kind:"invoice_link_template",
   name:"monthly_invoice",locale:"ar",buttonIndex:0,approvedUrlPattern:"https://invoice.example/invoice/{{1}}"},
  job:{scope,subscriberId:"10",invoiceId:"20",recipient:"+12025550100",purpose:"invoice_issued",
   operationId:"c90da1dc-3d7f-41ec-9865-bd4c13388849"},
  share:{scope,subscriberId:"10",invoiceId:"20",purpose:"invoice_issued",token,
   tokenHash:createHash("sha256").update(token).digest("hex"),active:true,expiresAt:1001},
  recipient:{scope,subscriberId:"10",eligibleForWhatsApp:true,whatsappNumber:"+12025550100"},
  now:1000,
 };
}
function adapters({reply,loseWrite=false,loseClaim=false,wrongClaim=false}={}){
 const attempts=new Map(),order=[];
 let submitted=0, recorded=0, observation;
 const key=s=>s.scope+":"+s.invoiceId+":"+s.purpose;
 return {
  counts:()=>({submitted,recorded,attempts:attempts.size,order,observation}),
  commitAttempt:async s=>{
   const k=key(s);
   if(attempts.has(k)||[...attempts.values()].some(a=>a.scope===s.scope&&a.operationId===s.operationId))return {state:"already_exists"};
   attempts.set(k,s);order.push("commit");
   if(loseClaim)throw Error("ambiguous commit response");
   return {state:"committed",...s,...(wrongClaim?{invoiceId:"999"}:{})};
  },
  simulateSubmission:async draft=>{
   assert.equal(attempts.size,1);
   assert.equal(draft.executionAuthorized,false);
   assert.equal(draft.body.template.components[0].parameters[0].text,token);
   submitted++;order.push("simulate");
   if(reply instanceof Error)throw reply;
   return reply??{status:200,body:{messages:[{id:"wamid.synthetic"}]}};
  },
  recordObservation:async (s,observed)=>{
   assert.equal(attempts.get(key(s)),s);
   recorded++;order.push("record");
   if(loseWrite)throw Error("receipt write failed");
   observation=observed.state;
   return true;
  },
 };
}

test("concurrent requests and later retries invoke only one simulated submission",async()=>{
 const fixture=adapters();
 const replies=await Promise.all(Array.from({length:8},()=>rehearseWhatsAppInvoice(input(),fixture)));
 assert.equal(replies.filter(x=>x.state==="provider_received").length,1);
 assert.equal(replies.filter(x=>x.state==="already_claimed").length,7);
 assert.ok(replies.every(x=>!x.delivered&&!x.executionAuthorized&&!x.autoRetry));
 assert.equal((await rehearseWhatsAppInvoice(input(),fixture)).state,"already_claimed");
 assert.deepEqual(fixture.counts(),{submitted:1,recorded:1,attempts:1,order:["commit","simulate","record"],observation:"provider_received"});
});
for(const [name, options, state, submitted] of [
 ["lost claim response",{loseClaim:true},"claim_unverified",0],
 ["claim scope mismatch",{wrongClaim:true},"claim_unverified",0],
 ["transport timeout",{reply:Error("simulated timeout")},"needs_reconciliation",1],
 ["malformed reply",{reply:{status:200,body:{messages:[]}}},"needs_reconciliation",1],
 ["lost receipt write",{loseWrite:true},"needs_reconciliation",1],
 ["provider hold",{reply:{status:200,body:{messages:[{id:"wamid.synthetic",message_status:"held_for_quality_assessment"}]}}},"provider_held",1],
]){
 test(name+" cannot authorize duplicate transport",async()=>{
  const fixture=adapters(options);
  assert.deepEqual(await rehearseWhatsAppInvoice(input(),fixture),
   {state,executionAuthorized:false,delivered:false,autoRetry:false});
  assert.equal((await rehearseWhatsAppInvoice(input(),fixture)).state,"already_claimed");
  assert.equal(fixture.counts().submitted,submitted);
 });
}
test("scope, opt-in and expiry are checked before claiming",async()=>{
 for(const mutate of [x=>x.job.scope="3:2",x=>x.recipient.eligibleForWhatsApp=false,x=>x.now=1001,x=>x.job.operationId="bad"]){
  const x=input(), fixture=adapters();mutate(x);
  assert.equal((await rehearseWhatsAppInvoice(x,fixture)).state,"invalid_invoice");
  assert.equal(fixture.counts().attempts,0);
 }
});

test("a regenerated operation and reconfigured sender cannot submit the same invoice again",async()=>{
 const fixture=adapters();
 assert.equal((await rehearseWhatsAppInvoice(input(),fixture)).state,"provider_received");
 const replay=input();
 replay.job.operationId="c90da1dc-3d7f-41ec-9865-bd4c13388850";
 replay.route.phoneNumberId=replay.template.phoneNumberId="201";
 assert.equal((await rehearseWhatsAppInvoice(replay,fixture)).state,"already_claimed");
 assert.equal(fixture.counts().submitted,1);
});
