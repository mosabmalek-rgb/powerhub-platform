// Read-only proof that the independent diagnostic covers every raw catalog root.
// Does not authorize any historical repair, retirement, or release.
import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
const [catalogPath,evidencePath]=process.argv.slice(2);
assert.ok(catalogPath&&evidencePath&&process.argv.length===4);
const c=JSON.parse(readFileSync(catalogPath,'utf8'));
const e=JSON.parse(readFileSync(evidencePath,'utf8'));
assert.equal(e.format,'cba-raw-incoming-dependency-evidence-v2');
assert.equal(e.releaseAuthorized,false);
function index(rows,key){
 const result=new Map();
 for(const row of rows){assert.ok(typeof row[key]==='string'&&row[key]);assert.ok(!result.has(row[key]),'duplicate '+row[key]);result.set(row[key],row);}
 return result;
}
const roots=index(c.objects,'id'),archived=index(c.archivedAlgorithmRootDependencies,'identity'),observed=index(e.rows,'identity');
assert.ok(roots.size>0);
assert.deepEqual([...observed.keys()].sort(),[...roots.keys()].sort());
assert.deepEqual([...archived.keys()].sort(),[...roots.keys()].sort());
let normalized=0,zero=0;
for(const [id,row] of observed){
 const expected=archived.get(id);
 assert.equal(row.edge_count,expected.incoming_edges,id);
 assert.equal(row.raw_sha256,expected.incoming_sha256,id);
 assert.match(row.structural_sha256,/^[a-f0-9]{64}$/);
 assert.ok(Number.isSafeInteger(row.verified_toast_edges)&&row.verified_toast_edges>=0&&row.verified_toast_edges<=row.edge_count);
 if(row.verified_toast_edges===0)assert.equal(row.structural_sha256,row.raw_sha256,id);
 else normalized++;
 if(row.edge_count===0)zero++;
}
console.log('PR359_CBA_RAW_DEPENDENCY_COMPLETE_COVERAGE_PASS roots='+roots.size+' zero_incoming='+zero+' verified_toast_roots='+normalized+'; historical acceptance unchanged');
