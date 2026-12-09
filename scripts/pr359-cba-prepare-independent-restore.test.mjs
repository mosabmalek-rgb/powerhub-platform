import {test} from "node:test";
import assert from "node:assert/strict";
import {prepareIndependentRestore} from "./pr359-cba-prepare-independent-restore.mjs";
const managed=["SEQUENCES","FUNCTIONS","TABLES"].flatMap(kind=>["postgres","anon","authenticated","service_role"].map(role=>"ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON "+kind+" TO "+role+";"));
const raw=Buffer.from(["--","-- PostgreSQL database dump","--","","\\restrict abc","","SET row_security = off;","","CREATE SCHEMA public;","","","ALTER SCHEMA public OWNER TO pg_database_owner;","","CREATE TABLE public.t (id bigint);","ALTER TABLE public.t ENABLE ROW LEVEL SECURITY;","GRANT SELECT ON public.t TO authenticated;","ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;",...managed,"","--","-- PostgreSQL database dump complete","--","","\\unrestrict abc",""].join("\n"));
test("prepare exact header changes and preserve verified existing defaults",()=>{
 const before=raw.toString();
 const after=prepareIndependentRestore(raw,raw).toString();
 assert.equal(after,managed.reduce((out,line)=>out.replace(line,"-- verified existing managed default ACL; no change"),before.replace("SET row_security = off;","SET row_security = on;").replace("CREATE SCHEMA public;","CREATE SCHEMA IF NOT EXISTS public;")));
 assert.ok(after.includes("ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;"));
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
