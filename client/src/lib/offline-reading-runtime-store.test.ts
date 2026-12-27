import {beforeEach,expect,it,vi} from "vitest";
import {saveStoredFieldGrant} from "./offline-reading-runtime-store";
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
