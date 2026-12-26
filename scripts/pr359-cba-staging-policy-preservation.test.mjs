import assert from "node:assert/strict";
import test from "node:test";
import {verifyStagingPolicyPreservation as verify} from "./pr359-cba-staging-policy-preservation.mjs";
const names=["chat_conversation_receive","chat_conversation_send","chat_support_receive_conversation",
 "chat_support_send_conversation","chat_user_notification_receive","powerhub_delta_revision_receive",
 "chat_storage_select_conversation_access"];
const snapshot=()=>({format:"powerhub-cba-managed-policy-preservation-v1",catalog_read_only:true,
 installation_authorized:false,policies:names.map((policy,i)=>({
  schema:i===6?"storage":"realtime",relation:i===6?"objects":"messages",policy,
  command:"r",permissive:true,rls_enabled:true,rls_forced:false,table_owner:"managed_owner",
  policy_sha256:"a".repeat(64),roles:["authenticated"],application_dependencies:["private.scope_check()","public.sample"]
 }))});
test("all seven known policies match, without granting installation",()=>{
 const a=snapshot(), b=snapshot();b.policies.reverse();b.policies[0].application_dependencies.reverse();
 assert.deepEqual(verify(a,b),{catalogOnly:true,comparedPolicies:7,changed:[],policyPreservationVerified:true,installationAuthorized:false});
});
test("rejects changed role, owner, predicate, or references",()=>{
 for(const [key,value] of [["roles",["anon"]],["table_owner","changed"],["policy_sha256","0".repeat(64)],["application_dependencies",["public.unrelated"]]]){
  const a=snapshot(), b=snapshot();b.policies[0][key]=value;
  assert.deepEqual(verify(a,b).changed,["realtime.messages.chat_conversation_receive"]);
 }
});
test("does not accept missing, unsecured, duplicated, or mode-mismatched evidence",()=>{
 for(const modify of [s=>s.policies.pop(),s=>s.policies[0].rls_enabled=false,s=>s.policies.push(s.policies[0]),s=>s.catalog_read_only=false]){
  const b=snapshot();modify(b);
  assert.throws(()=>verify(snapshot(),b),/(invalid|missing)/);
 }
});
