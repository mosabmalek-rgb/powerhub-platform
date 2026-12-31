import {test} from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {assembleDisposableManagedFeatureAccess} from "./pr359-cba-managed-feature-access-compose.mjs";
const read=p=>readFileSync(new URL("../"+p,import.meta.url),"utf8");
test("exact one rollback transaction and completion only after postrollback checks",()=>{
 const sql=assembleDisposableManagedFeatureAccess();
 assert.equal((sql.match(/^BEGIN;$/gm)??[]).length,1);assert.equal((sql.match(/^ROLLBACK;$/gm)??[]).length,1);
 assert.ok(sql.indexOf("$managed_setup$")<sql.indexOf("\nROLLBACK;\n"));assert.ok(sql.indexOf("PR359_CBA_MANAGED_FEATURE_ACCESS_LOCAL_PASS")>sql.indexOf("CB_A_MANAGED_FEATURE_ROLLBACK_DRIFT"));
 assert.doesNotMatch(sql,/^COMMIT;/gm);
});
test("reject source drift or injected additional transaction boundary",()=>{
 assert.throws(()=>assembleDisposableManagedFeatureAccess(p=>p.endsWith("pr359_cba_repaired_peer_chat_privacy.sql")?read(p)+"\n-- drift":read(p)),/privacy fixture drift/);
 assert.throws(()=>assembleDisposableManagedFeatureAccess(p=>p.endsWith("pr359_cba_managed_feature_access_local.sql")?read(p)+"\nCOMMIT;":read(p)),/extra SQL transaction control/);
});
test("separate restrictive candidate does not emit historical ACL mutations",()=>{
 const sql=assembleDisposableManagedFeatureAccess(read,"rls-alternative");
 assert.equal([...sql.matchAll(/^CREATE POLICY/gim)].length,11);
 assert.equal([...sql.matchAll(/AS RESTRICTIVE FOR/gim)].length,4);
 assert.doesNotMatch(sql,/^\s*(?:REVOKE|GRANT|DROP POLICY|ALTER.*OWNER)/gim);
 assert.match(sql,/historical_acl_matched=false semantic_acceptance=false/);
 assert.match(sql,/CB_A_RLS_ONLY_STORAGE_UPDATE_ALLOWED/);
 assert.ok(sql.indexOf("PR359_CBA_MANAGED_FEATURE_RLS_ALTERNATIVE_ACCESS_PASS")>sql.indexOf("\nROLLBACK;\n"));
});
