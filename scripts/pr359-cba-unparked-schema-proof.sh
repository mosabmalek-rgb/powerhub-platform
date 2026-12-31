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
# Exact Supabase CLI v3.5.0 names and ownership labels (docker-ids.ts).
# Terminal disposable-only probe: gracefully drain known sibling clients
# before disconnecting the DB. Never stop the DB or its background workers.
[[ ${#nets[@]} == 1 && ${nets[0]} == "supabase_network_$project" ]]
network="${nets[0]}"
net_info="$(docker_local network inspect -f '{{.Name}}|{{.Id}}|{{.Driver}}|{{.Scope}}|{{index .Labels "com.supabase.cli.project"}}' "$network")"
IFS='|' read -r net_name net_id driver scope net_project <<< "$net_info"
[[ "$net_name" == "$network" && "$net_id" =~ ^[a-f0-9]{64}$ && "$driver" == bridge && "$scope" == local && "$net_project" == "$project" ]]
expected_workdir="$(realpath -e "$LOCAL_PROJECT")"
[[ "$expected_workdir" == "$LOCAL_PROJECT" ]]
member_list(){ docker_local network inspect -f '{{range $id,$member := .Containers}}{{println $id}}{{end}}' "$net_id" | sed '/^$/d' | LC_ALL=C sort; }
project_running(){ docker_local ps --quiet --no-trunc --filter "label=com.supabase.cli.project=$project" | sed '/^$/d' | LC_ALL=C sort; }
raw_members="$(member_list)"; raw_running="$(project_running)"
[[ -n "$raw_members" && "$raw_members" == "$raw_running" ]]
mapfile -t members <<< "$raw_members"
siblings=(); saw_db=false
for cid in "${members[@]}"; do
  [[ "$cid" =~ ^[a-f0-9]{64}$ ]]
  details="$(docker_local inspect -f '{{.Id}}|{{.Name}}|{{.State.Running}}|{{.HostConfig.Privileged}}|{{index .Config.Labels "com.supabase.cli.project"}}|{{index .Config.Labels "com.supabase.cli.workdir"}}' "$cid")"
  IFS='|' read -r observed cn running privileged cp cwd <<< "$details"
  [[ "$observed" == "$cid" && "$running" == true && "$privileged" == false && "$cp" == "$project" && "$cwd" == "$expected_workdir" ]]
  [[ "$(docker_local inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{printf "%s|%s\n" $k $v.NetworkID}}{{end}}' "$cid")" == "$network|$net_id" ]]
  if [[ "$cid" == "$id" ]]; then
    [[ "$cn" == "/supabase_db_$project" && "$saw_db" == false ]]; saw_db=true; continue
  fi
  [[ "$cn" =~ ^/supabase_(kong|auth|inbucket|realtime|rest|storage|imgproxy|pg_meta|studio|edge_runtime|analytics|vector|pooler)_${project}$ ]]
  siblings+=("$cid")
done
[[ "$saw_db" == true && ${#siblings[@]} -gt 0 ]]
[[ "$(member_list)" == "$raw_members" && "$(project_running)" == "$raw_running" ]]
docker_local stop --timeout 15 "${siblings[@]}" >/dev/null
for cid in "${siblings[@]}"; do [[ "$(docker_local inspect -f '{{.Id}}|{{.State.Running}}' "$cid")" == "$cid|false" ]]; done
[[ "$(project_running)" == "$id" && "$(docker_local inspect -f '{{.Id}}|{{.Name}}|{{.State.Running}}' "$id")" == "$id|/$name|true" ]]
drain_sql="SELECT pg_has_role(current_user,'pg_read_all_stats','USAGE') AND NOT EXISTS(SELECT FROM pg_stat_activity WHERE backend_type='client backend' AND client_addr IS NOT NULL);"
drained=false
for ((i=0;i<120;i++)); do
  if [[ "$(docker_local exec -i "$id" psql -X -w -h /var/run/postgresql -U postgres -d postgres -v ON_ERROR_STOP=1 -qAt -c "$drain_sql" </dev/null)" == t ]]; then drained=true; break; fi
  sleep .5
done
[[ "$drained" == true ]] || { echo CBA_UNPARKED_TCP_DRAIN_DENIED >&2; exit 1; }
[[ "$(member_list)" == "$id" && "$(project_running)" == "$id" ]]
echo 'PR359_CBA_UNPARKED_DISPOSABLE_CLIENT_DRAIN_PASS zero_tcp=true db_workers_unchanged=true'
docker_local network disconnect --force "$net_id" "$id"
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
DECLARE failed text[];
BEGIN
 SELECT array_remove(ARRAY[
 CASE WHEN current_database()<>'postgres' THEN 'database' END,
 CASE WHEN current_user<>'postgres' THEN 'current_user' END,
 CASE WHEN session_user<>current_user THEN 'session_user' END,
 CASE WHEN inet_server_addr() IS NOT NULL THEN 'server_socket' END,
 CASE WHEN pg_is_in_recovery() THEN 'recovery' END,
 CASE WHEN current_setting('server_version_num')<>'170012' THEN 'version' END,
 CASE WHEN current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'on' THEN 'cron_launch_active_jobs' END,
 CASE WHEN current_setting('cron.database_name',true) IS DISTINCT FROM 'postgres' THEN 'cron_database_name' END,
 CASE WHEN current_setting('pg_net.database_name',true) IS DISTINCT FROM 'postgres' THEN 'pg_net_database_name' END,
 CASE WHEN EXISTS(SELECT FROM pg_roles WHERE rolname=current_user AND (rolsuper OR NOT rolbypassrls)) THEN 'postgres_role_flags' END,
 CASE WHEN EXISTS(SELECT FROM pg_extension WHERE extname IN ('pg_cron','pg_net')) THEN 'worker_extensions' END,
 CASE WHEN to_regnamespace('cron') IS NOT NULL THEN 'cron_namespace' END,
 CASE WHEN to_regnamespace('net') IS NOT NULL THEN 'net_namespace' END,
 CASE WHEN to_regclass('cron.job') IS NOT NULL THEN 'cron_job_relation' END,
 CASE WHEN to_regclass('cron.job_run_details') IS NOT NULL THEN 'cron_run_relation' END,
 CASE WHEN to_regclass('net.http_request_queue') IS NOT NULL THEN 'net_queue_relation' END,
 CASE WHEN to_regclass('net._http_response') IS NOT NULL THEN 'net_response_relation' END,
 CASE WHEN EXISTS(SELECT FROM pg_stat_activity WHERE backend_type='client backend' AND client_addr IS NOT NULL) THEN 'tcp_client_remaining' END,
 CASE WHEN EXISTS(SELECT FROM pg_prepared_xacts) THEN 'prepared_transactions' END,
 CASE WHEN EXISTS(SELECT FROM auth.users) THEN 'auth_users' END,
 CASE WHEN EXISTS(SELECT FROM storage.buckets) THEN 'storage_buckets' END,
 CASE WHEN (SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() AND backend_type='pg_cron launcher')<>1 THEN 'cron_launcher_count' END,
 CASE WHEN (SELECT count(*) FROM pg_stat_activity WHERE datname=current_database() AND backend_type='pg_net 0.20.4 worker')<>1 THEN 'pg_net_worker_count' END,
 CASE WHEN EXISTS(SELECT FROM pg_stat_activity WHERE backend_type ILIKE '%cron%' AND backend_type<>'pg_cron launcher') THEN 'extra_cron_worker' END
 ]::text[],NULL) INTO failed;
 IF cardinality(failed)>0 THEN RAISE EXCEPTION 'CBA_UNPARKED_SEMANTIC_BOUNDARY_DENIED' USING DETAIL=array_to_string(failed,','); END IF;
END $inert$;
SQL
for ((i=0;i<240;i++)); do [[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT FROM pg_stat_activity WHERE backend_type='client backend' AND client_addr IS NOT NULL);" </dev/null)" == t ]] && break; sleep .25; done
sql -qAt -c "SELECT jsonb_build_object('cronLaunch',current_setting('cron.launch_active_jobs',true)='on','cronDb',current_setting('cron.database_name',true)='postgres','netDb',current_setting('pg_net.database_name',true)='postgres','roleSuper',(SELECT rolsuper FROM pg_roles WHERE rolname=current_user),'roleBypass',(SELECT rolbypassrls FROM pg_roles WHERE rolname=current_user),'statsMember',pg_has_role(current_user,'pg_read_all_stats','MEMBER'),'tcpCount',(SELECT count(*) FROM pg_stat_activity WHERE backend_type='client backend' AND client_addr IS NOT NULL),'workers',(SELECT coalesce(jsonb_agg(jsonb_build_object('cronType',backend_type='pg_cron launcher','cronApp',application_name='pg_cron launcher','netType',backend_type='pg_net 0.20.4 worker','netApp',application_name='pg_net 0.20.4 worker','targetDb',datname=current_database())), '[]'::jsonb) FROM pg_stat_activity WHERE coalesce(backend_type,'')~*'(cron|pg_net)' OR coalesce(application_name,'')~*'^pg[_ -]?(cron|net)'))" </dev/null | tee "$RUNNER_TEMP/cba-disposable-provider-build/unparked-guard-diagnostics.json"
sql -q -f - < "$work/guard.sql"
[[ "$(sql -qAt -c "SELECT to_regnamespace('private') IS NULL AND to_regnamespace('powerhub_private') IS NULL AND NOT EXISTS(SELECT FROM pg_tables WHERE schemaname IN ('public','private','powerhub_private')) AND NOT EXISTS(SELECT FROM pg_extension WHERE extname='pg_trgm');" </dev/null)" == t ]]
sql -qAt -c "SELECT jsonb_object_agg(name,default_version ORDER BY name) FROM pg_available_extensions WHERE name IN ('pg_cron','pg_net');" </dev/null > "$work/worker-defaults.json"
docker_local exec "$id" pg_dump -w -h /var/run/postgresql -U postgres -d postgres --schema-only --schema=public --strict-names --format=plain --no-comments --no-security-labels > "$work/baseline-public.sql"
sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$work/baseline-catalog.json"
node scripts/pr359-cba-prepare-independent-restore.mjs "$package/application-schema.sql" "$work/baseline-public.sql" "$package/candidate-catalog.json" "$work/baseline-catalog.json" "$work/import.sql"
node --input-type=module - "$work" <<'JS'
import assert from 'node:assert/strict';import {readFileSync,writeFileSync} from 'node:fs';import {createHash} from 'node:crypto';import {composePackageRepairs} from './scripts/pr359-cba-compose-package-repairs.mjs';
const w=process.argv[2],b=readFileSync(w+'/import.sql');const {draftSql,...receipt}=composePackageRepairs(b,createHash('sha256').update(b).digest('hex'));
assert.equal(receipt.changes.length,16);assert.equal(receipt.remainingFixtureOnlyRoutines,12);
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
const review=load('docs/security/pr359-cba-unparked-local-net-hook-review-20261231.json');
assert.equal(actual.version,170012);assert.equal(actual.targetAppAbsent,true);assert.deepEqual(actual.workers,{cronJobsRelation:false,networkQueueRelation:false,extensions:[],targetWorkerCount:2});
assert.equal(actual.hooks.length,6);assert.deepEqual(actual.hooks.filter(x=>x.evtname!=='issue_pg_net_access'),expected.filter(x=>x.evtname!=='issue_pg_net_access'));
assert.equal(review.localDefinitionApprovedForSeparateDisposableProbeOnly,true);assert.equal(review.hostedWorkerIsolationApproved,false);
assert.deepEqual(actual.hooks.find(x=>x.evtname==='issue_pg_net_access'),review.local.metadata);
assert.deepEqual(expected.find(x=>x.evtname==='issue_pg_net_access'),review.hostedReviewed.metadata);
const {createHash}=await import('node:crypto');assert.equal(createHash('sha256').update(review.local.body,'utf8').digest('hex'),review.local.bodySha256);
assert.equal(review.local.bodySha256,'6643547db9e172d225b347cc5473776165a91c2ae6d346c51bf90be143250c19');
assert.equal(review.local.definitionSha256,'159e0cf1781d6487641862d1b91ba1cf9e83fb7a3ca888c7fabf5de783c4c68e');
JS
# Full exact disposable body review is pinned in the repository: all
# grant/alter/revoke statements are in the single pg_net extension-event branch.
# This is a different definition from the hosted reviewed release hook.
[[ "$(sql -qAt <<'SQL'
SELECT encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')='6643547db9e172d225b347cc5473776165a91c2ae6d346c51bf90be143250c19'
 AND encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex')='159e0cf1781d6487641862d1b91ba1cf9e83fb7a3ca888c7fabf5de783c4c68e'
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
# First prove the entire repaired DDL can be exercised and undone in a
# single bounded disposable session. The reviewed archive itself stays
# byte-exact; only its four zero-valued timeout settings are replaced in
# this independent rollback copy. Do not expose a hosted execution path.
python3 scripts/pr359-cba-audit-inert-import.py "$work/draft.sql" "$repaired_sha" --bounded-rollback-output "$work/rollback-draft.sql" > "$work/rollback-prelude.json"
python3 - "$work" <<'PY'
from pathlib import Path
import sys
raw=Path('scripts/pr359-cba-candidate-catalog.sql').read_bytes()
begin=b'BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;\n'
end=b'COMMIT;'
assert raw.count(begin)==1 and raw.rstrip().endswith(end) and raw.count(end)==1
body=raw.replace(begin,b'',1).rstrip()[:-len(end)]
assert b'BEGIN TRANSACTION' not in body and b'COMMIT;' not in body and b'ROLLBACK;' not in body
Path(sys.argv[1]+'/catalog-projection.sql').write_bytes(body+b'\n')
PY
sql -qAt < scripts/pr359-cba-provider-fingerprint.sql > "$work/rollback-provider-before.json"
{
  echo 'BEGIN; SET LOCAL statement_timeout = '\''120s'\''; SET LOCAL lock_timeout = '\''5s'\''; SET LOCAL idle_in_transaction_session_timeout = '\''60s'\''; SET LOCAL transaction_timeout = '\''180s'\'';';
  cat "$work/guard.sql"
  echo 'CREATE EXTENSION pg_trgm WITH SCHEMA extensions VERSION '\''1.6'\'';'
  cat "$work/rollback-draft.sql" "$work/guard.sql"
  cat <<'SQL'
SET LOCAL search_path=pg_catalog,pg_temp;
DO $rollback_boundary$
DECLARE r record; occupied boolean; seen int:=0;
BEGIN
 IF NOT EXISTS(SELECT FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace WHERE e.extname='pg_trgm' AND e.extversion='1.6' AND n.nspname='extensions') THEN RAISE EXCEPTION 'CBA_ROLLBACK_TRGM_DRIFT'; END IF;
 FOR r IN SELECT n.nspname,c.relname FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p') AND NOT EXISTS(SELECT FROM pg_depend d WHERE d.classid='pg_class'::regclass AND d.objid=c.oid AND d.deptype='e') LOOP
  EXECUTE format('SELECT EXISTS(SELECT 1 FROM %I.%I LIMIT 1)',r.nspname,r.relname) INTO occupied;
  IF occupied IS DISTINCT FROM false THEN RAISE EXCEPTION 'CBA_ROLLBACK_NONEMPTY_TABLE'; END IF;
  seen:=seen+1;
 END LOOP;
 IF seen<>188 THEN RAISE EXCEPTION 'CBA_ROLLBACK_TABLE_COUNT_DRIFT'; END IF;
END $rollback_boundary$;
SQL
  cat "$work/catalog-projection.sql"
  echo 'ROLLBACK;'
  echo "SELECT 'CBA_ROLLBACK_SESSION_COMPLETE';"
} | sql -qAt -f - > "$work/rollback-session.txt"
[[ "$(grep -Fxc CBA_ROLLBACK_SESSION_COMPLETE "$work/rollback-session.txt")" == 1 ]]
grep '^{' "$work/rollback-session.txt" > "$work/rollback-repaired-catalog.json"
[[ "$(wc -l < "$work/rollback-repaired-catalog.json")" == 1 ]]
sql -q -f - < "$work/guard.sql"
[[ "$(sql -qAt -c "SELECT to_regnamespace('private') IS NULL AND to_regnamespace('powerhub_private') IS NULL AND NOT EXISTS(SELECT FROM pg_tables WHERE schemaname IN ('public','private','powerhub_private')) AND NOT EXISTS(SELECT FROM pg_extension WHERE extname='pg_trgm');" </dev/null)" == t ]]
sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$work/rollback-after-catalog.json"
cmp -s "$work/baseline-catalog.json" "$work/rollback-after-catalog.json"
sql -qAt < scripts/pr359-cba-managed-ddl-hooks.sql | cmp -s "$work/hooks-before.json" -
sql -qAt < "$work/deps.sql" | cmp -s "$work/deps-before.json" -
sql -qAt < scripts/pr359-cba-provider-fingerprint.sql | cmp -s "$work/rollback-provider-before.json" -
no_egress
echo 'PR359_CBA_DISPOSABLE_FULL_SCHEMA_ROLLBACK_PASS full_ddl=true empty_tables=188 baseline_catalog_identical=true hooks_unchanged=true provider_unchanged=true hosted=false'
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
import {composePackageRepairs} from './scripts/pr359-cba-compose-package-repairs.mjs';
import {schemaComparisonDigest} from './scripts/pr359-cba-compare-schema-packages.mjs';
const [w,p,out,imageId]=process.argv.slice(2),j=n=>JSON.parse(readFileSync(w+'/'+n)),h=b=>createHash('sha256').update(b).digest('hex');
const before=j('hooks-before.json'),after=j('hooks-after.json');assert.equal(after.targetAppAbsent,false);assert.deepEqual(before.hooks,after.hooks);assert.deepEqual(before.workers,after.workers);
const source=readFileSync(p+'/application-schema.sql'),expected=composePackageRepairs(source,h(source));
assert.deepEqual(expected.changes,j('composition.json').changes);
// Do not compare the historical extraction's raw graph to a newly
// restored peer. The correct baseline is the same-revision parked original,
// independently restored and published by the strict neighboring job.
const observedCatalog=readFileSync(w+'/repaired-catalog.json');
const rollbackCatalog=readFileSync(w+'/rollback-repaired-catalog.json');
const rollbackBefore=h(readFileSync(w+'/baseline-catalog.json')),rollbackAfter=h(readFileSync(w+'/rollback-after-catalog.json'));
assert.equal(rollbackBefore,rollbackAfter);const rollbackPrelude=j('rollback-prelude.json');
assert.equal(rollbackPrelude.draft_sha256,j('frame.json').draft_sha256);assert.equal(rollbackPrelude.only_four_prelude_settings_changed,true);
const actualDump=schemaComparisonDigest(readFileSync(w+'/repaired-dump.sql'));
assert.equal(actualDump,schemaComparisonDigest(Buffer.from(expected.draftSql)));
const workerDefaults=j('worker-defaults.json');assert.deepEqual(Object.keys(workerDefaults).sort(),['pg_cron','pg_net']);assert.equal(workerDefaults.pg_net,'0.20.4');assert.match(workerDefaults.pg_cron,/^[0-9]+\.[0-9]+(\.[0-9]+)?$/);
const receipt={format:'powerhub-cba-unparked-schema-observation-v1',revision:process.env.GITHUB_SHA,imageId,sourceApplicationSha256:h(source),...j('frame.json'),
 expectedDefinitionDeltaCount:16,sourceCatalogSha256:h(readFileSync(p+'/candidate-catalog.json')),sourcePackageChecksumsSha256:h(readFileSync(p+'/SHA256SUMS')),
 observedCatalogSha256:h(observedCatalog),repairedDumpComparisonSha256:actualDump,independentCatalogParityVerified:false,emptyTables:188,hookDependencies:j('deps-before.json'),workerDefaults,observedPreloadedWorkers:2,
 rollbackRehearsal:{scope:'disposable-only',baselineBeforeSha256:rollbackBefore,baselineAfterSha256:rollbackAfter,stagedCatalogSha256:h(rollbackCatalog),prelude:rollbackPrelude,committed:false,hosted:false},
 workerVisibleQueueAndJobsAbsent:true,networkInterfacesOnlyLoopback:true,providerHooksUnchanged:true,disposableClientsDrained:true,
 localNetHookBodySha256:'6643547db9e172d225b347cc5473776165a91c2ae6d346c51bf90be143250c19',
 localNetHookDefinitionSha256:'159e0cf1781d6487641862d1b91ba1cf9e83fb7a3ca888c7fabf5de783c4c68e',
 hosted:false,workerIsolationApproved:false,
 parkedGateWaived:false,runtimeCloneSafe:false,independentArchiveJoinStillRequired:true,hostedInstallAuthorized:false,releaseAuthorized:false};
writeFileSync(out+'/unparked-repaired-catalog.json',observedCatalog,{flag:'wx',mode:0o600});
writeFileSync(out+'/rollback-repaired-catalog.json',rollbackCatalog,{flag:'wx',mode:0o600});
writeFileSync(out+'/unparked-schema-proof.json',JSON.stringify(receipt,null,2)+'\n',{flag:'wx'});
console.log('PR359_CBA_UNPARKED_SCHEMA_OBSERVATION_PASS worker_paths_absent=true empty_tables=188 independent_catalog_join_pending=true hosted=false parking_gate_unchanged=true');
JS
(cd "$RUNNER_TEMP/cba-disposable-provider-build" && sha256sum unparked-repaired-catalog.json rollback-repaired-catalog.json unparked-schema-proof.json > unparked-SHA256SUMS && sha256sum --strict -c unparked-SHA256SUMS)
