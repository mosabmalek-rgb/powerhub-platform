-- Adapted from exact isolated candidate blob da2c6c3ae7cd5f29b96997f98a0cc7e6f7159f61.
-- Fresh, successful leaf creation only: never backfill a historical operation.
-- Both guarded definition patches execute atomically in this disposable clone.
BEGIN;
-- Disposable candidate only. Preserve original signatures, ACLs and metadata.
DO $patch$
DECLARE
 d text; old text; new text; i integer;
 sig regprocedure := 'public.powerhub_create_subscriber_with_opening_reading(bigint,bigint,bigint,text,text,text,text,text,uuid,integer,numeric,timestamptz,text,text,boolean)'::regprocedure;
 anchors text[] := ARRAY[
 '  v_owner boolean := false;',
 E'begin\n  if p_client_operation_id is not null then\n    select response into v_response\n    from public.offline_sync_operations',
 '      if coalesce(v_response->>''id'','''') = '''' then',
 '      operation_type, entity_type, entity_id, response',
 $a$        'referenceNotifications', jsonb_build_array()
      )
    );$a$
 ];
 replacements text[] := ARRAY[
 E'  v_owner boolean := false;\n  v_intent text;\n  v_original public.offline_sync_operations%rowtype;',
 $a$begin
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('powerhub:company-account-delta-tenant:'||p_tenant_id::text,0));
  IF (nullif(trim(p_opening_image_key),'') IS NULL) IS DISTINCT FROM (nullif(trim(p_opening_image_hash),'') IS NULL) THEN
    RAISE EXCEPTION 'OPENING_IMAGE_BINDING_INVALID' USING ERRCODE='P0001';
  END IF;
  if p_client_operation_id is not null then
    v_intent := 'subscriber-opening-v1:'||encode(sha256(convert_to(jsonb_build_array(
      p_tenant_id,p_site_id,p_user_id,p_client_operation_id,trim(p_full_name),trim(p_phone),
      nullif(trim(p_whatsapp_number),''),nullif(trim(p_address),''),p_subscription_type,
      trim_scale(p_opening_reading),extract(epoch from p_opening_reading_at),
      nullif(trim(p_opening_image_hash),''),p_opening_reading_approved
    )::text,'UTF8')),'hex');
    select * into v_original
    from public.offline_sync_operations$a$,
 $a$      if v_original.tenant_id IS DISTINCT FROM p_tenant_id OR v_original.site_id IS DISTINCT FROM p_site_id
        OR v_original.operation_type IS DISTINCT FROM 'subscriber_create' OR v_original.entity_type IS DISTINCT FROM 'subscriber'
        OR v_original.request_fingerprint IS DISTINCT FROM v_intent THEN
        RAISE EXCEPTION 'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' USING ERRCODE='P0001';
      END IF;
      v_response := v_original.response;
      if coalesce(v_response->>'id','') = '' then$a$,
 '      operation_type, entity_type, entity_id, response, request_fingerprint',
 $a$        'referenceNotifications', jsonb_build_array()
      ), v_intent
    );$a$
 ];
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable candidate only'; END IF;
 d:=pg_get_functiondef(sig);
 FOR i IN 1..array_length(anchors,1) LOOP
   old:=anchors[i];new:=replacements[i];
   IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'opening candidate anchor % drift',i; END IF;
   d:=replace(d,old,new);
 END LOOP;
 -- A uniqueness failure is not evidence of an exact replay. Same-tenant
 -- exact replays are serialized before lookup by the outer publication lock.
 old:=E'\nexception when unique_violation then\n';
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'opening unique handler anchor drift'; END IF;
 d:=split_part(d,old,1)||E'\nend;\n$function$\n';
 EXECUTE d;
END $patch$;

DO $patch$
DECLARE
 sig regprocedure := 'public.powerhub_create_subscriber_with_security_deposit(bigint,bigint,bigint,text,text,text,text,text,uuid,integer,numeric,timestamptz,text,text,boolean,uuid,uuid,text,numeric,bigint,text,text,text,uuid)'::regprocedure;
 d text; old text; new text; i integer;
 anchors text[] := ARRAY[
 '  v_base record;',
 '  if p_offline_grant_id is not null then',
 '  select r.payment_id into v_deposit_payment_id',
 '  return query select v_subscriber_id,v_subscriber_no,v_opening_reading_id,v_opening_reading_status,'
 ];
 replacements text[] := ARRAY[
 E'  v_base record;\n  v_intent text;\n  v_original public.offline_sync_operations%rowtype;\n  v_updated integer;',
 $a$  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('powerhub:company-account-delta-tenant:'||p_tenant_id::text,0));
  IF p_client_operation_id=p_security_deposit_operation_id OR
     (p_offline_grant_id IS NULL AND (p_offline_device_id IS NOT NULL OR p_offline_number_value IS NOT NULL)) OR
     (nullif(trim(p_opening_image_key),'') IS NULL) IS DISTINCT FROM (nullif(trim(p_opening_image_hash),'') IS NULL) OR
     (p_opening_reading IS NULL AND (p_opening_reading_at IS NOT NULL OR p_opening_reading_approved OR p_opening_image_hash IS NOT NULL)) THEN
    RAISE EXCEPTION 'SUBSCRIBER_COMPOSITION_INPUT_INVALID' USING ERRCODE='P0001';
  END IF;
  v_intent := 'subscriber-deposit-v1:'||encode(sha256(convert_to(jsonb_build_array(
    p_tenant_id,p_site_id,p_user_id,p_client_operation_id,trim(p_full_name),trim(p_phone),
    nullif(trim(p_whatsapp_number),''),nullif(trim(p_address),''),p_subscription_type,
    trim_scale(p_opening_reading),extract(epoch from p_opening_reading_at),nullif(trim(p_opening_image_hash),''),p_opening_reading_approved,
    p_offline_device_id,p_offline_grant_id,p_offline_number_value,trim_scale(p_security_deposit_amount),
    p_security_deposit_company_account_id,p_security_deposit_payment_method,p_security_deposit_payment_no,
    p_security_deposit_reference_no,p_security_deposit_operation_id
  )::text,'UTF8')),'hex');
  SELECT * INTO v_original FROM public.offline_sync_operations o
   WHERE o.user_id=p_user_id AND o.client_operation_id=p_client_operation_id::text;
  IF FOUND THEN
    IF v_original.tenant_id IS DISTINCT FROM p_tenant_id OR v_original.site_id IS DISTINCT FROM p_site_id
       OR v_original.operation_type IS DISTINCT FROM 'subscriber_create' OR v_original.entity_type IS DISTINCT FROM 'subscriber'
       OR v_original.request_fingerprint IS DISTINCT FROM v_intent
       OR v_original.response->>'id' IS DISTINCT FROM v_original.entity_id::text
       OR NOT EXISTS(SELECT 1 FROM public.offline_sync_operations o WHERE o.user_id=p_user_id
          AND o.tenant_id=p_tenant_id AND o.site_id=p_site_id AND o.client_operation_id=p_security_deposit_operation_id::text
          AND o.operation_type='security_deposit_receipt' AND o.entity_type='subscriber_balance' AND o.entity_id=v_original.entity_id
          AND o.response->>'paymentId'=v_original.response->>'securityDepositPaymentId') THEN
      RAISE EXCEPTION 'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' USING ERRCODE='P0001';
    END IF;
    IF p_offline_grant_id IS NOT NULL AND NOT EXISTS(SELECT 1 FROM public.powerhub_offline_number_claims c
      WHERE c.tenant_id=p_tenant_id AND c.site_id=p_site_id AND c.user_id=p_user_id AND c.device_id=p_offline_device_id
       AND c.grant_id=p_offline_grant_id AND c.number_kind='subscriber' AND c.partition_key='global'
       AND c.number_value::text=p_offline_number_value AND c.client_operation_id=p_client_operation_id::text AND c.entity_type='subscriber') THEN
      RAISE EXCEPTION 'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' USING ERRCODE='P0001';
    END IF;
    SELECT r.payment_id INTO v_deposit_payment_id FROM public.powerhub_record_security_deposit_receipt(
      p_tenant_id,p_site_id,p_user_id,v_original.entity_id,p_security_deposit_payment_no,
      p_security_deposit_amount,p_security_deposit_company_account_id,p_security_deposit_payment_method,
      p_security_deposit_reference_no,p_security_deposit_operation_id) r WHERE r.replayed;
    IF v_deposit_payment_id IS NULL OR v_deposit_payment_id::text IS DISTINCT FROM v_original.response->>'securityDepositPaymentId' THEN
      RAISE EXCEPTION 'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' USING ERRCODE='P0001';
    END IF;
    RETURN QUERY SELECT v_original.entity_id,v_original.response->>'subscriberNo',
      (v_original.response->>'openingReadingId')::bigint,v_original.response->>'openingReadingStatus',true,v_deposit_payment_id;
    RETURN;
  END IF;
  if p_offline_grant_id is not null then$a$,
 $a$  IF v_replayed IS DISTINCT FROM false THEN RAISE EXCEPTION 'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' USING ERRCODE='P0001'; END IF;
  select r.payment_id into v_deposit_payment_id$a$,
 $a$  UPDATE public.offline_sync_operations o SET request_fingerprint=v_intent,
    response=o.response||jsonb_build_object('securityDepositPaymentId',v_deposit_payment_id)
   WHERE o.tenant_id=p_tenant_id AND o.site_id=p_site_id AND o.user_id=p_user_id
    AND o.client_operation_id=p_client_operation_id::text AND o.entity_id=v_subscriber_id AND o.operation_type='subscriber_create'
    AND o.entity_type='subscriber' AND o.response->>'id'=v_subscriber_id::text;
  GET DIAGNOSTICS v_updated=ROW_COUNT;
  IF v_updated<>1 THEN RAISE EXCEPTION 'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' USING ERRCODE='P0001'; END IF;
  return query select v_subscriber_id,v_subscriber_no,v_opening_reading_id,v_opening_reading_status,$a$
 ];
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'disposable candidate only'; END IF;
 d:=pg_get_functiondef(sig);
 FOR i IN 1..array_length(anchors,1) LOOP
  old:=anchors[i];new:=replacements[i];
  IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'deposit candidate anchor % drift',i; END IF;
  d:=replace(d,old,new);
 END LOOP;
 EXECUTE d;
END $patch$;

COMMIT;
