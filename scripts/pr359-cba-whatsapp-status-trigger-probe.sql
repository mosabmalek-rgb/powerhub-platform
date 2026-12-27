-- Catalog only. Binds the direct status-only UPDATE path, not webhook delivery,
-- provider custody, internal constraint effects, or broad service-role capabilities.
-- See https://www.postgresql.org/docs/17/catalog-pg-rewrite.html for rewrite flags.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path=pg_catalog;
WITH relation AS (
 SELECT to_regclass('public.notification_messages') AS oid
), relation_shape AS (
 SELECT coalesce(c.relkind='r' AND NOT c.relispartition
   AND NOT EXISTS (SELECT FROM pg_inherits i WHERE i.inhrelid=q.oid OR i.inhparent=q.oid),false) AS plain_relation,
  (SELECT count(*) FROM pg_rewrite r
   WHERE r.ev_class=q.oid AND r.ev_type='2' AND r.ev_enabled IN ('O','A')) AS origin_update_rules,
  (SELECT count(*) FROM pg_trigger t
   WHERE t.tgrelid=q.oid AND t.tgisinternal AND t.tgtype & 16 <> 0
     AND t.tgenabled IN ('O','A')) AS internal_update_triggers,
  current_setting('session_replication_role')='origin' AS origin_session
 FROM relation q LEFT JOIN pg_class c ON c.oid=q.oid
), required_columns(name,needs_update) AS (
 VALUES ('status',true),('tenant_id',false),('channel',false),('provider_message_id',false)
), role_visibility AS (
 SELECT count(*)=4 AND coalesce(bool_and(
  has_column_privilege('service_role',a.attrelid,a.attnum,'SELECT')
  AND (NOT r.needs_update OR has_column_privilege('service_role',a.attrelid,a.attnum,'UPDATE'))
 ),false) AS predicate_access
 FROM relation q CROSS JOIN required_columns r JOIN pg_attribute a
  ON a.attname=r.name AND a.attnum>0 AND NOT a.attisdropped
 WHERE a.attrelid=q.oid
), handler AS (
 SELECT t.tgname::text AS name, n.nspname::text||'.'||p.proname::text AS routine,
  t.tgenabled::text AS enabled,t.tgtype::integer AS kind,t.tgqual IS NOT NULL AS has_when,
  t.tgconstraint<>0 AS is_constraint,t.tgnargs::integer AS arguments,
  cardinality(t.tgattr::smallint[])=0 AS all_columns,
  encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex') AS digest
 FROM relation q JOIN pg_trigger t ON t.tgrelid=q.oid
 JOIN pg_proc p ON p.oid=t.tgfoid JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE NOT t.tgisinternal AND t.tgtype & 16 <> 0 AND t.tgenabled IN ('O','A')
   AND (cardinality(t.tgattr::smallint[])=0 OR EXISTS (
      SELECT FROM pg_attribute a WHERE a.attrelid=q.oid AND a.attnum=ANY(t.tgattr)
        AND NOT a.attisdropped AND a.attname='status'
   ))
), expected_ri(constraint_name,child_table,child_column,parent_table,parent_column,routine,delete_action) AS (
 VALUES
 ('notification_messages_automation_fk','notification_messages','automation_id','powerhub_message_automations','id','RI_FKey_check_upd','n'),
 ('notification_messages_claimed_by_fkey','notification_messages','claimed_by','users','id','RI_FKey_check_upd','n'),
 ('notification_messages_invoice_id_fkey','notification_messages','invoice_id','invoices','id','RI_FKey_check_upd','n'),
 ('notification_messages_site_id_fkey','notification_messages','site_id','sites','id','RI_FKey_check_upd','c'),
 ('notification_messages_subscriber_id_fkey','notification_messages','subscriber_id','subscribers','id','RI_FKey_check_upd','n'),
 ('notification_messages_template_fk','notification_messages','template_id','powerhub_message_templates','id','RI_FKey_check_upd','n'),
 ('notification_messages_tenant_id_fkey','notification_messages','tenant_id','tenants','id','RI_FKey_check_upd','c'),
 ('powerhub_message_campaign_recipients_notification_id_fkey','powerhub_message_campaign_recipients','notification_id',
  'notification_messages','id','RI_FKey_noaction_upd','c')
), matched_ri AS (
 SELECT t.oid,w.constraint_name
 FROM relation q JOIN pg_trigger t ON t.tgrelid=q.oid
 JOIN pg_constraint c ON c.oid=t.tgconstraint
 JOIN pg_proc p ON p.oid=t.tgfoid
 JOIN expected_ri w ON w.constraint_name=c.conname::text AND w.routine=p.proname::text
 JOIN pg_attribute ca ON ca.attrelid=c.conrelid AND c.conkey=ARRAY[ca.attnum]
 JOIN pg_attribute pa ON pa.attrelid=c.confrelid AND c.confkey=ARRAY[pa.attnum]
 WHERE t.tgisinternal AND t.tgtype=17 AND t.tgenabled='O' AND t.tgnargs=0
   AND t.tgqual IS NULL AND cardinality(t.tgattr::smallint[])=0
   AND NOT t.tgdeferrable AND NOT t.tginitdeferred
   AND p.pronamespace='pg_catalog'::regnamespace AND p.pronargs=0 AND p.prorettype='trigger'::regtype
   AND c.contype='f' AND c.convalidated AND NOT c.condeferrable AND NOT c.condeferred
   AND c.confupdtype='a' AND c.confdeltype::text=w.delete_action AND c.confmatchtype='s'
   AND c.conparentid=0
   AND c.conrelid=to_regclass('public.'||w.child_table) AND ca.attname::text=w.child_column AND NOT ca.attisdropped
   AND c.confrelid=to_regclass('public.'||w.parent_table) AND pa.attname::text=w.parent_column AND NOT pa.attisdropped
), ri_facts AS (
 SELECT count(*) AS matched_ri_triggers,count(DISTINCT constraint_name) AS matched_ri_constraints
 FROM matched_ri
), wanted(name,routine,digest) AS (
 VALUES ('notification_messages_set_updated_at','public.powerhub_set_updated_at',
         '9db76b8d59b0c9846087ae31ab1410f714f7901ee64f1b9f3354a3bea2f210a9'),
        ('notification_messages_sms_lease_trigger','public.powerhub_sync_sms_lease',
         'e19066cb14d09346d5ba642f677074aae87935c3ea0ceb234fe45b9f99c1fe3a')
), facts AS (
 SELECT (SELECT count(*) FROM handler) AS reachable,
  (SELECT count(*) FROM handler h JOIN wanted w USING(name,routine,digest)
   WHERE h.enabled='O' AND h.kind=19 AND NOT h.has_when
     AND NOT h.is_constraint AND h.arguments=0 AND h.all_columns) AS exact
)
SELECT jsonb_build_object('status_update_catalog_match',reachable=2 AND exact=2 AND predicate_access
   AND plain_relation AND origin_update_rules=0 AND origin_session
   AND matched_ri_constraints=8 AND matched_ri_triggers=8 AND internal_update_triggers=8,
 'status_update_ri_catalog_match',matched_ri_constraints=8 AND matched_ri_triggers=8 AND internal_update_triggers=8,
 'matched_ri_triggers',matched_ri_triggers,
 'plain_relation_without_inheritance',plain_relation,'origin_update_rules',origin_update_rules,
 'origin_session',origin_session,'internal_update_triggers',internal_update_triggers,
 'reachable_direct_handlers',reachable,'exact_direct_handlers',exact,'service_predicate_access',predicate_access,
 'provider_custody_verified',false,'global_lock_order_approved',false)
FROM facts CROSS JOIN role_visibility CROSS JOIN relation_shape CROSS JOIN ri_facts;
ROLLBACK;
