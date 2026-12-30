import {createHash} from "node:crypto";
import {readFileSync} from "node:fs";

// Only these exact sources received this review. Source drift means unverified,
// not "outbound now works". No credentials, deployment state or traffic is read.
const sources = {
 "server/launch-messaging-admission.ts":"92c523a352849bf8c707fef122be28016cf4d17ff9c49f882c52b750760b9baa",
 "server/_core/index.ts":"08d115141640473f5ec68bce3b4e7307af06fd75b1e10c516a1be9d2361ff972",
 "server/notification-worker.ts":"1b7d6a8699172b522c4e7276d8577aad2ab815825ff74f3cb0be50342eddc224",
 "server/messaging-connection.ts":"d7bc7ea3f721602af1e9eb7fe39154d950809a6bfaf5366509d641fbaf4c741e",
 "server/messaging-webhooks.ts":"25b50e817e11eecdba198b51614498660b6833f1123cdcb15e203d94f643555e",
 "server/powerhub.ts":"96fa1c72f23c38514ae455f02519cd4ba31201e8200eefc615e612a20914cda8",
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
