import assert from "node:assert/strict";

// Reuses the existing native Chromium + disposable GoTrue/Express fixture.
// No login injection, storage writes, API stubs, or additional browser build.
// The caller passes explicit expected routes from the synthetic staff grants.
const menuSnapshot = `[...document.querySelectorAll('[data-sidebar="content"] a[data-sidebar="menu-button"][href]')]
  .filter(a=>a.getClientRects().length>0&&getComputedStyle(a).visibility!=="hidden")
  .map(a=>a.getAttribute("href")).sort()`;

export async function verifyBuiltStaffMenu({
  browser, origin, staff, expectedRoutes, expectedLanding, getAuthCounters,
  submitFixturePassword, readLease, loginReady, until,
}){
  assert.equal(process.env.GITHUB_ACTIONS,"true");
  assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");
  const base = new URL(origin);
  assert.ok(base.protocol==="http:"&&base.hostname==="127.0.0.1"&&base.port&&base.pathname==="/"&&!base.search&&!base.hash&&!base.username&&!base.password);
  assert.ok(staff&&["cba-native-staff-default@example.invalid","cba-native-staff-custom@example.invalid"].includes(staff.email));
  assert.ok(typeof staff.password==="string"&&staff.password.length>=32);
  assert.ok(typeof staff.subject==="string"&&/^[a-f0-9-]{36}$/.test(staff.subject));
  assert.ok(Array.isArray(expectedRoutes)&&expectedRoutes.length>0&&expectedRoutes.length<30);
  assert.ok(expectedRoutes.every(p=>typeof p==="string"&&/^\/[a-z-]+(?:\/[a-z-]+)?$/.test(p)));
  assert.equal(new Set(expectedRoutes).size,expectedRoutes.length);
  assert.ok(expectedRoutes.includes(expectedLanding),"ordinary allowed staff landing must be in expected menu");
  const expected=[...expectedRoutes].sort();
  const {browserContextId}=await browser.send("Target.createBrowserContext",{});
  try{
    const {targetId}=await browser.send("Target.createTarget",{url:"about:blank",browserContextId});
    const {sessionId}=await browser.send("Target.attachToTarget",{targetId,flatten:true});
    const evaluate=expression=>browser.evalInTab(expression,sessionId);
    const before=getAuthCounters();
    const go=await browser.send("Page.navigate",{url:base.origin+"/workspace?staff-menu-proof"},sessionId);
    assert.ok(!go.errorText,"ordinary staff browser navigation");
    await until("Fresh staff browser did not render ordinary login",()=>evaluate(loginReady));
    await submitFixturePassword(evaluate,staff.email,staff.password);
    await until("Ordinary staff login did not establish its own lease",async()=>{
      const current=getAuthCounters();
      return current.password===before.password+1&&current.profile>before.profile&&
        (await evaluate(readLease))?.userId===staff.subject;
    });
    // Every actual sidebar route must match the expected set, including
    // absence of any ungranted operational route. No permission API is mocked.
    await until("Built staff sidebar did not match expected granted menu",async()=>{
      const observed=await evaluate(menuSnapshot);
      return Array.isArray(observed)&&JSON.stringify(observed)===JSON.stringify(expected)&&
        await evaluate(`location.pathname===${JSON.stringify(expectedLanding)}`);
    });
    // Require a second positive render observation on the same signed-in
    // subject, not a transient empty menu or prior owner's cache.
    const observed=await evaluate(menuSnapshot);
    assert.deepEqual(observed,expected,"ordinary staff sidebar exact rendered path set");
    assert.equal((await evaluate(readLease))?.userId,staff.subject,"staff menu belongs to actual authenticated synthetic subject");
    assert.equal(getAuthCounters().password,before.password+1,"exact one ordinary password login");
    return {actualRenderedMenu:true, exactMenuCount:observed.length, freshContext:true, privateSession:true};
  }finally{
    await browser.send("Target.disposeBrowserContext",{browserContextId});
  }
}
