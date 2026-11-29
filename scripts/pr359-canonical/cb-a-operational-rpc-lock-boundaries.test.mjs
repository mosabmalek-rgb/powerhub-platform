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
