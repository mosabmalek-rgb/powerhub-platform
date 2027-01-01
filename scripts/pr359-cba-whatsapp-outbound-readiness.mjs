import {createHash} from "node:crypto";
import {readFileSync} from "node:fs";

// Only these exact sources received this review. Source drift means unverified,
// not "outbound now works". No credentials, deployment state or traffic is read.
const sources = {
 "server/launch-messaging-admission.ts":"92c523a352849bf8c707fef122be28016cf4d17ff9c49f882c52b750760b9baa",
 "server/_core/index.ts":"fbad69b418effec503b2b953b712ccd738d02c5a8fd4bb6e1ec2ce2341beceed",
 "server/notification-worker.ts":"fad76fca6fdbf5604f8f0ec8448d8f64d839f4778bc77b975c15640926bbe0bc",
 "server/invoice-due-supabase-reader.ts":"9f8b2213c4a1064d282d2b5f5e7874ceef7ec8966fb96a850c8f490e8b2e9bb2",
 "server/invoice-due-query.ts":"fa79846034039b8fbb03f2b281a3fe14db8f115b6d6759c88b9f45a4a469a6fb",
 "server/powerhub-unified-messaging.ts":"cc2745a8bfe98fe680114945901e63c88136faf87c494785b956b7e021c19a02",
 "server/messaging-connection.ts":"7ecdd1a5d181f4e950f2fb52b29d493acbd9ecd91e7028caadda3680e43624d6",
 "server/messaging-webhooks.ts":"f23f3d6ef093573cd5921db62d67477d8618b9f5d61ef2be15dc3e6d6b4f5f73",
 "server/powerhub.ts":"c35769f6d9697b554fcc1656e8e8f0971b3fe0c24f62abb651adcf5c2c6c6677",
};
const legacyQueueSources = {
 "supabase/migrations/20260926190000_powerhub_bigint_invoice_allocator.sql":"56cfbee868d16af128a9a4c92c1cf26274bc758d9e0e3bd00ce5c08a3539dcbe",
 "supabase/migrations/20261020123000_powerhub_unify_invoice_issued_automation.sql":"e50ffeee3748a749a51533b7458811fa1d5b09c6faf9b2cdb4729f0fd0b5ad32",
 "supabase/migrations/20261025101753_powerhub_missing_schema_and_rpc_reconciliation.sql":"24bc0f88c33120b58adf936b4313749bd175f82a53d458ac15cb890ff3ed2284",
};
const read = path => readFileSync(new URL("../"+path,import.meta.url));
const sourceMatches = (pins,load) => Object.entries(pins).every(([file,pin])=>{
  try { return createHash("sha256").update(load(file)).digest("hex")===pin; }
  catch { return false; }
 });
export function reviewWhatsAppOutboundReadiness(load=read) {
 const exact = sourceMatches(sources,load);
 const legacyExact = sourceMatches(legacyQueueSources,load);
 return {
  status:exact?"REVIEWED_DISPATCH_SMS_ONLY":"SOURCE_CHANGED_REVIEW_REQUIRED",
  scope:"reviewed repository routes, worker, launch admission and legacy producer migrations only",
  reviewedSourcesExact:exact,
  // Existing handlers are implemented; selected launch target ingress stays
  // blocked. This field is not evidence that a hosted callback is active.
  connectionCheckAndStatusCallbackImplemented:exact?true:null,
  automaticDispatchChannels:exact?["sms"]:null,
  whatsappPaymentReceiptRouteAvailable:exact?false:null,
  legacyProducerSourcesExact:legacyExact,
  legacyQueueHandoff:{
   status:legacyExact?"LEGACY_WHATSAPP_QUEUE_REQUIRES_RECONCILIATION":"LEGACY_PRODUCER_SOURCE_REVIEW_REQUIRED",
   mobileInvoiceCanFallBackToOrdinaryPhone:legacyExact?true:null,
   tariffAlertCanQueueWithoutActiveChannel:legacyExact?true:null,
   historicalQueueReplayAuthorized:false,
   hostedProducerDrainVerified:false,
  },
  outboundWhatsAppVerified:false,
  hostedProviderCustodyVerified:false,
  releaseAuthorized:false,
 };
}
