import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {test} from 'node:test';
const root='docs/security/';
const load=name=>{
 const raw=readFileSync(root+name);
 return {data:JSON.parse(raw),blob:createHash('sha1').update(Buffer.from('blob '+raw.length+'\0')).update(raw).digest('hex')};
};
const direct=load('pr359-cb-a-writer-trigger-function-review-20261128.json');
const first=load('pr359-cb-a-writer-first-hop-review-20261128.json');
const evidence=load('pr359-cb-a-writer-second-hop-review-20261128.json').data;
const unique=x=>[...new Set(x)].sort();
const lockPattern=/\b(for\s+(?:no\s+key\s+)?update|for\s+(?:key\s+)?share|pg_advisory\w*|on\s+conflict|lock\s+table|skip\s+locked)\b/i;
function validate(e){
 assert.equal(direct.blob,'ce9c0ebe84bf3caa8397be43f0bbe0fcc7feb617');
 assert.equal(first.blob,'65f00c46d616ec7deaf644efa5085a504f5512d3');
 assert.equal(e.direct_review_blob,direct.blob);
 assert.equal(e.first_hop_blob,first.blob);
 assert.equal(e.format,'PR359_CB_A_WRITER_SECOND_HOP_REVIEW_V1');
 assert.equal(e.project_ref,'iyuryuhaylhisjfcrwkz');
 assert.equal(e.review_parent,'5b52fc5685b6118ec616b2c0a5d4d6cdf919897e');
 assert.equal(e.read_only,true);
 for(const k of ['full_caller_closure_approved','global_lock_order_approved','ownership_approved'])assert.equal(e[k],false);
 assert.deepEqual(e.destructive_allowlist,[]);
 assert.equal(e.functions.length,14);
 assert.deepEqual(e.functions.map(f=>f.identity).sort(),first.data.unreviewed_qualified_function_candidates);
 const known=new Set([...direct.data.functions,...first.data.functions,...e.functions].map(f=>f.identity));
 assert.equal(known.size,62);
 for(const f of e.functions){
  assert.match(f.identity,/^public\.[a-z0-9_]+\(/);
  const header=f.identity==='public.powerhub_inventory_fuel_consumption_report_window(p_tenant_id bigint, p_site_id bigint, p_start_at timestamp with time zone, p_end_at timestamp with time zone, p_generator_id bigint, p_tank_warehouse_id bigint)'
   ? 'CREATE OR REPLACE FUNCTION public.powerhub_inventory_fuel_consumption_report_window(p_tenant_id bigint, p_site_id bigint, p_start_at timestamp with time zone, p_end_at timestamp with time zone, p_generator_id bigint DEFAULT NULL::bigint, p_tank_warehouse_id bigint DEFAULT NULL::bigint)'
   : 'CREATE OR REPLACE FUNCTION '+f.identity;
  assert.equal(f.definition.split('\n')[0],header);
  assert.equal(createHash('sha256').update(f.definition,'utf8').digest('hex'),f.sha256);
  assert.equal(f.anon_execute,false);
  assert.equal(f.authenticated_execute,false);
  assert.equal(f.service_execute,true);
  assert.equal(typeof f.security_definer,'boolean');
  assert.deepEqual(f.lexical_lock_lines,f.definition.split('\n').map((line,i)=>({line:i+1,text:line.trim()})).filter(x=>lockPattern.test(x.text)));
  assert.equal(unique(f.qualified_function_candidates.map(c=>c.identity)).length,f.qualified_function_candidates.length);
  for(const c of f.qualified_function_candidates){
   assert.match(c.name,/^(public|private)\.[a-z0-9_]+$/);
   assert.ok(c.identity.startsWith(c.name+'('));
   assert.notEqual(c.identity,f.identity);
   assert.match(f.definition,new RegExp('(^|[^a-z0-9_$])'+c.name.replace('.','\\.')+'\\s*\\(','i'));
  }
  assert.equal(unique(f.qualified_relation_candidates).length,f.qualified_relation_candidates.length);
  for(const c of f.qualified_relation_candidates){
   assert.match(c,/^(public|private)\.[a-z0-9_]+$/);
   assert.match(f.definition,new RegExp('(^|[^a-z0-9_$])'+c.replace('.','\\.')+'([^a-z0-9_$]|$)','i'));
  }
 }
 assert.deepEqual(e.qualified_relation_candidates,unique(e.functions.flatMap(f=>f.qualified_relation_candidates)));
 assert.equal(e.qualified_relation_candidates.length,20);
 assert.deepEqual(e.unreviewed_qualified_function_candidates,unique(e.functions.flatMap(f=>f.qualified_function_candidates.map(c=>c.identity)).filter(x=>!known.has(x))));
 assert.deepEqual(e.unreviewed_qualified_function_candidates,[]);
}
test('binds fourteen second-hop definitions to the previous frontier; 62 reviewed identities do not authorize closure',()=>validate(evidence));
test('rejects altered signatures, missing functions, forged candidate, and premature approval',()=>{
 for(const mutate of [
  e=>{e.functions.pop();},
  e=>{e.functions[0].qualified_function_candidates.push({name:'public.unknown_writer',identity:'public.unknown_writer()'});},
  e=>{e.functions[0].anon_execute=true;},
  e=>{e.full_caller_closure_approved=true;},
  e=>{const f=e.functions.find(x=>x.identity.startsWith('public.powerhub_inventory_fuel_consumption_report_window('));f.definition=f.definition.replace('DEFAULT NULL::bigint','DEFAULT 1::bigint');f.sha256=createHash('sha256').update(f.definition,'utf8').digest('hex');}
 ]){
  const copy=structuredClone(evidence);mutate(copy);assert.throws(()=>validate(copy));
 }
});
