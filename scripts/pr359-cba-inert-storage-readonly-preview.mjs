import {createHash} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {pathToFileURL} from 'node:url';

const checks=[
 ['pr359-cba-a2-inert-staging-foundation.sql','inert_a2_preflight','ec85e0a45fc8d1ac068bfa07e3c27390b6fb16101eb9bac3863e63a60d09833e'],
 ['pr359-cba-a4-inert-staging-storage.sql','a4_storage_preflight','2bc0aca9ee4cb651df2e2b2e4d1fa943b36891477b4228e035e08ef93eb21fc8'],
];
const read=name=>readFileSync(new URL(name,import.meta.url),'utf8');
export function renderReadOnlyInertStoragePreview(load=read) {
 const preflight=checks.map(([name,tag,pin])=>{
  const sql=load(name),start=sql.indexOf('DO $'+tag+'$'),delimiter='$'+tag+'$;';
  const end=sql.indexOf(delimiter,start<0?0:start);
  if(start<0||end<start||createHash('sha256').update(sql.slice(start,end+delimiter.length)).digest('hex')!==pin)
   throw new Error('Review exact inert storage preflight pin: '+name);
  return sql.slice(start,end+delimiter.length);
 }).join('\n');
 return `
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL statement_timeout='10s';
SET LOCAL lock_timeout='2s';
SET LOCAL search_path=pg_catalog;
${preflight}
WITH deposit_parents(relation,columns) AS (
 VALUES ('public.billing_adjustments',ARRAY['id']::text[]),
   ('public.financial_gl_entries',ARRAY['id','tenant_id','site_id']),
   ('public.invoices',ARRAY['id']),('public.payments',ARRAY['id']),
   ('public.subscriber_balance_ledger',ARRAY['id']),('public.users',ARRAY['id'])
), deposit_parent_keys AS (
 SELECT expected.relation, EXISTS (
   SELECT FROM pg_constraint k
   JOIN pg_class c ON c.oid=k.conrelid
   JOIN pg_index i ON i.indexrelid=k.conindid
   WHERE c.oid=to_regclass(expected.relation) AND c.relkind='r'
     AND k.contype IN ('p','u') AND k.convalidated AND NOT k.condeferrable AND NOT k.condeferred
     AND i.indisvalid AND i.indisready AND i.indislive AND i.indimmediate AND i.indisunique
     AND i.indpred IS NULL AND i.indexprs IS NULL
     AND array_length(k.conkey,1)=cardinality(expected.columns)
     AND (SELECT array_agg(a.attname::text ORDER BY cols.pos)
          FROM unnest(k.conkey) WITH ORDINALITY AS cols(attnum,pos)
          JOIN pg_attribute a ON a.attrelid=c.oid AND a.attnum=cols.attnum
          WHERE NOT a.attisdropped AND a.atttypid='pg_catalog.int8'::regtype) = expected.columns
 ) AS usable
 FROM deposit_parents expected
), deposit_state AS (
 SELECT (SELECT count(*) FROM deposit_parent_keys WHERE usable) AS usable_keys,
   (SELECT count(*) FROM (VALUES
     ('public.financial_deposit_receipt_corrections_cba'),
     ('public.financial_deposit_refund_recoveries_cba'),
     ('public.financial_deposit_application_corrections_cba'),
     ('public.financial_deposit_application_lot_restorations_cba'),
     ('public.financial_deposit_application_executions_cba')
   ) AS children(relation) WHERE to_regclass(children.relation) IS NOT NULL) AS installed_children
), rules AS (
 SELECT d.*,n.nspname
 FROM pg_default_acl d LEFT JOIN pg_namespace n ON n.oid=d.defaclnamespace
 WHERE d.defaclrole='postgres'::regrole AND d.defaclobjtype='r'
   AND (d.defaclnamespace=0 OR n.nspname IN ('public','powerhub_private'))
), grant_scopes AS (
 SELECT
  NOT EXISTS (SELECT 1 FROM rules r CROSS JOIN LATERAL aclexplode(r.defaclacl) a
    WHERE (r.defaclnamespace=0 OR r.nspname='public') AND a.grantee<>r.defaclrole
      AND a.grantee NOT IN(0,'anon'::regrole,'authenticated'::regrole,'service_role'::regrole)) AS a2_acl,
  NOT EXISTS (SELECT 1 FROM rules r WHERE r.defaclnamespace=0 OR r.nspname='powerhub_private') AS a4_acl
)
SELECT jsonb_build_object(
 'format','powerhub-inert-storage-readonly-preview-v1','snapshot_at',transaction_timestamp(),
 'readonly',current_setting('transaction_read_only')::boolean,'owner_matches_postgres',current_user='postgres',
 'a2_legacy_preflight_pass',true,'a4_legacy_preflight_pass',true,'a2_default_acl_candidate_compatible',a2_acl,
 'a4_default_acl_candidate_compatible',a4_acl,
 'a1_deposit_parent_keys_usable',usable_keys,'a1_deposit_storage_relations_present',installed_children,
 'a1_deposit_catalog_preflight_pass',usable_keys=6 AND installed_children=0,
 'managed_policy_preservation_verified',false,
 'install_authorized',false,'writer_activation_authorized',false)
FROM grant_scopes CROSS JOIN deposit_state;
ROLLBACK;
`;
}
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href)process.stdout.write(renderReadOnlyInertStoragePreview());
