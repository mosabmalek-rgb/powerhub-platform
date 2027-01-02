import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

type OwnerCall = (route: string,bearer: string,input?: object,mutation?: boolean) =>
  Promise<{ status: number; data?: any; error?: unknown }>;

// Ordinary expense posting through the existing disposable mounted owner
// harness. No independent runner, provider contact, or entitlement changes.
export async function verifyFirstCompanyExpensesFlow(
  ownerCall: OwnerCall,bearer: string,siteId: number,tenantId: number,accountId: number,
  cloneSql: (query: string) => Promise<string>,
) {
  const positiveId=(value: unknown)=>{
    const id=Number(value);
    assert.ok(Number.isSafeInteger(id)&&id>0);
    return id;
  };
  [siteId,tenantId,accountId].forEach(positiveId);
  const request=async(route:string,input:object,write=false)=>{
    const res=await ownerCall("powerhub."+route,bearer,input,write);
    assert.equal(res.status,200,"first-company expense workflow: "+route);
    assert.ok(res.data!==undefined&&res.data!==null);
    return res.data;
  };
  const balanceCents=async()=>{
    const accounts=await request("companyAccounts.list",{siteId});
    assert.ok(Array.isArray(accounts));
    const selected=accounts.filter((row:{id:number})=>row.id===accountId);
    assert.equal(selected.length,1);
    assert.equal(selected[0].accountType,"cash");
    const amount=Number(selected[0].balance);
    assert.ok(Number.isFinite(amount));
    return Math.round(amount*100);
  };
  const boundary=()=>cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.payments WHERE tenant_id=${tenantId}),
    (SELECT count(*) FROM public.notification_messages WHERE tenant_id=${tenantId})
  )`);
  const boundaryBefore=await boundary();
  const opening=await balanceCents();
  assert.ok(opening>=500,"disposable owner account must already cover the planned expenses");
  const available=await request("expenses.filterAccounts",{siteId});
  assert.equal(available.filter((row:{id:number;accountType:string})=>row.id===accountId&&row.accountType==="cash").length,1);

  const cases=[
    { category:"transport", expenseClassification:"operating", amount:3.25 },
    { category:"other", expenseClassification:"non_operating", amount:1.75 },
  ] as const;
  const posted:Array<{id:number;transactionId:number;classification:string;amount:number;description:string;referenceNo:string;category:string}>=[];
  let remaining=opening;
  for(const fixture of cases){
    const referenceNo="CBA-EXP-"+randomUUID();
    const description="CB-A Fixture "+fixture.expenseClassification+" expense";
    const input={siteId,companyAccountId:accountId,...fixture,description,referenceNo,clientOperationId:randomUUID()};
    const created=await request("expenses.create",input,true);
    const id=positiveId(created.id),transactionId=positiveId(created.transactionId);
    assert.equal(created.replayed,false);
    const replay=await request("expenses.create",input,true);
    assert.deepEqual([positiveId(replay.id),positiveId(replay.transactionId),replay.replayed],[id,transactionId,true]);
    remaining-=Math.round(fixture.amount*100);
    assert.equal(await balanceCents(),remaining);
    posted.push({id,transactionId,classification:fixture.expenseClassification,amount:fixture.amount,description,referenceNo,category:fixture.category});
  }
  assert.equal(new Set(posted.map(row=>row.id)).size,2);
  assert.equal(new Set(posted.map(row=>row.transactionId)).size,2);
  assert.equal(remaining,opening-500);
  const list=await request("expenses.list",{siteId});
  const page=await request("expenses.page",{siteId,companyAccountId:accountId,limit:50});
  const history=await request("companyAccounts.history",{siteId,accountId,limit:50});
  assert.ok(Array.isArray(list)&&Array.isArray(page.items)&&Array.isArray(history.items));
  for(const item of posted){
    for(const rows of [list,page.items]){
      const matching=rows.filter((row:{id:number})=>row.id===item.id);
      assert.equal(matching.length,1);
      const row=matching[0];
      assert.deepEqual([row.siteId,row.tenantId,row.expenseClassification,row.category,Number(row.amount),row.description,row.referenceNo],
        [siteId,tenantId,item.classification,item.category,item.amount,item.description,item.referenceNo]);
    }
    assert.equal(page.items.find((row:{id:number})=>row.id===item.id).companyAccountId,accountId);
    const movement=history.items.filter((row:{id:number})=>row.id===item.transactionId);
    assert.equal(movement.length,1);
    assert.deepEqual([movement[0].accountId,movement[0].tenantId,movement[0].siteId,Number(movement[0].amount),movement[0].transactionType],
      [accountId,tenantId,siteId,item.amount,"withdrawal"]);
  }
  const expenseIds=posted.map(row=>row.id).join(","),transactionIds=posted.map(row=>row.transactionId).join(",");
  assert.equal(await cloneSql(`SELECT concat_ws('|',
    (SELECT count(*) FROM public.expenses WHERE tenant_id=${tenantId} AND site_id=${siteId} AND company_account_id=${accountId} AND id IN (${expenseIds})),
    (SELECT count(*) FROM public.account_transactions WHERE tenant_id=${tenantId} AND site_id=${siteId} AND account_id=${accountId} AND id IN (${transactionIds}) AND transaction_type='withdrawal'),
    (SELECT count(*) FROM public.expenses WHERE tenant_id=${tenantId} AND id IN (${expenseIds}) AND expense_classification='operating' AND amount=3.25),
    (SELECT count(*) FROM public.expenses WHERE tenant_id=${tenantId} AND id IN (${expenseIds}) AND expense_classification='non_operating' AND amount=1.75)
  )`),"2|2|1|1");
  assert.equal(await boundary(),boundaryBefore,"ordinary expense must not create subscriber payments or messages");
  console.log("PR359_CBA_FIRST_COMPANY_EXPENSES_FLOW_PASS mounted_owner=true operating=3.25 non_operating=1.75 total_cash_decrease=5 exact_replay=true expense_rows=2 withdrawals=2 filtered_page=true history=true hosted=false release_authorized=false");
}
