import assert from "node:assert/strict";
import {randomUUID} from "node:crypto";

type Reply={status:number;data?:any;error?:string};
type OwnerCall=(route:string,bearer:string,input?:object,mutation?:boolean)=>Promise<Reply>;
type CloneSql=(statement:string)=>Promise<string>;

/** Ordinary owner workflow; caller is the existing disposable mounted tRPC harness.
 * The ownerCall must encode Date via the ordinary tRPC SuperJSON transformer.
 * No seed SQL, target activation, provider credentials, or authorization changes.
 */
export async function verifyFirstCompanyBillingFlow(ownerCall:OwnerCall,bearer:string,siteId:number,tenantId:number,accountId:number,cloneSql:CloneSql){
 assert.ok([tenantId,siteId,accountId].every(n=>Number.isSafeInteger(n)&&n>0));
 const call=async(route:string,input:object,mutation=false)=>{
  const r=await ownerCall("powerhub."+route,bearer,input,mutation);
  assert.equal(r.status,200,"first-company "+route+": "+r.error);
  return r.data;
 };
 const id=(raw:unknown)=>{const n=Number(raw);assert.ok(Number.isSafeInteger(n)&&n>0);return n;};
 const accountBalance=async()=>{
  const accounts=await call("companyAccounts.list",{siteId});
  const cash=accounts.filter((a:{id:number;accountType:string})=>a.id===accountId&&a.accountType==="cash");
  assert.equal(cash.length,1);assert.ok(Number.isFinite(cash[0].balance));
  return Math.round(cash[0].balance*100);
 };
 const beforeCash=await accountBalance();
 // This new tenant may have no configured channels. Require this without
 // changing settings, and additionally assert the existing worker's explicit
 // real-SMS guard before the operation that could return notification IDs.
 assert.equal(await cloneSql(`SELECT count(*) FROM public.tenant_messaging_configurations
  WHERE tenant_id=${tenantId} AND is_active`),"0");
 const oldBlock=process.env.POWERHUB_BLOCK_REAL_SMS;
 process.env.POWERHUB_BLOCK_REAL_SMS="true";
 try {
  const tariffInput={siteId,pricePerKwh:2,fixedFee:0,taxRate:0,clientOperationId:randomUUID()};
  const tariff=await call("tariffs.create",tariffInput,true),tariffId=id(tariff?.id);
  const tariffReplay=await call("tariffs.create",tariffInput,true);
  assert.deepEqual([tariffReplay?.id,tariffReplay?.replayed],[tariffId,true]);
  const cycle=await call("readingCycle.currentBounds",{siteId});
  const cycleStart=Date.parse(cycle?.startAt),cycleEnd=Date.parse(cycle?.endAt);
  const openingAt=new Date(cycleStart-60*60*1000);
  assert.ok(Number.isFinite(cycleStart)&&Number.isFinite(cycleEnd)&&cycleStart<cycleEnd);
  const openingInput={siteId,fullName:"CB-A Fixture Billing Subscriber",phone:"0590000926",
   subscriptionType:"residential",clientOperationId:randomUUID(),openingReading:"100.00",
   openingReadingAt:openingAt.toISOString(),openingReadingApproved:true};
  const subscriber=await call("subscribers.create",openingInput,true);
  const subscriberId=id(subscriber?.id),openingId=id(subscriber?.openingReadingId);
  assert.equal(subscriber?.openingReadingStatus,"approved");
  assert.equal(await cloneSql(`SELECT concat_ws('|',
   (SELECT count(*) FROM public.meter_readings WHERE tenant_id=${tenantId} AND subscriber_id=${subscriberId} AND id=${openingId} AND reading_value=100 AND status='approved' AND is_opening_baseline),
   (SELECT count(*) FROM public.invoices WHERE tenant_id=${tenantId} AND subscriber_id=${subscriberId})
  )`),"1|0");
  const readingAt=new Date();
  assert.ok(readingAt.getTime()>=cycleStart&&readingAt.getTime()<cycleEnd,"ordinary cycle changed during test; retry on current cycle");
  const readingInput={siteId,subscriberId,readingValue:"110.00",readingAt,captureMethod:"manual",clientOperationId:randomUUID()};
  const reading=await call("readings.create",readingInput,true),readingId=id(reading?.id),invoiceId=id(reading?.invoiceId);
  assert.deepEqual([reading?.status,reading?.consumptionKwh,reading?.totalAmount,reading?.replayed],["approved",10,20,false]);
  assert.ok(Array.isArray(reading?.deliveries)&&reading.deliveries.every((result:{status:string})=>result.status==="skipped"),
   "delivery must remain skipped by isolated real-SMS guard");
  const replay=await call("readings.create",readingInput,true);
  assert.deepEqual([replay?.id,replay?.invoiceId,replay?.consumptionKwh,replay?.totalAmount,replay?.replayed],[readingId,invoiceId,10,20,true]);
  assert.ok(Array.isArray(replay?.deliveries)&&replay.deliveries.every((result:{status:string})=>result.status==="skipped"));
  const checkInvoice=async(paid:number,due:number)=>{
   const invoices=await call("invoices.list",{siteId});
   const related=invoices.filter((v:{subscriberId:number})=>v.subscriberId===subscriberId);
   assert.equal(related.length,1);
   assert.deepEqual([related[0].id,Number(related[0].totalAmount),Number(related[0].paidAmount),Number(related[0].balanceDue)],[invoiceId,20,paid,due]);
  };
  await checkInvoice(0,20);
  const collectionInput={siteId,subscriberId,invoiceId,paymentNo:"COL-"+randomUUID(),amount:5,
   paymentMethod:"cash",companyAccountId:accountId,clientOperationId:randomUUID()};
  const payment=await call("payments.create",collectionInput,true),paymentId=id(payment?.id);
  assert.equal(payment?.replayed,false);
  const paymentReplay=await call("payments.create",collectionInput,true);
  assert.deepEqual([paymentReplay?.id,paymentReplay?.replayed],[paymentId,true]);
  await checkInvoice(5,15);
  assert.equal(await accountBalance(),beforeCash+500);
  assert.equal(await cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.meter_readings WHERE tenant_id=${tenantId} AND subscriber_id=${subscriberId}),
    (SELECT count(*) FROM public.meter_readings WHERE tenant_id=${tenantId} AND subscriber_id=${subscriberId} AND id=${readingId} AND NOT is_opening_baseline AND status='approved' AND reading_value=110 AND consumption_kwh=10),
    (SELECT count(*) FROM public.invoices WHERE tenant_id=${tenantId} AND subscriber_id=${subscriberId}),
    (SELECT count(*) FROM public.invoices WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${invoiceId} AND subscriber_id=${subscriberId} AND reading_id=${readingId} AND tariff_id=${tariffId} AND total_amount=20 AND paid_amount=5 AND balance_due=15),
    (SELECT count(*) FROM public.payments WHERE tenant_id=${tenantId} AND subscriber_id=${subscriberId}),
    (SELECT count(*) FROM public.payments WHERE tenant_id=${tenantId} AND site_id=${siteId} AND subscriber_id=${subscriberId} AND id=${paymentId} AND invoice_id=${invoiceId} AND amount=5),
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${tenantId} AND related_payment_id=${paymentId}),
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${tenantId} AND related_payment_id=${paymentId} AND account_id=${accountId} AND amount=5 AND transaction_type='collection')
   )`),"2|1|1|1|1|1|1|1");
  // The ordinary invoice/payment path may retain queued notifications. Do not
  // interpret a queue row as a send; record grouped status and require no claim
  // to have reached the provider boundary.
  const queue=await cloneSql(`SELECT concat_ws('|',
   count(*),(count(*) FILTER (WHERE provider_message_id IS NOT NULL OR provider_request_started_at IS NOT NULL)),
   (count(*) FILTER (WHERE status IN ('submitted','delivered','read')))
   ) FROM public.notification_messages WHERE tenant_id=${tenantId}`);
  const [queued,started,submitted]=queue.split("|").map(Number);
  assert.ok(Number.isSafeInteger(queued)&&queued>=0);
  assert.deepEqual([started,submitted],[0,0]);
  const queueStates=await cloneSql(`SELECT coalesce(string_agg(status||':'||count_rows,',' ORDER BY status),'none')
   FROM (SELECT status,count(*) AS count_rows FROM public.notification_messages WHERE tenant_id=${tenantId} GROUP BY status) q`);
  assert.match(queueStates,/^(?:none|[a-z_]+:\d+(?:,[a-z_]+:\d+)*)$/);
  console.log("PR359_CBA_FIRST_COMPANY_OWNER_READING_COLLECTION_PASS tariff=2 baseline=100 reading=110 consumption=10 invoice=20 collected=5 remaining=15 exact_replay=true cash_delta=5 queued="+queued+" queue_states="+queueStates+" provider_started=0 provider_submitted=0 hosted=false release_authorized=false");
 } finally {
  if(oldBlock===undefined)delete process.env.POWERHUB_BLOCK_REAL_SMS;
  else process.env.POWERHUB_BLOCK_REAL_SMS=oldBlock;
 }
}
