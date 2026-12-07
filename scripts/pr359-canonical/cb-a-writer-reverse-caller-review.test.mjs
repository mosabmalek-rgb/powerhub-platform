import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {createHash} from 'node:crypto';
import {test} from 'node:test';
const dir='docs/security/pr359-cb-a-writer-';
const load=n=>{const raw=readFileSync(dir+n+'-review-20261128.json');return {data:JSON.parse(raw),blob:createHash('sha1').update(Buffer.from('blob '+raw.length+'\0')).update(raw).digest('hex')};};
const source=['trigger-function','first-hop','second-hop'].map(load);
const evidence=load('reverse-caller').data;
const unique=x=>[...new Set(x)].sort();
const digest=s=>createHash('sha256').update(s,'utf8').digest('hex');
const esc=s=>s.replace('.','\\.');
function validate(e){
 assert.equal(e.format,'PR359_CB_A_WRITER_REVERSE_CALLER_REVIEW_V1');
 assert.equal(e.project_ref,'iyuryuhaylhisjfcrwkz');
 assert.equal(e.review_parent,'2607f340bfbd39872a2554df001144a8247412ab');
 assert.equal(e.read_only,true);
 assert.deepEqual(source.map(x=>x.blob),['ce9c0ebe84bf3caa8397be43f0bbe0fcc7feb617','65f00c46d616ec7deaf644efa5085a504f5512d3','d6cd4a620d6812cf0a0cd860147075a8bc04fae2']);
 assert.deepEqual(e.source_review_blobs,source.map(x=>x.blob));
 for(const k of ['full_caller_closure_approved','global_lock_order_approved','ownership_approved'])assert.equal(e[k],false);
 assert.deepEqual(e.destructive_allowlist,[]);
 const known=new Map(source.flatMap(x=>x.data.functions).map(f=>[f.identity,f]));
 assert.equal(known.size,62);
 assert.deepEqual(e.target_identities,[...known.keys()].sort());
 const callers=new Map(e.callers.map(c=>[c.caller,c]));
 assert.equal(e.callers.length,62);assert.equal(callers.size,62);
 const external=unique(e.callers.filter(c=>!known.has(c.caller)).map(c=>c.caller));
 assert.equal(external.length,26);
 assert.deepEqual(e.external_caller_identities.slice().sort(),external);
 const ext=new Map(e.external_definitions.map(f=>[f.identity,f]));
 assert.equal(e.external_definitions.length,26);
 assert.deepEqual([...ext.keys()].sort(),external);
 for(const f of ext.values()){
  assert.equal(digest(f.definition),f.sha256);
  assert.equal(f.sha256,callers.get(f.identity).sha256);
  assert.ok(f.definition.includes(f.body),'body must belong to exact captured definition');
 }
 let edges=0;
 for(const c of callers.values()){
  assert.match(c.caller,/^(public|private)\.[a-z0-9_]+\(/);
  assert.match(c.sha256,/^[a-f0-9]{64}$/);
  assert.equal(c.anon_execute,false);assert.equal(c.authenticated_execute,false);
  assert.equal(c.service_execute,true);
  assert.equal(c.dynamic_execute_candidate,false);
  const f=known.get(c.caller)||ext.get(c.caller);
  assert.equal(c.sha256,f.sha256);
  const body=ext.has(c.caller)?f.body:f.definition.slice(f.definition.indexOf('\nAS '));
  assert.ok(body.length>0);
  const targets=unique(c.edges.map(x=>x.callee));
  assert.equal(targets.length,c.edges.length);
  for(const edge of c.edges){
   assert.ok(known.has(edge.callee));assert.notEqual(c.caller,edge.callee);
   assert.equal(edge.qualified,true);assert.equal(edge.unqualified,false);assert.equal(edge.catalog_edge,false);
   const name=edge.callee.split('(')[0];
   assert.match(body,new RegExp('(^|[^a-z0-9_$])'+esc(name)+'\\s*\\(','i'));
   edges++;
  }
 }
 assert.equal(edges,107);
 assert.equal(e.external_trigger_bindings.length,16);
 assert.equal(unique(e.external_trigger_bindings.map(t=>t.relation)).length,12);
 assert.equal(unique(e.external_trigger_bindings.map(t=>t.relation+'.'+t.trigger_name)).length,16);
 for(const t of e.external_trigger_bindings){
  assert.ok(ext.has(t.function_identity));assert.equal(t.function_sha256,ext.get(t.function_identity).sha256);
  assert.equal(t.enabled,'O');
  assert.match(t.relation,/^(public|private)\.[a-z0-9_]+$/);
  assert.ok(t.definition.includes('CREATE TRIGGER '+t.trigger_name+' '));
  assert.ok(t.definition.includes(' ON '+t.relation+' '));
 }
}
test('pins 107 reverse lexical edges, 26 external definitions and 16 trigger bindings without authorizing closure',()=>validate(evidence));
test('rejects missing external caller, forged edge, altered body, changed binding and false approval',()=>{
 for(const mutate of [
  e=>{e.external_definitions.pop();},
  e=>{e.callers[0].edges[0].callee='public.forged()';},
  e=>{e.external_definitions[0].body+=' forged';},
  e=>{e.external_trigger_bindings[0].function_sha256='0'.repeat(64);},
  e=>{e.full_caller_closure_approved=true;}
 ]){
  const copy=structuredClone(evidence);mutate(copy);assert.throws(()=>validate(copy));
 }
});
