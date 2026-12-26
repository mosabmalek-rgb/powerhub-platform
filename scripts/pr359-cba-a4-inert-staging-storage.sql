-- Dormant offline-reading storage. No lease backfill, issuer, trigger, or grant.
-- Caller owns a single approved transaction and the release/policy guards.
DO $a4_storage_preflight$
BEGIN
 IF NOT EXISTS (
   SELECT FROM pg_catalog.pg_namespace n WHERE n.nspname='powerhub_private'
    AND pg_catalog.pg_get_userbyid(n.nspowner)='postgres'
    AND pg_catalog.has_schema_privilege('authenticated',n.oid,'USAGE')
    AND pg_catalog.has_schema_privilege('service_role',n.oid,'USAGE')
    AND NOT pg_catalog.has_schema_privilege('anon',n.oid,'USAGE,CREATE')
    AND NOT pg_catalog.has_schema_privilege('authenticated',n.oid,'CREATE')
    AND NOT pg_catalog.has_schema_privilege('service_role',n.oid,'CREATE')
 ) OR NOT EXISTS (
   SELECT FROM pg_catalog.pg_class c JOIN pg_catalog.pg_constraint k ON k.conrelid=c.oid
   JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid AND a.attname='user_id'
   WHERE c.oid=pg_catalog.to_regclass('public.powerhub_user_device_locks') AND c.relkind='r' AND c.relrowsecurity
     AND k.contype='p' AND NOT k.condeferrable AND k.convalidated AND k.conkey=ARRAY[a.attnum]
     AND (SELECT count(*) FROM pg_catalog.pg_attribute b
          WHERE b.attrelid=c.oid AND b.attnum>0 AND NOT b.attisdropped AND b.attnotnull
            AND ((b.attname IN ('user_id','device_id') AND b.atttypid='pg_catalog.uuid'::pg_catalog.regtype)
              OR (b.attname IN ('locked_until','last_seen_at') AND b.atttypid='pg_catalog.timestamptz'::pg_catalog.regtype)))=4
 ) THEN RAISE EXCEPTION 'POWERHUB_A4_STORAGE_LEGACY_SHAPE_CHANGED'; END IF;
 IF pg_catalog.to_regclass('powerhub_private.cba_offline_reading_device_fences') IS NOT NULL
    OR pg_catalog.to_regprocedure('public.powerhub_cba_reserve_offline_reading_device(uuid,uuid,timestamptz,timestamptz)') IS NOT NULL
 THEN RAISE EXCEPTION 'POWERHUB_A4_STORAGE_ALREADY_OR_PARTIALLY_INSTALLED'; END IF;
END
$a4_storage_preflight$;

CREATE TABLE powerhub_private.cba_offline_reading_device_fences(
 user_id uuid PRIMARY KEY,
 device_id uuid NOT NULL,
 reserved_until timestamptz NOT NULL CHECK(pg_catalog.isfinite(reserved_until))
);
ALTER TABLE powerhub_private.cba_offline_reading_device_fences ENABLE ROW LEVEL SECURITY;

DO $a4_storage_postflight$
DECLARE f oid:='powerhub_private.cba_offline_reading_device_fences'::regclass;
BEGIN
 IF NOT EXISTS (SELECT FROM pg_catalog.pg_class c WHERE c.oid=f AND c.relrowsecurity AND c.relacl IS NULL
      AND pg_catalog.pg_get_userbyid(c.relowner)='postgres')
    OR EXISTS (
     SELECT FROM pg_catalog.unnest(ARRAY['anon','authenticated','service_role']::name[]) AS roles(r)
     WHERE pg_catalog.has_table_privilege(r,f,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER,MAINTAIN')
    )
 THEN RAISE EXCEPTION 'POWERHUB_A4_STORAGE_ACL_NOT_PRIVATE'; END IF;
END
$a4_storage_postflight$;
