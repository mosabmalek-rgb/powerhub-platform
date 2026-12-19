import {test} from "node:test";
import assert from "node:assert/strict";
import {schemaComparisonDigest} from "./pr359-cba-compare-schema-packages.mjs";
function dump(key,body="CREATE TABLE public.sample (id bigint);"){
 return Buffer.from(["--","-- PostgreSQL database dump","--","","\\restrict "+key,"",body,"","--","-- PostgreSQL database dump complete","--","","\\unrestrict "+key,"",""].join("\n"));
}
test("compare only the transport keys",()=>{
 assert.equal(schemaComparisonDigest(dump("abc")),schemaComparisonDigest(dump("def")));
 assert.notEqual(schemaComparisonDigest(dump("abc")),schemaComparisonDigest(dump("abc","CREATE TABLE public.sample (id integer);")));
 assert.notEqual(schemaComparisonDigest(dump("abc")),schemaComparisonDigest(dump("abc","CREATE TABLE public.sample (id bigint);\nGRANT SELECT ON public.sample TO authenticated;")));
});
test("reject malformed transport markers and trailing SQL",()=>{
 for(const raw of [dump("abc").toString().replace("\\unrestrict abc","\\unrestrict bad"),dump("abc").toString().replace("\\restrict abc","\\restrict abc\n\\restrict extra"),dump("abc").toString()+"SELECT 1;\n",dump("abc").toString().replace("-- PostgreSQL database dump complete","-- missing")])assert.throws(()=>schemaComparisonDigest(Buffer.from(raw)));
});
