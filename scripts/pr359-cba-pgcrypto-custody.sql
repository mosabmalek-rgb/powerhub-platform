-- Metadata only: capture exact provenance and effective access for the two
-- digest overloads. No provider grants, ownership, or settings are changed.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout='8s';
SET LOCAL search_path TO pg_catalog,extensions,public;
WITH routines AS (
 SELECT p.oid,p.proowner,p.proacl,pg_get_function_identity_arguments(p.oid) AS signature,
 jsonb_build_object(
  'definition',encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex'),
  'arguments',pg_get_function_identity_arguments(p.oid),'resultType',pg_get_function_result(p.oid),
  'strict',p.proisstrict,'securityDefiner',p.prosecdef,'volatility',p.provolatile,
  'owner',pg_get_userbyid(p.proowner),'aclIsNull',p.proacl IS NULL,
  'rawAclSha256',encode(sha256(convert_to(coalesce(p.proacl::text,''),'UTF8')),'hex'),
  'extension',(SELECT jsonb_build_array(e.extname,e.extversion,ns.nspname)
    FROM pg_depend d JOIN pg_extension e ON d.refclassid='pg_extension'::regclass AND d.refobjid=e.oid
    JOIN pg_namespace ns ON ns.oid=e.extnamespace
    WHERE d.classid='pg_proc'::regclass AND d.objid=p.oid AND d.deptype='e')
 ) AS facts
 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname='extensions' AND p.proname='digest' AND p.prokind='f'
), full_routines AS (
 SELECT signature, facts||jsonb_build_object(
 'acl', (SELECT coalesce(jsonb_agg(jsonb_build_array(pg_get_userbyid(a.grantor),
   CASE WHEN a.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END,a.privilege_type,a.is_grantable)
   ORDER BY pg_get_userbyid(a.grantor),a.grantee,a.privilege_type,a.is_grantable),'[]'::jsonb) FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a),
 'effective',(SELECT jsonb_object_agg(r.rolname,has_function_privilege(r.oid,p.oid,'EXECUTE'))
   FROM pg_roles r WHERE r.rolname IN ('postgres','supabase_admin','dashboard_user','service_role','anon','authenticated'))
 ) AS facts
 FROM routines p
)
SELECT jsonb_build_object(
 'format','powerhub-cba-pgcrypto-custody-v1',
 'serverVersion',current_setting('server_version_num')::int,
 'rows',(SELECT coalesce(jsonb_agg(facts ORDER BY signature),'[]'::jsonb) FROM full_routines),
 'vectors',jsonb_build_array(encode(extensions.digest('abc'::text,'sha256'),'hex'),
   encode(extensions.digest(decode('616263','hex'),'sha256'),'hex'),
   extensions.digest(NULL::text,'sha256') IS NULL,extensions.digest(NULL::bytea,'sha256') IS NULL)
)::text;
ROLLBACK;
