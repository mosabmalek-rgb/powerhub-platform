// Ordinary payment-documentation lifecycle on an existing disposable synthetic
// invoice. The caller supplies the mounted local tRPC and socket SQL fixture
// adapters; this helper never creates identities, grants features, or sends.
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

export async function provePaymentDocumentationHttp({
  tenantId, siteId, invoiceId, subscriberId, readingId, accountId, invoiceNo, ownerCall, publicCall, cloneSql, afterApproved, browserSubmit,
}) {
  assert.equal(process.env.GITHUB_ACTIONS,"true");
  assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");
  assert.equal(process.env.LOCAL_PROJECT,process.env.RUNNER_TEMP+"/pr359-cba-independent-restore");
  assert.ok(!process.env.VERCEL && !process.env.VERCEL_ENV);
  assert.ok([tenantId,siteId,invoiceId,subscriberId,readingId,accountId].every(n=>Number.isSafeInteger(n)&&n>0));
  assert.ok(typeof invoiceNo==="string"&&invoiceNo.length>0&&invoiceNo.length<=200);
  assert.ok([ownerCall,publicCall,cloneSql].every(f=>typeof f==="function"));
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

  // Before browser submission, fingerprint the restored function and prove
  // one exact DDL replacement under rollback. No queue RPC runs here.
  const receiptQueueCatalog=JSON.parse(await cloneSql(`WITH target AS (
    SELECT to_regprocedure('public.powerhub_queue_payment_sms(bigint,bigint,bigint,text,bigint,bigint,text,text)') AS oid
  ), definition AS (SELECT oid,pg_get_functiondef(oid) AS body FROM target)
  SELECT jsonb_build_object(
    'rpcPresent',oid IS NOT NULL,
    'definitionMd5',md5(body),
    'mixedAdvisoryLockAnchor',coalesce(body ~* 'pg_advisory_xact_lock[[:space:]]*[(][[:space:]]*p_tenant_id[[:space:]]*,[[:space:]]*hashtext',false),
    'mixedAdvisoryOverloadPresent',to_regprocedure('pg_catalog.pg_advisory_xact_lock(bigint,integer)') IS NOT NULL,
    'bigintAdvisoryOverloadPresent',to_regprocedure('pg_catalog.pg_advisory_xact_lock(bigint)') IS NOT NULL,
    'integerPairAdvisoryOverloadPresent',to_regprocedure('pg_catalog.pg_advisory_xact_lock(integer,integer)') IS NOT NULL,
    'receiptBaseUrlHelperPresent',to_regprocedure('public.powerhub_payment_public_base_url()') IS NOT NULL
  ) FROM definition`));
  console.log("PR359_CBA_PAYMENT_RECEIPT_QUEUE_CATALOG",JSON.stringify(receiptQueueCatalog));
  assert.equal(receiptQueueCatalog.definitionMd5,"591abf82b6b1cda1eba4c2272601e718");
  const queueCatalogSignature="public.powerhub_queue_payment_sms(bigint,bigint,bigint,text,bigint,bigint,text,text)";
  const queueCatalogSnapshot=()=>cloneSql(`SELECT jsonb_build_object(
    'definitionSha256',encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex'),
    'bodySha256',encode(sha256(convert_to(p.prosrc,'UTF8')),'hex'),
    'metadata',md5(jsonb_build_array(p.proowner,p.proacl,p.prosecdef,p.proconfig,p.provolatile,p.proparallel)::text))
    FROM pg_proc p WHERE p.oid=to_regprocedure('${queueCatalogSignature}')`);
  console.log("PR359_CBA_PAYMENT_RECEIPT_LOCK_REPAIR_PHASE catalog_snapshot_start");
  const originalQueueCatalog=JSON.parse(await queueCatalogSnapshot());
  const exactRepairSql=`
    DO $repair$
    DECLARE original text; corrected text;
      old_anchor constant text := 'pg_advisory_xact_lock(p_tenant_id, hashtext(trim(p_operation_key)))';
      new_anchor constant text := 'pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(pg_catalog.format(''powerhub:payment-sms:%s:%s'', p_tenant_id, trim(p_operation_key)), 0))';
    BEGIN
      SELECT pg_get_functiondef(to_regprocedure('${queueCatalogSignature}')) INTO STRICT original;
      IF md5(original) IS DISTINCT FROM '591abf82b6b1cda1eba4c2272601e718'
         OR length(original)-length(replace(original,old_anchor,'')) <> length(old_anchor)
      THEN RAISE EXCEPTION 'exact queue body or single repair anchor changed'; END IF;
      corrected:=replace(original,old_anchor,new_anchor);
      EXECUTE corrected;
      IF pg_get_functiondef(to_regprocedure('${queueCatalogSignature}')) IS DISTINCT FROM corrected
      THEN RAISE EXCEPTION 'queue definition differs beyond intended replacement'; END IF;
    END; $repair$;`;
  const repairedCatalogSql=`SELECT jsonb_build_object(
    'definitionSha256',encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex'),
    'bodySha256',encode(sha256(convert_to(p.prosrc,'UTF8')),'hex'),
    'metadata',md5(jsonb_build_array(p.proowner,p.proacl,p.prosecdef,p.proconfig,p.provolatile,p.proparallel)::text))
    FROM pg_proc p WHERE p.oid=to_regprocedure('${queueCatalogSignature}')`;
  console.log("PR359_CBA_PAYMENT_RECEIPT_LOCK_REPAIR_PHASE ddl_rollback_start");
  const ddlOnly=JSON.parse(await cloneSql(exactRepairSql+repairedCatalogSql,{rollback:true}));
  assert.equal(originalQueueCatalog.definitionSha256,"08c3aae09140f570361bd26979c8b214dbaaf551738ee7ac65601c36c625e43b");
  assert.equal(ddlOnly.definitionSha256,"e4b2f535bdc2190b883c2df17904b970bee0ae5a4a9972f7205e49d114c0afdf");
  assert.match(originalQueueCatalog.bodySha256,/^[0-9a-f]{64}$/);
  assert.match(ddlOnly.bodySha256,/^[0-9a-f]{64}$/);
  assert.notEqual(ddlOnly.bodySha256,originalQueueCatalog.bodySha256);
  assert.equal(ddlOnly.metadata,originalQueueCatalog.metadata);
  assert.deepEqual(JSON.parse(await queueCatalogSnapshot()),originalQueueCatalog,"DDL-only rollback restores exact queue catalog");
  console.log("PR359_CBA_PAYMENT_RECEIPT_LOCK_REPAIR_PHASE ddl_rollback_pass");
  console.log("PR359_CBA_PAYMENT_RECEIPT_LOCK_RAW_BODY_PINS",JSON.stringify({
    originalBodySha256:originalQueueCatalog.bodySha256,repairedBodySha256:ddlOnly.bodySha256,
    originalDefinitionSha256:originalQueueCatalog.definitionSha256,repairedDefinitionSha256:ddlOnly.definitionSha256,
    metadataUnchanged:true,rollbackRestored:true,queueCalls:0,hosted:false,releaseAuthorized:false,
  }));


  // Same ordinary cash form contract; no image or sender phone is required for cash.
  const amount=5;
  // The opt-in real browser invokes the same endpoint once; there is no
  // HTTP fallback or second submission if its outcome is uncertain.
  const submitted=browserSubmit?await browserSubmit({token,accountId,amount}):await positive(publicCall,"paymentDocumentation.publicSubmit",{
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
  const approved=await positive(ownerCall,"paymentDocumentation.approve",{siteId,requestId},true);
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
  // Diagnostic only: existing route uses best effort, so the financial approval
  // acceptance remains separate from receipt-queue acceptance. No IDs emitted.
  console.log("PR359_CBA_PAYMENT_RECEIPT_QUEUE_OBSERVATION",JSON.stringify({
    state:after.receiptQueueRows===1?"one_row":after.receiptQueueRows===0?"no_row":"unexpected_multiple",
    providerAttemptsUnchanged:after.providerAttempts===before.providerAttempts,
    sqlstateSource:"existing_sanitized_approval_warning_only",
    queueAcceptance:false,releaseAuthorized:false,
  }));
  // The independently observed restored body has the mixed bigint/integer
  // advisory overload that does not exist. Prove exactly one replacement in
  // the disposable clone's rollback transaction, with ordinary RPC checks.
  assert.equal(after.receiptQueueRows,0,"this witness requires the original unqueued synthetic receipt");
  console.log("PR359_CBA_PAYMENT_RECEIPT_LOCK_REPAIR_PHASE service_role_observer_start");
  const repairedReceipt=JSON.parse(await cloneSql(exactRepairSql+`
    SET LOCAL ROLE service_role;
    DO $observe$
    DECLARE actor bigint; first_message bigint; replay_message bigint;
      state text; reason text; outcome text; row_count integer; expected_count integer;
    BEGIN
      SELECT reviewed_by_user_id INTO STRICT actor FROM public.payment_documentation_requests
       WHERE id=${requestId} AND tenant_id=${tenantId} AND site_id=${siteId}
         AND invoice_id=${invoiceId} AND payment_id=${paymentId} AND status='approved';
      IF actor IS NULL THEN RAISE EXCEPTION 'ordinary approved receipt actor missing'; END IF;
      BEGIN
        SELECT q.notification_id INTO STRICT first_message
          FROM public.powerhub_queue_payment_sms(actor,${tenantId},${siteId},'payment_received',
            ${invoiceId},${paymentId},'payment_receipt:${paymentId}','CB-A synthetic payment receipt') q;
        SELECT q.notification_id INTO STRICT replay_message
          FROM public.powerhub_queue_payment_sms(actor,${tenantId},${siteId},'payment_received',
            ${invoiceId},${paymentId},'payment_receipt:${paymentId}','CB-A synthetic payment receipt') q;
        IF first_message IS NULL OR replay_message IS DISTINCT FROM first_message
        THEN RAISE EXCEPTION 'queue replay identity mismatch'; END IF;
        outcome:='one_pending_replayed'; state:='00000';
      EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS state=RETURNED_SQLSTATE,reason=MESSAGE_TEXT;
        outcome:=CASE
          WHEN state='P0001' AND reason='SMS_CHANNEL_DISABLED' THEN 'channel_disabled'
          WHEN state='P0001' AND reason='SMS_FEATURE_DISABLED' THEN 'feature_disabled'
          WHEN state='P0001' AND reason='MESSAGING_PERMISSION_REQUIRED' THEN 'permission_denied'
          WHEN state='55000' AND reason='CB_A_COMBINED_LANE_NOT_APPROVED' THEN 'lane_closed'
          ELSE 'unexpected_failure' END;
      END;
      SELECT count(*) INTO row_count FROM public.notification_messages
       WHERE tenant_id=${tenantId} AND invoice_id=${invoiceId} AND channel='sms'
         AND event_type='payment_received' AND operation_key='payment_receipt:${paymentId}'
         AND status='pending' AND provider_request_started_at IS NULL AND provider_message_id IS NULL;
      expected_count := CASE WHEN outcome='one_pending_replayed' THEN 1 ELSE 0 END;
      IF row_count IS DISTINCT FROM expected_count THEN RAISE EXCEPTION 'receipt queue outcome inconsistent'; END IF;
      PERFORM set_config('cba.receipt_lock_witness',jsonb_build_object(
        'outcome',outcome,'sqlstate',state,'pendingRows',row_count)::text,true);
    END; $observe$;
    RESET ROLE;
    SELECT jsonb_build_object(
      'observation',current_setting('cba.receipt_lock_witness')::jsonb,
      'definitionSha256',encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex'),
    'bodySha256',encode(sha256(convert_to(p.prosrc,'UTF8')),'hex'),
      'metadata',md5(jsonb_build_array(p.proowner,p.proacl,p.prosecdef,p.proconfig,p.provolatile,p.proparallel)::text))
    FROM pg_proc p WHERE p.oid=to_regprocedure('${queueCatalogSignature}')
  `,{rollback:true}));
  console.log("PR359_CBA_PAYMENT_RECEIPT_LOCK_REPAIR_PHASE service_role_observer_returned");
  assert.equal(repairedReceipt.definitionSha256,ddlOnly.definitionSha256,"same exact corrected definition in both rollback transactions");
  assert.equal(repairedReceipt.bodySha256,ddlOnly.bodySha256,"same exact corrected body in both rollback transactions");
  assert.notEqual(repairedReceipt.definitionSha256,originalQueueCatalog.definitionSha256);
  assert.equal(repairedReceipt.metadata,originalQueueCatalog.metadata,"queue function ownership and ACL unchanged");
  assert.deepEqual(JSON.parse(await queueCatalogSnapshot()),originalQueueCatalog,"rollback restores exact queue catalog");
  assert.equal(await cloneSql(`SELECT count(*) FROM public.notification_messages
     WHERE tenant_id=${tenantId} AND invoice_id=${invoiceId} AND channel='sms'
       AND event_type='payment_received' AND operation_key='payment_receipt:${paymentId}'`),"0","no committed receipt queue row");
  assert.equal(await cloneSql(`SELECT count(*) FROM public.notification_messages
    WHERE tenant_id=${tenantId} AND (provider_message_id IS NOT NULL OR provider_request_started_at IS NOT NULL
      OR status IN ('submitted','delivered','read'))`),String(before.providerAttempts),"provider attempt count unchanged after rollback");
  console.log("PR359_CBA_PAYMENT_RECEIPT_LOCK_REPAIR_ROLLBACK",JSON.stringify({
    ...repairedReceipt.observation,originalSha256:originalQueueCatalog.definitionSha256,
    repairedSha256:repairedReceipt.definitionSha256,metadataUnchanged:true,
    rollbackRestored:true,providerAttemptsUnchanged:true,releaseAuthorized:false,
  }));
  assert.notEqual(repairedReceipt.observation.outcome,"unexpected_failure","corrected RPC must succeed or reach a recognized ordinary admission denial");
  if(afterApproved) await afterApproved(token);
  console.log("PR359_CBA_ORDINARY_PUBLIC_PAYMENT_DOCUMENTATION_HTTP_PASS local_invoice=true cash_form=true pending_no_payment=true authorized_approval=true one_payment=true one_movement=true invoice_reconciled=true hosted=false provider_attempts_unchanged=true");
  return {invoiceLinkOpened:true,publicCashDocumentSubmitted:true,ownerApproved:true,pendingHadNoPayment:true,invoiceReconciled:true,providerAttemptsUnchanged:true,hosted:false,browserVerified:typeof browserSubmit==="function",releaseAuthorized:false};
}
