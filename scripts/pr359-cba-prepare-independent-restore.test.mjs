import {test} from "node:test";
import assert from "node:assert/strict";
import {prepareIndependentRestore} from "./pr359-cba-prepare-independent-restore.mjs";
const managed=["SEQUENCES","FUNCTIONS","TABLES"].flatMap(kind=>["postgres","anon","authenticated","service_role"].map(role=>"ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON "+kind+" TO "+role+";"));
const application=["SEQUENCES","FUNCTIONS","TABLES"].flatMap(kind=>["postgres","service_role"].map(role=>"ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON "+kind+" TO "+role+";"));
const raw=Buffer.from(["--","-- PostgreSQL database dump","--","","\\restrict abc","","SET row_security = off;","","CREATE SCHEMA public;","","","ALTER SCHEMA public OWNER TO pg_database_owner;","","CREATE TABLE public.t (id bigint);","ALTER TABLE public.t ENABLE ROW LEVEL SECURITY;","GRANT SELECT ON public.t TO authenticated;",...application,...managed,"","--","-- PostgreSQL database dump complete","--","","\\unrestrict abc",""].join("\n"));
test("prepare exact header changes and preserve verified existing defaults",()=>{
 const before=raw.toString();
 const after=prepareIndependentRestore(raw,raw).toString();
 assert.equal(after,application.reduce((out,line)=>out.replace(line,"-- application creation default checked before object creation"),managed.reduce((out,line)=>out.replace(line,"-- verified existing managed default ACL; no change"),before.replace("SET row_security = off;","SET row_security = on;").replace("CREATE SCHEMA public;","CREATE SCHEMA IF NOT EXISTS public;"))));
 assert.ok(!after.includes("ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;"));
 assert.ok(after.includes("ALTER TABLE public.t ENABLE ROW LEVEL SECURITY;"));
 assert.ok(after.includes("GRANT SELECT ON public.t TO authenticated;"));
 assert.ok(after.includes("\\restrict abc"));
 assert.equal(raw.toString(),before);
});
test("reject drifted headers or duplicate statements",()=>{
 for(const value of [
  raw.toString().replace("CREATE SCHEMA public;","CREATE SCHEMA other;"),
  raw.toString().replace("ALTER SCHEMA public OWNER TO pg_database_owner;","ALTER SCHEMA public OWNER TO postgres;"),
  raw.toString().replace("CREATE SCHEMA public;","CREATE SCHEMA public;\nCREATE SCHEMA public;"),
  raw.toString().replace("SET row_security = off;","SET row_security = off;\nSET row_security = off;"),
 ]) assert.throws(()=>prepareIndependentRestore(Buffer.from(value),raw));
});

test("reject absent, extra or differing managed defaults before writing import SQL",()=>{
 for(const baseline of [
  raw.toString().replace(managed[0],""),
  raw.toString().replace(managed[0],managed[0]+"\n"+managed[0]),
  raw.toString().replace(managed[0],managed[0].replace("GRANT ALL","GRANT USAGE")),
  raw.toString().replace(managed[0],managed[0].replace("TO postgres","TO postgres WITH GRANT OPTION")),
 ]) assert.throws(()=>prepareIndependentRestore(raw,Buffer.from(baseline)),/managed default ACL/);
});

test("restrict verified extra browser defaults before creating application objects",()=>{
 const extra="ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;";
 const baseline=Buffer.from(raw.toString().replace(managed[0],extra+"\n"+managed[0]));
 const after=prepareIndependentRestore(raw,baseline).toString();
 const revoke="ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON FUNCTIONS FROM anon;";
 assert.ok(after.includes(revoke));
 assert.ok(after.indexOf(revoke)<after.indexOf("CREATE TABLE public.t"));
 assert.ok(!after.includes(extra));
 assert.ok(!after.includes("FOR ROLE supabase_admin IN SCHEMA public REVOKE"));
});
test("refuse unexpected baseline grants or missing expected creation defaults",()=>{
 const invalid="ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO unexpected_role;";
 const baseline=raw.toString();
 for(const changed of [baseline.replace(application[0],invalid),baseline.replace(application[0],""),baseline.replace(application[0],application[0]+"\n"+invalid),baseline.replace(application[0],application[0]+"\n"+application[0])]){
   assert.throws(()=>prepareIndependentRestore(raw,Buffer.from(changed)),/application default/);
 }
});
