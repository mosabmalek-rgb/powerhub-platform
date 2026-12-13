-- Non-authorizing catalog smoke check for the exact installed review candidate.
-- Run only after successful historical replay and draft installation in its disposable clone.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $test$
DECLARE
  signature text;
  candidate regprocedure;
  relation_name text;
  rel regclass;
  tenant_row record;
  quota_row record;
  contract_row record;
  checked_tenants integer := 0;
BEGIN
  IF current_database() <> 'pr359_runtime_integration_test' THEN
    RAISE EXCEPTION 'disposable composition only';
  END IF;
  FOREACH signature IN ARRAY ARRAY[
    'public.powerhub_subscriber_quota_contract_v2(bigint)',
    'public.powerhub_subscriber_quota_summary_v2(bigint)',
    'public.powerhub_capture_payment_completion_v2()',
    'public.powerhub_payment_completion_page_v2(bigint,bigint,bigint,text,bigint)',
    'public.powerhub_subscriber_creation_page_v2(bigint,bigint,bigint,text,timestamptz,bigint)',
    'public.powerhub_claim_unified_automation_run_v2(bigint,bigint,bigint,text,uuid)',
    'public.powerhub_require_automation_attempt_v2(bigint,bigint,bigint,text,uuid)',
    'public.powerhub_touch_unified_automation_run_v2(bigint,bigint,bigint,text,uuid)',
    'public.powerhub_finish_unified_automation_run_v2(bigint,bigint,bigint,text,uuid,text,integer,integer,integer,integer,text)',
    'public.powerhub_queue_automation_page_v2(bigint,bigint,bigint,text,uuid,bigint,jsonb)'
  ] LOOP
    candidate := to_regprocedure(signature);
    IF candidate IS NULL THEN RAISE EXCEPTION 'missing candidate %', signature; END IF;
    IF (SELECT prosecdef FROM pg_proc WHERE oid=candidate) THEN
      RAISE EXCEPTION 'unexpected candidate execution context %', signature;
    END IF;
    IF NOT has_function_privilege('service_role',candidate,'EXECUTE')
       OR has_function_privilege('anon',candidate,'EXECUTE')
       OR has_function_privilege('authenticated',candidate,'EXECUTE')
       OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
                 WHERE p.oid=candidate AND a.grantee=0 AND a.privilege_type='EXECUTE') THEN
      RAISE EXCEPTION 'candidate permission mismatch %', signature;
    END IF;
  END LOOP;
  FOREACH relation_name IN ARRAY ARRAY[
    'public.powerhub_payment_completion_events_v2',
    'public.powerhub_payment_completion_targets_v2'
  ] LOOP
    rel := to_regclass(relation_name);
    IF rel IS NULL THEN RAISE EXCEPTION 'missing journal %',relation_name; END IF;
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid=rel) THEN
      RAISE EXCEPTION 'journal policy disabled %',relation_name;
    END IF;
    IF NOT has_table_privilege('service_role',rel,'SELECT')
       OR NOT has_table_privilege('service_role',rel,'INSERT') THEN
      RAISE EXCEPTION 'journal writer grant missing %',relation_name;
    END IF;
    IF has_table_privilege('anon',rel,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
       OR has_table_privilege('authenticated',rel,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
       OR EXISTS(SELECT 1 FROM pg_class c CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a
                 WHERE c.oid=rel AND a.grantee=0)
    THEN RAISE EXCEPTION 'journal exposed to untrusted role %',relation_name; END IF;
  END LOOP;
  IF NOT EXISTS (
    SELECT 1 FROM pg_trigger
    WHERE tgrelid='public.payments'::regclass
      AND tgname='powerhub_capture_payment_completion_v2'
      AND tgfoid='public.powerhub_capture_payment_completion_v2()'::regprocedure
      AND tgenabled IN ('O','A') AND NOT tgisinternal
  ) THEN RAISE EXCEPTION 'completion capture trigger missing or disabled'; END IF;
  FOR tenant_row IN SELECT id FROM public.tenants ORDER BY id LOOP
    SELECT * INTO STRICT quota_row FROM public.powerhub_subscriber_quota_summary_v2(tenant_row.id);
    SELECT * INTO STRICT contract_row FROM public.powerhub_subscriber_quota_contract_v2(tenant_row.id);
    IF quota_row.eligible IS NULL OR quota_row.enabled IS NULL OR quota_row.can_create IS NULL
       OR quota_row.current_count IS NULL OR quota_row.current_count < 0
       OR quota_row.limit_source IS NULL
       OR quota_row.limit_source NOT IN ('unlimited','manual','catalog_and_approved_addons')
       OR (quota_row.limit_source = 'unlimited') IS DISTINCT FROM (quota_row.quota_limit IS NULL)
       OR quota_row.quota_limit < 0
    THEN RAISE EXCEPTION 'invalid quota policy for local tenant %',tenant_row.id; END IF;
    IF ROW(quota_row.eligible,quota_row.enabled,quota_row.current_count,quota_row.quota_limit,quota_row.limit_source)
       IS DISTINCT FROM ROW(contract_row.eligible,contract_row.enabled,contract_row.active_count,contract_row.effective_limit,contract_row.limit_source)
    THEN RAISE EXCEPTION 'quota resolver/summary mismatch for local tenant %',tenant_row.id; END IF;
    IF quota_row.current_count IS DISTINCT FROM (
      SELECT count(*)::integer FROM public.subscribers WHERE tenant_id=tenant_row.id AND archived_at IS NULL
    ) THEN RAISE EXCEPTION 'quota count mismatch for local tenant %',tenant_row.id; END IF;
    IF quota_row.remaining IS DISTINCT FROM
       (CASE WHEN quota_row.quota_limit IS NULL THEN NULL ELSE greatest(0,quota_row.quota_limit-quota_row.current_count) END)
       OR quota_row.can_create IS DISTINCT FROM
       (quota_row.eligible AND quota_row.enabled AND (quota_row.quota_limit IS NULL OR quota_row.current_count<quota_row.quota_limit))
    THEN RAISE EXCEPTION 'quota summary inconsistent for local tenant %',tenant_row.id; END IF;
    checked_tenants := checked_tenants+1;
  END LOOP;
  RAISE NOTICE 'PR359_CBA_COMPOSED_CATALOG_SMOKE_PASS; quota tenants checked=%',checked_tenants;
  IF checked_tenants=0 THEN
    RAISE NOTICE 'PR359_CBA_QUOTA_DATA_ACCEPTANCE_NOT_EXERCISED';
  ELSE
    RAISE NOTICE 'PR359_CBA_COMPOSED_QUOTA_ROWS_CHECKED=%',checked_tenants;
  END IF;
END $test$;
-- A2/A3 payment writer execution context: observed against staging-dr on
-- 2026-12-08 using read-only catalog queries. Not a closed caller graph.
-- Ordinary payment is invoker; receipt/refund and image retention are definer.
-- Validate the effective actor at the trigger, not merely the RPC grant.
DO $payment_roles$
DECLARE writer record; fn regprocedure; proc_row record; r text; rel regclass;
        effective_role text; unexpected text; payment_write_count integer;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN
  RAISE EXCEPTION 'disposable payment writer check only';
 END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname='service_role' AND rolbypassrls AND NOT rolsuper)
    OR (SELECT count(*) FROM pg_roles WHERE rolname IN ('anon','authenticated','authenticator')
          AND NOT rolbypassrls AND NOT rolsuper)<>3
 THEN RAISE EXCEPTION 'CB_A_PAYMENT_ROLE_ATTRIBUTES_MISMATCH'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_class WHERE oid='public.payments'::regclass AND relrowsecurity)
 THEN RAISE EXCEPTION 'CB_A_PAYMENTS_RLS_DISABLED'; END IF;
 FOREACH r IN ARRAY ARRAY['anon','authenticated','authenticator'] LOOP
  IF has_table_privilege(r,'public.payments','INSERT,UPDATE,DELETE,TRUNCATE')
     OR has_any_column_privilege(r,'public.payments','INSERT,UPDATE')
  THEN RAISE EXCEPTION 'CB_A_PAYMENT_DIRECT_UNTRUSTED_WRITE: %',r; END IF;
 END LOOP;
 FOR writer IN SELECT * FROM (VALUES
  ('public.powerhub_create_payment(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid)',false,'insert'),
  ('public.powerhub_record_security_deposit_receipt(bigint,bigint,bigint,bigint,text,numeric,bigint,text,text,uuid)',true,'insert'),
  ('public.powerhub_refund_subscriber_security_deposit(bigint,bigint,bigint,bigint,numeric,text,bigint,text,text,uuid,boolean)',true,'insert'),
  ('public.powerhub_claim_storage_image_retention_objects(text[],uuid,timestamptz)',true,'receipt_image'),
  ('public.powerhub_exceptional_locked_edit(bigint,bigint,bigint,text,bigint,text,text,text,timestamptz,text)',false,'reference_only')
 ) AS w(signature,is_definer,kind) LOOP
  fn:=to_regprocedure(writer.signature);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_PAYMENT_WRITER_MISSING: %',writer.signature; END IF;
  SELECT p.prosecdef,p.prosrc,p.proowner,pg_get_userbyid(p.proowner) AS owner_name
  INTO STRICT proc_row FROM pg_proc p WHERE p.oid=fn;
  IF proc_row.prosecdef IS DISTINCT FROM writer.is_definer OR proc_row.owner_name<>'postgres'
     OR NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR has_function_privilege('authenticator',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
       WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_PAYMENT_WRITER_CONTEXT_MISMATCH: %',fn; END IF;
  IF writer.kind='insert' AND proc_row.prosrc !~* 'insert[[:space:]]+into[[:space:]]+(public\.)?payments\M'
  THEN RAISE EXCEPTION 'CB_A_PAYMENT_WRITER_BODY_CHANGED: %',fn; END IF;
  IF writer.kind='receipt_image' AND proc_row.prosrc !~* 'update[[:space:]]+(public\.)?payments[[:space:]]+set[[:space:]]+receipt_image_key[[:space:]]*='
  THEN RAISE EXCEPTION 'CB_A_PAYMENT_RETENTION_BODY_CHANGED: %',fn; END IF;
  -- Run 48151085088 found the legacy exceptional edit writer. Its pinned
  -- 0020 source (5b139638915fbca4d8648ecf6e66bfa27360eb5f) changes only
  -- reference_no and updated_at on payments. Do not infer authorization
  -- from its name: require the exact statement and a single lexical write.
  IF writer.kind='reference_only' THEN
   SELECT count(*) INTO payment_write_count FROM regexp_matches(proc_row.prosrc,
    '(insert[[:space:]]+into[[:space:]]+(public\.)?payments\M|update[[:space:]]+(public\.)?payments\M|delete[[:space:]]+from[[:space:]]+(public\.)?payments\M|truncate[[:space:]]+(table[[:space:]]+)?(public\.)?payments\M)', 'gi');
   IF payment_write_count<>1
      OR strpos(proc_row.prosrc,'update public.payments set reference_no=p_reference_no, updated_at=now() where id=p_entity_id returning to_jsonb(payments.*) into v_after;')=0
   THEN RAISE EXCEPTION 'CB_A_PAYMENT_EXCEPTIONAL_REFERENCE_CONTRACT_CHANGED: %',fn; END IF;
  END IF;
  effective_role:=CASE WHEN proc_row.prosecdef THEN proc_row.owner_name ELSE 'service_role' END;
  -- The capture trigger is SECURITY INVOKER. Both actual writer contexts
  -- must possess the required journal privileges and RLS bypass semantics.
  IF NOT EXISTS(SELECT 1 FROM pg_roles WHERE rolname=effective_role AND (rolbypassrls OR rolsuper))
     OR NOT has_table_privilege(effective_role,'public.powerhub_message_automations','SELECT')
  THEN RAISE EXCEPTION 'CB_A_PAYMENT_WRITER_CAPTURE_ROLE: % %',fn,effective_role; END IF;
  FOREACH rel IN ARRAY ARRAY['public.powerhub_payment_completion_events_v2'::regclass,
                             'public.powerhub_payment_completion_targets_v2'::regclass] LOOP
   IF NOT has_table_privilege(effective_role,rel,'SELECT') OR NOT has_table_privilege(effective_role,rel,'INSERT')
   THEN RAISE EXCEPTION 'CB_A_PAYMENT_WRITER_JOURNAL_ACL: % %',fn,rel; END IF;
  END LOOP;
  RAISE NOTICE 'CB_A_PAYMENT_WRITER_CONTEXT: % effective=%',fn,effective_role;
 END LOOP;
 -- Receipt-image-only and exceptional reference-only UPDATE statements
 -- must not fire an UPDATE OF status trigger.
 IF NOT EXISTS(SELECT 1 FROM pg_trigger t JOIN pg_attribute a ON a.attrelid=t.tgrelid AND a.attname='status'
    WHERE t.tgrelid='public.payments'::regclass AND t.tgname='powerhub_capture_payment_completion_v2'
      AND t.tgattr::text=a.attnum::text AND t.tgtype::integer & 4=4 AND t.tgtype::integer & 16=16)
 THEN RAISE EXCEPTION 'CB_A_PAYMENT_CAPTURE_TRIGGER_EVENT_DRIFT'; END IF;
 -- Unknown lexical writers are an explicit review blocker, not automatically
 -- treated as authorized. This cannot find dynamic SQL or indirect callers.
 SELECT string_agg(p.oid::regprocedure::text,', ' ORDER BY p.oid::regprocedure::text) INTO unexpected
 FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
 WHERE n.nspname='public' AND p.prokind='f'
   AND p.prosrc ~* '(insert[[:space:]]+into[[:space:]]+(public\.)?payments\M|update[[:space:]]+(public\.)?payments\M|delete[[:space:]]+from[[:space:]]+(public\.)?payments\M)'
   AND p.oid NOT IN (
     'public.powerhub_create_payment(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid)'::regprocedure,
     'public.powerhub_record_security_deposit_receipt(bigint,bigint,bigint,bigint,text,numeric,bigint,text,text,uuid)'::regprocedure,
     'public.powerhub_refund_subscriber_security_deposit(bigint,bigint,bigint,bigint,numeric,text,bigint,text,text,uuid,boolean)'::regprocedure,
     'public.powerhub_claim_storage_image_retention_objects(text[],uuid,timestamptz)'::regprocedure,
     'public.powerhub_exceptional_locked_edit(bigint,bigint,bigint,text,bigint,text,text,text,timestamptz,text)'::regprocedure
   );
 IF unexpected IS NOT NULL THEN RAISE EXCEPTION 'CB_A_PAYMENT_UNREVIEWED_LEXICAL_WRITERS: %',unexpected; END IF;
 RAISE NOTICE 'PR359_CBA_COMPOSED_PAYMENT_WRITER_CONTEXT_PASS; direct lexical census only; caller closure and functional acceptance remain open';
END $payment_roles$;

-- Read-side acceptance on the actual composed catalog. The previous checks
-- ran as the database administrator, which does not establish the service
-- caller's visibility. Compare the exact summary rows in the same snapshot;
-- keep the digest and tenant identifiers local to psql (no raw row output).
WITH summaries AS (
  SELECT t.id, q.eligible, q.enabled, q.current_count, q.quota_limit,
         q.remaining, q.limit_source, q.can_create
  FROM public.tenants t
  CROSS JOIN LATERAL public.powerhub_subscriber_quota_summary_v2(t.id) q
)
SELECT count(*) AS cba_admin_summary_count,
       md5(coalesce(jsonb_agg(to_jsonb(summaries) ORDER BY id)::text, '[]')) AS cba_admin_summary_digest
FROM summaries
\gset

SET LOCAL ROLE service_role;
WITH summaries AS (
  SELECT t.id, q.eligible, q.enabled, q.current_count, q.quota_limit,
         q.remaining, q.limit_source, q.can_create
  FROM public.tenants t
  CROSS JOIN LATERAL public.powerhub_subscriber_quota_summary_v2(t.id) q
)
SELECT count(*) = :'cba_admin_summary_count'::bigint
       AND md5(coalesce(jsonb_agg(to_jsonb(summaries) ORDER BY id)::text, '[]'))
           = :'cba_admin_summary_digest' AS cba_service_summary_matches
FROM summaries
\gset
RESET ROLE;

\if :cba_service_summary_matches
  SELECT :'cba_admin_summary_count'::bigint > 0 AS cba_service_summary_exercised
  \gset
  \if :cba_service_summary_exercised
    \echo PR359_CBA_COMPOSED_SERVICE_ROLE_QUOTA_PARITY_PASS
  \else
    \echo PR359_CBA_COMPOSED_SERVICE_ROLE_QUOTA_NOT_EXERCISED
  \endif
\else
  DO $role_check$ BEGIN
    RAISE EXCEPTION 'CB_A_SERVICE_ROLE_QUOTA_SUMMARY_MISMATCH';
  END $role_check$;
\endif
\unset cba_admin_summary_count
\unset cba_admin_summary_digest
\unset cba_service_summary_matches
\unset cba_service_summary_exercised
-- A3: installed candidate correction functions are distinct from HTTP closure.
-- Check source call order in the installed catalog, not just the source fixture.
DO $correction_contracts$
DECLARE sig text; fn regprocedure; b text; a integer; z integer; x integer; y integer;
BEGIN
 FOREACH sig IN ARRAY ARRAY[
 'public.powerhub_cba_deposit_unused_receipt_source(bigint,bigint,bigint)',
 'public.powerhub_cba_deposit_receipt_correction_request(bigint,bigint,bigint,bigint,uuid,text)',
 'public.powerhub_cba_deposit_receipt_correction_approve(bigint,bigint,uuid,bigint)',
 'public.powerhub_cba_deposit_refund_recovery_request(bigint,bigint,bigint,bigint,uuid,text,text)',
 'public.powerhub_cba_deposit_refund_recovery_approve(bigint,bigint,uuid,bigint)',
 'public.powerhub_cba_deposit_application_correction_request(bigint,bigint,bigint,bigint,uuid,text)'
 ] LOOP
  fn:=to_regprocedure(sig);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_LOCAL_CORRECTION_MISSING: %',sig; END IF;
  IF NOT has_function_privilege('service_role',fn,'EXECUTE')
    OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
    OR EXISTS(SELECT 1 FROM pg_proc p WHERE p.oid=fn AND p.prosecdef)
  THEN RAISE EXCEPTION 'CB_A_LOCAL_CORRECTION_CONTRACT_DRIFT: %',sig; END IF;
 END LOOP;
 FOREACH sig IN ARRAY ARRAY[
 'public.powerhub_cba_deposit_receipt_correction_approve(bigint,bigint,uuid,bigint)',
 'public.powerhub_cba_deposit_refund_recovery_approve(bigint,bigint,uuid,bigint)'
 ] LOOP
  SELECT prosrc INTO STRICT b FROM pg_proc WHERE oid=to_regprocedure(sig);
  a:=strpos(b,'powerhub:accrual-period:');
  z:=strpos(b,'powerhub:gl-site:');
  x:=CASE WHEN sig LIKE '%receipt_correction%' THEN strpos(b,'powerhub:cba-deposit-correction:')
     ELSE strpos(b,'powerhub:cba-deposit-recovery:') END;
  y:=strpos(b,'FOR UPDATE;');
  IF a=0 OR z<=a OR x<=z OR y<=x THEN RAISE EXCEPTION 'CB_A_LOCAL_CORRECTION_LOCK_ORDER_DRIFT: %',sig; END IF;
  IF strpos(b,'public.powerhub_financial_gl_post_source(')=0
    OR (sig LIKE '%receipt_correction%' AND strpos(b,'public.powerhub_refund_subscriber_security_deposit(')=0)
    OR (sig LIKE '%refund_recovery%' AND strpos(b,'public.powerhub_record_security_deposit_receipt(')=0)
  THEN RAISE EXCEPTION 'CB_A_LOCAL_CORRECTION_WRITER_DRIFT: %',sig; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_LOCAL_CORRECTION_CATALOG_ORDER_PASS; contracts=6; approval paths=2; lexical order only; HTTP and global locks pending';
END $correction_contracts$;
-- No writer transaction or HTTP acceptance is established by this check.
ROLLBACK;
