import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { once } from "node:events";
import { request as httpRequest } from "node:http";
import test from "node:test";
import { gzipSync } from "node:zlib";
import { fileURLToPath } from "node:url";
import { assertPagesUploadBounds, inspectPagesUploadArtifact, pagesFreeUploadLimits } from "./artifact-readiness.mjs";

const bundle = new URL("../dist/public/_worker.js", import.meta.url);
const bytes = readFileSync(bundle);
const sourceRevision = execFileSync("git", ["rev-parse", "--verify", "HEAD"], { encoding: "utf8" }).trim();
const buildStamp = JSON.parse(readFileSync(new URL("../dist/public/powerhub-build.json", import.meta.url), "utf8"));
assert.deepEqual(buildStamp, { format: "powerhub-pages-build-v1", revision: sourceRevision });
const bridgeName="powerhub-pages-offline-test-bridge";
let bridgeStarts=0;
globalThis[Symbol.for(bridgeName)]=server=>{
 bridgeStarts+=1;
 return {async fetch(request){
  const path=new URL(request.url).pathname;
  assert.equal(path,"/api/scheduled/process-invoice-notifications");
  assert.equal(request.method,"POST");
  server.listen(0,"127.0.0.1");
  try{
   await once(server,"listening");
   const port=server.address().port;
   return await new Promise((resolve,reject)=>{
    const req=httpRequest({host:"127.0.0.1",port,path,method:"POST",timeout:3000},res=>{
     const chunks=[];
     res.on("data",chunk=>chunks.push(chunk));
     res.once("end",()=>resolve(new Response(Buffer.concat(chunks),{status:res.statusCode,
      headers:Object.entries(res.headers).filter(([,value])=>typeof value==="string")})));
     res.once("error",reject);
    });
    req.once("timeout",()=>req.destroy(new Error("offline fixture timed out")));
    req.once("error",reject);
    req.end();
   });
  }finally{
   await new Promise(resolve=>{server.close(resolve);server.closeAllConnections();});
  }
 }};
};
const hook = registerHooks({
 resolve(specifier, context, nextResolve) {
  if (specifier === "cloudflare:node") {
   return {
    url: "data:text/javascript," + encodeURIComponent(
     'export function httpServerHandler(server) { return globalThis[Symbol.for("powerhub-pages-offline-test-bridge")](server); }'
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
const assertPinnedRealtime = response => {
 const policy=response.headers.get("Content-Security-Policy");
 const connect=policy?.split(";").find(part=>part.trimStart().startsWith("connect-src "));
 assert.equal(connect?.trim(),
  "connect-src 'self' https://cccccccccccccccccccc.supabase.co wss://cccccccccccccccccccc.supabase.co");
};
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
 assert.deepEqual(await health.json(), {status:"ok",service:"powerhub-platform",runtime:"cloudflare-pages",revision:sourceRevision});
 assert.equal(hasNoStore(health),true);
 for(const [path, method] of [["/api/ready","GET"],["/api/mobile/v1/auth/login","POST"],["/api/scheduled/process-invoice-notifications","POST"]]){
  const denied=await worker.fetch(new Request(host+path,{method}),env,{});
  assert.equal(denied.status,503);
  assert.equal((await denied.json()).error,"server_configuration_required");
  assert.equal(hasNoStore(denied),true);
 }
 assert.deepEqual(assetPaths,[]);
 assert.equal(bridgeStarts,0);
 const home=await worker.fetch(new Request(host+"/"),env,{});
 assert.equal(home.status,200);
 assert.equal(home.headers.get("X-Frame-Options"),"DENY");
 assert.match(home.headers.get("Content-Security-Policy"),/frame-ancestors 'none'/);
 assert.equal(hasNoStore(home),true);
 assertPinnedRealtime(home);
 const invoice=await worker.fetch(new Request(host+"/invoice/fixture-token"),env,{});
 assert.equal(invoice.status,200);
 assert.equal(invoice.headers.get("X-Frame-Options"),"SAMEORIGIN");
 assert.match(invoice.headers.get("Content-Security-Policy"),/frame-ancestors 'self'/);
 assert.equal(hasNoStore(invoice),true);
 assertPinnedRealtime(invoice);
 assert.deepEqual(assetPaths,["/","/invoice"]);
 const stamp=await worker.fetch(new Request(host+"/powerhub-build.json"),env,{});
 assert.equal(hasNoStore(stamp),true);
 const staticPost=await worker.fetch(new Request(host+"/",{method:"POST"}),env,{});
 assert.equal(staticPost.status,405);
 assert.deepEqual(assetPaths,["/","/invoice","/powerhub-build.json"]);
});

test("the compiled worker boots actual Express on loopback and keeps scheduled sends paused", async t=>{
 t.mock.method(globalThis,"fetch",()=>{throw new Error("Outbound fetch is forbidden in this fixture");});
 const target="https://cccccccccccccccccccc.supabase.co";
 const local={
  NODE_ENV:"production",
  POWERHUB_CLOUDFLARE_PAGES:"1",
  POWERHUB_PAUSE_SCHEDULED_JOBS:"true",
  POWERHUB_APPROVED_SUPABASE_ORIGIN:target,
  SUPABASE_URL:target,VITE_SUPABASE_URL:target,
  VITE_SUPABASE_PUBLISHABLE_KEY:"sb_publishable_isolated_fixture",
  SUPABASE_SERVICE_ROLE_KEY:"sb_secret_fixture_only_service_role",JWT_SECRET:"fixture-only-synthetic-session-secret",
 };
 const original=Object.fromEntries(Object.keys(local).map(key=>[key,process.env[key]]));
 try {
  Object.assign(process.env,local);
  const env={...local,ASSETS:{fetch(){throw new Error("An API request must never fall back to static assets");}}};
  const scheduled=()=>new Request(host+"/api/scheduled/process-invoice-notifications",{method:"POST"});
  process.env.VITE_SUPABASE_PUBLISHABLE_KEY="sb_publishable_other_fixture";
  const badKey=await worker.fetch(scheduled(),env,{});
  assert.equal(badKey.status,503);
  assert.deepEqual(await badKey.json(),{status:"not_ready",service:"powerhub-platform",error:"server_configuration_required"});
  assert.equal(bridgeStarts,0,"a different Express Auth key must stop before application boot");
  process.env.VITE_SUPABASE_PUBLISHABLE_KEY=local.VITE_SUPABASE_PUBLISHABLE_KEY;
  const invalidSecrets=["short-signing-key",local.VITE_SUPABASE_PUBLISHABLE_KEY];
  for(const invalid of invalidSecrets){
   process.env.JWT_SECRET=invalid;
   const badSecret=await worker.fetch(scheduled(),{...env,JWT_SECRET:invalid},{});
   assert.equal(badSecret.status,503);
   assert.deepEqual(await badSecret.json(),{status:"not_ready",service:"powerhub-platform",error:"server_configuration_required"});
   assert.equal(bridgeStarts,0,"invalid signing configuration cannot boot Express");
  }
  process.env.JWT_SECRET=local.JWT_SECRET;
  for(const invalid of [local.VITE_SUPABASE_PUBLISHABLE_KEY,"sb_publishable_other_fixture","fixture-not-a-secret"]){
   process.env.SUPABASE_SERVICE_ROLE_KEY=invalid;
   const wrongAdmin=await worker.fetch(scheduled(),{...env,SUPABASE_SERVICE_ROLE_KEY:invalid},{});
   assert.equal(wrongAdmin.status,503);
   assert.deepEqual(await wrongAdmin.json(),{status:"not_ready",service:"powerhub-platform",error:"server_configuration_required"});
   assert.equal(bridgeStarts,0,"a public or malformed admin value cannot boot Express");
  }
  process.env.SUPABASE_SERVICE_ROLE_KEY=local.SUPABASE_SERVICE_ROLE_KEY;
  const missingMode={...env};
  delete missingMode.POWERHUB_PAUSE_SCHEDULED_JOBS;
  const edgeDenied=await worker.fetch(scheduled(),missingMode,{});
  assert.equal(edgeDenied.status,410);
  assert.deepEqual(await edgeDenied.json(),{error:"scheduled_jobs_disabled"});
  const alternateCase=await worker.fetch(new Request(host+"/api/Scheduled/fixture",{method:"POST"}),missingMode,{});
  assert.equal(alternateCase.status,410);
  assert.deepEqual(await alternateCase.json(),{error:"scheduled_jobs_disabled"});
  assert.equal(bridgeStarts,0,"an implicit or disagreeing mode must stop at Pages, without invoking Express");
  const denied=await worker.fetch(scheduled(),env,{});
  assert.equal(denied.status,410,"request must reach Express and stop at the scheduler pause");
  assert.deepEqual(await denied.json(),{error:"scheduled_jobs_disabled"});
  assert.equal(hasNoStore(denied),true);
  assert.equal(bridgeStarts,1);
 }finally{
  for(const [key,value] of Object.entries(original)){
   if(value===undefined) delete process.env[key]; else process.env[key]=value;
  }
  delete globalThis[Symbol.for(bridgeName)];
 }
});

test("exact built Pages artifact fits documented Free upload sizes and carries non-authorizing custody", () => {
 const dir = fileURLToPath(new URL("../dist/public", import.meta.url));
 const observed = inspectPagesUploadArtifact(dir, sourceRevision);
 const receipt = JSON.parse(readFileSync(new URL("../dist/pages-artifact-readiness.json", import.meta.url), "utf8"));
 assert.deepEqual(receipt, observed);
 assert.equal(observed.revision, sourceRevision);
 assert.equal(observed.workerBytes, bytes.length);
 assert.equal(observed.workerGzipBytes, gzipSync(bytes).length);
 assert.match(observed.artifactTreeSha256, /^[a-f0-9]{64}$/);
 assert.equal(observed.uploadSizeChecksPassed, true);
 for (const flag of ["hostConnectivityVerified", "startupBudgetVerified", "runtimeCpuBudgetVerified", "dailyRequestBudgetVerified", "deploymentAuthorized", "releaseAuthorized"]) assert.equal(observed[flag], false);
});

test("Free upload validator rejects each exceeded boundary without confusing compressed size or usage quotas", () => {
 const atLimit = { staticFileCount: pagesFreeUploadLimits.staticFiles, largestStaticAssetBytes: pagesFreeUploadLimits.singleStaticAssetBytes, workerBytes: pagesFreeUploadLimits.workerUncompressedBytes };
 assert.doesNotThrow(() => assertPagesUploadBounds(atLimit));
 assert.throws(() => assertPagesUploadBounds({ ...atLimit, staticFileCount: atLimit.staticFileCount + 1 }), /file count/);
 assert.throws(() => assertPagesUploadBounds({ ...atLimit, largestStaticAssetBytes: atLimit.largestStaticAssetBytes + 1 }), /single static asset/);
 assert.throws(() => assertPagesUploadBounds({ ...atLimit, workerBytes: atLimit.workerBytes + 1 }), /uncompressed Worker size/);
 assert.throws(() => assertPagesUploadBounds({ ...atLimit, workerBytes: 0 }), /incomplete/);
 assert.throws(() => assertPagesUploadBounds({ ...atLimit, staticFileCount: NaN }), /Invalid/);
});
