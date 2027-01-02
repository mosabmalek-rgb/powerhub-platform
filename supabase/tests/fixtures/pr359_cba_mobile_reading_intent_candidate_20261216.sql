-- Exact retry of the original field reading, not just the original UUID.
-- Disposable clean-baseline composition; no historical backfill or hosted change.
BEGIN;
DO $patch$
DECLARE
 fn oid:=to_regprocedure('public.powerhub_mobile_create_field_reading(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,text,double precision,double precision)');
 original text; expected text; old text; replacement text; before_meta jsonb; after_meta jsonb; i integer;
 anchors text[]:=ARRAY[
  '  v_notes text;',
  $a$  select * into v_existing
    from public.meter_readings$a$,
  $a$    -- A completed operation belongs to its original actor. A later transfer$a$,
  $a$  -- Match the lock order used by the canonical reading RPC.$a$,
  $a$      'clientOperationId', p_client_operation_id,$a$
 ];
 replacements text[]:=ARRAY[
  E'  v_notes text;\n  v_intent text;',
  $a$  -- Bind the original request, not mutable review fields or a random storage key.
  -- Time is normalized to epoch and decimal scale is normalized numerically.
  v_intent := 'mobile-reading-v1:'||encode(sha256(convert_to(jsonb_build_array(
    p_tenant_id,p_site_id,p_user_id,p_subscriber_id,p_client_operation_id,
    extract(epoch from p_reading_at),trim_scale(p_reading_value),p_capture_method,
    nullif(trim(p_image_hash),''),nullif(trim(p_notes),''),p_is_reading_reset,
    p_field_verified,p_latitude,p_longitude
  )::text,'UTF8')),'hex');

  select * into v_existing
    from public.meter_readings$a$,
  $a$    -- Fail closed for missing or ambiguous original evidence. Do not infer
    -- equivalence from the current, potentially reviewed reading values.
    IF (SELECT count(*) FROM public.audit_logs a
        WHERE a.tenant_id=p_tenant_id AND a.entity_type='meter_reading'
          AND a.entity_id=v_existing.id::text AND a.action='mobile_create')<>1
      OR NOT EXISTS(SELECT 1 FROM public.audit_logs a
        WHERE a.tenant_id=p_tenant_id AND a.site_id=p_site_id AND a.user_id=p_user_id
          AND a.entity_type='meter_reading' AND a.entity_id=v_existing.id::text
          AND a.action='mobile_create'
          AND a.after_data->>'clientOperationId'=p_client_operation_id::text
          AND a.after_data->>'requestFingerprint'=v_intent)
    THEN RAISE EXCEPTION 'MOBILE_READING_IDEMPOTENCY_KEY_REUSED' USING ERRCODE='23505'; END IF;

    -- A completed operation belongs to its original actor. A later transfer$a$,
  $a$  -- A retry can omit the random upload key only when original intent matched.
  -- A genuinely new operation must bind the uploaded evidence to its hash.
  IF (nullif(trim(p_image_key),'') IS NULL) IS DISTINCT FROM
     (nullif(trim(p_image_hash),'') IS NULL)
  THEN RAISE EXCEPTION 'MOBILE_READING_IMAGE_BINDING_INVALID' USING ERRCODE='22023'; END IF;

  -- Match the lock order used by the canonical reading RPC.$a$,
  $a$      'requestFingerprint', v_intent,
      'clientOperationId', p_client_operation_id,$a$
 ];
BEGIN
 IF current_database() NOT IN ('pr359_runtime_integration_test','field_reading_distribution_test')
 OR current_user<>'postgres' THEN RAISE EXCEPTION 'disposable mobile intent only'; END IF;
 IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_MOBILE_INTENT_ROUTINE_MISSING'; END IF;
 SELECT pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc' INTO STRICT original,before_meta FROM pg_proc p WHERE p.oid=fn;
 expected:=original;
 FOR i IN 1..cardinality(anchors) LOOP
  old:=anchors[i];replacement:=replacements[i];
  IF (length(expected)-length(replace(expected,old,'')))/length(old)<>1
  THEN RAISE EXCEPTION 'CB_A_MOBILE_INTENT_ANCHOR_DRIFT %',i; END IF;
  expected:=replace(expected,old,replacement);
 END LOOP;
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_meta FROM pg_proc p WHERE p.oid=fn;
 IF before_meta IS DISTINCT FROM after_meta OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_MOBILE_INTENT_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_MOBILE_READING_INTENT_INSTALL_PASS; exact request fingerprint in original audit; no ACL change';
END $patch$;
COMMIT;
