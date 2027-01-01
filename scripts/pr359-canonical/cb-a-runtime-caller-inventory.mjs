import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {writeFileSync} from 'node:fs';
import {pathToFileURL} from 'node:url';
import path from 'node:path';
import {classify, roots as writerRoots} from './cb-a-writer-inventory.mjs';

const dir='docs/security/pr359-cb-a-writer-';
const evidencePins=[
 ['trigger-function','ce9c0ebe84bf3caa8397be43f0bbe0fcc7feb617'],
 ['first-hop','65f00c46d616ec7deaf644efa5085a504f5512d3'],
 ['second-hop','d6cd4a620d6812cf0a0cd860147075a8bc04fae2'],
 ['reverse-caller','d4a294cc0181472586713abde63e049ac0f0d628']
];
const unique=x=>[...new Set(x)].sort();
const extraRoots=[
 'powerhub_inventory_record_stock_movement','powerhub_inventory_return_from_issue',
 'powerhub_inventory_correct_stock_movement','powerhub_inventory_transfer_stock',
 'powerhub_inventory_receive_purchase','powerhub_inventory_purchase_auto_receive',
 'powerhub_inventory_create_walk_in_immediate_purchase','powerhub_inventory_create_purchase',
 'powerhub_inventory_confirm_purchase','powerhub_inventory_cancel_purchase',
 'powerhub_inventory_record_supplier_payment','powerhub_inventory_record_supplier_payment_batch',
 'powerhub_inventory_reverse_supplier_payment_flexible','powerhub_inventory_return_to_supplier',
 'powerhub_inventory_post_stocktake','powerhub_inventory_record_fuel_reading',
 'powerhub_inventory_update_item_v2','powerhub_inventory_update_supplier_with_type',
 'powerhub_inventory_update_warehouse_with_location','powerhub_broadcast_delta_scope_revision',
 'powerhub_cba_reserve_offline_reading_device'
];
// Explicit current candidate contracts, separate from historical review pins.
export const candidateContracts=Object.freeze([
 'powerhub_create_subscriber',
 'powerhub_create_subscriber_with_offline_number',
 'powerhub_create_subscriber_with_opening_reading',
 'powerhub_create_subscriber_with_security_deposit',
 'powerhub_change_subscriber_lifecycle',
 'powerhub_bulk_upsert_subscribers',
 'powerhub_subscriber_quota_summary_v2',
 'powerhub_payment_completion_page_v2',
 'powerhub_subscriber_creation_page_v2',
 'powerhub_claim_unified_automation_run_v2',
 'powerhub_touch_unified_automation_run_v2',
 'powerhub_finish_unified_automation_run_v2',
 'powerhub_queue_automation_page_v2',
 'powerhub_refund_subscriber_security_deposit',
 'powerhub_record_security_deposit_receipt',
 'powerhub_financial_gl_correction_readiness',
 'powerhub_financial_gl_reversal_source_proof',
 'powerhub_financial_gl_post_source',
 'powerhub_financial_gl_source_coverage',
 'powerhub_financial_gl_subledger_reconciliation',
 'powerhub_financial_gl_opening_create',
 'powerhub_financial_gl_opening_post',
 'powerhub_financial_gl_opening_void',
 'powerhub_financial_gl_company_movement_audit',
 'powerhub_financial_gl_subledger_document_audit',
 'powerhub_financial_gl_site_statements',
 'powerhub_financial_gl_trial_balance',
 'powerhub_financial_gl_monthly_comparison',
 'powerhub_financial_gl_seed_chart',
 'powerhub_financial_gl_opening_evidence_review',
 'powerhub_financial_gl_tenant_rollup',
 'powerhub_financial_gl_central_pool_check',
 'powerhub_financial_gl_central_policy_preview',
 'powerhub_financial_gl_central_policy_prepare',
 'powerhub_financial_gl_central_policy_approve',
 'powerhub_financial_gl_monthly_trend',
 'powerhub_cycle_for_reading',
 'powerhub_get_reading_cycle',
 'powerhub_mobile_create_single_device_session',
 'powerhub_mobile_rotate_refresh_session',
 'powerhub_mobile_create_field_reading',
 'powerhub_mobile_delta_fence',
 'powerhub_mobile_subscriber_projection',
 'powerhub_create_payment',
 'powerhub_create_payment_with_discount',
 'powerhub_submit_payment_documentation',
 'powerhub_approve_payment_documentation',
 'powerhub_reject_payment_documentation',
 'powerhub_create_reading_and_issue_invoice',
 'powerhub_create_reading_and_issue_invoice_with_offline_number',
 'powerhub_approve_reading',
 'powerhub_update_pending_reading',
 'powerhub_delete_pending_reading',
 'powerhub_issue_invoice_from_reading',
 'powerhub_payment_documentation_access',
 'powerhub_submit_public_payment_documentation',
 'powerhub_owner_set_payment_documentation',
 'powerhub_payment_receipt_context',
 'powerhub_queue_payment_sms'
]);
// Internal SQL helpers are not independent HTTP/RPC entrypoints. Bind the
// exact source call to a caller with its own verified application entrypoint.
export const sqlInternalEdges=Object.freeze([
 {target:'powerhub_record_security_deposit_receipt',caller:'powerhub_create_subscriber_with_security_deposit',
  file:'supabase/migrations/20261103131104_powerhub_subscriber_liability_and_cash_allocation.sql',
  blob:'7c525354cb7f23ef92e0da8c7cb3cc2f6b17e2ed',expectedCalls:1},
 {target:'powerhub_financial_gl_reversal_source_proof',caller:'powerhub_financial_gl_correction_readiness',
  file:'supabase/migrations/20261112141000_powerhub_financial_b412_reversal_provenance_guard.sql',
  blob:'6f4cab93c9753a38b181cac8c64d2561ac24ce58',expectedCalls:2}
]);
export function bindSqlInternalEdges(coverage,read,edges=sqlInternalEdges){
 const byName=new Map(coverage.map(c=>[c.name,c]));
 const bound=[];
 for(const edge of edges){
  assert.ok(byName.has(edge.target),'unknown internal target');
  const caller=byName.get(edge.caller);
  assert.ok(caller&&(caller.literal_rpc_calls.length||caller.source_bound_rpc_calls.length),'internal caller lacks application entrypoint');
  const {blob,source}=read(edge.file);
  assert.equal(blob,edge.blob,'internal SQL source drift: '+edge.file);
  const definitions=[...source.matchAll(/\bcreate\s+(?:or\s+replace\s+)?function\s+public\.([a-z0-9_]+)\s*\(/gi)];
  const matches=definitions.filter(m=>m[1].toLowerCase()===edge.caller);
  assert.equal(matches.length,1,'missing or ambiguous SQL caller definition');
  const start=matches[0].index;
  const end=definitions.find(m=>m.index>start)?.index??source.length;
  const body=source.slice(start,end);
  const calls=[...body.matchAll(/\bpublic\.([a-z0-9_]+)\s*\(/gi)].filter(m=>m[1].toLowerCase()===edge.target).map(m=>source.slice(0,start+m.index).split('\n').length);
  assert.equal(calls.length,edge.expectedCalls,'internal SQL call count drift');
  bound.push({...edge,lines:calls,classification:'source_bound_internal_sql',installedBodyVerificationRequired:true});
 }
 assert.equal(new Set(bound.map(e=>e.target)).size,bound.length,'duplicate internal target');
 return bound;
}
// Local correction contracts now have a candidate-only application router.
// Keep them separate from release closure and require exact reviewed source
// identity; no permission expansion or hosted execution is approved.
export const localCorrectionSource='supabase/tests/fixtures/pr359_cba_deposit_reconciliation_candidate_20261210.sql';
// Reviewed receipt request adds mandatory documentary reference and preserves actor/leaf call graph.
export const localCorrectionBlob='7de04fec41624c370479e8a7248bc48bfda42444';
export const localCorrectionContracts=Object.freeze([
 ['powerhub_cba_deposit_unused_receipt_source',[]],
 ['powerhub_cba_deposit_receipt_correction_request',['powerhub_financial_gl_authorized_actor','powerhub_cba_deposit_unused_receipt_source']],
 ['powerhub_cba_deposit_receipt_correction_approve',['powerhub_financial_gl_authorized_actor','powerhub_cba_deposit_unused_receipt_source','powerhub_refund_subscriber_security_deposit','powerhub_financial_gl_post_source']],
 ['powerhub_cba_deposit_refund_recovery_request',['powerhub_financial_gl_authorized_actor']],
 ['powerhub_cba_deposit_refund_recovery_approve',['powerhub_financial_gl_authorized_actor','powerhub_record_security_deposit_receipt','powerhub_financial_gl_post_source']],
 ['powerhub_cba_deposit_application_correction_request',['powerhub_financial_gl_authorized_actor','powerhub_financial_gl_source_plan']],
 ['powerhub_cba_deposit_application_correction_preview',['powerhub_financial_gl_authorized_actor','powerhub_financial_gl_source_plan','powerhub_subscriber_balance_snapshot']],
 ['powerhub_cba_deposit_receipt_lot_balance',[]],
 ['powerhub_cba_deposit_application_correction_approve',['powerhub_financial_gl_authorized_actor','powerhub_cba_deposit_application_correction_preview','powerhub_cba_deposit_receipt_lot_balance','powerhub_subscriber_balance_snapshot','powerhub_financial_gl_post_source','powerhub_financial_gl_subledger_reconciliation','powerhub_financial_gl_reversal_source_proof']],
 ['powerhub_cba_deposit_application_reversal_payload',['powerhub_cba_deposit_receipt_lot_balance']],
 ['powerhub_cba_deposit_receipt_lot_valid',['powerhub_cba_deposit_receipt_lot_balance']]
]);
export const localCorrectionApplicationBinding=Object.freeze({
 file:'server/financial-deposit-correction-candidate-router.ts',
 // Same seven local-only RPC sites. Exact reviewed change adds an operation
 // label and current-request assertions at capability boundaries; no new
 // RPC, mount, or writer authority.
 blob:'0aac80523f2936d197c8821eb06de41f1e6c2a5f',
 targets:Object.freeze([
  'powerhub_cba_deposit_receipt_correction_request','powerhub_cba_deposit_receipt_correction_approve',
  'powerhub_cba_deposit_refund_recovery_request','powerhub_cba_deposit_refund_recovery_approve',
  'powerhub_cba_deposit_application_correction_request','powerhub_cba_deposit_application_correction_approve',
  'powerhub_cba_deposit_application_correction_preview'
 ])
});
export function localCorrectionCoverage(read,files,expectedBlob=localCorrectionBlob,binding=null){
 const {blob,source}=read(localCorrectionSource);
 assert.equal(blob,expectedBlob,'local correction source drift');
 const definitions=[...source.matchAll(/^CREATE FUNCTION public\.(powerhub_cba_deposit_[a-z0-9_]+)\(/gm)];
 assert.deepEqual(definitions.map(m=>m[1]).sort(),localCorrectionContracts.map(x=>x[0]).sort(),'local correction definition drift');
 return localCorrectionContracts.map(([name,targets])=>{
  const def=definitions.find(m=>m[1]===name);
  const end=definitions.find(m=>m.index>def.index)?.index??source.length;
  const statement=source.slice(def.index,end);
  const opening=/\bAS\s+(\$[a-z0-9_]*\$)/i.exec(statement);
  assert.ok(opening,'missing local correction body: '+name);
  const start=opening.index+opening[0].length;
  const close=statement.indexOf(opening[1],start);
  assert.ok(close>=start,'unterminated local correction body: '+name);
  // Exclude CREATE headers and subsequent GRANT/REVOKE signatures from call counts.
  const body=statement.slice(start,close);
  const calls=targets.map(target=>{
   const matches=[...body.matchAll(new RegExp('public\\.'+target+'\\s*\\(','g'))];
   assert.ok(matches.length>0,'missing local correction dependency: '+name+' '+target);
   return {target,count:matches.length};
  });
  const literal_rpc_calls=files.flatMap(f=>f.rpc.filter(r=>r.kind==='literal'&&r.name===name).map(r=>({file:f.file,line:r.line})));
  const expected=binding?.targets.includes(name)===true;
  if(expected){
   assert.equal(literal_rpc_calls.length,1,'local correction application call count drift: '+name);
   assert.equal(literal_rpc_calls[0].file,binding.file,'local correction caller path drift: '+name);
   assert.equal(files.find(f=>f.file===binding.file)?.blob,binding.blob,'local correction caller source drift');
  }else assert.deepEqual(literal_rpc_calls,[],'local correction contract now has a runtime caller; review required');
  return {name,source:localCorrectionSource,blob,calls,literal_rpc_calls,application_binding:expected?'LOCAL_ONLY_SOURCE_BOUND':'PENDING',installed_body_verification_required:true};
 });
}
export function candidateCoverage(files,sourceBoundSites=[]){
 return candidateContracts.map(name=>({
  name,
  mention_files:files.filter(f=>f.mentions.some(m=>m.names.includes(name))).map(f=>f.file).sort(),
  literal_rpc_calls:files.flatMap(f=>f.rpc.filter(r=>r.kind==='literal'&&r.target&&r.name===name).map(r=>({file:f.file,line:r.line}))),
  source_bound_rpc_calls:sourceBoundSites.filter(r=>['local_literal_union','inline_literal_union'].includes(r.classification)&&r.targets.includes(name)).map(r=>({file:r.file,line:r.line,blob:r.blob,classification:r.classification}))
 }));
}
export function runtimeCategory(file){
 const c=classify(file);
 if(c==='documentation'||c==='test_or_fixture'||c==='migration_history'||c==='audit_tooling')return null;
 if(/^server\//.test(file))return 'server';
 if(/^client\//.test(file))return 'client';
 if(/^supabase\/functions\//.test(file))return 'edge_function';
 if(/^shared\//.test(file))return 'shared';
 if(/^(\.github\/|scripts\/)/.test(file))return 'automation';
 return 'other_tracked_source';
}
export function scanRuntimeFile(file,blob,source,names){
 const category=runtimeCategory(file);
 if(!category)return null;
 assert.match(blob,/^[a-f0-9]{40}$/);
 assert.ok(names.every(n=>/^[a-z0-9_]+$/.test(n)));
 const known=new Set(names);
 const tokens=new RegExp('(^|[^a-z0-9_$])('+names.join('|')+')(?=$|[^a-z0-9_$])','gi');
 const mentions=[];
 for(const [i,line] of source.split(/\r?\n/).entries()){
  const hits=unique([...line.matchAll(tokens)].map(m=>m[2].toLowerCase()));
  if(hits.length)mentions.push({line:i+1,names:hits});
 }
 // Lexical call candidates, not AST or authorization analysis. Capture multiline
 // first arguments and common one-line generic wrappers; do not emit raw source.
 const rpc=[];
 const regex=/(?:\brpc|\[\s*(['"])rpc\1\s*\])(?:\s*<[^;\r\n]*?>)?\s*(?:\?\.\s*)?\(\s*(?:['"]([a-zA-Z0-9_]+)['"](?=\s*[,)]))?/g;
 for(const m of source.matchAll(regex)){
  const line=source.slice(0,m.index).split('\n').length;
  rpc.push({line,kind:m[2]?'literal':'nonliteral_or_unparsed',name:m[2]??null,target:m[2]?known.has(m[2].toLowerCase()):false});
 }
 // Include every nonliteral RPC candidate even when no known names appear.
 // Direct PostgREST URLs do not necessarily use the SDK's rpc() call.
 // Report only the path token and line, never the surrounding URL or headers.
 const http_rpc=[];
 for(const m of source.matchAll(/\/rpc\/(?:([a-z0-9_]+)(?=[?#'"`]|$))?/gi)){
  http_rpc.push({line:source.slice(0,m.index).split('\n').length,
   kind:m[1]?'literal_path':'constructed_or_unparsed_path',name:m[1]?.toLowerCase()??null});
 }
 if(!mentions.length&&!http_rpc.length&&!rpc.some(x=>x.target||x.kind==='nonliteral_or_unparsed'))return null;
 return {file,blob,category,mentions,rpc,http_rpc};
}
// Bind a separate author-review packet to the current lexical census.
 // A changed source blob, new site, or missing site requires re-review.
export function reconcileNonliteral(files,review){
 assert.equal(review.format,'PR359_CB_A_NONLITERAL_CANDIDATE_SOURCE_REVIEW_V1');
 assert.match(review.reviewed_commit,/^[a-f0-9]{40}$/);
 assert.equal(review.full_caller_closure_approved,false);
 assert.equal(review.global_lock_order_approved,false);
 assert.equal(review.ownership_approved,false);
 assert.deepEqual(review.destructive_allowlist,[]);
 const key=r=>JSON.stringify([r.file,r.blob,r.line]);
 const observed=files.flatMap(f=>f.rpc.filter(r=>r.kind==='nonliteral_or_unparsed').map(r=>({file:f.file,blob:f.blob,line:r.line})));
 const reviewed=new Map();
 for(const r of review.review){
  assert.match(r.blob,/^[a-f0-9]{40}$/);
  assert.ok(Number.isInteger(r.line)&&r.line>0);
  assert.ok(!reviewed.has(key(r)),'duplicate reviewed site');
  assert.ok(Array.isArray(r.targets)&&r.targets.every(n=>/^[a-z0-9_]+$/.test(n)));
  reviewed.set(key(r),r);
 }
 assert.equal(new Set(observed.map(key)).size,observed.length,'duplicate observed site');
 const missing=observed.filter(r=>!reviewed.has(key(r)));
 const stale=[...reviewed.values()].filter(r=>!observed.some(o=>key(o)===key(r)));
 assert.deepEqual(missing,[],'unreviewed or changed nonliteral source sites');
 assert.deepEqual(stale,[],'stale nonliteral review sites');
 return {observed:observed.length,source_bound:observed.length,reviewed_commit:review.reviewed_commit,
  sites:observed.map(r=>({...r,classification:reviewed.get(key(r)).classification,targets:reviewed.get(key(r)).targets})),
  full_caller_closure_approved:false,global_lock_order_approved:false};
}
// The reviewed direct invocation is the disposable restore helper. Reuse its
// exact blob and finite call sites from the separate nonliteral review.
// A separate source-pinned literal is an observer of a normal mounted call,
// not an invocation: it forwards the original input to the bound fetch and
// compares the already requested pathname after the response.
export function reconcileDirectHttp(files,nonliteral){
 const observed=files.flatMap(f=>(f.http_rpc??[]).map(r=>({file:f.file,blob:f.blob,...r})));
 const source='scripts/pr359-cba-independent-restore.sh';
 const definitions=nonliteral.sites.filter(r=>r.file===source&&r.classification==='disposable_python_http_helper_declaration');
 const calls=nonliteral.sites.filter(r=>r.file===source&&r.classification==='disposable_http_literal_union');
 assert.equal(definitions.length,1,'reviewed direct HTTP helper declaration drift');
 const [definition]=definitions;
 const expected={file:definition.file,blob:definition.blob,line:definition.line+4,kind:'constructed_or_unparsed_path',name:null};
 const observer={file:'scripts/pr359-cba-native-repaired-payment-receipt-local.mjs',
  blob:'c1718c5ea8b3d8043fa1fdfa0c98bfcac8b0468b',line:85,kind:'literal_path',name:'powerhub_queue_payment_sms'};
 assert.deepEqual(observed,[expected,observer],'unreviewed or changed direct PostgREST path candidate');
 assert.equal(calls.length,4,'reviewed direct HTTP invocation count drift');
 assert.ok(calls.every(c=>c.blob===definition.blob&&c.line>expected.line),'direct HTTP invocation source drift');
 const targets=unique(calls.flatMap(c=>c.targets));
 assert.deepEqual(targets,[
  'powerhub_cba_deposit_application_correction_approve',
  'powerhub_cba_deposit_receipt_correction_approve',
  'powerhub_cba_deposit_refund_recovery_approve'
 ],'reviewed direct HTTP finite targets drift');
 assert.ok(calls.every(c=>JSON.stringify(unique(c.targets))===JSON.stringify(targets)),'partial direct HTTP invocation review');
 return {observed:observed.length,source_bound:observed.length,sites:[{...expected,
  classification:'disposable_loopback_only',targets,invocation_lines:calls.map(c=>c.line).sort((a,b)=>a-b)},
  {...observer,classification:'disposable_loopback_response_observer',targets:[],observed_targets:[observer.name],invocation_lines:[]}],
  hosted_or_external_coverage_proven:false};
}
export function inventory(ref='HEAD',cwd=process.cwd()){
 assert.ok(ref==='HEAD'||/^[a-f0-9]{40}$/.test(ref));
 const git=args=>execFileSync('git',args,{cwd,encoding:'utf8',maxBuffer:128*1024*1024});
 const sha=git(['rev-parse','--verify',ref+'^{commit}']).trim();
 const source=[];
 for(const [n,pin] of evidencePins){
  const file=dir+n+'-review-20261128.json';
  assert.equal(git(['rev-parse',sha+':'+file]).trim(),pin,'evidence changed: '+file);
  source.push(JSON.parse(git(['cat-file','blob',sha+':'+file])));
 }
 const ids=unique([...source.slice(0,3).flatMap(x=>x.functions.map(f=>f.identity)),...source[3].external_caller_identities]);
 assert.equal(ids.length,88);
 assert.ok(ids.every(x=>/^(public|private)\.[a-z0-9_]+\(/.test(x)));
 const names=unique([...ids.map(x=>x.split('(')[0].split('.')[1]),...writerRoots,...extraRoots,...candidateContracts,...localCorrectionContracts.map(x=>x[0])].flatMap(x=>[x,x.slice(0,63)]));
 const tree=git(['ls-tree','-r','-z',sha]).split('\0').filter(Boolean);
 const blobs=new Map(),excluded=[];
 for(const entry of tree){
  const m=/^([0-7]+) (blob|commit) ([a-f0-9]{40})\t([\s\S]+)$/.exec(entry);
  assert.ok(m,'unexpected tree entry');
  if(m[2]!=='blob'||m[1]==='120000'){excluded.push({file:m[4],mode:m[1]});continue;}
  if(runtimeCategory(m[4]))blobs.set(m[4],m[3]);
 }
 const pattern=[...names,'rpc[[:space:]]*[(<]','/rpc/'].join('|');
 const hits=git(['grep','--no-color','-I','-i','-l','-z','-E','-e',pattern,sha,'--']).split('\0').filter(Boolean);
 const files=[],seen=new Set();
 for(const hit of hits){
  assert.ok(hit.startsWith(sha+':'));
  const file=hit.slice(sha.length+1);
  if(!blobs.has(file))continue;
  assert.ok(!seen.has(file));seen.add(file);
  const row=scanRuntimeFile(file,blobs.get(file),git(['cat-file','blob',sha+':'+file]),names);
  if(row)files.push(row);
 }
 files.sort((a,b)=>a.file.localeCompare(b.file,'en'));
 const expect=[
  ['server/offline-reading-runtime-router.ts','powerhub_cba_reserve_offline_reading_device'],
   ['server/offline-reading-runtime-router.ts','powerhub_mobile_create_field_reading'],
  ['server/powerhub.ts','powerhub_refund_subscriber_security_deposit'],
  ['server/powerhub.ts','powerhub_financial_gl_post_source'],
  ['server/powerhub.ts','powerhub_financial_gl_source_coverage'],
  ['server/powerhub.ts','powerhub_financial_gl_subledger_reconciliation'],
  ['server/powerhub.ts','powerhub_financial_gl_opening_create'],
  ['server/powerhub.ts','powerhub_financial_gl_opening_post'],
  ['server/powerhub.ts','powerhub_financial_gl_opening_void'],
  ['server/powerhub.ts','powerhub_financial_gl_company_movement_audit'],
  ['server/powerhub.ts','powerhub_financial_gl_subledger_document_audit'],
  ['server/powerhub.ts','powerhub_financial_gl_site_statements'],
  ['server/powerhub.ts','powerhub_financial_gl_trial_balance'],
  ['server/powerhub.ts','powerhub_financial_gl_monthly_comparison'],
  ['server/powerhub.ts','powerhub_financial_gl_seed_chart'],
  ['server/powerhub.ts','powerhub_financial_gl_opening_evidence_review'],
  ['server/powerhub.ts','powerhub_financial_gl_tenant_rollup'],
  ['server/powerhub.ts','powerhub_financial_gl_central_pool_check'],
  ['server/powerhub.ts','powerhub_financial_gl_central_policy_preview'],
  ['server/powerhub.ts','powerhub_financial_gl_central_policy_prepare'],
  ['server/powerhub.ts','powerhub_financial_gl_central_policy_approve'],
  ['server/powerhub.ts','powerhub_financial_gl_monthly_trend'],
  ['server/powerhub-maintenance-router.ts','powerhub_maintenance_add_part'],
  ['server/powerhub-inventory-router.ts','powerhub_inventory_record_fuel_fill'],
  ['server/powerhub-inventory-router.ts','powerhub_inventory_record_stock_movement'],
  ['server/powerhub-inventory-router.ts','powerhub_get_inventory_sync_snapshot'],
  ['server/mobile-api.ts','powerhub_cycle_for_reading'],
  ['server/mobile-api.ts','powerhub_get_reading_cycle'],
  ['server/mobile-api.ts','powerhub_mobile_create_single_device_session'],
  ['server/mobile-api.ts','powerhub_mobile_rotate_refresh_session'],
  ['server/mobile-api.ts','powerhub_mobile_create_field_reading'],
  ['server/mobile-delta-service.ts','powerhub_mobile_delta_fence'],
  ['server/mobile-delta-service.ts','powerhub_mobile_subscriber_projection'],
  ['server/powerhub.ts','powerhub_create_payment'],
  ['server/powerhub.ts','powerhub_create_payment_with_discount'],
  ['server/powerhub.ts','powerhub_submit_payment_documentation'],
  ['server/powerhub.ts','powerhub_approve_payment_documentation'],
  ['server/powerhub.ts','powerhub_reject_payment_documentation'],
  ['server/powerhub.ts','powerhub_create_reading_and_issue_invoice'],
  ['server/powerhub.ts','powerhub_create_reading_and_issue_invoice_with_offline_number'],
  ['server/powerhub.ts','powerhub_approve_reading'],
  ['server/powerhub.ts','powerhub_update_pending_reading'],
  ['server/powerhub.ts','powerhub_delete_pending_reading'],
  ['server/powerhub.ts','powerhub_issue_invoice_from_reading'],
  ['server/powerhub.ts','powerhub_payment_documentation_access'],
  ['server/powerhub.ts','powerhub_submit_public_payment_documentation'],
  ['server/powerhub.ts','powerhub_owner_set_payment_documentation'],
  ['server/powerhub.ts','powerhub_payment_receipt_context'],
  ['server/powerhub.ts','powerhub_queue_payment_sms']
 ];
 for(const [file,name] of expect){
  assert.ok(files.find(x=>x.file===file)?.rpc.some(r=>r.kind==='literal'&&r.name===name&&r.target),'missing known RPC candidate: '+file+' '+name);
 }
 const review=JSON.parse(git(['cat-file','blob',sha+':docs/security/pr359-cb-a-nonliteral-candidate-source-review-20261209.json']));
 const nonliteral_source_review=reconcileNonliteral(files,review);
 const direct_http_source_review=reconcileDirectHttp(files,nonliteral_source_review);
 const candidate_coverage=candidateCoverage(files,nonliteral_source_review.sites);
 const internal_sql_edges=bindSqlInternalEdges(candidate_coverage,file=>({blob:git(['rev-parse',sha+':'+file]).trim(),source:git(['cat-file','blob',sha+':'+file])}));
 const local_correction_coverage=localCorrectionCoverage(file=>({blob:git(['rev-parse',sha+':'+file]).trim(),source:git(['cat-file','blob',sha+':'+file])}),files,localCorrectionBlob,localCorrectionApplicationBinding);
 const unbound=candidate_coverage.filter(c=>!c.literal_rpc_calls.length&&!c.source_bound_rpc_calls.length&&!internal_sql_edges.some(e=>e.target===c.name));
 assert.deepEqual(unbound.map(c=>c.name),[],'missing current contract call-site evidence; textual mention alone is insufficient');
 return {format:'PR359_CB_A_RUNTIME_CALLER_INVENTORY_V1',commit:sha,candidate_coverage,local_correction_coverage,internal_sql_edges,nonliteral_source_review,direct_http_source_review,evidence_blobs:evidencePins.map(x=>x[1]),reviewed_function_identities:ids.length,target_names:names,tracked_runtime_candidate_blobs:blobs.size,excluded_tree_entries:excluded,matching_files:files.length,files,
  limitations:['tracked text only; binary, ignored and generated code excluded','lexical mentions and RPC-like calls may include comments, wrappers or non-call text','nonliteral_or_unparsed does not prove a dynamic call target','direct HTTP review covers lexical tracked /rpc/ paths only; no external hosts or generated and split paths certified','no complete AST, SQL construction, network or Android runtime closure','does not prove authorization, tenant isolation or transaction boundaries'],
  full_caller_closure_approved:false,global_lock_order_approved:false,ownership_approved:false,staging_inplace_go:false,production_inplace_go:false,pr359_merge_go:false,destructive_allowlist:[]};
}
if(process.argv[1]&&import.meta.url===pathToFileURL(path.resolve(process.argv[1])).href){
 const args=process.argv.slice(2);assert.ok(args.length===2&&args[0]==='--out','usage: node cb-a-runtime-caller-inventory.mjs --out new-file.json');
 const report=inventory();writeFileSync(args[1],JSON.stringify(report,null,2)+'\n',{flag:'wx',mode:0o600});
 console.log(JSON.stringify({format:report.format,commit:report.commit,reviewed_function_identities:report.reviewed_function_identities,matching_files:report.matching_files,literal_target_candidates:report.files.flatMap(f=>f.rpc).filter(r=>r.target).length,nonliteral_or_unparsed_candidates:report.files.flatMap(f=>f.rpc).filter(r=>r.kind==='nonliteral_or_unparsed').length,nonliteral_source_bound:report.nonliteral_source_review.source_bound,direct_http_source_bound:report.direct_http_source_review.source_bound,full_caller_closure_approved:false}));
}
