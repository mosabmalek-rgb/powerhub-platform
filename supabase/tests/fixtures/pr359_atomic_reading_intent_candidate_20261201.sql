-- Test-only extension of the direct immutable reading candidate.
-- Existing claim GUC is an internal service-role composition boundary, not
-- evidence of caller trust or a release contract. Keep the persisted claim check.
DO $guard$ BEGIN IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'disposable atomic reading candidate only'; END IF; END $guard$;
ALTER TABLE public.meter_readings ADD COLUMN pr359_atomic_request_fingerprint text;
DO $patch$
DECLARE
 sig regprocedure := 'public.powerhub_create_reading_and_issue_invoice(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,boolean,timestamptz,text)'::regprocedure;
 offline_sig regprocedure := 'public.powerhub_create_reading_and_issue_invoice_with_offline_number(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,boolean,timestamptz,text,uuid,uuid,text,text)'::regprocedure;
 d text; old text; new text; i integer;
 anchors text[]:=ARRAY[
 '  v_tariff_id bigint;',
 '  -- Both operations execute in this transaction.',
 '  -- Idempotent replay: reuse an existing invoice and never bill a reading twice.'
 ];
 replacements text[]:=ARRAY[
 E'  v_tariff_id bigint;\n  v_atomic_intent text;\n  v_claim jsonb;',
 $a$  -- The claim context is set by the existing service-only offline wrapper.
  v_claim:=nullif(current_setting('powerhub.offline_invoice_claim',true),'')::jsonb;
  IF p_client_operation_id IS NOT NULL THEN
    v_atomic_intent:='reading-atomic-v1:'||encode(sha256(convert_to(jsonb_build_array(
      p_tenant_id,p_site_id,p_user_id,p_subscriber_id,p_client_operation_id,
      extract(epoch from p_due_date),p_billing_period,v_claim
    )::text,'UTF8')),'hex');
  END IF;
  -- Both operations execute in this transaction.$a$,
 $a$  IF p_client_operation_id IS NOT NULL THEN
    IF v_created.replayed THEN
      IF v_reading.pr359_atomic_request_fingerprint IS DISTINCT FROM v_atomic_intent THEN
        RAISE EXCEPTION 'READING_ATOMIC_INTENT_MISMATCH' USING ERRCODE='P0001';
      END IF;
    ELSE
      UPDATE public.meter_readings SET pr359_atomic_request_fingerprint=v_atomic_intent
        WHERE id=v_reading.id AND tenant_id=p_tenant_id AND subscriber_id=p_subscriber_id;
      IF NOT FOUND THEN RAISE EXCEPTION 'READING_ATOMIC_INTENT_PERSIST_FAILED' USING ERRCODE='P0001'; END IF;
    END IF;
  END IF;
  -- Idempotent replay: reuse an existing invoice and never bill a reading twice.$a$
 ];
BEGIN
 d:=pg_get_functiondef(sig);
 FOR i IN 1..array_length(anchors,1) LOOP
  old:=anchors[i];new:=replacements[i];
  IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'atomic intent anchor % drift',i; END IF;
  d:=replace(d,old,new);
 END LOOP;
 EXECUTE d;

 -- Replace only the earlier mutable-row guard. The immutable base digest
 -- now validates the original content, and the outer digest validates mode,
 -- period and claim input. Retain the independent persisted claim check.
 d:=pg_get_functiondef(offline_sig);
 old:=$a$  if v_result.replayed and not exists (
    select 1 from public.meter_readings r
    where r.id=v_result.reading_id and r.tenant_id=p_tenant_id
      and r.subscriber_id=p_subscriber_id and r.client_operation_id=p_client_operation_id::text
      and r.reading_value is not distinct from p_reading_value
      and r.reading_at is not distinct from p_reading_at
      and r.capture_method is not distinct from p_capture_method
      and r.image_hash is not distinct from nullif(p_image_hash,'')
  ) then
    raise exception 'OFFLINE_NUMBER_IDEMPOTENCY_MISMATCH' using errcode='P0001';
  end if;
$a$;
 IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'mutable reading guard anchor drift'; END IF;
 IF strpos(d,'public.powerhub_offline_number_claims c')=0 THEN RAISE EXCEPTION 'persisted claim guard absent'; END IF;
 EXECUTE replace(d,old,'');
END $patch$;
