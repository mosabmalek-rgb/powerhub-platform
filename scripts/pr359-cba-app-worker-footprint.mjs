// Exact source-only audit. It is not runtime isolation evidence, an activation
// check, or permission to change managed workers or invoke a scheduler.
import assert from "node:assert/strict";
import {createHash} from "node:crypto";
import {readFileSync} from "node:fs";
import {pathToFileURL} from "node:url";
import {composePackageRepairs} from "./pr359-cba-compose-package-repairs.mjs";
const hash=x=>createHash("sha256").update(x).digest("hex");
const reviewed={
 "public.powerhub_cba_reserve_offline_reading_device(uuid, uuid, timestamp with time zone, timestamp with time zone)":{sha256:"27aeaf99870d2e81f51b696085d3c3d8b862c4aa05639f26191d05757fd6745a",kind:"worker-setting-deny-guard"},
 "public.powerhub_create_reading_and_issue_invoice(bigint, bigint, bigint, bigint, uuid, timestamp with time zone, numeric, text, text, text, text, boolean, boolean, boolean, timestamp with time zone, text)":{sha256:"2a2b0043e372e99057f0c39c574f5dc2f4cebdd68655771458eb739a80eb64a4",kind:"comment-only"},
 "public.powerhub_http_rate_limit_consume(text, text, integer, integer)":{sha256:"5bb37bd6d0de30b2d0d006c45ac38b13fef7e3e9a52ab219e8ae775336378aef",kind:"lock-namespace-only"},
 "public.powerhub_invoice_public_base_url()":{sha256:"94748a5164f65183d41ae449baf09dc194729bbac5258a69f5f7c3c1f8d36ab1",kind:"https-url-validation-only"},
 "public.powerhub_payment_public_base_url()":{sha256:"94748a5164f65183d41ae449baf09dc194729bbac5258a69f5f7c3c1f8d36ab1",kind:"https-url-validation-only"},
 "public.powerhub_public_base_url()":{sha256:"30e420b9c3c43ee60936b0d8e0fc333469b94c5089444fd1c815ae913108d821",kind:"https-url-validation-only"},
 "public.rls_auto_enable()":{sha256:"325ae266d9b166715ef5230ceaf7ff9d523e483cf5610dfb9779ab3f183f4af9",kind:"unattached-legacy-event-trigger-function"},
};
// Include more than the currently seen strings. New lexical references are
// review-required, even if a comment, and known matches are body-hash pinned.
const terms=/\b(?:cron|net\s*\.|pg_net|pg_cron|https?|dblink|postgres_fdw|http_request|http_post|http_get|http_put|execute|query_to_xml|lo_import|lo_export|pg_read_file|pg_write_file|pg_background|copy\s+.*program|storage\s*\.\s*(?:objects|buckets))\b/i;
export function inspectAppWorkerFootprint(content){
 const dump=Buffer.from(content).toString("utf8");
 const headers=[...dump.matchAll(/^-- Name: (.+); Type: ([^;]+); Schema: ([^;]+); Owner: (.+)$/gm)];
 assert.ok(headers.length>0,"missing dump sections");
 const matches=[],languages={},identities=new Set();
 for(const [i,h] of headers.entries()){
  if(h[2]!=="FUNCTION")continue;
  const section=dump.slice(h.index,headers[i+1]?.index??dump.length);
  const identity=h[3]+"."+h[1];assert.ok(!identities.has(identity),"duplicate function");
  identities.add(identity);
  const body=[...section.matchAll(/\bAS (\$[a-zA-Z_0-9]*\$)([\s\S]*?)\1;/g)];
  const language=/^\s+LANGUAGE\s+([a-z_0-9]+)/mi.exec(section);
  assert.equal(body.length,1,"unreviewable function body: "+identity);assert.ok(language,"missing function language");
  assert.ok(["sql","plpgsql"].includes(language[1]),"unreviewed procedural language");languages[language[1]]=(languages[language[1]]??0)+1;
  if(!terms.test(body[0][2]))continue;
  const expected=reviewed[identity];assert.ok(expected,"new lexical worker/dynamic execution reference: "+identity);
  assert.equal(hash(body[0][2]),expected.sha256,"reviewed worker/dynamic execution body drift: "+identity);
  matches.push({identity,...expected});
 }
 assert.equal(identities.size,714);assert.deepEqual(languages,{sql:124,plpgsql:590});
 assert.deepEqual(matches.map(x=>x.identity).sort(),Object.keys(reviewed).sort());
 assert.doesNotMatch(dump,/^\s*(?:CREATE|ALTER) EVENT TRIGGER\b/im);
 return {functionCount:identities.size,languages,matches:matches.sort((a,b)=>a.identity.localeCompare(b.identity)),lexicalWorkerCallsFound:false,lexicalManagedStorageCallsFound:false,legacyEventTriggerAttachedInDump:false,providerWorkersIsolated:false,hostedRuntimeApproved:false,releaseAuthorized:false};
}
export function verifyAppWorkerFootprint(archive,expectedSha){
 assert.equal(hash(archive),expectedSha,"archive custody drift");
 const original=inspectAppWorkerFootprint(archive),{draftSql,draftSha256}=composePackageRepairs(archive,expectedSha),repaired=inspectAppWorkerFootprint(draftSql);
 assert.deepEqual(original,repaired,"worker footprint drift after repairs");
 return {format:"powerhub-cba-app-worker-footprint-source-v1",archiveSha256:expectedSha,repairedSha256:draftSha256,...original,
  limitations:["lexical source scan does not certify managed hooks, extension loading, runtime dependencies, external schedulers, or provider sends","legacy trigger function retains service-role EXECUTE; no event-trigger attachment observed in the application dump","physical worker parking gate unchanged"]};
}
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href){
 assert.equal(process.argv.length,4);
 console.log(JSON.stringify(verifyAppWorkerFootprint(readFileSync(process.argv[2]),process.argv[3])));
}
