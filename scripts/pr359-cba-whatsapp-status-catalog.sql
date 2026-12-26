-- Read-only installed catalog snapshot for the status-only WhatsApp writer.
-- This does not call the receiver, inspect message rows, or approve any caller.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path=pg_catalog;
SET LOCAL statement_timeout='12s';
SET LOCAL lock_timeout='2s';
DO $catalog$
BEGIN
 IF NOT EXISTS (SELECT FROM pg_class WHERE oid='public.notification_messages'::regclass AND relkind='r' AND NOT relispartition)
 OR EXISTS (SELECT FROM pg_inherits WHERE inhparent='public.notification_messages'::regclass OR inhrelid='public.notification_messages'::regclass)
 THEN RAISE EXCEPTION 'POWERHUB_WHATSAPP_WRITER_RELATION_SHAPE_UNVERIFIED'; END IF;
 IF (SELECT count(*) FROM pg_attribute WHERE attrelid='public.notification_messages'::regclass AND attnum>0
   AND NOT attisdropped AND attname IN ('tenant_id','channel','provider_message_id','status'))<>4
 OR (SELECT count(*) FROM pg_roles WHERE rolname IN ('anon','authenticated','service_role'))<>3
 THEN RAISE EXCEPTION 'POWERHUB_WHATSAPP_WRITER_CATALOG_INCOMPLETE'; END IF;
END
$catalog$;
WITH rel AS (
  SELECT c.oid,c.relowner,c.relrowsecurity,c.relforcerowsecurity,a.attnum AS status_attnum
  FROM pg_class c JOIN pg_attribute a ON a.attrelid=c.oid AND a.attname='status' AND NOT a.attisdropped
  WHERE c.oid='public.notification_messages'::regclass
), access AS (
  SELECT jsonb_object_agg(r.rolname,jsonb_build_object(
   'schemaUsage',has_schema_privilege(r.oid,'public','USAGE'),
   'tableUpdate',has_table_privilege(r.oid,rel.oid,'UPDATE'),
   'statusUpdate',has_column_privilege(r.oid,rel.oid,'status','UPDATE'),
   'predicateSelect',NOT EXISTS(SELECT FROM unnest(ARRAY['tenant_id','channel','provider_message_id','status']) names(name)
     WHERE NOT has_column_privilege(r.oid,rel.oid,names.name,'SELECT'))
  )) AS roles
  FROM rel CROSS JOIN pg_roles r WHERE r.rolname IN ('anon','authenticated','service_role')
), attachments AS (
 SELECT t.tgname,t.tgenabled,
   jsonb_build_object('name',t.tgname,'enabledMode',t.tgenabled,'firesAtOrigin',t.tgenabled IN ('O','A'),
   'internal',t.tgisinternal,'constraintAttachment',t.tgconstraint<>0,
   'rowLevel',(t.tgtype::int&1)<>0,'scope',CASE WHEN t.tgattr::text='' THEN 'all-update-columns' ELSE 'status-column' END,
   'attachmentSha256',encode(sha256(convert_to(pg_get_triggerdef(t.oid,false),'UTF8')),'hex'),
   'routine',format('%I.%I(%s)',n.nspname,p.proname,pg_get_function_identity_arguments(p.oid)),
   'routineOwner',pg_get_userbyid(p.proowner),'securityDefiner',p.prosecdef,
   'routineSha256',encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex')) AS value
 FROM rel JOIN pg_trigger t ON t.tgrelid=rel.oid
 JOIN pg_proc p ON p.oid=t.tgfoid JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE (t.tgtype::int&16)<>0 AND (t.tgattr::text='' OR rel.status_attnum=ANY(t.tgattr::smallint[]))
)
SELECT jsonb_build_object(
 'format','powerhub-whatsapp-status-installed-catalog-v1',
 'snapshotAt',transaction_timestamp(),'readOnly',current_setting('transaction_read_only')::boolean,
 'tableOwner',pg_get_userbyid(rel.relowner),'rlsEnabled',rel.relrowsecurity,'rlsForced',rel.relforcerowsecurity,
 'rolePrivileges',access.roles,
 'statusUpdateTriggerCount',(SELECT count(*) FROM attachments),
 'originStatusUpdateTriggerCount',(SELECT count(*) FROM attachments WHERE tgenabled IN ('O','A')),
 'statusUpdateTriggers',(SELECT coalesce(jsonb_agg(value ORDER BY tgname),'[]'::jsonb) FROM attachments),
 'updateRewriteRuleCount',(SELECT count(*) FROM pg_rewrite r WHERE r.ev_class=rel.oid AND r.ev_type='2'),
 'neighborForeignKeyCount',(SELECT count(*) FROM pg_constraint c WHERE c.contype='f' AND rel.oid IN(c.conrelid,c.confrelid)),
 'updateRewriteRules',(SELECT coalesce(jsonb_agg(jsonb_build_object('name',r.rulename,'enabledMode',r.ev_enabled,'instead',r.is_instead,'definitionSha256',encode(sha256(convert_to(pg_get_ruledef(r.oid,false),'UTF8')),'hex')) ORDER BY r.rulename),'[]'::jsonb) FROM pg_rewrite r WHERE r.ev_class=rel.oid AND r.ev_type='2'),
 'neighborForeignKeys',(SELECT coalesce(jsonb_agg(jsonb_build_object('name',c.conname,'direction',CASE WHEN c.conrelid=rel.oid AND c.confrelid=rel.oid THEN 'self' WHEN c.conrelid=rel.oid THEN 'outbound' ELSE 'incoming' END,'referencing',c.conrelid::regclass::text,'referenced',c.confrelid::regclass::text,'updateAction',c.confupdtype,'deleteAction',c.confdeltype,'validated',c.convalidated,'deferrable',c.condeferrable,'initiallyDeferred',c.condeferred,'definitionSha256',encode(sha256(convert_to(pg_get_constraintdef(c.oid,false),'UTF8')),'hex')) ORDER BY c.conrelid::regclass::text,c.conname),'[]'::jsonb) FROM pg_constraint c WHERE c.contype='f' AND rel.oid IN(c.conrelid,c.confrelid)),
 'deployedReceiverVerified',false,'providerSubscriptionVerified',false,'transitiveLocksVerified',false,
 'externalCallerClosed',false,'releaseAuthorized',false
) FROM rel CROSS JOIN access;
ROLLBACK;
