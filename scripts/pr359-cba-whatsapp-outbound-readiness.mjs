import {createHash} from "node:crypto";
import {readFileSync} from "node:fs";

// Only these exact sources received this review. Source drift means unverified,
// not "outbound now works". No credentials, deployment state or traffic is read.
const sources = {
 "server/notification-worker.ts":"1331a487869f79d0d64fe00dfa1e0baf990227e5f4f193743914127f3a5d7701",
 "server/messaging-connection.ts":"5edb39f9a2ef301ce8c6cf161f3fc2982eb581cfbe32a1d56cd5b07825f6051b",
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
  scope:"reviewed repository routes, worker and legacy producer migrations only",
  reviewedSourcesExact:exact,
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
