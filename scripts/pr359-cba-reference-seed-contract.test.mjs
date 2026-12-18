import test from "node:test";
import assert from "node:assert/strict";
import {verifyReferenceSeedContract} from "./pr359-cba-reference-seed-contract.mjs";
test("rejects missing or unsafe candidate seed data",()=>{for(const v of [null,{}, {format:"powerhub-cba-reference-seed-v1",catalog:{setting_key:"subscription_package_catalog",is_enabled:false}}])assert.throws(()=>verifyReferenceSeedContract(v));});

function fixture(){
 const packages=["advanced","basic","business","professional","vip"];
 const features=["powerhub_ai_assistant","support_chat",...Array.from({length:15},(_,i)=>"feature"+i)];
 const policies=[...packages,"institutional"].flatMap(package_code=>features.filter(f=>package_code!=="institutional"||!["powerhub_ai_assistant","support_chat"].includes(f)).map(feature_key=>({package_code,feature_key})));
 return {format:"powerhub-cba-reference-seed-v1",catalog:{setting_key:"subscription_package_catalog",is_enabled:true,value:{currency:"ILS",version:2,packages:packages.map(code=>({code,active:true,price:1,branches:1,fieldUsers:1,platformUsers:1,includedSubscribers:1}))}},
 features:features.map(feature_key=>({feature_key})),policies,aiDefaults:{id:true,enabled:false,handoff_on_unknown:true},supportCapability:[{capability:"manageSupportChat",is_allowed:true,platform_role:"platform_support"}],
 smsPlans:Array.from({length:4},(_,i)=>({code:"sms"+i,included_messages:i+1,is_active:true})),supportSla:Array.from({length:4},(_,i)=>({priority:"p"+i})),supportTags:Array.from({length:6},(_,i)=>({code:"t"+i})),
 supportCategories:Array.from({length:8},(_,i)=>({code:"c"+i})),supportQuickReplies:Array.from({length:5},(_,i)=>({shortcut:"s"+i,category_code:"c"+i})),
 globalSettings:[{setting_key:"payment_documentation",value:{feature:"payment_documentation",defaultPolicy:"addon"}},{setting_key:"public_plan_visibility",value:{showPlans:true}}],supportSettings:[{id:true}]};
}
test("accepts complete candidate coverage but does not approve release",()=>assert.deepEqual(verifyReferenceSeedContract(fixture()),{commercialPackages:5,features:17,policies:100,institutionalCompatibilityPolicies:15,smsPlans:4,supportCategories:8,aiDisabled:true,policyCoverageComplete:true,duplicateKeys:0,releaseSeedAccepted:false}));
test("fails closed on duplicate or missing policy, orphan reply, active AI and broadened support role",()=>{
 for(const mutate of [s=>s.policies[0]={...s.policies[1]},s=>s.policies.pop(),s=>s.supportQuickReplies[0].category_code="missing",s=>s.aiDefaults.enabled=true,s=>s.supportCapability[0].platform_role="platform_admin",s=>s.catalog.value.packages[0].price=0]){
  const s=fixture();mutate(s);assert.throws(()=>verifyReferenceSeedContract(s));
 }
});
