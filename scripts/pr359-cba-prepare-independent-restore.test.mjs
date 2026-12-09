import {test} from "node:test";
import assert from "node:assert/strict";
import {prepareIndependentRestore} from "./pr359-cba-prepare-independent-restore.mjs";
const raw=Buffer.from(["--","-- PostgreSQL database dump","--","","\\restrict abc","","SET row_security = off;","","CREATE SCHEMA public;","","","ALTER SCHEMA public OWNER TO pg_database_owner;","","CREATE TABLE public.t (id bigint);","ALTER TABLE public.t ENABLE ROW LEVEL SECURITY;","GRANT SELECT ON public.t TO authenticated;","","--","-- PostgreSQL database dump complete","--","","\\unrestrict abc",""].join("\n"));
test("prepare only the two explicit local import header changes",()=>{
 const before=raw.toString();
 const after=prepareIndependentRestore(raw).toString();
 assert.equal(after,before.replace("SET row_security = off;","SET row_security = on;").replace("CREATE SCHEMA public;","CREATE SCHEMA IF NOT EXISTS public;"));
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
 ]) assert.throws(()=>prepareIndependentRestore(Buffer.from(value)));
});
