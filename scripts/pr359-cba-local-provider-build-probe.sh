#!/usr/bin/env bash
# A separate, disposable CI job. Never links or accesses a Supabase project.
set -euo pipefail
[[ $# -eq 0 && "${GITHUB_ACTIONS:-}" == true &&
 "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 &&
 -n "${RUNNER_TEMP:-}" ]] || exit 2
project=pr359-cba-independent-restore
build=17.12.0.012
name="supabase_db_$project"
[[ "${LOCAL_PROJECT:-}" == "$RUNNER_TEMP/$project" &&
 -f "$LOCAL_PROJECT/supabase/config.toml" &&
 ! -e "$LOCAL_PROJECT/supabase/.temp/project-ref" &&
 ! -L "$LOCAL_PROJECT/supabase/.temp/project-ref" ]]
grep -Fxq "project_id = \"$project\"" "$LOCAL_PROJECT/supabase/config.toml"
[[ -z "$(find "$LOCAL_PROJECT/supabase/migrations" -maxdepth 1 -name '*.sql' -print)" ]]
docker_local() { docker --host unix:///var/run/docker.sock "$@"; }
if docker_local inspect "$name" >/dev/null 2>&1; then exit 2; fi
(
 cd "$LOCAL_PROJECT"
 mkdir -p supabase/.temp
 test ! -e supabase/.temp/postgres-version
 test ! -L supabase/.temp/postgres-version
 printf '%s\n' "$build" > supabase/.temp/postgres-version
 # Do not echo CLI output: startup may print disposable API keys.
 umask 077
 start_log="$RUNNER_TEMP/cba-provider-build-start.log"
 if supabase start --exclude studio,logflare,vector > "$start_log" 2>&1; then
   :
 else
   code=$?
   reason=unclassified
   if grep -Eqi 'address already in use|port is already allocated' "$start_log"; then
     reason=local_port_conflict
   elif grep -Eqi 'TOOMANYREQUESTS|Data limit exceeded|failed to pull|pull access denied|manifest unknown|failed to resolve reference' "$start_log"; then
     reason=image_fetch
   elif grep -Eqi 'unhealthy|health check|healthcheck|waiting for services to become healthy' "$start_log"; then
     reason=local_service_health
   elif grep -Eqi 'context deadline exceeded|i/o timeout|TLS handshake timeout' "$start_log"; then
     reason=startup_timeout
   fi
   printf 'CB_A_PROVIDER_BUILD_START_FAILED reason=%s exit=%d; raw log withheld\n' "$reason" "$code" >&2
   exit "$code"
 fi
)
source scripts/pr359-cba-reviewed-disposable-image.sh
id="$(docker_local inspect -f '{{.Id}}' "$name")"
image="$(docker_local inspect -f '{{.Config.Image}}' "$name")"
image_id="$(docker_local inspect -f '{{.Image}}' "$name")"
[[ "$id" =~ ^[a-f0-9]{64}$ && "$image_id" =~ ^sha256:[a-f0-9]{64}$ &&
 "$(docker_local inspect -f '{{.Name}}|{{.State.Running}}' "$id")" == "/$name|true" ]]
cba_require_reviewed_disposable_image "$image" "$image_id"
sql() { docker_local exec -i "$id" psql -X -w -h /var/run/postgresql -U postgres -d postgres -v ON_ERROR_STOP=1 -qAt "$@"; }
[[ "$(sql -c "SELECT current_database()='postgres' AND current_user='postgres' AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery() AND current_setting('server_version_num')='170012' AND to_regclass('public.tenants') IS NULL AND NOT EXISTS(SELECT FROM auth.users);" </dev/null)" == t ]]
out="$RUNNER_TEMP/cba-disposable-provider-build"
mkdir -m 700 "$out"
sql < scripts/pr359-cba-managed-ddl-hooks.sql > "$out/managed-ddl-hooks.json"
sql < scripts/pr359-cba-pg-net-hook-shape.sql > "$out/pg-net-hook-shape.json"
sql < scripts/pr359-cba-provider-fingerprint.sql > "$out/provider-fingerprint.json"
sql < scripts/pr359-cba-pgcrypto-custody.sql > "$out/pgcrypto-custody.json"
sql < supabase/tests/pr359_cba_local_provider_ddl_sample.sql > "$out/ddl-sample.json"
sql < scripts/pr359-cba-managed-ddl-hooks.sql > "$out/managed-ddl-hooks-after.json"
sql < scripts/pr359-cba-pg-net-hook-shape.sql > "$out/pg-net-hook-shape-after.json"
node --input-type=module - "$out" "$build" "$image_id" <<'JS'
import assert from "node:assert/strict";
import {readFileSync,writeFileSync} from "node:fs";
const [out,build,imageId]=process.argv.slice(2);
const load=n=>JSON.parse(readFileSync(out+"/"+n,"utf8"));
const before=load("managed-ddl-hooks.json"), after=load("managed-ddl-hooks-after.json");
const provider=load("provider-fingerprint.json"), sample=load("ddl-sample.json");
assert.deepEqual(before.hooks,after.hooks);
const netHook=load("pg-net-hook-shape.json");
assert.deepEqual(netHook, load("pg-net-hook-shape-after.json"));
assert.equal(netHook.format,"powerhub-pg-net-hook-shape-v1");
assert.equal(netHook.hook.evtname,"issue_pg_net_access");
assert.equal(netHook.hook.evtevent,"ddl_command_end");
assert.deepEqual([...netHook.hook.evttags].sort(),["ALTER EXTENSION","CREATE EXTENSION"]);
assert.match(netHook.hook.body_digest,/^[a-f0-9]{64}$/);
// Lexical shape is diagnostic only, not behavior or hosted approval.
for(const x of [before,after])assert.equal(x.targetAppAbsent,true);
for(const k of ["extensions","networkQueueRelation","cronJobsRelation"])assert.deepEqual(before.workers[k],after.workers[k]);
assert.equal(provider.postgresMajor,17);
assert.equal(sample.trigramVersion,"1.6");
assert.equal(sample.trigramGinVerified,true);
assert.equal(sample.workerExtensionsOrRelationsCreated,false);
for(const k of ["rolledBack","sampleChecksPassed"])assert.equal(sample[k],true);
writeFileSync(out+"/receipt.json",JSON.stringify({format:"powerhub-cba-local-provider-build-probe-v1",
 revision:process.env.GITHUB_SHA,build,imageId,hosted:false,hostedCompatibilityApproved:false,hostedInstallAuthorized:false},null,2)+"\n");
console.log("PR359_CBA_LOCAL_PROVIDER_BUILD_DDL_PASS build="+build+" hosted=false");
JS
