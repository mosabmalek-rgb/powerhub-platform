import { expect, it, vi } from "vitest";
import { createCandidateQuickReceiptRecovery as create } from "./quick-receipt-recovery-candidate";

const A="abcdef12-3456-7890-abcd-ef1234567890", B="abcdef12-3456-7890-abcd-ef1234567891";
const base={projectRef:"abcdefghijklmnopqrst",tenantId:1,actorId:2,siteId:3,expectedAuthUserId:"abcdef12-3456-7890-abcd-ef1234567892"};
const yes={state:"confirmed"};
function fixture(){
 const rows=new Map<string,string>();
 const storage={getItem:(key:string)=>rows.get(key)??null,setItem:(key:string,value:string)=>{rows.set(key,value);},removeItem:(key:string)=>{rows.delete(key);}};
 let tail:Promise<unknown>=Promise.resolve();
 const locks={request<T>(_name:string,cb:()=>T|Promise<T>){const next=tail.then(cb);tail=next.catch(()=>{});return next;}};
 let scope={...base};
 const get=()=>scope;
 const probe=vi.fn(async(_binding:typeof base,_operationId:string):Promise<unknown>=>yes);
 return {rows,storage,locks,probe,swap:(change:Partial<typeof base>)=>{scope={...scope,...change};},open:()=>create(storage,locks,scope,get,probe)};
}

it("keeps project, tenant, actor, site and Auth namespaces independent",async()=>{
 for(const changed of [{projectRef:"zyxwvutsrqponmlkjihg"},{tenantId:4},{actorId:4},{siteId:4},{expectedAuthUserId:B}]){
  const f=fixture(),old=f.open();expect(await old.remember(A)).toBe(true);
  f.swap(changed);expect(old.read().state).toBe("unavailable");expect(f.open().read().state).toBe("empty");
  expect([...f.rows.values()]).toEqual([A]);expect(await old.resolve()).toBe("unresolved");
 }
});
it("only an exact positive status clears, with the transport identity bound",async()=>{
 const f=fixture(),j=f.open();expect(await j.remember(A)).toBe(true);expect(await j.remember(B)).toBe(false);
 f.probe.mockResolvedValueOnce({state:"unresolved"}).mockRejectedValueOnce(Error("status unavailable")).mockResolvedValueOnce({state:"confirmed",unexpected:true});
 for(let n=0;n<3;n++)expect(await j.resolve()).toBe("unresolved");
 expect(j.read()).toEqual({state:"pending",operationId:A});
 expect(await j.resolve()).toBe("cleared");expect(f.probe).toHaveBeenLastCalledWith(base,A);expect(j.read().state).toBe("empty");
});
it("holds on corruption, missing lock, or stale auth generation even when IDs match again",async()=>{
 const f=fixture(),j=f.open();const unlocked=create(f.storage,null,base,()=>base,f.probe);
 expect(await unlocked.remember(A)).toBe(false);expect(await unlocked.resolve()).toBe("unresolved");
 expect(await j.remember(A)).toBe(true);const key=[...f.rows.keys()][0]!;
 f.rows.set(key,"corrupt");expect(j.read().state).toBe("unavailable");expect(await j.resolve()).toBe("unresolved");
 f.rows.set(key,A);
 f.probe.mockImplementationOnce(async()=>{f.swap({siteId:7});f.swap({siteId:base.siteId});return yes;});
 expect(await j.resolve()).toBe("unresolved");expect(f.open().read()).toEqual({state:"pending",operationId:A});
});
it("never clears the slot replaced by a cooperating peer while a read is pending",async()=>{
 const f=fixture(),j=f.open(),peer=f.open();expect(await j.remember(A)).toBe(true);
 let release!:(value:unknown)=>void;
 f.probe.mockImplementationOnce(()=>new Promise(resolve=>{release=resolve;}));
 const pending=j.resolve();
 // Peer confirms A and then stages B; the delayed proof for A must not clear B.
 expect(await peer.resolve()).toBe("cleared");expect(await peer.remember(B)).toBe(true);
 release(yes);expect(await pending).toBe("unresolved");expect(j.read()).toEqual({state:"pending",operationId:B});
});
it("never stores payloads or automatically adopts old unscoped journal slots",async()=>{
 const f=fixture();
 f.rows.set("powerhub.quick-receipt.v1:2:3",B);
 const j=f.open();expect(j.read().state).toBe("empty");expect(await j.remember(A)).toBe(true);
 expect([...f.rows.values()].sort()).toEqual([A,B].sort());
 expect(await j.resolve()).toBe("cleared");expect([...f.rows.entries()]).toEqual([["powerhub.quick-receipt.v1:2:3",B]]);
});
