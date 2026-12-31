// Post-evidence, isolated backend Storage API probe only. No hosted endpoints,
// policy changes, direct metadata deletion, real files, or release authority.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { isDeepStrictEqual } from "node:util";
import { managedFeatureSource } from "./pr359-cba-managed-feature-source.mjs";

const projectId = "pr359-cba-independent-restore";
const temp = process.env.RUNNER_TEMP || "";
const localProject = process.env.LOCAL_PROJECT || "";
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
const run = (cmd, args, options = {}) => execFileSync(cmd, args, {
  encoding: "utf8", stdio: ["pipe", "pipe", "ignore"], timeout: 20000, maxBuffer: 24 * 1024 * 1024, ...options,
}).trim();
const docker = (...args) => run("docker", ["--host", "unix:///var/run/docker.sock", ...args]);
const format = (name, template) => docker("inspect", "--format", template, name);
const json = (v) => JSON.parse(v);
const read = (p) => fs.readFileSync(p, "utf8");
const sha = (v) => createHash("sha256").update(Buffer.from(v)).digest("hex");

async function main() {
  // Check the official exact fresh unlinked CI project and pre-start receipt.
  require(process.env.GITHUB_ACTIONS === "true" &&
    process.env.GITHUB_REF === "refs/heads/test/cba-runtime-integration-20261207" &&
    /^[0-9a-f]{40}$/.test(baseReceipt.revision) && path.isAbsolute(temp) &&
    localProject === path.join(temp, projectId));
  require(fs.realpathSync(localProject) === localProject);
  const projectRef = path.join(localProject, "supabase/.temp/project-ref");
  require(!fs.existsSync(projectRef) && !fs.lstatSync(projectRef, { throwIfNoEntry: false }));
  const cfgPath = path.join(localProject, "supabase/config.toml");
  const cfg = read(cfgPath);
  require(cfg.split("\n").includes('project_id = "' + projectId + '"'));
  const fresh = json(read(path.join(temp, "cba-storage-local-fresh-preflight.json")));
  require(fresh.fresh === true && fresh.revision === baseReceipt.revision);
  const port = run("python3", ["-c", "import sys,tomllib; print(tomllib.load(open(sys.argv[1], 'rb'))['api']['port'])", cfgPath]);
  require(/^[0-9]{1,5}$/.test(port));

  stage = "container-volume";
  const dbName = "supabase_db_" + projectId;
  const storageName = "supabase_storage_" + projectId;
  const networkName = "supabase_network_" + projectId;
  const gatewayName = "supabase_kong_" + projectId;
  const volumeName = "supabase_storage_" + projectId;
  stage = "db-identity";
  const db = format(dbName, "{{.Id}}");
  stage = "storage-identity";
  const storage = format(storageName, "{{.Id}}");
  stage = "gateway-identity";
  const gateway = format(gatewayName, "{{.Id}}");
  stage = "unique-container-identity";
  guardDiagnostics.exactContainerIds = [db, storage, gateway].every(id => /^[0-9a-f]{64}$/.test(id)) &&
    new Set([db, storage, gateway]).size === 3;
  require(guardDiagnostics.exactContainerIds);
  stage = "container-running";
  guardDiagnostics.running = [
    format(db, "{{.Name}}|{{.State.Running}}") === "/" + dbName + "|true",
    format(storage, "{{.Name}}|{{.State.Running}}") === "/" + storageName + "|true",
    format(gateway, "{{.Name}}|{{.State.Running}}") === "/" + gatewayName + "|true",
  ];
  require(guardDiagnostics.running.every(Boolean));
  // No environment values are inspected. A local project storage volume must
  // be fresh, dedicated, writable, and not shared with another container.
  stage = "network-membership";
  const net = (id) => Object.keys(json(format(id, "{{json .NetworkSettings.Networks}}")));
  const observedNetworks = [db, storage, gateway].map(net);
  guardDiagnostics.networkCounts = observedNetworks.map(names => names.length);
  guardDiagnostics.exactProjectNetworks = observedNetworks.map(names => isDeepStrictEqual(names, [networkName]));
  require(guardDiagnostics.exactProjectNetworks.every(Boolean));
  stage = "gateway-binding";
  const ports = json(format(gateway, "{{json .NetworkSettings.Ports}}"));
  guardDiagnostics.exactGatewayPort = Object.values(ports).flatMap(value => value || []).some(value =>
    value.HostPort === port && ["127.0.0.1", "0.0.0.0"].includes(value.HostIp));
  require(guardDiagnostics.exactGatewayPort);
  stage = "storage-mount-shape";
  const mounts = json(format(storage, "{{json .Mounts}}"));
  guardDiagnostics.mountCount = Array.isArray(mounts) ? mounts.length : -1;
  guardDiagnostics.mountChecks = Array.isArray(mounts) ? mounts.map(m => ({
    volumeType: m.Type === "volume", expectedName: m.Name === volumeName,
    absoluteNonRootDestination: typeof m.Destination === "string" &&
      path.posix.isAbsolute(m.Destination) && m.Destination !== "/" &&
      path.posix.normalize(m.Destination) === m.Destination,
    writable: m.RW === true,
  })) : [];
  require(guardDiagnostics.mountCount === 1 && guardDiagnostics.mountChecks.every(m =>
    m.volumeType && m.expectedName && m.absoluteNonRootDestination && m.writable));
  // The CLI's observed mount differs from the self-hosted Compose path. Verify
  // the actual documented file-backend root instead of accepting a guessed
  // destination. Read ONLY the three non-secret Storage backend settings in
  // this fresh isolated container. Return fixed booleans, not values or paths.
  // https://github.com/supabase/supabase/blob/master/docker/CONFIG.md
  stage = "storage-file-backend-binding";
  const backendProof = json(docker("exec", storage, "node", "-e", `
    const fs = require("node:fs"), path = require("node:path");
    const dest = process.argv[1];
    const result = { fileBackend: process.env.STORAGE_BACKEND === "file",
      backendPathConfigured: false, aliasesAgree: false, contained: false, sameDevice: false };
    try {
      const roots = [process.env.STORAGE_FILE_BACKEND_PATH, process.env.FILE_STORAGE_BACKEND_PATH].filter(Boolean);
      result.backendPathConfigured = roots.length > 0 && roots.every(root => path.isAbsolute(root));
      if (result.fileBackend && result.backendPathConfigured) {
        const rootPaths = roots.map(root => fs.realpathSync(root));
        const mountRoot = fs.realpathSync(dest);
        result.aliasesAgree = rootPaths.every(root => root === rootPaths[0]);
        result.contained = result.aliasesAgree && mountRoot !== "/" && fs.statSync(mountRoot).isDirectory() && rootPaths.every(root => {
          if (!fs.statSync(root).isDirectory()) return false;
          const relative = path.relative(mountRoot, root);
          return relative === "" || (!path.isAbsolute(relative) && relative !== ".." && !relative.startsWith(".." + path.sep));
        });
        result.sameDevice = result.contained && rootPaths.every(root => fs.statSync(root).dev === fs.statSync(mountRoot).dev);
      }
    } catch { /* report only the fixed false flags */ }
    process.stdout.write(JSON.stringify(result));
  `, mounts[0].Destination));
  guardDiagnostics.fileBackend = backendProof;
  require(backendProof.fileBackend === true && backendProof.backendPathConfigured === true &&
    backendProof.aliasesAgree === true && backendProof.contained === true && backendProof.sameDevice === true);
  stage = "storage-volume-users";
  const volumeUsers = docker("ps", "-a", "--no-trunc", "--filter", "volume=" + volumeName, "--format", "{{.ID}}").split("\n").filter(Boolean);
  guardDiagnostics.exclusiveVolume = isDeepStrictEqual(volumeUsers, [storage]);
  require(guardDiagnostics.exclusiveVolume);

  const sql = (input) => run("docker", ["--host", "unix:///var/run/docker.sock", "exec", "-i",
    db, "psql", "-X", "-w", "-h", "/var/run/postgresql", "-U", "postgres", "-d", "postgres",
    "-v", "ON_ERROR_STOP=1", "-qAt"], { input });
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

  stage = "local-api";
  const status = json(run("supabase", ["status", "-o", "json"], { cwd: localProject }));
  const api = new URL(status.API_URL);
  require(api.protocol === "http:" && ["127.0.0.1", "localhost"].includes(api.hostname) &&
    api.port === port && !api.username && !api.password && !api.search && !api.hash &&
    ["", "/"].includes(api.pathname));
  require(typeof status.SERVICE_ROLE_KEY === "string" && status.SERVICE_ROLE_KEY.length > 20);
  // This process may call only the exact loopback API, no redirect or hosted fallback.
  const nativeFetch = globalThis.fetch.bind(globalThis);
  globalThis.fetch = (input, init) => {
    const url = new URL(input instanceof Request ? input.url : String(input));
    require(url.origin === api.origin && !url.username && !url.password);
    return nativeFetch(input, { ...init, redirect: "error", signal: init?.signal ?? AbortSignal.timeout(10000) });
  };
  process.env.SUPABASE_URL = api.origin;
  process.env.VITE_SUPABASE_URL = api.origin;
  process.env.SUPABASE_SERVICE_ROLE_KEY = status.SERVICE_ROLE_KEY;
  process.env.SUPABASE_STORAGE_BUCKET = "powerhub-private";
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
