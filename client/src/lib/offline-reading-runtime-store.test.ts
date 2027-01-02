import {beforeEach,expect,it,vi} from "vitest";
import {saveStoredFieldGrant,archiveExpiredFieldGrantAndSave,isLaterFieldCycle,readArchivedFieldGrants} from "./offline-reading-runtime-store";
const mock=vi.hoisted(()=>({inspect:vi.fn(),store:vi.fn()}));
vi.mock("./offline-reading-grant-candidate",()=>({inspectCandidateReadingGrant:mock.inspect}));
vi.mock("./offline-field-review-store-candidate",()=>({runFieldReadingStore:mock.store}));
const scope={userId:"fixture",userPk:7,siteId:11,deviceId:"fixture"};
const start=1_800_000_000_000;
const grant={token:"fixture",binding:{...scope,tenantId:1,cycleKey:"fixture",cycleStartAt:"",cycleEndAt:""},expiresAt:start/1000+10,roster:{ids:[7],sha256:""}};
beforeEach(()=>{vi.resetAllMocks();});
it.each(["revoked","expired","current"])("checks the grant at the IndexedDB write boundary: %s",async(mode)=>{
 const wall=vi.spyOn(Date,"now").mockReturnValue(start);
 try{
  mock.inspect.mockResolvedValue({state:"valid",observedAt:start/1000});
  let allowed=true;
  const put=vi.fn();
  mock.store.mockImplementation(async(_d,_s,_m,_u,run)=>{
   const req={onsuccess:()=>{},result:undefined};
   let result:unknown;
   run({get:()=>req,put},(value:unknown)=>{result=value;});
   if(mode==="revoked")allowed=false;
   if(mode==="expired")wall.mockReturnValue(start+10_000);
   req.onsuccess();
   return result;
  });
  const result=await saveStoredFieldGrant(scope,grant as never,{} as CryptoKey,null,()=>allowed);
  expect(result).toBe(mode==="current");
  expect(put).toHaveBeenCalledTimes(mode==="current"?1:0);
 }finally{wall.mockRestore();}
});

const expiredGrant={...grant,token:"historical",expiresAt:start/1000-1,
 binding:{...grant.binding,cycleKey:"MONTHLY:2026-12-01",cycleStartAt:"2026-11-30T22:00:00Z",cycleEndAt:"2026-12-31T21:59:59.999999Z"}};
const newCycle={...grant,token:"fresh",binding:{...grant.binding,cycleKey:"MONTHLY:2027-01-01",
 cycleStartAt:"2026-12-31T22:00:00Z",cycleEndAt:"2027-01-31T21:59:59.999999Z"}};
it("orders adjacent inclusive cycle boundaries without millisecond rounding",()=>{
 expect(isLaterFieldCycle(expiredGrant,newCycle,scope)).toBe(true);
 expect(isLaterFieldCycle(expiredGrant,{...newCycle,binding:{...newCycle.binding,cycleStartAt:expiredGrant.binding.cycleEndAt}},scope)).toBe(false);
 expect(isLaterFieldCycle(expiredGrant,{...newCycle,binding:{...newCycle.binding,cycleKey:expiredGrant.binding.cycleKey}},scope)).toBe(false);
 expect(isLaterFieldCycle(expiredGrant,{...newCycle,binding:{...newCycle.binding,tenantId:2}},scope)).toBe(false);
 expect(isLaterFieldCycle(expiredGrant,{...newCycle,binding:{...newCycle.binding,deviceId:"other"}},scope)).toBe(false);
});
it.each(["valid","stale","collision","already-archived","revoked","elapsed","invalid-old","invalid-new","not-expired"])(
 "archives the exact historical grant and replaces active only at the same transaction (%s)",async(mode)=>{
  const wall=vi.spyOn(Date,"now").mockReturnValue(start);
  try{
   mock.inspect.mockImplementation(async(token:string)=>token==="historical"?
    mode==="invalid-old"?null:{state:mode==="not-expired"?"valid":"expired",observedAt:start/1000}:
    mode==="invalid-new"?null:{state:"valid",observedAt:start/1000});
   let allowed=true; const add=vi.fn(),put=vi.fn();let firstKey:unknown,secondKey:unknown;
   mock.store.mockImplementation(async(_d,_s,access,_u,run)=>{
    expect(access).toBe("readwrite");
    const first={onsuccess:()=>{},result:mode==="stale"?newCycle:expiredGrant};
    const second={onsuccess:()=>{},result:mode==="collision"?newCycle:mode==="already-archived"?expiredGrant:undefined};
    const get=vi.fn().mockImplementationOnce(key=>{firstKey=key;return first;}).mockImplementationOnce(key=>{secondKey=key;return second;});
    let result:unknown;
    run({get,add,put},(value:unknown)=>{result=value;});
    first.onsuccess();
    if(mode==="revoked")allowed=false;
    if(mode==="elapsed")wall.mockReturnValue(start+10_000);
    if(get.mock.calls.length===2)second.onsuccess();
    return result;
   });
   const result=await archiveExpiredFieldGrantAndSave(scope,expiredGrant,newCycle,{} as CryptoKey,()=>allowed);
   expect(result).toBe(mode==="valid"||mode==="already-archived");
   if(result){
    expect(firstKey).not.toBe(secondKey);
    expect(put).toHaveBeenCalledExactlyOnceWith(newCycle,firstKey);
    if(mode==="valid")expect(add).toHaveBeenCalledExactlyOnceWith(expiredGrant,secondKey);
    else expect(add).not.toHaveBeenCalled();
   }else{expect(add).not.toHaveBeenCalled();expect(put).not.toHaveBeenCalled();}
  }finally{wall.mockRestore();}
 });
it.each(["same","wrong-tenant","wrong-key","invalid-signature"])("historical lookup fails closed on %s",async(mode)=>{
 vi.stubGlobal("IDBKeyRange",{bound:vi.fn()});
 try{
  mock.inspect.mockResolvedValue(mode==="invalid-signature"?null:{state:"expired",observedAt:start/1000});
  const value=mode==="wrong-tenant"?{...expiredGrant,binding:{...expiredGrant.binding,tenantId:2}}:expiredGrant;
  const exactKey='archive:'+JSON.stringify([scope.userId,scope.userPk,scope.deviceId,scope.siteId])+':'+
   JSON.stringify([value.binding.tenantId,value.binding.cycleKey,value.binding.cycleStartAt,value.binding.cycleEndAt]);
  mock.store.mockImplementation(async(_d,_s,access,_u,run)=>{
   expect(access).toBe("readonly");
   let result:unknown;
   const cursor={value,key:mode==="wrong-key"?"wrong":exactKey,continue:()=>{request.result=null;request.onsuccess();}};
   const request:{result:typeof cursor|null;onsuccess:()=>void}={result:cursor,onsuccess:()=>{}};
   run({openCursor:()=>request,transaction:{abort:()=>{throw new Error("aborted");}}},(x:unknown)=>{result=x;});
   request.onsuccess();return result;
  });
  const result=readArchivedFieldGrants(scope,1,{} as CryptoKey,start/1000);
  if(mode==="same")await expect(result).resolves.toEqual([expiredGrant]);
  else await expect(result).rejects.toThrow();
 }finally{vi.unstubAllGlobals();}
});
