import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import test from "node:test";
import { gzipSync } from "node:zlib";

const bundle = new URL("../dist/public/_worker.js", import.meta.url);
const bytes = readFileSync(bundle);
const hook = registerHooks({
 resolve(specifier, context, nextResolve) {
  if (specifier === "cloudflare:node") {
   return {
    url: "data:text/javascript," + encodeURIComponent(
     'export function httpServerHandler() { throw new Error("Express must not start during this offline smoke test"); }'
    ),
    shortCircuit: true,
   };
  }
  return nextResolve(specifier, context);
 },
});
const { default: worker } = await import(bundle.href);
hook.deregister();
const routes=JSON.parse(readFileSync(new URL("../dist/public/_routes.json",import.meta.url),"utf8"));
assert.ok(routes.include.includes("/*"));
for(const excluded of routes.exclude){
 assert.ok(!["/api","/invoice","/brand-assets","/manus-storage"].some(prefix=>
  excluded===prefix || excluded.startsWith(prefix+"/")));
}
console.log("POWERHUB_PAGES_BUNDLE_BYTES raw=%d gzip=%d",bytes.length,gzipSync(bytes).length);

const host = "https://pages-offline.invalid";
const hasNoStore = response => /no-store/.test(response.headers.get("Cache-Control") ?? "");
test("built Pages adapter routes offline HTML and rejects API work before starting Express", async t => {
 t.mock.method(globalThis,"fetch",() => {throw new Error("Network requests are forbidden in this fixture");});
 const assetPaths=[];
 const env={
  ASSETS:{fetch(request){
   assetPaths.push(new URL(request.url).pathname);
   return new Response("fixture HTML",{headers:{"Content-Type":"text/html","Cache-Control":"public, max-age=600"}});
  }},
  // Explicitly missing required runtime secrets and approval; never borrow process settings.
  POWERHUB_CLOUDFLARE_PAGES:"1",
 };
 const health=await worker.fetch(new Request(host+"/api/health"),env,{});
 assert.equal(health.status,200);
 assert.equal((await health.json()).runtime,"cloudflare-pages");
 assert.equal(hasNoStore(health),true);
 for(const [path, method] of [["/api/ready","GET"],["/api/mobile/v1/auth/login","POST"],["/api/scheduled/process-invoice-notifications","POST"]]){
  const denied=await worker.fetch(new Request(host+path,{method}),env,{});
  assert.equal(denied.status,503);
  assert.equal((await denied.json()).error,"server_configuration_required");
  assert.equal(hasNoStore(denied),true);
 }
 assert.deepEqual(assetPaths,[]);
 const home=await worker.fetch(new Request(host+"/"),env,{});
 assert.equal(home.status,200);
 assert.equal(home.headers.get("X-Frame-Options"),"DENY");
 assert.match(home.headers.get("Content-Security-Policy"),/frame-ancestors 'none'/);
 assert.equal(hasNoStore(home),true);
 const invoice=await worker.fetch(new Request(host+"/invoice/fixture-token"),env,{});
 assert.equal(invoice.status,200);
 assert.equal(invoice.headers.get("X-Frame-Options"),"SAMEORIGIN");
 assert.match(invoice.headers.get("Content-Security-Policy"),/frame-ancestors 'self'/);
 assert.equal(hasNoStore(invoice),true);
 assert.deepEqual(assetPaths,["/","/invoice"]);
 const staticPost=await worker.fetch(new Request(host+"/",{method:"POST"}),env,{});
 assert.equal(staticPost.status,405);
 assert.deepEqual(assetPaths,["/","/invoice"]);
});
