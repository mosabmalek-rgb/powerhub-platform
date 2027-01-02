-- Read-only provider prerequisites. Outputs only reviewed object names, counts, versions and hashes.
-- Run as a separately authorized read-only catalog check, never as an installer.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path = pg_catalog, public, extensions;
WITH provider_functions AS (
 SELECT n.nspname||'.'||p.proname AS symbol,
        pg_get_function_identity_arguments(p.oid) AS signature,
        jsonb_build_object('owner',pg_get_userbyid(p.proowner),'acl',p.proacl,
          'definition',pg_get_functiondef(p.oid),
          'extension',CASE WHEN n.nspname='extensions' THEN
            (SELECT e.extversion FROM pg_extension e WHERE e.extname='pgcrypto') END) AS metadata
 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE p.prokind='f' AND (n.nspname,p.proname) IN
   (('auth','uid'),('realtime','broadcast_changes'),('realtime','send'),('extensions','digest'))
), provider_table AS (
 SELECT 'auth.users' AS symbol,''::text AS signature,
        jsonb_build_object('owner',pg_get_userbyid(c.relowner),'acl',c.relacl,
          'rls',c.relrowsecurity,'forceRls',c.relforcerowsecurity,
          'columns',(SELECT jsonb_agg(jsonb_build_array(a.attname,format_type(a.atttypid,a.atttypmod),a.attnotnull) ORDER BY a.attnum)
           FROM pg_attribute a WHERE a.attrelid=c.oid AND a.attnum>0 AND NOT a.attisdropped)) AS metadata
 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname='auth' AND c.relname='users' AND c.relkind='r'
), provider_opclass AS (
 SELECT 'extensions.gin_trgm_ops' AS symbol,a.amname AS signature,
  jsonb_build_object('owner',pg_get_userbyid(c.opcowner),'input',format_type(c.opcintype,NULL),
    'family',nf.nspname||'.'||f.opfname,'default',c.opcdefault,
    'extension',(SELECT e.extversion FROM pg_extension e WHERE e.extname='pg_trgm')) AS metadata
 FROM pg_opclass c JOIN pg_namespace n ON n.oid=c.opcnamespace
 JOIN pg_am a ON a.oid=c.opcmethod
 JOIN pg_opfamily f ON f.oid=c.opcfamily JOIN pg_namespace nf ON nf.oid=f.opfnamespace
 WHERE n.nspname='extensions' AND c.opcname='gin_trgm_ops' AND a.amname='gin'
), all_symbols AS (
 SELECT * FROM provider_functions UNION ALL SELECT * FROM provider_table UNION ALL SELECT * FROM provider_opclass
)
SELECT jsonb_build_object(
 'format','powerhub-cba-provider-fingerprint-v1',
 'postgresMajor',current_setting('server_version_num')::int / 10000,
 'extensions',(SELECT coalesce(jsonb_object_agg(e.extname,jsonb_build_object('schema',n.nspname,'version',e.extversion)),'{}'::jsonb)
   FROM pg_extension e JOIN pg_namespace n ON n.oid=e.extnamespace WHERE e.extname IN ('pg_trgm','pgcrypto')),
 'symbols',coalesce((SELECT jsonb_object_agg(symbol,jsonb_build_object('variants',variants,'sha256',fingerprint))
   FROM (SELECT symbol,count(*) AS variants,
      encode(sha256(convert_to(jsonb_agg(jsonb_build_array(signature,metadata) ORDER BY signature)::text,'UTF8')),'hex') AS fingerprint
     FROM all_symbols GROUP BY symbol) AS per_symbol),'{}'::jsonb)
)::text;
COMMIT;
