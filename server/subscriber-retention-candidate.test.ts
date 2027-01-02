import {describe,it,expect,vi} from "vitest";
import {runTokenRetentionCandidate} from "./subscriber-retention-candidate";
const row=(i:number)=>({subscriber_id:String(i),tenant_id:7,site_id:"9",claim_token:`00000000-0000-4000-8000-${String(i).padStart(12,"0")}`});
const ok=(data:unknown)=>({data,error:null});
describe("unmounted token retention candidate",()=>{
 it("bounds all-confirmed false/reset paths at 17 calls and preserves scope/token",async()=>{
  const rows=Array.from({length:8},(_,i)=>row(i+1));
  const rpc=vi.fn(async(name:string)=>ok(name==="powerhub_cba_claim_expired_subscribers"?rows:name==="powerhub_cba_reset_subscriber_purge_claim"));
  const out=await runTokenRetentionCandidate(rpc);
  expect(out).toMatchObject({status:"confirmed",claimed:8,purged:0,reset:8,unresolved:0,rpcCalls:17,activationAuthorized:false});
  expect(rpc.mock.calls).toHaveLength(17);expect(rpc).toHaveBeenNthCalledWith(1,"powerhub_cba_claim_expired_subscribers",{p_limit:8});
  for(let i=0;i<8;i++){const args={p_subscriber_id:i+1,p_claim_token:rows[i].claim_token};expect(rpc).toHaveBeenNthCalledWith(2+i*2,"powerhub_cba_finalize_expired_subscriber_purge",args);expect(rpc).toHaveBeenNthCalledWith(3+i*2,"powerhub_cba_reset_subscriber_purge_claim",args);}
  expect(JSON.stringify(out)).not.toContain(rows[0].claim_token);
 });
 it.each([true,null,[row(1),row(1)],[row(1),{...row(2),claim_token:row(1).claim_token}],[{...row(1),subscriber_id:"1e2"}],[{...row(1),tenant_id:0}],[{...row(1),site_id:"01"}],[{...row(1),claim_token:"bad"}],Array.from({length:9},(_,i)=>row(i+1))].map(v=>[v]))("denies malformed claim response without any finalize/reset",async bad=>{
  const rpc=vi.fn(async()=>ok(bad));const out=await runTokenRetentionCandidate(rpc);expect(out).toMatchObject({status:"claim-unresolved",claimed:null,unresolved:null,rpcCalls:1});expect(rpc).toHaveBeenCalledTimes(1);
 });
 it.each([undefined,null,"true",[true],{ok:true}].map(v=>[v]))("does not reset or retry an ambiguous finalize nor process remaining claims",async data=>{
  const rpc=vi.fn().mockResolvedValueOnce(ok([row(1),row(2)])).mockResolvedValueOnce(ok(data));
  const out=await runTokenRetentionCandidate(rpc);expect(out).toMatchObject({status:"reconciliation-required",claimed:2,purged:0,unresolved:2,rpcCalls:2,items:[{outcome:"finalize-unresolved"},{outcome:"not-attempted"}]});expect(rpc).toHaveBeenCalledTimes(2);
 });
 it("preserves verified prior success, no reset/retry after thrown finalize",async()=>{
  const rpc=vi.fn().mockResolvedValueOnce(ok([row(1),row(2),row(3)])).mockResolvedValueOnce(ok(true)).mockRejectedValueOnce(new Error("secret-sensitive failure"));
  const out=await runTokenRetentionCandidate(rpc);expect(out).toMatchObject({status:"reconciliation-required",claimed:3,purged:1,reset:0,unresolved:2,rpcCalls:3,items:[{outcome:"purged"},{outcome:"finalize-unresolved"},{outcome:"not-attempted"}]});expect(JSON.stringify(out)).not.toContain("secret-sensitive");expect(rpc).toHaveBeenCalledTimes(3);
 });
 it("explicit false then ambiguous reset halts; errors with data true are unresolved",async()=>{
  const rpc=vi.fn().mockResolvedValueOnce(ok([row(1),row(2)])).mockResolvedValueOnce(ok(false)).mockResolvedValueOnce({data:true,error:{message:"unconfirmed"}});
  expect(await runTokenRetentionCandidate(rpc)).toMatchObject({status:"reconciliation-required",rpcCalls:3,items:[{outcome:"reset-unresolved"},{outcome:"not-attempted"}]});expect(rpc).toHaveBeenCalledTimes(3);
 });
 it("rejects invalid budget before transport and no retry on claim failure",async()=>{
  const rpc=vi.fn().mockRejectedValue(new Error("unconfirmed"));for(const n of [0,9,Infinity,1.1,NaN])await expect(runTokenRetentionCandidate(rpc,n)).rejects.toThrow("CB_A_RETENTION_BATCH_LIMIT");expect(rpc).not.toHaveBeenCalled();expect(await runTokenRetentionCandidate(rpc,1)).toMatchObject({status:"claim-unresolved",rpcCalls:1});expect(rpc).toHaveBeenCalledTimes(1);
 });
});
