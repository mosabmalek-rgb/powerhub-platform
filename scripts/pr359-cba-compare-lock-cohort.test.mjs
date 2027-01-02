import assert from 'node:assert/strict';
import test from 'node:test';
import { bindDepositGlDependencies, bindObservedPayrollPayout, bindObservedWarehouseForeignKeys, bindStockParentUnionAtDelta, compareProbes, readProbe, routineDetailDigest, incomingFkDetailDigest, triggerDetailDigest, verifyRestoredLockCohort } from './pr359-cba-compare-lock-cohort.mjs';

const hash = c => c.repeat(64);
const rows = (pairs, aggregate = routineDetailDigest(pairs)) =>
  ['foreign_key', 'relation', 'routine', 'routine_detail', 'trigger'].map(kind => ({
    kind, objects: kind.startsWith('routine') ? pairs.length : 1,
    digest: kind.startsWith('routine') ? aggregate : hash('f'),
    detail: kind === 'routine_detail' ? pairs : null,
  }));
const json = input => readProbe(JSON.stringify(input));
const psql = input => readProbe(input.map(row =>
  [row.kind, row.objects, row.digest, row.detail === null ? '' : JSON.stringify(row.detail)].join('|')
).join('\n'));

test('compares hosted JSON and restore output by signature, not name or row position', () => {
  const reference = rows([['issued()', hash('1')], ['paid()', hash('2')], ['paid(id bigint)', hash('3')]]);
  const target = rows([['paid(id bigint)', hash('4')], ['paid()', hash('2')], ['other()', hash('5')]]);
  const report = compareProbes(psql(reference), json(target));
  assert.deepEqual(report.routines, [
    {signature:'issued()',status:'reference_only'},
    {signature:'other()',status:'target_only'},
    {signature:'paid()',status:'identical'},
    {signature:'paid(id bigint)',status:'different'},
  ]);
  assert.equal(report.catalog.find(row => row.kind === 'routine').identical, false);
  assert.equal(report.catalog.find(row => row.kind === 'trigger').identical, true);
  assert.equal(report.hostedCompatibilityApproved, false);
  assert.equal(report.globalOrderApproved, false);
});

test('fails closed on truncated results, duplicate signatures or mismatched summary', () => {
  const normal = rows([['issued()', hash('1')]]);
  assert.throws(() => json(normal.slice(1)), /Incomplete/);
  assert.throws(() => json(rows([['issued()', hash('1')], ['issued()', hash('2')]])), /duplicate routine/);
  assert.throws(() => json(normal.map(row => row.kind === 'routine_detail' ? {...row,digest:hash('3')} : row)), /match summary/);
  assert.throws(() => json([...normal,normal[0]]), /duplicate catalog/);
  assert.throws(() => json(normal.map(row => row.kind === 'routine_detail'
    ? {...row,detail:[['issued()',hash('2')]]} : row)), /digest mismatch/);
  assert.throws(() => json(rows([['issued()',hash('1')]],hash('b'))), /digest mismatch/);
});

test('restored cohort requires complete relation and routine scope', () => {
  const full = rows(Array.from({length:10},(_,i)=>['fn'+i+'()', hash('1')]))
    .map(row=>row.kind==='relation'?{...row,objects:14}:row);
  const previous=JSON.stringify(full);
  assert.throws(()=>verifyRestoredLockCohort(previous),/Incomplete restored/);
  full.push({kind:"incoming_external_foreign_key",objects:32,digest:hash("e"),detail:null});
  assert.throws(()=>verifyRestoredLockCohort(JSON.stringify(full)),/Incomplete restored/);
  const pairs=Array.from({length:32},(_,i)=>[
    "public.child.fk"+i,["public.expenses","a",i===0?"c":"r",false,false,true,hash("f")],
  ]);
  full.push({kind:"incoming_fk_detail",objects:32,digest:incomingFkDetailDigest(pairs),detail:pairs});
  assert.throws(()=>verifyRestoredLockCohort(JSON.stringify(full)),/Incomplete restored/);
  const triggers = [["expenses.trigger",["public.guard()","O",7,hash("a"),hash("b")]]];
  full.push({kind:"trigger_detail",objects:1,digest:triggerDetailDigest(triggers),detail:triggers});
  assert.throws(()=>verifyRestoredLockCohort(JSON.stringify(full)),/Incomplete restored/);
  const localPairs=[["public.child.local_fk",["public.parent","a","c",false,false,true,hash("a")]]];
  const local = {kind:"local_fk_detail",objects:1,digest:incomingFkDetailDigest(localPairs),detail:localPairs};
  full.splice(0,0,local);
  assert.throws(()=>verifyRestoredLockCohort(JSON.stringify(full)),/Incomplete restored/);
  const adjacentPairs = [["public.child",triggers.map(([identity,definition])=>[identity.split('.').at(-1),...definition])],
    ["public.parent",[]]];
  const adjacent = {kind:"adjacent_relation_triggers",objects:2,digest:incomingFkDetailDigest(adjacentPairs),detail:adjacentPairs};
  full.unshift(adjacent);
  const serialized=JSON.stringify(full);
  assert.deepEqual(compareProbes(readProbe(serialized),readProbe(previous)).catalog.at(-1),
    {kind:"incoming_external_foreign_key",referenceObjects:32,targetObjects:null,identical:false});
  const actual=verifyRestoredLockCohort(serialized);
  assert.equal(actual.localFkWithReferentialWrites,1);
  assert.equal(actual.localFkDetailDigest,local.digest);
  assert.equal(actual.adjacentFkEndpoints,2);
  assert.equal(actual.adjacentUserTriggers,1);
  assert.equal(compareProbes(json(full),json(full.slice(1))).adjacentFkEndpointTriggerComparison,null);
  const missing=structuredClone(full);
  missing[0].detail.pop();
  missing[0].objects=1;
  missing[0].digest=incomingFkDetailDigest(missing[0].detail);
  assert.throws(()=>json(missing),/Missing adjacent FK endpoint/);
  const localDrift=structuredClone(full);
  localDrift[1].detail[0][1][0]="public.other_parent";
  assert.throws(()=>json(localDrift),/Local FK detail digest mismatch/);
  localDrift[1].digest=incomingFkDetailDigest(localDrift[1].detail);
  assert.throws(()=>json(localDrift),/Invalid adjacent FK endpoint/);
  localDrift[0].detail[1][0]="public.other_parent";
  localDrift[0].digest=incomingFkDetailDigest(localDrift[0].detail);
  assert.deepEqual(compareProbes(json(full),json(localDrift)).localForeignKeyComparison,
    [{identity:"public.child.local_fk",status:"different"}]);
  assert.deepEqual(compareProbes(json(full),json(localDrift)).adjacentFkEndpointTriggerComparison,
    [{identity:"public.child",status:"identical"},{identity:"public.other_parent",status:"target_only"},
     {identity:"public.parent",status:"reference_only"}]);
  assert.equal(actual.routines,10);
  assert.equal(actual.incomingExternalForeignKeys,32);
  assert.equal(actual.incomingFkWithReferentialWrites,1);
  assert.equal(actual.incomingFkDetailDigest,incomingFkDetailDigest(pairs));
  const edited=structuredClone(full);
  edited.at(-2).detail[0][1][2]="n";
  assert.throws(()=>verifyRestoredLockCohort(JSON.stringify(edited)),/Incoming FK detail digest mismatch/);
  edited.at(-2).digest=incomingFkDetailDigest(edited.at(-2).detail);
  assert.deepEqual(compareProbes(json(full),json(edited)).incomingForeignKeyComparison[0],
    {identity:"public.child.fk0",status:"different"});
  const duplicate=structuredClone(full);
  duplicate.at(-2).detail[1][0]=duplicate.at(-2).detail[0][0];
  assert.throws(()=>json(duplicate),/duplicate incoming FK identity/);
  assert.equal(actual.globalOrderApproved,false);
  assert.throws(()=>verifyRestoredLockCohort(JSON.stringify(full.map(r=>r.kind==='relation'?{...r,objects:13}:r))),/Incomplete restored/);
  assert.throws(()=>verifyRestoredLockCohort(JSON.stringify([...full,{kind:'missing_routine',objects:1,digest:hash('1'),detail:['fn']} ])),/Incomplete restored/);
});

test('distinguishes installed trigger identity, enable state, and body drift without inferring a rank', () => {
  const base = rows([['issued()',hash('1')]]);
  const trigger = (details) => {
    const adjusted = base.map(r => r.kind === 'trigger' ? {...r,objects:details.length} : r);
    return [...adjusted,{kind:'trigger_detail',objects:details.length,digest:triggerDetailDigest(details),detail:details}];
  };
  const a=['expenses.guard',['public.guard()','O',7,hash('a'),hash('b')]];
  const b=['expenses.delta',['public.delta()','O',5,hash('c'),hash('d')]];
  const c=['expenses.guard',['public.guard()','D',7,hash('a'),hash('b')]];
  const d=['expenses.new',['public.delta()','A',5,hash('c'),hash('e')]];
  assert.deepEqual(compareProbes(psql(trigger([a,b])),json(trigger([c,d]))).triggerComparison,[
    {identity:'expenses.delta',status:'reference_only',referenceEnabled:'O',targetEnabled:null},
    {identity:'expenses.guard',status:'different',referenceEnabled:'O',targetEnabled:'D'},
    {identity:'expenses.new',status:'target_only',referenceEnabled:null,targetEnabled:'A'},
  ]);
  assert.equal(compareProbes(json(base),json(trigger([a,b]))).triggerComparison,null);
  assert.throws(()=>json(trigger([a,a])),/duplicate installed trigger/);
  const tampered=trigger([a,b]);
  tampered.at(-1).detail=[c,b];
  assert.throws(()=>json(tampered),/Trigger detail digest mismatch/);
  const truncated=trigger([a,b]);
  truncated.at(-1).detail.pop();
  assert.throws(()=>json(truncated),/Trigger detail does not match summary/);
});

test("joins only observed warehouse row boundaries to exact eligible FK facts",()=>{
 const observed=['fk','destination_fk','item_fk'];
 const facts=new Map([
  ['public.inventory_stock_transfers.inventory_stock_transfers_source_warehouse_fk','inventory_warehouses'],
  ['public.inventory_stock_transfers.inventory_stock_transfers_destination_warehouse_fk','inventory_warehouses'],
  ['public.inventory_stock_movements.inventory_stock_movements_warehouse_tenant_fk','inventory_warehouses'],
  ['public.inventory_stock_transfers.inventory_stock_transfers_item_fk','inventory_items'],
  ['public.inventory_stock_movements.inventory_stock_movements_item_tenant_fk','inventory_items'],
 ].map(([id,parent])=>[id,['public.'+parent,'a','r',false,false,true,'e'.repeat(64)]]));
 const r=bindObservedWarehouseForeignKeys(observed,facts);
 assert.deepEqual(r.boundaries.map(b=>[b.edge,b.scopedCatalogCandidates.length]),observed.map(e=>[e,2]));
 assert.equal(r.attributesSpecificTrigger,false);
 assert.equal(r.globalOrderApproved,false);
 assert.throws(()=>bindObservedWarehouseForeignKeys(['fk','fk','item_fk'],facts),/Incomplete warehouse/);
 const destination='public.inventory_stock_transfers.inventory_stock_transfers_destination_warehouse_fk';
 const wrong=new Map(facts);wrong.delete(destination);
 assert.throws(()=>bindObservedWarehouseForeignKeys(observed,wrong),/destination_warehouse_fk/);
 const changed=new Map(facts);changed.set(destination,['public.inventory_warehouses','a','c',false,false,true,'e'.repeat(64)]);
 assert.throws(()=>bindObservedWarehouseForeignKeys(observed,changed),/catalog mismatch/);
});

test("links observed payroll waits only to the installed payout overload",()=>{
 const sig="powerhub_pay_payroll(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_payroll_run_id bigint, p_account_id bigint)";
 const observed={payrollRunBeforeAllocationAndCash:true};
 const known=new Map([[sig,"a".repeat(64)],[sig.replace("p_account_id bigint","p_account_id integer"),"b".repeat(64)]]);
 const result=bindObservedPayrollPayout(observed,known);
 assert.deepEqual(result.installedRoutine,{identity:sig,fingerprint:"a".repeat(64)});
 assert.equal(result.globalOrderApproved,false);
 assert.throws(()=>bindObservedPayrollPayout({},known),/Missing payroll/);
 assert.throws(()=>bindObservedPayrollPayout(observed,new Map([...known].slice(1))),/fingerprint missing/);
 assert.throws(()=>bindObservedPayrollPayout(observed,new Map([[sig,"bad"]])),/fingerprint missing/);
});

test('same transfer holds all three parents at Delta against the installed catalog',()=>{
 const observed={source:'held',destination:'held',item:'held'};
 const relations=['public.inventory_warehouses','public.inventory_warehouses','public.inventory_items'];
 const boundary={globalOrderApproved:false,boundaries:['fk','destination_fk','item_fk'].map((edge,i)=>({
   edge,scopedCatalogCandidates:[1,2].map(n=>({identity:'candidate'+n,parent:relations[i],fingerprint:hash('a')}))}))};
 const adjacent=new Map(relations.map(r=>[r,[]]));
 const result=bindStockParentUnionAtDelta(observed,boundary,adjacent);
 assert.deepEqual(result.parents.map(x=>[x.rowRole,x.relation]),Object.keys(observed).map((k,i)=>[k,relations[i]]));
 assert.equal(result.globalOrderApproved,false);
 assert.equal(result.attributesSpecificTrigger,false);
 assert.throws(()=>bindStockParentUnionAtDelta({...observed,item:'free'},boundary,adjacent),/Incomplete/);
 assert.throws(()=>bindStockParentUnionAtDelta(observed,boundary,new Map(adjacent).set(relations[2],null)),/mismatch/);
 const changed=structuredClone(boundary);
 changed.boundaries[1].scopedCatalogCandidates[0].parent=relations[2];
 assert.throws(()=>bindStockParentUnionAtDelta(observed,changed,adjacent),/mismatch/);
});


test("binds the five validated deposit-correction dependencies to three exact child tables",()=>{
 const ids=[
  "financial_deposit_application_corrections_cba.financial_deposit_application_original_gl_id_tenant_id_sit_fkey",
  "financial_deposit_receipt_corrections_cba.financial_deposit_receipt_cor_original_gl_id_tenant_id_sit_fkey",
  "financial_deposit_receipt_corrections_cba.financial_deposit_receipt_cor_refund_gl_id_tenant_id_site__fkey",
  "financial_deposit_refund_recoveries_cba.financial_deposit_refund_reco_original_gl_id_tenant_id_sit_fkey",
  "financial_deposit_refund_recoveries_cba.financial_deposit_refund_reco_recovery_gl_id_tenant_id_sit_fkey",
 ].map(id=>"public."+id);
 const row=["public.financial_gl_entries","a","a",false,false,true,"b".repeat(64)];
 const digests=[
  "0993456679df51fb52d273d7f2aadcda5f39d7e5f319b4d6269af55881244e5b",
  "45f313c0d1a87903ac9dbabce0d3a0fec85718a8b6a9f806c141fd453d9dcb47",
  "25dff7c6caced25550b22041b748d664cc768aaca41f3f76b96924cf881dd4c0",
  "2f6d37d155cfc0de54bbbe70a63d7aa446070c5b17609ee25e49927f9c811ba5",
  "2980d0bd4e45b6e8a5a45c18a81c92f50f293cf9dfe854fcb1838f13b2f4a1a1",
 ];
 const m=new Map(ids.map((id,i)=>[id,[...row.slice(0,6),digests[i]]]));

 const out=bindDepositGlDependencies(m);
 assert.equal(out.childRelations.length,3);
 assert.equal(out.constraints.length,5);
 assert.equal(out.releaseAuthorized,false);
 assert.equal(out.hostedCompatibilityApproved,false);
 assert.throws(()=>bindDepositGlDependencies(new Map([...m].slice(1))),/Missing or changed/);
 const original=m.get(ids[0]);
 for(const value of [["public.account_transactions",...original.slice(1)],[original[0],"c",...original.slice(2)],
   [...original.slice(0,5),false,original[6]], [...original.slice(0,6),"f".repeat(64)]])
   assert.throws(()=>bindDepositGlDependencies(new Map(m).set(ids[0],value)),/Missing or changed/);
 assert.throws(()=>bindDepositGlDependencies(new Map(m).set(ids[0]+".unexpected",row)),/Unexpected/);
});
