import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {test} from 'node:test';
const report=JSON.parse(readFileSync('docs/security/pr359-cb-a-operational-rpc-lock-boundaries-20261128.json','utf8'));
const pinnedFingerprints={
  "public.powerhub_inventory_post_stocktake(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_stocktake_id bigint)": "d28af33875312d97199abd2cbe30e3c09aba6222f4aef4db1d13b47084fb9f58",
  "public.powerhub_inventory_receive_purchase(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_purchase_id bigint, p_receipt_date date, p_operation_key text, p_notes text, p_lines jsonb)": "b6e29d458d800ad8720382897a37b553e501dcf6c93d1c226075453c23c13095",
  "public.powerhub_inventory_record_fuel_fill(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_generator_id bigint, p_fuel_item_id bigint, p_source_warehouse_id bigint, p_destination_warehouse_id bigint, p_litres numeric, p_occurred_at timestamp with time zone, p_level_before_liters numeric, p_level_after_liters numeric, p_operating_hours numeric, p_reference_no text, p_notes text, p_operation_key text)": "7c7a4e45ffe66ee720c7a69ef2c16cc86d18175738f6cd72083d4cb208cfb36f",
  "public.powerhub_inventory_record_fuel_reading(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_generator_id bigint, p_reading_type text, p_tank_warehouse_id bigint, p_reading_value numeric, p_recorded_at timestamp with time zone, p_reference_no text, p_notes text, p_corrects_reading_id bigint, p_correction_reason text, p_operation_key text)": "3cf3f63c4a01040a1018c56743f41097886d625240a79b7a2e5774a7f1f267bf",
  "public.powerhub_inventory_record_stock_movement(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_warehouse_id bigint, p_item_id bigint, p_movement_type text, p_quantity numeric, p_unit_cost numeric, p_generator_id bigint, p_reference_no text, p_notes text, p_operation_key text)": "64b2ccc94784774750d24324cec537093c4a306b31667f1fdd4314c2c8e68c06",
  "public.powerhub_inventory_return_to_supplier(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_purchase_id bigint, p_return_date date, p_operation_key text, p_reason text, p_notes text, p_lines jsonb, p_refund_amount numeric, p_refund_company_account_id bigint)": "17479ddd21725fdc60a0ef52c5167b4fc58f889e3fddd9f66c441aa4644db528",
  "public.powerhub_inventory_transfer_stock(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_item_id bigint, p_source_warehouse_id bigint, p_destination_warehouse_id bigint, p_quantity numeric, p_operation_key text, p_reference_no text, p_notes text)": "7d7d4f5d18dec55e049575494df8fdb746a5044147b706b9dd841bf9462e2f7e",
  "public.powerhub_maintenance_add_part(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_work_order_id bigint, p_item_id bigint, p_warehouse_id bigint, p_quantity numeric, p_notes text, p_operation_key text)": "6cca2248e141361ad066000ceef8756d4dfd8f745cfb41401baf44b846ec1cbb"
};
const expected=["powerhub_inventory_post_stocktake","powerhub_inventory_receive_purchase","powerhub_inventory_record_fuel_fill","powerhub_inventory_record_fuel_reading","powerhub_inventory_record_stock_movement","powerhub_inventory_return_to_supplier","powerhub_inventory_transfer_stock","powerhub_maintenance_add_part"];
function validate(r){
 assert.equal(r.format,'PR359_CB_A_OPERATIONAL_RPC_LOCK_BOUNDARIES_V1');
 assert.equal(r.project_ref,'iyuryuhaylhisjfcrwkz');assert.equal(r.read_only,true);
 for(const k of ['full_caller_closure_approved','global_lock_order_approved','ownership_approved'])assert.equal(r[k],false);
 assert.deepEqual(r.destructive_allowlist,[]);
 assert.deepEqual(r.functions.map(f=>f.identity.split('(')[0].split('.')[1]).sort(),expected);
 for(const f of r.functions){
  assert.equal(f.owner,'postgres');
  assert.equal(f.anon_execute,false);assert.equal(f.authenticated_execute,false);assert.equal(f.service_execute,true);
  assert.equal(f.definition_sha256,pinnedFingerprints[f.identity]);
  assert.match(f.definition_sha256,/^[a-f0-9]{64}$/);
  assert.ok(f.lock_and_write_lines.some(l=>/pg_advisory_xact_lock/i.test(l)));
 }
 const get=n=>r.functions.find(f=>f.identity.startsWith('public.'+n+'(')).lock_and_write_lines.join('\n').toLowerCase();
 const fill=get('powerhub_inventory_record_fuel_fill');
 assert.ok(fill.indexOf('insert into public.inventory_stock_movements')>=0);
 assert.ok(fill.indexOf('insert into public.generator_fuel_events')>fill.indexOf('insert into public.inventory_stock_movements'));
 assert.ok(fill.indexOf('perform * from public.powerhub_inventory_record_fuel_reading')>fill.indexOf('insert into public.generator_fuel_events'));
 assert.match(get('powerhub_inventory_return_to_supplier'),/pg_advisory_xact_lock\(p_refund_company_account_id\)/);
 assert.match(get('powerhub_inventory_post_stocktake'),/order by l\.item_id for update/);
}
test('accounts for eight operational RPC catalog fingerprints and selected lock boundaries without approval',()=>validate(report));
test('rejects malformed fingerprints, public execute and false approval',()=>{
 for(const mutate of [r=>{r.functions[0].definition_sha256='0'.repeat(64);},r=>{r.functions[0].authenticated_execute=true;},r=>{r.global_lock_order_approved=true;},r=>{r.functions.pop();}]){
  const copy=structuredClone(report);mutate(copy);assert.throws(()=>validate(copy));
 }
});

import {createHash} from 'node:crypto';
const fullDefinitions=JSON.parse(readFileSync('docs/security/pr359-cb-a-operational-rpc-full-definitions-20261128.json','utf8'));
function validateFullDefinitions(r){
 assert.equal(r.format,'PR359_CB_A_OPERATIONAL_RPC_FULL_DEFINITIONS_V1');
 assert.equal(r.project_ref,report.project_ref);
 assert.equal(r.read_only,true);
 assert.equal(r.source_review_blob,'2111cd55923db215023a03b9b00a2f75dc6f0ec7');
 for(const key of ['full_caller_closure_approved','global_lock_order_approved','ownership_approved'])assert.equal(r[key],false);
 assert.deepEqual(r.destructive_allowlist,[]);
 assert.deepEqual(r.functions.map(f=>f.identity).sort(),Object.keys(pinnedFingerprints).sort());
 for(const f of r.functions){
  const original=report.functions.find(x=>x.identity===f.identity);
  assert.equal(f.name,f.identity.split('(')[0].split('.')[1]);
  assert.ok(f.definition.startsWith('CREATE OR REPLACE FUNCTION public.'+f.name+'('));
  assert.equal(createHash('sha256').update(f.definition,'utf8').digest('hex'),pinnedFingerprints[f.identity]);
  for(const key of ['owner','security_definer','config','anon_execute','authenticated_execute','service_execute','definition_sha256'])assert.deepEqual(f[key],original[key]);
 }
}
test('complete operational RPC definitions match independent pinned digests and original catalog metadata',()=>validateFullDefinitions(fullDefinitions));
test('rejects changed SQL even with recomputed digest, changed ACL, missing identity or false approval',()=>{
 for(const mutate of [r=>{const f=r.functions[0];f.definition+='-- altered\\n';f.definition_sha256=createHash('sha256').update(f.definition).digest('hex');},r=>{r.functions[0].service_execute=false;},r=>{r.functions.pop();},r=>{r.ownership_approved=true;}]){
  const copy=structuredClone(fullDefinitions);mutate(copy);assert.throws(()=>validateFullDefinitions(copy));
 }
});
test('SQL key contracts for retry-enabled operations remain at 150 while other writers retain their distinct limits',()=>{
 const get=name=>fullDefinitions.functions.find(f=>f.name===name).definition;
 for(const name of ['powerhub_inventory_record_fuel_fill','powerhub_maintenance_add_part'])assert.match(get(name),/length\((?:btrim|trim)\(p_operation_key\)\) not between 1 and 150/i);
 for(const name of ['powerhub_inventory_receive_purchase','powerhub_inventory_record_stock_movement','powerhub_inventory_record_fuel_reading'])assert.match(get(name),/length\((?:btrim|trim)\(p_operation_key\)\) not between 1 and 180/i);
 assert.match(get('powerhub_inventory_transfer_stock'),/length\(trim\(p_operation_key\)\) not between 1 and 170/i);
 assert.match(get('powerhub_inventory_return_to_supplier'),/length\(v_operation_key\)>120/i);
});

const frontier=JSON.parse(readFileSync('docs/security/pr359-cb-a-operational-dependency-frontier-20261129.json','utf8'));
function validateFrontier(f){
 assert.equal(f.format,'PR359_CB_A_OPERATIONAL_DEPENDENCY_FRONTIER_V1');
 assert.equal(f.project_ref,fullDefinitions.project_ref);
 assert.equal(f.read_only,true);
 assert.equal(f.source_definition_blob,'5818d8cae0f2bf5ba244e1f79285e745dde32334');
 for(const key of ['full_caller_closure_approved','global_lock_order_approved','ownership_approved'])assert.equal(f[key],false);
 assert.deepEqual(f.destructive_allowlist,[]);
 assert.deepEqual([...f.roots].sort(),fullDefinitions.functions.map(x=>x.name).sort());
 const expectedTokens=fullDefinitions.functions.flatMap(x=>[...new Set([...x.definition.split('$function$')[1].matchAll(/\bpublic\.([a-z_][a-z_0-9]*)\b/gi)].map(m=>m[1].toLowerCase()))].map(name=>x.name+':'+name)).sort();
 assert.equal(expectedTokens.length,62);
 assert.deepEqual(f.tokens.map(x=>x.root+':'+x.name).sort(),expectedTokens);
 const relations=new Map(f.relations.map(x=>[x.name,x]));
 const routines=new Map(f.routines.map(x=>[x.name,x]));
 assert.equal(f.relations.length,28);assert.equal(relations.size,28);
 assert.equal(f.routines.length,3);assert.equal(routines.size,3);
 assert.deepEqual([...new Set(f.tokens.map(t=>t.name))].sort(),[...relations.keys(),...routines.keys()].sort());
 assert.equal(f.relations.filter(x=>x.kind==='S').length,2);
 for(const rel of f.relations){assert.equal(rel.owner,'postgres');assert.equal(rel.persistence,'p');if(rel.kind==='r')assert.equal(rel.rls,true);else assert.equal(rel.kind,'S');}
 for(const routine of f.routines){
  const original=fullDefinitions.functions.find(x=>x.name===routine.name);
  const digest=original?.definition_sha256??'431a6849d0f6f459f9464fbc7ed977ab97f4caf2b3e912a2f5889e7924329b4a';
  if(!original)assert.equal(routine.name,'powerhub_inventory_stocktake_snapshot_is_current');
  assert.equal(createHash('sha256').update(routine.definition,'utf8').digest('hex'),digest);
  assert.equal(routine.definition_sha256,digest);
  assert.equal(routine.anon_execute,false);assert.equal(routine.authenticated_execute,false);assert.equal(routine.service_execute,true);
 }
 assert.equal(f.external_triggers.length,67);
 const bindingKeys=f.external_triggers.map(x=>x.relation+':'+x.name);
 assert.equal(new Set(bindingKeys).size,67);
 for(const binding of f.external_triggers){assert.equal(relations.get(binding.relation)?.kind,'r');assert.match(binding.function_identity,/^[a-z_][a-z_0-9]*\.[a-z_][a-z_0-9]*\(/i);assert.ok(['O','D','R','A'].includes(binding.enabled));}
 assert.equal(f.internal_trigger_groups.reduce((n,g)=>n+g.count,0),896);
 const groupKeys=f.internal_trigger_groups.map(x=>JSON.stringify([x.relation,x.function_identity,x.enabled,x.constraint_type]));
 assert.equal(new Set(groupKeys).size,groupKeys.length);
 for(const g of f.internal_trigger_groups){assert.equal(relations.get(g.relation)?.kind,'r');assert.ok(Number.isSafeInteger(g.count)&&g.count>0);assert.ok(['O','D','R','A'].includes(g.enabled));}
 const expectedDeps=f.roots.flatMap(root=>['language plpgsql','schema public'].map(referenced=>JSON.stringify([root,'n',referenced]))).sort();
 assert.deepEqual(f.catalog_dependencies.map(x=>JSON.stringify([x.root,x.type,x.referenced])).sort(),expectedDeps);
}
test('operational frontier reconciles source tokens, catalog identities and direct trigger inventory without closure approval',()=>validateFrontier(frontier));
test('operational frontier rejects omitted token, changed helper SQL, duplicate trigger, missing internal count and false approval',()=>{
 for(const mutate of [f=>f.tokens.pop(),f=>{const x=f.routines.find(x=>x.name==='powerhub_inventory_stocktake_snapshot_is_current');x.definition+='-- changed';x.definition_sha256=createHash('sha256').update(x.definition).digest('hex');},f=>{f.external_triggers[0]=f.external_triggers[1];},f=>{f.internal_trigger_groups[0].count++;},f=>{f.full_caller_closure_approved=true;}]){
  const copy=structuredClone(frontier);mutate(copy);assert.throws(()=>validateFrontier(copy));
 }
});

const fkFrontier=JSON.parse(readFileSync('docs/security/pr359-cb-a-operational-fk-frontier-20261129.json','utf8'));
function validateFkFrontier(f){
 assert.equal(f.format,'PR359_CB_A_OPERATIONAL_FK_FRONTIER_V1');
 assert.equal(f.project_ref,frontier.project_ref);assert.equal(f.read_only,true);
 assert.equal(f.source_frontier_blob,'dd5f4f5f6298d98a70fb1f468ad2028f1ebda6aa');
 for(const k of ['full_caller_closure_approved','global_lock_order_approved','ownership_approved'])assert.equal(f[k],false);
 assert.deepEqual(f.destructive_allowlist,[]);
 assert.deepEqual([...f.roots].sort(),frontier.relations.filter(r=>r.kind==='r').map(r=>'public.'+r.name).sort());
 const roots=new Set(f.roots), keys=new Set(), counts={a:0,c:0,n:0,r:0};
 assert.equal(f.edges.length,351);
 for(const e of f.edges){
  assert.ok(roots.has(e.source)||roots.has(e.target));
  const key=JSON.stringify([e.source,e.name,e.target]);assert.ok(!keys.has(key));keys.add(key);
  assert.ok(e.source_columns.length>0);assert.equal(e.source_columns.length,e.target_columns.length);
  assert.ok(e.source_columns.every(x=>typeof x==='string'&&x.length>0));assert.ok(e.target_columns.every(x=>typeof x==='string'&&x.length>0));
  assert.match(e.definition,/^FOREIGN KEY \(/);assert.equal(e.validated,true);assert.equal(e.deferrable,false);assert.equal(e.deferred,false);
  assert.equal(e.on_update,'a');assert.ok(Object.hasOwn(counts,e.on_delete));counts[e.on_delete]++;
  assert.ok(Number.isSafeInteger(e.internal_root_triggers)&&e.internal_root_triggers>0);
 }
 assert.deepEqual(counts,{a:49,c:61,n:113,r:128});
 assert.equal(new Set(f.edges.map(e=>e.source)).size,141);
 assert.equal(new Set(f.edges.map(e=>e.target)).size,24);
 assert.equal(f.edges.reduce((n,e)=>n+e.internal_root_triggers,0),frontier.internal_trigger_groups.filter(g=>g.constraint_type==='f').reduce((n,g)=>n+g.count,0));
 assert.equal(f.edges.reduce((n,e)=>n+e.internal_root_triggers,0),896);
 const cross=f.edges.filter(e=>!e.source.startsWith('public.')||!e.target.startsWith('public.'));
 assert.equal(cross.length,7);
 assert.equal(cross.filter(e=>e.source.startsWith('private.')&&e.target==='public.users').length,6);
 assert.equal(cross.filter(e=>e.source==='public.users'&&e.target==='auth.users'&&e.name==='users_auth_user_id_fkey').length,1);
}
test('incident operational FK constraints reconcile to the prior internal trigger inventory and managed auth boundary',()=>validateFkFrontier(fkFrontier));
test('rejects missing FK, duplicate edge, altered trigger count, lost auth boundary and unauthorized approval',()=>{
 for(const mutate of [f=>f.edges.pop(),f=>{f.edges[0]=f.edges[1];},f=>{f.edges[0].internal_root_triggers++;},f=>{f.edges.find(e=>e.target==='auth.users').target='public.users';},f=>{f.ownership_approved=true;}]){
  const copy=structuredClone(fkFrontier);mutate(copy);assert.throws(()=>validateFkFrontier(copy));
 }
});

const triggerDefinitions=JSON.parse(readFileSync('docs/security/pr359-cb-a-operational-trigger-definitions-20261129.json','utf8'));
const priorTriggerSources=[{"path":"docs/security/pr359-cb-a-writer-trigger-function-review-20261128.json","blob":"ce9c0ebe84bf3caa8397be43f0bbe0fcc7feb617"},{"path":"docs/security/pr359-cb-a-writer-first-hop-review-20261128.json","blob":"65f00c46d616ec7deaf644efa5085a504f5512d3"},{"path":"docs/security/pr359-cb-a-writer-second-hop-review-20261128.json","blob":"d6cd4a620d6812cf0a0cd860147075a8bc04fae2"},{"path":"docs/security/pr359-cb-a-writer-reverse-caller-review-20261128.json","blob":"d4a294cc0181472586713abde63e049ac0f0d628"}];
const newTriggerPins={
  "public.powerhub_apply_account_transaction_audit_site()": "ea18cea450a55eeb0ab9d6ac689f92bc662dc6c65fb1fc64212da17e52d90df4",
  "public.powerhub_assert_account_transaction_site()": "c3f61bf327888cbff006de3b6d599200e7bb48a4c1d6b812cb8e2fee204a975f",
  "public.powerhub_capture_company_account_delta_sync_change()": "673837bb4f37021c3b1c7a03f0421db4580b2e67a87a4c31451d4d6dc39d04bc",
  "public.powerhub_capture_supplier_purchase_line_revision()": "b40b92910a78dcd89352cc57619971e6f7f772c49bef7a3759f6987bf61d34f0",
  "public.powerhub_financial_gl_fixture_cohort_freeze()": "cbc84d658660456f6d5cafaa01c1fb08efd5082e50bdc719493601d5a4a5a56a",
  "public.powerhub_guard_locked_financial_settlement()": "3cec9832f31b1efd08b1050dfb0a7b8417493a8e82d1a618a950344e22cd145f",
  "public.powerhub_inventory_validate_purchase_line_unit()": "83b002b1ea5414fd43184dd570f054f6ad6056d9c81b5fe29be32e60c6d2701a",
  "public.powerhub_reconcile_field_reader_after_user_change()": "f668a31a65becfa5f67ed9e85285d1867ec995c407e23eefb5415b9c6429878e",
  "public.powerhub_set_account_transaction_site_scope()": "33b733d53baf54b253da0f461fa002619520bf4dc37cfde703ac9de40a984979",
  "public.powerhub_sync_invoice_due_interval()": "72832c69246d73053b0a554f7194dd4688277a175593ffeaf225e1e7621eaf59"
};

function validateTriggerDefinitions(f){
 assert.equal(f.format,'PR359_CB_A_OPERATIONAL_TRIGGER_DEFINITIONS_V1');
 assert.equal(f.project_ref,frontier.project_ref);assert.equal(f.read_only,true);
 assert.equal(f.source_frontier_blob,'dd5f4f5f6298d98a70fb1f468ad2028f1ebda6aa');
 assert.deepEqual(f.prior_sources,priorTriggerSources);
 for(const k of ['full_caller_closure_approved','global_lock_order_approved','ownership_approved'])assert.equal(f[k],false);
 assert.deepEqual(f.destructive_allowlist,[]);
 const previous=new Map();
 for(const src of priorTriggerSources){
  const doc=JSON.parse(readFileSync(src.path,'utf8'));
  for(const x of doc.functions??doc.external_definitions)previous.set(x.identity,{sha256:x.sha256,path:src.path,blob:src.blob});
 }
 const expected=[...new Set(frontier.external_triggers.map(x=>x.function_identity))].sort();
 assert.equal(expected.length,47);
 assert.deepEqual(f.functions.map(x=>x.identity).sort(),expected);
 assert.equal(f.functions.filter(x=>x.prior_review!==null).length,37);
 assert.equal(f.functions.filter(x=>x.prior_review===null).length,10);
 for(const x of f.functions){
  const old=previous.get(x.identity);
  assert.deepEqual(x.prior_review,old??null);
  const digest=old?.sha256??newTriggerPins[x.identity];
  assert.equal(x.sha256,digest);
  assert.equal(createHash('sha256').update(x.definition,'utf8').digest('hex'),digest);
  assert.equal(x.owner,'postgres');assert.equal(x.anon_execute,false);assert.equal(x.authenticated_execute,false);
  assert.equal(typeof x.service_execute,'boolean');
 }
 assert.equal(f.functions.find(x=>x.identity==='public.powerhub_financial_gl_fixture_cohort_freeze()').service_execute,false);
}
test('operational trigger definitions cover all 47 identities with 37 prior matches and ten independently pinned additions',()=>validateTriggerDefinitions(triggerDefinitions));
test('rejects missing trigger definition, forged SQL digest, public execute or false approval',()=>{
 for(const mutate of [f=>f.functions.pop(),f=>{const x=f.functions.find(x=>x.prior_review===null);x.definition+='-- altered';x.sha256=createHash('sha256').update(x.definition).digest('hex');},f=>{f.functions[0].authenticated_execute=true;},f=>{f.global_lock_order_approved=true;}]){
  const copy=structuredClone(triggerDefinitions);mutate(copy);assert.throws(()=>validateTriggerDefinitions(copy));
 }
});

const triggerCalls=JSON.parse(readFileSync('docs/security/pr359-cb-a-operational-trigger-call-frontier-20261129.json','utf8'));
const triggerCallSources=[{"path":"docs/security/pr359-cb-a-operational-trigger-definitions-20261129.json","blob":"f09cc3cb523214ad64fb4d8926b73ca00a9a5916"},{"path":"docs/security/pr359-cb-a-writer-trigger-function-review-20261128.json","blob":"ce9c0ebe84bf3caa8397be43f0bbe0fcc7feb617"},{"path":"docs/security/pr359-cb-a-writer-first-hop-review-20261128.json","blob":"65f00c46d616ec7deaf644efa5085a504f5512d3"},{"path":"docs/security/pr359-cb-a-writer-second-hop-review-20261128.json","blob":"d6cd4a620d6812cf0a0cd860147075a8bc04fae2"},{"path":"docs/security/pr359-cb-a-writer-reverse-caller-review-20261128.json","blob":"d4a294cc0181472586713abde63e049ac0f0d628"},{"path":"docs/security/pr359-cb-a-operational-rpc-full-definitions-20261128.json","blob":"5818d8cae0f2bf5ba244e1f79285e745dde32334"},{"path":"docs/security/pr359-cb-a-operational-dependency-frontier-20261129.json","blob":"dd5f4f5f6298d98a70fb1f468ad2028f1ebda6aa"}];
const triggerCallPins={"powerhub_bump_supplier_ledger_revision_for_purchase":"9109b67f4b8df97e2f4b06d608bf0468b0c04946a29857635f2c4889b800d9ce","powerhub_publish_company_account_delta":"52180c7dd10f69e24663efaddb2c921ecb93ef9652681f4e22b10bc29e52a477","powerhub_reconcile_field_reader_selection":"4230f1d81d762509035bbde2ba13228d6230d790f3418ef4d8cb5990897ca812"};

function validateTriggerCalls(f){
 assert.equal(f.format,'PR359_CB_A_OPERATIONAL_TRIGGER_CALL_FRONTIER_V1');
 assert.equal(f.project_ref,frontier.project_ref);assert.equal(f.read_only,true);
 assert.deepEqual(f.source_blobs,triggerCallSources);
 for(const k of ['full_caller_closure_approved','global_lock_order_approved','ownership_approved'])assert.equal(f[k],false);
 assert.deepEqual(f.destructive_allowlist,[]);
 const prior=new Map();
 for(const src of triggerCallSources){const j=JSON.parse(readFileSync(src.path,'utf8'));for(const x of j.functions??j.external_definitions??j.routines??[])prior.set(x.identity,x);}
 assert.equal(prior.size,107);assert.equal(f.prior_unique_identities,prior.size);
 const names=new Set([...prior.keys()].map(x=>x.split('(')[0]));
 const expected=triggerDefinitions.functions.flatMap(x=>[...new Set([...x.definition.split('$function$')[1].matchAll(/\bpublic\.(powerhub_[a-z_0-9]+)\s*\(/gi)].map(m=>'public.'+m[1].toLowerCase()))].map(target=>x.identity+':'+target)).sort();
 assert.equal(expected.length,52);assert.deepEqual(f.edges.map(e=>e.caller+':'+e.target).sort(),expected);
 assert.deepEqual(f.previously_missing_names,[...new Set(f.edges.filter(e=>!names.has(e.target)).map(e=>e.target))].sort());
 assert.deepEqual(f.previously_missing_names,['public.powerhub_reconcile_field_reader_selection']);
 assert.deepEqual(f.functions.map(x=>x.name).sort(),Object.keys(triggerCallPins).sort());
 for(const x of f.functions){
  assert.equal(x.identity.split('(')[0],'public.'+x.name);
  assert.equal(x.sha256,triggerCallPins[x.name]);assert.equal(createHash('sha256').update(x.definition,'utf8').digest('hex'),x.sha256);
  assert.equal(x.owner,'postgres');assert.equal(x.security_definer,true);assert.equal(x.anon_execute,false);assert.equal(x.authenticated_execute,false);assert.equal(x.service_execute,true);
  if(prior.has(x.identity)){const old=prior.get(x.identity);assert.equal(x.sha256,old.sha256??old.definition_sha256);}
 }
 assert.equal(f.functions.filter(x=>!prior.has(x.identity)).length,1);
}
test('47 operational triggers reconcile 52 qualified name edges and three pinned callee definitions',()=>validateTriggerCalls(triggerCalls));
test('rejects lost call edges, false coverage, altered callee SQL or approval',()=>{
 for(const mutate of [f=>f.edges.pop(),f=>{f.previously_missing_names=[];},f=>{f.functions[0].definition+='-- forged';f.functions[0].sha256=createHash('sha256').update(f.functions[0].definition).digest('hex');},f=>{f.full_caller_closure_approved=true;}]){
  const copy=structuredClone(triggerCalls);mutate(copy);assert.throws(()=>validateTriggerCalls(copy));
 }
});

const triggerBindings=JSON.parse(readFileSync('docs/security/pr359-cb-a-operational-trigger-bindings-20261129.json','utf8'));
const triggerBindingPins={
  "account_transactions:account_transactions_resolve_site_before_write": "37c1600e4d185a7207416e720776aa994c9a4025e3324dba0a7f717b75a3460d",
  "account_transactions:account_transactions_site_required_deferred": "598cf838fa8b37ad7c120ffe24d325510d43f7c483ebb7f4b72c68565e4496e1",
  "account_transactions:powerhub_delta_sync_account_transactions": "ccb1bb8b42ed5002c7a60d486a5ea1503f3f2853cb49133175708462ebebdaca",
  "account_transactions:powerhub_financial_gl_fixture_freeze_truncate": "716445b57dcf73d423a74cba2af2c1459b85614fe3e4de25272a6dc8f663fb73",
  "account_transactions:powerhub_financial_gl_fixture_freeze_write": "ff5521cae5bd59f307607f69ee5e9c013c818c1fe05ad40237c2b14aa68dfbc2",
  "account_transactions:zz_powerhub_financial_settlement_source_write_guard": "878b4d5638471894a089456299b5ef1bcaa73816d4e126e8e1935bba0c8f1ba0",
  "audit_logs:audit_logs_scope_account_transactions": "848b8218af0cd24e798cbcee1b7c5a7cfcf889e86a81b8456b8a3087a7f7ed48",
  "company_account_sites:powerhub_delta_sync_company_account_sites": "eaccc1fadeeb3dc56208fda7c1e0f0bd972b02b5f891f050b1d9c0dd6dc7cd4e",
  "company_account_sites:zz_powerhub_financial_settlement_source_write_guard": "9af0869fc6b8d015b9ac045e9dd47a349684883a8fdb63040d1d9d043270fcb1",
  "company_accounts:company_accounts_set_updated_at": "e6d4aa7e58047d26616dbeeb5ff9e5d344713fcb13f607522530e9e0d6bdab8c",
  "company_accounts:powerhub_delta_sync_company_accounts": "210e19694b53041ac50193ab69b9813c5ac79a148b241cff0abc7dcc4d6e99f6",
  "company_accounts:powerhub_delta_sync_company_accounts_delete": "9bc97880b2e3516a47997e8cd2f9445a480d06650de46bd63b77e64cfc7fdcc1",
  "company_accounts:zz_powerhub_financial_settlement_source_write_guard": "1fa9062b8c80bfa00d0cf1f8af422c71640eba9c13a961b8d6589975062e5d5a",
  "financial_settlements:financial_settlements_set_updated_at": "9f3bc4d03339b2ccbf9d3abb21fb14551e0e88849e9367cbe80f4e07fefc345b",
  "financial_settlements:trg_powerhub_guard_locked_financial_settlement": "658c3b89aeddaef060bb3ad5e8860135645279b78ace81e6528d04821af6bf5f",
  "generator_fuel_events:generator_fuel_events_evaluate_alerts_after_insert": "fe270c16e252bde7869474a4948bd4b8cefe97d1d4e047678480a498573d4753",
  "generator_fuel_events:powerhub_delta_fuel_events_operational": "ed674fe9cd3b7fde25617217863894528f9012a2e890b897ee7573300affbefb",
  "generator_fuel_readings:generator_fuel_readings_evaluate_alerts_after_insert": "d4a8832acc731bafaab4a4730eb95e3b26e5d0bfa856b128da2efa8b88a3fad8",
  "generator_fuel_readings:powerhub_delta_operational_readings": "b6dfcf71515f40ce624661e3b3ef2072789d40df4003b9a0e3f745d0dcc25277",
  "generator_maintenance_work_order_parts:powerhub_delta_maintenance_work_order_parts_operational": "005637a5f2e14abffb521e2f3b864178c5436dc61dc63f89dfd80b74ffbc9920",
  "generator_maintenance_work_orders:powerhub_delta_maintenance_work_orders_operational": "81687ea31ac6a54fce930b1b0457f85ab406c9d39fdc9800140efa6f605149ca",
  "generators:generators_set_updated_at": "ffae8870fd50c939376a0a7b946edef164bcd751072da0787644bee45487c8ae",
  "generators:powerhub_delta_fuel_maintenance_generator_name": "742202e668f3a2b36bf639825255bdd5c4b533d6036297574f4d3acdfc28db57",
  "generators:powerhub_delta_operational_generator_related_rows": "80737719c8c3343df812eb050e6de86e9e5af271708c54e0a5100352864a477e",
  "generators:powerhub_delta_sync_changes": "ff4de4b9f81cd8036d871048466ae99fcf898c587e82d3f47c23aa3b3b252714",
  "inventory_items:d5_inventory_item_accrual_classification_guard": "8b0319cf11d57f9fa0840677b4670ff9baa801a2645adccaebcd63447be92d68",
  "inventory_items:inventory_items_guard_base_unit_change_trg": "c6e6f70691dcba8971c9e693b7dc5c580acb16c1c701518e115b2a0f9c772376",
  "inventory_items:powerhub_delta_fuel_event_item_name": "1fb9654640d93c301a4964a8321bb456d16bb0b5880a2121299b6c25760be2b1",
  "inventory_items:powerhub_delta_sync_inventory_items": "6af031f90e616e1799f015e8ad106dd09708fb0355f0a6f84e3a87502aa3612d",
  "inventory_items:powerhub_inventory_item_accounting_defaults": "c84b0ab392ea92c18e968301281a83cf13fb116ce206e40cb9ea522e681bfcf4",
  "inventory_items:powerhub_inventory_item_accounting_lock_guard": "ab9d7d8ed7f708e8dc151d791af5ddae4a0d37c25c51d0df6e388e5216b5c4cb",
  "inventory_stock_movements:d4_accrual_inventory_movements_guard": "7a194769cc851d42fcb2d760208a92c71a7552f94ac5b7f636f7f78d0f7109a0",
  "inventory_stock_movements:inventory_stock_movement_append_only": "416ade5617652242d31b0d2b643ab092bb6016570249e018f1a27569c19740f8",
  "inventory_stock_movements:inventory_stock_movement_default_cost": "fa2d954305c570a735e1854a77f2592c7a22994972e1d41f5a76db75938f4e9d",
  "inventory_stock_movements:inventory_stock_movements_location_item_guard": "81a6c4e679f22069f4e63d7d6aaf7927cab3981d41005611b5fc2e5e6b42ec6b",
  "inventory_stock_movements:powerhub_delta_sync_inventory_stock_movements": "84dd4987d02d2d568291c6260934195f6f529d07a8291ab49425a397ff67a624",
  "inventory_stock_movements:zz_powerhub_financial_settlement_source_write_guard": "09ccd70921573232a3818789418a9f4c42cd556e5f1e258480c7049d329cc0e1",
  "inventory_stocktake_lines:powerhub_delta_sync_inventory_stocktake_lines": "a5d6f5acbd57375e4e0aa3b1141bedbbf65cce86fefe0d6af106e29cf1a17924",
  "inventory_stocktakes:powerhub_delta_sync_inventory_stocktakes": "8965383d9b6b8d986a4f508bbed697e159fbc002fca6e02caf84015d2c292762",
  "inventory_warehouses:powerhub_delta_fuel_event_warehouse_name": "5b17afd41b7cdccf324e3e5dd8f75c9902b4fbbafd0436bbac9c2ad4587627f0",
  "inventory_warehouses:powerhub_delta_maintenance_part_warehouse_name": "7eaf20a88dcbc528f4629e70e277e5ee4dca488601c68747b123ac11d8b0ab70",
  "inventory_warehouses:powerhub_delta_operational_fuel_readings_after_warehouse_update": "0e17928ef68677f7ddb3fb47454ed9aae60782d8beddc96c576cc7a05698c153",
  "inventory_warehouses:powerhub_delta_sync_inventory_warehouses": "6d821c034ae30d5d3eb66476b6c918eb91cbc109463e408013efe1803deadf9d",
  "inventory_warehouses:powerhub_delta_sync_purchase_children_from_warehouse": "fa46644ab6c2ae72f0ce1520b00788d7858f1db0efd5c31fb6edc0e47acc4848",
  "inventory_warehouses:powerhub_delta_sync_stocktakes_from_warehouse": "8a0b5e96318a721233e94eaef567208088aca204fc09d6823e15431a9fa70289",
  "inventory_warehouses:powerhub_delta_sync_supplier_purchase_headers_from_warehouse": "4e61753bee1d9187b3d98f410cdf861c1d3ea44b30b70efc0c7a077304af7f3c",
  "sites:powerhub_delta_sync_changes": "e93669a9cb72bf1e51cbc4e936cebf351d57d2f4d332cd6378484d3b76b929c8",
  "sites:powerhub_sync_invoice_due_interval_trigger": "f246cd23d4f1ed371c5539912cf7e24ec40a9450633eabdb318e649a56893a29",
  "sites:sites_set_updated_at": "1973a8a08df83c0174c4cdc883454c9cf202e4060d95238f0f0f30730d829e12",
  "supplier_ledger_entries:powerhub_supplier_ledger_revision_entries": "c19288b498459f2f250ef419bb8decdac6df28a756f6ab67c143683cbf0ead97",
  "supplier_purchase_lines:powerhub_delta_sync_supplier_purchase_lines": "a33962e78e7926a004fa7e5e00ddca56972cc432c3ead362fdc7b0d20ffaeca7",
  "supplier_purchase_lines:powerhub_supplier_ledger_revision_purchase_lines": "040a78a651ae66824d1b7f92b8801e554ede9a392f3d6ed8ab4fdc9bfbac759a",
  "supplier_purchase_lines:supplier_purchase_lines_validate_item_unit_trg": "7f0a54d29c8b1aa0f7e153fd374ad6bc6120384495b0add5a02efb44b767c8a9",
  "supplier_purchase_receipt_lines:powerhub_delta_sync_purchase_receipt_lines": "347b24c5e099ed3e19155df1cc136d3a9ca66cc2c92b6ab393dea6a09c50e19a",
  "supplier_purchase_receipts:powerhub_delta_sync_purchase_receipt_headers": "410bda9517e7ac9a3b8dbade9a53de6b3b6cd99ddc7840542d55f494327c4783",
  "supplier_purchase_return_lines:powerhub_delta_sync_supplier_return_lines": "c1c331241b9fae2085bb4d523e11d4e8cf1b69266a74f7bf6bf4beace3d8245a",
  "supplier_purchase_return_lines:powerhub_supplier_ledger_revision_return_lines": "2cfe4b38b8d0907b1eff4ba165f01f0b7dd0d5513eff46a535a7b605626cdcf8",
  "supplier_purchase_returns:powerhub_delta_sync_supplier_return_headers": "63e5cb973222fbe0757025b29a70ac763ddcbff6b2a85858f908700dc9f9a4a4",
  "supplier_purchase_returns:powerhub_supplier_ledger_revision_returns": "b3fbeadcbc45defaeb1781df66f2ddfbda77c4a4f66ff1a497d7fde33558e583",
  "supplier_purchase_returns:zz_powerhub_financial_settlement_source_write_guard": "47b68bccda3b7bbccd8d3fb6e71772b38ef774036d4778cd7576894e78577501",
  "supplier_purchases:d4_accrual_supplier_purchases_guard": "b1d0b743489da1b57e5f43f84457c2d8072f6c1d274e77775f892a56d172ecac",
  "supplier_purchases:powerhub_delta_sync_purchase_children": "ae7c494ccfa0cbf4186e1707aef636fa2507f953f18f7e6d45af79754b09e446",
  "supplier_purchases:powerhub_delta_sync_supplier_purchases": "44647ccfdd5443952f1d51844dd428a97105a0fa8e3093a2f0dc66a17da6bd5a",
  "supplier_purchases:powerhub_supplier_ledger_revision_purchases": "950566509e87fb743b7acf7b6ba76f2001a3415ea47300f4afef5242d0abbb6e",
  "supplier_purchases:zz_powerhub_financial_settlement_source_write_guard": "286b385cfc3c6c4daac41ad322894ff3093520eeba571ddd43ff22f0211ac8ad",
  "users:powerhub_reconcile_field_reader_after_user_change": "60431e973077ddf467ab804d39ba29fb88fd9424906c5bfd7717a4892d3ffae8",
  "users:users_set_updated_at": "f3252ecd2c6a36b40d414bba69176450d30827112088c0c9bffb9557a396c221"
};

function validateTriggerBindings(f){
 assert.equal(f.format,'PR359_CB_A_OPERATIONAL_TRIGGER_BINDINGS_V1');
 assert.equal(f.project_ref,frontier.project_ref);assert.equal(f.read_only,true);
 assert.equal(f.source_frontier_blob,'dd5f4f5f6298d98a70fb1f468ad2028f1ebda6aa');
 for(const k of ['full_caller_closure_approved','global_lock_order_approved','ownership_approved'])assert.equal(f[k],false);
 assert.deepEqual(f.destructive_allowlist,[]);
 const key=x=>x.relation+':'+x.name;
 assert.deepEqual(f.bindings.map(key).sort(),Object.keys(triggerBindingPins).sort());
 assert.equal(f.bindings.length,67);
 for(const x of f.bindings){
  const old=frontier.external_triggers.find(y=>key(y)===key(x));assert.ok(old);
  assert.equal(x.function_identity,old.function_identity);assert.equal(x.enabled,old.enabled);
  assert.equal(x.sha256,triggerBindingPins[key(x)]);assert.equal(createHash('sha256').update(x.definition,'utf8').digest('hex'),x.sha256);
  assert.equal(x.enabled,'O');assert.ok(Number.isInteger(x.type_mask)&&x.type_mask>0);
  assert.equal(Boolean(x.type_mask&1),/FOR EACH ROW/i.test(x.definition));
  assert.equal(Boolean(x.type_mask&2),/\bBEFORE\b/i.test(x.definition.split(' ON ')[0]));
  assert.equal(Boolean(x.type_mask&4),/\bINSERT\b/i.test(x.definition.split(' ON ')[0]));
  assert.equal(Boolean(x.type_mask&8),/\bDELETE\b/i.test(x.definition.split(' ON ')[0]));
  assert.equal(Boolean(x.type_mask&16),/\bUPDATE\b/i.test(x.definition.split(' ON ')[0]));
  assert.equal(Boolean(x.type_mask&32),/\bTRUNCATE\b/i.test(x.definition.split(' ON ')[0]));
  assert.equal(x.deferrable,/\bDEFERRABLE\b/.test(x.definition)&&!/\bNOT DEFERRABLE\b/.test(x.definition));
  assert.equal(x.initially_deferred,/\bINITIALLY DEFERRED\b/.test(x.definition));
 }
 assert.equal(f.bindings.filter(x=>x.type_mask&1).length,66);
 assert.equal(f.bindings.filter(x=>x.type_mask&2).length,27);
 assert.equal(f.bindings.filter(x=>!(x.type_mask&2)&&!(x.type_mask&64)).length,40);
 assert.deepEqual(f.bindings.filter(x=>x.deferrable).map(key),['account_transactions:account_transactions_site_required_deferred']);
}
test('operational trigger bindings preserve all 67 pinned definitions and firing metadata',()=>validateTriggerBindings(triggerBindings));
test('rejects removed binding, forged DDL, changed event flags or unauthorized approval',()=>{
 for(const mutate of [f=>f.bindings.pop(),f=>{f.bindings[0].definition+='-- forged';f.bindings[0].sha256=createHash('sha256').update(f.bindings[0].definition).digest('hex');},f=>{f.bindings[0].type_mask^=4;},f=>{f.global_lock_order_approved=true;}]){
  const copy=structuredClone(triggerBindings);mutate(copy);assert.throws(()=>validateTriggerBindings(copy));
 }
});
