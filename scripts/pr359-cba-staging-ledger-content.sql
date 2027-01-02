-- Read-only ledger record evidence, never compare or return raw statement text.
-- A recorded exact digest is not proof of present physical schema equivalence.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path=pg_catalog;
SET LOCAL statement_timeout='12s';
DO $visibility$
BEGIN
 IF NOT has_table_privilege('supabase_migrations.schema_migrations'::regclass,'SELECT')
    OR row_security_active('supabase_migrations.schema_migrations'::regclass) THEN
  RAISE EXCEPTION 'POWERHUB_STAGING_LEDGER_VISIBILITY_UNVERIFIED';
 END IF;
END $visibility$;
WITH source AS (
 SELECT version,name,
  CASE WHEN cardinality(statements)=1 AND array_lower(statements,1)=1
       THEN nullif(btrim(statements[1],E' \t\n\r'),'') END AS body
 FROM supabase_migrations.schema_migrations
)
SELECT jsonb_build_object('format','powerhub-staging-ledger-content-v1','read_only',current_setting('transaction_read_only')::boolean,
 'snapshot_at',transaction_timestamp(),'record_count',count(*),'rows',coalesce(jsonb_agg(jsonb_build_array(
 version,name,encode(sha256(convert_to(body,'UTF8')),'hex')) ORDER BY version COLLATE "C"),'[]'::jsonb))
FROM source;
ROLLBACK;
