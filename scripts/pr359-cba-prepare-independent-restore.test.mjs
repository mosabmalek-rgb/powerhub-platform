import {test} from "node:test";
import assert from "node:assert/strict";
import {prepareIndependentRestore,globalFunctionDefaultPlan,preserveReviewedTableRepresentation,reviewedOwnerAclPlan} from "./pr359-cba-prepare-independent-restore.mjs";
const globalDefault={role:"postgres",scope:"<global>",objectType:"f",grants:[{grantor:"postgres",grantee:"postgres",privilege:"EXECUTE",grantable:false}]};
const catalog={creationDefaults:[globalDefault]};
const prepare=(source,baseline)=>prepareIndependentRestore(source,baseline,catalog,{creationDefaults:[]});
const managed=["SEQUENCES","FUNCTIONS","TABLES"].flatMap(kind=>["postgres","anon","authenticated","service_role"].map(role=>"ALTER DEFAULT PRIVILEGES FOR ROLE supabase_admin IN SCHEMA public GRANT ALL ON "+kind+" TO "+role+";"));
const application=["SEQUENCES","FUNCTIONS","TABLES"].flatMap(kind=>["postgres","service_role"].map(role=>"ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON "+kind+" TO "+role+";"));
const raw=Buffer.from(["--","-- PostgreSQL database dump","--","","\\restrict abc","","SET row_security = off;","","CREATE SCHEMA public;","","","ALTER SCHEMA public OWNER TO pg_database_owner;","","CREATE TABLE public.t (id bigint);","ALTER TABLE public.t ENABLE ROW LEVEL SECURITY;","GRANT SELECT ON public.t TO authenticated;",...application,...managed,"","--","-- PostgreSQL database dump complete","--","","\\unrestrict abc",""].join("\n"));
test("create objects under built-in defaults and restore exact source defaults afterwards",()=>{
 const before=raw.toString();
 const after=prepare(raw,raw).toString();
 const create=after.indexOf("CREATE TABLE public.t");
 const end=after.indexOf("-- PostgreSQL database dump complete");
 assert.ok(create>0 && end>create);
 for(const line of application){
   const revoke=line.replace(" GRANT ALL ON "," REVOKE ALL ON ").replace(" TO "," FROM ");
   assert.ok(after.indexOf(revoke)>0 && after.indexOf(revoke)<create);
   assert.ok(after.indexOf(line)>create && after.indexOf(line)<end);
   assert.equal(after.split(line).length,2);
 }
 for(const line of managed)assert.ok(!after.includes(line));
 assert.ok(after.includes("CREATE SCHEMA IF NOT EXISTS public;"));
 assert.ok(after.includes("SET row_security = on;"));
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
 ]) assert.throws(()=>prepare(Buffer.from(value),raw));
});

test("reject absent, extra or differing managed defaults before writing import SQL",()=>{
 for(const baseline of [
  raw.toString().replace(managed[0],""),
  raw.toString().replace(managed[0],managed[0]+"\n"+managed[0]),
  raw.toString().replace(managed[0],managed[0].replace("GRANT ALL","GRANT USAGE")),
  raw.toString().replace(managed[0],managed[0].replace("TO postgres","TO postgres WITH GRANT OPTION")),
 ]) assert.throws(()=>prepare(raw,Buffer.from(baseline)),/managed default ACL/);
});

test("restrict verified extra browser defaults before creating application objects",()=>{
 const extra="ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;";
 const baseline=Buffer.from(raw.toString().replace(managed[0],extra+"\n"+managed[0]));
 const after=prepare(raw,baseline).toString();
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
   assert.throws(()=>prepare(raw,Buffer.from(changed)),/application default/);
 }
});

test("reconcile missing global function default only from exact source metadata",()=>{
 const empty={creationDefaults:[]};
 const plan=globalFunctionDefaultPlan(catalog,empty);
 assert.equal(plan.length,1);
 assert.throws(()=>globalFunctionDefaultPlan(catalog,catalog),/baseline global default/);
 const after=prepareIndependentRestore(raw,raw,catalog,empty).toString();
 assert.ok(after.indexOf(plan[0])>after.indexOf("ALTER SCHEMA public OWNER"));
 assert.ok(after.indexOf(plan[0])>after.indexOf("CREATE TABLE public.t"));
 assert.ok(after.indexOf(plan[0])>after.lastIndexOf(application[application.length-1]));
 assert.ok(after.indexOf(plan[0])<after.indexOf("-- PostgreSQL database dump complete"));
 assert.throws(()=>globalFunctionDefaultPlan(empty,empty),/source global default/);
 assert.throws(()=>globalFunctionDefaultPlan(catalog,{creationDefaults:[{...globalDefault,grants:[]}]}),/baseline global default/);
 assert.throws(()=>globalFunctionDefaultPlan(catalog,{creationDefaults:[globalDefault,globalDefault]}),/baseline global default/);
});

test("reproduces only the verified physical dropped slot in a newly created empty table",()=>{
 const lines=["CREATE TABLE public.tenants (","    id bigint NOT NULL,","    name text NOT NULL,","    slug text NOT NULL,","    status text NOT NULL,","    created_at timestamp with time zone",");"];
 const layout={schema:"public",kind:"relation",id:"public.tenants#r",slots:[
   {number:1,name:"id",dropped:false},{number:2,name:"name",dropped:false},
   {number:3,name:"slug",dropped:false},{number:4,name:"status",dropped:false},
   {number:5,name:null,dropped:true},{number:6,name:"created_at",dropped:false}]};
 const next=preserveReviewedTableRepresentation([...lines],{reviewedColumnLayouts:[layout]});
 assert.equal(next[5],"    __cba_restore_dropped_slot boolean,");
 assert.equal(next.at(-1),"ALTER TABLE ONLY public.tenants DROP COLUMN __cba_restore_dropped_slot;");
 assert.throws(()=>preserveReviewedTableRepresentation([...lines],{}),/slot evidence/);
 assert.throws(()=>preserveReviewedTableRepresentation([...lines].map(l=>l.replace("slug text","other text")),{reviewedColumnLayouts:[layout]}),/live column order/);
 assert.ok(!lines.join("\n").includes("__cba_restore"));
});
test("only source-verified owner ACL representation is materialized",()=>{
 const lines=["CREATE SEQUENCE public.generator_fuel_alert_settings_id_seq"];
 const object={schema:"public",kind:"relation",id:"public.generator_fuel_alert_settings_id_seq#S",owner:"postgres",extension_name:"",relkind:"S",acl_is_null:false,
 acl_sha256:"4122d7a674a03821a0bb7eeac2f5a9d39469dc13a324ec8b5cd0ac0231f13d16",
 acl_grants:["SELECT","UPDATE","USAGE"].map(p=>["postgres","postgres",p,false])};
 assert.deepEqual(reviewedOwnerAclPlan({objects:[object]},lines),["GRANT ALL PRIVILEGES ON SEQUENCE public.generator_fuel_alert_settings_id_seq TO postgres;"]);
 assert.throws(()=>reviewedOwnerAclPlan({objects:[{...object,acl_grants:[...object.acl_grants,["postgres","anon","SELECT",false]]}]},lines),/owner-only ACL changed/);
 assert.throws(()=>reviewedOwnerAclPlan({objects:[{...object,owner:"anon"}]},lines));
 assert.throws(()=>reviewedOwnerAclPlan({objects:[]},lines),/evidence required/);
});
test("reconstructs the original BETWEEN expression only for the exact reviewed constraint",()=>{
 const check="    CONSTRAINT platform_announcements_audience_roles_check CHECK ((((cardinality(audience_roles) >= 1) AND (cardinality(audience_roles) <= 7)) AND (audience_roles <@ ARRAY['all'::text, 'owner'::text, 'manager'::text, 'accountant'::text, 'collector'::text, 'technician'::text, 'viewer'::text, 'platform_owner'::text, 'platform_admin'::text, 'finance_admin'::text]) AND ((('all'::text = ANY (audience_roles)) AND (cardinality(audience_roles) = 1)) OR (NOT ('all'::text = ANY (audience_roles)))))),";
 const lines=["CREATE TABLE public.platform_announcements (",check,");"];
 const next=preserveReviewedTableRepresentation([...lines],{});
 assert.ok(next[1].includes("(cardinality(audience_roles) BETWEEN 1 AND 7)"));
 assert.ok(!next[1].includes("cardinality(audience_roles) >= 1"));
 assert.throws(()=>preserveReviewedTableRepresentation([lines[0],check.replace("<= 7","<= 8"),lines[2]],{}),/check changed/);
 assert.equal(lines[1],check);
});

test("recognizes reviewed identity sequence definitions and rejects missing or ambiguous creation evidence",()=>{
 const names=["generator_fuel_alert_setting_operations","generator_fuel_alert_settings","powerhub_fuel_alert_dispatches"];
 const objects=names.map(name=>({schema:"public",kind:"relation",id:"public."+name+"_id_seq#S",owner:"postgres",extension_name:"",relkind:"S",acl_is_null:false,
 acl_sha256:"4122d7a674a03821a0bb7eeac2f5a9d39469dc13a324ec8b5cd0ac0231f13d16",
 acl_grants:["SELECT","UPDATE","USAGE"].map(p=>["postgres","postgres",p,false])}));
 const lines=names.flatMap(name=>["ALTER TABLE public."+name+" ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (","    SEQUENCE NAME public."+name+"_id_seq","    START WITH 1","    INCREMENT BY 1",");"]);
 assert.deepEqual(reviewedOwnerAclPlan({objects},lines),names.map(name=>"GRANT ALL PRIVILEGES ON SEQUENCE public."+name+"_id_seq TO postgres;"));
 assert.throws(()=>reviewedOwnerAclPlan({objects},lines.slice(5)),/creation evidence changed/);
 assert.throws(()=>reviewedOwnerAclPlan({objects},lines.map(l=>l.replace("ALTER COLUMN id ","ALTER COLUMN other "))),/creation evidence changed/);
 assert.throws(()=>reviewedOwnerAclPlan({objects},[...lines,...lines.slice(0,5)]),/creation evidence changed/);
});
