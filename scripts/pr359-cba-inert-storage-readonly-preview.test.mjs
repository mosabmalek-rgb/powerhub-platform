import assert from 'node:assert/strict';
import {readFileSync} from 'node:fs';
import {test} from 'node:test';
import {renderReadOnlyInertStoragePreview as render} from './pr359-cba-inert-storage-readonly-preview.mjs';
const source=name=>readFileSync(new URL(name,import.meta.url),'utf8');
test('preview emits only pinned preflights, not installation',()=>{
 const report=render();
 assert.match(report,/BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;/);
 assert.match(report,/install_authorized',false/);
 assert.match(report,/a1_deposit_catalog_preflight_pass',usable_keys=6 AND installed_children=0/);
 assert.match(report,/i.indisvalid AND i.indisready AND i.indislive AND i.indimmediate AND i.indisunique/);
 assert.doesNotMatch(report,/\bALTER TABLE\b|\bCREATE TABLE\b|\bREVOKE ALL\b/);
 assert.match(report,/ROLLBACK;\s*$/);
});
test('a changed preflight is rejected and change after its boundary is not emitted',()=>{
 assert.throws(()=>render(n=>source(n).replace("c.relkind='r'","c.relkind='v'")),/pin/);
 assert.ok(!render(n=>source(n)+'\nCREATE TABLE test_never_emitted(id int);').includes('test_never_emitted'));
});
