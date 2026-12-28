import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import test from "node:test";
import {runInNewContext} from "node:vm";

const source = readFileSync(new URL("../client/public/sw.js", import.meta.url), "utf8");
const origin = "https://powerhub-fixture.invalid";
const html = (body) => new Response(body, {headers: {"content-type": "text/html"}});
function worker() {
  const handlers = new Map(), puts = [], deletions = [];
  const cache = {addAll: async () => {}, put: async (key) => { puts.push(key); },
    match: async (key) => key === "/workspace" ? html("generic workspace") : undefined};
  let network = async () => html("current document");
  const clients = {claim: async () => {}};
  runInNewContext(source, {URL, Response, fetch: (...args) => network(...args),
    self: {location: {origin}, clients, addEventListener: (type, fn) => handlers.set(type, fn)},
    caches: {open: async () => cache, keys: async () => ["powerhub-shell-v8", "powerhub-shell-v9", "powerhub-assets-v7", "unrelated-cache"],
      delete: async (key) => { deletions.push(key); }}});
  function navigate(path) {
    let response;
    handlers.get("fetch")({request: {url: origin + path, method: "GET", mode: "navigate"},
      respondWith: (result) => { response = result; }});
    return response;
  }
  return {navigate, puts, deletions, setNetwork: (fn) => { network = fn; },
    activate: () => new Promise((resolve, reject) => handlers.get("activate")({waitUntil: promise => promise.then(resolve, reject)}))};
}

test("invoice variants and service endpoints never enter the offline navigation handler", () => {
  const w = worker();
  for (const path of ["/invoice/link", "/INVOICE/link", "/invoice.html", "/invoice", "/api", "/API/Ready", "/Brand-Assets/tenant", "/manus-storage/file"]) {
    assert.equal(w.navigate(path), undefined, path);
  }
  assert.deepEqual(w.puts, []);
});

test("only non-redirected generic shell HTML can be persisted", async () => {
  const w = worker();
  assert.equal(await (await w.navigate("/workspace")).text(), "current document");
  await w.navigate("/workspace?example=private");
  await w.navigate("/field-offline/123");
  w.setNetwork(async () => ({redirected: true, ok: true, headers: new Headers({"content-type": "text/html"})}));
  await w.navigate("/login");
  assert.deepEqual(w.puts, [origin + "/workspace"]);
});

test("a protected SPA route retains a generic offline fallback and old pathname caches are removed", async () => {
  const w = worker();
  w.setNetwork(async () => { throw new Error("offline"); });
  assert.equal(await (await w.navigate("/field-offline/123")).text(), "generic workspace");
  assert.deepEqual(w.puts, []);
  await w.activate();
  assert.deepEqual(w.deletions, ["powerhub-shell-v8"]);
});
