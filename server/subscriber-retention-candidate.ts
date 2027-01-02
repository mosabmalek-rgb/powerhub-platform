// Disposable/mocked candidate only. Never scheduled or activated by config.
export const CBA_RETENTION_MAX_CLAIMS=8;
export const CBA_RETENTION_MAX_RPCS=17;
type Name="powerhub_cba_claim_expired_subscribers"|"powerhub_cba_finalize_expired_subscriber_purge"|"powerhub_cba_reset_subscriber_purge_claim";
export type RetentionRpc=(name:Name,args:Record<string,number|string>)=>PromiseLike<{data:unknown;error:unknown}>;
type Scope={subscriberId:number;tenantId:number;siteId:number};
type Claim=Scope&{token:string};
type Outcome="purged"|"reset-confirmed"|"finalize-unresolved"|"reset-unresolved"|"not-attempted";
type Item=Scope&{outcome:Outcome};
function positiveId(raw:unknown):number|null{
 const n=typeof raw==="number"?raw:typeof raw==="string"&&/^[1-9][0-9]*$/.test(raw)&&raw===raw.trim()?Number(raw):NaN;
 return Number.isSafeInteger(n)&&n>0?n:null;
}
function claims(raw:unknown,limit:number):Claim[]|null{
 if(!Array.isArray(raw)||raw.length>limit)return null;
 const result:Claim[]=[];const ids=new Set<number>(),tokens=new Set<string>();
 for(const row of raw){
  if(!row||typeof row!=="object"||Array.isArray(row)||Object.keys(row).sort().join(",")!=="claim_token,site_id,subscriber_id,tenant_id")return null;
  const subscriberId=positiveId(row.subscriber_id),tenantId=positiveId(row.tenant_id),siteId=positiveId(row.site_id),token=row.claim_token;
  if(subscriberId===null||tenantId===null||siteId===null||typeof token!=="string"||token.length!==36||!/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(token)||ids.has(subscriberId)||tokens.has(token))return null;
  ids.add(subscriberId);tokens.add(token);result.push({subscriberId,tenantId,siteId,token});
 }
 return result;
}
export async function runTokenRetentionCandidate(rpc:RetentionRpc,batchSize=CBA_RETENTION_MAX_CLAIMS){
 if(!Number.isSafeInteger(batchSize)||batchSize<1||batchSize>CBA_RETENTION_MAX_CLAIMS)throw new RangeError("CB_A_RETENTION_BATCH_LIMIT");
 let rpcCalls=0;
 async function call(name:Name,args:Record<string,number|string>):Promise<unknown>{
  if(rpcCalls>=CBA_RETENTION_MAX_RPCS)return undefined;
  rpcCalls++;
  try{const reply=await rpc(name,args);return reply?.error===null?reply.data:undefined;}catch{return undefined;}
 }
 const batch=claims(await call("powerhub_cba_claim_expired_subscribers",{p_limit:batchSize}),batchSize);
 const items:Item[]=[];
 if(batch===null)return {status:"claim-unresolved" as const,claimed:null,purged:0,reset:0,unresolved:null,rpcCalls,items,activationAuthorized:false as const};
 let halt=false;
 for(const claim of batch){
  const {token,...scope}=claim;let outcome:Outcome="not-attempted";
  if(!halt){
   const args={p_subscriber_id:scope.subscriberId,p_claim_token:token};
   const result=await call("powerhub_cba_finalize_expired_subscriber_purge",args);
   if(result===true)outcome="purged";
   else if(result===false){
    const reset=await call("powerhub_cba_reset_subscriber_purge_claim",args);
    if(reset===true)outcome="reset-confirmed";else {outcome="reset-unresolved";halt=true;}
   }else{outcome="finalize-unresolved";halt=true;}
  }
  items.push({...scope,outcome});
 }
 const purged=items.filter(x=>x.outcome==="purged").length,reset=items.filter(x=>x.outcome==="reset-confirmed").length;
 const unresolved=items.length-purged-reset;
 return {status:unresolved?"reconciliation-required" as const:"confirmed" as const,claimed:items.length,purged,reset,unresolved,rpcCalls,items,activationAuthorized:false as const};
}
