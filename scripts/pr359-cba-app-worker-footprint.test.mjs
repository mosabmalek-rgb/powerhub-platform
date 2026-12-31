import {test} from "node:test";
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
import {inspectAppWorkerFootprint,verifyAppWorkerFootprint} from "./pr359-cba-app-worker-footprint.mjs";
const file=process.env.CBA_VERIFIED_IMPORT_TEST_FILE,expected=process.env.CBA_VERIFIED_IMPORT_TEST_SHA256;
test("source audit rejects incomplete/unreviewed function bodies",()=>{
 const unknown="-- Name: x(); Type: FUNCTION; Schema: public; Owner: postgres\nCREATE FUNCTION public.x() RETURNS int\n LANGUAGE sql\n AS $$ SELECT 1; $$;";
 assert.throws(()=>inspectAppWorkerFootprint(unknown));
 assert.throws(()=>verifyAppWorkerFootprint(Buffer.from(unknown),"0".repeat(64)),/custody drift/);
});
test("actual verified archive and repaired draft preserve the closed worker footprint",{skip:!file||!expected},()=>{
 const bytes=readFileSync(file),result=verifyAppWorkerFootprint(bytes,expected);
 assert.equal(result.functionCount,714);assert.equal(result.matches.length,7);
 assert.equal(result.lexicalWorkerCallsFound,false);assert.equal(result.providerWorkersIsolated,false);assert.equal(result.releaseAuthorized,false);
 // The inspection cannot accept new lexical dynamic execution, or silently
 // reinterpret a modified known body, even if the archive digest were reset.
 const changed=bytes.toString("utf8").replace("Both operations execute in this transaction.","Both operations execute from a modified fixture.");
 assert.throws(()=>inspectAppWorkerFootprint(changed),/body drift/);
 const unknown=bytes.toString("utf8").replace("Both operations execute in this transaction.","Both operations execute in this transaction.")+"\n-- Name: worker_probe(); Type: FUNCTION; Schema: public; Owner: postgres\nCREATE FUNCTION public.worker_probe() RETURNS int\n LANGUAGE sql\n AS $$ SELECT 1; $$;\n";
 assert.throws(()=>inspectAppWorkerFootprint(unknown));
});
