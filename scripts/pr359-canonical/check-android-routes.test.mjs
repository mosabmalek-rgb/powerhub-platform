import test from 'node:test';
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {parseRetrofit,parseExpress,compareMobileRoutes,ANDROID_SOURCE_BLOB,androidResponseChecker} from './check-android-routes.mjs';
const kotlin=readFileSync('scripts/pr359-canonical/fixtures/android-field-reading-api.kt','utf8');
const server=readFileSync('server/mobile-api.ts','utf8');
test('pinned 11 Android PR-head Retrofit routes match PowerHub; runtime Delta remains NOT accepted',()=>{
 const report=compareMobileRoutes(kotlin,server,ANDROID_SOURCE_BLOB);
 assert.equal(report.android_head,"a54f299c55a0424a84ff7e4e852e69aad8bcc18b");
 assert.equal(report.android_ci_run,49597581992);
 assert.equal(report.android_pull_request,18);
 assert.equal(report.android_app_code_ci_verified_on_pinned_pr_head,true);
 assert.equal(report.android_app_code_ci_verified_on_merged_source,false);
 assert.equal(report.runtime_call_graph_complete,false);
 assert.equal(report.matched_android_routes,11);
 assert.equal(report.powerhub_server_methods_and_paths,11);
 assert.deepEqual(report.server_only_routes,[]);
 assert.equal(report.android_delta_endpoint_declared,true);
 assert.equal(report.android_delta_end_to_end_verified,false);
 assert.equal(report.android_runtime_http_verified,false);
 assert.equal(report.canonical_baseline_approved,false);
 assert.equal(report.app_owned_approved,false);
});
test('negative: changed Android bytes, removed route, swapped HTTP method and duplicate endpoints fail',()=>{
 assert.throws(()=>compareMobileRoutes(kotlin+' ',server,ANDROID_SOURCE_BLOB),
   /Android Retrofit source drift/);
 const route='app.get("/api/mobile/v1/subscribers"';
 assert.ok(server.includes(route),'expected route marker missing');
 const altered=server.replace(route,'app.post("/api/mobile/v1/subscribers"');
 assert.throws(()=>compareMobileRoutes(kotlin,altered,ANDROID_SOURCE_BLOB),
   /missing or method-mismatched/);
 const fakeDelta=server.replace('app.get("/api/mobile/v1/subscribers/delta"',
  'app.post("/api/mobile/v1/subscribers/delta"');
 assert.throws(()=>compareMobileRoutes(kotlin,fakeDelta,ANDROID_SOURCE_BLOB),
  /missing or method-mismatched/);
 const bad=server+'\napp.get("/api/mobile/v1/auth/me", (_req,_res)=>{});';
 assert.throws(()=>compareMobileRoutes(kotlin,bad,ANDROID_SOURCE_BLOB),
  /duplicate server route/);
});
test('parser only sees explicitly declared Retrofit/Express methods and exact v1 paths',()=>{
 assert.equal(parseRetrofit('@GET("api/mobile/v1/a")\\n').length,1);
 assert.equal(parseRetrofit('// dynamic path\\n').length,0);
 assert.deepEqual(parseExpress('app.get("/api/mobile/v1/a", fn);')[0].path,'/api/mobile/v1/a');
 assert.deepEqual(parseExpress('app.get("/api/web/private", fn);'),[]);
});

test('pinned Android response contract checks nested fields and wire scalar types',()=>{
 const check=androidResponseChecker(kotlin,ANDROID_SOURCE_BLOB);
 const reading={id:15,status:'pending_review',consumptionKwh:'12.500',replayed:false};
 check('MobileReadingResponse',reading);
 check('MobileReadingResponse',{...reading,consumptionKwh:null,additiveServerField:true});
 assert.throws(()=>check('MobileReadingResponse',{...reading,consumptionKwh:12.5}),/consumptionKwh must be String/);
 assert.throws(()=>check('MobileReadingResponse',{...reading,id:1.25}),/id must be a wire-safe Long/);
 assert.throws(()=>check('MobileReadingResponse',{...reading,id:Number.MAX_SAFE_INTEGER+1}),/id must be a wire-safe Long/);
 assert.throws(()=>check('MobileReadingResponse',{...reading,replayed:undefined}),/replayed must be Boolean/);
 const user={id:1,name:null,role:'technician',tenantId:2,branchIds:[3],subscriptionEndsAt:'2030-01-01'};
 check('MobileMeResponse',{user});
 assert.throws(()=>check('MobileMeResponse',{user:{...user,branchIds:['3']}}),/branchIds\[0\] must be a wire-safe Long/);
 assert.throws(()=>check('MobileMeResponse',{user:{...user,role:null}}),/role must be String/);
 assert.throws(()=>check('MobileMeResponse',{user:{...user,subscriptionEndsAt:null}}),/subscriptionEndsAt must be String/);
 assert.throws(()=>check('MobileMeResponse',{}),/user is missing/);
 assert.throws(()=>androidResponseChecker(kotlin+' ',ANDROID_SOURCE_BLOB),/source drift/);
});
