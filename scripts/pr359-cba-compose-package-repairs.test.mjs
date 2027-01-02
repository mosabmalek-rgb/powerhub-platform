import test from "node:test";
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {pathToFileURL} from "node:url";
import {resolve} from "node:path";
import {readFileSync} from "node:fs";
import {verifyRepairedPackageReceipt,paymentReceiptRepairDefinitionPins,maintenanceRepairDefinitionPins,staffResetBeginRepairDefinitionPins} from "./pr359-cba-verify-repaired-peer.mjs";
import {composePackageRepairs} from "./pr359-cba-compose-package-repairs.mjs";

const hash=bytes=>createHash("sha256").update(bytes).digest("hex");

test("refuses missing, mismatched or non-UTF-8 import without composing",()=>{
 const bytes=Buffer.from("unused");
 assert.throws(()=>composePackageRepairs(bytes),/checksum required/);
 assert.throws(()=>composePackageRepairs(bytes,"a".repeat(64)),/checksum mismatch/);
 const broken=Buffer.from([0xff]);
 assert.throws(()=>composePackageRepairs(broken,hash(broken)),/valid UTF-8/);
 assert.throws(()=>composePackageRepairs(bytes,hash(bytes)),/missing or duplicate verified repair targets/);
});

const inputPath=process.env.CBA_VERIFIED_IMPORT_TEST_FILE;
const expected=process.env.CBA_VERIFIED_IMPORT_TEST_SHA256;
test("exact archive composition repairs nineteen bodies and does not change other bytes", {skip: !inputPath},()=>{
 const input=readFileSync(inputPath);
 const result=composePackageRepairs(input,expected);
 assert.equal(result.changes.length,19);
 assert.ok(result.remainingFixtureOnlyRoutines>0);
 for(const flag of ["hostedInstallAuthorized","disposableRestoreVerified","releaseAuthorized"]) assert.equal(result[flag],false);
 assert.equal(result.draftSha256,hash(result.draftSql));
 const original=input.toString("utf8");
 let reversed=result.draftSql;
 for(const change of result.changes){
  const prefix="CREATE FUNCTION "+change.schema+"."+change.identity.split("(")[0]+"(";
  const find=(sql)=>[...sql.matchAll(/^CREATE FUNCTION [^\n]+\n[\s\S]*?\bAS (\$\w*\$)([\s\S]*?)\1;/gm)]
   .filter(m=>m[0].startsWith(prefix)&&hash(m[2])===(sql===original?change.before:change.after));
  const before=find(original),after=find(reversed);
  assert.equal(before.length,1);assert.equal(after.length,1);
  reversed=reversed.replace(after[0][0],()=>after[0][0].replace(after[0][2],()=>before[0][2]));
 }
 assert.deepEqual(Buffer.from(reversed),input);
 const provisioningOld=`insert into public.tenants(name,slug,status)
 values(p_tenant_name,p_slug,case when p_subscription_status='cancelled' then 'suspended' else 'active' end)`;
 const altered=Buffer.from(input.toString("utf8").replace(provisioningOld,provisioningOld+" /* unexpected */"));
 assert.throws(()=>composePackageRepairs(altered,hash(altered)),/target body drift/);
 const receiptSource=[...original.matchAll(/^CREATE FUNCTION [^\n]+\n[\s\S]*?\bAS (\$\w*\$)([\s\S]*?)\1;/gm)]
  .filter(m=>m[0].startsWith("CREATE FUNCTION public.powerhub_queue_payment_sms("));
 assert.equal(receiptSource.length,1);
 const receiptDrift=Buffer.from(original.replace(receiptSource[0][0],()=>receiptSource[0][0].replace("pg_advisory_xact_lock(p_tenant_id, hashtext(trim(p_operation_key)))","pg_advisory_xact_lock(p_tenant_id, hashtext(trim(p_operation_key))) /* drift */")));
 assert.throws(()=>composePackageRepairs(receiptDrift,hash(receiptDrift)),/target body drift/);
 const maintenanceSource=[...original.matchAll(/^CREATE FUNCTION [^\n]+\n[\s\S]*?\bAS (\$\w*\$)([\s\S]*?)\1;/gm)]
  .filter(m=>m[0].startsWith("CREATE FUNCTION public.powerhub_maintenance_transition_work_order("));
 assert.equal(maintenanceSource.length,1);
 const maintenanceDrift=Buffer.from(original.replace(maintenanceSource[0][0],()=>maintenanceSource[0][0].replace("and a.action='transition_operation'\n    for update;","and a.action='transition_operation'\n    for update; /* drift */")));
 assert.throws(()=>composePackageRepairs(maintenanceDrift,hash(maintenanceDrift)),/target body drift/);
 const resetSource=[...original.matchAll(/^CREATE FUNCTION [^\n]+\n[\s\S]*?\bAS (\$\w*\$)([\s\S]*?)\1;/gm)]
  .filter(m=>m[0].startsWith("CREATE FUNCTION public.powerhub_staff_reset_password_begin("));
 assert.equal(resetSource.length,1);
 const resetDrift=Buffer.from(original.replace(resetSource[0][0],()=>resetSource[0][0].replace("select auth_user_id into v_auth_user_id","select auth_user_id into v_auth_user_id /* drift */")));
 assert.throws(()=>composePackageRepairs(resetDrift,hash(resetDrift)),/target body drift/);
 const wrongOwner=Buffer.from(input.toString("utf8").replace(
  /(-- Name: powerhub_admin_complete_generator_owner_provisioning\([^\n]+; Type: FUNCTION; Schema: public; Owner: )postgres/,
  "$1untrusted_owner"));
 assert.throws(()=>composePackageRepairs(wrongOwner,hash(wrongOwner)),/target owner/);
});

test("unified receipt binds the exact repaired draft to archive and revision without returning an installer", {skip: !inputPath},()=>{
 const input=readFileSync(inputPath);
 const catalog=JSON.parse(readFileSync(new URL("./candidate-catalog.json",pathToFileURL(resolve(inputPath)))));
 const revision="a".repeat(40);
 const {draftSql,...source}=composePackageRepairs(input,expected);
 const roots=catalog.objects.filter(o=>o.kind==="function"&&(
  (o.schema==="public"&&["powerhub_save_tenant_tweetsms_account(bigint,bigint,text,text,text,text,integer,boolean)","powerhub_record_tenant_tweetsms_test(bigint,bigint,timestamp with time zone,boolean,integer,text)","powerhub_mark_sms_provider_request_started(bigint,bigint,integer)","powerhub_resolve_sms_needs_review(bigint,bigint,text,text)","powerhub_claim_sms_notification(bigint,bigint)",paymentReceiptRepairDefinitionPins.identity,maintenanceRepairDefinitionPins.identity,staffResetBeginRepairDefinitionPins.identity,"powerhub_finalize_expired_subscriber_purge(bigint)","powerhub_create_payment(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid)","powerhub_create_payment_with_discount(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid,numeric,text)","powerhub_refund_subscriber_security_deposit(bigint,bigint,bigint,bigint,numeric,text,bigint,text,text,uuid,boolean)","powerhub_mobile_create_field_reading(bigint,bigint,bigint,bigint,uuid,timestamp with time zone,numeric,text,text,text,text,boolean,boolean,text,double precision,double precision)","powerhub_enforce_single_reading_per_cycle()"].includes(o.id)) ||
  (o.schema==="private"&&["private.chat_create_inbox_notification_for_message()","private.chat_broadcast_message_event()","private.chat_broadcast_receipt_event()"].includes(o.id))||
  (o.schema==="public"&&o.id.startsWith("powerhub_admin_complete_generator_owner_provisioning(")&&[20,21].includes(o.id.split(",").length))
 ));
 const receipt={...source,revision,format:"powerhub-cba-package-repair-disposable-restore-v1",disposableRestoreVerified:true,
  catalogDefinitionDeltas:roots.map(o=>({identity:o.id,before:o.definition_sha256,after:o.id===paymentReceiptRepairDefinitionPins.identity?paymentReceiptRepairDefinitionPins.after:o.id===maintenanceRepairDefinitionPins.identity?maintenanceRepairDefinitionPins.after:o.id===staffResetBeginRepairDefinitionPins.identity?staffResetBeginRepairDefinitionPins.after:"a".repeat(64)})),
  otherCatalogUnchanged:true,physicalToastNamesNormalized:true,ddlParityWithExpectedRepair:true,providerPrerequisitesUnchanged:true,
  emptyTables:catalog.objects.filter(o=>o.kind==="relation"&&["r","p"].includes(o.relkind)&&!o.extension_name).length,
  hostedInstallAuthorized:false,releaseAuthorized:false};
 const result=verifyRepairedPackageReceipt(revision,input,catalog,receipt);
 assert.equal(result.repairedDraftSha256,hash(draftSql));
 assert.equal(result.archiveIsUnrepaired,true);
 assert.equal(result.repairCount,19);
 assert.equal(result.hostedInstallAuthorized,false);
 assert.equal("draftSql" in result,false);
 for(const changed of [
  {...receipt,revision:"b".repeat(40)},
  {...receipt,draftSha256:"a".repeat(64)},
  {...receipt,releaseAuthorized:true},
  {...receipt,catalogDefinitionDeltas:receipt.catalogDefinitionDeltas.slice(1)},
  {...receipt,catalogDefinitionDeltas:[{...receipt.catalogDefinitionDeltas[0],before:"f".repeat(64)},...receipt.catalogDefinitionDeltas.slice(1)]}
 ]) assert.throws(()=>verifyRepairedPackageReceipt(revision,input,catalog,changed));
});
