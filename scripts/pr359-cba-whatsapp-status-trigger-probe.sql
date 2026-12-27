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
   AND plain_relation AND origin_update_rules=0 AND origin_session,
 'plain_relation_without_inheritance',plain_relation,'origin_update_rules',origin_update_rules,
 'origin_session',origin_session,'internal_update_triggers_not_certified',internal_update_triggers,
 'reachable_direct_handlers',reachable,'exact_direct_handlers',exact,'service_predicate_access',predicate_access,
 'provider_custody_verified',false,'global_lock_order_approved',false)
FROM facts CROSS JOIN role_visibility CROSS JOIN relation_shape;
ROLLBACK;
