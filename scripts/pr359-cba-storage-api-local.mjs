// Post-evidence, isolated backend Storage API probe only. No hosted endpoints,
// policy changes, direct metadata deletion, real files, or release authority.
import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { isDeepStrictEqual } from "node:util";
import { managedFeatureSource } from "./pr359-cba-managed-feature-source.mjs";
import { verifyLocalStorageRuntime, bindLocalStorageSdk } from "./pr359-cba-local-storage-binding.mjs";

const temp = process.env.RUNNER_TEMP || "";
const receiptPath = path.join(temp, "cba-local-storage-api-evidence.json");
const baseReceipt = {
  format: "powerhub-cba-local-storage-backend-v1",
  revision: process.env.GITHUB_SHA || "",
  backendOnly: true, repairedPolicySameDb: false, protectedAppRead: false,
  hosted: false, semanticOperationalAcceptance: false, releaseAuthorized: false,
};
let stage = "scope";
let attempted = false;
const guardDiagnostics = {};
const require = (condition) => { if (!condition) throw Error("guard"); };
const json = (v) => JSON.parse(v);
const read = (p) => fs.readFileSync(p, "utf8");
const sha = (v) => createHash("sha256").update(Buffer.from(v)).digest("hex");

async function main() {
  const binding = verifyLocalStorageRuntime({ onStage: value => { stage = value; }, guardDiagnostics });
  const { sql } = binding;
  stage = "source-parity";
  const verified = path.join(temp, "cba-verified-baseline-candidate");
  const parked = path.join(temp, "cba-parked-schema-join");
  const priorCatalog = json(read(path.join(parked, "parked-original-catalog.json")));
  const priorSeed = json(read(path.join(verified, "reference-seed-candidate.json")));
  const priorCounts = json(read(path.join(verified, "reference-seed-committed-counts.json")));
  const catalogSource = read("scripts/pr359-cba-candidate-catalog.sql");
  const projection = "CREATE TEMP VIEW cba_reference_seed_observed AS\n" +
    read("scripts/pr359-cba-reference-seed-payload.sql") +
    "\nBEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\nSELECT payload FROM pg_temp.cba_reference_seed_observed;\nCOMMIT;\n";
  const rowCounts = `BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT 'SELECT coalesce(jsonb_object_agg(relation,rows),''{}''::jsonb) FROM ('||
 string_agg(format('SELECT %L AS relation,count(*)::bigint AS rows FROM %I.%I HAVING count(*)>0',
 n.nspname||'.'||c.relname,n.nspname,c.relname),' UNION ALL ' ORDER BY n.nspname,c.relname)||') q'
FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
WHERE n.nspname IN ('public','private','powerhub_private')
 AND c.relkind IN ('r','p') AND NOT c.relispartition
\\gexec
ROLLBACK;`;
  const parity = () => {
    require(isDeepStrictEqual(json(sql(catalogSource)), priorCatalog));
    require(isDeepStrictEqual(json(sql(projection)), priorSeed));
    require(isDeepStrictEqual(json(sql(rowCounts)), priorCounts));
  };
  require(sql(`SELECT current_database()='postgres' AND inet_server_addr() IS NULL
    AND NOT pg_is_in_recovery() AND current_setting('cron.launch_active_jobs',true)='off'
    AND current_setting('cron.database_name',true)='pr359_cba_cron_idle'
    AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle'
    AND NOT EXISTS (SELECT 1 FROM public.users) AND NOT EXISTS(SELECT 1 FROM public.tenants)
    AND NOT EXISTS(SELECT 1 FROM auth.users WHERE email IS NULL OR email NOT LIKE '%@example.invalid')
    AND NOT EXISTS(SELECT 1 FROM storage.buckets) AND NOT EXISTS(SELECT 1 FROM storage.objects);`) === "t");
  parity();

  const { api } = bindLocalStorageSdk(binding, value => { stage = value; });
  const { supabaseAdmin } = await import("../server/supabase-admin.ts");
  const { storagePutPrivate, storageGetSignedUrl, STORAGE_BUCKET } = await import("../server/storage.ts");
  const bucket = managedFeatureSource().receipt.bucket;
  require(bucket.name === STORAGE_BUCKET && STORAGE_BUCKET === "powerhub-private" &&
    bucket.public === false && bucket.size === 10485760 &&
    isDeepStrictEqual(bucket.mimes, ["image/jpeg", "image/png", "image/webp", "application/pdf"]));

  stage = "bucket-create";
  attempted = true;
  const client = supabaseAdmin();
  const created = await client.storage.createBucket(bucket.name, {
    public: false, fileSizeLimit: bucket.size, allowedMimeTypes: bucket.mimes,
  });
  require(!created.error);
  require(sql(`SELECT (SELECT count(*) FROM storage.buckets)=1 AND EXISTS(
    SELECT FROM storage.buckets WHERE id='powerhub-private' AND name='powerhub-private'
    AND NOT public AND file_size_limit=10485760 AND allowed_mime_types=
    ARRAY['image/jpeg','image/png','image/webp','application/pdf']::text[]);`) === "t");

  stage = "upload";
  // A tiny independently generated test PNG fixture, no user content.
  const bytes = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/mZkAAAAASUVORK5CYII=", "base64");
  const { key } = await storagePutPrivate("cba-local-storage/synthetic.png", bytes, "image/png");
  require(/^cba-local-storage\/synthetic_[0-9a-f]{8}\.png$/.test(key));
  // No interpolated external input; checked expected key is a strict synthetic path.
  require(sql("SELECT (SELECT count(*) FROM storage.objects)=1 AND EXISTS(SELECT 1 FROM storage.objects WHERE bucket_id='powerhub-private' AND name='" + key + "');") === "t");

  stage = "backend-download";
  const got = await client.storage.from(bucket.name).download(key);
  require(!got.error && got.data && sha(await got.data.arrayBuffer()) === sha(bytes));
  stage = "signed-read";
  const signed = new URL(await storageGetSignedUrl(key));
  require(signed.origin === api.origin && !signed.username && !signed.password);
  const response = await fetch(signed, { redirect: "error", signal: AbortSignal.timeout(10000) });
  require(response.status === 200 && sha(await response.arrayBuffer()) === sha(bytes));

  stage = "post-parity";
  parity();
  require(sql("SELECT (SELECT count(*) FROM storage.objects)=1 AND (SELECT count(*) FROM storage.buckets)=1;") === "t");
  // Synthetic objects stay in the disposable stack until its existing teardown.
  return { ...baseReceipt, outcome: "PASS", actualBytes: true, signedRead: true, appSchemaAndSeedUnchanged: true, providerAclModificationRequested: false, bytesSha256: sha(bytes) };
}

try {
  const result = await main();
  fs.writeFileSync(receiptPath, JSON.stringify(result) + "\n", { mode: 0o600, flag: "wx" });
  console.log("PR359_CBA_LOCAL_STORAGE_BACKEND_BYTES_PASS backend_only=true repaired_policy_same_db=false protected_app_read=false hosted=false");
} catch {
  // Only fixed stage, never raw provider response, credentials, URLs or logs.
  if (temp && path.isAbsolute(temp)) {
    fs.writeFileSync(receiptPath, JSON.stringify({ ...baseReceipt, outcome: attempted ? "FAILED" : "NOT_EXECUTED", stage, guardDiagnostics }) + "\n", { mode: 0o600, flag: "wx" });
  }
  console.log("PR359_CBA_LOCAL_STORAGE_BACKEND_PENDING stage=" + stage + " hosted=false");
  // Only booleans and counts from fixed checks, never names, paths, ports or IDs.
  console.log("PR359_CBA_LOCAL_STORAGE_GUARD_COUNTS " + JSON.stringify(guardDiagnostics));
  process.exitCode = 1;
}
