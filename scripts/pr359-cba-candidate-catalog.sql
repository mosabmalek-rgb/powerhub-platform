-- Candidate-only catalog identities. Read-only metadata comparison using the historical R4 fingerprint algorithms.
-- Catalog-structure hashes are NOT complete executable relation DDL.
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path TO pg_catalog, public;
WITH functions AS (
 SELECT jsonb_build_object(
   'id',p.oid::regprocedure::text, 'kind','function', 'schema',n.nspname, 'name',p.proname,
   'owner',pg_get_userbyid(p.proowner),
   'extension_name',coalesce((SELECT e.extname FROM pg_depend d
       JOIN pg_extension e ON e.oid=d.refobjid
       WHERE d.classid='pg_proc'::regclass AND d.objid=p.oid
         AND d.refclassid='pg_extension'::regclass AND d.deptype='e'
       LIMIT 1),''),
   'definition_sha256',encode(extensions.digest(pg_get_functiondef(p.oid),'sha256'),'hex'),
   'acl_sha256',encode(extensions.digest(coalesce(p.proacl::text,''),'sha256'),'hex'),
   'acl_is_null',p.proacl IS NULL,
   'acl_grants',(SELECT coalesce(jsonb_agg(jsonb_build_array(pg_get_userbyid(g.grantor),
          CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(g.grantee) END,
          g.privilege_type,g.is_grantable)
        ORDER BY pg_get_userbyid(g.grantor),CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(g.grantee) END,g.privilege_type,g.is_grantable),'[]'::jsonb)
        FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) g),
   'normalized_acl_sha256',encode(extensions.digest((SELECT coalesce(jsonb_agg(jsonb_build_object(
        'grantor',pg_get_userbyid(g.grantor),'grantee',CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(g.grantee) END,
        'privilege',g.privilege_type,'grantable',g.is_grantable)
        ORDER BY pg_get_userbyid(g.grantor),CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(g.grantee) END,g.privilege_type,g.is_grantable),'[]'::jsonb)::text
        FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) g),'sha256'),'hex'),
   'security_definer',p.prosecdef,
   'anon_execute',has_function_privilege('anon',p.oid,'EXECUTE'),
   'authenticated_execute',has_function_privilege('authenticated',p.oid,'EXECUTE')
 ) AS object
 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND p.prokind='f'
), relations AS (
 SELECT jsonb_build_object(
   'id',n.nspname||'.'||c.relname||'#'||c.relkind::text, 'kind','relation',
   'schema',n.nspname, 'name',c.relname, 'relkind',c.relkind::text,
   'owner',pg_get_userbyid(c.relowner),
   'extension_name',coalesce((SELECT e.extname FROM pg_depend d
       JOIN pg_extension e ON e.oid=d.refobjid
       WHERE d.classid='pg_class'::regclass AND d.objid=c.oid
         AND d.refclassid='pg_extension'::regclass AND d.deptype='e'
       LIMIT 1),''),
   'acl_sha256',encode(extensions.digest(coalesce(c.relacl::text,''),'sha256'),'hex'),
   'acl_is_null',c.relacl IS NULL,
   'acl_grants',(SELECT coalesce(jsonb_agg(jsonb_build_array(pg_get_userbyid(g.grantor),
          CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(g.grantee) END,
          g.privilege_type,g.is_grantable)
        ORDER BY pg_get_userbyid(g.grantor),CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(g.grantee) END,g.privilege_type,g.is_grantable),'[]'::jsonb)
        FROM aclexplode(coalesce(c.relacl,acldefault(CASE WHEN c.relkind='S' THEN 's'::"char" ELSE 'r'::"char" END,c.relowner))) g),
   'normalized_acl_sha256',encode(extensions.digest((SELECT coalesce(jsonb_agg(jsonb_build_object(
        'grantor',pg_get_userbyid(g.grantor),'grantee',CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(g.grantee) END,
        'privilege',g.privilege_type,'grantable',g.is_grantable)
        ORDER BY pg_get_userbyid(g.grantor),CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(g.grantee) END,g.privilege_type,g.is_grantable),'[]'::jsonb)::text
        FROM aclexplode(coalesce(c.relacl,acldefault(CASE WHEN c.relkind='S' THEN 's'::"char" ELSE 'r'::"char" END,c.relowner))) g),'sha256'),'hex'),
   'rls',c.relrowsecurity, 'force_rls',c.relforcerowsecurity,
   'catalog_structure_not_full_ddl',true,
   'catalog_structure_sha256',encode(extensions.digest(
      jsonb_build_object(
        'relkind',c.relkind::text,'owner',pg_get_userbyid(c.relowner),
        'rls',c.relrowsecurity,'force_rls',c.relforcerowsecurity,
        'relacl',c.relacl::text,'reloptions',c.reloptions,
        'persistence',c.relpersistence,'partition',c.relispartition,
        'partition_bound',CASE WHEN c.relispartition THEN pg_get_expr(c.relpartbound,c.oid) ELSE NULL END,
        'viewdef',CASE WHEN c.relkind IN ('v','m') THEN pg_get_viewdef(c.oid,true) ELSE NULL END,
        'columns',(SELECT coalesce(jsonb_agg(jsonb_build_object(
             'number',a.attnum,'name',a.attname,'type',format_type(a.atttypid,a.atttypmod),
             'nullable',NOT a.attnotnull,'identity',a.attidentity,
             'generated',a.attgenerated,'default',pg_get_expr(d.adbin,d.adrelid),
             'acl',a.attacl::text) ORDER BY a.attnum),'[]'::jsonb)
          FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid=a.attrelid AND d.adnum=a.attnum
          WHERE a.attrelid=c.oid AND a.attnum>0 AND NOT a.attisdropped),
        'indexes',(SELECT coalesce(jsonb_agg(jsonb_build_object(
             'identity',i.indexrelid::regclass::text,'def',pg_get_indexdef(i.indexrelid),
             'valid',i.indisvalid,'ready',i.indisready) ORDER BY i.indexrelid::regclass::text),'[]'::jsonb)
          FROM pg_index i WHERE i.indrelid=c.oid),
        'constraints',(SELECT coalesce(jsonb_agg(jsonb_build_object(
             'identity',co.conname,'def',pg_get_constraintdef(co.oid,true),
             'validated',co.convalidated,'deferrable',co.condeferrable,
             'deferred',co.condeferred) ORDER BY co.conname),'[]'::jsonb)
          FROM pg_constraint co WHERE co.conrelid=c.oid),
        'policies',(SELECT coalesce(jsonb_agg(jsonb_build_object(
             'identity',po.polname,'cmd',po.polcmd,'permissive',po.polpermissive,
             'using',pg_get_expr(po.polqual,po.polrelid),
             'check',pg_get_expr(po.polwithcheck,po.polrelid),
             'roles',(SELECT coalesce(jsonb_agg(pg_get_userbyid(r) ORDER BY pg_get_userbyid(r)),'[]'::jsonb)
                  FROM unnest(po.polroles) r)) ORDER BY po.polname),'[]'::jsonb)
          FROM pg_policy po WHERE po.polrelid=c.oid),
        'triggers',(SELECT coalesce(jsonb_agg(jsonb_build_object(
             'identity',t.tgname,'def',pg_get_triggerdef(t.oid,true),
             'enabled',t.tgenabled) ORDER BY t.tgname),'[]'::jsonb)
          FROM pg_trigger t WHERE t.tgrelid=c.oid AND NOT t.tgisinternal),
        'sequence',(SELECT to_jsonb(s)-'seqrelid'-'seqtypid'||
              jsonb_build_object('type',format_type(s.seqtypid,NULL))
              FROM pg_sequence s WHERE s.seqrelid=c.oid),
        'parent_relations',(SELECT coalesce(jsonb_agg(ip.inhparent::regclass::text
              ORDER BY ip.inhparent::regclass::text),'[]'::jsonb)
              FROM pg_inherits ip WHERE ip.inhrelid=c.oid)
      )::text,'sha256'),'hex'),
   'normalized_catalog_structure_sha256',encode(extensions.digest(
      jsonb_build_object(
        'relkind',c.relkind::text,'owner',pg_get_userbyid(c.relowner),
        'rls',c.relrowsecurity,'force_rls',c.relforcerowsecurity,
        'relacl',encode(extensions.digest((SELECT coalesce(jsonb_agg(jsonb_build_object(
        'grantor',pg_get_userbyid(g.grantor),'grantee',CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(g.grantee) END,
        'privilege',g.privilege_type,'grantable',g.is_grantable)
        ORDER BY pg_get_userbyid(g.grantor),CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(g.grantee) END,g.privilege_type,g.is_grantable),'[]'::jsonb)::text
        FROM aclexplode(coalesce(c.relacl,acldefault(CASE WHEN c.relkind='S' THEN 's'::"char" ELSE 'r'::"char" END,c.relowner))) g),'sha256'),'hex'),'reloptions',c.reloptions,
        'persistence',c.relpersistence,'partition',c.relispartition,
        'partition_bound',CASE WHEN c.relispartition THEN pg_get_expr(c.relpartbound,c.oid) ELSE NULL END,
        'viewdef',CASE WHEN c.relkind IN ('v','m') THEN pg_get_viewdef(c.oid,true) ELSE NULL END,
        'columns',(SELECT coalesce(jsonb_agg(jsonb_build_object(
             -- Only the two source-reviewed legacy plan removals can change
             -- physical positions here. Preserve strict attnum above, and
             -- compare ordered live columns in this diagnostic hash.
             'number',CASE WHEN n.nspname='public' AND c.relname IN ('tenants','tenant_subscriptions')
                THEN (SELECT count(*) FROM pg_attribute live WHERE live.attrelid=c.oid
                       AND live.attnum>0 AND NOT live.attisdropped AND live.attnum<=a.attnum)
                ELSE a.attnum END,'name',a.attname,'type',format_type(a.atttypid,a.atttypmod),
             'nullable',NOT a.attnotnull,'identity',a.attidentity,
             'generated',a.attgenerated,'default',pg_get_expr(d.adbin,d.adrelid),
             'acl',(SELECT coalesce(jsonb_agg(jsonb_build_array(
                 pg_get_userbyid(g.grantor),CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(g.grantee) END,
                 g.privilege_type,g.is_grantable)
                 ORDER BY pg_get_userbyid(g.grantor),CASE WHEN g.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(g.grantee) END,g.privilege_type,g.is_grantable),'[]'::jsonb)
                 FROM aclexplode(CASE WHEN cardinality(a.attacl)>0 THEN a.attacl ELSE NULL::aclitem[] END) g)) ORDER BY a.attnum),'[]'::jsonb)
          FROM pg_attribute a LEFT JOIN pg_attrdef d ON d.adrelid=a.attrelid AND d.adnum=a.attnum
          WHERE a.attrelid=c.oid AND a.attnum>0 AND NOT a.attisdropped),
        'indexes',(SELECT coalesce(jsonb_agg(jsonb_build_object(
             'identity',i.indexrelid::regclass::text,'def',pg_get_indexdef(i.indexrelid),
             'valid',i.indisvalid,'ready',i.indisready) ORDER BY i.indexrelid::regclass::text),'[]'::jsonb)
          FROM pg_index i WHERE i.indrelid=c.oid),
        'constraints',(SELECT coalesce(jsonb_agg(jsonb_build_object(
             'identity',co.conname,'def',pg_get_constraintdef(co.oid,true),
             'validated',co.convalidated,'deferrable',co.condeferrable,
             'deferred',co.condeferred) ORDER BY co.conname),'[]'::jsonb)
          FROM pg_constraint co WHERE co.conrelid=c.oid),
        'policies',(SELECT coalesce(jsonb_agg(jsonb_build_object(
             'identity',po.polname,'cmd',po.polcmd,'permissive',po.polpermissive,
             'using',pg_get_expr(po.polqual,po.polrelid),
             'check',pg_get_expr(po.polwithcheck,po.polrelid),
             'roles',(SELECT coalesce(jsonb_agg(pg_get_userbyid(r) ORDER BY pg_get_userbyid(r)),'[]'::jsonb)
                  FROM unnest(po.polroles) r)) ORDER BY po.polname),'[]'::jsonb)
          FROM pg_policy po WHERE po.polrelid=c.oid),
        'triggers',(SELECT coalesce(jsonb_agg(jsonb_build_object(
             'identity',t.tgname,'def',pg_get_triggerdef(t.oid,true),
             'enabled',t.tgenabled) ORDER BY t.tgname),'[]'::jsonb)
          FROM pg_trigger t WHERE t.tgrelid=c.oid AND NOT t.tgisinternal),
        'sequence',(SELECT to_jsonb(s)-'seqrelid'-'seqtypid'||
              jsonb_build_object('type',format_type(s.seqtypid,NULL))
              FROM pg_sequence s WHERE s.seqrelid=c.oid),
        'parent_relations',(SELECT coalesce(jsonb_agg(ip.inhparent::regclass::text
              ORDER BY ip.inhparent::regclass::text),'[]'::jsonb)
              FROM pg_inherits ip WHERE ip.inhrelid=c.oid)
      )::text,'sha256'),'hex')
 ) AS object
 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p','v','m','S')
), objects AS (
 SELECT object FROM functions UNION ALL SELECT object FROM relations
), application_nodes AS (
 -- Stable identities, never compare cluster-specific OIDs. Only direct
 -- catalog-recorded dependencies between extracted application objects.
 SELECT 'pg_proc'::regclass::oid AS class_id,p.oid AS object_id,n.nspname::text AS schema_name,
        'function'::text AS kind,p.oid::regprocedure::text AS identity
 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND p.prokind='f'
 UNION ALL
 SELECT 'pg_class'::regclass::oid,c.oid,n.nspname::text,'relation',
        n.nspname||'.'||c.relname||'#'||c.relkind::text
 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p','v','m','S')
), application_edges AS (
 SELECT src.schema_name AS src_schema,src.kind AS src_kind,src.identity AS src_identity,
        dst.schema_name AS dst_schema,dst.kind AS dst_kind,dst.identity AS dst_identity,
        d.objsubid AS source_slot,d.refobjsubid AS target_slot,d.deptype::text AS dependency_type
 FROM pg_depend d
 JOIN application_nodes src ON src.class_id=d.classid AND src.object_id=d.objid
 JOIN application_nodes dst ON dst.class_id=d.refclassid AND dst.object_id=d.refobjid
), directional_edges AS (
 SELECT src_schema AS schema_name,src_kind AS kind,src_identity AS identity,
        jsonb_build_array('out',dst_schema,dst_kind,dst_identity,source_slot,target_slot,dependency_type) AS edge
 FROM application_edges
 UNION ALL
 SELECT dst_schema,dst_kind,dst_identity,
        jsonb_build_array('in',src_schema,src_kind,src_identity,target_slot,source_slot,dependency_type)
 FROM application_edges
), edge_summary AS (
 SELECT schema_name,kind,identity,count(*) AS edge_count,
        encode(extensions.digest(jsonb_agg(edge ORDER BY edge)::text,'sha256'),'hex') AS edge_hash
 FROM directional_edges GROUP BY schema_name,kind,identity
), enriched AS (
 SELECT o.object||jsonb_build_object('directApplicationDependencies',jsonb_build_object(
   'count',coalesce(e.edge_count,0),
   'sha256',coalesce(e.edge_hash,encode(extensions.digest('[]','sha256'),'hex'))
 )) AS object
 FROM objects o LEFT JOIN edge_summary e ON e.schema_name=o.object->>'schema'
   AND e.kind=o.object->>'kind' AND e.identity=o.object->>'id'
), roots AS (
 SELECT 'pg_class'::regclass::oid AS classid,c.oid AS objid,
   n.nspname||'.'||c.relname||'#'||c.relkind::text AS identity,
   'relation'::text AS kind
 FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND c.relkind IN ('r','p','v','m','S')
 UNION ALL
 SELECT 'pg_proc'::regclass::oid,p.oid,p.oid::regprocedure::text,
   'function'::text
 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname IN ('public','private','powerhub_private') AND p.prokind='f'
), adjacency AS (
 SELECT a.identity,'incoming'::text AS direction,
   jsonb_build_object(
     'peer_catalog',d.classid::regclass::text,
     'peer_type',src.type,'peer_schema',src.schema,'peer_identity',src.identity,
     'peer_subid',d.objsubid,'root_subid',d.refobjsubid,'dependency',d.deptype
   ) AS edge,src.schema AS peer_schema,src.identity AS peer_identity
 FROM roots a JOIN pg_depend d ON d.refclassid=a.classid AND d.refobjid=a.objid
 CROSS JOIN LATERAL pg_identify_object(d.classid,d.objid,d.objsubid) src
 UNION ALL
 SELECT a.identity,'outgoing',
   jsonb_build_object(
     'peer_catalog',d.refclassid::regclass::text,
     'peer_type',target.type,'peer_schema',target.schema,'peer_identity',target.identity,
     'peer_subid',d.refobjsubid,'root_subid',d.objsubid,'dependency',d.deptype
   ),target.schema,target.identity
 FROM roots a JOIN pg_depend d ON d.classid=a.classid AND d.objid=a.objid
 CROSS JOIN LATERAL pg_identify_object(d.refclassid,d.refobjid,d.refobjsubid) target
), summary AS (
 SELECT identity,direction,
   count(*)::int AS edge_count,
   count(*) FILTER (WHERE peer_schema IN (
      'auth','storage','realtime','vault','extensions','cron','net',
      'supabase_migrations','supabase_functions'))::int AS managed_peer_edges,
   count(*) FILTER (WHERE peer_identity IS NULL)::int AS unidentified_peer_edges,
   encode(extensions.digest(coalesce(string_agg(edge::text,E'\n'
      ORDER BY edge::text),''),'sha256'),'hex') AS sha256
 FROM adjacency GROUP BY identity,direction
), entries AS (
 SELECT r.identity,r.kind,
   coalesce(i.edge_count,0)::int AS incoming_edges,
   coalesce(o.edge_count,0)::int AS outgoing_edges,
   coalesce(i.managed_peer_edges,0)::int AS managed_incoming,
   coalesce(o.managed_peer_edges,0)::int AS managed_outgoing,
   coalesce(i.unidentified_peer_edges,0)::int AS unidentified_incoming,
   coalesce(o.unidentified_peer_edges,0)::int AS unidentified_outgoing,
   coalesce(i.sha256,encode(extensions.digest('','sha256'),'hex')) AS incoming_sha256,
   coalesce(o.sha256,encode(extensions.digest('','sha256'),'hex')) AS outgoing_sha256
 FROM roots r LEFT JOIN summary i ON i.identity=r.identity AND i.direction='incoming'
 LEFT JOIN summary o ON o.identity=r.identity AND o.direction='outgoing'
), verified AS (
 SELECT count(*) AS total,
        count(*) FILTER (WHERE object->>'kind'='function') AS fn_total,
        count(*) FILTER (WHERE object->>'kind'='relation') AS rel_total,
        count(DISTINCT object->>'id') AS distinct_ids,
        jsonb_agg(object ORDER BY object->>'schema',object->>'kind',object->>'id') AS items
 FROM enriched
)
SELECT jsonb_build_object(
 'schemas',(SELECT jsonb_agg(nspname ORDER BY nspname) FROM pg_namespace
   WHERE nspname IN ('public','private','powerhub_private')),
 'objects',coalesce(items,'[]'::jsonb),
 -- Exact archived R4 root adjacency algorithm, separate from strict
 -- application-only restore parity. Never infer caller closure from this.
 'archivedAlgorithmRootDependencies',(
   SELECT coalesce(jsonb_agg(to_jsonb(entries) ORDER BY identity),'[]'::jsonb) FROM entries
 ),
 -- Preserve the literal members feeding historical incoming digests. Keep
 -- PostgreSQL's text ordering/serialization so external consumers can hash
 -- the actual byte sequence without emulating the database collation.
 'incomingRelationEdgePayloads',(
   SELECT coalesce(jsonb_agg(jsonb_build_object('identity',x.identity,'payload',x.payload)
     ORDER BY x.identity),'[]'::jsonb)
   FROM (
     SELECT a.identity,string_agg(a.edge::text,E'\n' ORDER BY a.edge::text) AS payload
     FROM adjacency a JOIN roots r ON r.identity=a.identity
     WHERE r.kind='relation' AND a.direction='incoming'
     GROUP BY a.identity
   ) x
 ),
 -- Enumerate actual managed-schema peers, not just root-level digests.
 -- Group duplicate edges explicitly so the report accounts for every edge.
 'managedRootDependencyEdges',(
   SELECT coalesce(jsonb_agg(jsonb_build_object(
     'identity',m.identity,'direction',m.direction,'peerSchema',m.peer_schema,
     'peer',m.edge,'multiplicity',m.multiplicity)
     ORDER BY m.identity,m.direction,m.peer_schema,m.edge),'[]'::jsonb)
   FROM (
     SELECT identity,direction,peer_schema,edge,count(*)::int AS multiplicity
     FROM adjacency
     WHERE peer_schema IN ('auth','storage','realtime','vault','extensions','cron','net',
       'supabase_migrations','supabase_functions')
     GROUP BY identity,direction,peer_schema,edge
   ) m
 ),

 -- Table-owned catalog objects can carry dependencies that are not on the
 -- table root itself (foreign keys, indexes, policies, rules and defaults).
 -- Keep this evidence separate from the historical root digest algorithm.
 'managedChildDependencyEdges',(
   WITH children AS (
     SELECT 'pg_constraint'::regclass::oid AS classid,c.oid AS objid,c.conrelid AS relation_id
     FROM pg_constraint c WHERE c.conrelid<>0
     UNION ALL SELECT 'pg_class'::regclass::oid,i.indexrelid,i.indrelid FROM pg_index i
     UNION ALL SELECT 'pg_policy'::regclass::oid,p.oid,p.polrelid FROM pg_policy p
     UNION ALL SELECT 'pg_trigger'::regclass::oid,t.oid,t.tgrelid FROM pg_trigger t WHERE NOT t.tgisinternal
     UNION ALL SELECT 'pg_rewrite'::regclass::oid,r.oid,r.ev_class FROM pg_rewrite r
     UNION ALL SELECT 'pg_attrdef'::regclass::oid,a.oid,a.adrelid FROM pg_attrdef a
   ), observations AS (
     SELECT n.nspname||'.'||c.relname||'#'||c.relkind::text AS identity,
       jsonb_build_object('childType',child.type,'childIdentity',child.identity,
         'peerType',peer.type,'peerSchema',peer.schema,'peerIdentity',peer.identity,
         'dependency',d.deptype::text) AS edge
     FROM children k JOIN pg_class c ON c.oid=k.relation_id
     JOIN pg_namespace n ON n.oid=c.relnamespace
     JOIN pg_depend d ON d.classid=k.classid AND d.objid=k.objid
     CROSS JOIN LATERAL pg_identify_object(k.classid,k.objid,d.objsubid) child
     CROSS JOIN LATERAL pg_identify_object(d.refclassid,d.refobjid,d.refobjsubid) peer
     WHERE n.nspname IN ('public','private','powerhub_private')
       AND c.relkind IN ('r','p','v','m','S')
       AND peer.schema IN ('auth','storage','realtime','vault','extensions','cron','net',
         'supabase_migrations','supabase_functions')
   ), grouped AS (
     SELECT identity,edge,count(*)::int AS multiplicity
     FROM observations GROUP BY identity,edge
   )
   SELECT coalesce(jsonb_agg(jsonb_build_object('identity',identity,'edge',edge,
     'multiplicity',multiplicity) ORDER BY identity,edge),'[]'::jsonb)
   FROM grouped
 ),
 -- Separate evidence: raw positions including removed slots, without
 -- weakening the existing strict object fingerprints.
 'reviewedColumnLayouts',(
   SELECT coalesce(jsonb_agg(jsonb_build_object('schema',n.nspname,'kind','relation',
     'id',n.nspname||'.'||c.relname||'#'||c.relkind::text,
     'slots',(SELECT coalesce(jsonb_agg(jsonb_build_object('number',a.attnum,
       'dropped',a.attisdropped,'name',CASE WHEN a.attisdropped THEN NULL ELSE a.attname::text END)
       ORDER BY a.attnum),'[]'::jsonb) FROM pg_attribute a WHERE a.attrelid=c.oid AND a.attnum>0))
     ORDER BY c.relname),'[]'::jsonb)
   FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
   WHERE n.nspname='public' AND c.relname IN ('tenants','tenant_subscriptions') AND c.relkind='r'
 ),
 'creationDefaults',(
   SELECT coalesce(jsonb_agg(default_row ORDER BY role_name,scope,object_type),'[]'::jsonb)
   FROM (
     SELECT pg_get_userbyid(d.defaclrole) AS role_name,
       coalesce(n.nspname,'<global>') AS scope,d.defaclobjtype::text AS object_type,
       jsonb_build_object('role',pg_get_userbyid(d.defaclrole),
         'scope',coalesce(n.nspname,'<global>'),'objectType',d.defaclobjtype::text,
         'grants',(SELECT coalesce(jsonb_agg(jsonb_build_object(
           'grantor',pg_get_userbyid(a.grantor),'grantee',CASE WHEN a.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END,
           'privilege',a.privilege_type,'grantable',a.is_grantable)
           ORDER BY pg_get_userbyid(a.grantor),CASE WHEN a.grantee=0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END,a.privilege_type,a.is_grantable),'[]'::jsonb)
           FROM aclexplode(d.defaclacl) a)) AS default_row
     FROM pg_default_acl d LEFT JOIN pg_namespace n ON n.oid=d.defaclnamespace
     WHERE pg_get_userbyid(d.defaclrole) IN ('postgres','supabase_admin')
       AND (d.defaclnamespace=0 OR n.nspname IN ('public','private','powerhub_private'))
   ) defaults
 )
)::text FROM verified WHERE total=distinct_ids;
COMMIT;