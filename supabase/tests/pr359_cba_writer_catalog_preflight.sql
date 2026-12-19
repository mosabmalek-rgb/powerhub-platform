-- Read-only prerequisite census for A1. No data reads or writes.
-- Presence and lexical anchors are necessary, not proof of caller closure.
WITH expected(label,signature,anchor) AS (VALUES
 ('plain','public.powerhub_create_subscriber(bigint,bigint,bigint,text,text,text,text,text,uuid,integer)','powerhub_effective_tenant_quota'),
 ('offline','public.powerhub_create_subscriber_with_offline_number(bigint,bigint,bigint,uuid,uuid,text,text,text,text,text,text,uuid)','powerhub_effective_tenant_quota'),
 ('opening','public.powerhub_create_subscriber_with_opening_reading(bigint,bigint,bigint,text,text,text,text,text,uuid,integer,numeric,timestamptz,text,text,boolean)','powerhub_resolve_tenant_feature_policy'),
 ('deposit','public.powerhub_create_subscriber_with_security_deposit(bigint,bigint,bigint,text,text,text,text,text,uuid,integer,numeric,timestamptz,text,text,boolean,uuid,uuid,text,numeric,bigint,text,text,text,uuid)','powerhub_create_subscriber_with_opening_reading('),
 ('lifecycle','public.powerhub_change_subscriber_lifecycle(bigint,bigint,bigint,bigint,text,uuid)','powerhub_effective_tenant_quota'),
 ('bulk','public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer,text,text)','powerhub_resolve_tenant_feature_policy')
), observed AS (
 SELECT label, signature, anchor, to_regprocedure(signature) AS oid FROM expected
)
SELECT label, signature, oid IS NOT NULL AS present,
 CASE WHEN oid IS NULL THEN false ELSE strpos(pg_get_functiondef(oid),anchor)>0 END AS anchor_present,
 CASE WHEN label='deposit' AND oid IS NOT NULL THEN
   strpos(pg_get_functiondef(oid),'powerhub_create_subscriber_with_offline_number(')>0 AND
   strpos(pg_get_functiondef(oid),'powerhub_create_subscriber(')>0
 ELSE NULL END AS deposit_other_delegates_present
FROM observed ORDER BY label;
