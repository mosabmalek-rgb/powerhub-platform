import test from "node:test";
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {readFileSync} from "node:fs";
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
test("exact archive composition repairs three bodies and does not change other bytes", {skip: !inputPath},()=>{
 const input=readFileSync(inputPath);
 const result=composePackageRepairs(input,expected);
 assert.equal(result.changes.length,3);
 assert.ok(result.remainingFixtureOnlyRoutines>0);
 for(const flag of ["hostedInstallAuthorized","disposableRestoreVerified","releaseAuthorized"]) assert.equal(result[flag],false);
 assert.equal(result.draftSha256,hash(result.draftSql));
 const supportOld="FROM private.chat_support_user_ids() AS support_user";
 const provisioningOld=`insert into public.tenants(name,slug,status)
 values(p_tenant_name,p_slug,case when p_subscription_status='cancelled' then 'suspended' else 'active' end)`;
 let reversed=result.draftSql, changes=0;
 reversed=reversed.replace(/^CREATE FUNCTION (?:private\.chat_create_inbox_notification_for_message|public\.powerhub_admin_complete_generator_owner_provisioning)\([^\n]*\)[^\n]*\n[\s\S]*?\bAS (\$\w*\$)[\s\S]*?\1;/gm,section=>{
  const repaired=section.replace(supportOld+"(id)",supportOld).replace(provisioningOld.replace("status)","status,package_code)").replace("end)","end,v_package_code)"),provisioningOld);
  if(repaired!==section) changes++;
  return repaired;
 });
 assert.equal(changes,3);
 assert.deepEqual(Buffer.from(reversed),input);
 const altered=Buffer.from(input.toString("utf8").replace(provisioningOld,provisioningOld+" /* unexpected */"));
 assert.throws(()=>composePackageRepairs(altered,hash(altered)),/target body drift/);
 const wrongOwner=Buffer.from(input.toString("utf8").replace(
  /(-- Name: powerhub_admin_complete_generator_owner_provisioning\([^\n]+; Type: FUNCTION; Schema: public; Owner: )postgres/,
  "$1untrusted_owner"));
 assert.throws(()=>composePackageRepairs(wrongOwner,hash(wrongOwner)),/target owner/);
});
