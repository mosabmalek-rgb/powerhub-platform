-- Disposable-only proof of the original reading intent, not release DDL.
-- A dedicated column is one candidate storage design; no historical digest
-- is fabricated from mutable reading rows. Atomic mode/claim identity and
-- legacy recovery need separate approval.
DO $guard$ BEGIN IF current_database()<>'maintenance_phase_c_test' THEN RAISE EXCEPTION 'disposable reading candidate only'; END IF; END $guard$;
ALTER TABLE public.meter_readings ADD COLUMN pr359_original_request_fingerprint text;
DO $patch$
DECLARE
 sig regprocedure := 'public.powerhub_create_reading(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,boolean)'::regprocedure;
 d text; old text; new text; i integer;
 anchors text[]:=ARRAY[
 '  v_day_end timestamptz;',
 '  if p_client_operation_id is not null then',
 '    if found then',
 '  ) returning id into v_reading_id;'
 ];
 replacements text[]:=ARRAY[
 E'  v_day_end timestamptz;\n  v_intent text;',
 $a$  if p_client_operation_id is not null then
    v_intent:='reading-create-v1:'||encode(sha256(convert_to(jsonb_build_array(
      p_tenant_id,p_site_id,p_user_id,p_subscriber_id,p_client_operation_id,
      extract(epoch from p_reading_at),trim_scale(p_reading_value),p_capture_method,
      nullif(p_image_hash,''),nullif(trim(p_notes),''),
      p_is_reading_reset,p_field_verified,p_can_override_same_day
    )::text,'UTF8')),'hex');
    IF (nullif(p_image_key,'') IS NULL) IS DISTINCT FROM (nullif(p_image_hash,'') IS NULL) THEN
      RAISE EXCEPTION 'READING_IMAGE_BINDING_INVALID' USING ERRCODE='P0001';
    END IF;$a$,
 $a$    if found then
      IF v_existing.pr359_original_request_fingerprint IS DISTINCT FROM v_intent THEN
        RAISE EXCEPTION 'READING_INTENT_MISMATCH' USING ERRCODE='P0001';
      END IF;$a$,
 $a$  ) returning id into v_reading_id;
  IF p_client_operation_id IS NOT NULL THEN
    UPDATE public.meter_readings SET pr359_original_request_fingerprint=v_intent
      WHERE id=v_reading_id AND tenant_id=p_tenant_id AND subscriber_id=p_subscriber_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'READING_INTENT_PERSIST_FAILED' USING ERRCODE='P0001'; END IF;
  END IF;$a$
 ];
BEGIN
 d:=pg_get_functiondef(sig);
 FOR i IN 1..array_length(anchors,1) LOOP
  old:=anchors[i];new:=replacements[i];
  IF (length(d)-length(replace(d,old,'')))/length(old)<>1 THEN RAISE EXCEPTION 'reading intent candidate anchor % drift',i; END IF;
  d:=replace(d,old,new);
 END LOOP;
 EXECUTE d;
END $patch$;
