import { createOfflineCaptureLeaseAdmission } from "../../client/src/lib/offline-capture-lease-admission";
import { acknowledgePendingFieldReading, readPendingFieldReadings, runFieldReadingStore, type ManualReadingDraft } from "../../client/src/lib/offline-field-review-store-candidate";
// Bundled exclusively by the disposable browser harness, never by the app.
// The runner pins the public key and the authenticated fixture scope independently
// of the grant. No application routes, access tokens or sync workers are loaded.
import { verifyOfflineReadingGrant, type OfflineReadingBinding } from "../../shared/offline-reading-grant";
import type { OfflineReadingRoster } from "../../shared/offline-reading-roster";
import { authorizeCandidateReadingGrant, inspectCandidateReadingGrant, enqueueCandidateGrantReading, readCandidateGrantReadings } from "../../client/src/lib/offline-reading-grant-candidate";
import { OFFLINE_WORKSPACE_DATABASE_NAME } from "../../client/src/lib/offline-workspace-db";
import { importFieldReadingPublicPin, readStoredFieldGrant, saveStoredFieldGrant, archiveExpiredFieldGrantAndSave, readArchivedFieldGrants, type FieldReadingGrant } from "../../client/src/lib/offline-reading-runtime-store";

const financialOutboxUntouched = async () => !(await indexedDB.databases())
  .some(db => db.name === OFFLINE_WORKSPACE_DATABASE_NAME);

// Actual Chromium blocked upgrade: the request rejects while another
// connection is held. When released, neither upgrade nor write may execute.
async function proveAbandonedStorageOpen() {
  const name = "cba-blocked-field-storage-" + crypto.randomUUID();
  const open = (version: number) => new Promise<IDBDatabase>((resolve,reject) => {
    const req=indexedDB.open(name,version);
    req.onupgradeneeded=()=>req.result.createObjectStore("fixture");
    req.onerror=()=>reject(req.error);
    req.onsuccess=()=>resolve(req.result);
  });
  const peer=await open(1);
  let delayedUpgrade=false, delayedWrite=false, blocked=false;
  try {
    await runFieldReadingStore<boolean>(name,"fixture","readwrite",db=>{
      delayedUpgrade=true;db.createObjectStore("late");
    },(store,done)=>{delayedWrite=true;store.put("unexpected","late");done(true);},2);
  } catch (error) {
    blocked=error instanceof Error && error.message==="Field reading storage blocked";
  } finally { peer.close(); }
  const checked=await open(1);
  const versionUnchanged=checked.version===1&&!checked.objectStoreNames.contains("late");
  checked.close();
  let aborted=false;
  try {
    await runFieldReadingStore<boolean>(name,"fixture","readwrite",()=>{},(store,done)=>{
      store.put("unexpected","aborted");done(true);throw new Error("fixture rollback");
    });
  }catch{aborted=true;}
  const empty=await runFieldReadingStore<boolean>(name,"fixture","readonly",()=>{},(store,done)=>{
    const req=store.count();req.onsuccess=()=>done(req.result===0);
  });
  await new Promise<void>((resolve,reject)=>{
    const req=indexedDB.deleteDatabase(name);req.onsuccess=()=>resolve();req.onerror=()=>reject(req.error);
    req.onblocked=()=>reject(new Error("fixture cleanup blocked"));
  });
  return blocked&&versionUnchanged&&!delayedUpgrade&&!delayedWrite&&aborted&&empty;
}

export async function proveOfflineOutbox(fixture: {
  token: string; publicKey: JsonWebKey; binding: OfflineReadingBinding;
  subscriberId: number; expiresAt: number; roster: OfflineReadingRoster;
}) {
  const { token, publicKey, binding, subscriberId, expiresAt, roster } = fixture;
  const pin = await crypto.subtle.importKey("jwk", publicKey, { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
  const runtimePin=await importFieldReadingPublicPin(JSON.stringify(publicKey));
  if(!runtimePin)throw new Error("Mounted runtime rejected the independent public pin");
  const scope={userId:binding.userId,userPk:binding.userPk,deviceId:binding.deviceId,siteId:binding.siteId};
  const stored={token,binding,expiresAt,roster};
  // This fixture pre-provisions a signed grant in a deliberately disconnected
  // document. Its independent fixture scope (not a live login) is revocable.
  const fixtureScopeCurrent=()=>navigator.onLine===false;
  const initialGet=IDBObjectStore.prototype.get;
  let grantScopeCurrent=fixtureScopeCurrent();
  let grantReadStarted=false;
  let delayedGrantSaved=false;
  try{
    IDBObjectStore.prototype.get=function(this:IDBObjectStore,key:IDBValidKey|IDBKeyRange){
      const request=initialGet.call(this,key);
      if(this.name==="grants"){
        grantReadStarted=true;
        queueMicrotask(()=>{grantScopeCurrent=false;});
      }
      return request;
    };
    delayedGrantSaved=await saveStoredFieldGrant(scope,stored,runtimePin,null,()=>grantScopeCurrent&&fixtureScopeCurrent());
  }finally{IDBObjectStore.prototype.get=initialGet;}
  const lateGrantScopeDenied=grantReadStarted&&!grantScopeCurrent&&!delayedGrantSaved&&await readStoredFieldGrant(scope)===null;
  if(await readStoredFieldGrant(scope)!==null||
     await saveStoredFieldGrant({...scope,userPk:scope.userPk+1},stored,runtimePin,null,fixtureScopeCurrent)||
     !await saveStoredFieldGrant(scope,stored,runtimePin,null,fixtureScopeCurrent)||
     await saveStoredFieldGrant(scope,stored,runtimePin,null,fixtureScopeCurrent)||
     await readStoredFieldGrant({...scope,deviceId:crypto.randomUUID()})!==null||
     JSON.stringify(await readStoredFieldGrant(scope))!==JSON.stringify(stored))
    throw new Error("Runtime grant storage scope or compare-and-set failure");
  const operation = crypto.randomUUID();
  const at = Math.floor(Date.now() / 1000);
  const pins = { publicKey: pin, binding, expiresAt, roster };
  const save = (candidate: OfflineReadingBinding, subscriber = subscriberId, value = "123.45",
    snapshot = roster) =>
    enqueueCandidateGrantReading(token, {
      publicKey: pin, binding: candidate, expiresAt,
      roster: snapshot,
    }, {
      subscriberId: subscriber, clientOperationId: operation, readingValue: value,
      readingAt: new Date(at * 1000).toISOString(),
    });
  const emptyInitial = (await readCandidateGrantReadings(token, pins)).length === 0;
  const wrongDeviceDenied = !await save({ ...binding, deviceId: crypto.randomUUID() });
  const wrongIdentityDenied = !await save({ ...binding, userId: crypto.randomUUID() });
  const wrongNumericIdentityDenied = !await save({ ...binding, userPk: binding.userPk + 1 });
  const wrongSiteDenied = !await save({ ...binding, siteId: binding.siteId + 1 });
  const expiryDenied = !await verifyOfflineReadingGrant(token, pin, binding, expiresAt);
  const foreignSubscriber = Number.MAX_SAFE_INTEGER;
  const wrongSubscriberDenied = !await save(binding, foreignSubscriber);
  const tamperedRosterDenied = !await save(binding, foreignSubscriber, "123.45",
    { ...roster, ids: [...roster.ids, foreignSubscriber] });
  const deniedBeforeWrite = (await readCandidateGrantReadings(token, pins)).length === 0;
  // Let Chromium create the real request, then invalidate this capture
  // before IndexedDB dispatches its success event.
  const lateId = crypto.randomUUID();
  let current = true;
  let getIssued = false;
  let invalidated = false;
  let lateResult = false;
  const nativeGet = IDBObjectStore.prototype.get;
  try {
    IDBObjectStore.prototype.get = function (this: IDBObjectStore, key: IDBValidKey | IDBKeyRange) {
      const request = nativeGet.call(this, key);
      if (this.name === "pending-review-drafts" && key === lateId) {
        getIssued = true;
        queueMicrotask(() => { current = false; invalidated = true; });
      }
      return request;
    };
    lateResult = await enqueueCandidateGrantReading(token, pins, {
      subscriberId, clientOperationId: lateId, readingValue: "123.45",
      readingAt: new Date(at * 1000).toISOString(),
    }, { stillCurrent: () => current, leaseExpiresAt: async () => Date.now() + 60_000 });
  } finally {
    IDBObjectStore.prototype.get = nativeGet;
  }
  const lateCaptureScopeDenied = getIssued && invalidated && !lateResult
    && (await readPendingFieldReadings(binding)).length === 0;
  const [saved, replay] = await Promise.all([save(binding), save(binding)]);
  const rows = await readCandidateGrantReadings(token, pins);
  return {
    lateGrantScopeDenied,
    blockedStorageNoLateMutation: await proveAbandonedStorageOpen(),
    disconnected: !navigator.onLine, emptyInitial, wrongDeviceDenied, wrongIdentityDenied, wrongNumericIdentityDenied, wrongSiteDenied,
    expiryDenied, wrongSubscriberDenied, tamperedRosterDenied, deniedBeforeWrite, lateCaptureScopeDenied, saved, replay,
    changedReplayDenied: !await save(binding, subscriberId, "124.45"),
    oneExactReading: rows.length === 1 && rows[0].clientOperationId === operation &&
      rows[0].readingValue === "123.45" && rows[0].subscriberId === subscriberId &&
      rows[0].status === "pending",
    neverAttempted: rows[0]?.attempts === 0,
    financialOutboxUntouched: await financialOutboxUntouched(),
  };
}

export async function inspectColdClock({
  publicKey, binding, expiresAt,
}: Omit<Parameters<typeof proveOfflineOutbox>[0], "token" | "roster">, now: number) {
  if (navigator.onLine) throw new Error("Clock proof requires an offline document");
  const cache = await caches.open("cba-cold-fixture-grant");
  const bundle = await (await cache.match("./local-grant"))?.json() as
    { token: string; roster: OfflineReadingRoster } | undefined;
  if (!bundle) throw new Error("Missing disposable grant");
  const { token, roster } = bundle;
  const stored=await readStoredFieldGrant({userId:binding.userId,userPk:binding.userPk,deviceId:binding.deviceId,siteId:binding.siteId});
  if(stored?.token!==token||stored.expiresAt!==expiresAt||JSON.stringify(stored.roster)!==JSON.stringify(roster))
   throw new Error("Runtime grant did not persist across cold browser navigation");
  const pin = await crypto.subtle.importKey("jwk", publicKey,
    { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
  const pins = {publicKey: pin, binding, expiresAt, roster};
  const state = await inspectCandidateReadingGrant(token, pins, now);
  const unrelated = await inspectCandidateReadingGrant(token, {
    ...pins, binding: {...binding, siteId: binding.siteId + 1},
  }, now);
  return {
    allowed: state?.state === "valid" && state.grant.expiresAt === expiresAt,
    authenticatedExpiry: state?.state === "expired" && state.observedAt >= expiresAt,
    expiredRosterHidden: state?.state === "expired" ? !("grant" in state) : null,
    unrelatedScopeNotTreatedAsExpired: unrelated === null,
    draftStillPending: (await readPendingFieldReadings(binding)).length === 1,
  };
}

// This disposable cold-shell evidence never reads an app auth session, and
// restores only the prior pending reading, not general app access.
export async function inspectColdOutbox({
  publicKey, binding, subscriberId, expiresAt,
}: Omit<Parameters<typeof proveOfflineOutbox>[0], "token" | "roster">) {
  if (navigator.onLine) throw new Error("Cold proof requires an offline document");
  const cache = await caches.open("cba-cold-fixture-grant");
  const bundle = await (await cache.match("./local-grant"))?.json() as
    { token: string; roster: OfflineReadingRoster } | undefined;
  if (!bundle) throw new Error("Missing disposable grant");
  const { token, roster } = bundle;
  const stored=await readStoredFieldGrant({userId:binding.userId,userPk:binding.userPk,deviceId:binding.deviceId,siteId:binding.siteId});
  if(stored?.token!==token||stored.expiresAt!==expiresAt||JSON.stringify(stored.roster)!==JSON.stringify(roster))
   throw new Error("Runtime grant did not persist across cold browser navigation");
  const pin = await crypto.subtle.importKey("jwk", publicKey,
    { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
  const now = Math.floor(Date.now() / 1000);
  const valid = await authorizeCandidateReadingGrant(token, {
    publicKey: pin, binding, expiresAt, roster,
  }, now);
  const expired = await verifyOfflineReadingGrant(token, pin, binding, expiresAt);
  const pins = { publicKey: pin, binding, expiresAt, roster };
  const rows = valid ? await readCandidateGrantReadings(token, pins) : [];
  const [row] = rows;
  return {
    draft: rows.length === 1 && row.status === "pending" && row.attempts === 0 &&
      row.subscriberId === subscriberId && valid?.roster.includes(row.subscriberId) === true ? {
        siteId: binding.siteId, subscriberId: row.subscriberId, clientOperationId: row.clientOperationId,
        readingValue: row.readingValue, readingAt: row.readingAt,
      } : null,
    disconnected: !navigator.onLine,
    controlled: navigator.serviceWorker.controller?.scriptURL.endsWith("/__cba-offline-cold/worker.js") === true,
    valid: valid?.expiresAt === expiresAt,
    expiryDenied: !expired,
    pendingSurvives: rows.length === 1 && row.status === "pending" &&
      row.subscriberId === subscriberId && valid?.roster.includes(row.subscriberId) === true && row.readingValue === "123.45",
    neverAttempted: rows[0]?.attempts === 0,
    financialOutboxUntouched: await financialOutboxUntouched(),
  };
}


export async function confirmColdReconnect(binding: OfflineReadingBinding, draft: ManualReadingDraft, response: unknown) {
  const before = await readPendingFieldReadings(binding);
  const malformed = !await acknowledgePendingFieldReading(binding, draft, undefined);
  const wrongOperation = !await acknowledgePendingFieldReading(binding, draft, {
    ...(response as object), clientOperationId: crypto.randomUUID(),
  });
  const wrongDevice = !await acknowledgePendingFieldReading({ ...binding, deviceId: crypto.randomUUID() }, draft, response);
  const kept = JSON.stringify(await readPendingFieldReadings(binding)) === JSON.stringify(before);
  const [committed, retry] = await Promise.all([
    acknowledgePendingFieldReading(binding, draft, response),
    acknowledgePendingFieldReading(binding, draft, response),
  ]);
  return { wasPending: before.length === 1 && before[0].clientOperationId === draft.clientOperationId,
    malformed, wrongOperation, wrongDevice, kept, committed, retry,
    pending: (await readPendingFieldReadings(binding)).length, financialOutboxUntouched: await financialOutboxUntouched() };
}

export async function countColdPending(binding: OfflineReadingBinding) {
  return (await readPendingFieldReadings(binding)).length;
}

/** Disposable observation of ordered peer revocation before a queued write. */
export async function startPeerRevocationCapture(fixture: Parameters<typeof proveOfflineOutbox>[0]) {
  const {token,binding,roster,expiresAt,subscriberId,publicKey}=fixture;
  const pin=await importFieldReadingPublicPin(JSON.stringify(publicKey));
  if(!pin||navigator.onLine)throw new Error("Expected disconnected disposable fixture");
  await readPendingFieldReadings(binding); // Ensure the real store exists.
  const db=await new Promise<IDBDatabase>((resolve,reject)=>{
    const req=indexedDB.open("powerhub-candidate-field-review-readings-v1");
    req.onsuccess=()=>resolve(req.result); req.onerror=()=>reject(req.error);
  });
  const blocker=db.transaction("pending-review-drafts","readwrite");
  const blockerStore=blocker.objectStore("pending-review-drafts");
  const deadline=performance.now()+20_000;
  let release=false,timedOut=false,ready=false,leaseSeen=false,getIssued=false;
  const blockerDone=new Promise<void>((resolve,reject)=>{
    blocker.oncomplete=()=>resolve(); blocker.onabort=()=>reject(blocker.error);
  }).finally(()=>db.close());
  const hold=()=>{
    if(release)return;
    if(performance.now()>deadline){timedOut=true;return;}
    blockerStore.get("__peer_revocation_read_only__").onsuccess=()=>{ready=true;hold();};
  };
  hold();
  const id=crypto.randomUUID();
  const originalGet=IDBObjectStore.prototype.get;
  IDBObjectStore.prototype.get=function(this:IDBObjectStore,key:IDBValidKey|IDBKeyRange) {
    const request=originalGet.call(this,key);
    if(this.name==="pending-review-drafts"&&key===id)getIssued=true;
    return request;
  };
  const admission=createOfflineCaptureLeaseAdmission(binding.userId,()=>true);
  const result=(async()=>{
    try{
      const saved=await enqueueCandidateGrantReading(token,{binding,roster,expiresAt,publicKey:pin},{
        subscriberId,clientOperationId:id,readingValue:"12.34",readingAt:new Date().toISOString(),
      },{stillCurrent:admission.stillCurrent,leaseExpiresAt:async()=>{
        const expiry=await admission.leaseExpiresAt();
        leaseSeen=expiry!==undefined;
        return expiry;
      }});
      const persisted=(await readPendingFieldReadings(binding)).some(r=>r.clientOperationId===id);
      return {saved,persisted,timedOut};
    }finally{IDBObjectStore.prototype.get=originalGet;}
  })();
  void result.catch(()=>undefined);
  return {ready:()=>ready&&leaseSeen&&getIssued&&!timedOut,finish:async()=>{release=true;await blockerDone;return result;}};
}

// Synthetic historical/current cycle proof. Only the public pin and exact
// independently signed grants enter this isolated Chromium context.
type RolloverFixture={publicKey:JsonWebKey;oldGrant:FieldReadingGrant;newGrant:FieldReadingGrant;oldDraft:ManualReadingDraft;newDraft:ManualReadingDraft;oldClock:number};
const rolloverScope=(f:RolloverFixture)=>{const b=f.oldGrant.binding;return {userId:b.userId,userPk:b.userPk,deviceId:b.deviceId,siteId:b.siteId};};
const exactDraft=(row:ManualReadingDraft&{status?:string;attempts?:number},draft:ManualReadingDraft)=>
 row?.status==="pending"&&row?.attempts===0&&Object.entries(draft).every(([key,value])=>row[key as keyof ManualReadingDraft]===value);
const exactGrant=(a:FieldReadingGrant|null|undefined,b:FieldReadingGrant)=>JSON.stringify(a)===JSON.stringify(b);

export async function seedRollover(f:RolloverFixture){
 if(navigator.onLine)throw Error("disconnected fixture required");
 const pin=await importFieldReadingPublicPin(JSON.stringify(f.publicKey));if(!pin)throw Error("pin");
 const scope=rolloverScope(f),native=Date.now;Date.now=()=>f.oldClock;
 try{
  if(!await saveStoredFieldGrant(scope,f.oldGrant,pin,null,()=>navigator.onLine===false)||
   !await enqueueCandidateGrantReading(f.oldGrant.token,{...f.oldGrant,publicKey:pin},f.oldDraft,
     {stillCurrent:()=>!navigator.onLine,leaseExpiresAt:async()=>f.oldGrant.expiresAt*1000}))throw Error("old fixture save");
 }finally{Date.now=native;}
 const rows=await readPendingFieldReadings(f.oldGrant.binding);
 return rows.length===1&&exactDraft(rows[0],f.oldDraft)&&await financialOutboxUntouched();
}

export async function archiveRollover(f:RolloverFixture){
 if(!navigator.onLine)throw Error("online fixture required");
 const pin=await importFieldReadingPublicPin(JSON.stringify(f.publicKey));if(!pin)throw Error("pin");
 const scope=rolloverScope(f),native=IDBObjectStore.prototype.get;
 let current=true,archiveRead=false,late=false;
 try{
  IDBObjectStore.prototype.get=function(this:IDBObjectStore,key:IDBValidKey|IDBKeyRange){
   const r=native.call(this,key);
   if(this.name==="grants"&&typeof key==="string"&&key.startsWith("archive:")){
    archiveRead=true;queueMicrotask(()=>{current=false;});
   }
   return r;
  };
  late=await archiveExpiredFieldGrantAndSave(scope,f.oldGrant,f.newGrant,pin,()=>current&&navigator.onLine);
 }finally{IDBObjectStore.prototype.get=native;}
 const oldUnchanged=exactGrant(await readStoredFieldGrant(scope),f.oldGrant);
 const none=(await readArchivedFieldGrants(scope,f.oldGrant.binding.tenantId,pin,Math.floor(Date.now()/1000))).length===0;
 const rows=await readPendingFieldReadings(f.oldGrant.binding);
 if(!archiveRead||current||late||!oldUnchanged||!none||rows.length!==1||!exactDraft(rows[0],f.oldDraft))
  throw Error("revoked IDB rollover mutated custody");
 const committed=await archiveExpiredFieldGrantAndSave(scope,f.oldGrant,f.newGrant,pin,()=>navigator.onLine===true);
 const staleDenied=!await archiveExpiredFieldGrantAndSave(scope,f.oldGrant,f.newGrant,pin,()=>navigator.onLine===true);
 return committed&&staleDenied;
}

export async function inspectRollover(f:RolloverFixture,expectNew:boolean){
 const pin=await importFieldReadingPublicPin(JSON.stringify(f.publicKey));if(!pin)throw Error("pin");
 const scope=rolloverScope(f),now=Math.floor(Date.now()/1000),current=await readStoredFieldGrant(scope);
 const archives=await readArchivedFieldGrants(scope,f.oldGrant.binding.tenantId,pin,now);
 const oldRows=await readPendingFieldReadings(f.oldGrant.binding),newRows=await readPendingFieldReadings(f.newGrant.binding);
 const wrongScope=await readArchivedFieldGrants({...scope,deviceId:crypto.randomUUID()},f.oldGrant.binding.tenantId,pin,now);
 return {activeExact:exactGrant(current,f.newGrant),archiveExact:archives.length===1&&exactGrant(archives[0],f.oldGrant),
  oldPendingExact:oldRows.length===1&&exactDraft(oldRows[0],f.oldDraft),
  newPendingExact:expectNew?newRows.length===1&&exactDraft(newRows[0],f.newDraft):newRows.length===0,
  oldAuthorizationDenied:!await authorizeCandidateReadingGrant(f.oldGrant.token,{...f.oldGrant,publicKey:pin},now),
  wrongScopeEmpty:wrongScope.length===0,financialOutboxUntouched:await financialOutboxUntouched()};
}

export async function captureRolloverNew(f:RolloverFixture){
 if(navigator.onLine)throw Error("disconnected fixture required");
 const pin=await importFieldReadingPublicPin(JSON.stringify(f.publicKey));if(!pin)return false;
 const active=await readStoredFieldGrant(rolloverScope(f));
 return !!active&&exactGrant(active,f.newGrant)&&await enqueueCandidateGrantReading(active.token,{...active,publicKey:pin},f.newDraft,
  {stillCurrent:()=>!navigator.onLine,leaseExpiresAt:async()=>active.expiresAt*1000});
}
