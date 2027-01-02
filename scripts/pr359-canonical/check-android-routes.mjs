import assert from 'node:assert/strict';
import {createHash} from 'node:crypto';
import {readFileSync,writeFileSync} from 'node:fs';
import {pathToFileURL} from 'node:url';
import path from 'node:path';

// Pinned, reviewed source snapshot of the Android Retrofit declarations.
// This is path/method-only verification, NOT HTTP payload, auth or behavior.
const ANDROID_SOURCE='scripts/pr359-canonical/fixtures/android-field-reading-api.kt';
export const ANDROID_SOURCE_BLOB='8a4da94bfabe14839f1cce9aec60cf06879479d6';
export const ANDROID_HEAD='a54f299c55a0424a84ff7e4e852e69aad8bcc18b';
export const ANDROID_CI_RUN=49597581992;
export const ANDROID_PR=18;
export const SERVER_DELTA='/api/mobile/v1/subscribers/delta';
const hashGitBlob=b=>createHash('sha1').update('blob '+b.length+'\0').update(b).digest('hex');
// Restrict this checker to the pinned Retrofit DTO grammar. Do not infer
// Gson behavior, application logic, or deployed compatibility from JSON shape.
export function androidResponseChecker(source, expectedBlob) {
 assert.equal(hashGitBlob(Buffer.from(source,'utf8')),expectedBlob,'unreviewed Android Retrofit source drift');
 const classes=new Map();
 for(const m of source.matchAll(/\bdata class (\w+)\s*\(([^()]*)\)/g)){
  assert.ok(!classes.has(m[1]),'duplicate Android DTO '+m[1]);
  const fields=m[2].split(',').map(field=>{
   const part=field.trim().match(/^val (\w+): (\w+(?:<\w+>)?)(\?)?(?:\s*=\s*(null|true|false|[0-9]+))?$/);
   assert.ok(part,'unsupported Android DTO syntax in '+m[1]);
   return {name:part[1],type:part[2],nullable:!!part[3],defaulted:!!part[4]};
  });
  assert.equal(new Set(fields.map(f=>f.name)).size,fields.length,'duplicate Android DTO field');
  classes.set(m[1],fields);
 }
 function check(type,value,at){
  const list=type.match(/^List<(\w+)>$/);
  if(list){
   assert.ok(Array.isArray(value),at+' must be an array');
   return value.forEach((item,i)=>check(list[1],item,at+'['+i+']'));
  }
  if(type==='String'||type==='Boolean'){
   assert.ok(typeof value===type.toLowerCase(),at+' must be '+type);
   return;
  }
  if(type==='Int'||type==='Long'){
   assert.ok(Number.isSafeInteger(value) && (type!=='Int'||Math.abs(value+(value<0?1:0))<=2147483647),at+' must be a wire-safe '+type);
   return;
  }
  if(type==='Double'){
   assert.ok(Number.isFinite(value),at+' must be a finite Double');return;
  }
  const fields=classes.get(type);
  assert.ok(fields,'unrecognized Android DTO '+type);
  assert.ok(value&&typeof value==='object'&&!Array.isArray(value),at+' must be an object');
  for(const f of fields){
   const loc=at+'.'+f.name;
   if(!Object.hasOwn(value,f.name)){assert.ok(f.defaulted||f.nullable,loc+' is missing');continue;}
   if(value[f.name]===null&&f.nullable)continue;
   check(f.type,value[f.name],loc);
  }
 }
 return (type,value)=>check(type,value,type);
}
function uniqueRoutes(matches,kind){
 const entries=new Map();
 for(const x of matches){
  assert.ok(x.method && x.path,'invalid '+kind+' endpoint');
  const key=x.method+' '+x.path;
  assert.ok(!entries.has(key),'duplicate '+kind+' route: '+key);
  entries.set(key,x);
 }
 return [...entries.values()].sort((a,b)=>(a.method+' '+a.path).localeCompare(b.method+' '+b.path,'en'));
}
export function parseRetrofit(source){
 assert.equal(typeof source,'string');
 const found=[];
 for(const match of source.matchAll(/@(GET|POST|PUT|PATCH|DELETE)\s*\(\s*"([^"]+)"\s*\)/g)){
  assert.ok(match[2].startsWith('api/mobile/v1/'),'out-of-scope Android API path');
  found.push({method:match[1],path:'/'+match[2],line:source.slice(0,match.index).split('\n').length});
 }
 return uniqueRoutes(found,'Android');
}
export function parseExpress(source){
 assert.equal(typeof source,'string');
 const found=[];
 for(const match of source.matchAll(/\bapp\.(get|post|put|patch|delete)\s*\(\s*"(\/api\/mobile\/v1\/[^"]+)"/g)){
  found.push({method:match[1].toUpperCase(),path:match[2],line:source.slice(0,match.index).split('\n').length});
 }
 return uniqueRoutes(found,'server');
}
export function compareMobileRoutes(androidSource,serverSource,expectedAndroidBlob){
 assert.equal(hashGitBlob(Buffer.from(androidSource,'utf8')),expectedAndroidBlob,
  'unreviewed Android Retrofit source drift');
 const android=parseRetrofit(androidSource);
 const server=parseExpress(serverSource);
 assert.equal(android.length,11,'Android API route count changed; review snapshot');
 assert.equal(server.length,11,'server API route count changed; review full contract');
 const serverMap=new Map(server.map(x=>[x.method+' '+x.path,x]));
 const androidMap=new Map(android.map(x=>[x.method+' '+x.path,x]));
 const missing=android.filter(x=>!serverMap.has(x.method+' '+x.path));
 assert.deepEqual(missing,[],'Android routes missing or method-mismatched on PowerHub server');
 const serverOnly=server.filter(x=>!androidMap.has(x.method+' '+x.path));
 assert.deepEqual(serverOnly,[],'unexpected server-only endpoints; review contract');
 assert.ok(serverMap.has('GET '+SERVER_DELTA));
 assert.ok(androidMap.has('GET /api/mobile/v1/subscribers'));
 assert.ok(androidMap.has('GET '+SERVER_DELTA),'pinned Android source must declare the E51 Delta route');
 const paths=android.map(x=>x.path);
 assert.ok(paths.every(x=>x.startsWith('/api/mobile/v1/')));
 return {
  format:'PR359_CB_A_ANDROID_SERVER_ROUTE_CONTRACT_V1',
  android_repo:'mosabmalek-rgb/app-power-',android_head:ANDROID_HEAD,
  android_field_reading_api_git_blob_sha:expectedAndroidBlob,
  android_methods_and_paths_verified:android.length,
  powerhub_server_methods_and_paths:server.length,
  matched_android_routes:android.length,
  server_only_routes:serverOnly.map(({method,path,line})=>({method,path,server_line:line})),
  android_legacy_subscriber_fallback_declared:true,
  server_delta_endpoint_exists:true,
  android_delta_endpoint_declared:true,
  android_delta_end_to_end_verified:false,
  android_payload_and_error_contracts_verified:false,
  android_runtime_http_verified:false,
  android_pull_request:ANDROID_PR,
  android_ci_run:ANDROID_CI_RUN,
  android_app_code_ci_verified_on_pinned_pr_head:true,
  android_app_code_ci_verified_on_merged_source:false,
  runtime_call_graph_complete:false,
  app_owned_approved:false,canonical_baseline_approved:false,
  staging_inplace_go:false,production_inplace_go:false,pr359_merge_go:false,
  reviewed_android_routes:android,server_routes:server
 };
}
if(process.argv[1]&&import.meta.url===pathToFileURL(path.resolve(process.argv[1])).href){
 const args=process.argv.slice(2);
 assert.ok(args.length===0||(args.length===2&&args[0]==='--out'),
  'Usage: check-android-routes.mjs [--out file.json]');
 const android=readFileSync(ANDROID_SOURCE,'utf8');
 const server=readFileSync('server/mobile-api.ts','utf8');
 const result=compareMobileRoutes(android,server,ANDROID_SOURCE_BLOB);
 if(args.length)writeFileSync(args[1],JSON.stringify(result,null,2)+'\n');
 console.log(JSON.stringify({
  format:result.format,android_head:result.android_head,android_ci_run:result.android_ci_run,
  android_routes:result.android_methods_and_paths_verified,
  matched:result.matched_android_routes,server_only:result.server_only_routes.map(x=>x.path),
  android_delta_implemented:result.android_delta_endpoint_declared,
  delta_accepted:result.android_delta_end_to_end_verified,
  canonical_baseline_approved:result.canonical_baseline_approved
 }));
}
