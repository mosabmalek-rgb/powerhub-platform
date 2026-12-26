import {createHash} from 'node:crypto';
import {readFileSync} from 'node:fs';
import {pathToFileURL} from 'node:url';

const checks=[
 ['pr359-cba-a2-inert-staging-foundation.sql','inert_a2_preflight','09fc8b4995605b1dbaeb0e3c735b6d04a7e000db4db8955ca77bb4c4bce9405a'],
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
WITH rules AS (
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
 'a4_default_acl_candidate_compatible',a4_acl,'managed_policy_preservation_verified',false,
 'install_authorized',false,'writer_activation_authorized',false)
FROM grant_scopes;
ROLLBACK;
`;
}
if(process.argv[1]&&import.meta.url===pathToFileURL(process.argv[1]).href)process.stdout.write(renderReadOnlyInertStoragePreview());
