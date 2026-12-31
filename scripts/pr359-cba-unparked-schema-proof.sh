#!/usr/bin/env bash
# Non-authorizing experiment on a separate fresh provider image. Do not
# change the parked restore gate, run app routes, or activate anything.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
project=pr359-cba-independent-restore
[[ $# -eq 0 && ${GITHUB_ACTIONS:-} == true && ${GITHUB_REF:-} == refs/heads/test/cba-runtime-integration-20261207 && ${GITHUB_SHA:-} =~ ^[a-f0-9]{40}$ && ${LOCAL_PROJECT:-} == "$RUNNER_TEMP/$project" && -f "$LOCAL_PROJECT/supabase/config.toml" && ! -e "$LOCAL_PROJECT/supabase/.temp/project-ref" && ! -L "$LOCAL_PROJECT/supabase/.temp/project-ref" ]] || exit 2
grep -Fxq "project_id = \"$project\"" "$LOCAL_PROJECT/supabase/config.toml"
[[ -z "$(find "$LOCAL_PROJECT/supabase/migrations" -maxdepth 1 -name '*.sql' -print)" ]]
package="$RUNNER_TEMP/cba-independent-input"
[[ -d "$package" && ! -L "$package" ]]
(cd "$package" && sha256sum --strict -c SHA256SUMS)
grep -Fxq "commit=$GITHUB_SHA" "$package/manifest.txt"
grep -Fxq 'release_authorized=false' "$package/manifest.txt"
source scripts/pr359-cba-reviewed-disposable-image.sh
docker_local(){ docker --host unix:///var/run/docker.sock "$@"; }
name="supabase_db_$project"; id="$(docker_local inspect -f '{{.Id}}' "$name")"
image="$(docker_local inspect -f '{{.Config.Image}}' "$id")"; image_id="$(docker_local inspect -f '{{.Image}}' "$id")"
[[ "$id" =~ ^[a-f0-9]{64}$ && "$(docker_local inspect -f '{{.Name}}|{{.State.Running}}|{{.HostConfig.Privileged}}' "$id")" == "/$name|true|false" ]]
cba_require_reviewed_disposable_image "$image" "$image_id"
# Terminal step of this separate probe; no other workflow or hosted container.
mapfile -t nets < <(docker_local inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{println $k}}{{end}}' "$id" | sed '/^$/d')
[[ ${#nets[@]} == 1 && ${nets[0]} != host && ${nets[0]} != none ]]
[[ -z "$(docker_local inspect -f '{{range .Mounts}}{{if eq .Destination "/var/run/docker.sock"}}server-socket{{end}}{{end}}' "$id")" ]]
docker_local network disconnect --force "${nets[0]}" "$id"
no_egress(){
 [[ "$(docker_local inspect -f '{{len .NetworkSettings.Networks}}' "$id")" == 0 ]]
 docker_local exec "$id" sh -ceu 'test "$(ls -1 /sys/class/net)" = lo; awk '\''NR>1 && $1!="lo" {exit 1}'\'' /proc/net/route; if test -r /proc/net/ipv6_route; then awk '\''$NF!="lo" {exit 1}'\'' /proc/net/ipv6_route; fi'
}
no_egress
sql(){ docker_local exec -i "$id" psql -X -w -h /var/run/postgresql -U postgres -d postgres -v ON_ERROR_STOP=1 "$@"; }
umask 077; work="$(mktemp -d "$RUNNER_TEMP/cba-unparked.XXXXXX")"; trap 'rm -rf -- "$work"' EXIT
start=$(date -u +%FT%TZ)
# Existing fresh local provider probe rolled back all changes. Never fence/kill worker.
cat > "$work/guard.sql" <<'SQL'
DO $inert$
BEGIN
 IF current_database()<>'postgres' OR current_user<>'postgres' OR session_user<>current_user OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('server_version_num')<>'170012' OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'on'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'postgres' OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'postgres'
 OR EXISTS(SELECT FROM pg_roles WHERE rolname=current_user AND (rolsuper OR NOT rolbypassrls))
 OR EXISTS(SELECT FROM pg_extension WHERE extname IN ('pg_cron','pg_net'))
 OR to_regnamespace('cron') IS NOT NULL OR to_regnamespace('net') IS NOT NULL
 OR to_regclass('cron.job') IS NOT NULL OR to_regclass('cron.job_run_details') IS NOT NULL
 OR to_regclass('net.http_request_queue') IS NOT NULL OR to_regclass('net._http_response') IS NOT NULL
 OR EXISTS(SELECT FROM pg_stat_activity WHERE backend_type='client backend' AND client_addr IS NOT NULL)
 OR EXISTS(SELECT FROM pg_prepared_xacts) OR EXISTS(SELECT FROM auth.users) OR EXISTS(SELECT FROM storage.buckets)
 OR (SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() AND backend_type='pg_cron launcher')<>1
 OR (SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() AND backend_type='pg_net 0.20.4 worker')<>1
 OR EXISTS(SELECT FROM pg_stat_activity WHERE backend_type ILIKE '%cron%' AND backend_type<>'pg_cron launcher')
 THEN RAISE EXCEPTION 'CBA_UNPARKED_SEMANTIC_BOUNDARY_DENIED'; END IF;
END $inert$;
SQL
for ((i=0;i<20;i++)); do [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT FROM pg_stat_activity WHERE backend_type='client backend' AND client_addr IS NOT NULL);" </dev/null)" == t ]] && break; sleep .25; done
sql -q -f - < "$work/guard.sql"
[[ "$(sql -qAt -c "SELECT to_regnamespace('private') IS NULL AND to_regnamespace('powerhub_private') IS NULL AND NOT EXISTS(SELECT FROM pg_tables WHERE schemaname IN ('public','private','powerhub_private')) AND NOT EXISTS(SELECT FROM pg_extension WHERE extname='pg_trgm');" </dev/null)" == t ]]
sql -qAt -c "SELECT jsonb_object_agg(name,default_version ORDER BY name) FROM pg_available_extensions WHERE name IN ('pg_cron','pg_net');" </dev/null > "$work/worker-defaults.json"
docker_local exec "$id" pg_dump -w -h /var/run/postgresql -U postgres -d postgres --schema-only --schema=public --strict-names --format=plain --no-comments --no-security-labels > "$work/baseline-public.sql"
sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$work/baseline-catalog.json"
node scripts/pr359-cba-prepare-independent-restore.mjs "$package/application-schema.sql" "$work/baseline-public.sql" "$package/candidate-catalog.json" "$work/baseline-catalog.json" "$work/import.sql"
node --input-type=module - "$work" <<'JS'
import assert from 'node:assert/strict';import {readFileSync,writeFileSync} from 'node:fs';import {createHash} from 'node:crypto';import {composePackageRepairs} from './scripts/pr359-cba-compose-package-repairs.mjs';
const w=process.argv[2],b=readFileSync(w+'/import.sql');const {draftSql,...receipt}=composePackageRepairs(b,createHash('sha256').update(b).digest('hex'));
assert.equal(receipt.changes.length,15);assert.equal(receipt.remainingFixtureOnlyRoutines,12);
writeFileSync(w+'/draft.sql',draftSql,{flag:'wx'});writeFileSync(w+'/composition.json',JSON.stringify(receipt));
JS
read -r archive_sha repaired_sha < <(node -e 'const j=JSON.parse(require("node:fs").readFileSync(process.argv[1]));console.log(j.inputSha256,j.draftSha256)' "$work/composition.json")
python3 scripts/pr359-cba-audit-inert-import.py "$work/import.sql" "$archive_sha" > "$work/archive-census.json"
python3 scripts/pr359-cba-audit-inert-import.py "$work/import.sql" "$archive_sha" --repaired "$work/draft.sql" "$repaired_sha" > "$work/frame.json"
# Exact five reviewed hook rows plus source-backed changed net entry path.
sql -qAt < scripts/pr359-cba-managed-ddl-hooks.sql > "$work/hooks-before.json"
node --input-type=module - "$work" <<'JS'
import assert from 'node:assert/strict';import {readFileSync} from 'node:fs';
const load=p=>JSON.parse(readFileSync(p));const actual=load(process.argv[2]+'/hooks-before.json'),expected=load('scripts/pr359-cba-managed-ddl-hooks-reviewed.json');
assert.equal(actual.version,170012);assert.equal(actual.targetAppAbsent,true);assert.deepEqual(actual.workers,{cronJobsRelation:false,networkQueueRelation:false,extensions:[],targetWorkerCount:2});
assert.equal(actual.hooks.length,6);assert.deepEqual(actual.hooks.filter(x=>x.evtname!=='issue_pg_net_access'),expected.filter(x=>x.evtname!=='issue_pg_net_access'));
const {sha256,...a}=actual.hooks.find(x=>x.evtname==='issue_pg_net_access'),{sha256:old,...e}=expected.find(x=>x.evtname==='issue_pg_net_access');assert.deepEqual(a,e);assert.match(sha256,/^[a-f0-9]{64}$/);
JS
# Official provider source entry path checks exact pg_net extension DDL before
# invoking its delegate. Record the delegate but do not claim it was exercised.
[[ "$(sql -qAt <<'SQL'
SELECT btrim(regexp_replace(p.prosrc,'[[:space:]]+',' ','g')) = $body$begin if not exists ( select from pg_event_trigger_ddl_commands() ev join pg_extension e on ev.objid = e.oid where e.extname = 'pg_net' ) then return; end if; if not exists (select from pg_roles where rolname = 'supabase_functions_admin') then create user supabase_functions_admin noinherit createrole login noreplication; end if; perform extensions.apply_pg_net_grants(); end;$body$
 FROM pg_proc p WHERE p.oid='extensions.grant_pg_net_access()'::regprocedure;
SQL
)" == t ]]
cat > "$work/deps.sql" <<'SQL'
WITH roots AS (SELECT 'pg_proc'::regclass AS classid,evtfoid AS id FROM pg_event_trigger WHERE evtenabled<>'D'
 UNION SELECT 'pg_proc'::regclass,'extensions.apply_pg_net_grants()'::regprocedure::oid
 UNION SELECT 'pg_event_trigger'::regclass,oid FROM pg_event_trigger WHERE evtenabled<>'D'), edges AS (
 SELECT pg_describe_object(d.classid,d.objid,d.objsubid) src,pg_describe_object(d.refclassid,d.refobjid,d.refobjsubid) dst,d.deptype
 FROM pg_depend d JOIN roots r ON (r.classid=d.classid AND r.id=d.objid) OR (r.classid=d.refclassid AND r.id=d.refobjid))
SELECT jsonb_build_object('dependencySha256',encode(sha256(convert_to(coalesce((SELECT jsonb_agg(to_jsonb(e) ORDER BY src,dst,deptype)::text FROM edges e),'[]'),'UTF8')),'hex'),'delegateSha256',encode(sha256(convert_to(pg_get_functiondef('extensions.apply_pg_net_grants()'::regprocedure),'UTF8')),'hex'))::text;
SQL
sql -qAt < "$work/deps.sql" > "$work/deps-before.json"
# Only the existing reviewed dependency. The repaired app DDL is imported
# in one transaction; no queue/job object may become visible on commit.
{ cat "$work/guard.sql"; echo 'CREATE EXTENSION pg_trgm WITH SCHEMA extensions VERSION '\''1.6'\'';'; cat "$work/guard.sql"; } | sql --single-transaction -q -f -
sql -qAt < scripts/pr359-cba-provider-fingerprint.sql > "$work/provider-before.json"
{ cat "$work/guard.sql" "$work/draft.sql" "$work/guard.sql"; } | sql --single-transaction -q -f -
no_egress; sql -q -f - < "$work/guard.sql"
sql -qAt < scripts/pr359-cba-managed-ddl-hooks.sql > "$work/hooks-after.json"
sql -qAt < "$work/deps.sql" | cmp -s "$work/deps-before.json" -
sql -qAt < scripts/pr359-cba-provider-fingerprint.sql | cmp -s "$work/provider-before.json" -
sql -qAt -c "SELECT jsonb_object_agg(name,default_version ORDER BY name) FROM pg_available_extensions WHERE name IN ('pg_cron','pg_net');" </dev/null | cmp -s "$work/worker-defaults.json" -
[[ "$(docker_local logs --since "$start" "$id" 2>&1 | awk '/Consumed [1-9][0-9]* request rows|cron job [0-9]+ starting/{n++} END{print n+0}')" == 0 ]]
sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$work/repaired-catalog.json"
docker_local exec "$id" pg_dump -w -h /var/run/postgresql -U postgres -d postgres --schema-only --schema=public --schema=private --schema=powerhub_private --strict-names --format=plain --no-comments --no-security-labels > "$work/repaired-dump.sql"
sql -qAt <<'SQL' > "$work/empty.txt"
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT format('SELECT %L WHERE EXISTS(SELECT 1 FROM %I.%I LIMIT 1);',n.nspname||'.'||c.relname,n.nspname,c.relname) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p') AND NOT EXISTS(SELECT FROM pg_depend d WHERE d.classid='pg_class'::regclass AND d.objid=c.oid AND d.deptype='e')
\gexec
SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p') AND NOT EXISTS(SELECT FROM pg_depend d WHERE d.classid='pg_class'::regclass AND d.objid=c.oid AND d.deptype='e');
ROLLBACK;
SQL
[[ "$(cat "$work/empty.txt")" == 188 ]]
node --input-type=module - "$work" "$package" "$RUNNER_TEMP/cba-disposable-provider-build" "$image_id" <<'JS'
import assert from 'node:assert/strict';import {readFileSync,writeFileSync} from 'node:fs';import {createHash} from 'node:crypto';
import {composePackageRepairs} from './scripts/pr359-cba-compose-package-repairs.mjs';import {verifyPeerCatalog} from './scripts/pr359-cba-verify-repaired-peer.mjs';
import {schemaComparisonDigest} from './scripts/pr359-cba-compare-schema-packages.mjs';
const [w,p,out,imageId]=process.argv.slice(2),j=n=>JSON.parse(readFileSync(w+'/'+n)),h=b=>createHash('sha256').update(b).digest('hex');
const before=j('hooks-before.json'),after=j('hooks-after.json');assert.equal(after.targetAppAbsent,false);assert.deepEqual(before.hooks,after.hooks);assert.deepEqual(before.workers,after.workers);
const source=readFileSync(p+'/application-schema.sql'),expected=composePackageRepairs(source,h(source));
assert.deepEqual(expected.changes,j('composition.json').changes);
const delta=verifyPeerCatalog(JSON.parse(readFileSync(p+'/candidate-catalog.json')),j('repaired-catalog.json'));assert.equal(delta.length,15);
assert.equal(schemaComparisonDigest(readFileSync(w+'/repaired-dump.sql')),schemaComparisonDigest(Buffer.from(expected.draftSql)));
const workerDefaults=j('worker-defaults.json');assert.deepEqual(Object.keys(workerDefaults).sort(),['pg_cron','pg_net']);assert.equal(workerDefaults.pg_net,'0.20.4');assert.match(workerDefaults.pg_cron,/^[0-9]+\.[0-9]+(\.[0-9]+)?$/);
const receipt={format:'powerhub-cba-unparked-schema-only-semantic-proof-v1',revision:process.env.GITHUB_SHA,imageId,sourceApplicationSha256:h(source),...j('frame.json'),
 expectedDefinitionDeltas:delta.length,emptyTables:188,hookDependencies:j('deps-before.json'),workerDefaults,observedPreloadedWorkers:2,
 workerVisibleQueueAndJobsAbsent:true,networkInterfacesOnlyLoopback:true,providerHooksUnchanged:true,hosted:false,workerIsolationApproved:false,
 parkedGateWaived:false,runtimeCloneSafe:false,independentArchiveJoinStillRequired:true,hostedInstallAuthorized:false,releaseAuthorized:false};
writeFileSync(out+'/unparked-schema-proof.json',JSON.stringify(receipt,null,2)+'\n',{flag:'wx'});
console.log('PR359_CBA_UNPARKED_SCHEMA_ONLY_SEMANTIC_PASS worker_paths_absent=true empty_tables=188 hosted=false parking_gate_unchanged=true');
JS
