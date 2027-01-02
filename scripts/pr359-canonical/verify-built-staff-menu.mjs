import assert from "node:assert/strict";

// Reuses the existing native Chromium + disposable GoTrue/Express fixture.
// No login injection, storage writes, API stubs, or additional browser build.
// The caller passes explicit expected routes from the synthetic staff grants.
const menuSnapshot = `[...document.querySelectorAll('[data-sidebar="content"] a[data-sidebar="menu-button"][href]')]
  .filter(a=>a.getClientRects().length>0&&getComputedStyle(a).visibility!=="hidden")
  .map(a=>a.getAttribute("href")).sort()`;

export async function verifyBuiltStaffMenu({
  browser, origin, staff, expectedRoutes, expectedLanding, getAuthCounters,
  submitFixturePassword, readLease, loginReady, until, onStage,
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
  const note=(phase,extra={})=>onStage?.(phase,extra);
  note("create-context");
  const {browserContextId}=await browser.send("Target.createBrowserContext",{});
  try{
    const {targetId}=await browser.send("Target.createTarget",{url:"about:blank",browserContextId});
    const {sessionId}=await browser.send("Target.attachToTarget",{targetId,flatten:true});
    const evaluate=expression=>browser.evalInTab(expression,sessionId);
    const before=getAuthCounters();
    note("navigate");
    const go=await browser.send("Page.navigate",{url:base.origin+"/workspace?staff-menu-proof"},sessionId);
    assert.ok(!go.errorText,"ordinary staff browser navigation");
    note("login-render");
    await until("Fresh staff browser did not render ordinary login",()=>evaluate(loginReady));
    note("service-worker-control");
    await until("Production service worker did not claim the login document",()=>evaluate('navigator.serviceWorker.controller?.scriptURL.endsWith("/sw.js?v=9")'));
    note("login-form");
    await submitFixturePassword(evaluate,staff.email,staff.password,sessionId);
    note("login-lease");
    await until("Ordinary staff login did not establish its own lease",async()=>{
      const current=getAuthCounters();
      const leaseMatches=(await evaluate(readLease))?.userId===staff.subject;
      const form=await evaluate(`(()=>{const f=document.querySelector("#email")?.form;const msg=f?.querySelector('[role="alert"]')?.textContent||"";return {submitCount:Math.min(10,Number(f?.dataset.cbaObservedSubmit||0)),pending:f?.querySelector('button[type="submit"]')?.disabled===true,hasAlert:Boolean(msg),networkAlert:/تعذر الوصول|لا يوجد اتصال|failed to fetch|networkerror/i.test(msg),credentialAlert:/البريد الإلكتروني أو كلمة المرور غير صحيحين/i.test(msg),online:navigator.onLine===true,secure:window.isSecureContext===true,controlled:Boolean(navigator.serviceWorker.controller)};})()`);
      note("login-lease",{passwordDelta:current.password-before.password,profileDelta:current.profile-before.profile,leaseMatches,...form});
      return current.password===before.password+1&&current.profile>before.profile&&leaseMatches;
    });
    // Every actual sidebar route must match the expected set, including
    // absence of any ungranted operational route. No permission API is mocked.
    note("sidebar");
    await until("Built staff sidebar did not match expected granted menu",async()=>{
      const observed=await evaluate(menuSnapshot);
      const landingMatches=Boolean(await evaluate(`location.pathname===${JSON.stringify(expectedLanding)}`));
      const menuMatches=Array.isArray(observed)&&JSON.stringify(observed)===JSON.stringify(expected);
      const gate=await evaluate(`(()=>{const p=location.pathname;const h=document.querySelector('main[role="alert"] h1')?.textContent.trim();return {route:["/login","/workspace","/subscribers","/readings","/payment-documentation","/payment-documentation/review","/financial-dashboard","/invoices","/collections","/inventory","/reports","/expenses","/company-accounts","/generators","/payroll","/attendance","/mobile-sync","/audit"].includes(p)?p:"other",permissionLoading:Boolean(document.querySelector('main[role="status"]')),permissionError:h==="تعذر التحقق من الصلاحيات",permissionDenied:h==="هذه الصفحة ليست ضمن صلاحيات حسابك",sidebarPresent:Boolean(document.querySelector('[data-sidebar="content"]'))};})()`);
      note("sidebar",{...gate,menuCount:Array.isArray(observed)?observed.length:null,expectedCount:expected.length,menuMatches,landingMatches,
        missingCount:Array.isArray(observed)?expected.filter(r=>!observed.includes(r)).length:null,
        extraCount:Array.isArray(observed)?observed.filter(r=>!expected.includes(r)).length:null});
      return menuMatches&&landingMatches;
    });
    // Require a second positive render observation on the same signed-in
    // subject, not a transient empty menu or prior owner's cache.
    note("repeat-render");
    const observed=await evaluate(menuSnapshot);
    assert.deepEqual(observed,expected,"ordinary staff sidebar exact rendered path set");
    assert.equal((await evaluate(readLease))?.userId,staff.subject,"staff menu belongs to actual authenticated synthetic subject");
    assert.equal(getAuthCounters().password,before.password+1,"exact one ordinary password login");
    let deniedFinancialPage=false;
    if(staff.email==="cba-native-staff-custom@example.invalid"){
      note("custom-direct-financial-denial");
      const denied=await browser.send("Page.navigate",{url:base.origin+"/financial-dashboard"},sessionId);
      assert.ok(!denied.errorText,"ordinary denied-page navigation");
      await until("Custom financial page must show the real application permission gate",async()=>{
        const deniedPage=await evaluate('location.pathname==="/financial-dashboard"&&document.querySelector(\'main[role="alert"] h1\')?.textContent.trim()==="هذه الصفحة ليست ضمن صلاحيات حسابك"');
        return deniedPage&&(await evaluate(readLease))?.userId===staff.subject;
      });
      assert.equal(getAuthCounters().password,before.password+1,"same signed-in user throughout direct denial");
      deniedFinancialPage=true;
    }
    return {actualRenderedMenu:true, exactMenuCount:observed.length, freshContext:true, privateSession:true,deniedFinancialPage};
  }finally{
    await browser.send("Target.disposeBrowserContext",{browserContextId});
  }
}
