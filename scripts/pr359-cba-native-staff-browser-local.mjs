// Opt-in ordinary native staff browser proof. Receipts contain booleans/counts only.
import fs from "node:fs/promises";
import {spawn,spawnSync} from "node:child_process";
import {once} from "node:events";
import {createServer,request} from "node:http";
import path from "node:path";
import {setTimeout as sleep} from "node:timers/promises";
import {verifyBuiltStaffMenu} from "./pr359-canonical/verify-built-staff-menu.mjs";
const require=v=>{if(!v)throw Error("guard");};
const until=async(label,fn)=>{const end=Date.now()+30000;do{const v=await fn();if(v)return v;await sleep(100);}while(Date.now()<end);throw Error(label);};
const loopback=x=>x.protocol==="http:"&&x.hostname==="127.0.0.1"&&x.port&&!x.username&&!x.password&&!x.search&&!x.hash&&x.pathname==="/";
const mime={".js":"text/javascript",".css":"text/css",".json":"application/json",".png":"image/png",".svg":"image/svg+xml",".woff2":"font/woff2"};
export async function verifyNativeStaffBrowser({binding,api,anonKey,appOrigin,staff,readRoutes}){
 const temp=process.env.RUNNER_TEMP,revision=process.env.GITHUB_SHA;
 require(process.env.POWERHUB_CBA_NATIVE_STAFF_BROWSER==="1"&&process.env.GITHUB_ACTIONS==="true"&&process.env.GITHUB_REF==="refs/heads/test/cba-runtime-integration-20261207"&&binding.revision===revision&&binding.temp===temp&&binding.localProject===path.join(temp,"pr359-cba-independent-restore")&&!process.env.VERCEL&&!process.env.VERCEL_ENV);
 require(loopback(api)&&loopback(new URL(appOrigin))&&api.origin===process.env.SUPABASE_URL&&anonKey===process.env.VITE_SUPABASE_PUBLISHABLE_KEY&&anonKey!==process.env.SUPABASE_SERVICE_ROLE_KEY&&staff.length===2);
 const work=await fs.mkdtemp(path.join(temp,"cba-native-staff-browser-")),assets=path.join(work,"assets"),profile=path.join(work,"profile");
 const startupAttempts=[];let proxyRequests=0;
 let server,child,socket,stage="build",result=[],password=0,profileCount=0,blocked=0,cleanup=true,phase="not-started",phaseDetails={},proxyCounts={login:0,loginOk:0,authMe:0,authMeOk:0,health:0,healthOk:0,blockedRpc:0,tokenOther:0,blockedRpcOther:0},blockedRpcProcedures={},bootstrapStatuses={};
 const stopBrowser=async(requireGroupGone=false)=>{
   try{socket?.close();}catch{}
   if(child?.pid){
    for(const signal of ["SIGTERM","SIGKILL"]){
     try{process.kill(-child.pid,signal);}catch(e){if(e?.code!=="ESRCH")throw e;}
     await sleep(500);
    }
    for(let n=0;n<20&&child.exitCode===null&&child.signalCode===null;n++)await sleep(100);
    require(child.exitCode!==null||child.signalCode!==null);
    if(requireGroupGone){try{process.kill(-child.pid,0);throw Error("browser group remained");}catch(e){if(e?.code!=="ESRCH")throw e;}}
   }
   child=undefined;socket=undefined;
  };
 try{
  server=createServer(async(req,res)=>{
   try{
    proxyRequests++;
    const u=new URL(req.url,"http://127.0.0.1");
    res.setHeader("Cache-Control","no-store");res.setHeader("Content-Security-Policy","default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; object-src 'none'; base-uri 'none'");
    const login=req.method==="POST"&&u.pathname==="/auth/v1/token"&&u.search==="?grant_type=password";
    const refresh=req.method==="POST"&&u.pathname==="/auth/v1/token"&&u.search==="?grant_type=refresh_token";
    if(u.pathname==="/auth/v1/token"&&!login&&!refresh)proxyCounts.tokenOther++;
    const authRead=req.method==="GET"&&u.pathname==="/auth/v1/user"&&!u.search;
    const appRead=req.method==="GET"&&(u.pathname==="/api/health"||u.pathname.startsWith("/api/trpc/")&&u.pathname.slice(10).split(",").every(s=>readRoutes.includes(s)));
    // Only this single normal allocation operation is permitted from the isolated browser.
    // The mounted protected route independently verifies the actor, capability, site and device.
    const appReservation=req.method==="POST"&&u.pathname==="/api/trpc/powerhub.offlineNumbering.reserve"&&req.headers.authorization?.startsWith("Bearer ");
    if(login||refresh||authRead||appRead||appReservation){
     const category=login?"login":u.pathname==="/api/trpc/auth.me"?"authMe":u.pathname==="/api/health"?"health":null;
     if(category)proxyCounts[category]++;
     const target=new URL(u.pathname+u.search,(appRead||appReservation)?appOrigin:api.origin);
     const call=request(target,{method:req.method,headers:{...req.headers,host:target.host}},up=>{
      if(category&&up.statusCode===200)proxyCounts[category+"Ok"]++;
      for(const name of u.pathname.startsWith("/api/trpc/")?u.pathname.slice(10).split(","):[]){
       if(["powerhub.sites.list","powerhub.staff.myAccess","powerhub.deltaSync.pull","powerhub.offlineNumbering.reserve"].includes(name)){const key=name+":"+String(up.statusCode??0);bootstrapStatuses[key]=(bootstrapStatuses[key]??0)+1;}
      }
      if(up.statusCode===200&&login)password++;
      if(up.statusCode===200&&u.pathname==="/api/trpc/auth.me"&&req.headers.authorization?.startsWith("Bearer "))profileCount++;
      res.writeHead(up.statusCode??502,up.headers);up.pipe(res);
     });call.on("error",()=>{if(!res.headersSent)res.writeHead(502);res.end();});req.pipe(call);return;
    }
    if(req.method==="GET"&&["/","/login","/workspace","/subscribers","/readings","/financial-dashboard"].includes(u.pathname)){
     res.setHeader("Content-Type","text/html; charset=utf-8");return res.end(await fs.readFile(path.join(assets,"index.html")));
    }
    if(req.method==="GET"&&(u.pathname==="/sw.js"||u.pathname==="/manifest.json"||/^\/assets\/[A-Za-z0-9_.-]+$/.test(u.pathname))){
     res.setHeader("Content-Type",mime[path.extname(u.pathname)]??"application/octet-stream");return res.end(await fs.readFile(path.join(assets,u.pathname.slice(1))));
    }
    blocked++;if(u.pathname.startsWith("/api/trpc/")){proxyCounts.blockedRpc++;const names=u.pathname.slice(10).split(",");for(const name of names){if(/^(?:powerhub|platformAnnouncements|auth)\.[A-Za-z][A-Za-z0-9.]{0,100}$/.test(name)&&Object.keys(blockedRpcProcedures).length<20){blockedRpcProcedures[name]=(blockedRpcProcedures[name]??0)+1;}else proxyCounts.blockedRpcOther++;}}res.writeHead(404).end();
   }catch{if(!res.headersSent)res.writeHead(404);res.end();}
  });
  server.listen(0,"127.0.0.1");await once(server,"listening");const origin="http://127.0.0.1:"+server.address().port;
  const build=spawn("pnpm",["exec","vite","build","--outDir",assets],{env:{PATH:process.env.PATH,HOME:process.env.HOME,TMPDIR:process.env.TMPDIR,GITHUB_ACTIONS:"true",VITE_SUPABASE_URL:origin,VITE_SUPABASE_PUBLISHABLE_KEY:anonKey},stdio:"ignore"});
  require((await once(build,"exit"))[0]===0);
  stage="chromium-binary";
  const chrome=["google-chrome","chromium","chromium-browser"].find(x=>spawnSync("which",[x],{stdio:"ignore"}).status===0);
  require(chrome);stage="chromium";
  // Retry only before any application request and before any browser context is created.
  // Each launch has its own profile, and only a bounded loopback CDP handshake is attempted.
  const readMetadata=port=>new Promise((resolve,reject)=>{
   const q=request("http://127.0.0.1:"+port+"/json/version",r=>{
    if(r.statusCode!==200){r.resume();reject(Error("CDP status"));return;}
    let b="";r.on("data",c=>{b+=c;if(b.length>16384)q.destroy(Error("CDP bound"));});
    r.on("error",reject);r.on("end",()=>{try{resolve(JSON.parse(b));}catch{reject(Error("CDP json"));}});
   });q.on("error",reject);q.setTimeout(3000,()=>q.destroy(Error("CDP timeout")));q.end();
  });
  for(let attempt=1;attempt<=2;attempt++){
   const diagnostics={attempt,binary:chrome,phase:"spawn",spawnError:false,childExited:false,portReady:false,metadataReady:false,webSocketReady:false,cleaned:false};
   startupAttempts.push(diagnostics);
   const attemptProfile=profile+"-"+attempt;
   try{
    child=spawn(chrome,["--headless=new","--no-sandbox","--disable-dev-shm-usage","--disable-background-networking","--disable-component-update","--no-first-run","--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE localhost, EXCLUDE 127.0.0.1","--remote-debugging-address=127.0.0.1","--remote-debugging-port=0","--user-data-dir="+attemptProfile,"about:blank"],{stdio:"ignore",detached:true});
    child.on("error",()=>{diagnostics.spawnError=true;});
    const assertRunning=()=>{diagnostics.childExited=child.exitCode!==null||child.signalCode!==null;require(!diagnostics.spawnError&&!diagnostics.childExited);};
    diagnostics.phase="port";
    const port=await until("CDP port",async()=>{assertRunning();try{const p=(await fs.readFile(path.join(attemptProfile,"DevToolsActivePort"),"utf8")).split("\n")[0];return /^\d+$/.test(p)&&Number(p)>0&&Number(p)<65536?p:null;}catch{return null;}});
    diagnostics.portReady=true;diagnostics.phase="metadata";
    const endpoint=await until("CDP metadata",async()=>{
     assertRunning();try{const m=await readMetadata(port),u=new URL(m.webSocketDebuggerUrl);return u.protocol==="ws:"&&u.hostname==="127.0.0.1"&&u.port===port&&!u.username&&!u.password&&!u.search&&!u.hash&&/^\/devtools\/browser\/[a-z0-9-]+$/i.test(u.pathname)?u.href:null;}catch{return null;}
    });
    diagnostics.metadataReady=true;diagnostics.phase="websocket";
    socket=new WebSocket(endpoint);
    await new Promise((resolve,reject)=>{
     const timer=setTimeout(()=>finish(Error("CDP websocket timeout")),8000);
     const opened=()=>finish(),failed=()=>finish(Error("CDP websocket failed"));
     const finish=error=>{clearTimeout(timer);socket.removeEventListener("open",opened);socket.removeEventListener("error",failed);socket.removeEventListener("close",failed);error?reject(error):resolve();};
     socket.addEventListener("open",opened);socket.addEventListener("error",failed);socket.addEventListener("close",failed);
    });
    diagnostics.webSocketReady=true;diagnostics.phase="ready";break;
   }catch{
    try{await stopBrowser(true);await fs.rm(attemptProfile,{recursive:true,force:true,maxRetries:10,retryDelay:100});diagnostics.cleaned=true;}catch{cleanup=false;}
    // No retry after any request (including auth or reservation), after failed cleanup,
    // or once the fixed two-attempt startup budget has been exhausted.
    require(cleanup&&proxyRequests===0&&attempt===1);
   }
  }
  require(socket&&startupAttempts.at(-1)?.webSocketReady);
  let seq=0;const pending=new Map();socket.addEventListener("message",e=>{const m=JSON.parse(e.data);pending.get(m.id)?.(m);});
  const send=(method,params,sessionId)=>new Promise((resolve,reject)=>{const id=++seq;const timer=setTimeout(()=>{pending.delete(id);reject(Error("CDP deadline"));},8000);pending.set(id,m=>{clearTimeout(timer);pending.delete(id);m.error?reject(Error("CDP failure")):resolve(m.result);});socket.send(JSON.stringify({id,method,params,...(sessionId?{sessionId}:{})}));});
  const browser={send,evalInTab:async(expression,sessionId)=>(await send("Runtime.evaluate",{expression,returnByValue:true,awaitPromise:true},sessionId)).result?.value};
  const loginReady='location.pathname==="/login"&&[...document.querySelectorAll("form button[type=submit]")].some(b=>b.textContent.trim()==="تسجيل الدخول")';
  const readLease=`(async()=>{if(!(await indexedDB.databases()).some(d=>d.name==="powerhub-offline-auth"))return null;return new Promise(resolve=>{const q=indexedDB.open("powerhub-offline-auth");q.onerror=()=>resolve(null);q.onsuccess=()=>{const d=q.result;if(!d.objectStoreNames.contains("lease")){d.close();return resolve(null);}const r=d.transaction("lease").objectStore("lease").get("active");r.onerror=()=>{d.close();resolve(null);};r.onsuccess=()=>{const v=r.result;d.close();resolve(v&&typeof v.signature==="string"&&v.signature.length>30?{userId:v.userId}:null);};};});})()`;
  const submitFixturePassword=async(evaluate,email,secret,sessionId)=>{
   // Drive the ordinary focused controls through Chromium's text input path.
   // Never dispatch a fabricated auth response or inject a stored session.
   for(const [id,value] of [["email",email],["password",secret]]){
    require(await evaluate(`(()=>{const el=document.getElementById(${JSON.stringify(id)});if(!el)return false;el.focus();return document.activeElement===el&&el.value.length===0;})()`));
    await browser.send("Input.insertText",{text:value},sessionId);
    require(await evaluate(`document.getElementById(${JSON.stringify(id)})?.value.length===${value.length}`));
   }
   await until("normal form",()=>evaluate('document.querySelector("#email")?.form?.checkValidity()===true&&document.querySelector("#email")?.form?.querySelector("button[type=submit]")?.disabled===false'));
   require(await evaluate('(()=>{const f=document.querySelector("#email")?.form;if(!f)return false;f.addEventListener("submit",()=>{f.dataset.cbaObservedSubmit=String(Number(f.dataset.cbaObservedSubmit||0)+1);},{capture:true,passive:true});return true;})()'));
   const coords=await evaluate('(()=>{const b=document.querySelector("#email")?.form?.querySelector("button[type=submit]");if(!b||b.disabled)return null;b.scrollIntoView({block:"center"});const r=b.getBoundingClientRect();const x=r.left+r.width/2,y=r.top+r.height/2;return b.contains(document.elementFromPoint(x,y))?{x,y}:null;})()');
   require(coords&&Number.isFinite(coords.x)&&Number.isFinite(coords.y));
   await browser.send("Input.dispatchMouseEvent",{type:"mousePressed",...coords,button:"left",clickCount:1},sessionId);
   await browser.send("Input.dispatchMouseEvent",{type:"mouseReleased",...coords,button:"left",clickCount:1},sessionId);
  };
  for(let i=0;i<staff.length;i++){stage=i?"custom-menu":"default-menu";const f=staff[i];phase="starting";phaseDetails={};result.push(await verifyBuiltStaffMenu({browser,origin,staff:f,expectedRoutes:f.expectedRoutes,expectedLanding:f.expectedLanding,getAuthCounters:()=>({password,profile:profileCount}),submitFixturePassword,readLease,loginReady,until,onStage:(name,details)=>{phase=name;phaseDetails=details;}}));}
 }catch{}finally{
  try{await stopBrowser();}catch{cleanup=false;}
  try{if(server?.listening){server.closeAllConnections();await new Promise(resolve=>server.close(resolve));}}catch{cleanup=false;}
  try{await fs.rm(work,{recursive:true,force:true,maxRetries:10,retryDelay:100});}catch{cleanup=false;}
 }
 const passed=cleanup&&result.length===2&&result.every(x=>x.actualRenderedMenu===true&&x.privateSession===true);
 await fs.writeFile(path.join(temp,"cba-native-local-staff-browser-evidence.json"),JSON.stringify({revision,syntheticOnly:true,passed,stage,phase,phaseDetails,result,blocked,proxyCounts,blockedRpcProcedures,bootstrapStatuses,startupAttempts,cleanup,hosted:false,releaseAuthorized:false})+"\n",{flag:"wx",mode:0o600});
 console.log("PR359_CBA_NATIVE_LOCAL_STAFF_BROWSER_"+(passed?"PASS":"PENDING")+" stage="+stage+" phase="+phase+" menus="+result.length+" login="+proxyCounts.login+"/"+proxyCounts.loginOk+" auth_me="+proxyCounts.authMe+"/"+proxyCounts.authMeOk+" blocked_rpc="+proxyCounts.blockedRpc+" blocked_procedures="+JSON.stringify(blockedRpcProcedures)+" bootstrap_statuses="+JSON.stringify(bootstrapStatuses)+" blocked_rpc_other="+proxyCounts.blockedRpcOther+" health="+proxyCounts.health+"/"+proxyCounts.healthOk+" unexpected_token="+proxyCounts.tokenOther+" blocked="+blocked+" startup_attempts="+JSON.stringify(startupAttempts)+" phase_details="+JSON.stringify(phaseDetails)+" hosted=false release_authorized=false");
 if(!passed)process.exitCode=1;
 return passed;
}
