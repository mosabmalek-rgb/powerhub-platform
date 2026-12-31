// Ordinary payment-documentation lifecycle on an existing disposable synthetic
// invoice. The caller supplies the mounted local tRPC and socket SQL fixture
// adapters; this helper never creates identities, grants features, or sends.
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

export async function provePaymentDocumentationHttp({
  tenantId, siteId, invoiceId, subscriberId, readingId, accountId, invoiceNo, ownerCall, publicCall, cloneSql, afterApproved,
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

  // Same ordinary cash form contract; no image or sender phone is required for cash.
  const amount=5;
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
  // Catalog-only diagnostic for the existing best-effort queue call. Never
  // re-invoke it after approval: the normal route logs its sanitized SQLSTATE.
  // Fingerprint the exact restored definition, not a historical migration.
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
  if(afterApproved) await afterApproved(token);
  console.log("PR359_CBA_ORDINARY_PUBLIC_PAYMENT_DOCUMENTATION_HTTP_PASS local_invoice=true cash_form=true pending_no_payment=true authorized_approval=true one_payment=true one_movement=true invoice_reconciled=true hosted=false provider_attempts_unchanged=true");
  return {invoiceLinkOpened:true,publicCashDocumentSubmitted:true,ownerApproved:true,pendingHadNoPayment:true,invoiceReconciled:true,providerAttemptsUnchanged:true,hosted:false,browserVerified:false,releaseAuthorized:false};
}
