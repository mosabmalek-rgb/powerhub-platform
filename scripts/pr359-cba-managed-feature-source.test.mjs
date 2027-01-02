import {test} from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {managedFeatureSource} from "./pr359-cba-managed-feature-source.mjs";
const read=p=>readFileSync(new URL("../"+p,import.meta.url),"utf8");
test("extract only the seven latest private managed policies and exact ACL/bucket metadata",()=>{
 const {receipt,sql}=managedFeatureSource();assert.equal(receipt.policies.length,7);assert.equal(receipt.policies.filter(x=>x.table==="storage.objects").length,1);assert.equal(receipt.policies.filter(x=>x.command==="INSERT").length,2);
 const notification=receipt.policies.find(x=>x.name==="chat_user_notification_receive");
 assert.ok(notification.source.includes("20261101235000"));assert.match(sql,/chat_user_notification_receive[\s\S]+private=true[\s\S]+chat_inbox_notifications[\s\S]+private\.chat_rls_can_select_conversation/);
 assert.equal(receipt.bucket.public,false);assert.equal(receipt.bucket.size,10485760);assert.equal(receipt.authProfileTriggerRestored,false);assert.equal(receipt.legacyEventTriggerRestored,false);
 assert.equal(receipt.hostedInstallAuthorized,false);assert.equal(receipt.releaseAuthorized,false);
 assert.equal([...sql.matchAll(/^CREATE POLICY/igm)].length,7);
 assert.doesNotMatch(sql,/^DROP |^ALTER ROLE|^ALTER TABLE|^CREATE TRIGGER|^SELECT pg_notify/m);
});
test("source changes, missing files, and duplicate statement are rejected",()=>{
 for(const path of ["0007_powerhub_private_storage.sql","20261101235000_powerhub_chat_ai_runtime_security_reconciliation.sql","20261101223000_powerhub_chat_feature_entitlements.sql"]){
  assert.throws(()=>managedFeatureSource(p=>p.endsWith(path)?read(p)+"\n-- drift":read(p)),/source drift/);
  assert.throws(()=>managedFeatureSource(p=>p.endsWith(path)?read(p)+read(p):read(p)),/source drift/);
  assert.throws(()=>managedFeatureSource(p=>{if(p.endsWith(path))throw new Error("missing");return read(p);}),/missing/);
 }
});
test("exposes exact policy-only bytes for a distinct disposable API fixture without bucket or ACL statements",()=>{
 const {rlsAlternativeSql,rlsAlternativePolicySql,rlsAlternativeReceipt}=managedFeatureSource();
 assert.equal([...rlsAlternativePolicySql.matchAll(/^CREATE POLICY/igm)].length,11);
 assert.ok(rlsAlternativeSql.endsWith(rlsAlternativePolicySql));
 assert.doesNotMatch(rlsAlternativePolicySql,/^\s*(?:INSERT INTO|DELETE FROM|UPDATE|GRANT|REVOKE|ALTER|DROP|CREATE TRIGGER)\b/im);
 assert.equal(rlsAlternativeReceipt.historicalAclMatched,false);
 assert.equal(rlsAlternativeReceipt.semanticAcceptance,false);
 assert.equal(rlsAlternativeReceipt.hostedInstallAuthorized,false);
});
