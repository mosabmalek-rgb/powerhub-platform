import assert from "node:assert/strict";

// Disposable browser-context diagnostic, never an input to CB-A acceptance.
export async function runPeerRevocationDiagnostic({cdp,origin,fixture,until}) {
  const {browserContextId}=await cdp.send("Target.createBrowserContext",{});
  const open=async()=>{
    const {targetId}=await cdp.send("Target.createTarget",{url:"about:blank",browserContextId});
    const {sessionId}=await cdp.send("Target.attachToTarget",{targetId,flatten:true});
    const evaluate=code=>cdp.evalInTab(code,sessionId);
    const nav=await cdp.send("Page.navigate",{url:origin+"/__cba-offline-key-fixture"},sessionId);
    assert.ok(!nav.errorText,"isolated peer diagnostic navigation");
    await until("Peer diagnostic fixture not ready",()=>evaluate('document.title==="Disposable offline key fixture"'));
    return {evaluate,sessionId};
  };
  const user=JSON.stringify(fixture.binding.userId);
  let observation;
  try{
    const [a,b]=await Promise.all([open(),open()]);
    const loadAuth='(async()=>{window.probeAuth=await import("/__cba-offline-key-module.js");return true;})()';
    assert.equal(await a.evaluate(loadAuth),true);
    assert.equal(await b.evaluate(loadAuth),true);
    assert.equal(await a.evaluate(`(async()=>{
      window.probeCapture=(await import("/__cba-offline-outbox-proof.js")).startPeerRevocationCapture;
      return Boolean(await window.probeAuth.renewOfflineAuthLease(${user}));
    })()`),true,"real disposable lease");
    assert.equal(await b.evaluate(`(async()=>Boolean(await window.probeAuth.getValidOfflineAuthLease(${user})))()`),true,"peer shares the exact lease before revoke");
    await cdp.send("Network.enable",{},a.sessionId);
    await cdp.send("Network.emulateNetworkConditions",{offline:true,latency:0,downloadThroughput:0,uploadThroughput:0,connectionType:"none"},a.sessionId);
    await until("Peer diagnostic capture tab not disconnected",()=>a.evaluate("navigator.onLine===false"));
    const capture=async revoke=>{
      assert.equal(await a.evaluate(`(async()=>{
        window.queuedPeerCapture=await window.probeCapture(${JSON.stringify(fixture)});
        return true;
      })()`),true);
      let result;
      try{
        await until("Native reading get did not queue using the real lease",()=>a.evaluate("window.queuedPeerCapture.ready()"));
        if(revoke)assert.equal(await b.evaluate(`(async()=>{
          await window.probeAuth.revokeOfflineAuthLease();
          return await window.probeAuth.getValidOfflineAuthLease(${user})===null;
        })()`),true,"independent peer read verifies committed revocation");
      }finally{
        result=await a.evaluate("window.queuedPeerCapture.finish()");
      }
      assert.equal(result?.timedOut,false,"native lock order must not rely on blocker timeout");
      assert.equal(typeof result.saved,"boolean");
      assert.equal(result.saved,result.persisted,"API result must match exact native UUID readback");
      return result;
    };
    assert.deepEqual(await capture(false),{saved:true,persisted:true,timedOut:false},"unrevoked positive control");
    assert.deepEqual(await capture(true),{saved:false,persisted:false,timedOut:false},"committed peer logout blocks a queued native add");
    assert.equal(await b.evaluate(`(async()=>Boolean(await window.probeAuth.renewOfflineAuthLease(${user})))()`),true,
      "a fresh online lease can bind the new revocation generation");
    assert.deepEqual(await capture(false),{saved:true,persisted:true,timedOut:false},"fresh lease restores offline capture");
    observation="DENIED_BEFORE_LOCAL_WRITE";
  }finally{
    await cdp.send("Target.disposeBrowserContext",{browserContextId});
    const contexts=await cdp.send("Target.getBrowserContexts",{});
    assert.ok(!contexts.browserContextIds.includes(browserContextId),"disposable reading and lease storage context removed");
  }
  console.log("PR359_NATIVE_PEER_LOCAL_LEASE_REVOCATION_OBSERVATION outcome="+observation+" positive_control=true fresh_lease_recovers=true context_disposed=true acceptance_authorized=false");
}
