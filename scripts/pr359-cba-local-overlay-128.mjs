// Candidate overlay only: never mutate source migrations or a hosted ledger.
import assert from "node:assert/strict";
import {readFileSync,writeFileSync,existsSync,realpathSync} from "node:fs";
import {join} from "node:path";
import {createHash} from "node:crypto";
assert.equal(process.env.GITHUB_ACTIONS,"true");
assert.equal(process.env.GITHUB_REF,"refs/heads/fix/cba-historical-source-repair-20261211");
const project=join(process.env.RUNNER_TEMP,"pr359-cba-local-schema");
assert.equal(realpathSync(project),project);
assert.ok(!existsSync(join(project,"supabase",".temp","project-ref")));
assert.ok(readFileSync(join(project,"supabase","config.toml"),"utf8").includes('project_id = "pr359-cba-local-schema"'));
const gitBlob=b=>createHash("sha1").update("blob "+b.length+"\0").update(b).digest("hex");
const sha=b=>createHash("sha256").update(b).digest("hex");
const fixture=readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase/tests/fixtures/pr359_cba_staging_dr_legacy_helper_catalog_20261208.sql"));
assert.equal(gitBlob(fixture),"82340d7fe344d2f925fbaff51f89a0db32cb763a");
const manifest=JSON.parse(readFileSync(join(process.env.RUNNER_TEMP,"cba-repaired-version-map.json"),"utf8"));
assert.equal(manifest.releaseAuthorized,false);
assert.equal(manifest.rows.length,700);
const row=manifest.rows[127];
assert.equal(row.original,"20260916180420_harden_public_powerhub_function_exec.sql");
assert.equal(row.localVersion,"00000000000128");
assert.equal(row.localFile,row.localVersion+"_"+row.original);
const path=join(project,"supabase","migrations",row.localFile);
const source=readFileSync(path);
assert.equal(gitBlob(source),"fcafc96e4fc5d503f3699f93fc864eb590464cbc");
assert.equal(sha(source),row.sha256);
const old="(SELECT count(*) FROM supabase_migrations.schema_migrations)<>4";
const candidate=fixture.toString("utf8");
assert.equal(candidate.split(old).length,2);
const prefix=candidate.replace(old,"(SELECT count(*) FROM supabase_migrations.schema_migrations)<>127");
const post=`\nDO $verify$
DECLARE fn regprocedure;
BEGIN
 FOREACH fn IN ARRAY ARRAY['public.powerhub_apply_trial_duration()'::regprocedure,'public.powerhub_apply_trial_duration_8_days()'::regprocedure,'public.powerhub_ensure_owner_main_site()'::regprocedure,'public.powerhub_subscriber_reference_immutable()'::regprocedure] LOOP
  IF NOT has_function_privilege('service_role',fn,'EXECUTE') OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE') OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0) THEN RAISE EXCEPTION 'CB_A_DATED_HELPER_ACL'; END IF;
 END LOOP;
 IF EXISTS(SELECT 1 FROM pg_trigger WHERE tgfoid IN ('public.powerhub_apply_trial_duration()'::regprocedure,'public.powerhub_ensure_owner_main_site()'::regprocedure) AND NOT tgisinternal) THEN RAISE EXCEPTION 'CB_A_UNEXPECTED_LEGACY_HELPER_TRIGGER_ACTIVATION'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid='public.powerhub_ensure_owner_main_site()'::regprocedure AND prosecdef AND pg_get_userbyid(proowner)='postgres' AND proconfig=ARRAY['search_path=public, pg_temp']) OR NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid='public.powerhub_apply_trial_duration()'::regprocedure AND NOT prosecdef AND pg_get_userbyid(proowner)='postgres' AND proconfig=ARRAY['search_path=public, pg_temp']) THEN RAISE EXCEPTION 'CB_A_DATED_HELPER_SECURITY_CONTEXT'; END IF;
 RAISE NOTICE 'PR359_CBA_LOCAL_128_HELPER_CANDIDATE_PASS; historical provenance unresolved';
END $verify$;\n`;
const bytes=Buffer.from(prefix+"\n"+source.toString("utf8")+"\n"+post);
writeFileSync(path,bytes);

const overlays=[];
function overlay(original,expectedBlob,transform){
 const r=manifest.rows.find(x=>x.original===original);
 assert.ok(r);
 const local=join(project,"supabase","migrations",r.localFile);
 const raw=readFileSync(local);
 assert.equal(gitBlob(raw),expectedBlob);
 assert.equal(sha(raw),r.sha256);
 const patched=Buffer.from(transform(raw.toString("utf8"),Number(r.localVersion)-1));
 writeFileSync(local,patched);
 overlays.push({original,localVersion:r.localVersion,sourceBlob:expectedBlob,originalSha256:sha(raw),overlaySha256:sha(patched)});
}
// Restrictive replacement of the source-pinned OUT contract. All work is
// transactional under the local migration runner; retain owner and ACL.
overlay("20260920114622_powerhub_staff_permissions_deny_all_fix.sql","e630e0b89cb9d82322620b6e7e0af1523d610e93",(source,n)=>`
CREATE TEMP TABLE cba_staff_before ON COMMIT DROP AS
SELECT p.proowner,p.prosecdef,p.proconfig,p.proacl,pg_get_function_result(p.oid) AS result_type,array_to_string(p.proargnames,',') AS argnames
FROM pg_proc p WHERE p.oid=to_regprocedure('public.powerhub_update_staff_profile_permissions(bigint,bigint,bigint,bigint,bigint,jsonb)');
DO $guard$
DECLARE old record; fn regprocedure:='public.powerhub_update_staff_profile_permissions(bigint,bigint,bigint,bigint,bigint,jsonb)'::regprocedure;
BEGIN
 SELECT * INTO STRICT old FROM cba_staff_before;
 IF current_user<>'postgres' OR (SELECT count(*) FROM supabase_migrations.schema_migrations)<>${n}
 OR old.proowner<>(SELECT oid FROM pg_roles WHERE rolname=current_user) OR old.prosecdef
 OR old.result_type<>'TABLE(profile_id bigint, target_user_id bigint)'
 OR old.argnames<>'p_tenant_id,p_site_id,p_actor_user_id,p_profile_id,p_custom_role_id,p_permissions,profile_id,target_user_id'
 OR NOT has_function_privilege('service_role',fn,'EXECUTE') OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR (SELECT count(*) FROM aclexplode(old.proacl))<>2
 OR NOT EXISTS(SELECT 1 FROM aclexplode(old.proacl) a WHERE a.grantee=old.proowner AND a.grantor=old.proowner AND a.privilege_type='EXECUTE' AND NOT a.is_grantable)
 OR NOT EXISTS(SELECT 1 FROM aclexplode(old.proacl) a JOIN pg_roles r ON r.oid=a.grantee WHERE r.rolname='service_role' AND a.grantor=old.proowner AND a.privilege_type='EXECUTE' AND NOT a.is_grantable)
 THEN RAISE EXCEPTION 'CB_A_STAFF_PREDECESSOR_MISMATCH'; END IF;
END $guard$;
DROP FUNCTION public.powerhub_update_staff_profile_permissions(bigint,bigint,bigint,bigint,bigint,jsonb) RESTRICT;
${source}
REVOKE ALL ON FUNCTION public.powerhub_update_staff_profile_permissions(bigint,bigint,bigint,bigint,bigint,jsonb) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_update_staff_profile_permissions(bigint,bigint,bigint,bigint,bigint,jsonb) TO service_role;
DO $verify$
DECLARE old record; actual record; fn regprocedure:='public.powerhub_update_staff_profile_permissions(bigint,bigint,bigint,bigint,bigint,jsonb)'::regprocedure;
BEGIN
 SELECT * INTO STRICT old FROM cba_staff_before;
 SELECT p.proowner,p.prosecdef,p.proconfig,p.proacl,pg_get_function_result(p.oid) AS result_type,array_to_string(p.proargnames,',') AS argnames INTO STRICT actual FROM pg_proc p WHERE p.oid=fn;
 IF actual.proowner IS DISTINCT FROM old.proowner OR actual.prosecdef IS DISTINCT FROM old.prosecdef OR actual.proconfig IS DISTINCT FROM old.proconfig
 OR actual.result_type<>'TABLE(profile_id bigint, target_user_id bigint, replayed boolean)' OR actual.argnames<>old.argnames||',replayed'
 OR NOT has_function_privilege('service_role',fn,'EXECUTE') OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR EXISTS((SELECT * FROM aclexplode(old.proacl) EXCEPT SELECT * FROM aclexplode(actual.proacl)) UNION ALL (SELECT * FROM aclexplode(actual.proacl) EXCEPT SELECT * FROM aclexplode(old.proacl)))
 THEN RAISE EXCEPTION 'CB_A_STAFF_REPLACEMENT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_LOCAL_STAFF_CONTRACT_CANDIDATE_PASS';
END $verify$;
`);
const paymentFixture=readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase/tests/fixtures/pr359_cba_staging_payment_documentation_ledger_20261208.sql"));
assert.equal(gitBlob(paymentFixture),"e6b55d5a7ff243a5f13603151a8a0c2efe3f95a3");
overlay("20260920143000_payment_documentation_financial_uniqueness.sql","fa97d92ca864c411bac5e470e694f5d9f6603640",(source,n)=>{
 const f=paymentFixture.toString("utf8");
 assert.equal(f.split(old).length,2);
 return f.replace(old,"(SELECT count(*) FROM supabase_migrations.schema_migrations)<>"+n)+"\n"+source+`
DO $verify$
DECLARE rel regclass:='public.payment_documentation_requests'::regclass; idx text;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_class WHERE oid=rel AND relrowsecurity AND pg_get_userbyid(relowner)='postgres')
 OR has_table_privilege('anon',rel,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
 OR has_table_privilege('authenticated',rel,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
 OR NOT has_table_privilege('service_role',rel,'SELECT') OR NOT has_table_privilege('service_role',rel,'INSERT') OR NOT has_table_privilege('service_role',rel,'UPDATE')
 OR EXISTS(SELECT 1 FROM pg_class c CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a WHERE c.oid=rel AND a.grantee=0)
 OR (SELECT count(*) FROM pg_constraint WHERE conrelid=rel AND contype='f' AND convalidated)<>8
 OR EXISTS(SELECT 1 FROM public.payment_documentation_requests)
 THEN RAISE EXCEPTION 'CB_A_LOCAL_PAYMENT_DOCUMENTATION_MISMATCH'; END IF;
 FOREACH idx IN ARRAY ARRAY['payment_documentation_requests_pending_invoice_uidx','payment_documentation_requests_payment_uidx'] LOOP
  IF NOT EXISTS(SELECT 1 FROM pg_index WHERE indexrelid=to_regclass('public.'||idx) AND indrelid=rel AND indisunique AND indisvalid AND indpred IS NOT NULL)
  THEN RAISE EXCEPTION 'CB_A_LOCAL_PAYMENT_DOCUMENTATION_INDEX'; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_LOCAL_PAYMENT_DOCUMENTATION_CANDIDATE_PASS; historical provenance unresolved';
END $verify$;
`;
});
// Never activate a scheduler in the candidate replay. Stop before this
// source until the managed extension and disabled worker are proven.
overlay("20260920180000_platform_announcements_scheduler.sql","d96c33f90143bf571722515a2f14a1bf0b87324c",(source)=>`
DO $guard$
BEGIN
 IF current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM current_database()
 THEN RAISE EXCEPTION 'CB_A_LOCAL_CRON_WORKER_NOT_PROVEN_DISABLED'; END IF;
END $guard$;
CREATE EXTENSION IF NOT EXISTS pg_cron WITH SCHEMA pg_catalog;
DO $extension$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_depend d JOIN pg_extension e ON e.oid=d.refobjid
  WHERE e.extname='pg_cron' AND d.refclassid='pg_extension'::regclass
    AND d.classid='pg_class'::regclass AND d.objid=to_regclass('cron.job') AND d.deptype='e')
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 THEN RAISE EXCEPTION 'CB_A_LOCAL_CRON_CATALOG_MISMATCH'; END IF;
END $extension$;
`+source+`
DO $verify$
BEGIN
 IF current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR (SELECT count(*) FROM cron.job WHERE jobname='powerhub-platform-announcements-publish')<>1
 OR NOT EXISTS(SELECT 1 FROM cron.job WHERE jobname='powerhub-platform-announcements-publish'
   AND schedule='* * * * *' AND btrim(command)='select public.powerhub_publish_due_platform_announcements();'
   AND username='postgres' AND database=current_database())
 THEN RAISE EXCEPTION 'CB_A_LOCAL_CRON_METADATA_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_LOCAL_CRON_METADATA_PASS; worker disabled';
END $verify$;
`);
// Reuse the previously reviewed chronological candidate, not a new historical source.
const portal=JSON.parse(readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase/tests/fixtures/pr359_cba_local_portal_contract_overlay_20261211.json"),"utf8"));
assert.equal(portal.status,"CANDIDATE_ONLY");
assert.equal(portal.historicalProvenanceApproved,false);
assert.equal(portal.sourceProbeBlob,"8f537a4b283b5f26656afa04d0d63fc29b7d5ad4");
assert.equal(portal.sourceMigrationBlob,"9e36dfac9fcd30338172d1c45cf312b64694c2eb");
overlay("20260920190000_powerhub_subscriber_portal_identity_policy.sql",portal.sourceMigrationBlob,(source,n)=>{
 assert.equal(n,159);
 return portal.before+"\n"+source+"\n"+portal.after+"\n";
});
// Restore the missing package identity at its chronological predecessor.
const packageIdentity=JSON.parse(readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase/tests/fixtures/pr359_cba_local_package_identity_overlay_20261212.json"),"utf8"));
assert.equal(packageIdentity.status,"CANDIDATE_ONLY");
assert.equal(packageIdentity.historicalProvenanceApproved,false);
assert.equal(packageIdentity.sourceProbeBlob,"8f537a4b283b5f26656afa04d0d63fc29b7d5ad4");
assert.equal(packageIdentity.sourceMigrationBlob,"0d7067a62609b1ac48662b24bf57546047a7c57f");
overlay("20260919213000_powerhub_package_quotas.sql",packageIdentity.sourceMigrationBlob,(source,n)=>{
 assert.ok(n<166);
 return packageIdentity.before+"\n"+source+"\n";
});
// Transfer the reviewed empty-catalog upgrade reader and chronological
// rename slice, leaving all commercial settings at the original slot.
const upgrade=JSON.parse(readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase/tests/fixtures/pr359_cba_local_upgrade_contract_overlays_20261212.json"),"utf8"));
assert.equal(upgrade.status,"CANDIDATE_ONLY");
assert.equal(upgrade.historicalProvenanceApproved,false);
assert.equal(upgrade.sourceProbeBlob,"8f537a4b283b5f26656afa04d0d63fc29b7d5ad4");
assert.equal(upgrade.readerBlob,"0cd1b8c04d7c2d49c30b9b02ba89f713453c08a3");
assert.equal(upgrade.finalizeBlob,"91cd4fedab31c5032ae48079b6e04e4394155205");
assert.equal(upgrade.staffBlob,"817ba35c7ea1265c422e5b0d02db5e38bd76f740");
const finalName="20260922160000_powerhub_finalize_five_package_catalog_and_upgrade_requests.sql";
const finalBytes=readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase","migrations",finalName));
assert.equal(gitBlob(finalBytes),upgrade.finalizeBlob);
const finalText=finalBytes.toString("utf8");
const renameStart="-- 2) Upgrade-request storage: rename legacy plan columns to package-code columns.";
const renameEnd="-- 3) Canonical owner request RPC.";
assert.equal(finalText.split(renameStart).length,2);
assert.equal(finalText.split(renameEnd).length,2);
const renameFrom=finalText.indexOf(renameStart),renameTo=finalText.indexOf(renameEnd);
assert.ok(renameFrom<renameTo);
const renameSql=finalText.slice(renameFrom,renameTo);
overlay("20260922154000_powerhub_upgrade_request_list_five_packages.sql",upgrade.readerBlob,(source,n)=>{
 assert.equal(n,180);
 return upgrade.readerBefore+"\n"+renameSql+"\n"+source+"\n"+upgrade.readerAfter+"\n";
});
overlay(finalName,upgrade.finalizeBlob,(source,n)=>{
 assert.ok(n>180);
 assert.equal(source,finalText);
 return upgrade.finalizeBefore+"\n"+source.slice(0,renameFrom)+source.slice(renameTo)+"\n";
});
// Preserve the prior reviewed reconstruction only in the disposable overlay.
// This does not certify historical behavioral equivalence.
overlay("20260922161000_powerhub_staff_package_quotas_and_admin_overrides.sql",upgrade.staffBlob,(source)=>{
 const lines=source.trimEnd().split("\n");
 assert.equal(lines.length,69);
 assert.ok(lines[39].startsWith("    if v_limit_text~"));
 assert.ok(lines[46].startsWith("    v_override_limit_text:=v_override->>'fieldUserLimit'; if v_override_limit_text~"));
 assert.deepEqual(lines.slice(40,45),lines.slice(47,52));
 assert.deepEqual(lines.slice(40,45),lines.slice(60,65));
 assert.equal(lines[45]," and v_limit_text::integer between 0 and 999 then v_limit:=v_limit_text::integer; end if;");
 assert.equal(lines[52]," and v_override_limit_text::integer between 0 and 999 then v_limit:=v_override_limit_text::integer; end if;");
 const rebuilt=[...lines.slice(0,39),"    if v_limit_text~'^[0-9]+$'"+lines[45],"    v_override_limit_text:=v_override->>'fieldUserLimit'; if v_override_limit_text~'^[0-9]+$'"+lines[52],...lines.slice(53)].join("\n")+"\n";
 assert.equal(rebuilt.split("end; $$;").length,2);
 assert.equal(rebuilt.split("insert into public.tenant_members(").length,2);
 assert.equal(rebuilt.split("FIELD_USER_LIMIT_REACHED").length,2);
 return rebuilt+"\n"+upgrade.staffAfter+"\n";
});
// Local candidate only: apply the already reviewed restrictive contract
// replacements with catalog parity, never relax the audited security context.
const roleSig="public.powerhub_admin_set_platform_access_role(bigint,bigint,text)";
const roleResult="TABLE(success boolean, platform_role text)";
function roleContract(source,n,oldNames,newNames,newResult,retainAuditPath,signature=roleSig,oldResult=roleResult){
 assert.ok(!retainAuditPath || signature===roleSig);
 const expectedPath=retainAuditPath?"AND proconfig=ARRAY['search_path=\"\"']::text[]":"";
 const pathPost=retainAuditPath?`
DO $path$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=to_regprocedure('${signature}') AND proconfig=ARRAY['search_path=public, pg_temp']::text[])
 THEN RAISE EXCEPTION 'CB_A_ROLE_SOURCE_PATH_MISMATCH'; END IF;
END $path$;
ALTER FUNCTION ${signature} SET search_path = '';
`:"";
 return `
CREATE TEMP TABLE cba_role_before ON COMMIT DROP AS
SELECT p.proowner,p.prosecdef,p.provolatile,p.proconfig,p.proacl,pg_get_function_result(p.oid) AS result_type,array_to_string(p.proargnames,',') AS argnames
FROM pg_proc p WHERE p.oid=to_regprocedure('${signature}');
DO $guard$
BEGIN
 IF (SELECT count(*) FROM supabase_migrations.schema_migrations)<>${n}
 OR (SELECT count(*) FROM cba_role_before)<>1
 OR NOT EXISTS(SELECT 1 FROM cba_role_before WHERE result_type='${oldResult}' AND argnames='${oldNames}'
   AND proowner=(SELECT oid FROM pg_roles WHERE rolname=current_user) AND prosecdef ${expectedPath}
   AND proacl IS NOT NULL AND NOT EXISTS(SELECT 1 FROM aclexplode(proacl) a WHERE a.grantee=0))
 OR NOT has_function_privilege('service_role','${signature}','EXECUTE')
 OR has_function_privilege('anon','${signature}','EXECUTE') OR has_function_privilege('authenticated','${signature}','EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_ROLE_PREDECESSOR_MISMATCH'; END IF;
END $guard$;
DROP FUNCTION ${signature} RESTRICT;
${source}
${pathPost}
DO $verify$
DECLARE old record; actual record; fn regprocedure:='${signature}'::regprocedure;
BEGIN
 SELECT * INTO STRICT old FROM cba_role_before;
 SELECT p.proowner,p.prosecdef,p.provolatile,p.proconfig,p.proacl,pg_get_function_result(p.oid) AS result_type,array_to_string(p.proargnames,',') AS argnames
 INTO STRICT actual FROM pg_proc p WHERE p.oid=fn;
 IF actual.proowner IS DISTINCT FROM old.proowner OR actual.prosecdef IS DISTINCT FROM old.prosecdef
 OR actual.provolatile IS DISTINCT FROM old.provolatile OR actual.proconfig IS DISTINCT FROM old.proconfig
 OR actual.result_type IS DISTINCT FROM '${newResult}' OR actual.argnames IS DISTINCT FROM '${newNames}'
 OR NOT has_function_privilege('service_role',fn,'EXECUTE') OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR actual.proacl IS NULL OR EXISTS((SELECT * FROM aclexplode(old.proacl) EXCEPT SELECT * FROM aclexplode(actual.proacl))
 UNION ALL (SELECT * FROM aclexplode(actual.proacl) EXCEPT SELECT * FROM aclexplode(old.proacl)))
 THEN RAISE EXCEPTION 'CB_A_ROLE_REPLACEMENT_PARITY_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_LOCAL_ROLE_CONTRACT_CANDIDATE_PASS';
END $verify$;
`;
}
overlay("20260922190000_powerhub_platform_support_role_v1.sql","93b519486f364518c513a514d584d082b32e7ce3",(source,n)=>{
 assert.equal(n,193);
 return roleContract(source,n,"p_actor_user_id,p_user_id,p_platform_role,success,platform_role","p_actor_user_id,p_target_user_id,p_platform_role,success,platform_role",roleResult,false);
});
overlay("20260924170000_powerhub_platform_support_production_reconciliation.sql","2db235d33f6f0edee5bfe9f8512d9caacdfa464f",(source,n)=>{
 return roleContract(source,n,"p_actor_user_id,p_user_id,p_platform_role,success,platform_role","p_actor_user_id,p_user_id,p_platform_role,success,platform_role,replayed","TABLE(success boolean, platform_role text, replayed boolean)",true);
});
// Exact historical ledger schema only. No legacy function replay, no
// session policy changes, no remote application.
const deviceSchema=JSON.parse(readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase/tests/fixtures/pr359_cba_local_device_schema_overlay_20261212.json"),"utf8"));
assert.equal(deviceSchema.status,"CANDIDATE_ONLY");
assert.equal(deviceSchema.historicalProvenanceApproved,false);
assert.equal(deviceSchema.sourceProbeBlob,"8f537a4b283b5f26656afa04d0d63fc29b7d5ad4");
assert.equal(deviceSchema.sourceMigrationBlob,"d4ed5e230b4b69fbcb84ba568ab5643e233076b9");
overlay("20260924190000_powerhub_device_lock_recovery.sql",deviceSchema.sourceMigrationBlob,(source,n)=>{
 assert.equal(n,207);
 return `DO $guard$
BEGIN
 IF to_regclass('public.powerhub_user_device_locks') IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_DEVICE_SCHEMA_UNEXPECTED_PREFIX'; END IF;
END $guard$;
`+deviceSchema.schema+"\n"+deviceSchema.verify+"\n"+source+"\n";
});
// Preserve the original review implementation and ACL; only replace
// the exact OUT contract on the disposable local catalog.
overlay("20260926123000_powerhub_upgrade_review_hardening.sql","ae9100ff76d479576e3d7bab98a416b5b22d6e48",(source,n)=>{
 assert.equal(n,225);
 return roleContract(source,n,
  "p_actor_user_id,p_request_id,p_decision,p_note,success,package_code",
  "p_actor_user_id,p_request_id,p_decision,p_note,success,package_code,replayed",
  "TABLE(success boolean, package_code text, replayed boolean)",false,
  "public.powerhub_admin_review_subscription_upgrade_request(bigint,bigint,text,text)",
  "TABLE(success boolean, package_code text)");
});
// Restore only the pinned scheduling function, not historical queue
// triggers or notification updates. The original privilege restrictions
// remain in the same local migration transaction.
const invoiceSchedule=JSON.parse(readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase/tests/fixtures/pr359_cba_local_invoice_schedule_overlay_20261212.json"),"utf8"));
assert.equal(invoiceSchedule.status,"CANDIDATE_ONLY");
assert.equal(invoiceSchedule.historicalProvenanceApproved,false);
assert.equal(invoiceSchedule.sourceProbeBlob,"8f537a4b283b5f26656afa04d0d63fc29b7d5ad4");
assert.equal(invoiceSchedule.sourceMigrationBlob,"a6ded2b13688c795a9923717f0fcdfd969f279c9");
const invoiceLedger=Buffer.from(invoiceSchedule.ledgerHex,"hex");
assert.equal(invoiceLedger.length,7934);
assert.equal(sha(invoiceLedger),"8f44f43a66daf772c814cc570f8e59d9f4a961cfca975a4e549256da5d3b8343");
const invoiceLedgerText=invoiceLedger.toString("utf8");
const invoiceHelperStart="create or replace function public.powerhub_next_invoice_sms_run(";
const invoiceHelperEnd="\n$function$;";
assert.equal(invoiceLedgerText.split(invoiceHelperStart).length,2);
const helperFrom=invoiceLedgerText.indexOf(invoiceHelperStart),helperTo=invoiceLedgerText.indexOf(invoiceHelperEnd,helperFrom);
assert.ok(helperTo>helperFrom);
const invoiceHelper=invoiceLedgerText.slice(helperFrom,helperTo+invoiceHelperEnd.length);
assert.ok(invoiceHelper.includes("immutable"));
assert.ok(invoiceHelper.includes("at time zone 'Asia/Gaza'"));
assert.ok(!invoiceHelper.includes("create or replace function public.powerhub_queue_invoice_sms_after_issue"));
overlay("20260928200000_revoke_public_helper_execute.sql",invoiceSchedule.sourceMigrationBlob,(source,n)=>{
 assert.equal(n,240);
 return invoiceSchedule.before+"\n"+invoiceHelper+"\n"+source+"\n"+invoiceSchedule.after+"\n";
});
// Transfer previously reviewed chronological candidate repairs in one batch.
const octNov=JSON.parse(readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase/tests/fixtures/pr359_cba_local_oct_nov_batch_overlays_20261212.json"),"utf8"));
assert.equal(octNov.status,"CANDIDATE_ONLY");
assert.equal(octNov.historicalProvenanceApproved,false);
assert.equal(octNov.releaseAuthorized,false);
assert.equal(octNov.sourceProbeBlob,"8f537a4b283b5f26656afa04d0d63fc29b7d5ad4");
const octNovPins={"20261001170000_powerhub_dynamic_package_catalog_runtime.sql":"139701d5a9bc423adab5629291f37a4ee4214caa","20261001191000_powerhub_dynamic_package_lifecycle_bridge.sql":"be123a7041df60e81462d390b9a71254ace15d31","20261001193000_powerhub_catalog_driven_legacy_guard_cleanup.sql":"995b66fc2034cc7bab46306198d2dd5941f843ca","20261004114500_powerhub_ai_search_actor_context.sql":"2f5afff2ded248cc58e0648a8be9ff9ae616c030","20261023162500_powerhub_generator_reading_index_reconciliation.sql":"3a0facc4620369d52b5d2a4990420cababc31312","20261025101753_powerhub_missing_schema_and_rpc_reconciliation.sql":"26511cea8f62267fffdfcc670309b3785f312f0c","20261108225500_powerhub_account_transactions_identity_sequence_reconcile.sql":"603a5fe52f1538cce8af5888b72bc6275579fc0b","20261105091623_powerhub_security_performance_advisor_hardening.sql":"0942aee0e41a71103e23e5a400e6ee7af7b1666a"};
assert.equal(octNov.rows.length,Object.keys(octNovPins).length);
assert.equal(new Set(octNov.rows.map(r=>r.original)).size,octNov.rows.length);
for(const item of octNov.rows){
 assert.equal(item.sourceBlob,octNovPins[item.original]);
 overlay(item.original,item.sourceBlob,(source,n)=>{
  assert.ok(n>=261);
  let before=item.before;
  if(item.schemaHex){
   const schema=Buffer.from(item.schemaHex,"hex");
   assert.equal(schema.length,1260);
   assert.equal(sha(schema),"a3760fb497c3ebcc0af70ada1f102559e0eeef3b0fa057bba460ad15446fbafd");
   assert.equal(before.split("@@PROVISION_SCHEMA@@").length,2);
   before=before.replace("@@PROVISION_SCHEMA@@",()=>schema.toString("utf8"));
  }
  const sql=before+"\n"+(item.replacement===null?source:item.replacement)+"\n"+item.after+"\n";
  // CLI v3.5 does not provide the explicit transaction required by LOCK TABLE.
  // Retain the original sequence guards and prove the lock before committing.
  if(item.original==="20261108225500_powerhub_account_transactions_identity_sequence_reconcile.sql"){
   assert.equal(n,581);
   assert.equal(item.sourceBlob,"603a5fe52f1538cce8af5888b72bc6275579fc0b");
   assert.equal(item.replacement,null);
   assert.ok(source.includes("LOCK TABLE public.account_transactions IN SHARE ROW EXCLUSIVE MODE;"));
   assert.ok(item.after.includes("CB_A_ACCOUNT_TRANSACTION_IDENTITY_LOCK_NOT_HELD"));
   return "BEGIN;\n"+sql+"COMMIT;\n";
  }
  return sql;
 });
}
// Restore the exact pinned SMS linkage schema in the empty local candidate.
// Original lifecycle bodies and their explicit role restrictions are retained.
const smsLink=JSON.parse(readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase/tests/fixtures/pr359_cba_local_sms_link_overlay_20261212.json"),"utf8"));
assert.equal(smsLink.status,"CANDIDATE_ONLY");
assert.equal(smsLink.historicalProvenanceApproved,false);
assert.equal(smsLink.releaseAuthorized,false);
assert.equal(smsLink.sourceProbeBlob,"8f537a4b283b5f26656afa04d0d63fc29b7d5ad4");
assert.equal(smsLink.sourceMigrationBlob,"8ff17311c44ffe9bb86cb87ed602d70a816ee100");
const smsLinkBytes=Buffer.from(smsLink.hex,"hex");
assert.equal(smsLinkBytes.length,553);
assert.equal(sha(smsLinkBytes),"0a39638839aefbd15f80c20fbbb67e111d4fc830a6e7a01fb626ce2d9f1651c2");
overlay("20261001210000_powerhub_sms_addon_and_topup_lifecycle.sql",smsLink.sourceMigrationBlob,(source,n)=>{
 assert.equal(n,265);
 return smsLink.before+"\n"+smsLinkBytes.toString("utf8")+"\n"+smsLink.middle+"\n"+source+"\n"+smsLink.after+"\n";
});
// Batch further reviewed contracts and explicit empty-catalog seed deferrals.
const octoberFollowup=JSON.parse(readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase/tests/fixtures/pr359_cba_local_october_followup_20261212.json"),"utf8"));
assert.equal(octoberFollowup.status,"CANDIDATE_ONLY");
assert.equal(octoberFollowup.historicalProvenanceApproved,false);
assert.equal(octoberFollowup.releaseAuthorized,false);
assert.equal(octoberFollowup.sourceProbeBlob,"8f537a4b283b5f26656afa04d0d63fc29b7d5ad4");
const receiptSpec=octoberFollowup.specs.receipt;
assert.equal(receiptSpec.name,"20261005160000_chat_receipts_for_message.sql");
assert.equal(receiptSpec.blob,"282291544fb65e4ad96fcca8fb713e49dbc40bad");
overlay(receiptSpec.name,receiptSpec.blob,(source)=>{
 const later=readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase","migrations","20261105130000_powerhub_chat_receipt_recipient_privacy.sql"));
 assert.equal(gitBlob(later),"481f016f72dce343fb8dcff05c9d55e1ece7e12f");
 const text=later.toString("utf8"),start="CREATE OR REPLACE FUNCTION public.chat_receipts_for_message(p_message_id bigint)",end="$function$;";
 assert.equal(text.split(start).length,2);assert.equal(source.split("auth.uid()::bigint").length,3);
 const from=text.indexOf(start),to=text.indexOf(end,from);assert.ok(to>from);
 const body=text.slice(from,to+end.length);
 for(const required of ["private.chat_can_access_conversation(c.id)","u.auth_user_id=auth.uid()","m.visibility = 'internal'","r.user_id = private.chat_current_user_id()","m.sender_user_id = private.chat_current_user_id()","c.tenant_id = m.tenant_id","manageSupportChat"])assert.ok(body.includes(required));
 assert.ok(!body.includes("auth.uid()::bigint"));assert.equal(source.split(end).length,2);
 return receiptSpec.sql[0]+"\n"+body+"\n"+source.split(end)[1]+"\n"+receiptSpec.sql[1]+"\n";
});
const staffSpec=octoberFollowup.specs.staff;
assert.equal(staffSpec.name,"20261006153000_powerhub_subaccount_archive_and_payment_rpc_reconciliation.sql");
assert.equal(staffSpec.blob,"bc844524eddeb4bd4603cda5e10c0350064b3230");
overlay(staffSpec.name,staffSpec.blob,(source)=>staffSpec.sql[0]+"\n"+source+"\n"+staffSpec.sql[1]+"\n");
const octoberSeedPins=[["20261002171000_powerhub_ai_support_knowledge_seed.sql","30e87fb901879e6f4ea49127a6aeb666205e6247","initial",16],["20261005113000_powerhub_ai_operational_knowledge.sql","413803223b7ead45b6551d6fb91452290dbe6db0","operational",2],["20261006100000_powerhub_ai_operational_knowledge_expansion.sql","9b888c8e084c0ecdae4caf99675c0edad961f4e8","operational",10]];
assert.deepEqual(octoberFollowup.seedPins,octoberSeedPins);
for(const [name,blob,kind,count] of octoberSeedPins){
 overlay(name,blob,(source)=>{
  let payload;
  if(kind==="initial"){
   const start=source.indexOf("with seed("),end="\ninsert into public.chat_knowledge_articles(";
   assert.equal(source.split(end).length,2);assert.ok(start>=0&&source.indexOf(end)>start);
   payload=source.slice(start,source.indexOf(end))+"\nSELECT * FROM seed;";
  }else{
   const start="select * from (values",end="\nwhere not exists (select 1 from public.chat_knowledge_articles a where a.primary_question=v.primary_question);";
   assert.equal(source.split(start).length,2);assert.equal(source.split(end).length,2);assert.ok(source.indexOf(start)<source.indexOf(end));
   payload=source.slice(source.indexOf(start),source.indexOf(end))+";";
  }
  return "DO $empty$ BEGIN IF EXISTS(SELECT 1 FROM public.users) THEN RAISE EXCEPTION 'CB_A_SEED_DEFERRAL_NOT_EMPTY'; END IF; END $empty$;\n"
   +"SELECT set_config('cba.seed_articles_before',(SELECT count(*)::text FROM public.chat_knowledge_articles),true);\n"
   +"CREATE TEMP TABLE cba_ai_seed_payload ON COMMIT DROP AS\n"+payload+"\n"
   +"SELECT set_config('cba.seed_expected_count','"+count+"',true),set_config('cba.seed_kind','"+kind+"',true);\n"
   +octoberFollowup.seedGuard+"\n"
   +"DO $deferred$ BEGIN IF EXISTS(SELECT 1 FROM public.users) OR (SELECT count(*) FROM public.chat_knowledge_articles)<>current_setting('cba.seed_articles_before')::bigint THEN RAISE EXCEPTION 'CB_A_SEED_DEFERRAL_MUTATED_DATA'; END IF; RAISE NOTICE 'PR359_CBA_AI_SEED_DATA_DEFERRED rows=%; author and seed acceptance remain REQUIRED',(SELECT count(*) FROM cba_ai_seed_payload); END $deferred$;\n";
 });
}
// Reconcile the pinned trial-duration prerequisite and preserve both
// historical and duration-aware paid-period branches on disposable data.
const trialLifecycle=JSON.parse(readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase/tests/fixtures/pr359_cba_local_trial_lifecycle_overlay_20261212.json"),"utf8"));
assert.equal(trialLifecycle.status,"CANDIDATE_ONLY");
assert.equal(trialLifecycle.historicalProvenanceApproved,false);
assert.equal(trialLifecycle.releaseAuthorized,false);
assert.equal(trialLifecycle.sourceProbeBlob,"8f537a4b283b5f26656afa04d0d63fc29b7d5ad4");
assert.equal(trialLifecycle.sourceMigrationBlob,"34b3c7f11ca6fe8470f83644d65817ed3878e675");
assert.equal(trialLifecycle.sourceHelperBlob,gitBlob(fixture));
overlay("20261026101438_powerhub_trial_subscription_lifecycle_20261026.sql",trialLifecycle.sourceMigrationBlob,(source,n)=>{
 assert.equal(n,438);
 return trialLifecycle.before+"\n"+source+"\n"+trialLifecycle.trigger+"\n"+trialLifecycle.after+"\n";
});
// Separate environment-specific data transfer from empty-schema replay.
// Keep the original function and revoked ACL. Never create/promote identities.
const novemberContracts=JSON.parse(readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase/tests/fixtures/pr359_cba_local_november_final_contracts_20261212.json"),"utf8"));
assert.equal(novemberContracts.status,"CANDIDATE_ONLY");
assert.equal(novemberContracts.historicalProvenanceApproved,false);
assert.equal(novemberContracts.releaseAuthorized,false);
assert.equal(novemberContracts.identityTransferAcceptance,false);
assert.equal(novemberContracts.sourceProbeBlob,"8f537a4b283b5f26656afa04d0d63fc29b7d5ad4");
const transfer=novemberContracts.transfer;
assert.equal(transfer.sourceBlob,"62815073d511ed06e3a97942c8cf81c75f3f79ef");
overlay("20261101104729_powerhub_staging_platform_admin_transfer_to_known_e2e_account.sql",transfer.sourceBlob,(source,n)=>{
 assert.equal(n,477);
 assert.equal(source.split(transfer.before).length,2);
 return source.replace(transfer.before,()=>transfer.after)+"\n"+transfer.verify+"\n";
});
// Use the existing reviewed lock-only candidate, not the older full
// staff function bodies. All metadata and ACL postconditions are retained.
const e46=novemberContracts.e46;
assert.equal(e46.sourceBlob,"e1ff9c40c60ae3e99929a708bdeefed3be33b504");
for(const [name,blob] of [
 ["20260920134000_extend_custom_rbac_for_payment_approval.sql","48bb719d4e17bd840c3d7132e29820d85cf6ac3c"],
 ["20260920114622_powerhub_staff_permissions_deny_all_fix.sql","e630e0b89cb9d82322620b6e7e0af1523d610e93"],
 ["20260922192000_powerhub_staff_password_reset_intents.sql","335d665c9f7a03ddbd548e2a9f5aba4ce4ac2a43"]]){
 assert.equal(gitBlob(readFileSync(join(process.env.GITHUB_WORKSPACE,"supabase","migrations",name))),blob);
}
overlay("20261116150000_powerhub_e46_staff_advisory_lock_overload.sql",e46.sourceBlob,(_source,n)=>{
 assert.ok(n>477);
 return e46.sql+"\n";
});
writeFileSync(join(process.env.RUNNER_TEMP,"cba-local-overlay-additional.json"),JSON.stringify({status:"CANDIDATE_ONLY",historicalProvenanceApproved:false,releaseAuthorized:false,overlays},null,2)+"\n",{flag:"wx"});

writeFileSync(join(process.env.RUNNER_TEMP,"cba-local-overlay-128.json"),JSON.stringify({status:"CANDIDATE_ONLY",historicalProvenanceApproved:false,releaseAuthorized:false,fixtureBlob:"82340d7fe344d2f925fbaff51f89a0db32cb763a",sourceBlob:"fcafc96e4fc5d503f3699f93fc864eb590464cbc",originalSha256:sha(source),overlaySha256:sha(bytes),localFile:row.localFile},null,2)+"\n",{flag:"wx"});
