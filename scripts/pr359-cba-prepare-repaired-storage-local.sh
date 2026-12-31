#!/usr/bin/env bash
# Dedicated, fresh unlinked CI project only. Restore the exact independently
# verified repaired archive into default postgres (where local Storage binds).
# This is preparation, not an actual Storage authorization or release proof.
set -euo pipefail
cd "$(dirname "$0")/.."
project=pr359-cba-independent-restore
[[ $# -eq 0 && "${GITHUB_ACTIONS:-}" == true &&
 "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 &&
 "${POWERHUB_CBA_REPAIRED_STORAGE_PREP:-}" == 1 &&
 -n "${RUNNER_TEMP:-}" && "${LOCAL_PROJECT:-}" == "$RUNNER_TEMP/$project" &&
 -f "$LOCAL_PROJECT/supabase/config.toml" &&
 ! -e "$LOCAL_PROJECT/supabase/.temp/project-ref" && ! -L "$LOCAL_PROJECT/supabase/.temp/project-ref" ]] || exit 2
[[ "$(realpath "$LOCAL_PROJECT")" == "$LOCAL_PROJECT" ]]
grep -Fxq "project_id = \"$project\"" "$LOCAL_PROJECT/supabase/config.toml"
[[ -z "$(find "$LOCAL_PROJECT/supabase/migrations" -maxdepth 1 -name '*.sql' -print)" ]]
verified="$RUNNER_TEMP/cba-verified-baseline-candidate"
parked="$RUNNER_TEMP/cba-parked-schema-join"
[[ -d "$verified" && ! -L "$verified" && -d "$parked" && ! -L "$parked" ]]
(cd "$verified" && sha256sum --strict -c SHA256SUMS >/dev/null)
(cd "$parked" && sha256sum --strict -c SHA256SUMS >/dev/null)
grep -Fxq "commit=$(git rev-parse HEAD)" "$verified/manifest.txt"
grep -Fxq 'release_authorized=false' "$verified/manifest.txt"
docker_local() { docker --host unix:///var/run/docker.sock "$@"; }
name="supabase_db_$project"
container="$(docker_local inspect -f '{{.Id}}' "$name")"
[[ "$container" =~ ^[a-f0-9]{64}$ &&
 "$(docker_local inspect -f '{{.Name}}|{{.State.Running}}' "$container")" == "/$name|true" ]]
source scripts/pr359-cba-reviewed-disposable-image.sh
image="$(docker_local inspect -f '{{.Config.Image}}' "$container")"
image_id="$(docker_local inspect -f '{{.Image}}' "$container")"
cba_require_reviewed_disposable_image "$image" "$image_id"
sql() { docker_local exec -i "$container" psql -X -w -h /var/run/postgresql -U postgres -d postgres -v ON_ERROR_STOP=1 "$@"; }
local_admin() { docker_local exec -i "$container" psql -X -w -h /var/run/postgresql -U supabase_admin -d postgres -v ON_ERROR_STOP=1 -qAt "$@"; }
# Exactly the new project, no prior app schema, users, or Storage objects.
[[ "$(sql -qAt -c "SELECT current_database()='postgres' AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery()
 AND EXISTS(SELECT 1 FROM pg_namespace WHERE nspname='public' AND pg_get_userbyid(nspowner)='pg_database_owner')
 AND NOT EXISTS(SELECT 1 FROM pg_namespace WHERE nspname IN ('private','powerhub_private'))
 AND NOT EXISTS(SELECT 1 FROM pg_tables WHERE schemaname='public')
 AND to_regclass('auth.users') IS NOT NULL AND NOT EXISTS(SELECT 1 FROM auth.users) AND NOT EXISTS(SELECT 1 FROM auth.identities)
 AND NOT EXISTS(SELECT 1 FROM storage.buckets) AND NOT EXISTS(SELECT 1 FROM storage.objects);" </dev/null)" == t ]]
node --input-type=module - "$verified" "$parked" "$image_id" "$RUNNER_TEMP/cba-storage-local-fresh-preflight.json" <<'JS'
import assert from 'node:assert/strict';import {readFileSync} from 'node:fs';import {createHash} from 'node:crypto';
import {verifyPeerCatalog,verifyRepairedPackageReceipt} from './scripts/pr359-cba-verify-repaired-peer.mjs';
const [v,p,image,freshPath]=process.argv.slice(2),b=(d,n)=>readFileSync(d+'/'+n),j=(d,n)=>JSON.parse(b(d,n)),h=x=>createHash('sha256').update(x).digest('hex');
const fresh=JSON.parse(readFileSync(freshPath));assert.equal(fresh.fresh,true);assert.equal(fresh.revision,process.env.GITHUB_SHA);
const joined=j(p,'parked-schema-join-receipt.json'),receipt=j(v,'repaired-package-disposable-receipt.json');
assert.equal(joined.format,'powerhub-cba-parked-schema-join-v1');assert.equal(joined.revision,process.env.GITHUB_SHA);assert.equal(joined.imageId,image);
assert.equal(joined.hosted,false);assert.equal(joined.releaseAuthorized,false);assert.equal(joined.emptyTables,188);
for(const [key,file,dir] of [['sourceApplicationSha256','application-schema.sql',v],['sourceCatalogSha256','candidate-catalog.json',v],['archiveSha256','verified-import.sql',v],['originalCatalogSha256','parked-original-catalog.json',p],['repairedCatalogSha256','parked-repaired-catalog.json',p],['independentRepairedReceiptSha256','repaired-package-disposable-receipt.json',v],['verifiedPackageChecksumsSha256','SHA256SUMS',v],['sourcePackageChecksumsSha256','source-SHA256SUMS',v]])assert.equal(joined[key],h(b(dir,file)));
const original=j(p,'parked-original-catalog.json'),repaired=j(p,'parked-repaired-catalog.json');
const checked=verifyRepairedPackageReceipt(joined.revision,b(v,'verified-import.sql'),original,receipt);
assert.equal(checked.repairedDraftSha256,joined.draftSha256);assert.equal(checked.emptyTables,188);
assert.deepEqual(verifyPeerCatalog(original,repaired),joined.deltas);assert.deepEqual(joined.deltas,receipt.catalogDefinitionDeltas);
JS
# Must be the same local-only physical parking boundary already used by the
# verified independent runner; no replacement of the current worker gate.
[[ "$(local_admin -c "SELECT current_user='supabase_admin' AND EXISTS(SELECT 1 FROM pg_roles WHERE rolname=current_user AND rolsuper) AND EXISTS(SELECT 1 FROM pg_settings WHERE name='cron.launch_active_jobs' AND context='sighup');" </dev/null)" == t ]]
local_admin -c "ALTER SYSTEM SET cron.launch_active_jobs = 'off';" </dev/null
[[ "$(local_admin -c 'SELECT pg_reload_conf();' </dev/null)" == t ]]
for ((attempt=0; attempt<50; attempt++)); do
 if [[ "$(sql -qAt -c "SELECT current_setting('cron.launch_active_jobs',true)='off';" </dev/null)" == t ]]; then break; fi
 sleep 0.2
done
[[ "$(sql -qAt -c "SELECT current_setting('cron.launch_active_jobs',true)='off';" </dev/null)" == t ]]
bash scripts/pr359-cba-park-cron-launcher.sh "$project"
[[ "$(sql -qAt -c "SELECT current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle';" </dev/null)" == t ]]
work="$(mktemp -d "$RUNNER_TEMP/cba-repaired-storage-prep.XXXXXX")"
trap 'rm -f -- "$work/baseline-public.sql" "$work/baseline-catalog.json" "$work/import.sql" "$work/draft.sql" "$work/provider-before.json" "$work/provider-after.json" "$work/provider-components-before.json" "$work/provider-components-after.json" "$work/provider-restore-evidence.json" "$work/repaired-catalog.json" "$work/repaired-dump.sql" "$work/empty.txt"; rmdir -- "$work"' EXIT
docker_local exec "$container" pg_dump -w -h /var/run/postgresql -U postgres -d postgres \
 --schema-only --schema=public --strict-names --format=plain --no-comments --no-security-labels > "$work/baseline-public.sql"
sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$work/baseline-catalog.json"
node scripts/pr359-cba-prepare-independent-restore.mjs "$verified/application-schema.sql" "$work/baseline-public.sql" "$verified/candidate-catalog.json" "$work/baseline-catalog.json" "$work/import.sql"
# Exact existing prerequisite; never relocate conflicting installation or modify grants.
sql -qAt <<'SQL'
BEGIN;
DO $extension_prerequisite$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_namespace WHERE nspname='extensions')
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_RESTORE_EXTENSIONS_SCHEMA_MISSING'; END IF;
 IF EXISTS(SELECT 1 FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace
    WHERE e.extname='pg_trgm' AND n.nspname<>'extensions')
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_RESTORE_PG_TRGM_SCHEMA_MISMATCH'; END IF;
END $extension_prerequisite$;
CREATE EXTENSION IF NOT EXISTS pg_trgm WITH SCHEMA extensions;
DO $extension_verify$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace
     JOIN pg_opclass c ON c.opcnamespace=n.oid JOIN pg_am a ON a.oid=c.opcmethod
     WHERE e.extname='pg_trgm' AND n.nspname='extensions' AND c.opcname='gin_trgm_ops' AND a.amname='gin')
 THEN RAISE EXCEPTION 'CB_A_INDEPENDENT_RESTORE_PG_TRGM_PREREQUISITE_MISSING'; END IF;
END $extension_verify$;
COMMIT;
SQL
sql -qAt < scripts/pr359-cba-provider-fingerprint.sql > "$work/provider-before.json"
sql -qAt < scripts/pr359-cba-provider-components.sql > "$work/provider-components-before.json"
node --input-type=module - "$work" "$verified" "$parked" <<'JS'
import assert from 'node:assert/strict';import {readFileSync,writeFileSync} from 'node:fs';import {createHash} from 'node:crypto';
import {composePackageRepairs} from './scripts/pr359-cba-compose-package-repairs.mjs';
const [w,v,p]=process.argv.slice(2),h=x=>createHash('sha256').update(x).digest('hex'), archive=readFileSync(w+'/import.sql'),joined=JSON.parse(readFileSync(p+'/parked-schema-join-receipt.json'));
assert.equal(h(archive),joined.archiveSha256);assert.ok(archive.equals(readFileSync(v+'/verified-import.sql')));
const {draftSql,...receipt}=composePackageRepairs(archive,joined.archiveSha256);
assert.equal(receipt.changes.length,16);assert.equal(receipt.remainingFixtureOnlyRoutines,12);
assert.equal(h(draftSql),joined.draftSha256);
writeFileSync(w+'/draft.sql',draftSql,{flag:'wx',mode:0o600});
JS
read -r archive_sha draft_sha < <(node -e 'const j=JSON.parse(require("node:fs").readFileSync(process.argv[1]));console.log(j.archiveSha256,j.draftSha256)' "$parked/parked-schema-join-receipt.json")
python3 scripts/pr359-cba-audit-inert-import.py "$work/import.sql" "$archive_sha" --repaired "$work/draft.sql" "$draft_sha"
cat scripts/pr359-cba-import-role-observation.sql "$work/draft.sql" | sql --single-transaction -q -f -
sql -qAt < scripts/pr359-cba-provider-fingerprint.sql > "$work/provider-after.json"
sql -qAt < scripts/pr359-cba-provider-components.sql > "$work/provider-components-after.json"
cmp -s "$work/provider-components-before.json" "$work/provider-components-after.json"
node scripts/pr359-cba-provider-fingerprint.mjs "$work/provider-before.json" "$work/provider-after.json" "$work/provider-restore-evidence.json"
sql -qAt < scripts/pr359-cba-candidate-catalog.sql > "$work/repaired-catalog.json"
docker_local exec "$container" pg_dump -w -h /var/run/postgresql -U postgres -d postgres \
 --schema-only --schema=public --schema=private --schema=powerhub_private --strict-names --format=plain --no-comments --no-security-labels > "$work/repaired-dump.sql"
sql -qAt <<'SQL' > "$work/empty.txt"
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT format('SELECT %L WHERE EXISTS(SELECT 1 FROM %I.%I LIMIT 1);',n.nspname||'.'||c.relname,n.nspname,c.relname)
 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p')
 AND NOT EXISTS(SELECT 1 FROM pg_depend d WHERE d.classid='pg_class'::regclass AND d.objid=c.oid AND d.deptype='e')
\gexec
SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p')
 AND NOT EXISTS(SELECT 1 FROM pg_depend d WHERE d.classid='pg_class'::regclass AND d.objid=c.oid AND d.deptype='e');
ROLLBACK;
SQL
[[ "$(cat "$work/empty.txt")" == 188 ]]
[[ "$(sql -qAt -c "SELECT NOT EXISTS(SELECT 1 FROM auth.users) AND NOT EXISTS(SELECT 1 FROM auth.identities) AND NOT EXISTS(SELECT 1 FROM storage.buckets) AND NOT EXISTS(SELECT 1 FROM storage.objects) AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle';" </dev/null)" == t ]]
node --input-type=module - "$work" "$parked" "$RUNNER_TEMP/cba-repaired-storage-prep-evidence.json" <<'JS'
import assert from 'node:assert/strict';import {readFileSync,writeFileSync} from 'node:fs';import {schemaComparisonDigest} from './scripts/pr359-cba-compare-schema-packages.mjs';import {verifyPeerCatalog} from './scripts/pr359-cba-verify-repaired-peer.mjs';
const [w,p,out]=process.argv.slice(2),j=(d,n)=>JSON.parse(readFileSync(d+'/'+n)),joined=j(p,'parked-schema-join-receipt.json');
const observed=j(w,'repaired-catalog.json'),original=j(p,'parked-original-catalog.json');
assert.deepEqual(verifyPeerCatalog(original,observed),joined.deltas);
assert.equal(schemaComparisonDigest(readFileSync(w+'/repaired-dump.sql')),joined.repairedDumpComparisonSha256);
writeFileSync(out,JSON.stringify({format:'powerhub-cba-repaired-storage-prep-v1',revision:joined.revision,repairedDraftSha256:joined.draftSha256,repairedDefaultPostgresCatalogAndDdlVerified:true,emptyTables:188,localWorkersParked:true,providerPrerequisitesUnchanged:true,actualStorageApi:false,authorizationVerified:false,hosted:false,releaseAuthorized:false})+'\n',{flag:'wx',mode:0o600});
JS
echo PR359_CBA_REPAIRED_STORAGE_DEFAULT_POSTGRES_PREP_PASS actual_storage_api=false hosted=false release_authorized=false
