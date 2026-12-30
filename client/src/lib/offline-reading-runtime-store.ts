import type { OfflineReadingBinding } from "@shared/offline-reading-grant";
import { parseReadingCycleInstant, compareReadingCycleInstants } from "@shared/reading-cycle-instant";
import type { OfflineReadingRoster } from "@shared/offline-reading-roster";
import { inspectCandidateReadingGrant } from "./offline-reading-grant-candidate";
import { runFieldReadingStore } from "./offline-field-review-store-candidate";

export type FieldReadingGrant = {token:string;binding:OfflineReadingBinding;expiresAt:number;roster:OfflineReadingRoster};
export type FieldReadingScope = {userId:string;userPk:number;deviceId:string;siteId:number};
const DB="powerhub-offline-field-grants-v1";
const STORE="grants";
const scopeKey=(scope:FieldReadingScope)=>JSON.stringify([scope.userId,scope.userPk,scope.deviceId,scope.siteId]);

export function fieldGrantMatchesScope(grant:FieldReadingGrant,scope:FieldReadingScope){
 const b=grant?.binding;
 return Boolean(b&&b.userId===scope.userId&&b.userPk===scope.userPk&&b.deviceId===scope.deviceId&&b.siteId===scope.siteId);
}

// Never obtain the verification key from a response or a stored grant.
export async function importFieldReadingPublicPin(raw:unknown):Promise<CryptoKey|null>{
 if(typeof raw!=="string"||raw.length>1024)return null;
 try{
  const pin=JSON.parse(raw);
  if(!pin||pin.kty!=="EC"||pin.crv!=="P-256"||"d" in pin||
    typeof pin.x!=="string"||typeof pin.y!=="string"||
    !/^[A-Za-z0-9_-]{43}$/.test(pin.x)||!/^[A-Za-z0-9_-]{43}$/.test(pin.y))return null;
  return await crypto.subtle.importKey("jwk",{kty:"EC",crv:"P-256",x:pin.x,y:pin.y},
    {name:"ECDSA",namedCurve:"P-256"},false,["verify"]);
 }catch{return null;}
}

function useGrantStore<T>(mode:IDBTransactionMode,run:(store:IDBObjectStore,set:(v:T)=>void)=>void):Promise<T>{
 return runFieldReadingStore<T>(DB,STORE,mode,db=>{db.createObjectStore(STORE);},run);
}

export function readStoredFieldGrant(scope:FieldReadingScope):Promise<FieldReadingGrant|null>{
 return useGrantStore("readonly",(store,set)=>{
  const request=store.get(scopeKey(scope));
  request.onsuccess=()=>set(fieldGrantMatchesScope(request.result,scope)?request.result:null);
 });
}

// Compare-and-set prevents two tabs from silently replacing each other's
// active grant. A caller must first ensure there are no unresolved drafts.
export async function saveStoredFieldGrant(scope:FieldReadingScope,grant:FieldReadingGrant,
 publicKey:CryptoKey,previousToken:string|null,stillCurrent:()=>boolean){
 if(!fieldGrantMatchesScope(grant,scope)||!stillCurrent())return false;
 const startedAt=Date.now(),startMonotonic=performance.now();
 const verified=await inspectCandidateReadingGrant(grant.token,{...grant,publicKey},Math.floor(startedAt/1000));
 if(verified?.state!=="valid")return false;
 const mayWrite=()=>stillCurrent()&&Math.max(Date.now(),
  Math.max(startedAt,verified.observedAt*1000)+Math.max(0,performance.now()-startMonotonic))<grant.expiresAt*1000;
 if(!mayWrite())return false;
 return useGrantStore<boolean>("readwrite",(store,set)=>{
  const key=scopeKey(scope),request=store.get(key);
  request.onsuccess=()=>{
   const prior=request.result as FieldReadingGrant|undefined;
   if(!mayWrite()||(prior?.token??null)!==previousToken){set(false);return;}
   store.put(grant,key);set(true);
  };
 });
}

// Archive is a separate key namespace in the existing key/value store. The
// original signed binding remains unchanged, and draft storage is never touched.
const archivePrefix=(scope:FieldReadingScope)=>'archive:'+scopeKey(scope)+':';
const archiveKey=(scope:FieldReadingScope,grant:FieldReadingGrant)=>archivePrefix(scope)+JSON.stringify([
 grant.binding.tenantId,grant.binding.cycleKey,grant.binding.cycleStartAt,grant.binding.cycleEndAt,
]);

export function isLaterFieldCycle(oldGrant:FieldReadingGrant,newGrant:FieldReadingGrant,scope:FieldReadingScope){
 if(!fieldGrantMatchesScope(oldGrant,scope)||!fieldGrantMatchesScope(newGrant,scope)||
  oldGrant.binding.tenantId!==newGrant.binding.tenantId||oldGrant.binding.cycleKey===newGrant.binding.cycleKey||
  oldGrant.token===newGrant.token||newGrant.expiresAt<=oldGrant.expiresAt)return false;
 const end=parseReadingCycleInstant(oldGrant.binding.cycleEndAt),start=parseReadingCycleInstant(newGrant.binding.cycleStartAt);
 // SQL cycle boundaries are inclusive; adjacent cycles differ by 1 microsecond.
 return !!end&&!!start&&compareReadingCycleInstants(start,end)>0;
}

export async function archiveExpiredFieldGrantAndSave(scope:FieldReadingScope,oldGrant:FieldReadingGrant,
 newGrant:FieldReadingGrant,publicKey:CryptoKey,stillCurrent:()=>boolean){
 const historical=structuredClone(oldGrant),active=structuredClone(newGrant),scoped={...scope};
 if(!stillCurrent()||!isLaterFieldCycle(historical,active,scoped))return false;
 const startedAt=Date.now(),mono=performance.now(),now=Math.floor(startedAt/1000);
 const oldState=await inspectCandidateReadingGrant(historical.token,{...historical,publicKey},now);
 const newState=await inspectCandidateReadingGrant(active.token,{...active,publicKey},now);
 if(oldState?.state!=="expired"||newState?.state!=="valid")return false;
 const mayWrite=()=>stillCurrent()&&Math.max(Date.now(),
  Math.max(startedAt,oldState.observedAt*1000,newState.observedAt*1000)+Math.max(0,performance.now()-mono))<active.expiresAt*1000;
 if(!mayWrite())return false;
 const expected=JSON.stringify(historical),key=scopeKey(scoped),archive=archiveKey(scoped,historical);
 // One atomic transaction: either both old and new grants are durable, or
 // the old active grant remains. A stale tab cannot replace newer state.
 return useGrantStore<boolean>("readwrite",(store,set)=>{
  const request=store.get(key);
  request.onsuccess=()=>{
   if(!mayWrite()||JSON.stringify(request.result)!==expected){set(false);return;}
   const existing=store.get(archive);
   existing.onsuccess=()=>{
    if(!mayWrite()||(existing.result!==undefined&&JSON.stringify(existing.result)!==expected)){set(false);return;}
    if(existing.result===undefined)store.add(historical,archive);
    store.put(active,key);set(true);
   };
  };
 });
}

// A failed or unauthenticated archive lookup must not be reported as empty.
export async function readArchivedFieldGrants(scope:FieldReadingScope,tenantId:number,publicKey:CryptoKey,now:number){
 const prefix=archivePrefix(scope);
 const rows=await useGrantStore<FieldReadingGrant[]>("readonly",(store,set)=>{
  const found:FieldReadingGrant[]=[];
  const request=store.openCursor(IDBKeyRange.bound(prefix,prefix+'\uffff'));
  request.onsuccess=()=>{
   const cursor=request.result;
   if(!cursor){set(found);return;}
   const grant=cursor.value as FieldReadingGrant;
   if(!fieldGrantMatchesScope(grant,scope)||grant.binding.tenantId!==tenantId||
    cursor.key!==archiveKey(scope,grant)){store.transaction.abort();return;}
   found.push(grant);cursor.continue();
  };
 });
 const verified:FieldReadingGrant[]=[];
 for(const grant of rows){
  if((await inspectCandidateReadingGrant(grant.token,{...grant,publicKey},now))?.state!=="expired")
   throw new Error("Historical draft custody unconfirmed");
  verified.push(grant);
 }
 return verified;
}
