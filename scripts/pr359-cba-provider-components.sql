-- Read-only provider component diagnostics. Never invokes realtime.send.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path TO pg_catalog, public, extensions;
WITH components AS (
 SELECT n.nspname||'.'||p.proname AS symbol,pg_get_function_identity_arguments(p.oid) AS signature,
  pg_get_userbyid(p.proowner) AS owner,
  encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex') AS definition_sha256,
  encode(sha256(convert_to(coalesce(p.proacl::text,''),'UTF8')),'hex') AS acl_sha256,
  p.prosecdef AS security_definer,p.provolatile::text AS volatility,p.proisstrict AS strict,
  pg_get_function_result(p.oid) AS result_type,
  has_function_privilege('anon',p.oid,'EXECUTE') AS anon_execute,
  has_function_privilege('authenticated',p.oid,'EXECUTE') AS authenticated_execute,
  has_function_privilege('service_role',p.oid,'EXECUTE') AS service_execute
 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE (n.nspname,p.proname) IN (('realtime','send'),('extensions','digest')) AND p.prokind='f'
)
SELECT jsonb_build_object('format','powerhub-cba-provider-components-v1',
 'components',(SELECT jsonb_agg(to_jsonb(c) ORDER BY symbol,signature) FROM components c),
 'digestVectors',jsonb_build_object(
 'text_sha256',encode(extensions.digest('abc'::text,'sha256'),'hex'),
 'bytea_sha256',encode(extensions.digest(decode('616263','hex'),'sha256'),'hex'),
 'empty_sha256',encode(extensions.digest(''::text,'sha256'),'hex'),
 'text_null_strict',extensions.digest(NULL::text,'sha256') IS NULL,
 'bytea_null_strict',extensions.digest(NULL::bytea,'sha256') IS NULL),
 'realtimeSendInvoked',false)::text;
COMMIT;
