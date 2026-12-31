// A distinct second ordinary billing cohort in the existing disposable first-company
// harness. Uses a real already authenticated platform owner and company owner.
// The temporary catalog fixture mirrors the earlier offer rehearsal and is restored.
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { provePaymentDocumentationHttp } from "./pr359-cba-payment-documentation-http.mjs";
import { submitEntitledPaymentDocumentationBrowser } from "./pr359-cba-public-payment-documentation-browser.mjs";

export async function verifyFirstCompanyPaymentDocumentationFlow({
  ownerCall, publicCall, platformBearer, ownerBearer, tenantId, siteId, accountId, cloneSql, appOrigin,
}) {
  assert.equal(process.env.GITHUB_ACTIONS,"true");
  assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");
  assert.equal(process.env.LOCAL_PROJECT,process.env.RUNNER_TEMP+"/pr359-cba-independent-restore");
  assert.ok(!process.env.VERCEL&&!process.env.VERCEL_ENV);
  assert.ok([tenantId,siteId,accountId].every(n=>Number.isSafeInteger(n)&&n>0));
  assert.ok([ownerCall,publicCall,cloneSql].every(f=>typeof f==="function"));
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
  let offerInstalled=false,offerAttempted=false,controlTouched=false,browserVerified=false;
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
    const browserProof=process.env.CBA_PAYMENT_DOC_BROWSER_PROOF==="1";
    const verified=await provePaymentDocumentationHttp({tenantId,siteId,invoiceId,subscriberId,readingId,accountId,invoiceNo,
      ownerCall:owner,publicCall,cloneSql,
      browserSubmit:browserProof?input=>submitEntitledPaymentDocumentationBrowser({appOrigin,...input}):undefined,
      afterApproved:async token=>{
        const disabled=await call(admin,"setTenantFeatureControl",{...controlInput,status:"disabled",reason:"CB-A synthetic ordinary payment documentation disable"},true);
        assert.deepEqual([Number(disabled.tenantId),disabled.featureKey,disabled.status],[tenantId,"payment_documentation","disabled"]);
        const off=await entitlement();
        assert.deepEqual([off.allowed,off.adminStatus],[false,"disabled"]);
        const stillOpens=await call(publicCall,"invoices.publicByToken",{token});
        assert.deepEqual([Number(stillOpens.invoice?.id),stillOpens.paymentDocumentationAvailable],[invoiceId,false]);
      }});
    browserVerified=verified.browserVerified;
    assert.equal(browserVerified,browserProof);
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
  console.log("PR359_CBA_ORDINARY_PAYMENT_DOCUMENTATION_FEATURE_ROUNDTRIP_PASS actual_admin_enable=true actual_admin_disable=true ordinary_owner_approval=true distinct_invoice=true synthetic_catalog_restored=true provider_started=0 hosted=false browser_verified="+browserVerified+" release_authorized=false");
}
