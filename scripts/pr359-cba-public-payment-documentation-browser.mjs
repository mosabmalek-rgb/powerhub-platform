// Opt-in synthetic public browser proof, before feature cleanup. No credentials
// are read or installed in Chromium; the only build key is public local config.
import assert from "node:assert/strict";
import {spawn,spawnSync} from "node:child_process";
import {once} from "node:events";
import {createServer,request} from "node:http";
import {mkdtemp,readFile,rm} from "node:fs/promises";
import {join,extname} from "node:path";
import {setTimeout as sleep} from "node:timers/promises";

export async function submitEntitledPaymentDocumentationBrowser({appOrigin,token,accountId,amount}){
  assert.equal(process.env.GITHUB_ACTIONS,"true");
  assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");
  assert.equal(process.env.CBA_PAYMENT_DOC_BROWSER_PROOF,"1");
  assert.equal(process.env.LOCAL_PROJECT,process.env.RUNNER_TEMP+"/pr359-cba-independent-restore");
  assert.ok(!process.env.VERCEL&&!process.env.VERCEL_ENV);
  const upstream=new URL(appOrigin);
  assert.ok(upstream.protocol==="http:"&&upstream.hostname==="127.0.0.1"&&upstream.port&&upstream.pathname==="/"&&!upstream.search&&!upstream.hash&&!upstream.password&&!upstream.username);
  assert.ok(typeof token==="string"&&/^[A-Za-z0-9_-]{32}$/.test(token)&&Number.isSafeInteger(accountId)&&accountId>0&&amount===5);
  const invoicePath="/invoice/"+token,documentationPath="/payment-documentation/public/"+token;
  const work=await mkdtemp(join(process.env.RUNNER_TEMP,"cba-payment-doc-browser-"));
  const assets=join(work,"assets-build");
  const allowedReads=new Set(["powerhub.invoices.publicByToken","powerhub.paymentDocumentation.publicStatus","powerhub.paymentDocumentation.publicContext"]);
  let child,socket,submitted,submitAttempts=0,primaryError;
  let phase="server-start",evaluateForFailure;
  // Fixed counters only; never retain URL, query, body, token or header values.
  const diagnostic={invoiceHtml:0,documentationHtml:0,assetsServed:0,assetFailures:0,blocked:0,blockedAuth:0,blockedContextBatch:0,healthRequests:0,health2xx:0,healthHasDate:false,contextRequests:0,context2xx:0,runtimeExceptions:0};
  const mime={".js":"text/javascript",".css":"text/css",".json":"application/json",".png":"image/png",".svg":"image/svg+xml",".woff2":"font/woff2"};
  const server=createServer(async(req,res)=>{
    try{
      const url=new URL(req.url,"http://127.0.0.1");
      res.setHeader("Cache-Control","no-store");
      res.setHeader("Content-Security-Policy","default-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; object-src 'none'; base-uri 'none'");
      if(req.method==="GET"&&!url.search&&(url.pathname===invoicePath||url.pathname===documentationPath)){
        res.setHeader("Content-Type","text/html; charset=utf-8");
        const html=await readFile(join(assets,url.pathname===invoicePath?"invoice.html":"index.html"));
        if(url.pathname===invoicePath)diagnostic.invoiceHtml++;else diagnostic.documentationHtml++;
        return res.end(html);
      }
      if(req.method==="GET"&&/^[/]assets[/][A-Za-z0-9_.-]+$/.test(url.pathname)){
        res.setHeader("Content-Type",mime[extname(url.pathname)]??"application/octet-stream");
        try{
          const contents=await readFile(join(assets,url.pathname.slice(1)));diagnostic.assetsServed++;
          return res.end(contents);
        }catch{diagnostic.assetFailures++;return res.writeHead(404).end();}
      }
      const methods=url.pathname.startsWith("/api/trpc/")?url.pathname.slice(10).split(","):[];
      const isSubmit=req.method==="POST"&&methods.length===1&&methods[0]==="powerhub.paymentDocumentation.publicSubmit";
      const isRead=req.method==="GET"&&((methods.length>0&&methods.every(m=>allowedReads.has(m)))||url.pathname==="/api/health");
      // No auth endpoints, other tRPC procedures, or authorization headers.
      if(!(isRead||isSubmit)||req.headers.authorization||req.headers.cookie){
        diagnostic.blocked++;
        if(req.headers.authorization||req.headers.cookie)diagnostic.blockedAuth++;
        if(methods.includes("powerhub.paymentDocumentation.publicContext"))diagnostic.blockedContextBatch++;
        return res.writeHead(404).end();
      }
      const health=url.pathname==="/api/health",context=methods.includes("powerhub.paymentDocumentation.publicContext");
      if(health)diagnostic.healthRequests++;
      if(context)diagnostic.contextRequests++;
      if(isSubmit&&++submitAttempts!==1)return res.writeHead(409).end();
      const target=new URL(url.pathname+url.search,upstream);
      const proxied=request(target,{method:req.method,headers:{...req.headers,host:target.host}},remote=>{
        if(health){
          if(remote.statusCode>=200&&remote.statusCode<300)diagnostic.health2xx++;
          if(typeof remote.headers.date==="string")diagnostic.healthHasDate=true;
        }
        if(context&&remote.statusCode>=200&&remote.statusCode<300)diagnostic.context2xx++;
        if(!isSubmit){res.writeHead(remote.statusCode??502,remote.headers);remote.pipe(res);return;}
        let body="";
        remote.setEncoding("utf8");
        remote.on("data",chunk=>{body+=chunk;if(body.length>65536)remote.destroy();});
        remote.on("error",()=>{if(!res.headersSent)res.writeHead(502);res.end();});
        remote.on("end",()=>{
          try{
            const parsed=JSON.parse(body);
            const result=(Array.isArray(parsed)?parsed[0]:parsed)?.result?.data?.json;
            if(remote.statusCode===200&&Number.isSafeInteger(Number(result?.id))&&Number(result.id)>0&&result.replayed===false){
              submitted={id:Number(result.id),replayed:false};
            }
          }catch{}
          res.writeHead(remote.statusCode??502,remote.headers);
          res.end(body);
        });
      });
      proxied.on("error",()=>{if(!res.headersSent)res.writeHead(502);res.end();});
      req.pipe(proxied);
    }catch{if(!res.headersSent)res.writeHead(404);res.end();}
  });
  const until=async(label,fn)=>{
    const deadline=Date.now()+20000;
    do{const value=await fn();if(value)return value;await sleep(100);}while(Date.now()<deadline);
    throw new Error(label);
  };
  try{
    server.listen(0,"127.0.0.1");await once(server,"listening");
    const origin="http://127.0.0.1:"+server.address().port;
    phase="isolated-build";
    const buildEnv={PATH:process.env.PATH,HOME:process.env.HOME,TMPDIR:process.env.TMPDIR,GITHUB_ACTIONS:"true",VITE_SUPABASE_URL:origin,
      VITE_SUPABASE_PUBLISHABLE_KEY:process.env.CBA_LOCAL_AUTH_PUBLIC_KEY};
    assert.ok(typeof buildEnv.VITE_SUPABASE_PUBLISHABLE_KEY==="string"&&buildEnv.VITE_SUPABASE_PUBLISHABLE_KEY.length>20);
    for(const invoiceOnly of [false,true]){
      const build=spawn("pnpm",["exec","vite","build","--outDir",assets],{env:{...buildEnv,...(invoiceOnly?{POWERHUB_INVOICE_ONLY:"1"}:{})},stdio:"ignore"});
      assert.equal((await once(build,"exit"))[0],0,"isolated compiled public invoice/form build");
    }
    phase="browser-bootstrap";
    const chrome=["google-chrome","chromium","chromium-browser"].find(name=>spawnSync("which",[name],{stdio:"ignore"}).status===0);
    assert.ok(chrome,"disposable Chromium unavailable");
    const profile=join(work,"profile");
    child=spawn(chrome,["--headless=new","--no-sandbox","--disable-dev-shm-usage","--disable-background-networking","--disable-component-update","--no-first-run",
      "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE localhost, EXCLUDE 127.0.0.1","--remote-debugging-address=127.0.0.1","--remote-debugging-port=0","--user-data-dir="+profile,"about:blank"],{stdio:"ignore",detached:true});
    const port=await until("public browser port unavailable",async()=>{
      if(child.exitCode!==null)throw new Error("public browser exited");
      try{const p=(await readFile(join(profile,"DevToolsActivePort"),"utf8")).split("\n")[0];return /^[0-9]+$/.test(p)&&Number(p)>0&&Number(p)<=65535?p:null;}catch{return null;}
    });
    const tab=await until("public browser target unavailable",async()=>{
      try{return (await(await fetch("http://127.0.0.1:"+port+"/json/list",{signal:AbortSignal.timeout(1000)})).json()).find(t=>t.type==="page"&&t.url==="about:blank");}catch{return null;}
    });
    assert.ok(tab.webSocketDebuggerUrl.startsWith("ws://127.0.0.1:"+port+"/"));
    socket=new WebSocket(tab.webSocketDebuggerUrl);await once(socket,"open");
    let seq=0;const pending=new Map();
    socket.addEventListener("message",event=>{
      const message=JSON.parse(event.data);
      if(message.method==="Runtime.exceptionThrown")diagnostic.runtimeExceptions++;
      pending.get(message.id)?.(message);
    });
    const send=(method,params)=>new Promise((resolve,reject)=>{
      const id=++seq;const timer=setTimeout(()=>{pending.delete(id);reject(new Error("public browser CDP timeout: "+method));},8000);
      pending.set(id,message=>{clearTimeout(timer);pending.delete(id);message.error?reject(new Error("public browser CDP failure: "+method)):resolve(message.result);});
      socket.send(JSON.stringify({id,method,params}));
    });
    const evaluate=async expression=>(await send("Runtime.evaluate",{expression,returnByValue:true,awaitPromise:true})).result?.value;
    evaluateForFailure=evaluate;
    await send("Runtime.enable",{});
    phase="invoice-open";
    const go=await send("Page.navigate",{url:origin+invoicePath});
    assert.ok(!go.errorText,"public invoice browser navigation");
    await until("entitled public invoice did not show ordinary documentation button",()=>evaluate(`
      [...document.querySelectorAll("header p")].some(p=>p.textContent.trim()==="CB-A Fixture Payment Documentation Subscriber")&&
      [...document.querySelectorAll("button")].some(b=>b.textContent.trim()==="توثيق الدفع"&&!b.disabled)
    `));
    phase="documentation-button";
    assert.equal(await evaluate(`(()=>{const b=[...document.querySelectorAll("button")].find(b=>b.textContent.trim()==="توثيق الدفع"&&!b.disabled);if(!b)return false;b.click();return true;})()`),true);
    await until("ordinary documentation button did not open actual public form",()=>evaluate(`
      location.pathname.startsWith("/payment-documentation/public/")&&
      [...document.querySelectorAll("h1")].some(h=>h.textContent.trim()==="توثيق الدفع الإلكتروني")&&
      [...document.querySelectorAll("section p")].some(p=>p.textContent.trim()==="CB-A Fixture Payment Documentation Subscriber")&&
      document.querySelectorAll("select").length===2
    `));
    phase="cash-form";
    assert.equal(await evaluate(`(()=>{const s=document.querySelectorAll("select")[1];s.value="cash";s.dispatchEvent(new Event("change",{bubbles:true}));return s.value==="cash";})()`),true);
    await until("ordinary cash destination option unavailable",()=>evaluate(`[...document.querySelectorAll("select")[0].options].some(o=>o.value===${JSON.stringify(String(accountId))})`));
    assert.equal(await evaluate(`(()=>{const s=document.querySelectorAll("select")[0];s.value=${JSON.stringify(String(accountId))};s.dispatchEvent(new Event("change",{bubbles:true}));return s.value===${JSON.stringify(String(accountId))};})()`),true);
    assert.equal(await evaluate(`(()=>{const field=document.querySelector('input[type=number]');const set=Object.getOwnPropertyDescriptor(HTMLInputElement.prototype,"value").set;set.call(field,"5");field.dispatchEvent(new Event("input",{bubbles:true}));return field.value==="5";})()`),true);
    await until("cash form state not ready",()=>evaluate(`
      document.querySelector("input[type=number]").value==="5"&&document.querySelectorAll("select")[1].value==="cash"&&
      document.querySelectorAll("select")[0].value===${JSON.stringify(String(accountId))}
    `));
    phase="submit-confirmation";
    assert.equal(await evaluate(`(()=>{const b=[...document.querySelectorAll("button")].find(b=>b.textContent.trim()==="إرسال للتحقق"&&!b.disabled);if(!b)return false;b.click();return true;})()`),true);
    await until("actual public documentation submission did not reach confirmation",()=>evaluate(`[...document.querySelectorAll("h1")].some(h=>h.textContent.trim()==="تم إرسال طلب توثيق الدفع")`));
    assert.ok(submitted&&submitAttempts===1,"ordinary browser submit must receive one real un-replayed response");
  }catch(error){
    primaryError=error;
    console.error("PR359_CBA_PUBLIC_PAYMENT_DOCUMENTATION_BROWSER_FAILED phase="+phase+
      " submit_attempts="+submitAttempts+" receipt_observed="+Boolean(submitted));
    if(phase==="documentation-button"&&evaluateForFailure){
      let observed=null;
      try{
        observed=await evaluateForFailure(`(()=>{
          const headings=[...document.querySelectorAll("h1")].map(h=>h.textContent.trim());
          const body=document.body?.textContent??"";
          return {
            documentRoute:location.pathname.startsWith("/payment-documentation/public/"),
            invoiceRoute:location.pathname.startsWith("/invoice/"),
            loginRoute:location.pathname==="/login",
            documentReady:document.readyState==="complete",
            rootMounted:Boolean(document.getElementById("root")?.firstElementChild),
            expectedHeading:headings.includes("توثيق الدفع الإلكتروني"),
            contextErrorHeading:headings.includes("تعذر تجهيز توثيق الدفع"),
            expectedSubscriber:[...document.querySelectorAll("section p")].some(p=>p.textContent.trim()==="CB-A Fixture Payment Documentation Subscriber"),
            selectCount:Math.min(document.querySelectorAll("select").length,20),
            disabledForm:body.includes("توثيق الدفع غير متاح لهذه الفاتورة حالياً."),
            bootstrapPending:body.includes("جارٍ استعادة جلسة العمل")||body.includes("جارٍ تهيئة الجلسة"),
          };
        })()`);
      }catch{}
      // Never output evaluated page text: the returned object contains
      // only explicit booleans and a bounded count.
      console.error("PR359_CBA_PUBLIC_PAYMENT_DOCUMENTATION_BROWSER_STATE",JSON.stringify({observed,transport:diagnostic}));
    }
    throw error;
  }finally{
    // Cleanup is independent of the primary outcome. Attempt all cleanup
    // steps, but never replace the original workflow failure with rm errors.
    const cleanupFailures=[];
    const cleanup=async(name,action)=>{
      try{await action();}catch{cleanupFailures.push(name);}
    };
    await cleanup("socket",async()=>{socket?.close();});
    await cleanup("browser-process-group",async()=>{
      if(!child?.pid)return;
      // This Chromium was spawned as its own Linux process group. Inspect
      // only numeric group and process-state columns; never command lines.
      assert.equal(process.platform,"linux","isolated browser process group requires Linux CI");
      const pid=child.pid;
      const groupRunning=()=>{
        const r=spawnSync("ps",["-eo","pgid=,stat="],{encoding:"utf-8",timeout:1000});
        assert.equal(r.status,0,"browser process group status");
        return r.stdout.split("\n").some(line=>{
          const [group,state]=line.trim().split(/\s+/);
          return Number(group)===pid&&typeof state==="string"&&!state.startsWith("Z");
        });
      };
      const signalGroup=signal=>{
        try{process.kill(-pid,signal);}
        catch(error){if(error?.code!=="ESRCH")throw error;}
      };
      const waitGroup=async(ms)=>{
        const stop=Date.now()+ms;
        while(groupRunning()&&Date.now()<stop)await sleep(100);
        return !groupRunning();
      };
      if(groupRunning()){
        signalGroup("SIGTERM");
        if(!await waitGroup(3000)){
          signalGroup("SIGKILL");
          assert.ok(await waitGroup(3000),"owned browser process group did not shut down");
        }
      }
      const stop=Date.now()+1000;
      while(child.exitCode===null&&child.signalCode===null&&Date.now()<stop)await sleep(50);
      assert.ok(child.exitCode!==null||child.signalCode!==null,"owned browser process did not exit");
    });
    await cleanup("server",async()=>{
      if(server.listening){
        const stopped=new Promise((resolve,reject)=>server.close(error=>error?reject(error):resolve()));
        server.closeAllConnections();
        await stopped;
      }
    });
    await cleanup("profile-remove",async()=>{
      await rm(work,{recursive:true,force:true,maxRetries:10,retryDelay:100});
    });
    if(cleanupFailures.length){
      console.error("PR359_CBA_PUBLIC_PAYMENT_DOCUMENTATION_BROWSER_CLEANUP_FAILED steps="+cleanupFailures.join(",")+" primary_failed="+Boolean(primaryError));
      if(!primaryError)throw new Error("disposable public browser cleanup failed: "+cleanupFailures.join(","));
    }
  }
  console.log("PR359_CBA_BUILT_PUBLIC_PAYMENT_DOCUMENTATION_SUBMIT_PASS actual_button=true actual_cash_form=true anonymous_context=true exact_submission=1 hosted=false release_authorized=false");
  return submitted;
}
