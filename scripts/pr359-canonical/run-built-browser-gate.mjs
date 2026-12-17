import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { extname, join, resolve } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

assert.equal(process.env.GITHUB_ACTIONS, "true", "disposable CI only");
assert.equal(process.argv.length, 2, "no external target accepted");
const root = resolve("dist/public");
const index = await readFile(join(root, "index.html"));
const chrome = ["google-chrome", "chromium", "chromium-browser"].find(name =>
  spawnSync("which", [name], { stdio: "ignore" }).status === 0);
assert.ok(chrome, "Chrome/Chromium unavailable");

let unavailable = false;
let offlineWorkspaceRequests = 0;
const applicationCalls = [];
const mime = {
  ".js": "text/javascript", ".css": "text/css", ".json": "application/json",
  ".svg": "image/svg+xml", ".png": "image/png", ".woff2": "font/woff2",
};
const server = createServer(async (req, res) => {
  const { pathname } = new URL(req.url, "http://127.0.0.1");
  if (pathname.startsWith("/api/trpc/")) applicationCalls.push(pathname);
  if (unavailable) {
    if (pathname === "/workspace") offlineWorkspaceRequests++;
    req.socket.destroy();
    return;
  }
  res.setHeader("Cache-Control", "no-store");
  res.setHeader("Content-Security-Policy", "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; object-src 'none'; base-uri 'none'");
  if (req.method === "GET" && ["/", "/workspace", "/login"].includes(pathname)) {
    res.setHeader("Content-Type", "text/html; charset=utf-8");
    return res.end(index);
  }
  if (req.method === "GET" && (pathname === "/sw.js" || pathname === "/manifest.json" ||
    /^\/assets\/[\w.-]+$/.test(pathname))) {
    try {
      const body = await readFile(join(root, pathname.slice(1)));
      res.setHeader("Content-Type", mime[extname(pathname)] ?? "application/octet-stream");
      return res.end(body);
    } catch (error) { if (error?.code !== "ENOENT") throw error; }
  }
  res.statusCode = 404;
  res.end();
});

async function until(label, fn) {
  const deadline = Date.now() + 20000;
  do {
    const value = await fn();
    if (value) return value;
    await sleep(100);
  } while (Date.now() < deadline);
  throw new Error(label);
}

const profile = await mkdtemp(join(tmpdir(), "pr359-built-browser-"));
let child, ws;
let stderr = "";
try {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const origin = "http://127.0.0.1:" + server.address().port;
  child = spawn(chrome, ["--headless=new", "--no-sandbox", "--disable-dev-shm-usage",
    "--disable-background-networking", "--disable-component-update", "--no-first-run",
    "--remote-debugging-port=0", "--user-data-dir=" + profile, "about:blank"], {
    stdio: ["ignore", "ignore", "pipe"],
  });
  child.stderr.on("data", data => { stderr = (stderr + data).slice(-4000); });
  const port = await until("Chromium debugging port unavailable", async () => {
    if (child.exitCode !== null || child.signalCode !== null) throw new Error("Chromium exited\n" + stderr);
    try {
      const value = (await readFile(join(profile, "DevToolsActivePort"), "utf8")).split("\n")[0];
      return /^\d+$/.test(value) && value;
    } catch (error) { if (error?.code !== "ENOENT") throw error; }
  });
  const target = await until("Chromium page target unavailable", async () => {
    const targets = await (await fetch("http://127.0.0.1:" + port + "/json/list")).json();
    return targets.find(entry => entry.type === "page");
  });
  assert.ok(target.webSocketDebuggerUrl.startsWith("ws://127.0.0.1:" + port + "/"));
  ws = new WebSocket(target.webSocketDebuggerUrl);
  await once(ws, "open");
  let nextId = 0;
  const pending = new Map();
  ws.addEventListener("message", event => {
    const response = JSON.parse(event.data);
    pending.get(response.id)?.(response);
  });
  const cdp = async (method, params) => {
    const id = ++nextId;
    return await new Promise((done, fail) => {
      const timer = setTimeout(() => { pending.delete(id); fail(new Error("Chromium timed out: " + method)); }, 8000);
      pending.set(id, response => {
        clearTimeout(timer); pending.delete(id);
        response.error ? fail(new Error(response.error.message)) : done(response.result);
      });
      ws.send(JSON.stringify({ id, method, params }));
    });
  };
  const evaluate = async expression => {
    const response = await cdp("Runtime.evaluate", { expression, returnByValue: true });
    return response.result?.value;
  };
  const loginReady = `location.pathname === "/login" &&
    [...document.querySelectorAll("form button[type=submit]")].some(button => button.textContent.trim() === "تسجيل الدخول")`;
  const navigate = async suffix => {
    const result = await cdp("Page.navigate", { url: origin + "/workspace?" + suffix });
    assert.ok(!result.errorText, result.errorText);
    await until("Built workspace did not render the login form: " + suffix, () => evaluate(`(${loginReady}) && performance.getEntriesByType("navigation")[0]?.name === ${JSON.stringify(origin + "/workspace?" + suffix)}`));
  };

  await navigate("cold");
  await until("Production service worker did not claim the document", () =>
    evaluate('navigator.serviceWorker.controller?.scriptURL.endsWith("/sw.js?v=8")'));
  // Revisit once after control so the browser loads and stores real build chunks.
  await navigate("warm");
  unavailable = true;
  await navigate("origin-down");
  assert.ok(offlineWorkspaceRequests > 0, "offline navigation did not encounter the disabled origin");
  assert.deepEqual(applicationCalls, [], "unauthenticated route attempted tRPC requests");
  console.log("PR359_NATIVE_BUILT_WORKSPACE_NO_SESSION_ORIGIN_LOSS_GATE_PASS");
} finally {
  ws?.close();
  if (child?.pid && child.exitCode === null && child.signalCode === null) {
    const stopped = once(child, "exit");
    child.kill("SIGTERM");
    const timer = setTimeout(() => child.kill("SIGKILL"), 3000);
    try { await stopped; } finally { clearTimeout(timer); }
  }
  server.closeAllConnections();
  await new Promise(resolveClose => server.close(resolveClose));
  await rm(profile, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
}
