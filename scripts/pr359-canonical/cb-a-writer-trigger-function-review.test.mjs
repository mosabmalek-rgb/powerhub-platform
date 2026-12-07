import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {test} from 'node:test';

const root='docs/security/';
const raw=readFileSync(root+'pr359-cb-a-writer-trigger-fk-capture-20261128.json');
const source=JSON.parse(raw);
const captured=JSON.parse(readFileSync(root+'pr359-cb-a-writer-trigger-function-review-20261128.json','utf8'));
const blob=createHash('sha1').update(Buffer.from('blob '+raw.length+'\0')).update(raw).digest('hex');
const digest=s=>createHash('sha256').update(s,'utf8').digest('hex');

function validate(e) {
 assert.equal(blob,'533941bc51923df4e22b9afd96723201158fe86d');
 assert.equal(e.trigger_capture_blob,blob);
 assert.equal(e.format,'PR359_CB_A_WRITER_TRIGGER_FUNCTION_REVIEW_V1');
 assert.equal(e.project_ref,'iyuryuhaylhisjfcrwkz');
 assert.equal(e.review_parent,'cfddb537e7d249bd71f97d755317b5ec4bc6f8d8');
 assert.equal(e.read_only,true);
 for(const k of ['full_caller_closure_approved','global_lock_order_approved','ownership_approved']) assert.equal(e[k],false);
 assert.deepEqual(e.destructive_allowlist,[]);
 assert.equal(source.triggers.length,34);
 assert.equal(source.foreign_keys.length,72);
 assert.equal(e.functions.length,28);
 const map=new Map(e.functions.map(f=>[f.identity,f]));
 assert.equal(map.size,28);
 assert.deepEqual([...map.keys()].sort(),[...new Set(source.triggers.map(t=>t.function_identity))].sort());
 for(const t of source.triggers) {
  assert.equal(t.enabled,'O');
  assert.equal(map.get(t.function_identity).sha256,t.function_sha256);
 }
 const fn=new Set(), rel=new Set();
 for(const f of e.functions){
  assert.match(f.identity,/^public\.[a-z0-9_]+\(\)$/);
  assert.equal(digest(f.definition),f.sha256);
  assert.ok(f.definition.startsWith('CREATE OR REPLACE FUNCTION '+f.identity));
  assert.equal(f.anon_execute,false);
  assert.equal(f.authenticated_execute,false);
  assert.equal(typeof f.service_execute,'boolean');
  assert.equal(typeof f.security_definer,'boolean');
  assert.ok(f.language);
  const seen=new Set();
  for(const c of f.qualified_function_candidates){
   assert.match(c.name,/^(public|private)\.[a-z0-9_]+$/);
   assert.ok(c.identity.startsWith(c.name+'('));
   assert.notEqual(c.identity,f.identity);
   assert.ok(!seen.has(c.identity));
   seen.add(c.identity);fn.add(c.identity);
   const pattern=new RegExp('(^|[^a-z0-9_$])'+c.name.replace('.','\\.')+'\\s*\\(','i');
   assert.match(f.definition,pattern);
  }
  assert.equal(new Set(f.qualified_relation_candidates).size,f.qualified_relation_candidates.length);
  for(const c of f.qualified_relation_candidates){
   assert.match(c,/^(public|private)\.[a-z0-9_]+$/);
   assert.match(f.definition,new RegExp('(^|[^a-z0-9_$])'+c.replace('.','\\.')+'([^a-z0-9_$]|$)','i'));
   rel.add(c);
  }
 }
 assert.equal(fn.size,20);
 assert.equal(rel.size,20);
}
test('binds all 34 trigger bindings to 28 exact function definitions, retains lexical frontier without closure approval',()=>validate(captured));
test('rejects definition tampering, missing trigger function, forged edge and premature approval',()=>{
 for(const mutate of [
  e=>{e.functions[0].definition+=' ';},
  e=>{e.functions.pop();},
  e=>{e.functions[0].qualified_relation_candidates.push('public.not_a_real_reference');},
  e=>{e.functions[0].authenticated_execute=true;},
  e=>{e.global_lock_order_approved=true;}
 ]){
  const copy=structuredClone(captured);mutate(copy);assert.throws(()=>validate(copy));
 }
});
