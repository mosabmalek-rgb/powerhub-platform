import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {execFileSync} from 'node:child_process';
import {test} from 'node:test';
const e=JSON.parse(readFileSync('docs/security/pr359-cb-a-nonliteral-rpc-review-20261128.json','utf8'));
const report=JSON.parse(readFileSync('pr359-cb-a-runtime-caller-inventory.json','utf8'));
const key=x=>x.file+':'+x.line;
const git=args=>execFileSync('git',args,{encoding:'utf8',maxBuffer:32*1024*1024});
function validate(e,report){
 assert.equal(e.format,'PR359_CB_A_NONLITERAL_RPC_REVIEW_V1');
 assert.equal(e.source_artifact,15274952037);
 assert.equal(e.source_scan_commit,'60de3dc1ae309397e04ee8924336a98d7833248b');
 for(const k of ['full_caller_closure_approved','global_lock_order_approved','ownership_approved'])assert.equal(e[k],false);
 assert.deepEqual(e.destructive_allowlist,[]);
 assert.equal(report.format,'PR359_CB_A_RUNTIME_CALLER_INVENTORY_V1');
 assert.match(report.commit,/^[a-f0-9]{40}$/);
 assert.equal(report.full_caller_closure_approved,false);
 const actual=report.files.flatMap(f=>f.rpc.filter(r=>r.kind==='nonliteral_or_unparsed').map(r=>({file:f.file,blob:f.blob,line:r.line})));
 assert.equal(actual.length,9);assert.equal(e.review.length,9);
 assert.equal(new Set(e.review.map(key)).size,9);
 assert.equal(new Set(e.review.map(x=>x.file)).size,5);
 assert.deepEqual(actual.sort((a,b)=>key(a).localeCompare(key(b))),e.review.map(({file,blob,line})=>({file,blob,line})).sort((a,b)=>key(a).localeCompare(key(b))));
 for(const r of e.review){
  assert.equal(git(['rev-parse',report.commit+':'+r.file]).trim(),r.blob,'source blob drift');
  const src=git(['cat-file','blob',report.commit+':'+r.file]);
  const line=src.split('\n')[r.line-1];
  assert.ok(line&&/\brpc\s*\(/.test(line),key(r));
  assert.equal(new Set(r.targets).size,r.targets.length);
  for(const t of r.targets){
   assert.match(t,/^[a-z0-9_]+$/);
   assert.ok(src.includes('"'+t+'"')||src.includes("'"+t+"'"),'missing literal target '+t);
  }
  if(r.classification==='unused_local_helper_candidate'){
   assert.equal(r.targets.length,0);assert.equal([...src.matchAll(/\bsaveAdminRpc\b/g)].length,1);
   assert.match(line,/\.rpc\(fn, args\)/);
  }else if(r.classification==='type_declaration_not_invocation'){
   assert.equal(r.targets.length,0);assert.match(line,/rpc\(n:string,a:Record<string,unknown>\):Promise/);
  }else{
   assert.ok(['inline_literal_union','local_literal_union','local_wrapper_literal_callers'].includes(r.classification));
   assert.ok(r.targets.length>=2);
  }
 }
}
test('accounts for all nine nonliteral candidates against five pinned source blobs without authorizing closure',()=>validate(e,report));
test('rejects extra unresolved candidate, source drift, omitted review and false approval',()=>{
 const extra=structuredClone(report);extra.files.push({file:'server/new.ts',blob:'a'.repeat(40),rpc:[{line:1,kind:'nonliteral_or_unparsed'}]});assert.throws(()=>validate(e,extra));
 const changed=structuredClone(report);changed.files.find(f=>f.file===e.review[0].file).blob='0'.repeat(40);assert.throws(()=>validate(e,changed));
 const missing=structuredClone(e);missing.review.pop();assert.throws(()=>validate(missing,report));
 const approval=structuredClone(e);approval.full_caller_closure_approved=true;assert.throws(()=>validate(approval,report));
});
