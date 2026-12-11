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
writeFileSync(join(process.env.RUNNER_TEMP,"cba-local-overlay-128.json"),JSON.stringify({status:"CANDIDATE_ONLY",historicalProvenanceApproved:false,releaseAuthorized:false,fixtureBlob:"82340d7fe344d2f925fbaff51f89a0db32cb763a",sourceBlob:"fcafc96e4fc5d503f3699f93fc864eb590464cbc",originalSha256:sha(source),overlaySha256:sha(bytes),localFile:row.localFile},null,2)+"\n",{flag:"wx"});
