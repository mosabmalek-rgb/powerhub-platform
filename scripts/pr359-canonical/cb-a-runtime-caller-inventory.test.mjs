import assert from 'node:assert/strict';
import {test} from 'node:test';
import {runtimeCategory,scanRuntimeFile,candidateContracts,candidateCoverage,reconcileNonliteral,reconcileDirectHttp,bindSqlInternalEdges,localCorrectionCoverage,localCorrectionContracts} from './cb-a-runtime-caller-inventory.mjs';
const blob='a'.repeat(40);
const names=['powerhub_inventory_record_fuel_fill','powerhub_maintenance_add_part'];
test('runtime source classification excludes review evidence, migrations, tests and fixtures',()=>{
 for(const p of ['docs/a.json','supabase/migrations/a.sql','server/a.test.ts','supabase/tests/a.sql','scripts/pr359-canonical/a.mjs','client/fixtures/a.ts'])assert.equal(runtimeCategory(p),null);
 assert.equal(runtimeCategory('server/router.ts'),'server');
 assert.equal(runtimeCategory('supabase/functions/foo/index.ts'),'edge_function');
});
test('captures known literal RPCs, generic wrappers and nonliteral calls with exact line provenance',()=>{
 const src=[
  'db.rpc("powerhub_inventory_record_fuel_fill", args);',
  'rpc<Result[]>(\n  "powerhub_maintenance_add_part", args);',
  'db.rpc(name, args);',
  'const lookalike = "powerhub_maintenance_add_part_extra";',
  'const secret = "fixture-secret-not-for-output";'
 ].join('\n');
 const r=scanRuntimeFile('server/router.ts',blob,src,names);
 assert.deepEqual(r.mentions,[{line:1,names:[names[0]]},{line:3,names:[names[1]]}]);
 assert.deepEqual(r.rpc,[{line:1,kind:'literal',name:names[0],target:true},{line:2,kind:'literal',name:names[1],target:true},{line:4,kind:'nonliteral_or_unparsed',name:null,target:false}]);
 assert.ok(!JSON.stringify(r).includes('fixture-secret'));
});
test('retains nonliteral-only files but rejects lookalike names and audit-only source',()=>{
 assert.equal(scanRuntimeFile('server/a.ts',blob,'const a = "powerhub_maintenance_add_part_suffix";',names),null);
 assert.equal(scanRuntimeFile('docs/a.md',blob,'rpc("powerhub_maintenance_add_part", args)',names),null);
 const r=scanRuntimeFile('server/dynamic.ts',blob,'db.rpc(operationName, args);',names);
 assert.equal(r.rpc[0].kind,'nonliteral_or_unparsed');
 assert.equal(r.mentions.length,0);
});

test('current candidate contracts distinguish literal calls from references',()=>{
 const names=[...candidateContracts];
 const rows=[
 scanRuntimeFile('server/a.ts',blob,'db.rpc("powerhub_payment_completion_page_v2", args);\nconst name = "powerhub_create_subscriber";\ndb.rpc(name, args);',names),
 scanRuntimeFile('server/b.ts',blob,'db.rpc("powerhub_queue_automation_page_v2", args);',names)
 ];
 const coverage=candidateCoverage(rows);
 assert.equal(coverage.length,59);
 assert.equal(new Set(coverage.map(c=>c.name)).size,59);
 assert.ok(coverage.some(c=>c.name==='powerhub_subscriber_creation_page_v2'));
 for(const name of ['powerhub_record_security_deposit_receipt','powerhub_financial_gl_correction_readiness','powerhub_financial_gl_reversal_source_proof'])
  assert.ok(coverage.some(c=>c.name===name));
 for(const name of ["powerhub_update_pending_reading","powerhub_delete_pending_reading","powerhub_issue_invoice_from_reading","powerhub_payment_documentation_access","powerhub_submit_public_payment_documentation","powerhub_owner_set_payment_documentation","powerhub_payment_receipt_context","powerhub_queue_payment_sms"]) assert.ok(coverage.some(c=>c.name===name));
 for(const name of ["powerhub_create_payment","powerhub_create_payment_with_discount","powerhub_submit_payment_documentation","powerhub_approve_payment_documentation","powerhub_reject_payment_documentation","powerhub_create_reading_and_issue_invoice","powerhub_create_reading_and_issue_invoice_with_offline_number","powerhub_approve_reading"]) assert.ok(coverage.some(c=>c.name===name));
 for(const name of ['powerhub_refund_subscriber_security_deposit','powerhub_financial_gl_post_source','powerhub_financial_gl_source_coverage','powerhub_financial_gl_subledger_reconciliation'])
  assert.ok(coverage.some(c=>c.name===name));
 for(const name of ['powerhub_cycle_for_reading','powerhub_get_reading_cycle','powerhub_mobile_create_single_device_session','powerhub_mobile_rotate_refresh_session','powerhub_mobile_create_field_reading','powerhub_mobile_delta_fence','powerhub_mobile_subscriber_projection'])
  assert.ok(coverage.some(c=>c.name===name));
 for(const name of ["powerhub_financial_gl_seed_chart","powerhub_financial_gl_opening_evidence_review","powerhub_financial_gl_tenant_rollup","powerhub_financial_gl_central_pool_check","powerhub_financial_gl_central_policy_preview","powerhub_financial_gl_central_policy_prepare","powerhub_financial_gl_central_policy_approve","powerhub_financial_gl_monthly_trend"]) assert.ok(coverage.some(c=>c.name===name));
 assert.deepEqual(coverage.find(c=>c.name==='powerhub_create_subscriber').mention_files,['server/a.ts']);
 assert.deepEqual(coverage.find(c=>c.name==='powerhub_create_subscriber').literal_rpc_calls,[]);
 assert.deepEqual(coverage.find(c=>c.name==='powerhub_payment_completion_page_v2').literal_rpc_calls,[{file:'server/a.ts',line:1}]);
 assert.deepEqual(coverage.find(c=>c.name==='powerhub_queue_automation_page_v2').literal_rpc_calls,[{file:'server/b.ts',line:1}]);
 assert.deepEqual(coverage.find(c=>c.name==='powerhub_touch_unified_automation_run_v2').mention_files,[]);
});

test('binds nonliteral review to exact sites and refuses drift, missing and extra entries',()=>{
 const files=[scanRuntimeFile('server/a.ts',blob,'db.rpc(name, args);',names)];
 const packet={format:'PR359_CB_A_NONLITERAL_CANDIDATE_SOURCE_REVIEW_V1',reviewed_commit:'b'.repeat(40),
  full_caller_closure_approved:false,global_lock_order_approved:false,ownership_approved:false,destructive_allowlist:[],
  review:[{file:'server/a.ts',blob,line:1,classification:'local_literal_union',targets:[names[0]]}]};
 assert.equal(reconcileNonliteral(files,packet).source_bound,1);
 assert.throws(()=>reconcileNonliteral([{...files[0],blob:'c'.repeat(40)}],packet),/unreviewed/);
 assert.throws(()=>reconcileNonliteral([],packet),/stale/);
 assert.throws(()=>reconcileNonliteral(files,{...packet,review:[]}),/unreviewed/);
 assert.throws(()=>reconcileNonliteral(files,{...packet,review:[...packet.review,...packet.review]}),/duplicate reviewed/);
 assert.throws(()=>reconcileNonliteral(files,{...packet,full_caller_closure_approved:true}));
});


test('internal SQL requires exact caller source and a real application entrypoint',()=>{
 const edge={target:'powerhub_leaf',caller:'powerhub_parent',file:'supabase/migrations/test.sql',blob,expectedCalls:1};
 const coverage=[{name:edge.target,literal_rpc_calls:[],source_bound_rpc_calls:[]},{name:edge.caller,literal_rpc_calls:[{file:'server/a.ts',line:1}],source_bound_rpc_calls:[]}];
 const source='CREATE OR REPLACE FUNCTION public.powerhub_parent() RETURNS void AS $$ BEGIN PERFORM public.powerhub_leaf(); END; $$ LANGUAGE plpgsql;';
 const read=()=>({blob,source});
 assert.equal(bindSqlInternalEdges(coverage,read,[edge])[0].classification,'source_bound_internal_sql');
 assert.throws(()=>bindSqlInternalEdges(coverage,()=>({blob:'b'.repeat(40),source}),[edge]),/source drift/);
 assert.throws(()=>bindSqlInternalEdges(coverage,()=>({blob,source:source.replace('PERFORM public.powerhub_leaf();','NULL;')}),[edge]),/call count drift/);
 assert.throws(()=>bindSqlInternalEdges([coverage[0],{...coverage[1],literal_rpc_calls:[]}],read,[edge]),/lacks application entrypoint/);
});

test('local correction contracts remain separate from application closure and detect source drift',()=>{
 const source=localCorrectionContracts.map(([name,targets])=>'CREATE FUNCTION public.'+name+'() RETURNS void AS $$ BEGIN '+targets.map(t=>'PERFORM public.'+t+'();').join(' ')+' END; $$ LANGUAGE plpgsql;').join('\n');
 const read=()=>({blob,source});
 const rows=localCorrectionCoverage(read,[],blob);
 assert.equal(rows.length,11);
 assert.ok(rows.every(r=>r.application_binding==='PENDING'&&r.installed_body_verification_required));
 const withGrants=source.replace('END; $ LANGUAGE plpgsql;','END; $ LANGUAGE plpgsql;\nGRANT EXECUTE ON FUNCTION public.powerhub_cba_deposit_unused_receipt_source() TO service_role;');
 assert.deepEqual(localCorrectionCoverage(()=>({blob,source:withGrants}),[],blob),rows);
 const withTrailingSignature=source.replace('PERFORM public.powerhub_refund_subscriber_security_deposit();','NULL;').replace('CREATE FUNCTION public.powerhub_cba_deposit_refund_recovery_request','GRANT EXECUTE ON FUNCTION public.powerhub_refund_subscriber_security_deposit() TO service_role;\nCREATE FUNCTION public.powerhub_cba_deposit_refund_recovery_request');
 assert.throws(()=>localCorrectionCoverage(()=>({blob,source:withTrailingSignature}),[],blob),/missing local correction dependency/);
 assert.throws(()=>localCorrectionCoverage(read,[],'b'.repeat(40)),/source drift/);
 assert.throws(()=>localCorrectionCoverage(()=>({blob,source:source.replace('PERFORM public.powerhub_refund_subscriber_security_deposit();','NULL;')}),[],blob),/missing local correction dependency/);
 const runtime=scanRuntimeFile('server/a.ts',blob,'db.rpc("powerhub_cba_deposit_receipt_correction_approve", args);',localCorrectionContracts.map(x=>x[0]));
 assert.throws(()=>localCorrectionCoverage(read,[runtime],blob),/runtime caller/);
 const binding={file:'server/a.ts',blob,targets:['powerhub_cba_deposit_receipt_correction_approve']};
 const bound=localCorrectionCoverage(read,[runtime],blob,binding);
 assert.equal(bound.find(x=>x.name===binding.targets[0]).application_binding,'LOCAL_ONLY_SOURCE_BOUND');
 assert.throws(()=>localCorrectionCoverage(read,[],blob,binding),/call count drift/);
 assert.throws(()=>localCorrectionCoverage(read,[runtime],blob,{...binding,blob:'c'.repeat(40)}),/source drift/);
});


test('direct RPC URLs are captured independently of SDK calls without URL or credential output',()=>{
 const src=[
  'fetch("https://example.invalid/rest/v1/rpc/powerhub_unknown?token=synthetic");',
  'const path = base + "/rpc/" + functionName;',
  'fetch(`/rest/v1/rpc/${endpoint}`);',
  'fetch("/routing/rpc-not-an-endpoint");',
  'fetch("/rpc/prefix" + suffix);'
 ].join('\n');
 const result=scanRuntimeFile('server/direct.ts',blob,src,names);
 assert.deepEqual(result.rpc,[]);
 assert.deepEqual(result.http_rpc,[
  {line:1,kind:'literal_path',name:'powerhub_unknown'},
  {line:2,kind:'constructed_or_unparsed_path',name:null},
  {line:3,kind:'constructed_or_unparsed_path',name:null},
  {line:5,kind:'literal_path',name:'prefix'}
 ]);
 assert.doesNotMatch(JSON.stringify(result),/synthetic|example.invalid/);
});

test('reviewed direct HTTP invocation and response observer are separately source-bound',()=>{
 const file='scripts/pr359-cba-independent-restore.sh';
 const targets=['application_correction','receipt_correction','refund_recovery'].map(f=>'powerhub_cba_deposit_'+f+'_approve');
 const calls=[21,23,25,27].map(line=>({file,blob,line,targets,classification:'disposable_http_literal_union'}));
 const sites=[{file,blob,line:1,classification:'disposable_python_http_helper_declaration'},...calls];
 const known={file,blob,http_rpc:[{line:5,kind:'constructed_or_unparsed_path',name:null}]};
 const observer={file:'scripts/pr359-cba-native-repaired-payment-receipt-local.mjs',
  blob:'407a21c2cea78108f2ff3820f00d58cad8ac1b41',
  http_rpc:[{line:85,kind:'literal_path',name:'powerhub_queue_payment_sms'}]};
 const reconciled=reconcileDirectHttp([known,observer],{sites});
 assert.equal(reconciled.source_bound,2);
 assert.equal(reconciled.sites[0].invocation_lines.length,4);
 assert.deepEqual(reconciled.sites[1],{file:observer.file,blob:observer.blob,...observer.http_rpc[0],
  classification:'disposable_loopback_response_observer',targets:[],observed_targets:['powerhub_queue_payment_sms'],invocation_lines:[]});
 assert.equal(reconciled.hosted_or_external_coverage_proven,false);
 assert.throws(()=>reconcileDirectHttp([known],{sites}),/direct PostgREST path/);
 assert.throws(()=>reconcileDirectHttp([observer],{sites}),/direct PostgREST path/);
 assert.throws(()=>reconcileDirectHttp([known,observer,{...known,file:'server/new.ts'}],{sites}),/direct PostgREST path/);
 assert.throws(()=>reconcileDirectHttp([{...known,blob:'b'.repeat(40)},observer],{sites}),/direct PostgREST path/);
 assert.throws(()=>reconcileDirectHttp([known,{...observer,blob:'c'.repeat(40)}],{sites}),/direct PostgREST path/);
 assert.throws(()=>reconcileDirectHttp([known,{...observer,http_rpc:[{...observer.http_rpc[0],line:86}]}],{sites}),/direct PostgREST path/);
 assert.throws(()=>reconcileDirectHttp([known,observer],{sites:sites.slice(0,-1)}),/invocation count drift/);
 assert.throws(()=>reconcileDirectHttp([known,observer],{sites:[...sites.slice(0,-1),{...calls[3],targets:targets.slice(0,1)}]}),/partial/);
});


test('censuses bracket and optional SDK calls without ignoring dynamic targets',()=>{
 const src=[
  `db["rpc"]("${names[0]}", args);`,
  `db?.['rpc']?.("${names[0]}", args);`,
  'db.rpc?.(destination, args);',
  'db["rpc"](computedName, args);',
  'db["unrelated"]?.(destination);',
 ].join('\n');
 const observed=scanRuntimeFile('server/a.ts',blob,src,names).rpc;
 assert.deepEqual(observed,[1,2,3,4].map(line=>({
  line,kind:line<3?'literal':'nonliteral_or_unparsed',name:line<3?names[0]:null,target:line<3
 })));
});
