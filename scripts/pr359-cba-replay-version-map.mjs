// Fresh, unlinked repair validation only. Never rewrite the repository or hosted migration ledger.
import assert from "node:assert/strict";
import {readFileSync,readdirSync,writeFileSync,existsSync,mkdirSync,realpathSync} from "node:fs";
import {join,resolve,basename} from "node:path";
import {createHash} from "node:crypto";
const [source,destination,manifest]=process.argv.slice(2);
assert.equal(process.argv.length,5);
assert.equal(process.env.GITHUB_ACTIONS,"true");
assert.equal(process.env.GITHUB_REF,"refs/heads/fix/cba-historical-source-repair-20261211");
const project=join(process.env.RUNNER_TEMP,"pr359-cba-local-schema");
assert.equal(resolve(destination),join(project,"supabase","migrations"));
assert.equal(realpathSync(project),project);
assert.ok(!existsSync(join(project,"supabase",".temp","project-ref")));
assert.ok(readFileSync(join(project,"supabase","config.toml"),"utf8").includes('project_id = "pr359-cba-local-schema"'));
assert.equal(resolve(source),join(process.env.GITHUB_WORKSPACE,"supabase","migrations"));
assert.equal(resolve(manifest),join(process.env.RUNNER_TEMP,"cba-repaired-version-map.json"));
assert.equal(readdirSync(destination).length,0,"destination must be empty");
const names=readdirSync(source).filter(n=>n.endsWith(".sql")).sort();
assert.equal(names.length,700,"review any migration-set change explicitly");
const counts=new Map();
for(const name of names){
 assert.match(name,/^\d{4,}_[A-Za-z0-9_.-]+\.sql$/);
 const v=name.split("_")[0];
 counts.set(v,(counts.get(v)??0)+1);
}
const duplicates=[...counts].filter(([,n])=>n>1).map(([v])=>v).sort();
assert.deepEqual(duplicates,["0010","0060","20260916190000","20260922123000","20260926123000","20261013170000"]);
const sha=b=>createHash("sha256").update(b).digest("hex");
const rows=names.map((original,index)=>{
 const bytes=readFileSync(join(source,original));
 const version=String(index+1).padStart(14,"0");
 const target=version+"_"+original;
 writeFileSync(join(destination,target),bytes,{flag:"wx"});
 assert.equal(sha(readFileSync(join(destination,target))),sha(bytes));
 return {original,originalVersion:original.split("_")[0],localVersion:version,localFile:target,sha256:sha(bytes)};
});
assert.equal(new Set(rows.map(r=>r.localVersion)).size,rows.length);
writeFileSync(manifest,JSON.stringify({format:"powerhub-local-replay-version-map-v1",order:"lexical-candidate-not-historical-provenance",releaseAuthorized:false,duplicates,rows},null,2)+"\n",{flag:"wx"});
console.log("PR359_CBA_LOCAL_VERSION_MAP_READY files="+rows.length+" duplicate_versions="+duplicates.join(",")+"; local only; no historical ledger changes");
