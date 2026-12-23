-- Independent candidate boundary, never a hosted probe or ownership approval.
BEGIN;
DO $guard$
BEGIN
 IF current_database() <> 'pr359_runtime_integration_test'
    OR current_user <> 'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
    OR pg_is_in_recovery()
    OR EXISTS (SELECT 1 FROM auth.users)
    OR EXISTS (SELECT 1 FROM public.users)
    OR EXISTS (SELECT 1 FROM public.staff_password_reset_intents)
 THEN RAISE EXCEPTION 'CB_A_A5_SHARED_FRONTIER_DISPOSABLE_ONLY';
 END IF;
END $guard$;

DO $auth$
DECLARE v_child regclass; v_name text; v_matches integer; v_failure text;
        v_parent uuid := 'cba00000-0000-4000-8000-000000000105';
        v_missing uuid := 'cba00000-0000-4000-8000-000000000106';
        v_pinned bigint := 92000000000000105;
BEGIN
 FOR v_child,v_name IN
  SELECT * FROM (VALUES
   ('public.users'::regclass,'users_auth_user_id_fkey'),
   ('public.staff_password_reset_intents'::regclass,'staff_password_reset_intents_auth_user_id_fkey')
  ) AS expected(child,name)
 LOOP
  SELECT count(*) INTO v_matches
  FROM pg_constraint fk
  JOIN pg_attribute ck ON ck.attrelid=fk.conrelid AND ck.attname='auth_user_id' AND NOT ck.attisdropped
  JOIN pg_attribute pk ON pk.attrelid=fk.confrelid AND pk.attname='id' AND NOT pk.attisdropped
  JOIN pg_constraint parent_pk ON parent_pk.conrelid=fk.confrelid AND parent_pk.contype='p'
                              AND parent_pk.conindid=fk.conindid AND parent_pk.conkey=ARRAY[pk.attnum]
  WHERE fk.conrelid=v_child AND fk.conname=v_name AND fk.contype='f'
    AND fk.confrelid='auth.users'::regclass AND fk.conkey=ARRAY[ck.attnum]
    AND fk.confkey=ARRAY[pk.attnum] AND ck.atttypid='uuid'::regtype AND pk.atttypid='uuid'::regtype
    AND fk.convalidated AND fk.confdeltype='c' AND NOT fk.condeferrable;
  IF v_matches <> 1 THEN RAISE EXCEPTION 'CB_A_A5_AUTH_FK_MISMATCH child=%',v_child; END IF;
 END LOOP;

 BEGIN
  INSERT INTO public.users(id,auth_user_id,name,email,role,account_status) OVERRIDING SYSTEM VALUE
  VALUES(v_pinned,v_missing,'Disposable orphan probe','cba-shared-frontier-orphan@example.invalid','user','active');
  RAISE EXCEPTION 'CB_A_A5_AUTH_ORPHAN_NOT_REJECTED';
 EXCEPTION WHEN foreign_key_violation THEN
  GET STACKED DIAGNOSTICS v_failure = CONSTRAINT_NAME;
  IF v_failure IS DISTINCT FROM 'users_auth_user_id_fkey' THEN RAISE; END IF;
 END;

 INSERT INTO auth.users(id,email,aud,role)
 VALUES(v_parent,'cba-shared-frontier@example.invalid','authenticated','authenticated');
 INSERT INTO public.users(id,auth_user_id,name,email,role,account_status) OVERRIDING SYSTEM VALUE
 VALUES(v_pinned,v_parent,'Disposable dependent probe','cba-shared-frontier-dependent@example.invalid','user','active');
 IF NOT EXISTS (SELECT 1 FROM public.users WHERE id=v_pinned AND auth_user_id=v_parent)
 THEN RAISE EXCEPTION 'CB_A_A5_AUTH_LINK_MISSING'; END IF;
 DELETE FROM auth.users WHERE id=v_parent;
 IF EXISTS (SELECT 1 FROM public.users WHERE id=v_pinned)
 THEN RAISE EXCEPTION 'CB_A_A5_AUTH_CASCADE_MISSING'; END IF;
END $auth$;

-- Test index eligibility for the exact production search expression. This is
-- intentionally not a benchmark or evidence of plan choice on a populated DB.
SET LOCAL enable_seqscan = off;
DO $index$
DECLARE v_plan jsonb;
BEGIN
 IF NOT EXISTS (
  SELECT 1 FROM pg_index i JOIN pg_class idx ON idx.oid=i.indexrelid
  JOIN pg_am am ON am.oid=idx.relam AND am.amname='gin'
  JOIN pg_opclass op ON op.oid=i.indclass[0] AND op.opcname='gin_trgm_ops' AND op.opcmethod=am.oid
  JOIN pg_namespace n ON n.oid=op.opcnamespace AND n.nspname='extensions'
  JOIN pg_depend dep ON dep.classid='pg_opclass'::regclass AND dep.objid=op.oid
                    AND dep.refclassid='pg_extension'::regclass AND dep.deptype='e'
  JOIN pg_extension e ON e.oid=dep.refobjid AND e.extname='pg_trgm'
  WHERE i.indrelid='public.account_transactions'::regclass
    AND i.indexrelid=to_regclass('public.account_transactions_search_document_trgm_idx')
    AND i.indisvalid AND i.indisready AND i.indnkeyatts=1 AND i.indpred IS NULL
 ) THEN RAISE EXCEPTION 'CB_A_A5_SHARED_GIN_OPERATOR_CLASS_MISSING'; END IF;
 EXECUTE $query$EXPLAIN (FORMAT JSON) SELECT tx.id FROM public.account_transactions tx
 WHERE private.powerhub_account_transaction_search_document(
  tx.description,tx.transaction_type,tx.id,tx.reference_no,
  tx.related_payment_id,tx.related_account_id,tx.occurred_at
 ) ILIKE '%candidatefrontierproof%'$query$ INTO v_plan;
 IF NOT jsonb_path_exists(v_plan,
   '$.** ? (@."Index Name" == "account_transactions_search_document_trgm_idx")')
 THEN RAISE EXCEPTION 'CB_A_A5_SHARED_GIN_PLAN_MISMATCH'; END IF;
END $index$;
ROLLBACK;

DO $verify$
BEGIN
 IF EXISTS (SELECT 1 FROM auth.users)
    OR EXISTS (SELECT 1 FROM public.users)
    OR EXISTS (SELECT 1 FROM public.staff_password_reset_intents)
 THEN RAISE EXCEPTION 'CB_A_A5_SHARED_FRONTIER_ROLLBACK_MISMATCH'; END IF;
END $verify$;
SELECT 'PR359_CBA_RESTORED_A5_SHARED_FRONTIER_PASS; exact two Auth FKs; users orphan/cascade; managed GIN eligible; no hosted changes';
