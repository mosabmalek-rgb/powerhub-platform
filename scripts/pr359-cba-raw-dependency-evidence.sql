-- Read-only diagnostic for cross-run catalog comparison. Never changes metadata.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path TO pg_catalog, public;
WITH roots AS (
 SELECT 'pg_class'::regclass::oid AS classid,c.oid AS objid,
 n.nspname||'.'||c.relname||'#'||c.relkind::text AS identity
 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p','v','m','S')
 UNION ALL
 SELECT 'pg_proc'::regclass::oid,p.oid,p.oid::regprocedure::text
 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND p.prokind='f'
), incoming AS (
 SELECT r.identity, jsonb_build_object(
 'peer_catalog',d.classid::regclass::text,'peer_type',s.type,'peer_schema',s.schema,
 'peer_identity',s.identity,'peer_subid',d.objsubid,'root_subid',d.refobjsubid,'dependency',d.deptype
 ) AS edge,
 (d.classid='pg_class'::regclass AND d.refclassid='pg_class'::regclass
 AND d.objsubid=0 AND d.refobjsubid=0 AND d.deptype='i'
 AND t.relkind='t' AND t.relnamespace=to_regnamespace('pg_toast')
 AND parent.reltoastrelid=t.oid AND s.schema='pg_toast') IS TRUE AS verified_toast
 FROM roots r JOIN pg_depend d ON d.refclassid=r.classid AND d.refobjid=r.objid
 CROSS JOIN LATERAL pg_identify_object(d.classid,d.objid,d.objsubid) s
 LEFT JOIN pg_class t ON d.classid='pg_class'::regclass AND t.oid=d.objid
 LEFT JOIN pg_class parent ON r.classid='pg_class'::regclass AND parent.oid=r.objid
), normalized AS (
 SELECT identity,edge,verified_toast,
 CASE WHEN verified_toast THEN jsonb_set(edge,'{peer_identity}',to_jsonb('verified_toast_of:'||identity)) ELSE edge END AS structural_edge
 FROM incoming
), summary AS (
 SELECT identity,count(*) AS edge_count,count(*) FILTER(WHERE verified_toast) AS verified_toast_edges,
 encode(extensions.digest(string_agg(edge::text,E'\n' ORDER BY edge::text),'sha256'),'hex') AS raw_sha256,
 encode(extensions.digest(string_agg(structural_edge::text,E'\n' ORDER BY structural_edge::text),'sha256'),'hex') AS structural_sha256
 FROM normalized GROUP BY identity
), complete AS (
 SELECT r.identity,coalesce(s.edge_count,0) AS edge_count,
 coalesce(s.verified_toast_edges,0) AS verified_toast_edges,
 coalesce(s.raw_sha256,encode(extensions.digest('','sha256'),'hex')) AS raw_sha256,
 coalesce(s.structural_sha256,encode(extensions.digest('','sha256'),'hex')) AS structural_sha256
 FROM roots r LEFT JOIN summary s ON s.identity=r.identity
)
SELECT jsonb_build_object('format','cba-raw-incoming-dependency-evidence-v2','releaseAuthorized',false,
 'rows',coalesce(jsonb_agg(to_jsonb(complete) ORDER BY identity),'[]'::jsonb)) FROM complete;
ROLLBACK;
