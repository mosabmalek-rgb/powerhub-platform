import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {test} from 'node:test';
const root='docs/security/';
const parentRaw=readFileSync(root+'pr359-cb-a-writer-trigger-function-review-20261128.json');
const parent=JSON.parse(parentRaw);
const evidence=JSON.parse(readFileSync(root+'pr359-cb-a-writer-first-hop-review-20261128.json','utf8'));
const parentBlob=createHash('sha1').update(Buffer.from('blob '+parentRaw.length+'\0')).update(parentRaw).digest('hex');
const sortedUnique=a=>[...new Set(a)].sort();
const lockPattern=/\b(for\s+(?:no\s+key\s+)?update|for\s+(?:key\s+)?share|pg_advisory\w*|on\s+conflict|lock\s+table|skip\s+locked)\b/i;
function validate(e){
 assert.equal(parentBlob,'ce9c0ebe84bf3caa8397be43f0bbe0fcc7feb617');
 assert.equal(e.source_review_blob,parentBlob);
 assert.equal(e.format,'PR359_CB_A_WRITER_FIRST_HOP_REVIEW_V1');
 assert.equal(e.review_parent,'7e920ce0ffffdc1689e576cae7191e0fc4ed0a13');
 assert.equal(e.project_ref,'iyuryuhaylhisjfcrwkz');
 assert.equal(e.read_only,true);
 for(const k of ['full_caller_closure_approved','global_lock_order_approved','ownership_approved'])assert.equal(e[k],false);
 assert.deepEqual(e.destructive_allowlist,[]);
 const expected=sortedUnique(parent.functions.flatMap(f=>f.qualified_function_candidates.map(c=>c.identity)));
 assert.equal(expected.length,20);
 assert.equal(e.functions.length,20);
 assert.deepEqual(e.functions.map(f=>f.identity).sort(),expected);
 const known=new Set([...expected,...parent.functions.map(f=>f.identity)]);
 for(const f of e.functions){
  assert.match(f.identity,/^public\.[a-z0-9_]+\(/);
  // Identity arguments omit default expressions; pin the one observed default-bearing header exactly.
  const header=f.identity==="public.powerhub_inventory_evaluate_fuel_alerts(p_tenant_id bigint, p_site_id bigint)"
    ? "CREATE OR REPLACE FUNCTION public.powerhub_inventory_evaluate_fuel_alerts(p_tenant_id bigint DEFAULT NULL::bigint, p_site_id bigint DEFAULT NULL::bigint)"
    : 'CREATE OR REPLACE FUNCTION '+f.identity;
  assert.equal(f.definition.split('\n')[0],header);
  assert.equal(createHash('sha256').update(f.definition,'utf8').digest('hex'),f.sha256);
  assert.equal(f.anon_execute,false);
  assert.equal(f.authenticated_execute,false);
  assert.equal(f.service_execute,true);
  assert.equal(typeof f.security_definer,'boolean');
  assert.deepEqual(f.lexical_lock_lines,f.definition.split('\n').map((line,i)=>({line:i+1,text:line.trim()})).filter(x=>lockPattern.test(x.text)));
  assert.equal(sortedUnique(f.qualified_function_candidates.map(x=>x.identity)).length,f.qualified_function_candidates.length);
  for(const c of f.qualified_function_candidates){
   assert.match(c.name,/^(public|private)\.[a-z0-9_]+$/);
   assert.ok(c.identity.startsWith(c.name+'('));
   assert.notEqual(c.identity,f.identity);
   assert.match(f.definition,new RegExp('(^|[^a-z0-9_$])'+c.name.replace('.','\\.')+'\\s*\\(','i'));
  }
  assert.equal(sortedUnique(f.qualified_relation_candidates).length,f.qualified_relation_candidates.length);
  for(const c of f.qualified_relation_candidates){
   assert.match(c,/^(public|private)\.[a-z0-9_]+$/);
   assert.match(f.definition,new RegExp('(^|[^a-z0-9_$])'+c.replace('.','\\.')+'([^a-z0-9_$]|$)','i'));
  }
 }
 assert.deepEqual(e.unreviewed_qualified_function_candidates,sortedUnique(e.functions.flatMap(f=>f.qualified_function_candidates.map(c=>c.identity)).filter(x=>!known.has(x))));
 assert.equal(e.unreviewed_qualified_function_candidates.length,14);
 assert.deepEqual(e.qualified_relation_candidates,sortedUnique(e.functions.flatMap(f=>f.qualified_relation_candidates)));
 assert.equal(e.qualified_relation_candidates.length,27);
}
function checkCursorShape(e){
 const by=new Map(e.functions.map(f=>[f.identity.split('(')[0],f.definition]));
 const writers=['powerhub_append_sync_change','powerhub_append_inventory_sync_change','powerhub_append_operational_delta_sync_change','powerhub_append_fuel_maintenance_delta_sync_change'];
 for(const name of writers){
  const sql=by.get('public.'+name);
  assert.ok(sql,name);
  const state=sql.search(/insert into public\.powerhub_sync_scope_state\s*\(/i);
  const journal=sql.search(/insert into public\.powerhub_sync_changes\s*\(/i);
  const retention=sql.search(/delete from public\.powerhub_sync_changes/i);
  const floor=sql.search(/update public\.powerhub_sync_scope_state\s+s/i);
  assert.ok(state>=0&&state<journal&&journal<retention&&retention<floor,name+' lexical order');
  assert.match(sql.slice(state,journal),/on conflict\s*\(tenant_id,\s*site_id,\s*entity_type\)\s*do update\s+set\s+last_cursor\s*=\s*public\.powerhub_sync_scope_state\.last_cursor\s*\+\s*1/i);
  assert.match(sql.slice(state,journal),/returning last_cursor into v_cursor/i);
  assert.match(sql.slice(journal,retention),/values\s*\(\s*p_tenant_id,\s*p_site_id,\s*p_entity_type,\s*v_cursor,/i);
  assert.match(sql.slice(journal,retention),/v_cursor\s*>\s*10000\s+and\s+mod\s*\(\s*v_cursor,\s*500\s*\)\s*=\s*0/i);
  assert.match(sql.slice(retention,floor),/c\.tenant_id\s*=\s*p_tenant_id[\s\S]*?c\.site_id\s*=\s*p_site_id[\s\S]*?c\.entity_type\s*=\s*p_entity_type[\s\S]*?c\.cursor\s*<=\s*v_cutoff/i);
  assert.match(sql.slice(floor),/retained_from_cursor\s*=\s*greatest\s*\(\s*s\.retained_from_cursor,\s*v_cutoff\s*\)/i);
 }
 const supplier=by.get('public.powerhub_bump_supplier_ledger_revision');
 assert.match(supplier,/insert into public\.powerhub_sync_scope_state\s*\(/i);
 assert.match(supplier,/values\s*\(\s*p_tenant_id,\s*p_site_id,\s*'supplier_ledger',1,0,/i);
 assert.match(supplier,/on conflict\s*\(tenant_id,\s*site_id,\s*entity_type\)\s*do update\s+set\s+last_cursor\s*=\s*public\.powerhub_sync_scope_state\.last_cursor\s*\+\s*1/i);
 assert.doesNotMatch(supplier,/insert into public\.powerhub_sync_changes/i);
 const alerts=by.get('public.powerhub_inventory_evaluate_fuel_alerts');
 assert.match(alerts,/for update of x skip locked/i);
 assert.match(alerts,/from public\.powerhub_fuel_alert_states[\s\S]*?for update/i);
}
test('binds all 20 first-hop functions to prior candidates and preserves 14 unresolved identities',()=>validate(evidence));
test('pins cursor-state before journal and retention for four appenders, supplier revision and fuel-alert locks',()=>checkCursorShape(evidence));
test('rejects missing definitions, forged lock lines, missing frontier, ACL drift and premature approval',()=>{
 for(const mutate of [
  e=>{e.functions.pop();},
  e=>{e.functions[0].lexical_lock_lines=[];},
  e=>{e.unreviewed_qualified_function_candidates.pop();},
  e=>{e.functions[0].authenticated_execute=true;},
  e=>{e.full_caller_closure_approved=true;}
 ]){
  const copy=structuredClone(evidence);mutate(copy);assert.throws(()=>validate(copy));
 }
 const copy=structuredClone(evidence);
 const f=copy.functions.find(f=>f.identity.startsWith('public.powerhub_append_sync_change('));
 f.definition=f.definition.replace('returning last_cursor into v_cursor','returning last_cursor into v_cutoff');
 assert.throws(()=>checkCursorShape(copy));
});

test('rejects altered fuel-alert argument defaults even with a recomputed digest',()=>{
 const copy=structuredClone(evidence);
 const f=copy.functions.find(f=>f.identity==="public.powerhub_inventory_evaluate_fuel_alerts(p_tenant_id bigint, p_site_id bigint)");
 f.definition=f.definition.replace('DEFAULT NULL::bigint','DEFAULT 1::bigint');
 f.sha256=createHash('sha256').update(f.definition,'utf8').digest('hex');
 assert.throws(()=>validate(copy));
});
