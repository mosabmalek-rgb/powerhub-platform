import assert from "node:assert/strict";
import {createHash} from "node:crypto";

// Exact content from the 2026-12-19 owner baseline decision. This does
// not authorize applying the artifacts, choosing an author or deployment.
export const approvedSeedContentDigests=Object.freeze({
 "reference-seed-projection.sql":"d3734e8afca2c352fc92da51c5c254cbe1dc4caa381833f96c231828b9926fe3",
 "knowledge-seed-candidate.sql":"050627a7c378af0c8938a1e9ae86c4df2ebe90fe32fc4e7c76ba85c05ede52af",
});
export function verifyApprovedSeedContent(read){
 for(const [name,expected] of Object.entries(approvedSeedContentDigests)){
  const bytes=read(name);
  assert.ok(Buffer.isBuffer(bytes),"missing seed content: "+name);
  assert.equal(createHash("sha256").update(bytes).digest("hex"),expected,"seed differs from the owner-reviewed content: "+name);
 }
 return {exactOwnerReviewedContent:true,operationalInstallAuthorized:false};
}
// Validate identity, referential completeness and fail-safe defaults in the exact
// committed candidate projection. This is not commercial-price or release approval.
export function verifyReferenceSeedContract(seed){
 assert.equal(seed.format,"powerhub-cba-reference-seed-v1");
 const unique=(rows,key,count)=>{assert.ok(Array.isArray(rows));assert.equal(rows.length,count,key);const keys=rows.map(r=>r[key]);assert.ok(keys.every(k=>typeof k==="string"&&k.length));assert.equal(new Set(keys).size,count,key+" duplicates");return new Set(keys);};
 assert.equal(seed.catalog.setting_key,"subscription_package_catalog");assert.equal(seed.catalog.is_enabled,true);
 const pkg=seed.catalog.value;
 assert.equal(pkg.currency,"ILS");assert.equal(pkg.version,2);
 const packageCodes=unique(pkg.packages,"code",5);
 assert.deepEqual([...packageCodes].sort(),["advanced","basic","business","professional","vip"]);
 for(const row of pkg.packages){assert.equal(row.active,true);for(const k of ["price","branches","fieldUsers","platformUsers","includedSubscribers"])assert.ok(Number.isSafeInteger(row[k])&&row[k]>0,k);}
 const featureKeys=unique(seed.features,"feature_key",17);
 const catalogPackages=new Map(pkg.packages.map(row=>[row.code,row]));
 const seatFields=new Map([["field_users","fieldUsers"],["platform_users","platformUsers"]]);
 const catalogFallbackQuotas=new Set(["branch_management","subscriber_management"]);
 const quotaKeys=new Set([...seatFields.keys(),...catalogFallbackQuotas,"sms"]);
 for(const k of quotaKeys)assert.ok(featureKeys.has(k),"missing operational quota: "+k);
 for(const feature of seed.features){
  assert.equal(feature.is_active,true,"inactive seed feature: "+feature.feature_key);
  assert.equal(feature.feature_type==="quota",quotaKeys.has(feature.feature_key),"wrong quota type: "+feature.feature_key);
 }
 assert.equal(seed.policies.length,100);
 const policyKeys=new Set();
 const institutionalExpected=[...featureKeys].filter(k=>!["powerhub_ai_assistant","support_chat"].includes(k));
 const allowed=new Map([...packageCodes].map(p=>[p,featureKeys]));allowed.set("institutional",new Set(institutionalExpected));
 for(const p of seed.policies){
  assert.ok(allowed.get(p.package_code)?.has(p.feature_key),"unknown or unexpected policy");
  const k=p.package_code+"|"+p.feature_key;
  assert.ok(!policyKeys.has(k),"duplicate package policy");policyKeys.add(k);
  const seatField=seatFields.get(p.feature_key), listed=catalogPackages.get(p.package_code);
  assert.ok(["included","not_included","addon"].includes(p.policy),"unknown policy: "+k);
  if(p.feature_key==="sms"){
   assert.deepEqual([p.policy,p.source,p.limit_mode,p.default_limit],["addon","manual","fixed",0],"prepaid SMS default: "+k);
  }else{
   assert.equal(p.source,"catalog","unexpected policy source: "+k);
   if(seatField){
    assert.deepEqual([p.policy,p.limit_mode],["included","fixed"],"fixed seat policy: "+k);
    assert.ok(Number.isSafeInteger(p.default_limit)&&p.default_limit>0,"invalid seat limit: "+k);
    if(listed)assert.equal(p.default_limit,listed[seatField],"seat limit differs from published package: "+k);
   }else if(catalogFallbackQuotas.has(p.feature_key)){
    // The runtime resolver takes these limits from branches/includedSubscribers.
    assert.deepEqual([p.policy,p.limit_mode,p.default_limit],["included","fixed",null],"catalog-backed quota: "+k);
   }else{
    assert.deepEqual([p.limit_mode,p.default_limit],["unlimited",null],"non-quota has a numeric limit: "+k);
    if(["support_chat","powerhub_ai_assistant"].includes(p.feature_key))
     assert.equal(p.policy,"addon","opt-in capability included by default: "+k);
   }
  }
 }
 for(const [p,features] of allowed)for(const f of features)assert.ok(policyKeys.has(p+"|"+f),"missing package policy "+p+"|"+f);
 assert.equal(seed.aiDefaults.id,true);assert.equal(seed.aiDefaults.enabled,false);assert.equal(seed.aiDefaults.handoff_on_unknown,true);
 assert.deepEqual(seed.supportCapability,[{capability:"manageSupportChat",is_allowed:true,platform_role:"platform_support"}]);
 const sms=unique(seed.smsPlans,"code",4);
 for(const row of seed.smsPlans){assert.ok(Number.isSafeInteger(row.included_messages)&&row.included_messages>0);assert.equal(row.is_active,true);}
 unique(seed.supportSla,"priority",4);unique(seed.supportTags,"code",6);
 const cats=unique(seed.supportCategories,"code",8);unique(seed.supportQuickReplies,"shortcut",5);
 for(const reply of seed.supportQuickReplies)assert.ok(cats.has(reply.category_code),"orphan support reply");
 const globalKeys=unique(seed.globalSettings,"setting_key",2);
 assert.deepEqual([...globalKeys].sort(),["payment_documentation","public_plan_visibility"]);
 assert.deepEqual(seed.globalSettings.find(r=>r.setting_key==="payment_documentation").value,{feature:"payment_documentation",defaultPolicy:"addon"});
 assert.deepEqual(seed.globalSettings.find(r=>r.setting_key==="public_plan_visibility").value,{showPlans:true});
 assert.equal(seed.supportSettings.length,1);assert.equal(seed.supportSettings[0].id,true);
 return {commercialPackages:packageCodes.size,features:featureKeys.size,policies:policyKeys.size,institutionalCompatibilityPolicies:institutionalExpected.length,smsPlans:sms.size,supportCategories:cats.size,aiDisabled:true,policyCoverageComplete:true,duplicateKeys:0,releaseSeedAccepted:false};
}

// Independently bind the same-revision local bootstrap to the exact owner's
// reference-content decision. This does not approve a launch author, seed a
// hosted database or remove the remaining operational gate.
export function verifyLocalSeedEngineering(acceptance,read,manifest,decision){
 assert.ok(Buffer.isBuffer(decision));
 const ownerDecisionBlob=createHash("sha1").update("blob "+decision.length+"\0").update(decision).digest("hex");
 assert.equal(ownerDecisionBlob,"c939cce096d5a7e319642ead8db07356c1d8c475","owner seed decision drift");
 assert.equal(manifest.get("local_identity_knowledge_bootstrap_passed"),"true");
 const expectedCounts={
  "public.feature_catalog":17,"private.chat_ai_settings":1,"public.chat_support_tags":6,
  "public.platform_settings":3,"public.platform_sms_plans":4,"public.chat_support_settings":1,
  "public.chat_support_categories":8,"public.package_feature_policies":100,"public.chat_support_sla_policies":4,
  "public.chat_support_quick_replies":5,"private.platform_capability_policies":1
 };
 assert.deepEqual(JSON.parse(read("reference-seed-committed-counts.json")),expectedCounts,"reference relation counts differ");
 const contract=verifyReferenceSeedContract(JSON.parse(read("reference-seed-candidate.json")));
 assert.deepEqual(acceptance.approvedSeedContent,verifyApprovedSeedContent(read));
 assert.deepEqual(acceptance.referenceSeed,{localRestorePassed:true,rows:150,relations:11,contract,releaseSeedAccepted:false});
 assert.deepEqual(acceptance.knowledgeSeed,{localBootstrapPassed:true,articles:27,realAuthorApproved:false,identityTransferApproved:false});
 return {status:"OWNER_APPROVED_CONTENT_LOCAL_BOOTSTRAP_ACCEPTED",ownerDecisionBlob,referenceRows:150,
  knowledgeArticles:27,syntheticAuthorOnly:true,hostedSeedAccepted:false,realAuthorApproved:false,identityTransferApproved:false};
}
