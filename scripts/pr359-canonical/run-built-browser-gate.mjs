import {runPeerRevocationDiagnostic} from "./run-peer-revocation-diagnostic.mjs";
import assert from "node:assert/strict";
import { build, transform } from "esbuild";
import { spawn, spawnSync } from "node:child_process";
import { once } from "node:events";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import { createServer, request } from "node:http";
import { tmpdir } from "node:os";
import { extname, join, resolve } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";
import {projectScopedOfflineDatabase} from "../../client/src/lib/offline-auth.ts";
import {verifySameCycleRecoveryEvidence} from "../pr359-cba-local-browser-evidence.mjs";

assert.equal(process.env.GITHUB_ACTIONS, "true", "disposable CI only");
const realAuth=process.argv.length===3&&process.argv[2]==="--real-local-auth";
assert.ok(realAuth||process.argv.length===2,"no external target accepted");
const ownerProofFlag=process.env.CBA_BUILT_OWNER_PROOF;
const ownerProofTuple=[process.env.CBA_BUILT_OWNER_EMAIL,process.env.CBA_BUILT_OWNER_PASSWORD,process.env.CBA_BUILT_OWNER_SUBJECT];
const ownerProofRequested=ownerProofFlag==="1";
if(ownerProofFlag!==undefined||ownerProofTuple.some(value=>value!==undefined)){
  assert.ok(realAuth&&ownerProofRequested&&ownerProofTuple.every(value=>typeof value==="string"&&value.length>0),
    "owner browser proof requires explicit opt-in and complete disposable credential tuple");
}
const localOrigin=value=>{
  const url=new URL(value);
  assert.equal(url.protocol,"http:");
  assert.equal(url.hostname,"127.0.0.1");
  assert.ok(url.port&&!url.username&&!url.password&&url.pathname==="/"&&!url.search&&!url.hash);
  return url.origin;
};
let appOrigin,authOrigin,email,password,subject,revision,evidencePath,offlineBrowserInput,offlineOutboxModule,receiptJournalModule;
let offlineUiSiteId, mountedIssueDevice;
// Both disposable modules read the same signed lease from one browser origin.
const isolatedLeaseBuildDefines = {"import.meta.env":JSON.stringify({VITE_SUPABASE_URL:"https://offline-key-fixture.invalid"})};
if(realAuth){
  assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");
  appOrigin=localOrigin(process.env.CBA_BROWSER_APP_ORIGIN);
  authOrigin=localOrigin(process.env.CBA_BROWSER_AUTH_PROXY);
  email=process.env.CBA_BROWSER_EMAIL;
  password=process.env.CBA_BROWSER_PASSWORD;
  subject=process.env.CBA_BROWSER_SUBJECT;
  assert.equal(email,"cba-mobile-http-reader@example.invalid");
  assert.ok(typeof password==="string"&&password.length>=48);
  assert.ok(typeof subject==="string"&&/^[a-f0-9-]{36}$/.test(subject));
  assert.ok(process.env.CBA_BROWSER_AUTH_KEY?.length>20);
  revision=process.env.GITHUB_SHA;
  assert.match(revision??"",/^[0-9a-f]{40}$/);
  const runnerTemp=process.env.RUNNER_TEMP;
  assert.ok(runnerTemp&&resolve(runnerTemp)===runnerTemp);
  evidencePath=join(runnerTemp,"cba-local-browser-evidence.json");
  let input="";
  for await(const chunk of process.stdin){
    input+=chunk;
    assert.ok(input.length<=16384,"bounded disposable browser evidence input");
  }
  offlineBrowserInput=JSON.parse(input);
  offlineUiSiteId=offlineBrowserInput?.binding?.siteId;
  assert.ok(offlineBrowserInput?.binding?.userId===subject
    &&Number.isSafeInteger(offlineBrowserInput.binding.userPk)&&offlineBrowserInput.binding.userPk>0&&typeof offlineBrowserInput?.token==="string"
    &&offlineBrowserInput.token.length<2048&&offlineBrowserInput.publicKey?.kty==="EC"
    &&offlineBrowserInput.publicKey.crv==="P-256"&&!Object.hasOwn(offlineBrowserInput.publicKey,"d"),
    "disposable grant and public verification pin");
  const bundled=await build({entryPoints:["scripts/pr359-canonical/offline-reading-browser-proof.ts"],
    bundle:true,platform:"browser",format:"esm",target:"es2022",write:false,define:isolatedLeaseBuildDefines});
  offlineOutboxModule=bundled.outputFiles[0].text;
  receiptJournalModule=(await transform(await readFile("client/src/lib/quick-receipt-journal.ts","utf8"),
    {loader:"ts",format:"esm",target:"es2022"})).code;
}
const root = resolve("dist/public");
let index;
const offlineAuthFixtureModule = (await transform(
  await readFile("client/src/lib/offline-auth.ts","utf8"),
  {loader:"ts",format:"esm",target:"es2022",
    define:isolatedLeaseBuildDefines},
)).code;
const chrome = ["google-chrome", "chromium", "chromium-browser"].find(name =>
  spawnSync("which", [name], { stdio: "ignore" }).status === 0);
assert.ok(chrome, "Chrome/Chromium unavailable");

const coldRoot="/__cba-offline-cold/";
const coldAssets=[coldRoot,coldRoot+"bootstrap.js",coldRoot+"queue.js"];
let coldNetworkClosed=false;
let coldNetworkRequests=0;
let coldReceiptReconnect=false;
let blockedWorkerUpdateChecks=0;
const unexpectedColdResources=new Set();
let unavailable = false;
// Static fixture phase labels for transport diagnostics, never script or payload data.
let cdpPhase="bootstrap";
// Armed only after the real disposable mounted browser captures its own draft.
let mountedReview;
// Set only from the real disposable owner's successful clipboard action;
// never print the public invoice token or allow other public SPA routes.
let ownerSharedInvoicePath=null;
const offlineNavigations = new Set();
const applicationCalls = [];
let successfulMe=0,successfulPassword=0;
const mime = {
  ".js": "text/javascript", ".css": "text/css", ".json": "application/json",
  ".svg": "image/svg+xml", ".png": "image/png", ".woff2": "font/woff2",
};
const server = createServer(async (req, res) => {
  const { pathname,search } = new URL(req.url, "http://127.0.0.1");
  if (pathname.startsWith("/api/trpc/")) applicationCalls.push(pathname);
  if(realAuth&&pathname.startsWith(coldRoot)){
    if(coldNetworkClosed){
      // Chromium may check the service worker script once the test returns
      // online. Deny the update without serving any cached shell material.
      if(coldReceiptReconnect && req.method==="GET" && !search &&
        pathname===coldRoot+"worker.js" && req.headers["service-worker"]==="script"){
        blockedWorkerUpdateChecks++;
        res.writeHead(503,{"Cache-Control":"no-store"});
        return res.end();
      }
      coldNetworkRequests++;
      const resource=pathname.slice(coldRoot.length);
      unexpectedColdResources.add(["", "worker.js", "bootstrap.js", "queue.js"].includes(resource) ? resource || "document" : "other");
      req.socket.destroy();
      return;
    }
    if(req.method!=="GET"||search){res.statusCode=404;return res.end();}
    res.setHeader("Cache-Control","no-store");
    res.setHeader("Content-Security-Policy","default-src 'self'; object-src 'none'; base-uri 'none'");
    res.setHeader("Content-Type","text/javascript; charset=utf-8");
    if(pathname===coldRoot){
      res.setHeader("Content-Type","text/html; charset=utf-8");
      return res.end('<!doctype html><title>Disposable cold readings</title><script type="module" src="./bootstrap.js"></script>');
    }
    if(pathname===coldRoot+"queue.js")return res.end(offlineOutboxModule);
    if(pathname===coldRoot+"bootstrap.js"){
      const {publicKey,binding,subscriberId,expiresAt}=offlineBrowserInput;
      const trusted={publicKey,binding,subscriberId,expiresAt};
      return res.end(`import {inspectColdOutbox,inspectColdClock,confirmColdReconnect,countColdPending} from "./queue.js";
        const pins=${JSON.stringify(trusted)};
        window.inspectColdOutbox=()=>inspectColdOutbox(pins);
        window.inspectColdClock=(now)=>inspectColdClock(pins,now);
        window.confirmColdReconnect=(draft,receipt)=>confirmColdReconnect(pins.binding,draft,receipt);
        window.countColdPending=()=>countColdPending(pins.binding);
      `);
    }
    if(pathname===coldRoot+"worker.js")return res.end(`
      const assets=${JSON.stringify(coldAssets)};
      self.addEventListener("install",event=>event.waitUntil((async()=>{
        const cache=await caches.open("cba-cold-fixture-static");
        await cache.addAll(assets);
        await self.skipWaiting();
      })()));
      self.addEventListener("activate",event=>event.waitUntil(self.clients.claim()));
      self.addEventListener("fetch",event=>{
        const url=new URL(event.request.url);
        if(event.request.method==="GET"&&url.origin===self.location.origin&&!url.search&&assets.includes(url.pathname))
          event.respondWith(caches.open("cba-cold-fixture-static").then(cache=>cache.match(event.request))
            .then(response=>response??Response.error()));
      });
    `);
    res.statusCode=404;
    return res.end();
  }
  if (unavailable) {
    if (req.method === "GET" && (["/workspace", "/readings"].includes(pathname) || (realAuth && pathname===`/field-offline/${offlineUiSiteId}`))) offlineNavigations.add(pathname + search);
    req.socket.destroy();
    return;
  }
  res.setHeader("Cache-Control", "no-store");
  res.setHeader("Content-Security-Policy", "default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; object-src 'none'; base-uri 'none'");
  const isPassword=req.method==="POST"&&pathname==="/auth/v1/token"&&search==="?grant_type=password";
  const isRefresh=req.method==="POST"&&pathname==="/auth/v1/token"&&search==="?grant_type=refresh_token";
  const isApp=pathname==="/api/health"||pathname.startsWith("/api/trpc/");
  if(realAuth&&(isPassword||isRefresh||isApp)){
    // Only the harness's loopback services are reachable and no credentials
    // or response bodies are written to the diagnostic log.
    const target=new URL(isApp?appOrigin:authOrigin);
    target.pathname=pathname;
    target.search=search;
    const incoming=request(target,{method:req.method,headers:{...req.headers,host:target.host}},upstream=>{
      if(upstream.statusCode===200&&isPassword)successfulPassword++;
      if(upstream.statusCode===200&&req.method==="POST"&&pathname==="/api/trpc/powerhub.offlineReadings.issue"){
        mountedIssueDevice=req.headers["x-powerhub-device-id"];
      }
      if(upstream.statusCode===200&&pathname==="/api/trpc/auth.me"&&req.headers.authorization?.startsWith("Bearer "))successfulMe++;
      if(mountedReview?.device===req.headers["x-powerhub-device-id"]&&req.method==="POST"&&
         pathname==="/api/trpc/powerhub.offlineReadings.reconnectReview"){
        const probe=mountedReview;
        let body="";
        upstream.setEncoding("utf8");
        upstream.on("data",chunk=>{
          if(body.length<=16384)body+=chunk;
          if(body.length>16384)upstream.destroy();
        });
        upstream.on("error",()=>{if(!res.headersSent)res.writeHead(502);res.end();});
        upstream.on("end",()=>{
          const attempt=++probe.responses;
          let receipt;
          try{
            const decoded=JSON.parse(body);
            const batched=new URLSearchParams(search).get("batch")==="1";
            const envelope=batched?(Array.isArray(decoded)&&decoded.length===1?decoded[0]:null):decoded;
            receipt=envelope?.result?.data?.json;
          }catch{}
          if(upstream.statusCode!==200||receipt?.status!=="pending_review"||
             receipt?.readingValue!=="80.25"||!Number.isSafeInteger(receipt.readingId)||
             (attempt===1 ? receipt.replayed!==false :
               attempt!==2||receipt.replayed!==true||receipt.readingId!==probe.savedId)){
            probe.invalid=true;
            return res.writeHead(502).end();
          }
          if(attempt===1){
            probe.savedId=receipt.readingId;
            // Commit succeeded upstream, but the browser receives no receipt.
            return res.writeHead(503).end();
          }
          res.writeHead(200,{"Content-Type":"application/json"});
          return res.end(body);
        });
        return;
      }
      res.writeHead(upstream.statusCode??502,upstream.headers);
      upstream.pipe(res);
    });
    incoming.on("error",()=>{if(!res.headersSent)res.writeHead(502);res.end();});
    req.pipe(incoming);
    return;
  }
  if(req.method==="GET"&&pathname==="/__cba-offline-key-fixture"){
    res.setHeader("Content-Type","text/html; charset=utf-8");
    return res.end("<!doctype html><title>Disposable offline key fixture</title>");
  }
  if(realAuth&&req.method==="GET"&&!search&&pathname==="/__cba-receipt-journal"){
    res.setHeader("Cache-Control","no-store");
    res.setHeader("Content-Security-Policy","default-src 'self'; object-src 'none'; base-uri 'none'");
    res.setHeader("Content-Type","text/html; charset=utf-8");
    return res.end("<!doctype html><title>Disposable receipt journal</title>");
  }
  if(realAuth&&req.method==="GET"&&!search&&pathname==="/__cba-receipt-journal.js"){
    res.setHeader("Cache-Control","no-store");
    res.setHeader("Content-Type","text/javascript; charset=utf-8");
    return res.end(receiptJournalModule);
  }
  if(realAuth&&req.method==="GET"&&pathname==="/__cba-offline-outbox-proof.js"){
    res.setHeader("Content-Type","text/javascript; charset=utf-8");
    return res.end(offlineOutboxModule);
  }
  if(req.method==="GET"&&pathname==="/__cba-offline-key-module.js"){
    res.setHeader("Content-Type","text/javascript; charset=utf-8");
    return res.end(offlineAuthFixtureModule);
  }
  // Serve only the fixture's exact mounted field route, and only in real-auth mode.
  const isMountedFieldFixture = realAuth && Number.isSafeInteger(offlineUiSiteId) &&
    offlineUiSiteId > 0 && pathname === `/field-offline/${offlineUiSiteId}`;
  // Only the explicitly opted-in real-auth owner fixture needs these
  // additional ordinary built SPA routes. No generic fallback or API route.
  const isBuiltOwnerFixture = realAuth && ownerProofRequested &&
    (["/subscribers", "/company-accounts", "/invoices"].includes(pathname) ||
      (ownerSharedInvoicePath!==null && pathname===ownerSharedInvoicePath && !search));
  if (req.method === "GET" && (["/", "/workspace", "/login", "/readings", "/profile"].includes(pathname) ||
    (realAuth && pathname === "/collections") || isMountedFieldFixture || isBuiltOwnerFixture)) {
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
let child, ws, peerSocket, browserSocket;
let stderr = "";
async function stopBrowser(){
  if (child?.pid && child.exitCode === null && child.signalCode === null) {
    const stopped = once(child, "exit");
    child.kill("SIGTERM");
    const timer = setTimeout(() => child.kill("SIGKILL"), 3000);
    try { await stopped; } finally { clearTimeout(timer); }
  }
}
try {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  const origin = "http://127.0.0.1:" + server.address().port;
  if(realAuth){
    // Only public build configuration is inherited by the build subprocess.
    const env={PATH:process.env.PATH,HOME:process.env.HOME,TMPDIR:process.env.TMPDIR,
      GITHUB_ACTIONS:"true",VITE_SUPABASE_URL:origin,
      VITE_SUPABASE_PUBLISHABLE_KEY:process.env.CBA_BROWSER_AUTH_KEY,
      VITE_POWERHUB_CBA_OFFLINE_PUBLIC_JWK:JSON.stringify(offlineBrowserInput.publicKey)};
    const build=spawn("pnpm",["build"],{env,stdio:"inherit"});
    const [status]=await once(build,"exit");
    assert.equal(status,0,"production browser build");
  }
  index=await readFile(join(root,"index.html"));
  // A flaky runner launch must not rerun an application or authorization test.
  // Retry only the empty browser bootstrap, on a clean profile and ephemeral port.
  const {port,target}=await (async()=>{
    for(let attempt=1;attempt<=2;attempt++){
      let startupError;
      const attemptProfile=await mkdtemp(join(profile,"attempt-"));
      stderr="";
      child=spawn(chrome, ["--headless=new", "--no-sandbox", "--disable-dev-shm-usage",
        "--disable-background-networking", "--disable-component-update", "--no-first-run",
        "--remote-debugging-address=127.0.0.1", "--remote-debugging-port=0",
        "--user-data-dir="+attemptProfile, "about:blank"],{stdio:["ignore","ignore","pipe"]});
      child.once("error",error=>{startupError=error;});
      child.stderr.on("data",data=>{stderr=(stderr+data).slice(-4000);});
      const ensureRunning=()=>{
        if(startupError)throw startupError;
        if(child.exitCode!==null||child.signalCode!==null)throw new Error("Chromium exited before navigation");
      };
      try{
        const port=await until("Chromium debugging port unavailable",async()=>{
          ensureRunning();
          try{
            const [value]=(await readFile(join(attemptProfile,"DevToolsActivePort"),"utf8")).split("\n");
            return /^\d+$/.test(value)&&Number(value)>0&&Number(value)<=65535&&value;
          }catch(error){if(error?.code!=="ENOENT")throw error;}
        });
        const target=await until("Chromium page target unavailable",async()=>{
          ensureRunning();
          const response=await fetch("http://127.0.0.1:"+port+"/json/list",{signal:AbortSignal.timeout(1000)})
            .catch(()=>null);
          if(!response?.ok)return;
          const entries=await response.json().catch(()=>null);
          if(Array.isArray(entries))return entries.find(entry=>entry.type==="page"&&entry.url==="about:blank");
        });
        return {port,target};
      }catch(error){
        await stopBrowser();
        if(attempt===2)throw new Error("Chromium bootstrap failed before navigation: "+error.message+"\n"+stderr,{cause:error});
        console.warn("PR359_CBA_CHROMIUM_BOOTSTRAP_RETRY: "+error.message);
      }
    }
  })();
  const connectTarget=async description=>{
    assert.ok(description.webSocketDebuggerUrl.startsWith("ws://127.0.0.1:" + port + "/"));
    const socket=new WebSocket(description.webSocketDebuggerUrl);
    await once(socket,"open");
    let nextId=0;
    const pending=new Map();
    socket.addEventListener("message",event=>{
      const response=JSON.parse(event.data);
      pending.get(response.id)?.(response);
    });
    const send=(method,params,sessionId)=>new Promise((done,fail)=>{
      const id=++nextId;
      const timer=setTimeout(()=>{pending.delete(id);fail(new Error("Chromium timed out: "+method+
        " phase="+cdpPhase+" socket_state="+socket.readyState+" browser_running="+
        Boolean(child?.pid&&child.exitCode===null&&child.signalCode===null)));},8000);
      pending.set(id,response=>{
        clearTimeout(timer);pending.delete(id);
        response.error?fail(new Error(response.error.message)):done(response.result);
      });
      socket.send(JSON.stringify({id,method,params,...(sessionId ? {sessionId} : {})}));
    });
    const evalInTab=async (expression,sessionId)=>{
      const response=await send("Runtime.evaluate",{expression,returnByValue:true,awaitPromise:true},sessionId);
      return response.result?.value;
    };
    return {socket,send,evalInTab};
  };
  const primary=await connectTarget(target);
  ws=primary.socket;
  const {send:cdp,evalInTab:evaluate}=primary;
  const loginReady = `location.pathname === "/login" &&
    [...document.querySelectorAll("form button[type=submit]")].some(button => button.textContent.trim() === "تسجيل الدخول")`;
  const navigate = async suffix => {
    const result = await cdp("Page.navigate", { url: origin + "/workspace?" + suffix });
    assert.ok(!result.errorText, result.errorText);
    await until("Built workspace did not render the login form: " + suffix, () => evaluate(`(${loginReady}) && performance.getEntriesByType("navigation")[0]?.name === ${JSON.stringify(origin + "/workspace?" + suffix)}`));
  };

  // Force concurrent first-time key generation in two real same-origin tabs.
  // The synthetic identity never enters the application, auth server or active profile.
  cdpPhase="isolated-key-fixture";
  const isolatedFixture=await connectTarget(await (await fetch("http://127.0.0.1:"+port+"/json/version")).json());
  let durableReviewAcknowledgement;
  let mountedFieldQueueEvidence,verificationOnlyReconnectVerified=false,sameCycleRecoveryEvidence;
  const {browserContextId:fixtureContext}=await isolatedFixture.send("Target.createBrowserContext",{});
  try {
    const fixtureTabs=await Promise.all([0,1].map(async ()=>{
      const {targetId}=await isolatedFixture.send("Target.createTarget",{url:"about:blank",browserContextId:fixtureContext});
      const {sessionId}=await isolatedFixture.send("Target.attachToTarget",{targetId,flatten:true});
      const nav=await isolatedFixture.send("Page.navigate",{url:origin+"/__cba-offline-key-fixture"},sessionId);
      assert.ok(!nav.errorText,nav.errorText);
      const evaluateFixture=expression=>isolatedFixture.evalInTab(expression,sessionId);
      await until("Offline key fixture did not load",()=>evaluateFixture(
        'document.title==="Disposable offline key fixture"'));
      return evaluateFixture;
    }));
    const issueTime=Date.now();
    await Promise.all(fixtureTabs.map(async evaluateFixture=>{
      assert.equal(await evaluateFixture(`(async()=>{
        const lease=await import("/__cba-offline-key-module.js");
        window.fixtureLease=lease;
        const generate=crypto.subtle.generateKey.bind(crypto.subtle);
        crypto.subtle.generateKey=async (...args)=>{
          const key=await generate(...args);
          return await new Promise(resolve=>{window.releaseFixtureKey=()=>resolve(key);});
        };
        const now=Date.now;
        Date.now=()=>${issueTime};
        window.fixtureRenewal=lease.renewOfflineAuthLease("disposable-browser-key-race")
          .finally(()=>{Date.now=now;delete crypto.subtle.generateKey;});
        return true;
      })()`),true);
    }));
    await Promise.all(fixtureTabs.map(evaluateFixture=>until("Tab did not generate its candidate key",
      ()=>evaluateFixture('typeof window.releaseFixtureKey==="function"'))));
    const settleKey=`(async()=>{
      window.releaseFixtureKey();
      const lease=await window.fixtureRenewal;
      const stored=await new Promise((resolve,reject)=>{
        const opening=indexedDB.open("powerhub-offline-auth");
        opening.onerror=()=>reject(opening.error);
        opening.onsuccess=()=>{
          const db=opening.result;
          const read=db.transaction("lease").objectStore("lease").get("active");
          read.onerror=()=>{db.close();reject(read.error);};
          read.onsuccess=()=>{db.close();resolve(read.result);};
        };
      });
      return {lease,signature:stored?.signature};
    })()`;
    const first=await fixtureTabs[0](settleKey);
    const second=await fixtureTabs[1](settleKey);
    assert.equal(first?.lease?.issuedAt,issueTime);
    assert.deepEqual(second?.lease,first.lease);
    assert.ok(typeof first.signature==="string"&&first.signature.length>30);
    assert.ok(first.signature===second.signature,"a late same-scope renewal must reuse the first signing key");
    for(const evaluateFixture of fixtureTabs) assert.deepEqual(
      await evaluateFixture('window.fixtureLease.getValidOfflineAuthLease("disposable-browser-key-race")'),first.lease);
    console.log("PR359_NATIVE_BUILT_PEER_FIRST_OFFLINE_KEY_PASS shared_origin=true two_key_candidates=true winner_reused=true both_verify=true; disposable only");
    if(realAuth){
      const initialCalls=applicationCalls.length;
      const {targetId:journalTarget}=await isolatedFixture.send("Target.createTarget",{url:"about:blank",browserContextId:fixtureContext});
      const {sessionId:journalSession}=await isolatedFixture.send("Target.attachToTarget",{targetId:journalTarget,flatten:true});
      const journalTab=expression=>isolatedFixture.evalInTab(expression,journalSession);
      const journalUrl=origin+"/__cba-receipt-journal";
      const nav=await isolatedFixture.send("Page.navigate",{url:journalUrl},journalSession);
      assert.ok(!nav.errorText,nav.errorText);
      await until("Disposable receipt journal did not load",()=>journalTab('document.title==="Disposable receipt journal"'));
      const bootJournal=async()=>assert.deepEqual(await journalTab(`(async()=>{
        const {createQuickReceiptJournal}=await import("/__cba-receipt-journal.js");
        window.receiptJournal=createQuickReceiptJournal(sessionStorage,41,73);
        window.receiptJournalBoot=crypto.randomUUID();
        return window.receiptJournal.read();
      })()`),{state:"empty"});
      const A="abcdef12-3456-7890-abcd-ef1234567890",B="abcdef12-3456-7890-abcd-ef1234567891";
      const pending={state:"pending",operationId:A};
      await bootJournal();
      assert.equal(await journalTab(`window.receiptJournal.stage(${JSON.stringify(A)})`),true);
      const reloadJournal=async expected=>{
        const previous=await journalTab("window.receiptJournalBoot");
        assert.match(previous??"",/^[a-f0-9-]{36}$/);
        await isolatedFixture.send("Page.reload",{ignoreCache:true},journalSession);
        await until("Receipt journal did not start a fresh document",()=>journalTab(
          'document.title==="Disposable receipt journal" && document.readyState==="complete" && !window.receiptJournalBoot'));
        const boot=await journalTab(`(async()=>{
          const {createQuickReceiptJournal}=await import("/__cba-receipt-journal.js");
          window.receiptJournal=createQuickReceiptJournal(sessionStorage,41,73);
          window.receiptJournalBoot=crypto.randomUUID();
          return {boot:window.receiptJournalBoot,slot:window.receiptJournal.read()};
        })()`);
        assert.match(boot?.boot??"",/^[a-f0-9-]{36}$/);
        assert.notEqual(boot.boot,previous);
        assert.deepEqual(boot.slot,expected);
      };
      await reloadJournal(pending);
      assert.equal(await journalTab(`window.receiptJournal.stage(${JSON.stringify(B)})`),false);
      const unresolved=await journalTab(`(async()=>{
        const journal=window.receiptJournal;
        const unknown=await journal.resolve(async()=>({state:"unresolved"}),()=>true);
        const unavailable=await journal.resolve(async()=>{throw Error("synthetic read unavailable");},()=>true);
        let generation=1, release;
        const hold=new Promise(resolve=>{release=resolve;});
        const original=generation;
        const inflight=journal.resolve(()=>hold,()=>generation===original);
        generation++; generation++; // Same actor and site after leaving and returning.
        release({state:"confirmed"});
        return {unknown,unavailable,stale:await inflight,slot:journal.read()};
      })()`);
      assert.deepEqual(unresolved,{unknown:"unresolved",unavailable:"unresolved",stale:"unresolved",slot:pending});
      await reloadJournal(pending);
      assert.equal(await journalTab(`window.receiptJournal.resolve(async(site,operation)=>
        ({state:site===73&&operation===${JSON.stringify(A)}?"confirmed":"unresolved"}),()=>true)`),"cleared");
      await reloadJournal({state:"empty"});
      assert.equal(applicationCalls.length,initialCalls,"disposable journal called a production application API");
      await isolatedFixture.send("Target.closeTarget",{targetId:journalTarget});
      console.log("PR359_NATIVE_SAME_TAB_RECEIPT_RELOAD_FIXTURE_PASS native_session_storage=true hard_reload=true stale_and_unknown_retained=true exact_positive_cleared=true status_transport=synthetic production_ui=false");
    }
    if(realAuth){
      const callsAtStart=applicationCalls.length;
      // Native IDB cycle rollover with independently signed synthetic grants.
      // Bundle the actual signing primitives for Node only: extensionless TS
      // imports are not natively resolvable by this .mjs runner.
      const signingBundle=await build({stdin:{contents:'export {signOfflineReadingGrant} from "./server/offline-reading-grant.ts"; export {signOfflineReadingRoster} from "./shared/offline-reading-roster.ts";',resolveDir:process.cwd(),loader:"ts"},
       bundle:true,platform:"node",format:"esm",target:"node20",write:false});
      const {signOfflineReadingGrant,signOfflineReadingRoster}=await import("data:text/javascript;base64,"+Buffer.from(signingBundle.outputFiles[0].text).toString("base64"));
      const seconds=Math.floor(Date.now()/1000),boundary=Math.floor(seconds/86400)*86400;
      const iso=s=>new Date(s*1000).toISOString(),inclusive=s=>iso(s-1).replace(".000Z",".999999Z"),cycleKey=s=>"WEEKLY:"+iso(s).slice(0,10);
      const keys=await crypto.subtle.generateKey({name:"ECDSA",namedCurve:"P-256"},true,["sign","verify"]);
      const identity={userId:crypto.randomUUID(),userPk:98231,tenantId:98232,siteId:98233,deviceId:crypto.randomUUID()};
      const make=async(start,end,iat,expiresAt)=>{
       const binding={...identity,cycleKey:cycleKey(start),cycleStartAt:iso(start),cycleEndAt:inclusive(end)};
       const token=await signOfflineReadingGrant(keys.privateKey,binding,iat,expiresAt);
       return {binding,token,expiresAt,roster:await signOfflineReadingRoster(keys.privateKey,token,[23])};
      };
      const oldIat=boundary-300,oldClock=(oldIat+10)*1000;
      const rolloverFixture={publicKey:await crypto.subtle.exportKey("jwk",keys.publicKey),
       oldGrant:await make(boundary-7*86400,boundary,oldIat,boundary-1),
       newGrant:await make(boundary,boundary+7*86400,seconds,seconds+1800),oldClock,
       oldDraft:{subscriberId:23,clientOperationId:crypto.randomUUID(),readingValue:"101.25",readingAt:new Date(oldClock).toISOString()},
       newDraft:{subscriberId:23,clientOperationId:crypto.randomUUID(),readingValue:"102.50",readingAt:iso(seconds)}};
      const {targetId:rolloverTarget}=await isolatedFixture.send("Target.createTarget",{url:"about:blank",browserContextId:fixtureContext});
      try{
       const {sessionId:rolloverSession}=await isolatedFixture.send("Target.attachToTarget",{targetId:rolloverTarget,flatten:true});
       const rollEval=expression=>isolatedFixture.evalInTab(expression,rolloverSession);
       const rollNet=offline=>isolatedFixture.send("Network.emulateNetworkConditions",{offline,latency:0,downloadThroughput:0,uploadThroughput:0,connectionType:offline?"none":"ethernet"},rolloverSession);
       const nav=await isolatedFixture.send("Page.navigate",{url:origin+"/__cba-offline-key-fixture"},rolloverSession);assert.ok(!nav.errorText);
       const load=async()=>{
        await until("Rollover fixture did not load",()=>rollEval('document.title==="Disposable offline key fixture"'));
        assert.equal(await rollEval('(async()=>{window.rolloverModule=await import("/__cba-offline-outbox-proof.js");return typeof window.rolloverModule.inspectRollover;})()'),"function");
       };
       await load();await isolatedFixture.send("Network.enable",{},rolloverSession);await rollNet(true);
       await until("Rollover fixture not offline",()=>rollEval("navigator.onLine===false"));
       const f=JSON.stringify(rolloverFixture);
       assert.equal(await rollEval("window.rolloverModule.seedRollover("+f+")"),true);
       await rollNet(false);await until("Rollover fixture not online",()=>rollEval("navigator.onLine===true"));
       assert.equal(await rollEval("window.rolloverModule.archiveRollover("+f+")"),true);
       const reload=async()=>{
        assert.equal(await rollEval("window.rolloverDocument=true;true"),true);
        await isolatedFixture.send("Page.reload",{ignoreCache:true},rolloverSession);
        await until("Rollover needs fresh document",()=>rollEval('document.title==="Disposable offline key fixture"&&!window.rolloverDocument'));
        await load();
       };
       const expected={activeExact:true,archiveExact:true,oldPendingExact:true,newPendingExact:true,oldAuthorizationDenied:true,wrongScopeEmpty:true,financialOutboxUntouched:true};
       await reload();assert.deepEqual(await rollEval("window.rolloverModule.inspectRollover("+f+",false)"),expected);
       await rollNet(true);await until("Fresh rollover capture not offline",()=>rollEval("navigator.onLine===false"));
       assert.equal(await rollEval("window.rolloverModule.captureRolloverNew("+f+")"),true);
       await rollNet(false);await until("Rollover reload online state",()=>rollEval("navigator.onLine===true"));
       await reload();assert.deepEqual(await rollEval("window.rolloverModule.inspectRollover("+f+",true)"),expected);
       assert.equal(applicationCalls.length,callsAtStart,"rollover fixture called app");
       console.log("PR359_NATIVE_FIELD_ROLLOVER_CUSTODY_PASS native_idb=true independently_signed=true revoked_archive_no_write=true stale_cas_denied=true hard_reloads=2 old_pending_retained=true active_new_capture=true old_scope_expired=true wrong_scope_empty=true provider_calls=0");
      }finally{await isolatedFixture.send("Target.closeTarget",{targetId:rolloverTarget});}
      await runPeerRevocationDiagnostic({cdp:isolatedFixture,origin,fixture:offlineBrowserInput,until});
      const {targetId}=await isolatedFixture.send("Target.createTarget",{url:"about:blank",browserContextId:fixtureContext});
      const {sessionId}=await isolatedFixture.send("Target.attachToTarget",{targetId,flatten:true});
      const nav=await isolatedFixture.send("Page.navigate",{url:origin+"/__cba-offline-key-fixture"},sessionId);
      assert.ok(!nav.errorText,"offline outbox isolated document");
      const inTab=expression=>isolatedFixture.evalInTab(expression,sessionId);
      await until("Offline outbox document did not load",()=>inTab('document.title==="Disposable offline key fixture"'));
      assert.equal(await inTab('(async()=>{window.offlineOutboxProof=(await import("/__cba-offline-outbox-proof.js")).proveOfflineOutbox;return typeof window.offlineOutboxProof;})()'),"function");
      await isolatedFixture.send("Network.enable",{},sessionId);
      await isolatedFixture.send("Network.emulateNetworkConditions",{
        offline:true,latency:0,downloadThroughput:0,uploadThroughput:0,connectionType:"none",
      },sessionId);
      await until("Chromium offline state unavailable",()=>inTab("navigator.onLine===false"));
      const result=await inTab(`(async()=>{
        const run=window.offlineOutboxProof; delete window.offlineOutboxProof;
        try{return await run(${JSON.stringify(offlineBrowserInput)});}
        catch(error){return {failed:true,errorType:error instanceof DOMException?"dom":"javascript"};}
      })()`);
      assert.deepEqual(result,{
        blockedStorageNoLateMutation:true,lateGrantScopeDenied:true,
        disconnected:true,emptyInitial:true,wrongDeviceDenied:true,wrongIdentityDenied:true,wrongNumericIdentityDenied:true,
        wrongSiteDenied:true,expiryDenied:true,wrongSubscriberDenied:true,tamperedRosterDenied:true,deniedBeforeWrite:true,lateCaptureScopeDenied:true,saved:true,replay:true,changedReplayDenied:true,
        oneExactReading:true,neverAttempted:true,financialOutboxUntouched:true,
      },"real signed proof may write only one local pending reading while disconnected");
      assert.equal(applicationCalls.length,callsAtStart,"isolated queue proof called a protected application API");
      console.log("PR359_NATIVE_OFFLINE_GRANT_LATE_SCOPE_DENIED native_idb_get=true stale_scope_no_write=true");
      console.log("PR359_NATIVE_OFFLINE_CAPTURE_LATE_SCOPE_DENIED native_idb_get=true stale_scope_no_write=true");
      console.log("PR359_NATIVE_SIGNED_OFFLINE_OUTBOX_PASS real_committed_grant=true disconnected=true pending_only=true exact_replay_one=true identity_device_site_expiry_denied=true numeric_identity_signed=true signed_roster=true tampered_roster_denied=true financial_outbox_untouched=true protected_calls=0 issuance_enabled=false");
      // Precache a pinned, test-only shell before disconnecting. Grant storage is
      // separate and supplies neither a key nor a scope nor an access token.
      const setNetwork=offline=>isolatedFixture.send("Network.emulateNetworkConditions",{
        offline,latency:0,downloadThroughput:0,uploadThroughput:0,connectionType:offline?"none":"ethernet",
      },sessionId);
      await setNetwork(false);
      const cold=await isolatedFixture.send("Page.navigate",{url:origin+coldRoot},sessionId);
      assert.ok(!cold.errorText,"disposable cold fixture did not load");
      await until("Cold fixture bootstrap did not load",()=>inTab('typeof window.inspectColdOutbox==="function"'));
      assert.equal(await inTab(`(async()=>{
        await navigator.serviceWorker.register("./worker.js");
        const grants=await caches.open("cba-cold-fixture-grant");
        await grants.put("./local-grant",new Response(${JSON.stringify(JSON.stringify({token:offlineBrowserInput.token,roster:offlineBrowserInput.roster}))}));
        window.cbaPreviousDocument=true;
        return true;
      })()`),true);
      await until("Cold fixture service worker did not take control",()=>inTab('navigator.serviceWorker.controller?.scriptURL.endsWith("/__cba-offline-cold/worker.js")'));
      coldNetworkClosed=true;
      const expiresAt=offlineBrowserInput.expiresAt;
      assert.ok(Number.isSafeInteger(expiresAt));
      offlineBrowserInput=undefined;
      await setNetwork(true);
      await isolatedFixture.send("Page.reload",{},sessionId);
      await until("Cold fixture did not reload from cache",()=>inTab(
        'navigator.onLine===false && !window.cbaPreviousDocument && typeof window.inspectColdOutbox==="function"'));
      const {draft:cachedDraft,...coldResult}=await inTab("window.inspectColdOutbox()");
      assert.ok(cachedDraft&&cachedDraft.readingValue==="123.45","missing pending draft from cold IndexedDB");
      assert.deepEqual(coldResult,{disconnected:true,controlled:true,valid:true,expiryDenied:true,pendingSurvives:true,neverAttempted:true,financialOutboxUntouched:true});
      assert.equal(coldNetworkRequests,0,"cold shell used the server");
      assert.equal(applicationCalls.length,callsAtStart,"cold shell called an application API");
      console.log("PR359_NATIVE_SIGNED_OFFLINE_COLD_RELOAD_PASS new_document=true cache_only=true pinned_scope=true exactly_one_pending=true expiry_denied=true protected_calls=0 issuance_enabled=false");
      const expectedClockBoundary={unrelatedScopeNotTreatedAsExpired:true,draftStillPending:true};
      const verifiedExpired={...expectedClockBoundary,allowed:false,authenticatedExpiry:true,expiredRosterHidden:true};
      assert.deepEqual(await inTab(`window.inspectColdClock(${expiresAt-1})`),
        {...expectedClockBoundary,allowed:true,authenticatedExpiry:false,expiredRosterHidden:null},
        "grant valid immediately before signed expiry");
      assert.deepEqual(await inTab(`window.inspectColdClock(${expiresAt})`),
        verifiedExpired,"exact authenticated expiry persists without exposing the roster");
      assert.equal(await inTab("window.cbaExpiryDocument=true"),true);
      await isolatedFixture.send("Page.reload",{},sessionId);
      await until("Expiry test did not get a fresh offline document",()=>inTab(
        'navigator.onLine===false && !window.cbaExpiryDocument && typeof window.inspectColdClock==="function"'));
      const rewound=await inTab(`window.inspectColdClock(${expiresAt-1})`);
      assert.deepEqual(rewound,verifiedExpired,"after reload and rewind genuine expiry remains distinguishable so drafts can be recovered without reviving the grant");
      assert.equal(coldNetworkRequests,0,"clock proof used the server");
      assert.equal(applicationCalls.length,callsAtStart,"clock proof called an application API");
      console.log("PR359_NATIVE_SIGNED_OFFLINE_CLOCK_FLOOR_PASS pre_expiry_allowed=true exact_expiry_denied=true rewind_after_reload_denied=true authenticated_expiry_retained=true expired_roster_hidden=true pending_draft_retained=true wrong_scope_not_expired=true protected_calls=0 issuance_enabled=false");
      // Receipt application has a real online-state gate. Resume connectivity
      // without making shell files available or permitting application requests.
      coldReceiptReconnect=true;
      await setNetwork(false);
      await until("Cold browser connectivity did not recover",()=>inTab("navigator.onLine===true"));
      assert.ok(process.connected&&typeof process.send==="function","disposable reconnect harness unavailable");
      const receipt=once(process,"message",{signal:AbortSignal.timeout(60_000)});
      process.send({type:"cba-cached-review-draft",draft:cachedDraft});
      const [acknowledgement]=await receipt;
      assert.equal(acknowledgement.type,"cba-cached-review-receipt");
      assert.equal(acknowledgement.passed,true);
      assert.equal(acknowledgement.verificationOnlyReconnectVerified,true,"missing authenticated key-withdrawal proof");
      verificationOnlyReconnectVerified=true;
      sameCycleRecoveryEvidence=verifySameCycleRecoveryEvidence(acknowledgement.sameCycleRecoveryEvidence);
      const appliedReceipt=await inTab(`window.confirmColdReconnect(${JSON.stringify(cachedDraft)},${JSON.stringify(acknowledgement.receipt)})`);
      assert.deepEqual(appliedReceipt,
        {wasPending:true,malformed:true,wrongOperation:true,wrongDevice:true,kept:true,committed:true,retry:true,pending:0,financialOutboxUntouched:true});
      assert.equal(await inTab("window.cbaReceiptDocument=true"),true);
      await setNetwork(true);
      await isolatedFixture.send("Page.reload",{},sessionId);
      await until("Receipt proof did not get a fresh offline document",()=>inTab(
        'navigator.onLine===false && !window.cbaReceiptDocument && typeof window.countColdPending==="function"'));
      const pendingAfterReload=await inTab("window.countColdPending()");
      assert.equal(pendingAfterReload,0,"a committed receipt survives Chromium reload");
      assert.equal(coldNetworkRequests,0,"receipt proof requested a cold resource: "+[...unexpectedColdResources].sort().join(","));
      assert.equal(applicationCalls.length,callsAtStart,"offline browser used a general application endpoint");
      console.log("PR359_NATIVE_READING_REVIEW_DURABLE_ACK_PASS missing_response_preserves=true wrong_receipt_preserves=true wrong_device_preserves=true exact_replay_ack=true pending_after_reload=0 blocked_worker_updates="+blockedWorkerUpdateChecks+" shell_requests=0");
      durableReviewAcknowledgement={pendingBeforeAcknowledgement:appliedReceipt.wasPending?1:0,
        missingAndMismatchedReceiptsRetainedDraft:appliedReceipt.malformed&&appliedReceipt.wrongOperation&&appliedReceipt.kept,
        wrongDeviceRetainedDraft:appliedReceipt.wrongDevice&&appliedReceipt.kept,
        exactAuthenticatedReplayAcknowledged:acknowledgement.receipt.replayed===true&&appliedReceipt.committed&&appliedReceipt.retry,
        pendingAfterReload,financialOutboxUntouched:appliedReceipt.financialOutboxUntouched,
        protectedCallsFromColdShell:applicationCalls.length-callsAtStart,runtimeEnabled:false};
    }
  } finally {
    await isolatedFixture.send("Target.disposeBrowserContext",{browserContextId:fixtureContext});
    isolatedFixture.socket.close();
  }

  cdpPhase="workspace-cold-navigation";
  await navigate("cold");
  cdpPhase="workspace-worker-control";
  await until("Production service worker did not claim the document", () =>
    evaluate('navigator.serviceWorker.controller?.scriptURL.endsWith("/sw.js?v=9")'));
  if(realAuth){
    const readLease=`(async()=>{
      if(!(await indexedDB.databases()).some(d=>d.name==="powerhub-offline-auth")) return null;
      return await new Promise(resolve=>{
        const opening=indexedDB.open("powerhub-offline-auth");
        opening.onerror=()=>resolve(null);
        opening.onsuccess=()=>{
          const db=opening.result;
          if(!db.objectStoreNames.contains("lease")){db.close();resolve(null);return;}
          const read=db.transaction("lease").objectStore("lease").get("active");
          read.onerror=()=>{db.close();resolve(null);};
          read.onsuccess=()=>{
            const row=read.result; db.close();
            resolve(row&&typeof row.signature==="string"&&row.signature.length>30?
              {userId:row.userId,issuedAt:row.issuedAt,expiresAt:row.expiresAt}:null);
          };
        };
      });
    })()`;
    const cachedProfileState=`(async()=>{
      const subject=${JSON.stringify(subject)};
      const name=${JSON.stringify(projectScopedOfflineDatabase("powerhub-offline-cache",origin))};
      if(!(await indexedDB.databases()).some(d=>d.name===name)) return "missing";
      return new Promise(resolve=>{
        const opening=indexedDB.open(name);
        opening.onerror=()=>resolve("unavailable");
        opening.onsuccess=()=>{
          const db=opening.result;
          if(!db.objectStoreNames.contains("auth-users")){db.close();resolve("unavailable");return;}
          const read=db.transaction("auth-users").objectStore("auth-users").get(subject);
          read.onerror=()=>{db.close();resolve("unavailable");};
          read.onsuccess=()=>{
            const row=read.result; db.close();
            if(!row){resolve("missing");return;}
            try {
              const user=JSON.parse(row.serializedUser)?.json;
              resolve(row.userId===subject&&user?.openId===subject&&Number.isSafeInteger(user.id)&&user.id>0
                ?"bound":"invalid");
            } catch {resolve("invalid");}
          };
        };
      });
    })()`;
    assert.equal(await evaluate(readLease),null,"new browser cannot start with a lease");
    assert.equal(await evaluate(cachedProfileState),"missing","new browser cannot start with a cached profile");
    const submitFixturePassword=async (evaluateInProfile,loginEmail=email,loginPassword=password)=>{
      assert.equal(await evaluateInProfile(`(()=>{
        const set=Object.getOwnPropertyDescriptor(HTMLInputElement.prototype,"value").set;
        for(const [id,value] of [["email",${JSON.stringify(loginEmail)}],["password",${JSON.stringify(loginPassword)}]]){
          const el=document.getElementById(id); if(!el)return false;
          set.call(el,value);el.dispatchEvent(new Event("input",{bubbles:true}));
        }
        return true;
      })()`),true);
      await until("Login form remained disabled after entering fixture credentials",()=>evaluateInProfile(
        'document.querySelector("#email")?.form?.querySelector("button[type=submit]")?.disabled === false'));
      await evaluateInProfile('document.querySelector("#email").form.requestSubmit()');
    };
    await submitFixturePassword(evaluate);
    const lease=await until("Real sign-in did not persist a validated browser lease",async()=>{
      if(successfulPassword!==1||successfulMe===0||await evaluate(loginReady))return false;
      return await evaluate(readLease);
    });
    assert.equal(lease.userId,subject,"lease belongs to the real GoTrue identity");
    await until("Online validation did not durably cache the matching GoTrue profile",async()=>
      await evaluate(cachedProfileState)==="bound");
    assert.equal(lease.expiresAt-lease.issuedAt,48*60*60*1000);
    const firstMe=successfulMe;
    const reload=await cdp("Page.navigate",{url:origin+"/workspace?authenticated-reload"});
    assert.ok(!reload.errorText);
    const refreshedLease=await until("Authenticated reload did not validate online again",async()=>{
      if(successfulMe<=firstMe||await evaluate(loginReady))return false;
      const value=await evaluate(readLease);
      return value?.issuedAt>lease.issuedAt&&value;
    });
    assert.equal(refreshedLease.userId,subject);
    assert.equal(successfulPassword,1,"reload did not request a second password");
    unavailable=true;
    const beforeOfflineMe=successfulMe;
    const offlineUrl=origin+"/workspace?authenticated-origin-down";
    const offline=await cdp("Page.navigate",{url:offlineUrl});
    assert.ok(!offline.errorText,offline.errorText);
    await until("Origin-loss reload did not restore the local lease and preserve the permission gate",async()=>{
      if(!offlineNavigations.has("/workspace?authenticated-origin-down"))return false;
      return await evaluate(`performance.getEntriesByType("navigation")[0]?.name===${JSON.stringify(offlineUrl)}
        && location.pathname==="/workspace" && !(${loginReady})
        && document.querySelector('[role="alert"] h1')?.textContent==="تعذر التحقق من الصلاحيات"`);
    });
    assert.deepEqual(await evaluate(readLease),refreshedLease,"offline reload must not renew the lease");
    assert.equal(successfulMe,beforeOfflineMe,"no successful profile reads while origin is down");
    assert.equal(await evaluate(cachedProfileState),"bound","origin-loss reload retained the same cached identity");
    console.log("PR359_NATIVE_BUILT_REAL_AUTH_ONLINE_RELOAD_LEASE_PASS real_password=1 authenticated_reload=true lease_hours=48 origin_loss=true offline_lease_unchanged=true permissions_fail_closed=true");

    // The preceding Android HTTP fixture submitted this exact synthetic reading.
    // Exercise the production browser UI over the real server and cloned DB,
    // not a mocked API or just the persisted auth lease.
    const committedReading = `[...document.querySelectorAll("tbody tr")].filter(row => {
      const cells = [...row.cells].map(cell => cell.textContent?.trim());
      return cells[0] === "CB-A mobile HTTP subscriber" && cells[2] === "25.500"
        && cells[4] === "بانتظار المراجعة";
    }).length`;
    const go = async path => {
      const result = await cdp("Page.navigate", { url: origin + path });
      assert.ok(!result.errorText, result.errorText);
    };
    const readingURL = "/readings?android-reading-after-reconnect";
    unavailable = false;
    const beforeReadingReconnect = applicationCalls.length;
    const isInvoiceMessagingList=path=>path.split(",").some(procedure=>
      procedure.endsWith("powerhub.invoices.page") || procedure.endsWith("powerhub.notifications.list"));
    await go(readingURL);
    await until("Committed Android reading was not displayed exactly once after reconnect", () =>
      evaluate(`location.href === ${JSON.stringify(origin + readingURL)} && (${committedReading}) === 1`));
    const recoveredOutboxReading = `[...document.querySelectorAll("tbody tr")].filter(row => {
      const cells = [...row.cells].map(cell => cell.textContent?.trim());
      return cells[0] === "CB-A mobile outbox subscriber" && cells[2] === "26.000"
        && cells[4] === "بانتظار المراجعة";
    }).length`;
    await until("Recovered Android outbox reading was not displayed exactly once", () =>
      evaluate(`(${recoveredOutboxReading}) === 1`));
    assert.ok(!applicationCalls.slice(beforeReadingReconnect).some(isInvoiceMessagingList),
      "readings-only identity must not query invoice or delivery lists on the readings page");
    console.log("PR359_NATIVE_BUILT_READINGS_ONLY_MESSAGING_LISTS_NOT_REQUESTED_PASS");
    console.log("PR359_NATIVE_BUILT_RECOVERED_ANDROID_OUTBOX_READING_PASS reading_rows=1 pending_review=true; disposable only");
    assert.equal(successfulPassword,1,"restoring server connectivity did not require a new password");

    // The real application has the independent public pin at build time.
    // This browser is not the grant fixture's device: do not copy its grant
    // into the live profile or weaken the persistent reservation.
    assert.ok(Number.isSafeInteger(offlineUiSiteId)&&offlineUiSiteId>0);
    const beforeFieldUi=applicationCalls.length;
    await go("/field-offline/"+offlineUiSiteId);
    await until("Mounted signed field queue did not render for the authenticated reader",()=>evaluate(
      'document.querySelector("h1")?.textContent==="القراءات الميدانية دون اتصال" && document.body.textContent.includes("إصدار أو تجديد التصريح") && document.body.textContent.includes("لا يوجد تصريح محفوظ لهذا الفرع والجهاز")'));
    assert.ok(!applicationCalls.slice(beforeFieldUi).some(path=>path.split(",").some(
      procedure=>/powerhub\.(payments|invoices|notifications|reports|settlements)\./.test(procedure))),
      "isolated field queue must not query financial or messaging endpoints");
    mountedFieldQueueEvidence={realAuth:true,independentPublicPin:true,foreignDeviceGrantNotLoaded:true,financialOrMessagingQueries:0};
    console.log("PR359_NATIVE_BUILT_MOUNTED_FIELD_QUEUE_PASS real_auth=true independently_pinned=true no_other_device_grant=true no_financial_queries=true");

    const beforeForbidden = applicationCalls.length;
    const collectionsURL = "/collections?reader-denied";
    await go(collectionsURL);
    await until("Reading-only identity did not see a fresh permission denial for collections", () =>
      evaluate(`location.href === ${JSON.stringify(origin + collectionsURL)}
        && document.querySelector('[role="alert"] h1')?.textContent === "هذه الصفحة ليست ضمن صلاحيات حسابك"`));
    assert.ok(!applicationCalls.slice(beforeForbidden).some(path => path.split(",").some(
      procedure => procedure.endsWith("powerhub.payments.page"))),
      "rejected route must not mount the protected payment list");
    console.log("PR359_NATIVE_BUILT_ANDROID_READING_AFTER_RECONNECT_PASS reading_rows=1 pending_review=true collections_denied=true no_payment_list_request=true");
    // A separate browser context is a distinct device, not a peer tab.
    // Use only the ordinary sign-in form and a disposable local identity.
    await go("/readings?active-device");
    await until("First device did not load authorized readings",()=>evaluate(`(${committedReading})===1`));
    const browser=await connectTarget(await (await fetch("http://127.0.0.1:"+port+"/json/version")).json());
    browserSocket=browser.socket;
    const {browserContextId}=await browser.send("Target.createBrowserContext",{});
    try {
      const {targetId}=await browser.send("Target.createTarget",{url:"about:blank",browserContextId});
      const {sessionId}=await browser.send("Target.attachToTarget",{targetId,flatten:true});
      const evaluateOther=expression=>browser.evalInTab(expression,sessionId);
      const otherNavigation=await browser.send("Page.navigate",{url:origin+"/login"},sessionId);
      assert.ok(!otherNavigation.errorText,otherNavigation.errorText);
      await until("Isolated device did not load the login form",()=>evaluateOther(loginReady));
      assert.equal(await evaluateOther(readLease),null);
      const beforeOtherPassword=successfulPassword;
      await submitFixturePassword(evaluateOther);
      await until("Second device did not show the server device restriction after valid sign-in",async()=>
        successfulPassword===beforeOtherPassword+1 && await evaluateOther(
          `location.pathname==="/login" && document.body.textContent.includes("الحساب مقيد بجهاز آخر")`));
      assert.equal(await evaluateOther(readLease),null,"device conflict must not create an offline lease");
      assert.equal(await evaluateOther(committedReading),0,"denied device cannot render the reading");
      assert.equal(await evaluate(committedReading),1,"existing device keeps its authorized view");
    } finally {
      await browser.send("Target.disposeBrowserContext",{browserContextId});
      browserSocket.close();
    }
    console.log("PR359_NATIVE_BUILT_SINGLE_DEVICE_PASS valid_second_password=true second_device_denied=true no_second_lease=true first_device_retained=true");

    // Log out through the mounted UI while the PowerHub origin is lost.
    // Neither the SDK's persistent token nor the signed lease may restore it
    // on a service-worker reload or after the origin returns.
    await go("/readings?offline-logout");
    await until("Readings and logout control must be mounted first",()=>evaluate(
      `(${committedReading}) === 1 && [...document.querySelectorAll('button[aria-label="تسجيل الخروج"]')]
       .some(button=>!button.disabled&&button.getClientRects().length>0)`));
    // The second already-mounted tab must also hide its private content,
    // without a reload or a network round trip to clear its UI.
    const peerResult=await fetch("http://127.0.0.1:"+port+"/json/new?about:blank",{method:"PUT"});
    assert.equal(peerResult.status,200,"open second same-profile tab");
    const peerTarget=await peerResult.json();
    const peer=await connectTarget(peerTarget);
    peerSocket=peer.socket;
    const peerUrl=origin+"/readings?offline-logout-peer";
    const peerNavigation=await peer.send("Page.navigate",{url:peerUrl});
    assert.ok(!peerNavigation.errorText,peerNavigation.errorText);
    await until("Second tab did not render authorized readings before logout",()=>peer.evalInTab(
      `location.href===${JSON.stringify(peerUrl)} && (${committedReading})===1`));
    const hasStoredToken='Object.keys(localStorage).some(key=>/^sb-.+-auth-token$/.test(key))';
    assert.equal(await evaluate(hasStoredToken),true,"real sign-in must have a persistent SDK token before logout");
    assert.equal((await evaluate(readLease))?.userId,subject);
    unavailable=true;
    const signedInReadsBeforeLogout=successfulMe;
    await evaluate(`[...document.querySelectorAll('button[aria-label="تسجيل الخروج"]')]
       .find(button=>!button.disabled&&button.getClientRects().length>0)?.click()`);
    await until("Offline logout must clear both live and durable browser authorization",async()=>{
      return await evaluate(loginReady) && await evaluate(readLease)===null && await evaluate(hasStoredToken)===false
        && await evaluate(cachedProfileState)==="missing";
    });
    await until("Other mounted tab retained authorization after explicit offline logout",async()=>{
      return await peer.evalInTab(`(${loginReady}) && (${committedReading})===0
        && performance.getEntriesByType("navigation")[0]?.name===${JSON.stringify(peerUrl)}`);
    });
    const countAfterLogout=applicationCalls.length;
    await navigate("offline-logout-reload");
    assert.ok(offlineNavigations.has("/workspace?offline-logout-reload"),"origin-loss reload was exercised");
    assert.equal(await evaluate(readLease),null);
    assert.equal(await evaluate(hasStoredToken),false);
    assert.equal(await evaluate(committedReading),0);
    unavailable=false;
    await navigate("after-offline-logout-reconnect");
    assert.equal(await evaluate(readLease),null);
    assert.equal(await evaluate(hasStoredToken),false);
    assert.equal(await evaluate(committedReading),0);
    assert.equal(await evaluate(cachedProfileState),"missing","reconnect cannot revive the cached profile");
    assert.equal(await peer.evalInTab(loginReady),true,"peer stayed signed out after reconnect");
    assert.equal(await peer.evalInTab(committedReading),0);
    assert.equal(successfulMe,signedInReadsBeforeLogout,"the logged-out browser did not revalidate old credentials");
    assert.equal(successfulPassword,2,"one ordinary sign-in per distinct profile");
    assert.deepEqual(applicationCalls.slice(countAfterLogout),[],"an explicitly logged-out browser cannot request protected procedures");
    console.log("PR359_NATIVE_BUILT_EXPLICIT_OFFLINE_LOGOUT_PASS token_removed=true lease_revoked=true origin_loss_reload_signed_out=true reconnect_requires_sign_in=true");
    console.log("PR359_NATIVE_BUILT_CACHED_PROFILE_LIFECYCLE_PASS identity_bound=true origin_loss_retained=true logout_removed=true reconnect_did_not_revive=true");
    console.log("PR359_NATIVE_BUILT_OFFLINE_LOGOUT_PEER_TAB_PASS authorized_before=true private_view_unmounted=true no_peer_reload=true reconnect_signed_out=true");
    // Use a fresh real profile after proving explicit logout. Chromium pins
    // time only for this tab and removes the SDK token at document start.
    // The original signed IndexedDB lease and profile are left untouched.
    const removedPeer=await fetch("http://127.0.0.1:"+port+"/json/close/"+encodeURIComponent(peerTarget.id));
    assert.equal(removedPeer.status,200);
    peerSocket.close(); peerSocket=null;
    await go("/login");
    await until("Fresh expiry fixture must show login",()=>evaluate(loginReady));
    const meBeforeExpiry=successfulMe;
    await submitFixturePassword(evaluate);
    const expiryLease=await until("Fresh sign-in did not persist both signed lease and bound profile",async()=>{
      if(successfulPassword!==3||successfulMe<=meBeforeExpiry||await evaluate(loginReady))return false;
      return await evaluate(cachedProfileState)==="bound" && await evaluate(readLease);
    });
    assert.equal(expiryLease.userId,subject);
    assert.equal(expiryLease.expiresAt-expiryLease.issuedAt,48*3_600_000);
    // Establish that this very route displayed fixture data and requested its
    // protected reader before testing an origin-down navigation to the same route.
    const callsBeforeExpiryBaseline=applicationCalls.length;
    const isProtectedReadingCall=path=>path.split(",").some(p=>p.includes("powerhub.readings."));
    const isFreshBranchAccessCall=path=>path.split(",").some(p=>p.endsWith("powerhub.staff.myAccess"));
    await go("/readings?lease-expiry-online-baseline");
    await until("Expiry baseline did not mount the protected readings page",async()=>
      applicationCalls.slice(callsBeforeExpiryBaseline).some(isProtectedReadingCall)
      && await evaluate(`location.pathname==="/readings" && (${committedReading})===1`));
    const baselineLease=await until("Online readings navigation did not settle its renewed lease",async()=>{
      const value=await evaluate(readLease);
      return value?.issuedAt>expiryLease.issuedAt&&value;
    });
    assert.equal(baselineLease?.userId,subject);
    assert.equal(baselineLease.expiresAt-baselineLease.issuedAt,48*3_600_000);
    const meDuringExpiry=successfulMe;
    const callsBeforeExpiry=applicationCalls.length;
    unavailable=true;
    await cdp("Page.enable");
    const closedBoundary=`((${loginReady}) ||
      [...document.querySelectorAll("h1")].some(x=>
        ["تعذر التحقق من الجلسة","لم يكتمل التحقق من الجلسة","تعذر التحقق من الصلاحيات"].includes(x.textContent?.trim())))`;
    const fieldPath="/field-offline/"+offlineUiSiteId;
    // The real field route must remain closed on both cold expiry and
    // rewind, without using the fixture grant issued to another device.
    const closedFieldBoundary=`( (${closedBoundary}) ||
      (document.querySelector("h1")?.textContent==="القراءات الميدانية دون اتصال" &&
       document.body.textContent.includes("القراءات المحلية غير متاحة لهذا الحساب أو الجهاز.")) )
      && !document.querySelector("select") &&
      ![...document.querySelectorAll("button")].some(b=>/إصدار أو تجديد التصريح|استرداد مسودات|إرسال القراءات للمراجعة/.test(b.textContent??""))`;
    async function reloadAtOfflineExpiry(suffix, nowMs, leaseExpected, routePath="/readings", routeBoundary=closedBoundary){
      const {identifier}=await cdp("Page.addScriptToEvaluateOnNewDocument",{source:`(() => {
        Object.defineProperty(Date,"now",{value:()=>${nowMs},writable:false,configurable:false});
        for(const key of Object.keys(localStorage)){
          if(/^sb-.+-auth-token$/.test(key))localStorage.removeItem(key);
        }
        globalThis.__cbaPinnedLeaseBoundary=true;
      })();`});
      assert.ok(identifier);
      const path=routePath+"?"+suffix;
      try {
        await go(path);
        await until("Native expiry probe did not complete: "+suffix,async()=>{
          if(!offlineNavigations.has(path))return false;
          if(!await evaluate(`performance.getEntriesByType("navigation")[0]?.name===${JSON.stringify(origin+path)}
            && globalThis.__cbaPinnedLeaseBoundary===true && Date.now()===${nowMs}
            && !(${hasStoredToken}) && (${committedReading})===0
            && ![...document.querySelectorAll("h1")].some(x=>x.textContent?.trim()==="إضافة قراءة") && (${routeBoundary})`))return false;
          const observed=await evaluate(readLease);
          return leaseExpected ? observed!==null : observed===null;
        });
        assert.deepEqual(await evaluate(readLease),leaseExpected?baselineLease:null);
        assert.equal(await evaluate(cachedProfileState),"bound","expiry must not require deleting the profile to deny the trusted lease");
        assert.equal(successfulMe,meDuringExpiry);
      } finally {
        await cdp("Page.removeScriptToEvaluateOnNewDocument",{identifier});
      }
    }
    await reloadAtOfflineExpiry("signed-lease-before-expiry",baselineLease.expiresAt-1,true);
    await reloadAtOfflineExpiry("field-lease-at-expiry",baselineLease.expiresAt,false,fieldPath,closedFieldBoundary);
    await reloadAtOfflineExpiry("field-lease-after-clock-rewind",baselineLease.expiresAt-1,false,fieldPath,closedFieldBoundary);
    assert.ok(!applicationCalls.slice(callsBeforeExpiry).some(path=>path.split(",").some(
      procedure=>/powerhub\.(offlineReadings|payments|invoices|notifications|reports|settlements)\./.test(procedure))),
      "cold denied field route must not call recovery, issuance, financial data or messaging");
    console.log("PR359_NATIVE_BUILT_FIELD_COLD_EXPIRY_DENIAL_PASS simulated_clock=true exact_expiry_denied=true rewind_denied=true no_field_finance_or_messaging_calls=true");
    await reloadAtOfflineExpiry("signed-lease-at-expiry",baselineLease.expiresAt,false);
    await reloadAtOfflineExpiry("signed-lease-after-clock-rewind",baselineLease.expiresAt-1,false);
    assert.ok(!applicationCalls.slice(callsBeforeExpiry).some(isProtectedReadingCall),
      "cold denied reading route must not request protected reading data or writes from the origin");
    console.log("PR359_NATIVE_BUILT_SIGNED_LEASE_EXPIRY_DENIAL_PASS clock_simulated=true stored_before=true purged_at_expiry=true rewind_does_not_revive=true retained_profile=true no_successful_auth_refresh=true protected_readings_route_denied=true no_protected_reading_calls=true");
    // Reconnecting after expiry is not a sign-in. Recovery must use fresh
    // GoTrue authentication, then the normal protected readings gate.
    const callsBeforeExpiryReconnect=applicationCalls.length;
    const passwordsBeforeExpiryReconnect=successfulPassword;
    unavailable=false;
    const expiryReconnectPath="/readings?expired-lease-reconnect";
    await go(expiryReconnectPath);
    // Page.navigate can return while evaluation still sees the prior offline
    // login document. Before typing, require the new real-clock document.
    await until("Expired lease reconnect did not show sign-in in a new online document",()=>
      evaluate(`(${loginReady}) && globalThis.__cbaPinnedLeaseBoundary!==true
        && performance.getEntriesByType("navigation")[0]?.name===${JSON.stringify(origin+expiryReconnectPath)}`));
    assert.equal(await evaluate(readLease),null);
    assert.equal(await evaluate(hasStoredToken),false);
    assert.equal(await evaluate(committedReading),0);
    assert.equal(successfulMe,meDuringExpiry);
    assert.equal(successfulPassword,passwordsBeforeExpiryReconnect);
    assert.ok(!applicationCalls.slice(callsBeforeExpiryReconnect).some(isProtectedReadingCall));
    await submitFixturePassword(evaluate);
    const recoveredLease=await until("Fresh password after expiry did not establish an authenticated lease",async()=>{
      if(successfulPassword!==passwordsBeforeExpiryReconnect+1||successfulMe<=meDuringExpiry)return false;
      const lease=await evaluate(readLease);
      return lease?.userId===subject && lease.issuedAt>baselineLease.issuedAt && lease;
    });
    assert.equal(recoveredLease.expiresAt-recoveredLease.issuedAt,48*3_600_000);
    // The fixture has an explicit technician override (recordReadings and
    // accessFieldApp only). The permission gate redirects the workspace to
    // the first permitted operation: /readings, not a settled /workspace.
    // The exact stored reading can be hydrated for the same identity. Require
    // a new branch access request before rendering it, not a forced refetch
    // of the already warm readings list. The earlier online baseline proves
    // that the list is obtained through the real protected reader.
    try {
      await until("Fresh sign-in after expiry did not land on branch-verified readings",async()=>
        applicationCalls.slice(callsBeforeExpiryReconnect).some(isFreshBranchAccessCall)
        && await evaluate(`location.pathname==="/readings" && (${hasStoredToken})
          && (${committedReading})===1`));
    } catch (error) {
      const observed=await evaluate(`({
        destination:["/","/login","/workspace","/readings","/subscribers","/mobile-sync"].includes(location.pathname)
          ? location.pathname : "other",
        token:${hasStoredToken},
        readingPresent:(${committedReading})===1,
        pendingPermission:[...document.querySelectorAll('[role="status"]')].some(e=>e.textContent?.includes("جارٍ التحقق من صلاحيات الصفحة")),
        denied:!!document.querySelector('[role="alert"] h1'),
        bodyReady:document.readyState==="complete"
      })`).catch(()=>({unavailable:true}));
      console.log("PR359_NATIVE_BUILT_EXPIRED_LEASE_REAUTH_SCOPE_STATE "+JSON.stringify({
        ...observed, branchAccessRequested:applicationCalls.slice(callsBeforeExpiryReconnect).some(isFreshBranchAccessCall),
        readingRequested:applicationCalls.slice(callsBeforeExpiryReconnect).some(isProtectedReadingCall),
      }));
      throw error;
    }
    const callsAfterExpirySignIn=applicationCalls.length;
    const recoveryPath="/readings?fresh-password-after-expiry";
    await go(recoveryPath);
    await until("New authenticated document did not stay on the readings route",()=>
      evaluate(`location.href===${JSON.stringify(origin+recoveryPath)} && !(${loginReady})
        && performance.getEntriesByType("navigation")[0]?.name===${JSON.stringify(origin+recoveryPath)}`));
    await until("Authenticated readings reload did not revalidate the branch",()=>
      applicationCalls.slice(callsAfterExpirySignIn).some(isFreshBranchAccessCall));
    await until("Fresh password after expiry did not render the committed reading",()=>
      evaluate(`location.href===${JSON.stringify(origin+recoveryPath)} && (${committedReading})===1`));
    assert.ok(!applicationCalls.slice(callsBeforeExpiryReconnect).some(isInvoiceMessagingList),
      "reauthentication and reload must not request invoice or delivery lists for the readings-only identity");
    console.log("PR359_NATIVE_BUILT_EXPIRED_LEASE_REAUTH_PASS reconnect_did_not_revive=true renewed_after_password=true permitted_first_route=true protected_reading_restored=true authenticated_reload=true branch_revalidated=true no_invoice_messaging_lists=true");
    // A distinct authorized GoTrue fixture avoids reusing a grant or editing
    // the prior reader's immutable device receipt. No key or grant enters IPC.
    const mountedSubject=process.env.CBA_MOUNTED_FIELD_SUBJECT;
    const mountedPassword=process.env.CBA_MOUNTED_FIELD_PASSWORD;
    const mountedSubscriber=Number(process.env.CBA_MOUNTED_FIELD_SUBSCRIBER);
    assert.match(mountedSubject??"",/^[a-f0-9-]{36}$/);
    assert.notEqual(mountedSubject,subject);
    assert.ok(mountedPassword?.length>=48&&Number.isSafeInteger(mountedSubscriber)&&mountedSubscriber>0);
    const askMountedParent=async message=>{
      assert.ok(process.connected);
      const ac=new AbortController();
      try{
        const reply=once(process,"message",{signal:AbortSignal.any([ac.signal,AbortSignal.timeout(20000)])});
        process.send(message);
        const [response]=await reply;
        assert.deepEqual(response,{type:message.type+"-ack",passed:true},"independent mounted fixture receipt");
      }finally{ac.abort();}
    };
    const mounted=await connectTarget(await (await fetch("http://127.0.0.1:"+port+"/json/version")).json());
    try {
      const {browserContextId}=await mounted.send("Target.createBrowserContext",{});
      try{
        const {targetId}=await mounted.send("Target.createTarget",{url:"about:blank",browserContextId});
        // CDP offline emulation is scoped to a target. Disconnecting a
        // debugger socket alone leaves its authenticated page online, so
        // retire the previous phase's tab before measuring the shared origin.
        assert.equal((await mounted.send("Target.closeTarget",{targetId:target.id})).success,true);
        await until("Earlier application targets are still alive",async()=>{
          const {targetInfos}=await mounted.send("Target.getTargets",{});
          return targetInfos.filter(info=>info.type==="page"&&
            (info.targetId===targetId||info.url.startsWith(origin+"/"))).map(info=>info.targetId).join(",")===targetId;
        });
        const {sessionId}=await mounted.send("Target.attachToTarget",{targetId,flatten:true});
        const inTab=expression=>mounted.evalInTab(expression,sessionId);
        const tabGo=async path=>{
          const result=await mounted.send("Page.navigate",{url:origin+path},sessionId);
          assert.ok(!result.errorText,result.errorText);
        };
        const beforePassword=successfulPassword;
        await tabGo("/workspace?mounted-own-device");
        await until("Second fixture login did not load",()=>inTab(loginReady));
        await submitFixturePassword(inTab,"cba-mounted-field-reader@example.invalid",mountedPassword);
        await until("Second fixture did not establish an independent signed lease",async()=>
          successfulPassword===beforePassword+1 && (await inTab(readLease))?.userId===mountedSubject);
        const fieldPath="/field-offline/"+offlineUiSiteId;
        const fieldButton='[...document.querySelectorAll("button")].find(b=>b.textContent.trim()==="إصدار أو تجديد التصريح"&&!b.disabled)';
        await tabGo(fieldPath+"?authorized-mounted-online");
        await until("Authorized field app is not ready on the second device",()=>
          inTab(`Boolean((${fieldButton}) && navigator.serviceWorker.controller?.scriptURL.endsWith("/sw.js?v=9"))`));
        await askMountedParent({type:"cba-mounted-field-arm"});
        assert.equal(await inTab(`(()=>{(${fieldButton}).click();return true;})()`),true);
        await until("Real field UI did not issue and store a matching grant",()=>inTab(
          'document.body.textContent.includes("تم حفظ تصريح القراءات لهذا الجهاز والفرع.")&&document.body.textContent.includes("التصريح صالح حتى")'));
        assert.ok(typeof mountedIssueDevice==="string"&&/^[a-f0-9-]{36}$/.test(mountedIssueDevice));
        await askMountedParent({type:"cba-mounted-field-seal",deviceId:mountedIssueDevice});
        assert.equal(await inTab("globalThis.cbaOriginalMountedDocument=true"),true);
        await mounted.send("Network.enable",{},sessionId);
        await mounted.send("Network.emulateNetworkConditions",{
          offline:true,latency:0,downloadThroughput:0,uploadThroughput:0,connectionType:"none",
        },sessionId);
        const callsBeforeCapture=applicationCalls.length;
        unavailable=true; // The service worker must not fetch through the fixture origin.
        const coldPath=fieldPath+"?authorized-mounted-cold";
        await tabGo(coldPath);
        const rosterOption=`document.querySelector('select[aria-label="المشترك"] option[value="${mountedSubscriber}"]')`;
        await until("Cold mounted field did not restore its own signed roster without network",()=>inTab(
          `navigator.onLine===false && navigator.serviceWorker.controller?.scriptURL.endsWith("/sw.js?v=9") &&
          location.search==="?authorized-mounted-cold" && !globalThis.cbaOriginalMountedDocument &&
          Boolean(${rosterOption})`));
        assert.equal(await inTab(`(()=>{
          const option=${rosterOption};
          const select=option.closest("select");
          const input=document.querySelector('input[aria-label="قراءة العداد"]');
          Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype,"value").set.call(select,option.value);
          select.dispatchEvent(new Event("change",{bubbles:true}));
          Object.getOwnPropertyDescriptor(HTMLInputElement.prototype,"value").set.call(input,"80.25");
          input.dispatchEvent(new Event("input",{bubbles:true}));
          return true;
        })()`),true);
        assert.equal(await inTab(`(()=>{const input=document.querySelector('input[aria-label="قراءة العداد"]');input.form.requestSubmit();return true;})()`),true);
        await until("Offline-only draft was not saved from the mounted UI",()=>inTab(
          'document.body.textContent.includes("تم حفظ القراءة محليًا للمراجعة فقط.")&&document.body.textContent.includes("المسودات: 1")'));
        await tabGo(fieldPath+"?authorized-mounted-reload");
        await until("Offline mounted reload lost the exact one local draft",()=>inTab(
          `navigator.onLine===false && location.search==="?authorized-mounted-reload" &&
          Boolean(${rosterOption}) && document.body.textContent.includes("المسودات: 1")`));
        // Log only valid tRPC procedure names, never URLs, queries, or payloads.
        const coldCalls=applicationCalls.slice(callsBeforeCapture);
        const coldProcedures=[...new Set(coldCalls.flatMap(path=>path.slice("/api/trpc/".length).split(","))
          .map(name=>/^[a-zA-Z][a-zA-Z0-9_.]{0,95}$/.test(name)?name:"unclassified"))];
        assert.equal(coldCalls.length,0,"cold authorized field route reached protected procedures: "+coldProcedures.join(","));
        console.log("PR359_NATIVE_BUILT_MOUNTED_OWN_GRANT_COLD_CAPTURE_PASS own_device_committed=true real_gotrue=true service_worker=true disconnected=true local_drafts=1 after_reload=1 app_calls=0 elapsed_48h=false");
        await askMountedParent({type:"cba-mounted-field-still-local"});
        const beforeReconnect=applicationCalls.length;
        mountedReview={device:mountedIssueDevice,responses:0,savedId:null,invalid:false};
        unavailable=false;
        await mounted.send("Network.emulateNetworkConditions",{
          offline:false,latency:0,downloadThroughput:-1,uploadThroughput:-1,connectionType:"wifi",
        },sessionId);
        const reviewButton='[...document.querySelectorAll("button")].find(b=>b.textContent.trim()==="إرسال القراءات للمراجعة"&&!b.disabled)';
        const ready=()=>inTab(`navigator.onLine===true && Boolean(${reviewButton}) && document.body.textContent.includes("المسودات: 1")`);
        const clickReview=()=>inTab(`(()=>{(${reviewButton}).click();return true;})()`);
        await until("Mounted queue did not recover its authenticated online review action",ready);
        assert.equal(await clickReview(),true);
        await until("Unconfirmed upstream commit did not retain the mounted draft",async()=>
          mountedReview.responses===1 && await ready());
        assert.equal(mountedReview.invalid,false);
        await askMountedParent({type:"cba-mounted-field-pending-review"});
        await tabGo(fieldPath+"?mounted-retry-after-lost-receipt");
        await until("Lost receipt draft did not survive an online reload",ready);
        assert.equal(await clickReview(),true);
        await until("Mounted authenticated replay did not acknowledge the exact draft",async()=>
          mountedReview.responses===2 && await inTab('document.body.textContent.includes("تم تأكيد استلام 1 قراءة للمراجعة.")&&document.body.textContent.includes("المسودات: 0")'));
        assert.equal(mountedReview.invalid,false);
        await tabGo(fieldPath+"?mounted-confirmed-after-reload");
        await until("Acknowledged mounted draft returned after reload",()=>inTab(
          'document.body.textContent.includes("التصريح صالح حتى")&&document.body.textContent.includes("المسودات: 0")'));
        await askMountedParent({type:"cba-mounted-field-replay-verified"});
        const afterReconnect=applicationCalls.slice(beforeReconnect);
        assert.ok(!afterReconnect.some(path=>path.split(",").some(
          procedure=>/powerhub\.(payments|invoices|notifications|reports|settlements)\./.test(procedure)
           ||procedure.endsWith("powerhub.offlineReadings.issue"))),
          "mounted replay may not reissue the grant or request financial or messaging data");
        console.log("PR359_NATIVE_BUILT_MOUNTED_FIELD_REPLAY_PASS lost_receipt_retained=true exact_replay=true pending_after_reload=0 pending_review_rows=1 invoices=0 signing_key_off=true elapsed_48h=false");
      }finally{unavailable=false;await mounted.send("Target.disposeBrowserContext",{browserContextId});}
    }finally{mounted.socket.close();}
    // Only fixed scope and successful assertions are exported, never data
    // from the browser profile, credentials, or transient fixture paths.
    assert.ok(durableReviewAcknowledgement,"missing cold browser acknowledgement evidence");
    assert.ok(mountedFieldQueueEvidence&&verificationOnlyReconnectVerified,"missing mounted field or signing-key withdrawal evidence");
    await writeFile(evidencePath,JSON.stringify({
      format:"powerhub-cba-local-browser-evidence-v5",revision,durableReviewAcknowledgement,sameCycleRecoveryEvidence,
      mountedFieldQueueEvidence,verificationOnlyReconnectVerified,
      ownMountedFieldColdCapture:{independentDeviceReceipt:true,coldServiceWorker:true,draftsAfterReload:1,protectedOriginCalls:0,elapsed48Hours:false},
      ownMountedFieldReplay:{unconfirmedCommitRetainedDraft:true,exactAuthenticatedReplay:true,acknowledgedAfterReload:true,pendingReviewRows:1,invoiceRows:0,issuanceDisabled:true},
      scope:"independent disposable restore only",
      realPasswordExchanges:1,authenticatedReload:true,
      secondDevicePasswordAccepted:true,secondDeviceOfflineLeaseDenied:true,
      secondDeviceReadingHidden:true,firstDeviceReadingRetained:true,
      offlineLeaseHours:(refreshedLease.expiresAt-refreshedLease.issuedAt)/3_600_000,
      originLossLeaseUnchanged:true,permissionsFailClosed:true,
      cachedProfileBoundToLease:true,cachedProfileRetainedOnOriginLoss:true,cachedProfileClearedOnLogout:true,
      simulatedExpiryLeasePresentBefore:true,simulatedExpiryLeasePurgedAtBoundary:true,simulatedExpiryClockRewindDidNotReviveLease:true,
      simulatedExpiryProtectedReadingsRouteDenied:true,simulatedExpiryProtectedReadingOriginCalls:0,
      expiredLeaseReconnectDidNotRevive:true,expiredLeaseFreshSignIn:true,
      expiredLeasePermittedReadingsRestored:true,expiredLeaseAuthenticatedReload:true,
      expiredLeaseBranchRevalidated:true,readingOnlyInvoiceMessagingListsRequested:false,
      androidHttpReadingRowsAfterReconnect:1,androidHttpReadingStatus:"pending_review",
      collectionsRouteDenied:true,paymentListRequested:false,
      offlineLogoutRemovedToken:true,offlineLogoutRevokedLease:true,offlineLogoutSurvivedReconnect:true,offlineLogoutClearedMountedPeerTab:true,
    },null,2)+"\n",{flag:"wx",mode:0o600});
    // Separate genuine owner-browser acceptance after all field fixture assertions
    // and evidence have completed. No bearer, device or cached identity is
    // injected; normal login is the only way into the protected built routes.
    if(ownerProofRequested){
    const ownerEmail=process.env.CBA_BUILT_OWNER_EMAIL, ownerPassword=process.env.CBA_BUILT_OWNER_PASSWORD;
    const ownerSubject=process.env.CBA_BUILT_OWNER_SUBJECT;
    assert.equal(ownerEmail,"cba-trpc-provision-owner@example.invalid");
    assert.ok(typeof ownerPassword==="string"&&ownerPassword.length>=48);
    assert.ok(typeof ownerSubject==="string"&&/^[a-f0-9-]{36}$/.test(ownerSubject)&&ownerSubject!==subject&&ownerSubject!==mountedSubject);
    assert.equal(unavailable,false);
    const ownerBrowser=await connectTarget(await (await fetch("http://127.0.0.1:"+port+"/json/version")).json());
    try{
      const {browserContextId}=await ownerBrowser.send("Target.createBrowserContext",{});
      try{
        const {targetId}=await ownerBrowser.send("Target.createTarget",{url:"about:blank",browserContextId});
        const {sessionId}=await ownerBrowser.send("Target.attachToTarget",{targetId,flatten:true});
        const ownerEval=expression=>ownerBrowser.evalInTab(expression,sessionId);
        const ownerGo=async path=>{
          const result=await ownerBrowser.send("Page.navigate",{url:origin+path},sessionId);
          assert.ok(!result.errorText,"ordinary owner route "+path.split("?")[0]+": "+result.errorText);
        };
        const priorPasswords=successfulPassword,priorProfiles=successfulMe;
        await ownerGo("/workspace?first-company-owner");
        await until("Fresh owner browser did not render actual login",()=>ownerEval(loginReady));
        await submitFixturePassword(ownerEval,ownerEmail,ownerPassword);
        await until("First-company owner browser normal login did not establish its own lease",async()=>
          successfulPassword===priorPasswords+1&&successfulMe>priorProfiles&&(await ownerEval(readLease))?.userId===ownerSubject);
        await ownerGo("/subscribers?first-company-owner");
        await until("Built owner subscriber directory did not show the committed edited subscriber",()=>ownerEval(
          'location.pathname==="/subscribers"&&[...document.querySelectorAll("p")].some(p=>p.textContent.trim()==="CB-A Fixture First Subscriber Updated")'));
        await ownerGo("/company-accounts?first-company-owner");
        await until("Built owner accounts did not show the committed cash account",()=>ownerEval(
          'location.pathname==="/company-accounts"&&[...document.querySelectorAll("span")].some(p=>p.textContent.trim()==="CB-A Fixture Cash")'));
        await ownerGo("/invoices?first-company-owner");
        await until("Built owner invoices did not show the committed invoice and partial collection",()=>ownerEval(`
          location.pathname==="/invoices"&&[...document.querySelectorAll("tbody tr")].some(row=>{
           const cells=[...row.querySelectorAll("td")],money=n=>new Intl.NumberFormat("ar",{maximumFractionDigits:2}).format(n);
           return cells[0]?.textContent.trim()==="CB-A Fixture Billing Subscriber"&&
             cells[4]?.textContent.includes(money(20))&&cells[4]?.textContent.includes(money(5))&&
             cells[5]?.textContent.includes(money(15));
          })
        `));
        // Grant clipboard permissions only in this disposable browser
        // context and origin. Physical CDP click exercises the actual UI.
        await ownerBrowser.send("Browser.grantPermissions",{
          origin,browserContextId,permissions:["clipboardReadWrite","clipboardSanitizedWrite"],
        });
        await ownerBrowser.send("Target.activateTarget",{targetId});
        const copyCoords=await ownerEval(`(()=>{
          const row=[...document.querySelectorAll("tbody tr")].find(r=>r.querySelector("td")?.textContent.trim()==="CB-A Fixture Billing Subscriber");
          const button=[...row?.querySelectorAll("button")??[]].find(b=>b.textContent.trim()==="نسخ رابط الفاتورة");
          if(!button||button.disabled)return null;
          button.scrollIntoView({block:"center",inline:"center"});
          const rect=button.getBoundingClientRect();
          return {x:rect.left+rect.width/2,y:rect.top+rect.height/2};
        })()`);
        assert.ok(copyCoords&&Number.isFinite(copyCoords.x)&&Number.isFinite(copyCoords.y),"ordinary owner copy-link button");
        await ownerBrowser.send("Input.dispatchMouseEvent",{type:"mousePressed",...copyCoords,button:"left",clickCount:1},sessionId);
        await ownerBrowser.send("Input.dispatchMouseEvent",{type:"mouseReleased",...copyCoords,button:"left",clickCount:1},sessionId);
        await until("Real invoice copy action did not report success",()=>ownerEval(
          'document.body.textContent.includes("تم نسخ رابط الفاتورة إلى الحافظة.")'));
        const copied=await ownerEval("navigator.clipboard.readText()");
        assert.ok(typeof copied==="string"&&copied.length<600,"disposable invoice clipboard content");
        let copiedUrl;
        try{copiedUrl=new URL(copied);}catch{throw new Error("disposable invoice clipboard URL malformed");}
        assert.ok(copiedUrl.origin===origin&&!copiedUrl.search&&!copiedUrl.hash&&
          copiedUrl.pathname.startsWith("/invoice/")&&/^[A-Za-z0-9_-]{16,200}$/.test(copiedUrl.pathname.slice(9)),
          "clipboard must contain only a same-origin ordinary invoice URL");
        ownerSharedInvoicePath=copiedUrl.pathname;
        // A separate clean Chromium context opens the copied URL with no
        // owner session. Only this exact path is served from the local fixture.
        const publicContext=(await ownerBrowser.send("Target.createBrowserContext",{})).browserContextId;
        try{
          const publicTarget=(await ownerBrowser.send("Target.createTarget",{url:"about:blank",browserContextId:publicContext})).targetId;
          const publicSession=(await ownerBrowser.send("Target.attachToTarget",{targetId:publicTarget,flatten:true})).sessionId;
          const publicEval=expression=>ownerBrowser.evalInTab(expression,publicSession);
          const opened=await ownerBrowser.send("Page.navigate",{url:copiedUrl.href},publicSession);
          assert.ok(!opened.errorText,"ordinary disposable public invoice navigation failed");
          await until("Copied public invoice did not show the correct subscriber and due balance",()=>publicEval(`
            [...document.querySelectorAll("h1")].some(h=>h.textContent.trim()==="فاتورة كهرباء")&&
            [...document.querySelectorAll("header p")].some(p=>p.textContent.trim()==="CB-A Fixture Billing Subscriber")&&
            [...document.querySelectorAll("section p")].some(p=>p.textContent.trim()==="المتبقي للسداد"&&
              p.nextElementSibling?.textContent.includes(new Intl.NumberFormat("ar",{maximumFractionDigits:2}).format(15)))
          `));
          // The earlier real API fixture restored this synthetic company's
          // advanced package entitlement: payment documentation is now off.
          // Verify the real UI reflects this, without reenabling or faking it.
          await until("Public invoice did not show restored documentation-disabled state",()=>publicEval(`
            document.body.textContent.includes("توثيق الدفع الإلكتروني غير متاح لهذه الفاتورة حالياً.")&&
            ![...document.querySelectorAll("button")].some(b=>b.textContent.trim()==="توثيق الدفع"&&!b.disabled)
          `));
          assert.equal(successfulPassword,priorPasswords+1);
          console.log("PR359_NATIVE_BUILT_OWNER_SHARE_COPY_OPEN_PASS clipboard=true ordinary_public_context=true actual_subscriber=true due=15 restored_documentation_disabled=true positive_documentation_button_not_exercised=true hosted=false release_authorized=false");
        }finally{
          ownerSharedInvoicePath=null;
          await ownerBrowser.send("Target.disposeBrowserContext",{browserContextId:publicContext});
        }
        assert.equal(successfulPassword,priorPasswords+1);
        console.log("PR359_NATIVE_BUILT_FIRST_COMPANY_OWNER_PASS real_gotrue=true fresh_context=true ordinary_device_claim=true actual_subscriber=true actual_account=true invoice_total=20 paid=5 due=15 hosted=false release_authorized=false");
      }finally{await ownerBrowser.send("Target.disposeBrowserContext",{browserContextId});}
    }finally{ownerBrowser.socket.close();}
    }
  }else{
  // Revisit once after control so the browser loads and stores real build chunks.
  cdpPhase="workspace-warm-navigation";
  await navigate("warm");
  unavailable = true;
  cdpPhase="workspace-origin-loss-navigation";
  await navigate("origin-down");
  assert.ok(offlineNavigations.has("/workspace?origin-down"), "offline navigation did not encounter the disabled origin");
  assert.deepEqual(applicationCalls, [], "unauthenticated route attempted tRPC requests");
  console.log("PR359_NATIVE_BUILT_WORKSPACE_NO_SESSION_ORIGIN_LOSS_GATE_PASS");
  }
} finally {
  browserSocket?.close();
  peerSocket?.close();
  ws?.close();
  await stopBrowser();
  server.closeAllConnections();
  await new Promise(resolveClose => server.close(resolveClose));
  await rm(profile, { recursive: true, force: true, maxRetries: 10, retryDelay: 100 });
  // The restored harness still needs IPC after the cold-review receipt to arm
  // and seal the independent mounted browser device. Close it only at teardown.
  if (process.connected) process.disconnect();
}
