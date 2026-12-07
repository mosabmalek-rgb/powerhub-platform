import assert from 'node:assert/strict';
import {execFileSync} from 'node:child_process';
import {writeFileSync} from 'node:fs';
import {pathToFileURL} from 'node:url';
import path from 'node:path';

// Lexical source evidence for payment lifecycle review, not a live catalog,
// exhaustive writer proof, or authorization to change the event watermark.
const roots = [
 ['payment_relation','(^|[^a-z0-9_$])payments([^a-z0-9_$]|$)'],
 ['payment_function','powerhub_[a-z0-9_]*payment[a-z0-9_]*'],
 ['payment_event','(^|[^a-z0-9_$])payment_received([^a-z0-9_$]|$)'],
 ['payment_clock','(^|[^a-z0-9_$])paid_at([^a-z0-9_$]|$)'],
 ['payment_status','(^|[^a-z0-9_$])payment_status([^a-z0-9_$]|$)'],
];
const expressions=roots.map(([name,source])=>[name,new RegExp(source,'i')]);
const context=[
 ['status_literal',/\b(?:pending|completed|cancelled|refunded)\b/i],
 ['completion_clock',/\bcompleted_at\b/i],
 ['creation_clock',/\bcreated_at\b/i],
 ['update_clock',/\bupdated_at\b/i],
 ['write_verb',/\b(?:insert|update|upsert|delete|merge)\b/i],
 ['trigger_reference',/\btrigger\b/i],
];
export function classifyPaymentSource(file){
 if (/^(docs\/|.*\.(?:md|mdx|txt)$)/i.test(file)) return 'documentation';
 if (/^supabase\/tests\//i.test(file)||/(?:^|\/)(?:fixtures?|__tests__|__mocks__)(?:\/|$)|\.(?:test|spec|contract)\.[^.]+$/i.test(file)) return 'test_or_fixture';
 if (/^supabase\/migrations\/.*\.sql$/i.test(file)) return 'migration_history';
 if (/^scripts\/pr359-canonical\//.test(file)) return 'review_tooling';
 if (/^(?:scripts\/|\.github\/)/.test(file)) return 'automation_or_script';
 return 'other_tracked_source';
}
export function scanPaymentSource(file,blob,source){
 assert.match(blob,/^[a-f0-9]{40}$/);
 const lines=source.split(/\r?\n/);
 const matches=[];
 for(let i=0;i<lines.length;i++){
  const references=expressions.filter(([,re])=>re.test(lines[i])).map(([name])=>name);
  if(!references.length)continue;
  const nearby=lines.slice(Math.max(0,i-2),Math.min(lines.length,i+3)).join('\n');
  const context_signals=context.filter(([,re])=>re.test(nearby)).map(([name])=>name);
  matches.push({line:i+1,references,context_signals});
 }
 if(!matches.length)return null;
 return {file,blob,category:classifyPaymentSource(file),matches};
}
export function inventoryPaymentLifecycle(ref='HEAD',cwd=process.cwd()){
 assert.ok(ref==='HEAD'||/^[a-f0-9]{40}$/.test(ref),'use HEAD or an exact commit');
 const git=args=>execFileSync('git',args,{cwd,encoding:'utf8',maxBuffer:128*1024*1024});
 const sha=git(['rev-parse','--verify',ref+'^{commit}']).trim();
 assert.match(sha,/^[a-f0-9]{40}$/);
 const blobs=new Map(),excluded=[];
 for(const entry of git(['ls-tree','-r','-z',sha]).split('\0').filter(Boolean)){
  const match=/^([0-7]+) (blob|commit) ([a-f0-9]{40})\t([\s\S]+)$/.exec(entry);
  assert.ok(match,'unexpected tree entry');
  const [,mode,type,blob,file]=match;
  if(type!=='blob'||mode==='120000'){excluded.push({file,mode});continue;}
  assert.ok(!blobs.has(file),'duplicate path');blobs.set(file,blob);
 }
 const pattern=roots.map(([,p])=>p).join('|');
 const hits=git(['grep','--no-color','-I','-i','-l','-z','-E','-e',pattern,sha,'--']).split('\0').filter(Boolean);
 const files=[],seen=new Set();
 for(const hit of hits){
  assert.ok(hit.startsWith(sha+':'),'unexpected grep ref');
  const file=hit.slice(sha.length+1);
  if(!blobs.has(file)){
   assert.ok(excluded.some(e=>e.file===file),'unexpected grep path');
   continue;
  }
  assert.ok(!seen.has(file),'duplicate candidate path');seen.add(file);
  const result=scanPaymentSource(file,blobs.get(file),git(['show',sha+':'+file]));
  assert.ok(result,'grep and scanner disagree: '+file);files.push(result);
 }
 files.sort((a,b)=>a.file<b.file?-1:a.file>b.file?1:0);
 for(const required of ['supabase/migrations/0001_powerhub_core.sql','server/powerhub-unified-messaging.ts']){
  assert.ok(files.some(f=>f.file===required),'missing required payment source: '+required);
 }
 const categories={};
 for(const f of files)categories[f.category]=(categories[f.category]||0)+1;
 return {
  format:'PR359_CB_A_PAYMENT_LIFECYCLE_SOURCE_INVENTORY_V1',commit:sha,
  scope:'tracked text blobs at exact commit; lexical matches with two-line context flags; no source snippets',
  limitations:['Binary blobs and excluded tree entries are not scanned','Comments, reads, historical definitions and tests are candidates, not confirmed writers','Multiline or indirect calls, generated/runtime code, deployed catalog and external writers remain unverified','Context signals do not prove a status transition or commit order'],
  tracked_blob_count:blobs.size,excluded_tree_entries:excluded,
  candidate_file_count:files.length,category_counts:categories,
  candidate_line_count:files.reduce((n,f)=>n+f.matches.length,0),files,
  payment_writer_closure_approved:false,completion_watermark_approved:false,
  historical_dispatch_approved:false,cb_a_final_approved:false
 };
}
const cli=process.argv[1]&&import.meta.url===pathToFileURL(path.resolve(process.argv[1])).href;
if(cli){
 const args=process.argv.slice(2);
 assert.ok(args.length===0||(args.length===2&&args[0]==='--out'),'Usage: cb-a-payment-lifecycle-inventory.mjs [--out file.json]');
 const result=inventoryPaymentLifecycle();
 if(args.length)writeFileSync(args[1],JSON.stringify(result,null,2)+'\n');
 console.log(JSON.stringify({format:result.format,commit:result.commit,candidate_file_count:result.candidate_file_count,candidate_line_count:result.candidate_line_count,category_counts:result.category_counts,completion_watermark_approved:false}));
}
