import assert from "node:assert/strict";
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
 assert.equal(seed.policies.length,100);
 const policyKeys=new Set();
 const institutionalExpected=[...featureKeys].filter(k=>!["powerhub_ai_assistant","support_chat"].includes(k));
 const allowed=new Map([...packageCodes].map(p=>[p,featureKeys]));allowed.set("institutional",new Set(institutionalExpected));
 for(const p of seed.policies){assert.ok(allowed.get(p.package_code)?.has(p.feature_key),"unknown or unexpected policy");const k=p.package_code+"|"+p.feature_key;assert.ok(!policyKeys.has(k),"duplicate package policy");policyKeys.add(k);}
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
