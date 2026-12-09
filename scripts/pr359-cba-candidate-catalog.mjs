// Exact identity comparison, not ownership or executable DDL approval.
import assert from "node:assert/strict";
import { readFileSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";

const [input, output] = process.argv.slice(2);
assert.ok(input && output && process.argv.length === 4);
const read = path => JSON.parse(readFileSync(path, "utf8"));
const registry = read("docs/security/pr359-r4-staging-object-register-20261120.json");
const candidate = read(input);
const revision = execFileSync("git", ["rev-parse", "HEAD"], {encoding:"utf8"}).trim();
assert.match(revision, /^[a-f0-9]{40}$/);
const schemas = ["powerhub_private","private","public"];
assert.deepEqual(candidate.schemas,schemas);
assert.equal(registry.objects.length,978);
assert.equal(registry.decision.app_owned_signed,false);
assert.deepEqual(registry.decision.destructive_allowlist,[]);
const key = o => JSON.stringify([o.schema,o.kind,o.id]);
function index(rows) {
  assert.ok(Array.isArray(rows));
  const result = new Map();
  for (const o of rows) {
    assert.ok(schemas.includes(o.schema));
    assert.ok(["function","relation"].includes(o.kind));
    assert.ok(typeof o.id === "string" && o.id.length > 0);
    assert.ok(!result.has(key(o)), "duplicate identity");
    result.set(key(o), {schema:o.schema,kind:o.kind,id:o.id});
  }
  return result;
}
const historical = index(registry.objects);
const observed = index(candidate.objects);
assert.ok(observed.size>0);
const matched = [...historical].filter(([k])=>observed.has(k)).map(([,o])=>o);
const historicalOnly = [...historical].filter(([k])=>!observed.has(k)).map(([,o])=>o);
const candidateOnly = [...observed].filter(([k])=>!historical.has(k)).map(([,o])=>o);
const counts = {historical:historical.size,candidate:observed.size,matched:matched.length,
 historicalOnly:historicalOnly.length,candidateOnly:candidateOnly.length};
assert.equal(counts.matched+counts.historicalOnly,counts.historical);
assert.equal(counts.matched+counts.candidateOnly,counts.candidate);
const report={format:"powerhub-cba-candidate-identity-comparison-v1",revision,schemas,counts,
 matched,historicalOnly,candidateOnly,ownershipApproved:false,releaseAuthorized:false,
 scope:"Exact local catalog identity only; no DDL/ACL parity or managed/dynamic dependency closure"};
writeFileSync(output,JSON.stringify(report,null,2)+"\n",{flag:"wx"});
console.log("PR359_CBA_CANDIDATE_IDENTITY_COMPARISON_PASS "+JSON.stringify(counts)+"; no ownership approval");
