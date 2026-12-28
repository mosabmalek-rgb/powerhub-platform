// Disposable PostgreSQL + fake transport composition. Never connects to Meta.
import assert from "node:assert/strict";
import {spawn} from "node:child_process";
import {createHash} from "node:crypto";
import {rehearseWhatsAppInvoice} from "./pr359-cba-whatsapp-attempt-rehearsal.mjs";

const [psql,...args]=process.argv.slice(2);
assert.ok(psql,"pass the disposable fixture psql command");
const guard=`
DO $$ BEGIN
 IF current_database()<>'ph_whatsapp_custody_fixture'
 OR inet_server_addr() IS DISTINCT FROM inet '127.0.0.1'
 THEN RAISE EXCEPTION 'WHATSAPP_NATIVE_ATTEMPT_REQUIRES_DISPOSABLE_DATABASE'; END IF;
END $$;
`;
const sql=query=>new Promise((resolve,reject)=>{
 const p=spawn(psql,args,{stdio:["pipe","pipe","pipe"]});
 let out="",err="";
 p.stdout.setEncoding("utf8").on("data",x=>{out+=x;});
 p.stderr.setEncoding("utf8").on("data",x=>{err+=x;});
 p.stdin.on("error",reject);
 p.on("error",reject);
 p.on("close",code=>code===0?resolve(out.trim()):reject(Error(err||"fixture query failed")));
 p.stdin.end(guard+query+"\n");
});

const scope="7:8", phoneNumberId="900", token="B".repeat(32);
const acceptedId="cba10000-0000-4000-8000-000000000001";
const lostReceiptId="cba10000-0000-4000-8000-000000000002";
const lostClaimId="cba10000-0000-4000-8000-000000000003";
const regeneratedId="cba10000-0000-4000-8000-000000000004";
const invoices=new Map([[acceptedId,"21"],[lostReceiptId,"22"],[lostClaimId,"23"],[regeneratedId,"21"]]);
const sender=id=>id===regeneratedId?"901":phoneNumberId;
function input(operationId){
 const invoiceId=invoices.get(operationId), phoneNumberId=sender(operationId);
 return {
  route:{scope,phoneNumberId,graphVersion:"v22.0",invoiceOrigin:"https://invoice.example"},
  template:{scope,phoneNumberId,status:"APPROVED",kind:"invoice_link_template",name:"fixture_invoice",
   locale:"ar",buttonIndex:0,approvedUrlPattern:"https://invoice.example/invoice/{{1}}"},
  job:{scope,subscriberId:"11",invoiceId,recipient:"+12025550100",purpose:"invoice_issued",operationId},
  share:{scope,subscriberId:"11",invoiceId,purpose:"invoice_issued",token,
   tokenHash:createHash("sha256").update(token).digest("hex"),active:true,expiresAt:1001},
  recipient:{scope,subscriberId:"11",eligibleForWhatsApp:true,whatsappNumber:"+12025550100"},now:1000,
 };
}
function assertKey(s,id){
 assert.ok(invoices.has(id));
 assert.deepEqual(s,{scope,operationId:id,senderId:sender(id),invoiceId:invoices.get(id),purpose:"invoice_issued"});
}
const intervals=new Map();
function fixture(id,{loseClaim=false,loseReceipt=false}={}){
 const key=()=>"tenant_id=7 AND site_id=8 AND operation_id='"+id+"' AND sender_id="+sender(id);
 return {
  async commitAttempt(s){
   assertKey(s,id);
   // This child process must exit successfully (after explicit COMMIT) before
   // the caller can use the INSERT result. A new process reads it below.
   const inserted=await sql(`BEGIN;
    INSERT INTO wa_fixture.invoice_attempt VALUES (7,8,'${id}',${sender(id)},${invoices.get(id)},'invoice_issued',NULL,'started')
    ON CONFLICT DO NOTHING RETURNING 'reserved';
    COMMIT;`);
   if(!inserted)return {state:"already_exists"};
   assert.equal(inserted,"reserved");
   if(loseClaim)throw Error("simulated lost reply after durable claim");
   return {...s,state:"committed"};
  },
  async simulateSubmission(preview){
   assert.notEqual(id,regeneratedId,"the invoice must not be sent from another sender");
   assert.equal(await sql("SELECT state FROM wa_fixture.invoice_attempt WHERE "+key()+";"),"started");
   assert.equal(preview.executionAuthorized,false);
   intervals.set(id,(intervals.get(id)??0)+1);
   return {status:200,body:{messages:[{id:id===acceptedId?"wamid.nativeaccepted":"wamid.nativelost"}]}};
  },
  async recordObservation(s,evidence){
   assertKey(s,id);
   assert.equal(evidence.state,"provider_received");
   if(loseReceipt)throw Error("simulated receipt persistence failure");
   assert.equal(evidence.providerId,"wamid.nativeaccepted");
   return await sql(`UPDATE wa_fixture.invoice_attempt SET state='provider_received',provider_id='wamid.nativeaccepted'
    WHERE ${key()} AND state='started' RETURNING 'stored';`)==="stored";
  },
 };
}

const simultaneous=await Promise.all(Array.from({length:8},()=>rehearseWhatsAppInvoice(input(acceptedId),fixture(acceptedId))));
assert.equal(simultaneous.filter(x=>x.state==="provider_received").length,1);
assert.equal(simultaneous.filter(x=>x.state==="already_claimed").length,7);
assert.equal((await rehearseWhatsAppInvoice(input(lostReceiptId),fixture(lostReceiptId,{loseReceipt:true}))).state,"needs_reconciliation");
assert.equal((await rehearseWhatsAppInvoice(input(lostClaimId),fixture(lostClaimId,{loseClaim:true}))).state,"claim_unverified");
for(const id of [acceptedId,lostReceiptId,lostClaimId])
 assert.equal((await rehearseWhatsAppInvoice(input(id),fixture(id))).state,"already_claimed");
assert.equal((await rehearseWhatsAppInvoice(input(regeneratedId),fixture(regeneratedId))).state,"already_claimed");
assert.deepEqual([acceptedId,lostReceiptId,lostClaimId].map(x=>intervals.get(x)??0),[1,1,0]);
assert.equal(await sql(`SELECT string_agg(state||':'||coalesce(provider_id,'-'),',' ORDER BY operation_id)
 FROM wa_fixture.invoice_attempt WHERE tenant_id=7 AND site_id=8 AND sender_id=900;`),
 "provider_received:wamid.nativeaccepted,started:-,started:-");
console.log("CB_A_WHATSAPP_NATIVE_ATTEMPT_PASS durable_claim_visible=true competing_attempts=8 simulated_submissions=1 lost_claim_no_submit=true lost_receipt_no_retry=true regenerated_operation_and_sender_denied=true real_sends=0");
