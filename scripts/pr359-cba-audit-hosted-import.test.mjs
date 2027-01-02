import {readFileSync} from "node:fs";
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

test("finds multiline fixture binding and direct trigger attachments",()=>{
 const report=inspectHostedImport(routine("reserve", "IF current_database() NOT IN (\n'field_reading_distribution_test'\n) THEN RETURN NULL; END IF;")+
  "-- Name: demo fixture_trigger; Type: TRIGGER; Schema: public; Owner: postgres\n"+
  'CREATE CONSTRAINT TRIGGER fixture_trigger AFTER UPDATE ON public.demo DEFERRABLE FOR EACH ROW\nEXECUTE FUNCTION public.reserve();\n'+
  "-- Name: demo ordinary_trigger; Type: TRIGGER; Schema: public; Owner: postgres\n"+
  "CREATE TRIGGER ordinary_trigger AFTER INSERT ON public.demo FOR EACH ROW EXECUTE FUNCTION other.reserve();\n");
 assert.equal(report.triggerCount,2);
 assert.equal(report.unclassifiedTriggerCount,0);
 assert.deepEqual(report.directFixtureTriggerBindings,[{name:"fixture_trigger",tableSchema:"public",tableName:"demo",handlerSchema:"public",handlerName:"reserve"}]);
 assert.equal(report.transitiveConsumersVerified,false);
});

test("reports an unidentified attachment rather than asserting complete classification",()=>{
 const report=inspectHostedImport(routine("ordinary","SELECT 1;")+
  "-- Name: demo incomplete; Type: TRIGGER; Schema: public; Owner: postgres\n-- missing definition\n");
 assert.equal(report.unclassifiedTriggerCount,1);
 assert.equal(report.hostedInstallApproved,false);
});

test("surfaces direct and transitive routine consumers without signing them off",()=>{
 const report=inspectHostedImport(routine("fixture_api","RAISE EXCEPTION 'A_DISPOSABLE_ONLY';")+
  routine("inner_bridge",'SELECT public."fixture_api" ();')+
  routine("outer_bridge","SELECT inner_bridge();")+
  routine("cycle_bridge","SELECT outer_bridge(); SELECT cycle_bridge();")+
  routine("unrelated","SELECT not_fixture_api();"));
 assert.deepEqual(report.staticRoutineConsumerFrontiers,[
  [{identity:"public.inner_bridge()",matchedRoutineNames:["fixture_api"]}],
  [{identity:"public.outer_bridge()",matchedRoutineNames:["inner_bridge"]}],
  [{identity:"public.cycle_bridge()",matchedRoutineNames:["outer_bridge"]}],
 ]);
 assert.equal(report.transitiveConsumersVerified,false);
 assert.equal(report.hostedInstallApproved,false);
});

test("blocks the archived support failure, and accepts only the exact corrected shape",()=>{
 const archive=readFileSync(new URL("../supabase/migrations/20261101223000_powerhub_chat_feature_entitlements.sql",import.meta.url),"utf8");
 const original=archive.match(/CREATE OR REPLACE FUNCTION private\.chat_create_inbox_notification_for_message\(\)[\s\S]*?\$function\$([\s\S]*?)\$function\$;/)?.[1];
 assert.ok(original);
 const data=(body=original,helperType="SETOF bigint",table="chat_messages")=>
  "-- Name: chat_create_inbox_notification_for_message(); Type: FUNCTION; Schema: private; Owner: postgres\n"+
  "CREATE FUNCTION private.chat_create_inbox_notification_for_message() RETURNS trigger AS $$"+body+"$$;\n"+
  "-- Name: chat_support_user_ids(); Type: FUNCTION; Schema: private; Owner: postgres\n"+
  "CREATE FUNCTION private.chat_support_user_ids() RETURNS "+helperType+"\n"+
  "-- Name: chat_messages chat_create_inbox_notification_after_message; Type: TRIGGER; Schema: public; Owner: postgres\n"+
  "CREATE TRIGGER chat_create_inbox_notification_after_message AFTER INSERT ON public."+table+
  " FOR EACH ROW EXECUTE FUNCTION private.chat_create_inbox_notification_for_message();\n";
 const repaired=original.replace("FROM private.chat_support_user_ids() AS support_user","FROM private.chat_support_user_ids() AS support_user(id)");
 assert.equal(inspectHostedImport(data()).supportInbox.result,"SUPPORT_INBOX_REPAIR_REQUIRED");
 assert.equal(inspectHostedImport(data(repaired)).supportInbox.result,"SUPPORT_INBOX_CORRECTED_IN_IMPORT");
 for(const dump of [data(repaired+"-- drift"),data(repaired,"bigint"),data(repaired,"another_table"),
  data(repaired).replace("AFTER INSERT","AFTER UPDATE"),
  data(repaired)+"ALTER TABLE public.chat_messages DISABLE TRIGGER chat_create_inbox_notification_after_message;\n"]){
  const results=inspectHostedImport(dump);
  assert.equal(results.supportInbox.result,"SUPPORT_INBOX_SOURCE_UNVERIFIED");
  assert.equal(results.hostedInstallApproved,false);
 }
});
