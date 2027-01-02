import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { copyFile, mkdtemp, readFile, rm } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";

// This exercises the real workerd bridge, not the Node stub. No hosted binding.
const dir = await mkdtemp(join(tmpdir(), "powerhub-pages-smoke-"));
let child;
let closed;
try {
  await copyFile(new URL("./workerd-smoke.capnp", import.meta.url), join(dir, "smoke.capnp"));
  await copyFile(new URL("../dist/public/_worker.js", import.meta.url), join(dir, "_worker.js"));
  child = spawn(process.argv[2] ?? "workerd", ["serve", "smoke.capnp"], {
    cwd: dir, stdio: ["ignore", "pipe", "pipe"],
  });
  closed = new Promise(resolve => child.once("close", resolve));
  let log = "";
  const origin = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`workerd did not start: ${log}`)), 10_000);
    const finish = (err, url) => {
      clearTimeout(timer);
      if (err) reject(err); else resolve(url);
    };
    const observe = data => {
      log = (log + data).slice(-6000);
      const match = /^Listening on (http:\/\/127\.0\.0\.1:\d+)\s*$/m.exec(log);
      if (match) finish(null, match[1]);
    };
    child.stdout.on("data", observe);
    child.stderr.on("data", observe);
    child.once("error", finish);
    closed.then(code => finish(new Error(`workerd exited ${code}: ${log}`)));
  });
  const request = (path, method = "GET") =>
    fetch(origin + path, { method, signal: AbortSignal.timeout(5000) });
  const live = await request("/api/health");
  assert.equal(live.status, 200);
  const stamp = JSON.parse(await readFile(new URL("../dist/public/powerhub-build.json", import.meta.url), "utf8"));
  assert.match(stamp.revision, /^[a-f0-9]{40}$/);
  assert.deepEqual(await live.json(), { status: "ok", service: "powerhub-platform", runtime: "cloudflare-pages", revision: stamp.revision });
  assert.match(live.headers.get("Cache-Control") ?? "", /no-store/);
  console.log("POWERHUB_PAGES_SOURCE_REVISION_PARITY_PASS hosted_connectivity_verified=false");
  const ready = await request("/api/ready");
  assert.equal(ready.status, 503);
  const policy=ready.headers.get("Content-Security-Policy");
  const connect=policy?.split(";").find(part=>part.trimStart().startsWith("connect-src "));
  assert.equal(connect?.trim(),
    "connect-src 'self' https://cccccccccccccccccccc.supabase.co wss://cccccccccccccccccccc.supabase.co");
  console.log("POWERHUB_PAGES_SINGLE_PROJECT_REALTIME_CSP_PASS hosted_connectivity_verified=false");
  assert.deepEqual((await ready.json()).checks, {
    application: true, supabaseConfig: true, supabaseConnectivity: false,
  });
  const alternateHealth = await request("/API/health");
  assert.equal(alternateHealth.status, 200);
  assert.equal((await alternateHealth.json()).runtime, "cloudflare-pages");
  const alternateReady = await request("/API/Ready");
  assert.equal(alternateReady.status, 503);
  assert.equal(alternateReady.headers.get("Content-Security-Policy"), policy);
  assert.deepEqual((await alternateReady.json()).checks, {
    application: true, supabaseConfig: true, supabaseConnectivity: false,
  });
  console.log("POWERHUB_PAGES_API_CASE_PARITY_PASS hosted_connectivity_verified=false");
  for (const path of ["/api/scheduled/process-invoice-notifications", "/api/Scheduled/fixture"]) {
    const paused = await request(path, "POST");
    assert.equal(paused.status, 410);
    assert.deepEqual(await paused.json(), { error: "scheduled_jobs_disabled" });
  }
  for (const [method, path] of [
    ["GET", "/api/webhooks/whatsapp/fixture"],
    ["POST", "/api/webhooks/whatsapp/fixture"],
    ["POST", "/api/WEBHOOKS/WHATSAPP/fixture/"],
  ]) {
    // Malformed JSON proves the disabled ingress is handled before parsing.
    const response = await fetch(origin + path, {
      method, signal: AbortSignal.timeout(5000),
      ...(method === "POST" ? { headers: { "Content-Type": "application/json" }, body: "{" } : {}),
    });
    assert.equal(response.status, 410);
    assert.deepEqual(await response.json(), { error: "whatsapp_ingress_disabled" });
  }
  console.log("POWERHUB_PAGES_WHATSAPP_INGRESS_DISABLED_PASS synthetic_only=true provider_custody_verified=false");
  console.log("POWERHUB_PAGES_WORKERD_BRIDGE_PASS synthetic_only=true hosted_connectivity_verified=false release_authorized=false");
} finally {
  if (child) {
    child.kill("SIGKILL");
    await closed;
  }
  await rm(dir, { recursive: true, force: true });
}
