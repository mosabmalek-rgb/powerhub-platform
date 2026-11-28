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
