// Read-only verification of the canonical knowledge payload candidate.
// The historical sources remain immutable. This does not install data.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const root = new URL('../', import.meta.url);
const read = path => readFileSync(fileURLToPath(new URL(path, root)), 'utf8');
const sourcePins = [
  ['20261002171000_powerhub_ai_support_knowledge_seed.sql', '30e87fb901879e6f4ea49127a6aeb666205e6247', 16],
  ['20261005113000_powerhub_ai_operational_knowledge.sql', '413803223b7ead45b6551d6fb91452290dbe6db0', 2],
  ['20261006100000_powerhub_ai_operational_knowledge_expansion.sql', '9b888c8e084c0ecdae4caf99675c0edad961f4e8', 10],
];
const cols = 'title,primary_question,alternative_questions,answer,category,linked_route,related_operation,status,search_aliases,audience,source,version,published_at';
const fixture = read('supabase/tests/fixtures/pr359_cba_knowledge_seed_candidate_20261209.sql');
const questions = input => [...input.matchAll(/^\s*(?:\(\s*\n\s*|\()\s*'((?:[^']|'')*)'\s*,\s*'((?:[^']|'')*)'\s*,/gm)].map(match => match[2]);
const allQuestions = [];
let previousEnd = -1;
for (const [index, [name, pin, count]] of sourcePins.entries()) {
  const source = read('supabase/migrations/' + name);
  const bytes = Buffer.from(source, 'utf8');
  const digest = createHash('sha1').update('blob ' + bytes.length + '\0').update(bytes).digest('hex');
  assert.equal(digest, pin, 'Historical blob changed: ' + name);
  const startMarker = index === 0 ? 'with seed(' : 'select * from (values';
  const endMarker = index === 0 ? '\ninsert into public.chat_knowledge_articles(' : '\nwhere not exists';
  assert.equal(source.split(startMarker).length, 2, name + ' start marker');
  assert.equal(source.split(endMarker).length, 2, name + ' end marker');
  const begin = source.indexOf(startMarker);
  const end = source.indexOf(endMarker);
  assert.ok(begin < end, name + ' source ordering');
  const payload = source.slice(begin, end);
  const rows = questions(payload);
  assert.equal(rows.length, count, name + ' row count');
  assert.equal(new Set(rows).size, count, name + ' duplicate within source');
  allQuestions.push(...rows);
  const expected = index === 0 ? payload : payload.replace(startMarker, 'select ' + cols + ',' + (index + 1) + ' from (values');
  assert.equal(fixture.split(expected).length, 2, name + ' exact candidate payload');
  const offset = fixture.indexOf(expected);
  assert.ok(offset > previousEnd, name + ' chronological candidate precedence');
  previousEnd = offset + expected.length - 1;
}
assert.equal(allQuestions.length, 28);
assert.equal(new Set(allQuestions).size, 27);
const duplicates = [...new Set(allQuestions.filter((question, i) => allQuestions.indexOf(question) !== i))];
assert.deepEqual(duplicates, ['كيف أنشئ مشتركًا جديدًا؟']);
assert.deepEqual(questions(fixture), allQuestions, 'Candidate includes unexpected or reordered questions');
console.log('PR359_CBA_KNOWLEDGE_SOURCE_PARITY_PASS sources=3 rows=28 unique=27; source only, not database acceptance');
