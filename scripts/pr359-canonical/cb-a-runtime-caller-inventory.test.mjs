import assert from 'node:assert/strict';
import {test} from 'node:test';
import {runtimeCategory,scanRuntimeFile} from './cb-a-runtime-caller-inventory.mjs';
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
