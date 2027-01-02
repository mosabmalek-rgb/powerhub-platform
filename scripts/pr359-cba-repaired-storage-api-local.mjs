// Dedicated repaired-default-postgres, actual local Storage API authorization
// test. Synthetic identities/bytes only; not app-route or hosted acceptance.
import fs from "node:fs";
import path from "node:path";
import { createHash, randomBytes } from "node:crypto";
import { isDeepStrictEqual } from "node:util";
import { managedFeatureSource } from "./pr359-cba-managed-feature-source.mjs";
import { verifyPeerCatalog } from "./pr359-cba-verify-repaired-peer.mjs";
import { verifyLocalStorageRuntime, bindLocalStorageSdk, refreshVerifiedLocalAuthPool } from "./pr359-cba-local-storage-binding.mjs";

const temp = process.env.RUNNER_TEMP || "";
const revision = process.env.GITHUB_SHA || "";
const out = path.join(temp, "cba-repaired-storage-api-evidence.json");
const base = { format: "powerhub-cba-repaired-storage-api-v1", revision, syntheticOnly: true,
  protectedAppRead: false, hosted: false, semanticOperationalAcceptance: false, releaseAuthorized: false };
const read = p => fs.readFileSync(p, "utf8");
const json = v => JSON.parse(v);
const require = value => { if (!value) throw Error("guard"); };
const sha = value => createHash("sha256").update(Buffer.from(value)).digest("hex");
let stage = "scope", attempted = false;
const guardDiagnostics = {};
const authDiagnostics = {};
const custodyDiagnostics = {};
let diagnosticSql, custodyParams;

async function main() {
  require(process.env.POWERHUB_CBA_REPAIRED_STORAGE_PREP === "1");
  const binding = verifyLocalStorageRuntime({ onStage: value => { stage = value; }, guardDiagnostics });
  const { sql } = binding;
  stage = "repaired-preparation";
  const prep = json(read(path.join(temp, "cba-repaired-storage-prep-evidence.json")));
  const parked = path.join(temp, "cba-parked-schema-join");
  const verified = path.join(temp, "cba-verified-baseline-candidate");
  const join = json(read(path.join(parked, "parked-schema-join-receipt.json")));
  require(prep.format === "powerhub-cba-repaired-storage-prep-v1" &&
    prep.revision === revision && join.revision === revision && prep.repairedDraftSha256 === join.draftSha256 &&
    prep.repairedDefaultPostgresCatalogAndDdlVerified === true && prep.emptyTables === 188 &&
    prep.localWorkersParked === true && prep.providerPrerequisitesUnchanged === true &&
    prep.actualStorageApi === false && prep.authorizationVerified === false &&
    prep.hosted === false && prep.releaseAuthorized === false);
  const beforeCatalog = json(sql(read("scripts/pr359-cba-candidate-catalog.sql")));
  require(isDeepStrictEqual(verifyPeerCatalog(json(read(path.join(parked, "parked-original-catalog.json"))), beforeCatalog), join.deltas));
  require(sql(`SELECT current_database()='postgres' AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery()
    AND current_setting('cron.launch_active_jobs',true)='off'
    AND current_setting('cron.database_name',true)='pr359_cba_cron_idle'
    AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle'
    AND NOT EXISTS(SELECT FROM auth.users) AND NOT EXISTS(SELECT FROM public.users)
    AND NOT EXISTS(SELECT FROM public.tenants) AND NOT EXISTS(SELECT FROM storage.buckets)
    AND NOT EXISTS(SELECT FROM storage.objects) AND NOT EXISTS(SELECT FROM pg_policy WHERE polrelid IN ('storage.objects'::regclass,'realtime.messages'::regclass));`) === "t");

  stage = "reference-seed";
  attempted = true;
  const seed = read(path.join(verified, "reference-seed-candidate.json"));
  require(seed.length < 100000);
  sql(read(path.join(verified, "reference-seed-install-local.sql")), ["-v", "cba_reference_seed_json=" + seed]);
  const projection = "CREATE TEMP VIEW cba_reference_seed_observed AS\n" +
    read("scripts/pr359-cba-reference-seed-payload.sql") +
    "\nBEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\nSELECT payload FROM pg_temp.cba_reference_seed_observed;\nCOMMIT;\n";
  require(isDeepStrictEqual(json(sql(projection)), json(seed)));
  require(sql("SELECT NOT EXISTS(SELECT FROM auth.users) AND NOT EXISTS(SELECT FROM public.users) AND NOT EXISTS(SELECT FROM public.tenants);") === "t");

  stage = "local-api";
  const { api, anonKey } = bindLocalStorageSdk(binding, value => { stage = value; }, true);
  const { supabaseAdmin } = await import("../server/supabase-admin.ts");
  const { storagePutPrivate, STORAGE_BUCKET } = await import("../server/storage.ts");
  const { createClient } = await import("@supabase/supabase-js");
  const admin = supabaseAdmin();
  const source = managedFeatureSource(), bucket = source.receipt.bucket;
  require(bucket.name === STORAGE_BUCKET && STORAGE_BUCKET === "powerhub-private" &&
    bucket.public === false && bucket.size === 10485760 &&
    isDeepStrictEqual(bucket.mimes, ["image/jpeg", "image/png", "image/webp", "application/pdf"]));

  stage = "private-bucket";
  const created = await admin.storage.createBucket(bucket.name, {
    public: false, fileSizeLimit: bucket.size, allowedMimeTypes: bucket.mimes,
  });
  require(!created.error);
  const metadata = () => json(sql(`SELECT jsonb_agg(jsonb_build_array(c.oid,c.relowner,c.relrowsecurity,c.relforcerowsecurity,c.relacl) ORDER BY c.oid)
    FROM pg_class c WHERE c.oid IN ('storage.objects'::regclass,'realtime.messages'::regclass,'storage.buckets'::regclass);`));
  const providerBefore = metadata();

  stage = "policy-only-install";
  // Independently guard this fresh dedicated test target. Do not alter the
  // historical rollback fixture's peer-name guard or transaction boundaries.
  const scope = `BEGIN; SET LOCAL lock_timeout='5s'; SET LOCAL statement_timeout='20s';
DO $scope$
BEGIN
 IF current_database()<>'postgres' OR current_user<>'postgres' OR session_user<>current_user OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR EXISTS(SELECT FROM public.tenants) OR EXISTS(SELECT FROM public.users) OR EXISTS(SELECT FROM auth.users)
 OR EXISTS(SELECT FROM storage.objects) OR (SELECT count(*) FROM storage.buckets)<>1
 OR (SELECT count(*) FROM storage.buckets WHERE id='powerhub-private' AND NOT public AND file_size_limit=10485760)<>1
 OR EXISTS(SELECT FROM pg_policy WHERE polrelid IN ('storage.objects'::regclass,'realtime.messages'::regclass))
 OR NOT EXISTS(SELECT FROM pg_class WHERE oid='storage.objects'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)='supabase_storage_admin')
 OR NOT EXISTS(SELECT FROM pg_class WHERE oid='realtime.messages'::regclass AND relrowsecurity AND pg_get_userbyid(relowner)='supabase_realtime_admin')
 OR EXISTS(SELECT FROM pg_trigger WHERE tgrelid='auth.users'::regclass AND tgname='on_auth_user_created_powerhub')
 THEN RAISE EXCEPTION 'CB_A_REPAIRED_STORAGE_API_POLICY_SCOPE'; END IF;
END $scope$;
`;
  const before = read("supabase/tests/pr359_cba_managed_feature_rollback_before.sql").split("CREATE TEMP TABLE cba_managed_before");
  const after = read("supabase/tests/pr359_cba_managed_feature_rls_alternative_after.sql").split("\nROLLBACK;\n");
  require(before.length === 2 && after.length === 2 && after[0].includes("END $proof$;"));
  const snapshot = "CREATE TEMP TABLE cba_managed_before" + before[1];
  const policySql = source.rlsAlternativePolicySql;
  require(source.rlsAlternativeSql.endsWith(policySql) &&
    [...policySql.matchAll(/^CREATE POLICY/igm)].length === 11 &&
    !/^\s*(?:INSERT INTO|DELETE FROM|UPDATE|GRANT|REVOKE|ALTER|DROP|CREATE TRIGGER)\b/im.test(policySql));
  sql(scope + snapshot + "\n" + policySql + "\n" + after[0] + "\nCOMMIT;\n");
  require(isDeepStrictEqual(metadata(), providerBefore));

  // The dedicated prep restarted PostgreSQL when parking its workers. Reuse
  // the existing independently proved local GoTrue pool refresh before the
  // very first Auth mutation; never retry an ambiguous user creation.
  diagnosticSql = sql;
  refreshVerifiedLocalAuthPool(binding, value => { stage = value; }, guardDiagnostics);
  stage = "synthetic-auth-health";
  let ready = false;
  for (let attempt = 0; attempt < 20; attempt++) {
    authDiagnostics.healthAttempts = attempt + 1;
    try {
      const health = await fetch(api.origin + "/auth/v1/health", { headers: { apikey: anonKey }, redirect:"error", signal:AbortSignal.timeout(2000) });
      authDiagnostics.healthStatus = health.status;
      ready = health.ok;
    } catch { authDiagnostics.healthStatus = null; }
    if (ready) break;
    await new Promise(resolve => setTimeout(resolve, 500));
  }
  require(ready);
  const localClient = () => createClient(api.origin, anonKey, { auth: {
    persistSession: false, autoRefreshToken: false, detectSessionInUrl: false,
  } });
  const allowedAuthCodes = new Set(["unexpected_failure", "email_address_invalid", "invalid_credentials", "user_already_exists", "over_request_rate_limit", "request_timeout", "email_not_confirmed", "validation_failed", "database_error"]);
  const sdkDiagnostic = error => ({ status: Number.isInteger(error?.status) && error.status >= 100 && error.status <= 599 ? error.status : null,
    code: error ? (allowedAuthCodes.has(error.code) ? error.code : "other") : null });
  async function identity(email, kind) {
    const password = randomBytes(36).toString("base64url");
    stage = "synthetic-auth-" + kind + "-create";
    const createdUser = await admin.auth.admin.createUser({ email, password, email_confirm: true });
    authDiagnostics[kind + "Create"] = { ...sdkDiagnostic(createdUser.error), responseUser: !!createdUser.data?.user, emailMatch: createdUser.data?.user?.email === email };
    require(!createdUser.error && createdUser.data.user?.email === email);
    const id = createdUser.data.user.id;
    require(/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(id));
    const client = localClient();
    stage = "synthetic-auth-" + kind + "-login";
    const login = await client.auth.signInWithPassword({ email, password });
    authDiagnostics[kind + "Login"] = { ...sdkDiagnostic(login.error), userMatch: login.data?.user?.id === id, sessionUserMatch: login.data?.session?.user?.id === id };
    require(!login.error && login.data.user?.id === id && login.data.session?.user.id === id);
    return { id, client };
  }
  const owner = await identity("cba-storage-api-owner@example.invalid", "owner");
  const outsider = await identity("cba-storage-api-outsider@example.invalid", "outsider");
  stage = "synthetic-auth-distinct";
  require(owner.id !== outsider.id);
  const anonymous = localClient();

  stage = "app-synthetic-fixture";
  const ids = json(sql(read("supabase/tests/pr359_cba_repaired_storage_api_fixture.sql"), [
    "-v", "owner_uuid=" + owner.id, "-v", "foreign_uuid=" + outsider.id,
  ]));
  require(["tenant", "conversation", "message", "actor"].every(k => Number.isSafeInteger(ids[k]) && ids[k] > 0));
  stage = "actual-upload";
  const bytes = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/mZkAAAAASUVORK5CYII=", "base64");
  const prefix = "chat/" + ids.tenant + "/" + ids.conversation + "/" + ids.message + "/";
  const { key } = await storagePutPrivate(prefix + "synthetic.png", bytes, "image/png");
  require(key.startsWith(prefix) && /^synthetic_[0-9a-f]{8}\.png$/.test(key.slice(prefix.length)));
  stage = "app-attachment-custody";
  custodyParams = [
    "-v", "tenant=" + ids.tenant, "-v", "conversation=" + ids.conversation,
    "-v", "message=" + ids.message, "-v", "actor=" + ids.actor,
    "-v", "path=" + key, "-v", "size=" + bytes.length,
  ];
  require(sql(read("supabase/tests/pr359_cba_repaired_storage_api_attachment.sql"), custodyParams) === "CB_A_REPAIRED_STORAGE_API_ATTACHMENT_COMMITTED");

  stage = "authenticated-owner-read";
  const verifyOwner = async () => {
    const result = await owner.client.storage.from(bucket.name).download(key);
    require(!result.error && result.data && sha(await result.data.arrayBuffer()) === sha(bytes));
  };
  await verifyOwner();
  stage = "unrelated-and-anonymous-read";
  for (const client of [outsider.client, anonymous]) {
    const denied = await client.storage.from(bucket.name).download(key);
    const code = Number(denied.error?.statusCode ?? denied.error?.status);
    require(denied.error && !denied.data && [403,404].includes(code));
  }
  await verifyOwner();
  // Explicit opt-in reuses the same independently verified fresh local stack.
  // No production event, scheduler, provider, or new privilege is involved.
  const realtime = process.env.POWERHUB_CBA_LOCAL_REALTIME_PROOF === "true"
    ? await (await import("./pr359-cba-repaired-realtime-local.mjs")).verifyRepairedRealtime({
        binding, api, owner, ids, onStage: value => { stage = value; },
      })
    : null;
  stage = "final-custody";
  require(isDeepStrictEqual(metadata(), providerBefore));
  require(sql(`SELECT (SELECT count(*) FROM auth.users)=2 AND (SELECT count(*) FROM public.users)=2
    AND (SELECT count(*) FROM public.tenants)=1 AND (SELECT count(*) FROM storage.buckets)=1
    AND (SELECT count(*) FROM storage.objects)=1 AND (SELECT count(*) FROM public.chat_message_attachments)=1;`) === "t");
  return { ...base, outcome:"PASS", repairedPolicySameDb:true, actualStorageApi:true,
    actualAuthenticatedRead:true, outsiderDenied:true, anonymousDenied:true,
    providerAclUnchanged:true, bytesSha256:sha(bytes), ...(realtime ? {realtime} : {}) };
}

try {
  const result = await main();
  fs.writeFileSync(out, JSON.stringify(result)+"\n", { flag:"wx", mode:0o600 });
  console.log("PR359_CBA_REPAIRED_STORAGE_AUTHENTICATED_READ_PASS same_db=true actual_bytes=true outsider_denied=true anon_denied=true protected_app_read=false hosted=false");
  if (result.realtime) {
    console.log("PR359_CBA_REPAIRED_REALTIME_TRANSPORT_OBSERVATION "+JSON.stringify(result.realtime));
    if (result.realtime.outcome === "PASS")
      console.log("PR359_CBA_REPAIRED_REALTIME_POSITIVE_TRANSPORT_PASS private_room=true private_inbox=true actual_message=true actual_delivered=true actual_read=true actual_inbox=true actual_app_decoder=true synthetic_only=true hosted=false release_authorized=false");
  }
} catch {
  if (stage.startsWith("synthetic-auth-") && diagnosticSql) {
    try {
      authDiagnostics.rows = json(diagnosticSql("SELECT jsonb_build_object('total',(SELECT count(*) FROM auth.users),'owner',(SELECT count(*) FROM auth.users WHERE email='cba-storage-api-owner@example.invalid'),'outsider',(SELECT count(*) FROM auth.users WHERE email='cba-storage-api-outsider@example.invalid'));"));
    } catch { authDiagnostics.rowsUnavailable = true; }
  }
  if (stage === "app-attachment-custody" && diagnosticSql && custodyParams) {
    // Fixed counts/Booleans only, after uncertain fixture outcome. No retry.
    try {
      custodyDiagnostics.observed = json(diagnosticSql(`BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT jsonb_build_object(
 'pathMatches', :'path'::text ~ ('^chat/'||:'tenant'::bigint||'/'||:'conversation'::bigint||'/'||:'message'::bigint||'/synthetic_[0-9a-f]{8}[.]png$'),
 'standardStrings', current_setting('standard_conforming_strings')='on',
 'sizeAllowed', :'size'::bigint BETWEEN 1 AND 1024,
 'tenantCount',(SELECT count(*) FROM public.tenants),
 'conversationCount',(SELECT count(*) FROM public.chat_conversations),
 'messageCount',(SELECT count(*) FROM public.chat_messages),
 'attachmentCount',(SELECT count(*) FROM public.chat_message_attachments),
 'objectCount',(SELECT count(*) FROM storage.objects),
 'exactObject', EXISTS(SELECT FROM storage.objects WHERE bucket_id='powerhub-private' AND name=:'path'),
 'exactScope', EXISTS(SELECT FROM public.chat_conversations c JOIN public.tenants t ON t.id=c.tenant_id
   JOIN public.chat_messages m ON m.conversation_id=c.id AND m.tenant_id=t.id
   JOIN public.users u ON u.id=c.created_by_user_id
   WHERE t.id=:'tenant'::bigint AND t.slug='cba-repaired-storage-api-fixture'
   AND c.id=:'conversation'::bigint AND m.id=:'message'::bigint AND m.visibility='public' AND u.id=:'actor'::bigint
   AND u.email='cba-storage-api-owner@example.invalid'));
ROLLBACK;`, custodyParams));
    } catch { custodyDiagnostics.unavailable = true; }
  }
  if (temp && path.isAbsolute(temp)) fs.writeFileSync(out, JSON.stringify({ ...base,
    outcome:attempted?"FAILED":"NOT_EXECUTED", stage, guardDiagnostics, authDiagnostics, custodyDiagnostics, actualStorageApi:false })+"\n", { flag:"wx", mode:0o600 });
  console.log("PR359_CBA_REPAIRED_STORAGE_AUTHENTICATED_READ_PENDING stage="+stage+" hosted=false");
  process.exitCode=1;
}
