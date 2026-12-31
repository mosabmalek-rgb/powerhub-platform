// Isolated CI-only local Storage guard shared by both backend and repaired
// authorization probes. No hosted endpoint, changes or credential output.
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { isDeepStrictEqual } from "node:util";

const projectId = "pr359-cba-independent-restore";
const require = (condition) => { if (!condition) throw Error("guard"); };
const run = (cmd, args, options = {}) => execFileSync(cmd, args, {
  encoding: "utf8", stdio: ["pipe", "pipe", "ignore"], timeout: 20000, maxBuffer: 24 * 1024 * 1024, ...options,
}).trim();
const docker = (...args) => run("docker", ["--host", "unix:///var/run/docker.sock", ...args]);
const format = (name, template) => docker("inspect", "--format", template, name);
const json = v => JSON.parse(v);
const read = p => fs.readFileSync(p, "utf8");

export function verifyLocalStorageRuntime({ onStage, guardDiagnostics }) {
  const temp = process.env.RUNNER_TEMP || "";
  const localProject = process.env.LOCAL_PROJECT || "";
  const revision = process.env.GITHUB_SHA || "";
  // Check the official exact fresh unlinked CI project and pre-start receipt.
  require(process.env.GITHUB_ACTIONS === "true" &&
    process.env.GITHUB_REF === "refs/heads/test/cba-runtime-integration-20261207" &&
    /^[0-9a-f]{40}$/.test(revision) && path.isAbsolute(temp) &&
    localProject === path.join(temp, projectId));
  require(fs.realpathSync(localProject) === localProject);
  const projectRef = path.join(localProject, "supabase/.temp/project-ref");
  require(!fs.existsSync(projectRef) && !fs.lstatSync(projectRef, { throwIfNoEntry: false }));
  const cfgPath = path.join(localProject, "supabase/config.toml");
  const cfg = read(cfgPath);
  require(cfg.split("\n").includes('project_id = "' + projectId + '"'));
  const fresh = json(read(path.join(temp, "cba-storage-local-fresh-preflight.json")));
  require(fresh.fresh === true && fresh.revision === revision);
  const port = run("python3", ["-c", "import sys,tomllib; print(tomllib.load(open(sys.argv[1], 'rb'))['api']['port'])", cfgPath]);
  require(/^[0-9]{1,5}$/.test(port));

  onStage("container-volume");
  const dbName = "supabase_db_" + projectId;
  const storageName = "supabase_storage_" + projectId;
  const networkName = "supabase_network_" + projectId;
  const gatewayName = "supabase_kong_" + projectId;
  const volumeName = "supabase_storage_" + projectId;
  onStage("db-identity");
  const db = format(dbName, "{{.Id}}");
  onStage("storage-identity");
  const storage = format(storageName, "{{.Id}}");
  onStage("gateway-identity");
  const gateway = format(gatewayName, "{{.Id}}");
  onStage("unique-container-identity");
  guardDiagnostics.exactContainerIds = [db, storage, gateway].every(id => /^[0-9a-f]{64}$/.test(id)) &&
    new Set([db, storage, gateway]).size === 3;
  require(guardDiagnostics.exactContainerIds);
  onStage("container-running");
  guardDiagnostics.running = [
    format(db, "{{.Name}}|{{.State.Running}}") === "/" + dbName + "|true",
    format(storage, "{{.Name}}|{{.State.Running}}") === "/" + storageName + "|true",
    format(gateway, "{{.Name}}|{{.State.Running}}") === "/" + gatewayName + "|true",
  ];
  require(guardDiagnostics.running.every(Boolean));
  // No environment values are inspected. A local project storage volume must
  // be fresh, dedicated, writable, and not shared with another container.
  onStage("network-membership");
  const net = (id) => Object.keys(json(format(id, "{{json .NetworkSettings.Networks}}")));
  const observedNetworks = [db, storage, gateway].map(net);
  guardDiagnostics.networkCounts = observedNetworks.map(names => names.length);
  guardDiagnostics.exactProjectNetworks = observedNetworks.map(names => isDeepStrictEqual(names, [networkName]));
  require(guardDiagnostics.exactProjectNetworks.every(Boolean));
  onStage("gateway-binding");
  const ports = json(format(gateway, "{{json .NetworkSettings.Ports}}"));
  guardDiagnostics.exactGatewayPort = Object.values(ports).flatMap(value => value || []).some(value =>
    value.HostPort === port && ["127.0.0.1", "0.0.0.0"].includes(value.HostIp));
  require(guardDiagnostics.exactGatewayPort);
  onStage("storage-mount-shape");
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
  onStage("storage-file-backend-binding");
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
  onStage("storage-volume-users");
  const volumeUsers = docker("ps", "-a", "--no-trunc", "--filter", "volume=" + volumeName, "--format", "{{.ID}}").split("\n").filter(Boolean);
  guardDiagnostics.exclusiveVolume = isDeepStrictEqual(volumeUsers, [storage]);
  require(guardDiagnostics.exclusiveVolume);

  const sql = (input, variables = []) => run("docker", ["--host", "unix:///var/run/docker.sock", "exec", "-i",
    db, "psql", "-X", "-w", "-h", "/var/run/postgresql", "-U", "postgres", "-d", "postgres",
    "-v", "ON_ERROR_STOP=1", "-qAt", ...variables], { input });

  return { temp, localProject, revision, port, sql };
}

export function bindLocalStorageSdk(binding, onStage, requireAnon = false) {
  const { port, localProject } = binding;
  onStage("local-api");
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

  if (requireAnon) require(typeof status.ANON_KEY === "string" && status.ANON_KEY.length > 20 && status.ANON_KEY !== status.SERVICE_ROLE_KEY);
  return { api, anonKey: requireAnon ? status.ANON_KEY : undefined };
}


/** Refresh only the verified disposable GoTrue pool after the known local DB restart.
 * No credentials are inspected; this is not a retry of any user mutation. */
export function refreshVerifiedLocalAuthPool(binding, onStage, guardDiagnostics) {
  onStage("synthetic-auth-pool-binding");
  const { temp, localProject, revision } = binding;
  require(process.env.POWERHUB_CBA_REPAIRED_STORAGE_PREP === "1" &&
    process.env.GITHUB_ACTIONS === "true" &&
    process.env.GITHUB_REF === "refs/heads/test/cba-runtime-integration-20261207" &&
    temp === process.env.RUNNER_TEMP && revision === process.env.GITHUB_SHA &&
    localProject === path.join(temp, projectId) && fs.realpathSync(localProject) === localProject);
  const projectRef = path.join(localProject, "supabase/.temp/project-ref");
  require(!fs.existsSync(projectRef) && !fs.lstatSync(projectRef, { throwIfNoEntry: false }));
  const fresh = json(read(path.join(temp, "cba-storage-local-fresh-preflight.json")));
  require(fresh.fresh === true && fresh.revision === revision);
  const authName = "supabase_auth_" + projectId, dbName = "supabase_db_" + projectId;
  const networkName = "supabase_network_" + projectId;
  const auth = format(authName, "{{.Id}}"), db = format(dbName, "{{.Id}}");
  require(/^[0-9a-f]{64}$/.test(auth) && /^[0-9a-f]{64}$/.test(db) && auth !== db);
  const networkId = docker("network", "inspect", "--format", "{{.Id}}", networkName);
  require(/^[0-9a-f]{64}$/.test(networkId));
  require(docker("network", "inspect", "--format", '{{.Name}}|{{.Driver}}|{{.Scope}}|{{index .Labels "com.supabase.cli.project"}}', networkId) === networkName + "|bridge|local|" + projectId);
  const matches = (id, name) =>
    format(id, '{{.Id}}|{{.Name}}|{{.State.Running}}|{{.HostConfig.Privileged}}|{{index .Config.Labels "com.supabase.cli.project"}}|{{index .Config.Labels "com.supabase.cli.workdir"}}') ===
      id + "|/" + name + "|true|false|" + projectId + "|" + localProject &&
    format(id, '{{range $k,$v := .NetworkSettings.Networks}}{{printf "%s|%s" $k $v.NetworkID}}{{end}}') === networkName + "|" + networkId;
  guardDiagnostics.authPoolBinding = matches(auth, authName) && matches(db, dbName);
  require(guardDiagnostics.authPoolBinding);
  require(binding.sql("SELECT current_database()='postgres' AND inet_server_addr() IS NULL AND NOT pg_is_in_recovery() AND current_setting('cron.launch_active_jobs',true)='off' AND current_setting('cron.database_name',true)='pr359_cba_cron_idle' AND current_setting('pg_net.database_name',true)='pr359_cba_cron_idle' AND NOT EXISTS(SELECT FROM auth.users) AND NOT EXISTS(SELECT FROM public.users);") === "t");
  onStage("synthetic-auth-pool-refresh");
  require(docker("restart", "--timeout", "15", auth) === auth);
  guardDiagnostics.authPoolRefreshed = matches(auth, authName) && matches(db, dbName);
  require(guardDiagnostics.authPoolRefreshed);
}
