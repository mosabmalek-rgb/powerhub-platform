import assert from 'node:assert/strict';
import test from 'node:test';
import { compareProbes, readProbe } from './pr359-cba-compare-lock-cohort.mjs';

const hash = c => c.repeat(64);
const rows = (pairs, aggregate = hash('a')) =>
  ['foreign_key', 'relation', 'routine', 'routine_detail', 'trigger'].map(kind => ({
    kind, objects: kind.startsWith('routine') ? pairs.length : 1,
    digest: kind.startsWith('routine') ? aggregate : hash('f'),
    detail: kind === 'routine_detail' ? pairs : null,
  }));
const json = input => readProbe(JSON.stringify(input));
const psql = input => readProbe(input.map(row =>
  [row.kind, row.objects, row.digest, row.detail === null ? '' : JSON.stringify(row.detail)].join('|')
).join('\n'));

test('compares hosted JSON and restore output by signature, not name or row position', () => {
  const reference = rows([['issued()', hash('1')], ['paid()', hash('2')], ['paid(id bigint)', hash('3')]]);
  const target = rows([['paid(id bigint)', hash('4')], ['paid()', hash('2')], ['other()', hash('5')]], hash('b'));
  const report = compareProbes(psql(reference), json(target));
  assert.deepEqual(report.routines, [
    {signature:'issued()',status:'reference_only'},
    {signature:'other()',status:'target_only'},
    {signature:'paid()',status:'identical'},
    {signature:'paid(id bigint)',status:'different'},
  ]);
  assert.equal(report.catalog.find(row => row.kind === 'routine').identical, false);
  assert.equal(report.catalog.find(row => row.kind === 'trigger').identical, true);
  assert.equal(report.hostedCompatibilityApproved, false);
  assert.equal(report.globalOrderApproved, false);
});

test('fails closed on truncated results, duplicate signatures or mismatched summary', () => {
  const normal = rows([['issued()', hash('1')]]);
  assert.throws(() => json(normal.slice(1)), /Incomplete/);
  assert.throws(() => json(rows([['issued()', hash('1')], ['issued()', hash('2')]])), /duplicate routine/);
  assert.throws(() => json(normal.map(row => row.kind === 'routine_detail' ? {...row,digest:hash('3')} : row)), /match summary/);
  assert.throws(() => json([...normal,normal[0]]), /duplicate catalog/);
});
