// Exact historical managed-feature statements only; never connects to a DB.
// The explicit emit mode is for the guarded disposable rollback fixture.
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {readFileSync} from "node:fs";
import {pathToFileURL} from "node:url";
const hash=v=>createHash("sha256").update(v).digest("hex");
const paths={
 bucket:"supabase/migrations/0007_powerhub_private_storage.sql",
 limits:"supabase/migrations/20261106154120_powerhub_private_storage_bucket_limits.sql",
 acl:"supabase/migrations/20260914150500_chat_storage_grants_hardening_v1.sql",
 chat:"supabase/migrations/20261101223000_powerhub_chat_feature_entitlements.sql",
 notification:"supabase/migrations/20261101235000_powerhub_chat_ai_runtime_security_reconciliation.sql",
 delta:"supabase/migrations/20261101084130_powerhub_adaptive_delta_realtime.sql",
};
const pins={
 bucket:"29e57003713a8c52158b60ee5d0dae58bcb2afde567718b00ecb33eb956b9d41",
 limits:"acd7ea643218367742b3206ba26f1e7c83597af9651037d66bd03a1167271d1c",
 acl:"c21e0c6530b66ccbe0f7f33781ae83c94f30705e309753a0c134d0ac0697b018",
 chat:"0cad0d0c4a4742056fdffaea8ce1f2665631a60125c524a49994647a802ef13e",
 notification:"19bc5610f6064140c9d2c74fdc86b59333c8c86a488213ca23a5b0374fe1eb04",
 delta:"a56b192be4c4121bf0c8e997ea99b6e2fb025a9c672098f3ff753995016beed7",
};
const policies=[
 ["chat","storage.objects","chat_storage_select_conversation_access","SELECT","2b71ba457e1f588108134e11b2096f2bf95584f217e356d136a10a175d2aa6c3"],
 ["chat","realtime.messages","chat_conversation_receive","SELECT","c4c3a8469f15f41437a83775b34b664406500534b0c36087d34274914d2a65f5"],
 ["chat","realtime.messages","chat_conversation_send","INSERT","04717a74ad791c2c9310e6b7a51c2c741e210e9f9dfc100fca43d24f6824f8cd"],
 ["chat","realtime.messages","chat_support_receive_conversation","SELECT","e488569edfa85d66090c527d4474f5ea4aa99cd71275515687029ed29ae63b8a"],
 ["chat","realtime.messages","chat_support_send_conversation","INSERT","40868d3f08b8c8579701732de3405584be0072d12a5e5ad1bfa789378b3a559b"],
 ["notification","realtime.messages","chat_user_notification_receive","SELECT","4f1fc615c2c5c0ccff7873c0af4b578ebdff38182f77b1479b1766ee397c043a"],
 ["delta","realtime.messages","powerhub_delta_revision_receive","SELECT","2c5cddccb95ff5bf1dbd48314fa4a9638d753c84663d511c6db83338a6ced227"],
];
const read=p=>readFileSync(new URL("../"+p,import.meta.url),"utf8");
function exact(source,pattern,digest){
 const matches=[...source.matchAll(pattern)];assert.equal(matches.length,1,"source statement count drift");
 assert.equal(hash(matches[0][0]),digest,"source statement hash drift");return matches[0][0];
}
export function managedFeatureSource(load=read){
 const sources={};
 for(const [key,path] of Object.entries(paths)){const raw=load(path);assert.equal(hash(raw),pins[key],"managed feature source drift: "+path);sources[key]=raw;}
 const entries=policies.map(([source,table,name,command,sha256])=>{
  const sql=exact(sources[source],new RegExp("^CREATE POLICY\\s+"+name+"\\s+ON\\s+"+table.replace(".","\\.")+"[\\s\\S]*?;","gim"),sha256);
  assert.ok(new RegExp("FOR\\s+"+command+"\\s+TO\\s+authenticated\\b","i").test(sql));
  return {source:paths[source],table,name,command,sha256,sql};
 });
 const bucket=exact(sources.bucket,/^insert into storage\.buckets[\s\S]*?;/gm,"dc3f4caa53c820e9a2198cb3ebc60a32e61de06695e49ee0fb6a65b0a14ce96a");
 const revoke=exact(sources.acl,/^revoke all privileges on table storage\.objects from anon, authenticated;/gim,"314e51347b07506c46e22a50f65877a948bed3a98d66d8e5f3a61d7b3aa78744");
 const grant=exact(sources.acl,/^grant select on table storage\.objects to authenticated;/gim,"04f78c106e316793ebc1c9a6f8f3f0391c4eece5750de4e5855f597bfea90763");
 // Separate proposed restrictive-policy experiment. This intentionally does
 // NOT run the historical ACL statements or certify equivalent raw ACLs.
 // The provider owner remains unchanged and a reviewed policy alternative
 // would require separate acceptance before any hosted operation.
 const denyPolicies=[
  "CREATE POLICY cba_storage_anon_select_deny ON storage.objects AS RESTRICTIVE FOR SELECT TO anon USING (false);",
  "CREATE POLICY cba_storage_browser_insert_deny ON storage.objects AS RESTRICTIVE FOR INSERT TO anon, authenticated WITH CHECK (false);",
  "CREATE POLICY cba_storage_browser_update_deny ON storage.objects AS RESTRICTIVE FOR UPDATE TO anon, authenticated USING (false) WITH CHECK (false);",
  "CREATE POLICY cba_storage_browser_delete_deny ON storage.objects AS RESTRICTIVE FOR DELETE TO anon, authenticated USING (false);",
 ];
 return {receipt:{format:"powerhub-cba-managed-feature-source-v1",sources:Object.entries(paths).map(([k,path])=>({path,sha256:pins[k]})),policies:entries.map(({sql,...x})=>x),bucket:{name:"powerhub-private",public:false,size:10485760,mimes:["image/jpeg","image/png","image/webp","application/pdf"],sourceSha256:hash(bucket)},storageAclStatements:[hash(revoke),hash(grant)],authProfileTriggerRestored:false,legacyEventTriggerRestored:false,hostedInstallAuthorized:false,releaseAuthorized:false},sql:[revoke,grant,bucket,...entries.map(x=>x.sql)].join("\n")+"\n",rlsAlternativeSql:[bucket,...entries.map(x=>x.sql),...denyPolicies].join("\n")+"\n",rlsAlternativePolicySql:[...entries.map(x=>x.sql),...denyPolicies].join("\n")+"\n",rlsAlternativeReceipt:{format:"powerhub-cba-storage-rls-alternative-source-v1",restrictivePolicyHashes:denyPolicies.map(hash),historicalAclMatched:false,providerAclModificationRequested:false,semanticAcceptance:false,hostedInstallAuthorized:false,releaseAuthorized:false}};
}
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href){
 const result=managedFeatureSource();
 if(process.argv[2]==="--emit-disposable"){
  assert.equal(process.env.GITHUB_ACTIONS,"true");assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");
  assert.equal(process.argv.length,3);process.stdout.write(result.sql);
 }else if(process.argv[2]==="--report-rls-only"){assert.equal(process.argv.length,3);console.log(JSON.stringify(result.rlsAlternativeReceipt));}
 else{assert.equal(process.argv.length,2);console.log(JSON.stringify(result.receipt));}
}
