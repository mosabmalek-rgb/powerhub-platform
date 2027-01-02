// Focused dependency-free test of the quota parser, not full integration approval.
// Node 22+: node --experimental-strip-types scripts/pr359-quota-v2-local-check.mjs
import assert from 'node:assert/strict';
import {parseSubscriberQuotaSummary as parse, countTenantSubscriberUsage as count} from '../server/tenant-subscriber-usage.ts';
let checks=0;
for(const source of ['unlimited','manual','catalog_and_approved_addons']) for(const eligible of [false,true]) for(const enabled of [false,true]) for(const n of [0,1,5,6,25001]) for(const l of (source==='unlimited'?[null]:[0,1,5,25000])) {
 const remaining=l===null?null:Math.max(0,l-n),can_create=eligible&&enabled&&(l===null||n<l);
 const row={eligible,enabled,current_count:String(n),quota_limit:l,remaining,limit_source:source,can_create};
 const x=parse([row]); assert.equal(x.currentCount,n); assert.equal(x.limit,l); assert.equal(x.remaining,remaining); assert.equal(x.canCreate,can_create); checks++;
 assert.throws(()=>parse([{...row,can_create:!can_create}])); checks++;
}
const row={eligible:true,enabled:true,current_count:'5',quota_limit:5,remaining:0,limit_source:'manual',can_create:false};
for(const data of [[],[row,row],[{...row,quota_limit:null}],[{...row,remaining:1}],[{...row,can_create:true}],[{...row,current_count:'9007199254740992'}],[{...row,enabled:'true'}]]) {assert.throws(()=>parse(data));checks++}
let active=0,peak=0;const result=await count([...Array.from({length:19},(_,i)=>i+1),1],async id=>{active++;peak=Math.max(peak,active);await Promise.resolve();active--;return {count:id,error:null}}); assert.equal(peak,8);assert.equal(result.size,19);checks+=2;
console.log(JSON.stringify({checks,peak,pass:true}));
