import test from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {verifyReferenceSeedContract,verifyApprovedSeedContent,approvedSeedContentDigests,verifyLocalSeedEngineering} from "./pr359-cba-reference-seed-contract.mjs";
test("rejects missing or unsafe candidate seed data",()=>{for(const v of [null,{}, {format:"powerhub-cba-reference-seed-v1",catalog:{setting_key:"subscription_package_catalog",is_enabled:false}}])assert.throws(()=>verifyReferenceSeedContract(v));});

function fixture(){
 const packages=["advanced","basic","business","professional","vip"];
 const features=["powerhub_ai_assistant","support_chat","field_users","platform_users","branch_management","subscriber_management","sms",...Array.from({length:10},(_,i)=>"feature"+i)];
 const policies=[...packages,"institutional"].flatMap(package_code=>features.filter(f=>package_code!=="institutional"||!["powerhub_ai_assistant","support_chat"].includes(f)).map(feature_key=>{
  const seats=["field_users","platform_users"].includes(feature_key);
  const quota=seats||["branch_management","subscriber_management","sms"].includes(feature_key);
  return {package_code,feature_key,
   policy:["powerhub_ai_assistant","support_chat","sms"].includes(feature_key)?"addon":"included",
   source:feature_key==="sms"?"manual":"catalog",limit_mode:quota?"fixed":"unlimited",
   default_limit:seats?1:feature_key==="sms"?0:null};
 }));
 return {format:"powerhub-cba-reference-seed-v1",catalog:{setting_key:"subscription_package_catalog",is_enabled:true,value:{currency:"ILS",version:2,packages:packages.map(code=>({code,active:true,price:1,branches:1,fieldUsers:1,platformUsers:1,includedSubscribers:1}))}},
 features:features.map(feature_key=>({feature_key,is_active:true,feature_type:["field_users","platform_users","branch_management","subscriber_management","sms"].includes(feature_key)?"quota":"capability"})),policies,aiDefaults:{id:true,enabled:false,handoff_on_unknown:true},supportCapability:[{capability:"manageSupportChat",is_allowed:true,platform_role:"platform_support"}],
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

test("rejects seed drift even when every package-feature pair is still present",()=>{
 const policy=(s,feature,pack="basic")=>s.policies.find(p=>p.package_code===pack&&p.feature_key===feature);
 for(const [mutate,message] of [
  [s=>policy(s,"field_users").default_limit=2,/seat limit differs/],
  [s=>policy(s,"platform_users","institutional").limit_mode="unlimited",/fixed seat policy/],
  [s=>policy(s,"subscriber_management").default_limit=1,/catalog-backed quota/],
  [s=>policy(s,"sms").default_limit=20,/prepaid SMS default/],
  [s=>policy(s,"support_chat").policy="included",/opt-in capability/],
  [s=>s.features.find(f=>f.feature_key==="branch_management").is_active=false,/inactive seed feature/],
 ]){
  const s=fixture();mutate(s);
  assert.equal(s.policies.length,100);
  assert.throws(()=>verifyReferenceSeedContract(s),message);
 }
});


test("pins both published payloads to the reviewed bytes, not just their row counts",()=>{
 const source={
  "reference-seed-projection.sql":new URL("./pr359-cba-reference-seed-payload.sql",import.meta.url),
  "knowledge-seed-candidate.sql":new URL("../docs/security/pr359-cb-a-knowledge-seed-candidate-20261209.sql",import.meta.url),
 };
 const decision=readFileSync(new URL("../docs/security/pr359-cba-owner-baseline-direction-20261219.md",import.meta.url),"utf8");
 const read=name=>readFileSync(source[name]);
 assert.deepEqual(verifyApprovedSeedContent(read),{exactOwnerReviewedContent:true,operationalInstallAuthorized:false});
 for(const [name,hash] of Object.entries(approvedSeedContentDigests)){
  assert.ok(decision.includes(hash),name);
  assert.throws(()=>verifyApprovedSeedContent(candidate=>candidate===name?undefined:read(candidate)),/missing seed content/);
  assert.throws(()=>verifyApprovedSeedContent(candidate=>candidate===name?Buffer.concat([read(candidate),Buffer.from("\n-- harmless same-row edit\n")]):read(candidate)),/differs from the owner-reviewed content/);
 }
});

test("binds owner content and exact committed local relation counts without approving hosted seed",()=>{
 const source={
  "reference-seed-projection.sql":readFileSync(new URL("./pr359-cba-reference-seed-payload.sql",import.meta.url)),
  "knowledge-seed-candidate.sql":readFileSync(new URL("../docs/security/pr359-cb-a-knowledge-seed-candidate-20261209.sql",import.meta.url)),
  "reference-seed-candidate.json":Buffer.from(JSON.stringify(fixture())),
 };
 const counts={
  "public.feature_catalog":17,"private.chat_ai_settings":1,"public.chat_support_tags":6,"public.platform_settings":3,
  "public.platform_sms_plans":4,"public.chat_support_settings":1,"public.chat_support_categories":8,
  "public.package_feature_policies":100,"public.chat_support_sla_policies":4,"public.chat_support_quick_replies":5,
  "private.platform_capability_policies":1
 };
 source["reference-seed-committed-counts.json"]=Buffer.from(JSON.stringify(counts));
 const decision=readFileSync(new URL("../docs/security/pr359-cba-owner-baseline-direction-20261219.md",import.meta.url));
 const read=name=>source[name];
 const manifest=new Map([["local_identity_knowledge_bootstrap_passed","true"]]);
 const acceptance={
  approvedSeedContent:{exactOwnerReviewedContent:true,operationalInstallAuthorized:false},
  referenceSeed:{localRestorePassed:true,rows:150,relations:11,contract:verifyReferenceSeedContract(fixture()),releaseSeedAccepted:false},
  knowledgeSeed:{localBootstrapPassed:true,articles:27,realAuthorApproved:false,identityTransferApproved:false}
 };
 const result=verifyLocalSeedEngineering(acceptance,read,manifest,decision);
 assert.equal(result.status,"OWNER_APPROVED_CONTENT_LOCAL_BOOTSTRAP_ACCEPTED");
 assert.equal(result.hostedSeedAccepted,false);
 assert.equal(result.realAuthorApproved,false);
 assert.throws(()=>verifyLocalSeedEngineering(acceptance,read,new Map(),decision));
 assert.throws(()=>verifyLocalSeedEngineering(acceptance,read,manifest,Buffer.concat([decision,Buffer.from("\n")])));
 const wrongCounts={...counts,"public.feature_catalog":16,"public.chat_support_tags":7};
 assert.throws(()=>verifyLocalSeedEngineering(acceptance,n=>n==="reference-seed-committed-counts.json"?Buffer.from(JSON.stringify(wrongCounts)):read(n),manifest,decision),/relation counts/);
 const promoted=structuredClone(acceptance);promoted.knowledgeSeed.realAuthorApproved=true;
 assert.throws(()=>verifyLocalSeedEngineering(promoted,read,manifest,decision));
});
