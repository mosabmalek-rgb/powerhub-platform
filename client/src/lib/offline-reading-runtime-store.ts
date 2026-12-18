import type { OfflineReadingBinding } from "@shared/offline-reading-grant";
import type { OfflineReadingRoster } from "@shared/offline-reading-roster";
import { authorizeCandidateReadingGrant } from "./offline-reading-grant-candidate";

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
 return new Promise((resolve,reject)=>{
  const request=indexedDB.open(DB,1);
  request.onupgradeneeded=()=>request.result.createObjectStore(STORE);
  request.onerror=()=>reject(new Error("Offline grant storage unavailable"));
  request.onblocked=()=>reject(new Error("Offline grant storage blocked"));
  request.onsuccess=()=>{
   const db=request.result;
   const tx=db.transaction(STORE,mode);
   let result:T;
   tx.oncomplete=()=>{db.close();resolve(result);};
   tx.onabort=()=>{db.close();reject(new Error("Offline grant storage aborted"));};
   try{run(tx.objectStore(STORE),v=>{result=v;});}catch{tx.abort();}
  };
 });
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
 publicKey:CryptoKey,previousToken:string|null){
 if(!fieldGrantMatchesScope(grant,scope))return false;
 const verified=await authorizeCandidateReadingGrant(grant.token,{...grant,publicKey},Math.floor(Date.now()/1000));
 if(!verified)return false;
 return useGrantStore<boolean>("readwrite",(store,set)=>{
  const key=scopeKey(scope),request=store.get(key);
  request.onsuccess=()=>{
   const prior=request.result as FieldReadingGrant|undefined;
   if((prior?.token??null)!==previousToken){set(false);return;}
   store.put(grant,key);set(true);
  };
 });
}
