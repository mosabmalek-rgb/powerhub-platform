// Dedicated synthetic repaired-peer ordinary approval, after native staff checks.
// Never alters an existing function, calls a provider, or installs on hosted targets.
import fs from "node:fs";
import path from "node:path";
import assert from "node:assert/strict";
import {randomUUID} from "node:crypto";
import {request} from "node:http";
import superjson from "superjson";
const temp=process.env.RUNNER_TEMP||"",revision=process.env.GITHUB_SHA||"";
const base={format:"powerhub-cba-native-local-repaired-payment-receipt-v1",revision,syntheticOnly:true,hosted:false,releaseAuthorized:false};
const read=p=>JSON.parse(fs.readFileSync(p,"utf8"));
const pins=["e4b2f535bdc2190b883c2df17904b970bee0ae5a4a9972f7205e49d114c0afdf","81720724e43b4d8fbedb245e50a7d252b702f87822564f37efb4644bbe2b4ed0"];
const pinQuery=`SELECT concat_ws('|',encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex'),encode(sha256(convert_to(p.prosrc,'UTF8')),'hex'),md5(jsonb_build_array(p.proowner,p.proacl,p.prosecdef,p.proconfig,p.provolatile,p.proparallel)::text)) FROM pg_proc p WHERE p.oid=to_regprocedure('public.powerhub_queue_payment_sms(bigint,bigint,bigint,text,bigint,bigint,text,text)');`;
let invoked=false;
async function proveRepairedReceipt({origin,tenantId,siteId,invoiceId,subscriberId,readingId,accountId,invoiceNo,ownerCall,publicCall,cloneSql,afterApproved}){
  // Only a distinct, fresh, issued fixture invoice and active cash account.
  // No previous invoice/payment rows are changed by fixture setup here.
  const before=JSON.parse(await cloneSql(`SELECT jsonb_build_object(
    'eligible', EXISTS(SELECT FROM public.powerhub_payment_documentation_access(${tenantId}) a WHERE a.allowed),
    'freshInvoice', EXISTS(SELECT FROM public.invoices i JOIN public.subscribers s
      ON s.id=i.subscriber_id AND s.tenant_id=i.tenant_id AND s.site_id=i.site_id
      WHERE i.id=${invoiceId} AND i.tenant_id=${tenantId} AND i.site_id=${siteId}
      AND i.subscriber_id=${subscriberId} AND i.reading_id=${readingId} AND s.phone='+970590000927'
      AND s.full_name='CB-A Fixture Payment Documentation Subscriber' AND i.status='issued' AND i.paid_amount=0
      AND i.balance_due=i.total_amount AND i.balance_due>=10 AND s.service_status='active' AND s.archived_at IS NULL),
    'cashAccount', EXISTS(SELECT FROM public.company_accounts a JOIN public.company_account_sites l
      ON l.account_id=a.id AND l.tenant_id=a.tenant_id WHERE a.id=${accountId} AND a.tenant_id=${tenantId}
      AND l.site_id=${siteId} AND a.account_type='cash' AND a.is_active),
    'invoiceNo',(SELECT invoice_no FROM public.invoices WHERE id=${invoiceId} AND tenant_id=${tenantId}),
    'balance',(SELECT balance_due FROM public.invoices WHERE id=${invoiceId} AND tenant_id=${tenantId}),
    'requests',(SELECT count(*) FROM public.payment_documentation_requests WHERE invoice_id=${invoiceId} AND tenant_id=${tenantId}),
    'payments',(SELECT count(*) FROM public.payments WHERE invoice_id=${invoiceId} AND tenant_id=${tenantId}),
    'links',(SELECT count(*) FROM public.invoice_share_links WHERE invoice_id=${invoiceId} AND tenant_id=${tenantId}),
    'providerAttempts',(SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId} AND (provider_message_id IS NOT NULL OR provider_request_started_at IS NOT NULL OR status IN ('submitted','delivered','read'))))`));
  assert.ok(before.eligible&&before.freshInvoice&&before.cashAccount,"eligible fresh cash documentation fixture");
  assert.equal(before.invoiceNo,invoiceNo,"exact ordinary generated invoice");
  assert.deepEqual([before.requests,before.payments,before.links],[0,0,0],"fixture must not reuse request/payment/link");

  const positive=async(call,procedure,input,mutation=false)=>{
    const result=await call(procedure,input,mutation);
    assert.equal(result.status,200,"ordinary "+procedure+" must succeed");
    assert.ok(result.data!==null && result.data!==undefined,"ordinary "+procedure+" result");
    return result.data;
  };
  const feature=await positive(ownerCall,"paymentDocumentation.access",{siteId});
  assert.equal(feature.allowed,true,"normal owner entitlement");
  const visibility=await positive(ownerCall,"companyAccounts.updatePaymentDocumentationVisibility",{siteId,accountId,allow:true},true);
  assert.deepEqual([Number(visibility.accountId),visibility.allowPaymentDocumentation],[accountId,true]);
  const link=await positive(ownerCall,"invoices.createShareLink",{siteId,invoiceId},true);
  const token=link.token;
  assert.ok(typeof token==="string"&&/^[A-Za-z0-9_-]{32}$/.test(token)&&link.path==="/invoice/"+token,"normal invoice link");
  const opened=await positive(publicCall,"invoices.publicByToken",{token});
  assert.deepEqual([Number(opened.invoice?.id),opened.invoice?.invoiceNo,opened.paymentDocumentationAvailable],[invoiceId,invoiceNo,true]);
  const context=await positive(publicCall,"paymentDocumentation.publicContext",{token});
  assert.deepEqual([Number(context.invoice?.id),Number(context.invoice?.balanceDue),context.paymentDocumentationAvailable],[invoiceId,Number(before.balance),true]);
  assert.ok(Array.isArray(context.accounts)&&context.accounts.some(a=>Number(a.id)===accountId&&a.accountType==="cash"),"normal public cash account");
  assert.equal((await positive(publicCall,"paymentDocumentation.publicStatus",{token})).hasPendingSubmission,false);


  const beforePin=cloneSql(pinQuery);assert.deepEqual(beforePin.split("|").slice(0,2),pins);
  // Same ordinary cash form contract; no image or sender phone is required for cash.
  const amount=5;
  // The opt-in real browser invokes the same endpoint once; there is no
  // HTTP fallback or second submission if its outcome is uncertain.
  const submitted=await positive(publicCall,"paymentDocumentation.publicSubmit",{
    token,destinationAccountId:accountId,paymentAmount:amount,paymentMethod:"cash",
    referenceNo:"CBA-PAYDOC-"+randomUUID(),clientOperationId:randomUUID(),
  },true);
  const requestId=Number(submitted.id);
  assert.ok(Number.isSafeInteger(requestId)&&requestId>0);
  assert.equal(submitted.replayed,false);
  assert.equal((await positive(publicCall,"paymentDocumentation.publicStatus",{token})).hasPendingSubmission,true);
  assert.equal(await cloneSql(`SELECT
    (EXISTS(SELECT FROM public.payment_documentation_requests WHERE id=${requestId} AND tenant_id=${tenantId}
      AND site_id=${siteId} AND invoice_id=${invoiceId} AND destination_account_id=${accountId}
      AND status='pending' AND payment_amount=5 AND payment_method='cash' AND payment_id IS NULL)
     AND NOT EXISTS(SELECT FROM public.payments WHERE tenant_id=${tenantId} AND invoice_id=${invoiceId})
     AND EXISTS(SELECT FROM public.invoices WHERE tenant_id=${tenantId} AND id=${invoiceId} AND paid_amount=0 AND balance_due=total_amount))`),"t","pending request is not a financial receipt");
  // Observe only the actual existing RPC result from the already loopback-bound fetch.
  const boundFetch=globalThis.fetch;let calls=0,outcome="unobserved";
  let approved;
  globalThis.fetch=async(input,init)=>{
    const response=await boundFetch(input,init);
    const url=new URL(input instanceof Request?input.url:String(input));
    if(url.origin===origin&&url.pathname==="/rest/v1/rpc/powerhub_queue_payment_sms"){
      calls++;
      try{const data=await response.clone().json();
        outcome=data?.code==="P0001"&&data?.message==="SMS_CHANNEL_DISABLED"?"channel_disabled":"unexpected";
      }catch{outcome="unexpected";}
    }
    return response;
  };
  try{approved=await positive(ownerCall,"paymentDocumentation.approve",{siteId,requestId},true);}
  finally{globalThis.fetch=boundFetch;}
  assert.equal(calls,1);assert.equal(outcome,"channel_disabled");
  const paymentId=Number(approved.paymentId);
  assert.ok(Number.isSafeInteger(paymentId)&&paymentId>0);
  assert.equal(approved.replayed,false);
  assert.equal((await positive(publicCall,"paymentDocumentation.publicStatus",{token})).hasPendingSubmission,false);
  const after=JSON.parse(await cloneSql(`SELECT jsonb_build_object(
    'request', (SELECT count(*) FROM public.payment_documentation_requests WHERE id=${requestId} AND tenant_id=${tenantId}
      AND site_id=${siteId} AND invoice_id=${invoiceId} AND status='approved' AND payment_id=${paymentId} AND reviewed_by_user_id IS NOT NULL),
    'payment',(SELECT count(*) FROM public.payments WHERE id=${paymentId} AND tenant_id=${tenantId} AND site_id=${siteId} AND invoice_id=${invoiceId} AND amount=5 AND payment_method='cash'),
    'invoicePayments',(SELECT count(*) FROM public.payments WHERE tenant_id=${tenantId} AND invoice_id=${invoiceId}),
    'movement',(SELECT count(*) FROM public.account_transactions WHERE related_payment_id=${paymentId}
      AND tenant_id=${tenantId} AND account_id=${accountId} AND transaction_type='collection' AND amount=5),
    'balance',(SELECT balance_due FROM public.invoices WHERE tenant_id=${tenantId} AND id=${invoiceId}),
    'paid',(SELECT paid_amount FROM public.invoices WHERE tenant_id=${tenantId} AND id=${invoiceId}),
    'receiptQueueRows',(SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId}
      AND invoice_id=${invoiceId} AND channel='sms' AND event_type='payment_received'
      AND operation_key='payment_receipt:${paymentId}'),
    'providerAttempts',(SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId} AND (provider_message_id IS NOT NULL OR provider_request_started_at IS NOT NULL OR status IN ('submitted','delivered','read'))))`));
  assert.deepEqual([after.request,after.payment,after.invoicePayments,after.movement],[1,1,1,1]);
  assert.deepEqual([Number(after.balance),Number(after.paid)],[Number(before.balance)-amount,amount]);
  assert.equal(after.providerAttempts,before.providerAttempts,"no real provider attempts");

  assert.equal(after.receiptQueueRows,0);assert.equal(after.providerAttempts,0);
  assert.equal(cloneSql(pinQuery),beforePin);
  if(afterApproved)await afterApproved(token);
}
async function ordinaryOffer({ownerCall,publicCall,platformBearer,ownerBearer,tenantId,siteId,accountId,cloneSql,api}){
  const owner=(route,input,mutation=false)=>ownerCall("powerhub."+route,ownerBearer,input,mutation);
  const admin=(route,input,mutation=false)=>ownerCall("admin."+route,platformBearer,input,mutation);
  const call=async(fn,route,input,mutation=false)=>{
    const r=await fn(route,input,mutation);
    assert.equal(r.status,200,"ordinary "+route+" must succeed");
    assert.ok(r.data!==null&&r.data!==undefined,"ordinary "+route+" response");
    return r.data;
  };
  const id=raw=>{const n=Number(raw);assert.ok(Number.isSafeInteger(n)&&n>0);return n;};
  assert.equal((await call(admin,"ownerAccessCheck")).ownerAccess,true);
  const entitlement=()=>call(owner,"paymentDocumentation.access",{siteId});
  const prior=await entitlement();
  assert.deepEqual([prior.packageCode,prior.allowed,prior.adminStatus],["advanced",false,"inherit"]);
  assert.equal(await cloneSql(`SELECT
    (EXISTS(SELECT FROM public.tenant_subscriptions WHERE tenant_id=${tenantId} AND package_code='advanced'
      AND status IN ('active','trial') AND (ends_at IS NULL OR ends_at>now()))
      AND NOT EXISTS(SELECT FROM public.tenant_feature_controls WHERE tenant_id=${tenantId} AND feature_key='payment_documentation')
      AND NOT EXISTS(SELECT FROM public.tenant_feature_entitlements WHERE tenant_id=${tenantId} AND feature_key='payment_documentation')
      AND NOT EXISTS(SELECT FROM public.subscribers WHERE tenant_id=${tenantId} AND phone IN ('0590000927','+970590000927'))
      AND NOT EXISTS(SELECT FROM public.tenant_messaging_configurations WHERE tenant_id=${tenantId} AND is_active)
      AND to_regnamespace('cba_paydoc_offer_rehearsal') IS NULL)`),"t");
  const catalogHash=()=>cloneSql("SELECT md5(value::text) FROM public.platform_settings WHERE setting_key='subscription_package_catalog' AND is_enabled");
  const before=await catalogHash();
  assert.match(before,/^[a-f0-9]{32}$/);
  const oldBlock=process.env.POWERHUB_BLOCK_REAL_SMS;
  process.env.POWERHUB_BLOCK_REAL_SMS="true";
  let offerInstalled=false,offerAttempted=false,controlTouched=false;
  try {
    // Exact same temporary synthetic offer design already exercised by the
    // previous first-company proof (advanced paymentDocumentationPolicy addon).
    // Never update the source catalog or a hosted plan; only this guarded clone.
    offerAttempted=true;
    await cloneSql(`CREATE SCHEMA cba_paydoc_offer_rehearsal;
      CREATE TABLE cba_paydoc_offer_rehearsal.before_policies AS SELECT * FROM public.package_feature_policies;
      CREATE TABLE cba_paydoc_offer_rehearsal.before_catalog AS SELECT value FROM public.platform_settings
      WHERE setting_key='subscription_package_catalog' AND is_enabled;
      UPDATE public.platform_settings ps SET value=jsonb_set(ps.value,'{packages}',(
        SELECT jsonb_agg(CASE WHEN p->>'code'='advanced' THEN p || '{"paymentDocumentationPolicy":"addon"}'::jsonb
          ELSE p END ORDER BY ord) FROM jsonb_array_elements(ps.value->'packages') WITH ORDINALITY x(p,ord)
      ),false) WHERE setting_key='subscription_package_catalog' AND is_enabled`);
    offerInstalled=true;
    assert.equal(await cloneSql("SELECT count(*) FROM public.package_feature_policies WHERE package_code='advanced' AND feature_key='payment_documentation' AND policy='addon'"),"1");
    assert.equal((await entitlement()).allowed,false,"temporary offer is not itself an activation");
    const controlInput={tenantId,featureKey:"payment_documentation",limitMode:"inherit"};
    controlTouched=true;
    const enabled=await call(admin,"setTenantFeatureControl",{...controlInput,status:"enabled",reason:"CB-A synthetic ordinary payment documentation"},true);
    assert.deepEqual([Number(enabled.tenantId),enabled.featureKey,enabled.status],[tenantId,"payment_documentation","enabled"]);
    const ready=await entitlement();
    assert.deepEqual([ready.allowed,ready.adminStatus],[true,"enabled"]);

    // Dedicated second subscriber; the existing billing/collection cohort is
    // left untouched. Use the ordinary tariff already created by billing flow.
    const cycle=await call(owner,"readingCycle.currentBounds",{siteId});
    const start=Date.parse(cycle.startAt),end=Date.parse(cycle.endAt);
    assert.ok(Number.isFinite(start)&&Number.isFinite(end)&&start<end);
    const subscriber=await call(owner,"subscribers.create",{siteId,
      fullName:"CB-A Fixture Payment Documentation Subscriber",phone:"0590000927",
      subscriptionType:"residential",clientOperationId:randomUUID(),openingReading:"200.00",
      openingReadingAt:new Date(start-60*60*1000).toISOString(),openingReadingApproved:true},true);
    const subscriberId=id(subscriber.id),openingId=id(subscriber.openingReadingId);
    assert.equal(subscriber.openingReadingStatus,"approved");
    assert.equal(await cloneSql(`SELECT concat_ws('|',
      (SELECT count(*) FROM public.meter_readings WHERE tenant_id=${tenantId} AND subscriber_id=${subscriberId}
        AND id=${openingId} AND reading_value=200 AND status='approved' AND is_opening_baseline),
      (SELECT count(*) FROM public.invoices WHERE tenant_id=${tenantId} AND subscriber_id=${subscriberId}))`),"1|0");
    const readingAt=new Date();
    assert.ok(readingAt.getTime()>=start&&readingAt.getTime()<end);
    const reading=await call(owner,"readings.create",{siteId,subscriberId,readingValue:"210.00",readingAt,
      captureMethod:"manual",clientOperationId:randomUUID()},true);
    const readingId=id(reading.id),invoiceId=id(reading.invoiceId);
    assert.deepEqual([reading.status,reading.consumptionKwh,reading.totalAmount,reading.replayed],["approved",10,20,false]);
    assert.ok(Array.isArray(reading.deliveries)&&reading.deliveries.every(r=>r.status==="skipped"));
    const invoices=await call(owner,"invoices.list",{siteId});
    const related=invoices.filter(i=>i.subscriberId===subscriberId);
    assert.equal(related.length,1);
    assert.deepEqual([related[0].id,Number(related[0].totalAmount),Number(related[0].paidAmount),Number(related[0].balanceDue)],[invoiceId,20,0,20]);
    const invoiceNo=related[0].invoiceNo;
    await proveRepairedReceipt({origin:api.origin,tenantId,siteId,invoiceId,subscriberId,readingId,accountId,invoiceNo,
      ownerCall:owner,publicCall,cloneSql,
      afterApproved:async token=>{
        const disabled=await call(admin,"setTenantFeatureControl",{...controlInput,status:"disabled",reason:"CB-A synthetic ordinary payment documentation disable"},true);
        assert.deepEqual([Number(disabled.tenantId),disabled.featureKey,disabled.status],[tenantId,"payment_documentation","disabled"]);
        const off=await entitlement();
        assert.deepEqual([off.allowed,off.adminStatus],[false,"disabled"]);
        const stillOpens=await call(publicCall,"invoices.publicByToken",{token});
        assert.deepEqual([Number(stillOpens.invoice?.id),stillOpens.paymentDocumentationAvailable],[invoiceId,false]);
      }});
    assert.equal(await cloneSql(`SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId}
      AND (provider_message_id IS NOT NULL OR provider_request_started_at IS NOT NULL OR status IN ('submitted','delivered','read'))`),"0");
  } finally {
    try {
      if(controlTouched) {
        const reset=await call(admin,"resetTenantFeatureControl",{tenantId,featureKey:"payment_documentation",reason:"CB-A disposable test cleanup"},true);
        assert.equal(reset.success,true);
      }
    } finally {
      try {
        // A timeout could have followed a successful clone transaction. Do
        // not repeat setup; only adopt a snapshot created by this invocation
        // if its exact pre-change catalog hash and both tables are present.
        if(offerAttempted&&!offerInstalled) {
          const scratch=await cloneSql("SELECT CASE WHEN to_regnamespace('cba_paydoc_offer_rehearsal') IS NULL THEN 'absent' WHEN to_regclass('cba_paydoc_offer_rehearsal.before_catalog') IS NOT NULL AND to_regclass('cba_paydoc_offer_rehearsal.before_policies') IS NOT NULL THEN 'present' ELSE 'invalid' END");
          assert.ok(scratch==="absent"||scratch==="present","uncertain offer fixture scope");
          if(scratch==="present"){
            assert.equal(await cloneSql("SELECT md5(value::text) FROM cba_paydoc_offer_rehearsal.before_catalog"),before,"uncertain fixture snapshot fingerprint");
            offerInstalled=true;
          }
        }
        if(offerInstalled) await cloneSql(`UPDATE public.platform_settings ps
          SET value=(SELECT value FROM cba_paydoc_offer_rehearsal.before_catalog)
          WHERE setting_key='subscription_package_catalog' AND is_enabled;
          INSERT INTO public.package_feature_policies SELECT * FROM cba_paydoc_offer_rehearsal.before_policies
          ON CONFLICT(package_code,feature_key) DO UPDATE SET policy=EXCLUDED.policy,default_limit=EXCLUDED.default_limit,
            limit_mode=EXCLUDED.limit_mode,source=EXCLUDED.source,created_at=EXCLUDED.created_at,updated_at=EXCLUDED.updated_at;
          DO $$ BEGIN IF EXISTS ((SELECT * FROM public.package_feature_policies EXCEPT ALL SELECT * FROM cba_paydoc_offer_rehearsal.before_policies)
          UNION ALL (SELECT * FROM cba_paydoc_offer_rehearsal.before_policies EXCEPT ALL SELECT * FROM public.package_feature_policies))
          THEN RAISE EXCEPTION 'CB_A_SYNTHETIC_DOCUMENTATION_OFFER_CHANGED_PACKAGE_POLICIES'; END IF; END $$;
          DROP TABLE cba_paydoc_offer_rehearsal.before_policies;
          DROP TABLE cba_paydoc_offer_rehearsal.before_catalog;
          DROP SCHEMA cba_paydoc_offer_rehearsal`);
      } finally {
        if(oldBlock===undefined)delete process.env.POWERHUB_BLOCK_REAL_SMS;
        else process.env.POWERHUB_BLOCK_REAL_SMS=oldBlock;
      }
    }
  }
  assert.equal(await catalogHash(),before);
  const restored=await entitlement();
  assert.deepEqual([restored.packageCode,restored.allowed,restored.adminStatus],["advanced",false,"inherit"]);
  assert.equal(await cloneSql(`SELECT
    (NOT EXISTS(SELECT FROM public.tenant_feature_controls WHERE tenant_id=${tenantId} AND feature_key='payment_documentation')
     AND NOT EXISTS(SELECT FROM public.tenant_feature_entitlements WHERE tenant_id=${tenantId} AND feature_key='payment_documentation'))`),"t");

}

async function verifyOrdinaryFinanceReports({ownerCall,ownerBearer,tenantId,siteId,accountId,sql,setStage}){
  // Existing native fixture has completed its ordinary receipt and feature cleanup.
  // Read committed custody first; do not infer amounts from report output or fixture toggles.
  const source=()=>JSON.parse(sql(`SELECT jsonb_build_object(
    'accountCount',(SELECT count(*) FROM public.company_accounts WHERE tenant_id=${tenantId}),
    'opening',(SELECT opening_balance FROM public.company_accounts WHERE tenant_id=${tenantId} AND id=${accountId} AND account_type='cash'),
    'invoiceCount',(SELECT count(*) FROM public.invoices WHERE tenant_id=${tenantId} AND site_id=${siteId}),
    'invoiced',(SELECT coalesce(sum(total_amount),0) FROM public.invoices WHERE tenant_id=${tenantId} AND site_id=${siteId}),
    'due',(SELECT coalesce(sum(balance_due),0) FROM public.invoices WHERE tenant_id=${tenantId} AND site_id=${siteId}),
    'paid',(SELECT coalesce(sum(paid_amount),0) FROM public.invoices WHERE tenant_id=${tenantId} AND site_id=${siteId}),
    'paymentCount',(SELECT count(*) FROM public.payments WHERE tenant_id=${tenantId} AND site_id=${siteId}),
    'collected',(SELECT coalesce(sum(amount),0) FROM public.payments WHERE tenant_id=${tenantId} AND site_id=${siteId} AND status='completed'),
    'movementCount',(SELECT count(*) FROM public.account_transactions WHERE tenant_id=${tenantId}),
    'collection',(SELECT coalesce(sum(amount),0) FROM public.account_transactions WHERE tenant_id=${tenantId} AND account_id=${accountId} AND transaction_type='collection'),
    'expenses',(SELECT count(*) FROM public.expenses WHERE tenant_id=${tenantId} AND site_id=${siteId}),
    'settlements',(SELECT count(*) FROM public.financial_settlements WHERE tenant_id=${tenantId} AND site_id=${siteId}),
    'payroll',(SELECT count(*) FROM public.payroll_runs WHERE tenant_id=${tenantId} AND site_id=${siteId}),
    'notifications',(SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId})
  )`));
  const boundary=()=>sql(`SELECT concat_ws('|',
    (SELECT md5(coalesce(jsonb_agg(to_jsonb(a) ORDER BY a.id)::text,'[]')) FROM public.company_accounts a WHERE a.tenant_id=${tenantId}),
    (SELECT md5(coalesce(jsonb_agg(to_jsonb(i) ORDER BY i.id)::text,'[]')) FROM public.invoices i WHERE i.tenant_id=${tenantId}),
    (SELECT md5(coalesce(jsonb_agg(to_jsonb(p) ORDER BY p.id)::text,'[]')) FROM public.payments p WHERE p.tenant_id=${tenantId}),
    (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY t.id)::text,'[]')) FROM public.account_transactions t WHERE t.tenant_id=${tenantId})
  )`);
  setStage("finance-source-custody");
  const before=source(), fingerprint=boundary();
  assert.deepEqual([before.accountCount,before.invoiceCount,before.paymentCount,before.movementCount,before.expenses,before.settlements,before.payroll,before.notifications],[1,1,1,1,0,0,0,0]);
  const [opening,invoiced,due,paid,collected,collection]=["opening","invoiced","due","paid","collected","collection"].map(key=>Number(before[key]));
  assert.deepEqual([opening,invoiced,due,paid,collected,collection],[25,20,15,5,5,5]);
  const request=async(route,input)=>{
    setStage("finance-read-"+route.replaceAll(".","-"));
    const result=await ownerCall("powerhub."+route,ownerBearer,input);
    assert.equal(result.status,200,"ordinary report "+route);
    assert.ok(result.data!=null,"ordinary report "+route+" response");
    return result.data;
  };
  const today=new Date(), day=ms=>new Date(today.getTime()+ms*86400000).toISOString().slice(0,10);
  const range={siteId,startDate:day(-1),endDate:day(1)};
  const position=await request("reports.currentPosition",{siteId});
  assert.deepEqual([position.cashBalance,position.subscriberReceivables,position.accountCount,position.sharedAccountCount],[opening+collection,due,1,0]);
  assert.deepEqual(position.accounts.map(a=>[a.id,a.type,a.balance,a.shared]),[[accountId,"cash",opening+collection,false]]);
  const report=await request("reports.range",range);
  const summary=report.summary;
  assert.deepEqual([summary.invoiced,summary.collected,summary.grossCollected,summary.outstanding,summary.expenseTotal,summary.allExpenseTotal],[invoiced,paid,collected,due,0,0]);
  assert.deepEqual(report.paymentDetails.map(p=>[p.paymentMethod,p.grossAmount,p.invoiceAppliedAmount,p.subscriberCreditAmount]),[["cash",collected,paid,0]]);
  const expenseAccounts=await request("expenses.filterAccounts",{siteId});
  assert.deepEqual(expenseAccounts.map(a=>[a.id,a.accountType]),[[accountId,"cash"]]);
  assert.deepEqual(await request("expenses.list",{siteId}),[]);
  assert.deepEqual(await request("settlements.list",{siteId}),[]);
  const preview=await request("settlements.preview",{siteId,periodStart:range.startDate+"T00:00:00.000Z",periodEnd:range.endDate+"T23:59:59.999Z"});
  assert.deepEqual([preview.totalCollected,preview.totalExpenses,preview.bookProfit,preview.cashBreakdown.inflows.subscriberCollections],[paid,0,paid,collection]);
  assert.equal(preview.cashBalanceComplete,true,"complete cash scope required for this one-account fixture");
  assert.equal(preview.bookCashBalance,opening+collection);
  const payroll=await request("reports.payrollAccrualReview",{siteId,period:today.toISOString().slice(0,7)});
  assert.equal(payroll.scopeSiteId,siteId);
  assert.deepEqual(payroll.counts,{draft:0,approved:0,paid:0,cancelled:0});
  assert.deepEqual(payroll.reconciliationIssues,[]);
  assert.equal(payroll.readyForProfitStatement,false);
  setStage("finance-final-custody");
  assert.deepEqual(source(),before);
  assert.equal(boundary(),fingerprint,"read-only reports preserve committed custody");
  assert.equal(process.env.POWERHUB_BLOCK_REAL_SMS,"true");
  console.log("PR359_CBA_NATIVE_LOCAL_FINANCIAL_REPORTS_PASS mounted_owner=true current_position=true range=true settlement_preview=true account_filter=true expenses_empty=true settlements_empty=true payroll_empty=true custody_unchanged=true payroll_payment_tested=false settlement_approval_tested=false provider_started=0 hosted=false release_authorized=false");
}

async function verifyIndependentSettlementApproval({ownerCall,ownerBearer,actorCall,actor,ownerId,tenantId,siteId,sql,setStage,lockFinalization=false}){
  // No financial movement is allowed. Normal mode stops at approved; an
  // explicit separate disposable opt-in may test finalization of this one row.
  const boundary=()=>sql(`SELECT concat_ws('|',
    (SELECT md5(coalesce(jsonb_agg(to_jsonb(a) ORDER BY a.id)::text,'[]')) FROM public.account_transactions a WHERE a.tenant_id=${tenantId}),
    (SELECT md5(coalesce(jsonb_agg(to_jsonb(p) ORDER BY p.id)::text,'[]')) FROM public.payments p WHERE p.tenant_id=${tenantId}),
    (SELECT count(*) FROM public.expenses WHERE tenant_id=${tenantId}),
    (SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId})
  )`);
  const before=boundary();
  const request=async(route,input,mutation=false)=>{
    setStage("ordinary-two-actor-settlement-owner-"+route.replaceAll(".","-"));
    const result=await ownerCall("powerhub."+route,ownerBearer,input,mutation);
    console.log("PR359_CBA_NATIVE_SETTLEMENT_ROUTE actor=owner route="+route+" http="+result.status);
    assert.equal(result.status,200);return result.data;
  };
  const today=new Date(),day=offset=>new Date(today.getTime()+offset*86400000).toISOString().slice(0,10);
  const period={siteId,periodStart:day(-1)+"T00:00:00.000Z",periodEnd:day(1)+"T23:59:59.999Z"};
  assert.deepEqual(await request("settlements.list",{siteId}),[]);
  const preview=await request("settlements.preview",period);
  assert.equal(preview.isReconciled,true,"existing reconciliation must authorize settlement preparation");
  assert.equal(preview.cashBalanceComplete,true);
  assert.deepEqual([preview.totalCollected,preview.totalExpenses,preview.bookProfit,preview.bookCashBalance],[5,0,5,30]);
  const created=await request("settlements.create",{...period,actualCash:preview.bookCashBalance,notes:"Synthetic two-actor settlement"},true);
  const settlementId=Number(created.id);assert.ok(Number.isSafeInteger(settlementId)&&settlementId>0);
  const row=async()=>{
    const rows=await request("settlements.list",{siteId});
    assert.equal(rows.length,1);assert.equal(rows[0].id,settlementId);return rows[0];
  };
  const draft=await row();
  assert.deepEqual([draft.status,draft.createdByUserId,draft.approvedByUserId,draft.lockedAt,Number(draft.totalCollected),Number(draft.bookCashBalance),Number(draft.actualCash),Number(draft.difference)],
    ["draft",ownerId,null,null,5,30,30,0]);
  assert.deepEqual(await request("settlements.setStatus",{siteId,settlementId,status:"submitted"},true),{success:true});
  assert.deepEqual([(await row()).status,(await row()).lockedAt],["submitted",null]);
  setStage("ordinary-two-actor-settlement-creator-denial");
  const denied=await ownerCall("powerhub.settlements.setStatus",ownerBearer,{siteId,settlementId,status:"approved"},true);
  console.log("PR359_CBA_NATIVE_SETTLEMENT_CREATOR_APPROVAL http="+denied.status);
  assert.equal(denied.status,403);assert.equal(denied.code,"FORBIDDEN");
  const submitted=await row();
  assert.deepEqual([submitted.status,submitted.approvedByUserId,submitted.lockedAt],["submitted",null,null]);
  assert.equal(boundary(),before);
  setStage("ordinary-two-actor-settlement-accountant-approval");
  const approved=await actorCall("powerhub.settlements.setStatus",{siteId,settlementId,status:"approved"},true);
  console.log("PR359_CBA_NATIVE_SETTLEMENT_INDEPENDENT_APPROVAL http="+approved.status);
  assert.equal(approved.status,200);assert.deepEqual(approved.data,{success:true});
  const final=await row();
  assert.deepEqual([final.status,final.createdByUserId,final.approvedByUserId,final.lockedAt,Number(final.totalCollected),Number(final.bookCashBalance),Number(final.actualCash),Number(final.difference)],
    ["approved",ownerId,actor.userId,null,5,30,30,0]);
  setStage("ordinary-two-actor-settlement-reconcile");
  assert.equal(sql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.financial_settlements WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${settlementId} AND status='approved' AND created_by_user_id=${ownerId} AND approved_by_user_id=${actor.userId} AND locked_at IS NULL AND total_collected=5 AND book_cash_balance=30 AND actual_cash=30 AND difference=0),
    (SELECT count(*) FROM public.audit_logs WHERE tenant_id=${tenantId} AND site_id=${siteId} AND entity_type='financial_settlement' AND entity_id='${settlementId}' AND user_id=${actor.userId} AND after_data->>'status'='approved')
  )`),"1|1");
  assert.equal(boundary(),before);
  console.log("PR359_CBA_NATIVE_LOCAL_SETTLEMENT_INDEPENDENT_APPROVAL_PASS draft=true submitted=true creator_denied=true separate_accountant=true approved=true audit_once=true unlocked=true cash_unchanged=true lock_tested=false hosted=false release_authorized=false");
  if(lockFinalization){
    // The exact independent accountant that approved the reconciled row
    // performs the normal existing finalization, never a payout or write to
    // the underlying ledger. No replay on an uncertain response.
    assert.notEqual(actor.userId,ownerId);
    assert.equal(process.env.POWERHUB_BLOCK_REAL_SMS,"true");
    setStage("ordinary-two-actor-settlement-lock");
    const locked=await actorCall("powerhub.settlements.setStatus",{siteId,settlementId,status:"locked"},true);
    console.log("PR359_CBA_NATIVE_SETTLEMENT_ACCOUNTANT_LOCK http="+locked.status);
    assert.equal(locked.status,200);assert.deepEqual(locked.data,{success:true});
    const lockedRow=await row();
    setStage("ordinary-two-actor-settlement-lock-readback");
    assert.deepEqual([lockedRow.status,lockedRow.createdByUserId,lockedRow.approvedByUserId,Number(lockedRow.totalCollected),Number(lockedRow.bookCashBalance),Number(lockedRow.actualCash),Number(lockedRow.difference)],
      ["locked",ownerId,actor.userId,5,30,30,0]);
    assert.ok(lockedRow.lockedAt!==null&&Number.isFinite(Date.parse(String(lockedRow.lockedAt))));
    assert.equal(sql(`SELECT concat_ws('|',
      (SELECT count(*) FROM public.financial_settlements WHERE tenant_id=${tenantId} AND site_id=${siteId} AND id=${settlementId} AND status='locked' AND created_by_user_id=${ownerId} AND approved_by_user_id=${actor.userId} AND locked_at IS NOT NULL AND total_collected=5 AND book_cash_balance=30 AND actual_cash=30 AND difference=0),
      (SELECT count(*) FROM public.audit_logs WHERE tenant_id=${tenantId} AND site_id=${siteId} AND entity_type='financial_settlement' AND entity_id='${settlementId}' AND user_id=${actor.userId} AND after_data->>'status'='approved'),
      (SELECT count(*) FROM public.audit_logs WHERE tenant_id=${tenantId} AND site_id=${siteId} AND entity_type='financial_settlement' AND entity_id='${settlementId}' AND user_id=${actor.userId} AND after_data->>'status'='locked')
    )`),"1|1|1");
    const lockedPosition=await request("reports.currentPosition",{siteId});
    assert.deepEqual([lockedPosition.cashBalance,lockedPosition.subscriberReceivables],[30,15]);
    assert.equal(boundary(),before,"finalization may not change underlying monetary custody");
    assert.equal(process.env.POWERHUB_BLOCK_REAL_SMS,"true");
    console.log("PR359_CBA_NATIVE_LOCAL_SETTLEMENT_FINALIZATION_PASS separate_accountant=true locked=true audit_once=true cash_unchanged=true no_payout=true no_replay_attempted=true underlying_ledger_unchanged=true hosted=false release_authorized=false");
  }

}
export async function verifyNativeRepairedPaymentReceipt(ctx,approvalActor){
  const out=path.join(temp,"cba-native-local-repaired-payment-receipt-evidence.json");
  let stage="scope";
  try{
    assert.ok(!invoked);invoked=true;
    assert.equal(process.env.POWERHUB_CBA_NATIVE_PAYMENT_RECEIPT_FIXTURE,"1");
    const payrollApproval=process.env.POWERHUB_CBA_NATIVE_PAYROLL_APPROVAL==="1",settlementApproval=process.env.POWERHUB_CBA_NATIVE_SETTLEMENT_APPROVAL==="1";
    const settlementLock=process.env.POWERHUB_CBA_NATIVE_SETTLEMENT_LOCK==="1";
    assert.ok(!(payrollApproval&&settlementApproval)&&(!settlementLock||settlementApproval));
    const approvalMode=payrollApproval?"payroll":settlementApproval?"settlement":null;
    assert.equal(Boolean(approvalActor),Boolean(approvalMode));
    assert.equal(process.env.POWERHUB_CBA_NATIVE_STAFF_FIXTURE,"1");
    assert.equal(process.env.POWERHUB_CBA_NATIVE_TENANT_OWNER_FIXTURE,"1");
    assert.equal(process.env.POWERHUB_CBA_REPAIRED_STORAGE_PREP,"1");
    assert.equal(process.env.GITHUB_ACTIONS,"true");
    assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");
    assert.match(revision,/^[a-f0-9]{40}$/);assert.ok(path.isAbsolute(temp)&&!process.env.VERCEL&&!process.env.VERCEL_ENV);
    const {binding,api,anonKey,catalogSql,before,seed,projSql,tenantId,siteId,ownerId,ownerSubject,ownerDevice,ownerBearer,platformBearer,platformDevice}=ctx;
    const {sql}=binding;
    assert.ok(binding.revision===revision&&binding.temp===temp&&binding.localProject===path.join(temp,"pr359-cba-independent-restore")&&fs.realpathSync(binding.localProject)===binding.localProject&&!fs.lstatSync(path.join(binding.localProject,"supabase/.temp/project-ref"),{throwIfNoEntry:false}));
    assert.ok(api.protocol==="http:"&&["127.0.0.1","localhost"].includes(api.hostname)&&api.port===binding.port&&api.origin===process.env.SUPABASE_URL&&api.origin===process.env.VITE_SUPABASE_URL&&anonKey===process.env.VITE_SUPABASE_PUBLISHABLE_KEY&&anonKey!==process.env.SUPABASE_SERVICE_ROLE_KEY);
    assert.ok([tenantId,siteId,ownerId].every(n=>Number.isSafeInteger(n)&&n>0));
    assert.match(ownerSubject,/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i);
    assert.ok([ownerDevice,platformDevice].every(v=>typeof v==="string"&&/^[0-9a-f-]{36}$/i.test(v)));
    assert.ok([ownerBearer,platformBearer].every(v=>typeof v==="string"&&v.length>20));
    const staff=read(path.join(temp,"cba-native-local-staff-fixture-evidence.json"));
    assert.ok(staff.revision===revision&&staff.syntheticOnly&&staff.staffCreationVerified&&staff.defaultRightsVerified&&staff.customRightsVerified&&staff.exactPersistedAssignments&&!staff.hosted&&!staff.releaseAuthorized);
    assert.deepEqual(JSON.parse(sql(catalogSql)),before);assert.deepEqual(JSON.parse(sql(projSql)),seed);
    assert.equal(sql(`SELECT current_database()='postgres' AND current_user='postgres' AND session_user='postgres' AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery()
      AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle'
      AND (SELECT count(*) FROM public.tenants)=1 AND (SELECT count(*) FROM public.sites)=1
      AND EXISTS(SELECT FROM public.users WHERE id=${ownerId} AND auth_user_id='${ownerSubject}' AND email='cba-native-first-tenant-owner@example.invalid' AND NOT must_change_password)
      AND EXISTS(SELECT FROM public.tenant_members WHERE tenant_id=${tenantId} AND user_id=${ownerId} AND role='owner' AND is_active)
      AND EXISTS(SELECT FROM public.sites WHERE id=${siteId} AND tenant_id=${tenantId})
      AND NOT EXISTS(SELECT FROM public.subscribers) AND NOT EXISTS(SELECT FROM public.invoices)
      AND NOT EXISTS(SELECT FROM public.payments) AND NOT EXISTS(SELECT FROM public.company_accounts)
      AND NOT EXISTS(SELECT FROM public.notification_messages);`),"t");
    const beforePin=sql(pinQuery);assert.deepEqual(beforePin.split("|").slice(0,2),pins);
    assert.equal(process.env.POWERHUB_BLOCK_REAL_SMS,"true");
    const [{default:express},{createExpressMiddleware},{appRouter},{createContext}]=await Promise.all([import("express"),import("@trpc/server/adapters/express"),import("../server/routers.ts"),import("../server/_core/context.ts")]);
    const getRoutes=["admin.ownerAccessCheck","powerhub.paymentDocumentation.access","powerhub.readingCycle.currentBounds","powerhub.invoices.list","powerhub.invoices.publicByToken","powerhub.paymentDocumentation.publicContext","powerhub.paymentDocumentation.publicStatus","powerhub.reports.currentPosition","powerhub.reports.range","powerhub.expenses.filterAccounts","powerhub.expenses.list","powerhub.settlements.list","powerhub.settlements.preview","powerhub.reports.payrollAccrualReview","powerhub.hr.listEmployees","powerhub.hr.listAttendance","powerhub.hr.listPayrollRuns","powerhub.hr.getPayrollDetails","powerhub.hr.overview"];
    const postRoutes=["powerhub.companyAccounts.create","powerhub.tariffs.create","admin.setTenantFeatureControl","admin.resetTenantFeatureControl","powerhub.subscribers.create","powerhub.readings.create","powerhub.companyAccounts.updatePaymentDocumentationVisibility","powerhub.invoices.createShareLink","powerhub.paymentDocumentation.publicSubmit","powerhub.paymentDocumentation.approve","powerhub.hr.createEmployee","powerhub.hr.upsertAttendance","powerhub.hr.createPayrollDraft","powerhub.hr.cancelPayrollDraft","powerhub.hr.approvePayroll"];
    if(approvalMode)getRoutes.push("auth.me","powerhub.staff.myAccess","powerhub.sites.list");
    if(settlementApproval)postRoutes.push("powerhub.settlements.create","powerhub.settlements.setStatus");
    const permitted=(method,pathname)=>pathname.startsWith("/api/trpc/")&&(method==="GET"?getRoutes:method==="POST"?postRoutes:[]).includes(pathname.slice(10));
    const app=express();app.use((req,res,next)=>permitted(req.method,req.url.split("?")[0])?next():res.sendStatus(404));app.use(express.json({limit:"64kb"}));app.use("/api/trpc",createExpressMiddleware({router:appRouter,createContext}));
    const server=app.listen(0,"127.0.0.1");
    try{
      await new Promise((resolve,reject)=>{if(server.listening)resolve();else{server.once("listening",resolve);server.once("error",reject);}});
      const address=server.address();assert.ok(address&&typeof address==="object"&&address.address==="127.0.0.1");
      const call=(route,bearer,device,input,mutation=false)=>new Promise((resolve,reject)=>{
        const pathname="/api/trpc/"+route,method=mutation?"POST":"GET";assert.ok(permitted(method,pathname));
        const query=!mutation&&input?"?"+new URLSearchParams({input:JSON.stringify(superjson.serialize(input))}).toString():"";
        const body=mutation?JSON.stringify(superjson.serialize(input)):undefined;
        const req=request({host:"127.0.0.1",port:address.port,path:pathname+query,method,headers:{accept:"application/json","content-type":"application/json",...(bearer?{authorization:"Bearer "+bearer,"x-powerhub-device-id":device}:{})}},res=>{
          let bytes="";res.setEncoding("utf8");res.on("data",chunk=>{bytes+=chunk;if(bytes.length>100000)req.destroy(Error("app bound"));});
          res.on("end",()=>{try{const envelope=JSON.parse(bytes);resolve({status:res.statusCode,data:envelope?.result?.data?.json,code:envelope?.error?.json?.data?.code});}catch{reject(Error("app json"));}});res.on("error",reject);
        });req.setTimeout(30000,()=>req.destroy(Error("app deadline")));req.on("error",reject);req.end(body);
      });
      const ownerCall=(route,bearer,input,mutation=false)=>{assert.ok(bearer===ownerBearer||bearer===platformBearer);return call(route,bearer,bearer===ownerBearer?ownerDevice:platformDevice,input,mutation);};
      const publicCall=(route,input,mutation=false)=>call("powerhub."+route,null,null,input,mutation);
      let actorCall;
      if(approvalMode){
        stage="ordinary-approval-actor-identity";
        const a=approvalActor;
        assert.ok(a&&Number.isSafeInteger(a.userId)&&a.userId>0&&a.userId!==ownerId&&Number.isSafeInteger(a.profileId)&&a.profileId>0&&a.subject!==ownerSubject&&a.bearer!==ownerBearer&&a.bearer!==platformBearer&&a.device!==ownerDevice&&a.device!==platformDevice);
        assert.match(a.subject,/^[0-9a-f-]{36}$/i);assert.match(a.device,/^[0-9a-f-]{36}$/i);assert.ok(typeof a.bearer==="string"&&a.bearer.length>20&&Array.isArray(a.expected));
        actorCall=(route,input,mutation=false)=>call(route,a.bearer,a.device,input,mutation);
        const me=await actorCall("auth.me");
        const access=await actorCall("powerhub.staff.myAccess",{siteId});
        const sites=await actorCall("powerhub.sites.list");
        assert.ok(me.status===200&&me.data.id===a.userId&&me.data.openId===a.subject&&me.data.role==="user"&&me.data.platformRole===null&&me.data.mustChangePassword===false);
        assert.ok(access.status===200&&access.data.role==="accountant"&&access.data.tenantId===tenantId&&access.data.usesPermissionOverride===true&&Array.isArray(access.data.permissions));
        assert.deepEqual([...access.data.permissions].sort(),[...a.expected].sort());
        assert.ok(sites.status===200&&Array.isArray(sites.data)&&sites.data.length===1&&Number(sites.data[0].id)===siteId&&Number(sites.data[0].tenantId)===tenantId);
        assert.equal(sql(`SELECT count(*) FROM public.staff_profiles WHERE id=${a.profileId} AND tenant_id=${tenantId} AND site_id=${siteId} AND user_id=${a.userId} AND role='accountant' AND is_active AND archived_at IS NULL`),"1");
        const required=payrollApproval?"managePayroll":"manageExpenses";
        console.log("PR359_CBA_NATIVE_INDEPENDENT_APPROVER_CAPABILITY mode="+approvalMode+" permitted="+access.data.permissions.includes(required));
        stage="ordinary-approval-actor-required-capability";
        assert.ok(access.data.permissions.includes(required),"ordinary accountant lacks required capability; no grants altered");
      }
      stage="ordinary-account-tariff";
      const account=await ownerCall("powerhub.companyAccounts.create",ownerBearer,{siteId,name:"CB-A Native Receipt Cash",accountType:"cash",phoneNumber:"0590000924",openingBalance:25,siteIds:[siteId]},true);
      assert.equal(account.status,200);const accountId=Number(account.data?.id);assert.ok(Number.isSafeInteger(accountId)&&accountId>0);
      const tariff=await ownerCall("powerhub.tariffs.create",ownerBearer,{siteId,pricePerKwh:2,fixedFee:0,taxRate:0,clientOperationId:randomUUID()},true);assert.equal(tariff.status,200);
      stage="ordinary-feature-invoice-receipt";
      await ordinaryOffer({ownerCall,publicCall,platformBearer,ownerBearer,tenantId,siteId,accountId,cloneSql:sql,api});
      stage="ordinary-financial-reports";
      await verifyOrdinaryFinanceReports({ownerCall,ownerBearer,tenantId,siteId,accountId,sql,setStage:value=>{stage=value;}});
      stage="ordinary-hr-draft";
      const {verifyFirstCompanyHrFlow}=await import("./pr359-cba-first-company-hr-flow.ts");
      const hrOwnerCall=(route,bearer,input,mutation=false)=>{assert.equal(bearer,ownerBearer);return ownerCall(route,bearer,input,mutation);};
      await verifyFirstCompanyHrFlow(hrOwnerCall,ownerBearer,siteId,tenantId,sql,{ownerId,setStage:value=>{stage=value;},...(payrollApproval?{approver:{userId:approvalActor.userId,approve:payrollRunId=>actorCall("powerhub.hr.approvePayroll",{siteId,payrollRunId},true)}}:{})});
      if(settlementApproval)await verifyIndependentSettlementApproval({ownerCall,ownerBearer,actorCall,actor:approvalActor,ownerId,tenantId,siteId,sql,setStage:value=>{stage=value;},lockFinalization:settlementLock});
    }finally{server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}
    stage="final-catalog";
    assert.deepEqual(JSON.parse(sql(catalogSql)),before);assert.deepEqual(JSON.parse(sql(projSql)),seed);assert.equal(sql(pinQuery),beforePin);
    fs.writeFileSync(out,JSON.stringify({...base,ordinaryApproval:true,queueOutcome:"channel_disabled",onePayment:true,oneMovement:true,ordinaryFinancialReports:true,payrollEmptyInitialReview:true,ordinaryHrDraftReport:true,creatorPayrollApprovalDenied:true,positivePayrollApprovalTested:payrollApproval,payrollPaymentTested:false,settlementApprovalTested:settlementApproval,settlementLockTested:settlementLock,providerStarted:0,catalogRestored:true})+"\n",{flag:"wx",mode:0o600});
    console.log("PR359_CBA_NATIVE_LOCAL_REPAIRED_PAYMENT_RECEIPT_PASS ordinary_approval=true actual_queue_channel_disabled=true one_payment=true one_movement=true financial_reports=true hr_draft_report=true creator_payroll_approval_denied=true positive_payroll_approval_tested="+payrollApproval+" settlement_approval_tested="+settlementApproval+" settlement_lock_tested="+settlementLock+" catalog_restored=true provider_started=0 hosted=false release_authorized=false");
  }catch{
    if(temp&&path.isAbsolute(temp))fs.writeFileSync(out,JSON.stringify({...base,stage})+"\n",{flag:"wx",mode:0o600});
    console.log("PR359_CBA_NATIVE_LOCAL_REPAIRED_PAYMENT_RECEIPT_PENDING stage="+stage+" hosted=false");process.exitCode=1;
  }
}
