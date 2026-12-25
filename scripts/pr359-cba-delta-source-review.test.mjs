import {createHash} from "node:crypto";
import {test} from "node:test";
import assert from "node:assert/strict";
import {reviewEntries,referenceCategory,scanReferences,reconcileOwnershipObservations,bindArchivedDependencies,bindHistoricalDisposition,compareHistoricalRootAdjacency,combinedHistoricalFrontier,verifyIncomingRelationEdgePayloads} from "./pr359-cba-delta-source-review.mjs";
const f={schema:"public",kind:"function",id:"sample(bigint)"};
const g={schema:"private",kind:"function",id:"private.sample(text)"};
const r={schema:"public",kind:"relation",id:"public.sample_table#r"};
test("classify differences without conflating overloaded identities",()=>{
 const rows=reviewEntries([f],[g],[{...r,changedFields:["catalog_structure_sha256"]}]);
 assert.deepEqual(rows.map(x=>[x.category,x.name]),[["historical_only","sample"],["candidate_only","sample"],["changed","sample_table"]]);
 assert.throws(()=>reviewEntries([f],[f],[]),/duplicate/);
 assert.equal(reviewEntries([{...f,id:'"MixedCase"()'}],[],[])[0].name,null);
});
test("bind exact token references and omit source text and tests",()=>{
 const blob="a".repeat(40);
 const text='sample(sample_table); sample(1);\nSAMPLE(2);\nsample_suffix(); secret_fixture_text';
 const hits=scanReferences("server/a.ts",blob,text,["sample","sample_table"]);
 assert.deepEqual(hits.map(x=>[x.name,x.firstLine,x.lineCount]),[["sample",1,2],["sample_table",1,1]]);
 assert.ok(!JSON.stringify(hits).includes("secret_fixture_text"));
 assert.deepEqual(scanReferences("server/a.test.ts",blob,text,["sample"]),[]);
 assert.equal(referenceCategory("supabase/migrations/a.sql"),"migration");
 assert.equal(referenceCategory("docs/security/pr359-cb-a-runtime-integration-draft-20261207.sql"),"candidate_sql");
});

test("includes executed candidate overlays without accepting arbitrary SQL fixtures",()=>{
 const overlays=[
  ["pr359_cba_historical_acl_hardening_candidate_20261217.sql","cba_offline_reading_device_fences"],
  ["pr359_cba_settlement_guard_lock_candidate_20261218.sql","powerhub_settlement_lock_guard"],
  ["pr359_cba_collector_lock_candidate_20261218.sql","powerhub_create_payment"],
 ];
 for(const [file,name] of overlays){
  const path="supabase/tests/fixtures/"+file;
  assert.equal(referenceCategory(path),"candidate_sql");
  assert.equal(scanReferences(path,"b".repeat(40),"-- other\nSELECT "+name+"()",[name])[0].firstLine,2);
 }
 assert.equal(referenceCategory("supabase/tests/fixtures/pr359_uninstalled_review_trial.sql"),null);
});
test("separates exact owner observations from retirement and dependency approval",()=>{
 const old={...f,owner:"postgres",extension_name:""};
 const changed={...old,directApplicationDependencies:{count:2,sha256:"a".repeat(64)}};
 const added={...r,owner:"postgres",extension_name:"",directApplicationDependencies:{count:0,sha256:"b".repeat(64)}};
 const absent={...g,owner:"postgres",extension_name:""};
 const refs=[{category:"migration"}];
 const rows=[{...f,category:"changed",references:refs},
  {...r,category:"candidate_only",references:refs},{...g,category:"historical_only",references:[]}];
 const result=reconcileOwnershipObservations(rows,[old,absent],[changed,added]);
 assert.deepEqual(result.counts,{total:3,retainedOwnerAndExtension:1,retainedOwnerOrExtensionChanged:0,
  candidateOwnerObserved:1,historicalAbsent:1,candidateWithSourceReference:1,currentDependencyEvidence:2});
 assert.ok(result.entries.every(x=>!x.ownershipApproved&&!x.retirementApproved&&!x.dependencyClosureApproved));
 assert.equal(result.entries[2].directDependencyEvidence,null);
 assert.throws(()=>reconcileOwnershipObservations(rows,[old,absent],[changed,added,absent]),/category/);
 assert.throws(()=>reconcileOwnershipObservations([...rows,rows[0]],[old,absent],[changed,added]),/duplicate/);
 const mismatch=reconcileOwnershipObservations(rows,[old,absent],[{...changed,owner:"other"},added]);
 assert.equal(mismatch.counts.retainedOwnerOrExtensionChanged,1);
});

test("bind archived roots and missing identity-owned pairs without retirement or digest equivalence",()=>{
 const seq={schema:"public",kind:"relation",id:"public.sample_table_id_seq#S"};
 const review=[{...r,category:"historical_only"},{...seq,category:"historical_only"},
  {...f,category:"changed"},{...g,category:"candidate_only"}];
 const entries=[r,seq,f].map(x=>({kind:x.kind,identity:x.id,incoming_edges:1,outgoing_edges:2,
  incoming_sha256:"a".repeat(64),outgoing_sha256:"b".repeat(64)}));
 const archive={format:"PR359_R4_STAGING_ROOT_DEPENDENCY_DIGESTS_V1",root_count:3,unique_root_count:3,entries};
 const sequences={format:"PR359_CB_A_STAGING_SEQUENCE_OWNERSHIP_CATALOG_V1",expected_sequences:1,
  rows:[{sequence_schema:"public",sequence_name:"sample_table_id_seq",owning_table_schema:"public",
   owning_table_name:"sample_table",owning_column_name:"id",ownership_dependency_type:"i"}]};
 const result=bindArchivedDependencies(review,archive,sequences);
 assert.deepEqual(result.counts,{reviewed:4,archivedRootsBound:3,absentRoots:2,absentIdentityPairs:1});
 assert.ok(result.rows.every(x=>!x.comparableWithCurrentDirectDigest&&!x.dependencyClosureApproved));
 assert.equal(result.pairs[0].retirementApproved,false);
 assert.throws(()=>bindArchivedDependencies(review,{...archive,entries:entries.slice(1),root_count:2,unique_root_count:2},sequences),/identity mismatch/);
});

test("archived table group records both identities and refuses evidence drift",()=>{
 const table="public.emergency_requests#r",sequence="public.emergency_requests_id_seq#S";
 const signature="p6_assert_subscription_guard()";
 const binding={rows:[table,sequence,signature,"unknown()"].map(id=>({id,category:"historical_only"})),
  pairs:[{table,sequence,identityOwnershipObserved:true}]};
 const functions={format:"R0 functions inventory v1",objects:[{schema:"public",signature,definition_sha256:"a".repeat(64)}]};
 const relations={format:"R0 relations inventory v1",objects:[{schema:"public",name:"emergency_requests",kind:"r"}]};
 const structures={objects:[...Array.from({length:7},()=>({schema:"public",category:"CONSTRAINT",details:{table:"emergency_requests"}})),
  {schema:"public",category:"INDEX",details:{table:"emergency_requests"}}]};
 const r=bindHistoricalDisposition(binding,functions,relations,structures);
 assert.deepEqual(r.counts,{historicalAbsent:4,reviewed:3,reviewGroups:2,unclassified:1,historicalRetirementApproved:0});
 assert.ok(r.decisions.every(x=>!x.retirementApproved));
 assert.deepEqual(r.unclassified,["unknown()"]);
 assert.throws(()=>bindHistoricalDisposition(binding,functions,relations,{objects:structures.objects.slice(1)}));
 assert.throws(()=>bindHistoricalDisposition({...binding,pairs:[]},functions,relations,structures),/ownership evidence/);
});

test("comparable historical adjacency detects changes outside the original metadata delta",()=>{
 const third={schema:"public",kind:"relation",id:"public.other#r"};
 const row=o=>({kind:o.kind,identity:o.id,incoming_edges:1,outgoing_edges:2,
  managed_incoming:0,managed_outgoing:0,unidentified_incoming:0,unidentified_outgoing:0,
  incoming_sha256:"a".repeat(64),outgoing_sha256:"b".repeat(64)});
 const archive={format:"PR359_R4_STAGING_ROOT_DEPENDENCY_DIGESTS_V1",root_count:3,unique_root_count:3,entries:[row(f),row(r),row(third)]};
 const current=[row(f),{...row(r),incoming_sha256:"c".repeat(64)},row(g)];
 const result=compareHistoricalRootAdjacency(archive,current,[f,r,g],[f,third,g]);
 assert.deepEqual(result.counts,{historical:3,current:3,matched:2,exact:1,changed:1,historicalOnly:1,candidateOnly:1,deltaMatched:1,deltaExact:1,deltaChanged:0,additionalChanged:1});
 assert.equal(result.entries.find(x=>x.id===r.id).inOriginalDelta,false);
 assert.equal(result.releaseAuthorized,false);
 assert.throws(()=>compareHistoricalRootAdjacency(archive,current.slice(1),[f,r,g],[f,third,g]),/coverage/);
 assert.throws(()=>compareHistoricalRootAdjacency(archive,[...current,current[0]],[f,r,g],[f,third,g]),/duplicate/);
});

test("combines metadata and additional dependency-only changes without losing identities or granting approval",()=>{
 const other={schema:"public",kind:"relation",id:"public.other#r"};
 const metadata=[{...f,category:"changed",changedFields:["definition_sha256"]},{...g,category:"candidate_only",changedFields:[]}];
 const adjacency={counts:{additionalChanged:1},entries:[
  {...f,status:"exact_root_adjacency",changedFields:[]},
  {...g,status:"candidate_only"},
  {...other,status:"changed_root_adjacency",changedFields:["incoming_edges","incoming_sha256"]}
 ]};
 const result=combinedHistoricalFrontier(metadata,adjacency,[f,g,other]);
 assert.deepEqual(result.counts,{total:3,metadata:2,additionalDependencyOnly:1,dependencyCountChanged:1,dependencyDigestOnlyChanged:0,metadataOnly:1,historicalOnly:0,candidateOnly:1});
 assert.equal(result.review.find(x=>x.id===other.id).priority,"DEPENDENCY_COUNT_CHANGED");
 assert.ok(result.review.every(x=>!x.dependencyClosureApproved&&!x.ownershipApproved));
 assert.throws(()=>combinedHistoricalFrontier(metadata,{...adjacency,entries:adjacency.entries.slice(1)},[f,g,other]),/missing dependency/);
 assert.throws(()=>combinedHistoricalFrontier(metadata,adjacency,[f,g]),/missing current/);
});

test("catalog payload retains duplicate edges and rejects same-count peer substitution",()=>{
 const edge={dependency:"a",peer_catalog:"pg_class",peer_type:"index",peer_schema:"public",peer_identity:"public.expected",root_subid:0,peer_subid:0};
 const payload=[edge,edge].map(e=>JSON.stringify(e)).join("\n");
 const hash=s=>createHash("sha256").update(s).digest("hex");
 const rows=[{identity:r.id,kind:r.kind,incoming_edges:2,incoming_sha256:hash(payload)},
  {identity:"public.empty#r",kind:"relation",incoming_edges:0,incoming_sha256:hash("")}];
 const input=[{identity:r.id,payload}];
 assert.deepEqual(verifyIncomingRelationEdgePayloads(rows,input).get(r.id),[edge,edge]);
 assert.deepEqual(verifyIncomingRelationEdgePayloads(rows,input).get("public.empty#r"),[]);
 assert.throws(()=>verifyIncomingRelationEdgePayloads(rows,[{identity:r.id,payload:payload.replace("expected","changed")}]),/digest mismatch/);
 assert.throws(()=>verifyIncomingRelationEdgePayloads(rows,[]),/missing incoming members/);
 assert.throws(()=>verifyIncomingRelationEdgePayloads(rows,[...input,...input]),/duplicate/);
});

test("inter-site transfer prelocks the settlement trigger's scopes before its source writes",async()=>{
 const {readFile}=await import("node:fs/promises");
 const [overlay,transfer,trigger]=await Promise.all([
  "supabase/tests/fixtures/pr359_cba_collector_lock_candidate_20261218.sql",
  "supabase/migrations/20261112121946_powerhub_financial_b3101_cross_site_audit_link_safety.sql",
  "supabase/migrations/20261104231115_powerhub_inventory_accounting_treatment.sql"
 ].map(path=>readFile(path,"utf8")));
 const period=overlay.split("$period$")[1];
 const prelocks=overlay.split("$site_locks$")[1];
 const rowOrder=transfer.indexOf("FOR UPDATE",transfer.indexOf("INTO v_to"));
 const sourceWrite=transfer.indexOf("INSERT INTO public.account_transactions");
 assert.ok(rowOrder>=0&&rowOrder<transfer.indexOf(period)&&transfer.indexOf(period)<sourceWrite);
 assert.ok(transfer.indexOf("B310_SITE_ACCOUNT_MAPPING_INVALID")<transfer.indexOf(period));
 assert.match(trigger,/ORDER BY s\.tenant_id,s\.site_id,s\.guard_mode[\s\S]*?'powerhub-financial-settlement-site:'/);
 assert.deepEqual([...prelocks.matchAll(/'powerhub-financial-settlement-site:'\|\|p_tenant_id::text\|\|':'\|\|(least|greatest)\(p_from_site_id,p_to_site_id\)::text,0/g)].map(m=>m[1]),["least","greatest"]);
 assert.match(overlay,/replace\(expected,inter_site_period_anchor,inter_site_transaction_period\|\|\s*inter_site_calendar_locks\|\|inter_site_settlement_locks\|\|inter_site_period_still_current\)/);
 assert.match(overlay,/inter_site_calendar_locks[\s\S]*least\(p_from_site_id,p_to_site_id\)[\s\S]*greatest\(p_from_site_id,p_to_site_id\)/);
 assert.match(overlay,/B310_TRANSFER_PERIOD_CHANGED_WHILE_WAITING/);
});

// This source contract records reviewed lock edges, including conflicts; it
// must not turn a source census into an approval of runtime/global ordering.
test("finance lock source contract retains reverse edges and fails closed on drift",async t=>{
 const {readFile,readdir}=await import("node:fs/promises");
 const root="supabase/migrations/";
 const pins={
  expense:[root+"20260930163000_powerhub_expense_account_linkage.sql","6729af0870dade7bcf551d55c82ddbda9f3482f2dfc5c3a7d2cab433f406cc88"],
  supplier:[root+"20261022183000_powerhub_supplier_return_actor_audit_role_fix.sql","61d38e41919060291fd8e96af7656bd5afd0d1b62fd1f252741cac327462f1e1"],
  payroll:[root+"20261104203839_powerhub_payroll_expense_account_linkage.sql","b6892732c507d3294a507f73c2a6a8f75a1d40435c66d7886616951b36670c4c"],
  d3:[root+"20261114120000_powerhub_financial_d3_source_period_guard.sql","d4698b06dd25323ea93d8a44103a7e58e83674c8ecf657eff06268f685c94043"],
  d4:[root+"20261114130000_powerhub_financial_d4_operational_source_period_guard.sql","a7bda70faf1325edca9a287905eeaa77da2da4832e2c53fb5cb282dbb71df8b3"],
  settlement:[root+"20261104231115_powerhub_inventory_accounting_treatment.sql","9a70701fa907582b5100fafcf17e045e9306a3b709d427d3b155a638f3409380"],
  attachment:[root+"20261104131827_powerhub_financial_settlement_source_write_guard.sql","86f30da92bed02725c18293712be3a4210f6109fa5717138a1f1ea5dc744a72c"],
  b416:[root+"20261112193000_powerhub_financial_b416_supplier_source_correction.sql","cca2387ef152cce7b11ead540f69d840e6d4024fbfd54b336ea3ac67b1ddc835"],
  close:[root+"20261114203000_powerhub_financial_d6_versioned_accrual_fingerprint.sql","dfd656bfc0202a6ecfdec091ea2da49f87cb5610540f051fe22b38210e5e1c7c"],
  supplierDate:[root+"20261021134343_powerhub_supplier_returns_integrated.sql","155a792b4d00e636ea0f26b71cfbc3900e3b57bdaa4e6343ce819984d336b793"],
  expenseDate:[root+"0002_powerhub_operations.sql","a5c2b74b13bddb604fd349fb8845c76174d89dbf6addd4a575b191b4751f7733"],
  overlay:["supabase/tests/fixtures/pr359_cba_collector_lock_candidate_20261218.sql","0bb161a05911a0fe6f28a76e6f27477b2963dfb655c4879bd41e5290ab3c591d"],
 };
 const bind=(text,path,sha)=>{
  assert.equal(createHash("sha256").update(text).digest("hex"),sha,"lock review binding changed: "+path);
  return text.toLowerCase();
 };
 const bodies=Object.fromEntries(await Promise.all(Object.entries(pins).map(async ([id,[path,sha]])=>[id,bind(await readFile(path,"utf8"),path,sha)])));
 assert.throws(()=>bind("unreviewed",...pins.expense),/lock review binding changed/);
 const latest=new Map();
 const roots={powerhub_create_expense_with_account:"expense",powerhub_inventory_return_to_supplier:"supplier",
  powerhub_pay_payroll:"payroll",powerhub_financial_accrual_guard_source_write:"d3",
  powerhub_financial_accrual_guard_d4_sources:"d4",powerhub_financial_accrual_period_lock:"close",
  powerhub_financial_supplier_payment_correction_approve_post:"b416"};
 for(const file of (await readdir(root)).filter(x=>x.endsWith(".sql")).sort()){
  const body=await readFile(root+file,"utf8");
  for(const m of body.matchAll(/create\s+(?:or\s+replace\s+)?function\s+public\.(\w+)\s*\(/gi)){
   if(Object.hasOwn(roots,m[1].toLowerCase()))latest.set(m[1].toLowerCase(),root+file);
  }
 }
 for(const [routine,id] of Object.entries(roots))assert.equal(latest.get(routine),pins[id][0],"unreviewed routine source: "+routine);
 const ordered=(id,...anchors)=>{
  let offset=0;
  for(const text of anchors){
   const at=bodies[id].indexOf(text,offset);
   assert.ok(at>=0,"unreviewed lock anchor: "+id+" / "+text);
   offset=at+text.length;
  }
 };
 ordered("expense","from public.company_accounts","for update;","insert into public.expenses");
 ordered("expenseDate","create table public.expenses","occurred_at timestamptz not null default now()");
 ordered("supplier","if v_refund_amount>0 then","select ca.* into v_account from public.company_accounts ca","for update;",
  "insert into public.supplier_purchase_returns","insert into public.inventory_stock_movements","v_return.returned_at,p_user_id");
 ordered("supplierDate","returned_at timestamptz not null default now()");
 ordered("payroll","from public.company_accounts","for update;","insert into public.expenses","insert into public.account_transactions","update public.payroll_runs set status='paid'");
 ordered("d3","v_month:=to_char((v_event::timestamptz at time zone 'asia/gaza')::date,'yyyy-mm')",
  "'powerhub:accrual-period:'","create trigger d3_accrual_expense_source_guard","before insert or delete or update on public.expenses");
 ordered("d4","v_period:=v_row->>'period'","v_row->>'occurred_at'","'powerhub:accrual-period:'",
  "before insert or update or delete on public.payroll_runs","before insert or update or delete on public.inventory_stock_movements");
 ordered("attachment","before insert or update or delete on public.account_transactions","before insert or update or delete on public.supplier_purchase_returns");
 ordered("settlement","when 'supplier_purchase_returns' then","if new.status='posted' then","'powerhub-financial-settlement-site:'");
 ordered("close","function public.powerhub_financial_accrual_period_lock","'powerhub:accrual-period:'","period=p_period for update;");
 ordered("b416","function public.powerhub_financial_supplier_payment_correction_approve_post",
  "v_current_period:=to_char(clock_timestamp() at time zone 'asia/gaza','yyyy-mm')",
  "'powerhub:accrual-period:'||p_tenant_id||':'||p_site_id||':'||v_current_period",
  "'powerhub:gl-site:'","'powerhub:supplier-correction:'","id=p_correction_id for update;",
  "if c.status='posted' then","return jsonb_build_object","from public.supplier_payments",
  "and site_id=p_site_id for update;","from public.company_accounts",
  "where id=p.company_account_id and tenant_id=p_tenant_id for update;",
  "b416_correction_period_changed_while_waiting","insert into public.account_transactions");
 ordered("overlay","'powerhub_create_expense_with_account'","expected:=regexp_replace(original,raw_pattern,'','i')","inter_site_settlement_locks");
 // Read each installed calendar key anchor in the exact replacement body.
 // This is a static review of scoped rank, not runtime or global approval.
 const postingRank=bodies.overlay.split("replacement constant text := $rank$")[1]?.split("$rank$")[0]??"";
 assert.deepEqual([...postingRank.matchAll(/'powerhub:accrual-period:'\|\|p_tenant_id\|\|':'\|\|(least|greatest)\(v_from_site,v_to_site\)\|\|':'\|\|v_period/g)].map(m=>m[1]),["least","greatest"]);
 assert.ok(postingRank.lastIndexOf("perform pg_advisory_xact_lock")<postingRank.indexOf("if exists(select 1 from public.financial_accrual_period_reviews"));
 assert.match(bodies.overlay,/strpos\(original,anchor\)>=strpos\(original,'''powerhub:gl-site:'''\)/);
 const contract={
  expense:["account","currentPeriod","settlement"],
  supplierCashReturn:["account","settlement","currentPeriod"],
  payroll:["account","currentPeriod","settlement","originalPeriodIfDistinct"],
  periodClose:["targetPeriod","reviewRow"],
  supplierCorrection:["currentPeriod","glSite","correctionKey","reviewRow","paymentRow","account","settlement"],
  unresolved:["external/dynamic callers","live installed trigger/FK graph","Delta publication rank"],
  globalLockOrderApproved:false,
 };
 // These known paths contradict a universal period -> account rank, and
 // both period -> settlement and settlement -> period occur in the cohort.
 assert.deepEqual(Object.entries(contract).filter(([,path])=>Array.isArray(path)&&path[0]==="account").map(([name])=>name),
  ["expense","supplierCashReturn","payroll"]);
 assert.ok(contract.expense.indexOf("currentPeriod")<contract.expense.indexOf("settlement"));
 assert.ok(contract.supplierCashReturn.indexOf("settlement")<contract.supplierCashReturn.indexOf("currentPeriod"));
 // This cycle is in lock classes, not an assertion that every invocation
 // shares an exact key. On a shared site/month the two current-period
 // edges use the very same key families established by the bindings.
 const edge=(path,a,b)=>path.indexOf(a)>=0&&path.indexOf(a)<path.indexOf(b);
 assert.ok(edge(contract.expense,"currentPeriod","settlement"));
 assert.ok(edge(contract.supplierCashReturn,"settlement","currentPeriod"));
 assert.ok(edge(contract.supplierCorrection,"currentPeriod","account"));
 assert.ok(edge(contract.expense,"account","currentPeriod"));
 const classRankConflicts=[
  {classes:["currentPeriod","settlement","currentPeriod"],sources:["expense","supplierCashReturn"]},
  {classes:["account","currentPeriod","account"],sources:["expense","supplierCorrection"],scope:"shared tenant, site, account, and Gaza month; source only"},
 ];
 assert.equal(contract.globalLockOrderApproved,false);
 t.diagnostic(JSON.stringify({...contract,classRankConflicts}));
});

test("finance rank change stays blocked until shared stock and payroll writers are repaired together",async t=>{
 const {readFile}=await import("node:fs/promises");
 const cases=[
  ["supplierReturn","20261022183000_powerhub_supplier_return_actor_audit_role_fix","61d38e41919060291fd8e96af7656bd5afd0d1b62fd1f252741cac327462f1e1",
   /':inventory-stock:'\|\|v_purchase\.warehouse_id::text\|\|':'\|\|v_item_id::text[\s\S]*?insert into public\.supplier_purchase_returns[\s\S]*?insert into public\.inventory_stock_movements/i],
  ["stockMovement","20261021180000_powerhub_inventory_issue_return_cost_reconciliation","41d4af945e1c15c170cce9bd4f6532ed6a6191e82f3bcf2f40d085e6a46835ac",
   /':inventory-stock:'\|\|p_warehouse_id::text\|\|':'\|\|p_item_id::text[\s\S]*?insert into public\.inventory_stock_movements/i],
  ["fuelIssue","20261104215427_powerhub_inventory_fuel_fill_as_issue","0d3c04fa9ee6c298361141db4ce6a8d72a9aa272424f376242625cc6ba3a7e3c",
   /':inventory-stock:'\|\|p_source_warehouse_id::text\|\|':'\|\|p_fuel_item_id::text[\s\S]*?insert into public\.inventory_stock_movements/i],
  ["purchaseReceipt","20261021171000_powerhub_inventory_movement_correction","01ef025075ffefa6f5538908eb8497483cada9fbfc1db05814f0cc5fcf367479",
   /':inventory-stock:'\|\|v_purchase\.warehouse_id::text\|\|':'\|\|v_purchase_line\.item_id::text[\s\S]*?insert into public\.inventory_stock_movements/i],
  ["payrollApproval","20261110141819_powerhub_payroll_disbursed_advance_integrity","99171a78fb30a3f60ca60c00557f0f76ca504633f71996c38b41533b5612bcff",
   /function public\.powerhub_approve_payroll\([\s\S]*?from public\.payroll_runs p[\s\S]*?for update;[\s\S]*?update public\.payroll_runs/i],
 ];
 const observed=[];
 for(const [writer,migration,sha,edge] of cases){
  const body=await readFile("supabase/migrations/"+migration+".sql","utf8");
  assert.equal(createHash("sha256").update(body).digest("hex"),sha,"adjacent writer requires re-review: "+writer);
  assert.match(body,edge,"unbound producer edge: "+writer);
  observed.push(writer);
 }
 const blockers={
  supplierStockPeriodConflict:observed.includes("supplierReturn")&&["stockMovement","fuelIssue","purchaseReceipt"].every(x=>observed.includes(x)),
  payrollRunPeriodConflict:observed.includes("payrollApproval"),
  installedRuntimeCohortVerified:false,
 };
 assert.equal(blockers.supplierStockPeriodConflict,true);
 assert.equal(blockers.payrollRunPeriodConflict,true);
 t.diagnostic(JSON.stringify({observed,blockers,installReady:false,globalLockOrderApproved:false}));
});

test("installed finance lock observer pins exact enabled BEFORE ROW attachments",async()=>{
 const {readFile}=await import("node:fs/promises");
 const sources=await Promise.all([
  "scripts/pr359-cba-collector-lock-race.sh",
  "supabase/migrations/20261114120000_powerhub_financial_d3_source_period_guard.sql",
  "supabase/migrations/20261114130000_powerhub_financial_d4_operational_source_period_guard.sql",
  "supabase/migrations/20261104131827_powerhub_financial_settlement_source_write_guard.sql"
 ].map(path=>readFile(path,"utf8")));
 const [harness,...migrations]=sources;
 const block=harness.split("DO $installed_finance$")[1].split("END $installed_finance$")[0];
 assert.match(harness,/BEGIN READ ONLY;\s+DO \$installed_finance\$/);
 assert.match(block,/t\.tgenabled='O' AND t\.tgtype=31/);
 assert.match(block,/t\.tgfoid=to_regprocedure/);
 assert.match(block,/global_lock_order_approved=false/);
 const checked=[...block.matchAll(/\('([\w]+)','([\w]+)','([\w]+)','powerhub[^']+'\)/g)];
 assert.equal(checked.length,6);
 for(const [,relation,trigger,routine] of checked){
  const migration=migrations.join("\n");
  const attachment=new RegExp(`CREATE TRIGGER ${trigger}\\s+BEFORE [A-Z ]+ ON public\\.${relation}\\s+FOR EACH ROW EXECUTE FUNCTION public\\.${routine}\\(\\)`,"i");
  assert.match(migration,attachment);
 }
});

test("pure calendar planner follows deployed date sources without changing writers",async()=>{
 const {readFile}=await import("node:fs/promises");
 const files=[
  "scripts/pr359-cba-collector-lock-race.sh",
  "supabase/migrations/20261114120000_powerhub_financial_d3_source_period_guard.sql",
  "supabase/migrations/20261114130000_powerhub_financial_d4_operational_source_period_guard.sql",
  "supabase/migrations/20261104231115_powerhub_inventory_accounting_treatment.sql",
  "supabase/migrations/20261022183000_powerhub_supplier_return_actor_audit_role_fix.sql"
 ];
 const [harness,expense,stockAndPayroll,settlement,supplier]=await Promise.all(files.map(x=>readFile(x,"utf8")));
 const plan=harness.split("CREATE FUNCTION pg_temp.cba_calendar_plan")[1].split("END $plan$;")[0];
 assert.match(expense,/v_row->>'occurred_at'[\s\S]*?'Asia\/Gaza'/);
 assert.match(stockAndPayroll,/v_period:=v_row->>'period'[\s\S]*?v_row->>'occurred_at'[\s\S]*?'powerhub:accrual-period:'/);
 assert.match(supplier,/INSERT INTO public.inventory_stock_movements[\s\S]*?v_return.returned_at,p_user_id/i);
 assert.match(settlement,/WHEN 'supplier_purchase_returns' THEN[\s\S]*?'utc_date','event_date',NEW.return_date/);
 assert.match(plan,/p_posted_at AT TIME ZONE 'Asia\/Gaza'/);
 assert.match(plan,/s.tenant_id=p_tenant AND s.id=p_site/);
 assert.match(plan,/p_site=ANY\(p_authorized_sites\)/);
 assert.match(plan,/DISTINCT period[\s\S]*?p_payroll_period/);
 assert.doesNotMatch(plan,/pg_(?:try_)?advisory|\bFOR UPDATE\b|\bUPDATE public\./i);
 const block=harness.split('sql -qAt -v planner_tenant=')[1].split('\nSQL\n')[0];
 assert.match(block,/\nBEGIN;\n/);
 assert.match(block,/END \$test\$;[\s\S]*END \$stock_proof\$;[\s\S]*END \$combined_proof\$;\nROLLBACK;$/);
 assert.match(block,/SELECT DISTINCT scopes.month,scopes.key[\s\S]*ORDER BY scopes.month,scopes.key/);
 assert.match(block,/CBA_COMBINED_PLAN_PARTIAL_OR_ACQUIRED_LOCK/);
 assert.match(block,/ROLLBACK TO SAVEPOINT stock_scope_observation;[\s\S]*?CREATE TRIGGER cba_d3_expense_scope_probe[\s\S]*?CREATE TRIGGER cba_d4_payroll_scope_probe/);
 assert.match(block,/CBA_COMBINED_PLAN_RESTORED_GUARD_KEYS_DIFFER[\s\S]*?COMBINED_RESTORED_GUARD_KEYS_PASS/);
 assert.doesNotMatch(block,/^COMMIT\s*;/im);
});

test("stock period union checks all D4 references and observes installed keys on temporary rows",async()=>{
 const {readFile}=await import("node:fs/promises");
 const [harness,guard]=await Promise.all([
  readFile("scripts/pr359-cba-collector-lock-race.sh","utf8"),
  readFile("supabase/migrations/20261114130000_powerhub_financial_d4_operational_source_period_guard.sql","utf8"),
 ]);
 const plan=harness.split("CREATE FUNCTION pg_temp.cba_stock_period_plan")[1].split("END $stock_plan$;")[0];
 const proof=harness.split("DO $stock_proof$")[1].split("END $stock_proof$;")[0];
 const refs=[...guard.match(/FOREACH v_ref_field IN ARRAY ARRAY\[([^\]]+)\]/)[1].matchAll(/'([^']+)'/g)].map(m=>m[1]);
 const projected=[...plan.match(/FOREACH ref_id IN ARRAY ARRAY\[([^\]]+)\]/)[1].matchAll(/r\.(\w+)/g)].map(m=>m[1]);
 assert.deepEqual(projected,refs);
 assert.match(plan,/m\.tenant_id=p_tenant AND m\.site_id=p_site/);
 assert.match(plan,/SELECT DISTINCT x\.month[\s\S]*ORDER BY m\.month/);
 assert.doesNotMatch(plan,/pg_(?:try_)?advisory|\bFOR UPDATE\b/i);
 assert.match(harness,/BEFORE INSERT ON pg_temp\.inventory_stock_movements\s+FOR EACH ROW EXECUTE FUNCTION public\.powerhub_financial_accrual_guard_d4_sources\(\)/);
 assert.match(proof,/INSERT INTO pg_temp\.inventory_stock_movements/);
 assert.match(proof,/l\.objsubid=1[\s\S]*l\.classid::bigint[\s\S]*l\.objid::bigint/);
 assert.match(proof,/global_order_approved=false/);
});

test("installed advisory namespace inventory is read-only and cannot certify order", async () => {
 const {readFile}=await import("node:fs/promises");
 const s=await readFile("scripts/pr359-cba-collector-lock-race.sh","utf8");
 const stanza=s.match(/BEGIN READ ONLY;(?:(?!BEGIN READ ONLY;)[\s\S])*?DO \$advisory_namespace\$([\s\S]*?)END \$advisory_namespace\$;[\s\S]*?\nROLLBACK;/);
 assert.ok(stanza,"advisory inventory must be inside its read-only transaction");
 const [,body]=stanza;
 assert.match(body,/FROM pg_proc p JOIN pg_namespace/);
 assert.match(body,/regexp_matches\(b\.prosrc/);
 for (const domain of ["account","tenant","invoice","site","unclassified"])
   assert.match(body,new RegExp("'" + domain + "'"));
 assert.match(body,/p_refund_company_account_id/);
 assert.match(body,/global_order_approved=false/);
 assert.doesNotMatch(body,/PERFORM\s+(?:pg_catalog\.)?pg_advisory|EXECUTE\s+|FOR UPDATE/i);
});

test("both supplier reversals retain the scoped row when dropping the raw advisory key", async () => {
 const {readFile}=await import("node:fs/promises");
 const source=await readFile("supabase/migrations/20261112180000_powerhub_financial_b4141_supplier_reversal_replay_guard.sql","utf8");
 assert.equal([...source.matchAll(/pg_advisory_xact_lock\(v_payment\.company_account_id\);\s*select ca\.\* into v_account\s+from public\.company_accounts ca\s+where ca\.tenant_id=p_tenant_id and ca\.id=v_payment\.company_account_id\s+for update;/gi)].length,2);
 const candidate=await readFile("supabase/tests/fixtures/pr359_cba_collector_lock_candidate_20261218.sql","utf8");
 const lane=candidate.split("DO $account_lane$")[1].split("$account_lane$;")[0];
 assert.match(lane,/'powerhub_inventory_reverse_supplier_payment','powerhub_inventory_reverse_supplier_payment_flexible'/);
 assert.match(lane,/v_payment\[\.\]company_account_id/);
 assert.match(lane,/CB_A_ACCOUNT_ROW_SCOPE_DRIFT/);
 assert.match(lane,/metadata_after IS DISTINCT FROM metadata_before/);
});

test("supplier candidate adds D4 after stock locks and before settlement without touching replay", async () => {
 const {readFile}=await import("node:fs/promises");
 const [candidate,harness]=await Promise.all([
  readFile("supabase/tests/fixtures/pr359_cba_collector_lock_candidate_20261218.sql","utf8"),
  readFile("scripts/pr359-cba-collector-lock-race.sh","utf8"),
 ]);
 const lane=candidate.split("DO $supplier_calendar_lane$")[1].split("$supplier_calendar_lane$;")[0];
 assert.match(lane,/strpos\(original,'return;'\)>=strpos\(original,':inventory-stock:'\)/);
 assert.match(lane,/strpos\(original,':inventory-stock:'\)>=strpos\(original,insert_anchor\)/);
 assert.match(lane,/to_char\(\(now\(\) AT TIME ZONE 'Asia\/Gaza'\)::date,'YYYY-MM'\),0\)\);\n\$prelock\$\|\|insert_anchor/);
 assert.match(lane,/v_return\.returned_at is distinct from now\(\)/);
 assert.match(lane,/after_meta IS DISTINCT FROM before_meta/);
 assert.match(harness,/cba_supplier_period_writer[\s\S]*k\.period_key[\s\S]*NOT EXISTS \(SELECT 1 FROM pg_locks held[\s\S]*k\.settlement_key[\s\S]*PR359_CBA_RESTORED_SUPPLIER_CALENDAR_BEFORE_SETTLEMENT_PASS/);
});

test("payroll candidate takes both distinct months in order after existing row locks", async () => {
 const {readFile}=await import("node:fs/promises");
 const [candidate,harness]=await Promise.all([
  readFile("supabase/tests/fixtures/pr359_cba_collector_lock_candidate_20261218.sql","utf8"),
  readFile("scripts/pr359-cba-collector-lock-race.sh","utf8"),
 ]);
 const lane=candidate.split("DO $payroll_calendar_lane$")[1].split("$payroll_calendar_lane$;")[0];
 assert.match(lane,/strpos\(original,'select \* into v_account from public\.company_accounts'\)>=strpos\(original,insert_anchor\)/);
 assert.match(lane,/where a.payroll_run_id=p_payroll_run_id and e.tenant_id=p_tenant_id and e.site_id=p_site_id\s+order by e.id,a.id for update of a,e/);
 assert.match(lane,/expected:=replace\(expected,account_anchor,prelock\|\|account_anchor\)/);
 assert.match(lane,/strpos\(original,allocation_lock\)<=strpos\(original,insert_anchor\)/);
 assert.match(lane,/select distinct months.month_key from \(values \(v_run.period\),[\s\S]*?Asia\/Gaza[\s\S]*?order by months.month_key\s+loop\s+perform pg_advisory_xact_lock/);
 assert.match(lane,/after_meta IS DISTINCT FROM before_meta/);
 assert.match(harness,/cba_payroll_original_writer[\s\S]*k\.original_key[\s\S]*unnest\(ARRAY\[k\.current_key,k\.settlement_key\]\)[\s\S]*PR359_CBA_RESTORED_PAYROLL_MONTHS_BEFORE_SETTLEMENT_PASS/);
});

test("GL transfer readers preserve scoped share locks while prelocking account pairs by ID",async()=>{
 const {readFile}=await import("node:fs/promises");
 const [overlay,race]=await Promise.all([
  readFile("supabase/tests/fixtures/pr359_cba_collector_lock_candidate_20261218.sql","utf8"),
  readFile("scripts/pr359-cba-collector-lock-race.sh","utf8"),
 ]);
 const lane=overlay.split("DO $gl_transfer_account_lane$")[1];
 assert.match(lane,/a\.account_id,incoming\.account_id/);
 assert.match(lane,/v_src\.account_id,v_dst\.account_id/);
 assert.match(lane,/sorted_account\.tenant_id=p_tenant_id AND sorted_account\.id IN \(%s\)[\s\S]*?ORDER BY sorted_account\.id FOR SHARE/);
 assert.match(lane,/extra\|\|lane\.pair[\s\S]*?after_meta IS DISTINCT FROM before_meta/);
 assert.match(race,/cba_gl_pair_plan[\s\S]*?pg_blocking_pids[\s\S]*?FOR UPDATE NOWAIT[\s\S]*?PR359_CBA_RESTORED_GL_TRANSFER_SHARE_ORDER_PASS/);
});

test("supplier correction candidate acquires payment and account before its posting month without dropping guards",async()=>{
 const {readFile}=await import("node:fs/promises");
 const [overlay,race]=await Promise.all([
  readFile("supabase/tests/fixtures/pr359_cba_collector_lock_candidate_20261218.sql","utf8"),
  readFile("scripts/pr359-cba-collector-lock-race.sh","utf8"),
 ]);
 const lane=overlay.split("DO $supplier_correction_approval_lane$")[1];
 assert.match(lane,/FROM public\.supplier_payments[\s\S]*?tenant_id=p_tenant_id AND site_id=p_site_id FOR UPDATE[\s\S]*?FROM public\.company_accounts[\s\S]*?tenant_id=p_tenant_id FOR UPDATE/);
 assert.match(lane,/source_and_account\|\|month_and_gl\|\|readiness_anchor/);
 assert.match(lane,/replay_anchor\|\|replay_lock_prefix\|\|month_and_gl/);
 const replay=lane.split("$replay$")[1];
 assert.match(replay,/approved_by_user_id IS DISTINCT FROM p_approver_id[\s\S]*?B416_CORRECTION_POST_REPLAY_CONFLICT/);
 assert.match(replay,/FROM public\.supplier_payments x\s+WHERE x\.id=c\.payment_id AND x\.tenant_id=p_tenant_id AND x\.site_id=p_site_id\s+FOR SHARE NOWAIT/);
 assert.match(replay,/FROM public\.company_accounts a\s+WHERE a\.id=p\.company_account_id AND a\.tenant_id=p_tenant_id\s+FOR SHARE NOWAIT/);
 assert.match(replay,/EXCEPTION WHEN lock_not_available THEN\s+RAISE EXCEPTION 'B416_POSTED_REPLAY_SOURCE_BUSY' USING ERRCODE='40001'/);
 assert.match(race,/for replay_holder_kind in supplier_payment company_account;[\s\S]*?40001: B416_POSTED_REPLAY_SOURCE_BUSY[\s\S]*?PR359_CBA_RESTORED_B416_POSTED_REPLAY_LOCKED_PARENTS_PASS/);
 assert.match(lane,/B416_MAKER_CANNOT_APPROVE_OWN_CORRECTION[\s\S]*?B416_CORRECTION_PERIOD_CHANGED_WHILE_WAITING[\s\S]*?after_meta IS DISTINCT FROM before_meta/);
 assert.match(race,/where id=p\.company_account_id and tenant_id=p_tenant_id for update;[\s\S]*?'powerhub:accrual-period:','powerhub:gl-site:'[\s\S]*?supplier_correction_account_before_period_candidate=true/);
});

test("purchase receipt candidate prevalidates all lines and takes sorted stock keys before header writes",async()=>{
 const {readFile}=await import("node:fs/promises");
 const [source,overlay,race]=await Promise.all([
  readFile("supabase/migrations/20261021171000_powerhub_inventory_movement_correction.sql","utf8"),
  readFile("supabase/tests/fixtures/pr359_cba_collector_lock_candidate_20261218.sql","utf8"),
  readFile("scripts/pr359-cba-collector-lock-race.sh","utf8"),
 ]);
 const receipt=source.split("create or replace function public.powerhub_inventory_receive_purchase(")[1].split("revoke execute")[0];
 assert.match(receipt,/insert into public\.supplier_purchase_receipts[\s\S]*order by l\.purchase_line_id[\s\S]*':inventory-stock:'/);
 const lane=overlay.split("DO $purchase_receipt_stock_lane$")[1].split("$purchase_receipt_stock_lane$;")[0];
 for(const tag of ['lines','lock']){
  const exact=lane.split('$'+tag+'$')[1];assert.equal(receipt.split(exact).length,2);
 }
 assert.match(lane,/select distinct ids\.item_id[\s\S]*order by ids\.item_id[\s\S]*':inventory-stock:'/);
 assert.match(lane,/replace\(expected,old_lock,''\)[\s\S]*replace\(expected,header_anchor,validation\|\|prelock\|\|header_anchor\)/);
 assert.match(lane,/after_meta IS DISTINCT FROM before_meta/);
 assert.match(race,/receipt_hi_line" -lt "\$receipt_lo_line[\s\S]*pg_blocking_pids[\s\S]*FOR UPDATE NOWAIT[\s\S]*PR359_CBA_RESTORED_RECEIPT_STOCK_BEFORE_DELTA_PASS/);
});

test("promoted inventory ranks are composed and restored without rewriting runtime writers", async () => {
 const {readFile}=await import("node:fs/promises");
 const path="supabase/tests/fixtures/pr359_cba_inventory_rank_candidate_20261220.sql";
 const [sql,compose,runtime,...manifests]=await Promise.all([
   path,"scripts/pr359-cba-compose-local.sh","scripts/pr359-cba-collector-lock-race.sh",
   "scripts/pr359-cba-source-package.mjs","scripts/pr359-cba-finalize-clean-build.mjs"
 ].map(p=>readFile(p,"utf8")));
 assert.equal(referenceCategory(path),"candidate_sql");
 for(const manifest of manifests)assert.ok(manifest.includes(path));
 assert.ok(compose.indexOf("if sql < "+path)>compose.indexOf("pr359_cba_collector_lock_candidate_20261218.sql"));
 assert.match(sql,/^BEGIN;\nDO \$receipt_branch_lane\$/m);
 assert.match(sql,/DO \$stocktake_rank\$[\s\S]*DO \$receipt_stock_rank\$[\s\S]*\nCOMMIT;\s*$/);
 assert.equal([...sql.matchAll(/cron\.launch_active_jobs/g)].length,4);
 assert.match(sql,/DO \$fuel_stock_rank\$[\s\S]*' for update;',';'[\s\S]*chr\(10\)\|\|generator_lock/);
 assert.match(sql,/CB_A_FUEL_STOCK_RANK_D4_SOURCE_DRIFT[\s\S]*chr\(10\)\|\|calendar_lock\|\|chr\(10\)\|\|generator_lock/);
 assert.match(runtime,/FUEL_MAINT_RANK_PASS different_items=true exact_month_wait=true both_start_orders=true no_early_generator_wait=true/);
 assert.match(runtime,/closed_fuel_call[\s\S]*D4_ACCRUAL_SOURCE_PERIOD_LOCKED[\s\S]*RESTORED_MEASURED_FUEL_D6_GUARD_PASS actual_close=true/);
 const fuelMigration = await readFile("supabase/migrations/20261104215427_powerhub_inventory_fuel_fill_as_issue.sql", "utf8");
 assert.match(fuelMigration,/create or replace function public\.powerhub_inventory_record_fuel_fill\([\s\S]*?language plpgsql\s+security definer/);
 assert.match(sql,/DO \$fuel_stock_rank\$[\s\S]*FROM pg_proc p WHERE p\.oid=r AND p\.prosecdef;/);
 assert.match(runtime,/SELECT prosrc INTO STRICT fsrc FROM pg_proc WHERE oid=f AND prosecdef;/);
 assert.match(runtime,/FUEL_STOCK_RANK_PASS installed_candidate=true exact_stock_wait=true/);
 const inventorySchema = await readFile("supabase/migrations/20261021085533_powerhub_inventory_supplier_foundation.sql", "utf8");
 const partSeed = runtime.match(/'CBA-MAINT-RANK','Disposable maintenance filter','([a-z_]+)','([a-z_]+)'/);
 assert.ok(partSeed);
 assert.match(runtime, /:part_item,'adjustment_in',10,3,null,'Maintenance rank','[^']{3,1000}','cba-maint-rank-seed'/);
 for (const [column,value] of [["category",partSeed[1]],["base_unit",partSeed[2]]]) {
   const allowed = inventorySchema.match(new RegExp("check [(]"+column+" in [(]([^)]*)[)]", "i"))?.[1];
   assert.ok(allowed?.split(",").map(x=>x.trim()).includes("'"+value+"'"), "maintenance rank fixture "+column);
 }
 assert.doesNotMatch(runtime,/DO \$(?:stocktake_rank|receipt_stock_rank|receipt_branch_lane|fuel_stock_rank)\$/);
 assert.match(runtime,/RESTORED_PACKAGED_INVENTORY_RANK_INSTALLED_PASS no_test_redefinition=true/);
 assert.match(runtime,/STOCKTAKE_TRANSFER_STOCK_RANK_PASS installed_candidate=true/);
 assert.match(runtime,/RECEIPT_ALL_MODES_STOCK_RANK_PASS installed_candidate=true/);
});

test("hosted legacy preflight fails closed before reporting environment-wide counts",async()=>{
 const {readFile}=await import("node:fs/promises");
 const sql=await readFile("scripts/pr359-cba-a2-hosted-legacy-preflight.sql","utf8");
 const [scope,query]=sql.split("WITH fencing AS (");
 assert.match(scope,/BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;/);
 assert.match(scope,/source_table:=to_regclass\(source_name\)/);
 assert.match(scope,/CB_A_A2_LEGACY_REPORT_SOURCE_UNAVAILABLE/);
 assert.match(scope,/NOT has_table_privilege\(source_table,'SELECT'\) OR row_security_active\(source_table\)/);
 const sources=[...new Set([...query.matchAll(/FROM public\.([a-z_]+)/g)].map(m=>m[1]))].sort();
 const guarded=[...scope.matchAll(/'public\.([a-z_]+)'/g)].map(m=>m[1]).sort();
 assert.deepEqual(guarded,sources);
 assert.match(query,/'cutoverAuthorized',false/);
 assert.match(query,/ROLLBACK;\s*$/);
});
