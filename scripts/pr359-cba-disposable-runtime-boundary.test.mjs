import assert from "node:assert/strict";
import {test} from "node:test";
import {reportDisposableRuntimeBoundary} from "./pr359-cba-disposable-runtime-boundary.mjs";
const names=[
 "powerhub_cba_deposit_application_correction_approve","powerhub_cba_deposit_application_correction_preview",
 "powerhub_cba_deposit_application_correction_request","powerhub_cba_deposit_application_reversal_payload",
 "powerhub_cba_deposit_receipt_correction_approve","powerhub_cba_deposit_receipt_correction_request",
 "powerhub_cba_deposit_receipt_lot_balance","powerhub_cba_deposit_refund_recovery_approve",
 "powerhub_cba_deposit_refund_recovery_request","powerhub_cba_deposit_unused_receipt_source",
 "powerhub_cba_reserve_offline_reading_device","powerhub_guard_unified_automation_insert_cba",
];
const fixture=()=>{
 const dump=names.map(name=>`-- Name: ${name}(); Type: FUNCTION; Schema: public; Owner: postgres
IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;`).join("\n")+
  `\n-- Name: notification_messages powerhub_guard_unified_automation_insert_cba; Type: TRIGGER; Schema: public; Owner: postgres
CREATE TRIGGER powerhub_guard_unified_automation_insert_cba BEFORE INSERT OR UPDATE OF event_type ON public.notification_messages FOR EACH ROW EXECUTE FUNCTION public.powerhub_guard_unified_automation_insert_cba();
`;
 const restriction='["test","development"] env.VERCEL||env.VERCEL_ENV env.POWERHUB_CLOUDFLARE_PAGES!==undefined||env.CF_PAGES!==undefined||env.POWERHUB_CLEAN_LAUNCH_PHASE!==undefined url.protocol==="http:" ["127.0.0.1","[::1]","localhost"]';
 return [dump,"POWERHUB_CBA_LOCAL_DEPOSIT_CORRECTIONS "+restriction,"POWERHUB_CBA_LOCAL_OFFLINE_READINGS "+restriction];
};
test("enumerates candidate-only runtime boundaries without release authority",()=>{
 const report=reportDisposableRuntimeBoundary(...fixture());
 assert.equal(report.databaseRoutines.length,12);
 assert.equal(report.databaseRoutines.filter(r=>r.family==="depositCorrections").length,10);
 assert.equal(report.triggerAttachments.length,1);
 assert.equal(report.releaseAuthorized,false);
 assert.equal(report.guardRemovalAuthorized,false);
});
test("rejects incomplete, changed and duplicate runtime guards",()=>{
 for(const mutate of [
  a=>a[0]=a[0].replace("CBA_DISPOSABLE_ONLY","different"),
  a=>a[0]=a[0].replace("pr359_runtime_integration_test","different"),
  a=>a[0]=a[0].replace("EXECUTE FUNCTION public.powerhub_guard_unified_automation_insert_cba()","EXECUTE FUNCTION public.different()"),
  a=>a[0]+="\n"+a[0],
  a=>a[1]=a[1].replace("env.VERCEL||",""),
  a=>a[1]=a[1].replace("env.POWERHUB_CLOUDFLARE_PAGES!==undefined",""),
  a=>a[2]=a[2].replace("env.POWERHUB_CLEAN_LAUNCH_PHASE!==undefined",""),
  a=>a[2]=a[2].replace('url.protocol==="http:"',"different"),
 ]){
  const args=fixture();mutate(args);assert.throws(()=>reportDisposableRuntimeBoundary(...args));
 }
});
