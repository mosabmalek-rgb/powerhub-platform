// Diagnostic only. No migration is counted, and every attempted definition is rolled back.
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import {spawnSync} from "node:child_process";
function splitSql(source) {
  const out=[]; let start=0, masked=[], dollarCount=0;
  const blank=(x)=>masked.push(x.replace(/[^\r\n]/g," "));
  for(let i=0;i<source.length;){
    const c=source[i], next=source[i+1];
    if(c==="-"&&next==="-"){let j=source.indexOf("\n",i+2);if(j<0)j=source.length;blank(source.slice(i,j));i=j;continue;}
    if(c==="/"&&next==="*"){let j=i+2,depth=1;while(j<source.length&&depth){if(source.slice(j,j+2)==="/*"){depth++;j+=2;}else if(source.slice(j,j+2)==="*/"){depth--;j+=2;}else j++;}if(depth)throw Error("unterminated comment");blank(source.slice(i,j));i=j;continue;}
    if(c==="'"||c==='"'){
      const escape=c==="'"&&/[eE]/.test(source[i-1]||"")&&!/[A-Za-z0-9_$]/.test(source[i-2]||"");
      let j=i+1,done=false;while(j<source.length){if(escape&&source[j]==="\\"){j+=2;continue;}if(source[j]===c){if(source[j+1]===c){j+=2;continue;}j++;done=true;break;}j++;}
      if(!done)throw Error("unterminated quote");blank(source.slice(i,j));i=j;continue;
    }
    if(c==="$"){const tag=source.slice(i).match(/^\$(?:[A-Za-z_][A-Za-z0-9_]*)?\$/)?.[0];if(tag&&(!i||!/[A-Za-z0-9_$]/.test(source[i-1]))){let j=source.indexOf(tag,i+tag.length);if(j<0)throw Error("unterminated dollar quote");j+=tag.length;blank(source.slice(i,j));dollarCount++;i=j;continue;}}
    masked.push(c);i++;
    if(c===";"){out.push({sql:source.slice(start,i),header:masked.join(""),dollarCount});start=i;masked=[];dollarCount=0;}
  }
  if(source.slice(start).trim())out.push({sql:source.slice(start),header:masked.join(""),dollarCount});
  return out;
}
function selectDefinitions(source, statements=splitSql(source)) {
  return statements.flatMap(x=>{
    const name=x.header.match(/^\s*create\s+or\s+replace\s+function\s+public\.([a-z_][a-z0-9_]*)\s*\(/i)?.[1];
    const languages=[...x.header.matchAll(/\blanguage\s+([a-z_][a-z0-9_]*)\b/gi)].map(m=>m[1].toLowerCase());
    if(!name||x.dollarCount<1||languages.length!==1||!["sql","plpgsql"].includes(languages[0])||!/\bas\b/i.test(x.header)||!x.header.trimEnd().endsWith(";"))return [];
    return [{name,sql:x.sql}];
  });
}

assert.deepEqual(selectDefinitions("-- a;\nCREATE OR REPLACE FUNCTION public.a() RETURNS int LANGUAGE sql AS $$ SELECT 1; $$; /* nested /* x */ y */ SELECT ';';").map(x=>x.name),["a"]);
assert.equal(selectDefinitions("CREATE OR REPLACE FUNCTION public.c() RETURNS int AS 'x','y' LANGUAGE c;").length,0);
// Lexical declarations are diagnostic hints, never proof of a prerequisite.
// Do not execute arbitrary DDL or skip the ordered replay to test a hint.
function relationDeclarations(statements) {
  return statements.flatMap(({header})=>{
    const m=header.match(/^\s*create\s+(?:unlogged\s+)?(?:table|(?:materialized\s+)?view|sequence|type)\s+(?:if\s+not\s+exists\s+)?([a-z_][a-z0-9_]*\.[a-z_][a-z0-9_]*)\b/i);
    return m?[m[1].toLowerCase()]:[];
  });
}
function missingRelation(stderr) {
  return stderr.match(/\bERROR:\s+42P01:\s+relation "([a-zA-Z_][a-zA-Z0-9_]*(?:\.[a-zA-Z_][a-zA-Z0-9_]*)?)" does not exist\b/)?.[1]||null;
}
// Only emit bounded SQL identifier tokens, never raw stderr or SQL bodies.
function missingColumn(stderr) {
  return stderr.match(/\bERROR:\s+42703:\s+column (?:[a-zA-Z_][a-zA-Z0-9_]*\.)?"?([a-zA-Z_][a-zA-Z0-9_]{0,62})"?(?: of relation "[a-zA-Z_][a-zA-Z0-9_.]*")? does not exist\b/)?.[1]||null;
}
function missingFunction(stderr) {
  return stderr.match(/\bERROR:\s+42883:\s+function ([a-zA-Z_][a-zA-Z0-9_]{0,62}(?:\.[a-zA-Z_][a-zA-Z0-9_]{0,62})?)\(/)?.[1]||null;
}
assert.equal(missingColumn('ERROR:  42703: column "client_operation_id" does not exist'),"client_operation_id");
assert.equal(missingColumn('ERROR:  42703: column e.hr_sync_version does not exist'),"hr_sync_version");
assert.equal(missingColumn('ERROR:  42703: column "private value" does not exist'),null);
assert.equal(missingFunction('ERROR:  42883: function public.project_row(text, jsonb) does not exist'),"public.project_row");
assert.equal(missingFunction('ERROR:  42P01: relation "public.sample" does not exist'),null);
assert.deepEqual(relationDeclarations(splitSql("CREATE TABLE IF NOT EXISTS public.sample(id int); -- ignored\n CREATE VIEW public.v AS SELECT 1; SELECT 'create table public.fake(x int)';")),["public.sample","public.v"]);
assert.equal(missingRelation('ERROR:  42P01: relation "public.sample" does not exist'),"public.sample");
assert.equal(missingRelation('ERROR:  42703: column "x" does not exist'),null);
if(process.argv.length===3&&process.argv[2]==="--self-test"){
  console.log("CB_A_LOOKAHEAD_PARSER_SELF_TEST_PASS");process.exit(0);
}
const [container, appliedRaw]=process.argv.slice(2);
assert.equal(process.argv.length,4);
assert.equal(process.env.GITHUB_ACTIONS,"true");
assert.equal(process.env.GITHUB_REF,"refs/heads/test/cba-runtime-integration-20261207");
assert.match(container,/^[a-f0-9]{64}$/);
assert.match(appliedRaw,/^\d+$/);
const applied=Number(appliedRaw);
assert.ok(applied>=0&&applied<624);
const localProject=process.env.LOCAL_PROJECT;
assert.equal(localProject,path.join(process.env.RUNNER_TEMP,"pr359-cba-local-schema"));
assert.ok(!fs.existsSync(path.join(localProject,"supabase/.temp/project-ref")));
assert.ok(fs.readFileSync(path.join(localProject,"supabase/config.toml"),"utf8").split(/\r?\n/).includes('project_id = "pr359-cba-local-schema"'));
function docker(args,timeout=12000) {
 return spawnSync("docker",["--host","unix:///var/run/docker.sock",...args],{encoding:"utf8",timeout,maxBuffer:128*1024});
}
const identity=docker(["inspect","-f","{{.Name}}|{{.State.Running}}|{{.Id}}",container]);
assert.equal(identity.status,0);
assert.equal(identity.stdout.trim(),"/supabase_db_pr359-cba-local-schema|true|"+container);
function query(sql) {
 return docker(["exec","-i",container,"psql","-X","-w","-h","/var/run/postgresql","-U","postgres","-d","postgres","-v","ON_ERROR_STOP=1","-v","VERBOSITY=verbose","-qAt","-c",sql],12000);
}
const gate=query("SELECT current_database()='postgres' AND current_setting('cron.launch_active_jobs',true)='off';");
assert.equal(gate.status,0);
assert.equal(gate.stdout.trim(),"t");
const manifest=fs.readFileSync("scripts/pr359-cba-dated-migrations.manifest","utf8").trim().split(/\r?\n/).map(line=>{
 const m=line.match(/^([a-f0-9]{40})  ([0-9]{8,}_[A-Za-z0-9_.-]+\.sql)$/);
 assert.ok(m,"manifest shape");return m[2];
});
assert.equal(manifest.length,624);
const window=96, maxDefinitions=240, budgetMs=240000;
let total=0, unreadable=0, attempted=0, rollbackOk=0, failed=0, skipped=0;
const queue=[], declarations=new Map(), byState=new Map(), byDependency=new Map();
for(let i=0;i<manifest.length;i++){
 const filename=manifest[i];
 let defs;
 try{
  const source=fs.readFileSync(path.join("supabase/migrations",filename),"utf8");
  const statements=splitSql(source);
  defs=selectDefinitions(source,statements);
  for(const name of relationDeclarations(statements)){
    if(!declarations.has(name))declarations.set(name,[]);
    declarations.get(name).push(i);
  }
 }
 catch{unreadable++;if(i>=applied&&i<applied+window)console.log("CB_A_LOOKAHEAD_UNPARSED file="+filename);continue;}
 total+=defs.length;
 if(i<applied||i>=applied+window)continue;
 for(const def of defs)queue.push({filename,index:i,...def});
}
console.log("CB_A_LOOKAHEAD_SOURCE_CENSUS files=624 sql_plpgsql_definitions="+total+" unparsed_files="+unreadable);
const started=Date.now();
for(const def of queue){
 if(attempted>=maxDefinitions||Date.now()-started>=budgetMs||Buffer.byteLength(def.sql)>90000){skipped++;continue;}
 attempted++;
 // -c passes the text as SQL, not as a psql script. No psql metacommands.
 // Independent transaction; SQL and PL/pgSQL function definitions only.
 // On error ON_ERROR_STOP disconnects and PostgreSQL rolls back.
 const result=query("BEGIN; SET LOCAL statement_timeout='5s'; SET LOCAL lock_timeout='1s'; SET LOCAL check_function_bodies=on;\n"+def.sql+"\nROLLBACK;");
 if(result.status===0){rollbackOk++;continue;}
 failed++;
 const state=(result.stderr||"").match(/\bERROR:\s+([0-9A-Z]{5}):/)?.[1]||"UNKNOWN";
 byState.set(state,(byState.get(state)||0)+1);
 const rel=missingRelation(result.stderr||"");
 let hint="";
 if(rel){
  // The first unquoted declaration in the pinned manifest is a source hint,
  // not an assertion that the relation exists or that the source is correct.
  const qualified=rel.includes(".")?rel:"public."+rel;
  const first=declarations.get(qualified.toLowerCase())?.[0];
  const category=first===undefined?"no-lexical-declaration":first<applied?"prior-prefix":first===def.index?"same-file":first<def.index?"earlier-unapplied-file":"later-file";
  byDependency.set(category,(byDependency.get(category)||0)+1);
  hint=" missing_relation="+rel+" dependency_hint="+category+(first===undefined?"":" declared_in="+manifest[first]);
 }
 const col=missingColumn(result.stderr||"");
 const fn=missingFunction(result.stderr||"");
 if(col)hint+=" missing_column="+col;
 if(fn)hint+=" missing_function="+fn;
 console.log("CB_A_LOOKAHEAD_BLOCKED_AT_CURRENT_PREFIX file="+def.filename+" function="+def.name+" SQLSTATE="+state+hint);
}
const post=query("SELECT current_database()='postgres' AND current_setting('cron.launch_active_jobs',true)='off';");
assert.equal(post.status,0);assert.equal(post.stdout.trim(),"t");
console.log("CB_A_LOOKAHEAD_SQLSTATE_COUNTS "+JSON.stringify(Object.fromEntries(byState)));
console.log("CB_A_LOOKAHEAD_DEPENDENCY_HINT_COUNTS "+JSON.stringify(Object.fromEntries(byDependency)));
console.log("CB_A_LOOKAHEAD_NON_AUTHORIZING applied_prefix="+applied+" window_files="+Math.min(window,624-applied)+" definitions_attempted="+attempted+" rollback_ok="+rollbackOk+" blocked="+failed+" skipped="+skipped+" strict_progress_unchanged=true");
