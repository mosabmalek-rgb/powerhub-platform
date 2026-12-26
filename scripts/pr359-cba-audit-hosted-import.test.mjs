import assert from "node:assert/strict";
import test from "node:test";
import {inspectHostedImport} from "./pr359-cba-audit-hosted-import.mjs";

const routine=(name,body)=>"-- Name: "+name+"(); Type: FUNCTION; Schema: public; Owner: postgres\n--\n\n"+body+"\n";
test("reports unconditional and scoped disposable routine restrictions",()=>{
 const report=inspectHostedImport(routine("reserve","IF current_database()<>'pr359_runtime_integration_test'\nTHEN RAISE EXCEPTION 'CBA_OFFLINE_FENCE_DISPOSABLE_ONLY'; END IF;")+
 routine("guard","RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY';"));
 assert.equal(report.isolatedRoutineCount,2);
 assert.equal(report.isolatedRoutines[0].identity,"public.reserve()");
 assert.equal(report.isolatedRoutines[0].hasFixtureDatabase,true);
 assert.equal(report.disposableGuardsAbsent,false);
 assert.equal(report.hostedInstallApproved,false);
});
test("does not confuse a non-routine section with an installed guard",()=>{
 const report=inspectHostedImport(routine("ordinary","SELECT current_database();")+
 "-- Name: evidence; Type: TABLE; Schema: public; Owner: postgres\n"+
 "SELECT 'pr359_runtime_integration_test';\n");
 assert.equal(report.isolatedRoutineCount,0);
 assert.equal(report.disposableGuardsAbsent,true);
 assert.equal(report.hostedInstallApproved,false);
});
test("rejects a missing routine inventory rather than returning clean",()=>{
 assert.throws(()=>inspectHostedImport(""),/no pg_dump routine inventory/);
});
