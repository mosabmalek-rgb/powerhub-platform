// Immutable source inventory for CB-A candidate construction, not release SQL.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { readFileSync, writeFileSync } from "node:fs";

const [out] = process.argv.slice(2);
assert.ok(out && process.argv.length === 3, "output path required");
const git = (...args) => execFileSync("git", args, {encoding:"utf8"}).trim();
const revision = git("rev-parse","HEAD");
assert.match(revision,/^[a-f0-9]{40}$/);
const tracked = execFileSync("git",["ls-files","-z","--","supabase/migrations"],{encoding:"utf8"}).split("\0").filter(Boolean)
  .filter(name => /^supabase\/migrations\/[^/]+\.sql$/.test(name)).sort();
assert.equal(new Set(tracked).size,tracked.length);
function entry(path) {
  const bytes=readFileSync(path);
  const blob=createHash("sha1").update("blob "+bytes.length+"\0").update(bytes).digest("hex");
  assert.equal(blob,git("rev-parse","HEAD:"+path),"worktree differs from revision: "+path);
  return {path,blob,sha256:createHash("sha256").update(bytes).digest("hex"),bytes:bytes.length};
}
const migrations=tracked.map(entry);
const dated=migrations.filter(e => /^supabase\/migrations\/\d{8,}_/.test(e.path));
const manifest=readFileSync("scripts/pr359-cba-dated-migrations.manifest","utf8").trimEnd().split("\n").map(line=>{
  const match=/^([a-f0-9]{40})\s+([0-9]{8,}_[A-Za-z0-9_.-]+\.sql)$/.exec(line);
  assert.ok(match,"invalid dated manifest entry");
  return {path:"supabase/migrations/"+match[2],blob:match[1]};
});
assert.equal(dated.length,624);
assert.deepEqual(dated.map(({path,blob})=>({path,blob})),manifest);
const byVersion=new Map();
for(const e of migrations){
  const version=e.path.split("/").at(-1).split("_")[0];
  byVersion.set(version,[...(byVersion.get(version)??[]),e.path]);
}
const duplicateVersions=[...byVersion].filter(([,paths])=>paths.length>1).map(([version,paths])=>({version,paths}));
assert.deepEqual(duplicateVersions.filter(x=>x.version.length>=8).map(x=>x.version),["20260916190000","20260922123000","20260926123000","20261013170000"]);
const candidateInputs=[
  "scripts/pr359-cba-dated-migrations.manifest",
  "scripts/pr359-cba-rls-history-probe.sh",
  "scripts/pr359-cba-compose-local.sh",
  "docs/security/pr359-cb-a-runtime-integration-draft-20261207.sql",
  "supabase/tests/fixtures/pr359_cba_composed_intent_candidate_20261209.sql",
  "docs/security/pr359-cb-a-knowledge-seed-candidate-20261209.sql",
  "supabase/tests/pr359_cba_clean_start_boundary.sql",
  "scripts/pr359-cba-knowledge-source-check.mjs",
  "scripts/pr359-cba-source-package.mjs",
  ".github/workflows/pr359-cba-local-schema-replay.yml",
].map(entry);
const report={
  format:"powerhub-cba-source-inventory-v1",revision,
  candidateOnly:true,releaseAuthorized:false,
  counts:{allMigrationFiles:migrations.length,datedMigrationFiles:dated.length,otherMigrationFiles:migrations.length-dated.length,candidateInputs:candidateInputs.length},
  migrationOrder:"lexical inventory only; not accepted execution order",
  migrations,duplicateVersions,candidateInputs,
  unresolved:["original historical replay","environment identity bootstrap","database metadata acceptance","ownership and dependency closure","runtime acceptance","final CB-A approval"],
};
writeFileSync(out,JSON.stringify(report,null,2)+"\n",{flag:"wx"});
console.log("PR359_CBA_SOURCE_PACKAGE_PASS "+JSON.stringify(report.counts)+"; no execution or release approval");
