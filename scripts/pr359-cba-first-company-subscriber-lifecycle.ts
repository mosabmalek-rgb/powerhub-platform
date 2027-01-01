import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

type OwnerCall = (route: string, bearer: string, input?: object, mutation?: boolean) =>
  Promise<{ status: number; data?: any; error?: unknown }>;

// Only a continuation of the existing isolated, ordinary owner fixture.
// Exercises archive/restore, never the expired-subscriber purge worker.
export async function verifyFirstCompanySubscriberLifecycle(
  ownerCall: OwnerCall, bearer: string, siteId: number, tenantId: number,
  subscriberId: number, cloneSql: (query: string) => Promise<string>,
) {
  assert.equal(process.env.GITHUB_ACTIONS, "true");
  assert.equal(process.env.GITHUB_REF, "refs/heads/test/cba-runtime-integration-20261207");
  assert.ok([siteId,tenantId,subscriberId].every(n=>Number.isSafeInteger(n)&&n>0));
  const request=async(route:string,input:object,mutation=false)=>{
    const result=await ownerCall("powerhub.subscribers."+route,bearer,input,mutation);
    assert.equal(result.status,200,"first-company subscriber lifecycle "+route);
    assert.ok(result.data!==undefined&&result.data!==null);
    return result.data;
  };
  const scope="tenant_id="+tenantId+" AND site_id="+siteId+" AND id="+subscriberId;
  const activeCount=async()=>Number(await cloneSql("SELECT count(*) FROM public.subscribers WHERE tenant_id="+tenantId+" AND archived_at IS NULL"));
  const state=()=>cloneSql("SELECT concat_ws('|',service_status,archived_at IS NOT NULL,purge_after_at IS NOT NULL,purge_started_at IS NOT NULL) FROM public.subscribers WHERE "+scope);
  const financial=()=>cloneSql(`SELECT concat_ws('|',
    (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY t.id)::text,'[]')) FROM public.subscriber_balance_ledger t WHERE tenant_id=${tenantId}),
    (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY t.id)::text,'[]')) FROM public.payments t WHERE tenant_id=${tenantId}),
    (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY t.id)::text,'[]')) FROM public.account_transactions t WHERE tenant_id=${tenantId}),
    (SELECT md5(coalesce(jsonb_agg(to_jsonb(t) ORDER BY t.id)::text,'[]')) FROM public.invoices t WHERE tenant_id=${tenantId}),
    (SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId}))`);
  const audit=()=>NumberAwait(cloneSql(`SELECT count(*) FROM public.audit_logs WHERE tenant_id=${tenantId} AND site_id=${siteId} AND entity_type='subscriber' AND entity_id='${subscriberId}' AND action IN ('lifecycle_suspend','lifecycle_activate','lifecycle_archive','lifecycle_restore')`));
  async function NumberAwait(p:Promise<string>){const n=Number(await p);assert.ok(Number.isSafeInteger(n)&&n>=0);return n;}
  const inList=async(route:string)=>{
    const data=await request(route,{siteId});assert.ok(Array.isArray(data));
    return data.filter((x:any)=>Number(x.id)===subscriberId).length;
  };
  const initialCount=await activeCount(), initialAudit=await audit(), initialFinance=await financial();
  assert.ok(Number.isSafeInteger(initialCount)&&initialCount>=1);
  assert.equal(await state(),"active|f|f|f");
  assert.equal(await inList("list"),1);assert.equal(await inList("archived"),0);
  const ops:string[]=[];
  for(const [action,status,archived] of [["suspend","suspended",false],["activate","active",false],["archive","active",true],["restore","active",false]] as const){
    const input={siteId,subscriberId,action,clientOperationId:randomUUID()};ops.push(input.clientOperationId);
    const first=await request("lifecycle",input,true);
    assert.deepEqual([Number(first.subscriberId),first.action,first.serviceStatus,first.replayed],[subscriberId,action,status,false]);
    assert.equal(Boolean(first.archivedAt),archived);assert.equal(Boolean(first.purgeAfterAt),archived);
    const again=await request("lifecycle",input,true);
    assert.deepEqual([Number(again.subscriberId),again.action,again.serviceStatus,again.replayed],[subscriberId,action,status,true]);
    assert.deepEqual(again.archivedAt,first.archivedAt);assert.deepEqual(again.purgeAfterAt,first.purgeAfterAt);
    assert.equal(await state(),status+"|"+(archived?"t|t":"f|f")+"|f");
    assert.equal(await activeCount(),initialCount-(archived?1:0));
    assert.equal(await inList("list"),archived?0:1);assert.equal(await inList("archived"),archived?1:0);
    assert.equal(await audit(),initialAudit+ops.length);assert.equal(await financial(),initialFinance);
  }
  assert.equal(await cloneSql(`SELECT count(*) FROM public.offline_sync_operations WHERE tenant_id=${tenantId} AND site_id=${siteId} AND operation_type='subscriber_lifecycle' AND entity_id=${subscriberId} AND client_operation_id IN (${ops.map(x=>"'"+x+"'").join(",")})`),"4");
  console.log("PR359_CBA_FIRST_COMPANY_SUBSCRIBER_LIFECYCLE_PASS mounted_owner=true suspend_activate_archive_restore=true exact_replays=4 audit_records=4 quota_usage=true ledger_unchanged=true purge_started=false hosted=false release_authorized=false");
}
