// Assembles one scoped disposable rollback, not a migration or hosted runner.
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {readFileSync} from "node:fs";
import {pathToFileURL} from "node:url";
import {managedFeatureSource} from "./pr359-cba-managed-feature-source.mjs";
const base="supabase/tests/";
const read=p=>readFileSync(new URL("../"+p,import.meta.url),"utf8");
const splitRollback=s=>{const parts=s.split("\nROLLBACK;\n");assert.equal(parts.length,2,"exact one rollback boundary required");return parts;};
const noTransaction=s=>assert.doesNotMatch(s,/^\s*(?:BEGIN(?:\s+TRANSACTION)?|COMMIT|ROLLBACK)\s*;/gmi,"extra SQL transaction control");
export function assembleDisposableManagedFeatureAccess(load=read,mode="acl-exact"){
 assert.ok(["acl-exact","rls-alternative"].includes(mode));const alternative=mode==="rls-alternative";
 const before=load(base+"pr359_cba_managed_feature_rollback_before.sql");
 const after=load(base+(alternative?"pr359_cba_managed_feature_rls_alternative_after.sql":"pr359_cba_managed_feature_rollback_after.sql"));
 const privacy=load(base+"pr359_cba_repaired_peer_chat_privacy.sql");
 const functional=load(base+(alternative?"pr359_cba_managed_feature_rls_alternative_access_local.sql":"pr359_cba_managed_feature_access_local.sql"));
 assert.equal(createHash("sha256").update(privacy).digest("hex"),"849631c15494174adf9e749dedb7c144b4fba887df1ee107cc2dabf0adbcf4da","privacy fixture drift; review before composition");
 const [policyChecks,policyPost]=splitRollback(after),[privacyPre,privacyPost]=splitRollback(privacy);
 assert.equal((before.match(/^BEGIN;$/gm)??[]).length,1);
 assert.equal((privacyPre.match(/^BEGIN;$/gm)??[]).length,1);
 const privacyBody=privacyPre.replace(/^BEGIN;\n/m,"");
 noTransaction(before.replace(/^BEGIN;\n/m,""));
 for(const fragment of [policyChecks,policyPost,privacyBody,privacyPost,functional])noTransaction(fragment);
 const source=managedFeatureSource(load),statementBytes=alternative?source.rlsAlternativeSql:source.sql;noTransaction(statementBytes);
 const marker=alternative?"\\echo PR359_CBA_MANAGED_FEATURE_RLS_ALTERNATIVE_ACCESS_PASS owner_storage=true owner_realtime=true orphan_denied=true foreign_denied=true anon_denied=true direct_storage_write_denied=true service_role_reads=true provider_acl_unchanged=true historical_acl_matched=false semantic_acceptance=false metadata_only=true hosted=false":"\\echo PR359_CBA_MANAGED_FEATURE_ACCESS_LOCAL_PASS owner_storage=true owner_realtime=true orphan_denied=true foreign_denied=true anon_denied=true direct_storage_write_denied=true metadata_only=true hosted=false";
 const result=[before,statementBytes,policyChecks,privacyBody,functional,"ROLLBACK;",privacyPost,policyPost,marker].join("\n")+"\n";
 assert.equal((result.match(/^BEGIN;$/gm)??[]).length,1);assert.equal((result.match(/^ROLLBACK;$/gm)??[]).length,1);
 return result;
}
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href){
 assert.equal(process.env.GITHUB_ACTIONS,"true");assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");assert.ok(process.argv.length===2||(process.argv.length===3&&process.argv[2]==="--rls-alternative"));
 process.stdout.write(assembleDisposableManagedFeatureAccess(read,process.argv[2]==="--rls-alternative"?"rls-alternative":"acl-exact"));
}
