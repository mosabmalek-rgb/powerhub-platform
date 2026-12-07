import assert from 'node:assert/strict';
import {test} from 'node:test';
import {mkdtempSync,mkdirSync,writeFileSync,rmSync} from 'node:fs';
import {tmpdir} from 'node:os';
import path from 'node:path';
import {execFileSync} from 'node:child_process';
import {classifyPaymentSource,scanPaymentSource,inventoryPaymentLifecycle} from './cb-a-payment-lifecycle-inventory.mjs';
const blob='a'.repeat(40);
test('payment roots and context flags preserve line provenance without source text',()=>{
 const result=scanPaymentSource('server/producer.ts',blob,[
  'const status = "completed";',
  'const q = admin.from("payments")',
  '  .gte("created_at", since);',
  'const old = supplier_payments;',
  'const x = "payment_received";',
  'const unrelated = "hello";'
 ].join('\n'));
 assert.equal(result.blob,blob);
 assert.deepEqual(result.matches.map(x=>x.line),[2,5]);
 assert.ok(result.matches[0].context_signals.includes('status_literal'));
 assert.ok(result.matches[0].context_signals.includes('creation_clock'));
 assert.ok(!JSON.stringify(result).includes('admin.from'));
 assert.equal(scanPaymentSource('server/other.ts',blob,'supplier_payments'),null);
 assert.throws(()=>scanPaymentSource('x','bad','payments'));
});
test('historical migrations, fixtures and runtime sources are separate candidates',()=>{
 assert.equal(classifyPaymentSource('supabase/migrations/0014.sql'),'migration_history');
 assert.equal(classifyPaymentSource('supabase/tests/fixtures/payment.sql'),'test_or_fixture');
 assert.equal(classifyPaymentSource('server/payment.contract.test.ts'),'test_or_fixture');
 assert.equal(classifyPaymentSource('server/powerhub.ts'),'other_tracked_source');
 assert.equal(classifyPaymentSource('docs/security/payment.md'),'documentation');
 assert.equal(classifyPaymentSource('scripts/pr359-canonical/payment.mjs'),'review_tooling');
});
test('exact revision inventory is deterministic and cannot imply approval',()=>{
 const dir=mkdtempSync(path.join(tmpdir(),'payment-inventory-'));
 const git=args=>execFileSync('git',args,{cwd:dir,encoding:'utf8',stdio:['ignore','pipe','pipe']}).trim();
 try{
  git(['init']);git(['config','user.email','fixture@example.invalid']);git(['config','user.name','fixture']);
  mkdirSync(path.join(dir,'supabase/migrations'),{recursive:true});mkdirSync(path.join(dir,'server'));
  writeFileSync(path.join(dir,'supabase/migrations/0001_powerhub_core.sql'),'create table public.payments (status text);\n');
  writeFileSync(path.join(dir,'server/powerhub-unified-messaging.ts'),'const event = "payment_received";\n');
  writeFileSync(path.join(dir,'server/read.test.ts'),'const date = "paid_at";\n');
  git(['add','.']);git(['commit','-m','fixture']);const ref=git(['rev-parse','HEAD']);
  const a=inventoryPaymentLifecycle(ref,dir);
  writeFileSync(path.join(dir,'server/powerhub-unified-messaging.ts'),'const other = "changed";\n');
  assert.deepEqual(inventoryPaymentLifecycle(ref,dir),a);
  assert.equal(a.commit,ref);assert.equal(a.candidate_file_count,3);
  assert.equal(a.category_counts.test_or_fixture,1);
  assert.equal(a.payment_writer_closure_approved,false);assert.equal(a.completion_watermark_approved,false);
  assert.equal(a.historical_dispatch_approved,false);assert.equal(a.cb_a_final_approved,false);
  assert.throws(()=>inventoryPaymentLifecycle('main',dir));
 }finally{rmSync(dir,{recursive:true,force:true});}
});
