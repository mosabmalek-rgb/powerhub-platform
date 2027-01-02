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
const heldId="cba10000-0000-4000-8000-000000000005";
const uncertainId="cba10000-0000-4000-8000-000000000006";
const observationRaceId="cba10000-0000-4000-8000-000000000007";
const regeneratedId="cba10000-0000-4000-8000-000000000004";
const invoices=new Map([[acceptedId,"21"],[lostReceiptId,"22"],[lostClaimId,"23"],[regeneratedId,"21"],[heldId,"24"],[uncertainId,"25"],[observationRaceId,"26"]]);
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
// Only exact predeclared fixture values are passed to SQL; no live payload or
// credential is interpolated in this detached rehearsal.
function observationSql(id,state,providerId,{tenant=7,site=8,senderId=sender(id),invoice=invoices.get(id)}={}){
 assert.ok(invoices.has(id));
 assert.ok(["provider_received","provider_held","needs_reconciliation"].includes(state));
 assert.ok(providerId===undefined||["wamid.nativeaccepted","wamid.nativeheld","wamid.conflict","wamid.alternate"].includes(providerId));
 assert.ok(Number.isSafeInteger(tenant)&&Number.isSafeInteger(site)&&/^\d+$/.test(senderId)&&/^\d+$/.test(invoice));
 return `SELECT wa_fixture.record_invoice_observation(${tenant},${site},'${id}',${senderId},${invoice},'invoice_issued','${state}',${providerId?"'"+providerId+"'":"NULL"});`;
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
   if(id===heldId){
    // A callback might arrive before the provider submission response. Retain
    // both the real fixture scope and unrelated scope, without matching by
    // tenant or sender alone.
    await sql("INSERT INTO wa_fixture.status_evidence VALUES (7,900,'wamid.nativeheld','sent'),(7,901,'wamid.nativeheld','read'),(9,900,'wamid.nativeheld','read') ON CONFLICT DO NOTHING");
    return {status:200,body:{messages:[{id:"wamid.nativeheld",message_status:"held_for_quality_assessment"}]}};
   }
   if(id===uncertainId)return {status:200,body:{messages:[]}};
   return {status:200,body:{messages:[{id:id===acceptedId?"wamid.nativeaccepted":"wamid.nativelost"}]}};
  },
  async recordObservation(s,evidence){
   assertKey(s,id);
   if(loseReceipt)throw Error("simulated receipt persistence failure");
   const expected=id===heldId?{state:"provider_held",providerId:"wamid.nativeheld"}:
    id===uncertainId?{state:"needs_reconciliation",providerId:undefined}:
    {state:"provider_received",providerId:"wamid.nativeaccepted"};
   assert.deepEqual({state:evidence.state,providerId:evidence.providerId},expected);
   assert.equal(evidence.delivered,false);
   assert.equal(evidence.autoRetry,false);
   return await sql(observationSql(id,expected.state,expected.providerId))==="t";
  },
 };
}

const simultaneous=await Promise.all(Array.from({length:8},()=>rehearseWhatsAppInvoice(input(acceptedId),fixture(acceptedId))));
assert.equal(simultaneous.filter(x=>x.state==="provider_received").length,1);
assert.equal(simultaneous.filter(x=>x.state==="already_claimed").length,7);
assert.equal((await rehearseWhatsAppInvoice(input(lostReceiptId),fixture(lostReceiptId,{loseReceipt:true}))).state,"needs_reconciliation");
assert.equal((await rehearseWhatsAppInvoice(input(lostClaimId),fixture(lostClaimId,{loseClaim:true}))).state,"claim_unverified");
const held=await rehearseWhatsAppInvoice(input(heldId),fixture(heldId));
assert.deepEqual(held,{state:"provider_held",executionAuthorized:false,delivered:false,autoRetry:false});
assert.equal((await rehearseWhatsAppInvoice(input(uncertainId),fixture(uncertainId))).state,"needs_reconciliation");
for(const id of [acceptedId,lostReceiptId,lostClaimId,heldId,uncertainId])
 assert.equal((await rehearseWhatsAppInvoice(input(id),fixture(id))).state,"already_claimed");
assert.equal((await rehearseWhatsAppInvoice(input(regeneratedId),fixture(regeneratedId))).state,"already_claimed");
assert.deepEqual([acceptedId,lostReceiptId,lostClaimId,heldId,uncertainId].map(x=>intervals.get(x)??0),[1,1,0,1,1]);
// A different sender, invoice or tenant cannot attach a receipt. A duplicate
// exact held observation remains idempotent, and not even a later accepted
// reply may replace the first transport custody record.
assert.equal(await sql(observationSql(heldId,"provider_held","wamid.nativeheld")),"t");
for(const changed of [{tenant:9},{site:99},{senderId:"901"},{invoice:"25"}])
 assert.equal(await sql(observationSql(heldId,"provider_held","wamid.nativeheld",changed)),"f");
assert.equal(await sql(observationSql(heldId,"provider_received","wamid.conflict")),"f");
assert.equal(await sql(observationSql(heldId,"provider_received","wamid.nativeheld")),"f");
assert.equal(await sql(observationSql(uncertainId,"provider_received","wamid.conflict")),"f");
// The scoped evidence remains distinct from provider hold/receipt. A foreign
// read cannot make the held invoice appear read. Later real-scope evidence
// can be reconciled without a second simulated submission.
const heldStatuses=`SELECT string_agg(s.status,',' ORDER BY s.status)
 FROM wa_fixture.invoice_attempt a JOIN wa_fixture.status_evidence s USING (tenant_id,sender_id,provider_id)
 WHERE a.operation_id='${heldId}';`;
assert.equal(await sql(heldStatuses),"sent");
await sql("INSERT INTO wa_fixture.status_evidence VALUES (7,900,'wamid.nativeheld','read') ON CONFLICT DO NOTHING");
assert.equal(await sql(heldStatuses),"read,sent");
assert.equal((await rehearseWhatsAppInvoice(input(heldId),fixture(heldId))).state,"already_claimed");
assert.equal(intervals.get(heldId),1);

assert.equal(await sql(`SELECT string_agg(state||':'||coalesce(provider_id,'-'),',' ORDER BY operation_id)
 FROM wa_fixture.invoice_attempt WHERE tenant_id=7 AND site_id=8 AND sender_id=900;`),
 "provider_received:wamid.nativeaccepted,started:-,started:-,provider_held:wamid.nativeheld,needs_reconciliation:-");
// Separate durable claim, two concurrent conflicting observations. The first
// accepted database result remains the sole linked provider ID; the other
// transaction must report nonconfirmation to its caller.
await sql(`INSERT INTO wa_fixture.invoice_attempt VALUES (7,8,'${observationRaceId}',900,26,'invoice_issued',NULL,'started');`);
assert.equal(await sql(observationSql(observationRaceId,"provider_received","wamid.nativeaccepted")),"f");
assert.equal(await sql(`SELECT state FROM wa_fixture.invoice_attempt WHERE operation_id='${observationRaceId}';`),"started");
const choices=["wamid.conflict","wamid.alternate"];
const outcomes=await Promise.all(choices.map(id=>sql(observationSql(observationRaceId,"provider_received",id))));
assert.deepEqual([...outcomes].sort(),["f","t"]);
const selected=choices[outcomes.indexOf("t")],rejected=choices[outcomes.indexOf("f")];
assert.equal(await sql(`SELECT provider_id FROM wa_fixture.invoice_attempt WHERE operation_id='${observationRaceId}';`),selected);
assert.equal(await sql(observationSql(observationRaceId,"provider_received",selected)),"t");
assert.equal(await sql(observationSql(observationRaceId,"provider_received",rejected)),"f");
console.log("CB_A_WHATSAPP_NATIVE_ATTEMPT_PASS durable_claim_visible=true competing_attempts=8 simulated_submissions=1 lost_claim_no_submit=true lost_receipt_no_retry=true regenerated_operation_and_sender_denied=true held_receipt_persisted=true ambiguous_receipt_persisted=true wrong_scope_and_conflicting_receipt_denied=true early_callback_linked_by_sender=true duplicate_provider_and_conflicting_concurrent_observation_denied=true real_sends=0");
