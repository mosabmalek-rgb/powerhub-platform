-- Exact disposable-runtime candidate: common payment-number lock rank.
-- Replay and original duplicate behavior preserved; no target installation.
DO $payment_number_rank$
DECLARE change record; fn oid; body text; ddl text; target text; expected text; metadata jsonb; receipt_fn constant oid:='public.powerhub_record_security_deposit_receipt(bigint,bigint,bigint,bigint,text,numeric,bigint,text,text,uuid)'::regprocedure::oid;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR session_user<>'postgres' OR inet_server_addr() IS NOT NULL OR pg_is_in_recovery()
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
 OR current_setting('cron.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 OR current_setting('pg_net.database_name',true) IS DISTINCT FROM 'pr359_cba_cron_idle'
 THEN RAISE EXCEPTION 'CB_A_PAYMENT_NUMBER_RANK_DISPOSABLE_ONLY'; END IF;
 IF NOT EXISTS(SELECT FROM pg_proc p WHERE p.oid=receipt_fn AND p.prosecdef AND p.proowner='postgres'::regrole AND encode(sha256(convert_to(p.prosrc,'UTF8')),'hex')='214b2f3f381519977faab2ef4e5a6e5a5773595d28d96a33ef77bfd798cf2a0d')
 OR NOT has_function_privilege('service_role',receipt_fn,'EXECUTE') OR has_function_privilege('anon',receipt_fn,'EXECUTE') OR has_function_privilege('authenticated',receipt_fn,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_PAYMENT_NUMBER_RANK_RECEIPT_DRIFT'; END IF;
 FOR change IN SELECT * FROM (VALUES
  ('public.powerhub_create_payment(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid)','a6a333fcc66ebd2c89e27ab0177330d571e5c5945e7428fabb5c9a6c4bdcf7da','9e577cec9ff0583e3af88d8409fca7d7d92c2a44f97910f75882a66f4a3879c0',$remove$  perform pg_advisory_xact_lock(hashtext(p_payment_no));
$remove$,$anchor$  if p_collector_session_id is not null then
$anchor$,$replacement$  perform pg_advisory_xact_lock(hashtext(p_payment_no));
  if exists(select 1 from public.payments where payment_no=p_payment_no) then raise exception 'DUPLICATE_PAYMENT_NO' using errcode='P0001'; end if;
  if p_collector_session_id is not null then
$replacement$),
  ('public.powerhub_create_payment_with_discount(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid,numeric,text)','18015e692dbe77be92a41cde61e11d8e18f089c097f272bd383e9ed6de381389','f94b911789e4e08664e1f64c76f01564f67a8dbd41f519b492fa6836cb8885dc',$remove$  perform pg_advisory_xact_lock(hashtext(p_payment_no));
$remove$,$anchor$  if p_collector_session_id is not null then
$anchor$,$replacement$  perform pg_advisory_xact_lock(hashtext(p_payment_no));
  if exists(select 1 from public.payments where payment_no=p_payment_no) then raise exception 'DUPLICATE_PAYMENT_NO' using errcode='P0001'; end if;
  if p_collector_session_id is not null then
$replacement$),
  ('public.powerhub_refund_subscriber_security_deposit(bigint,bigint,bigint,bigint,numeric,text,bigint,text,text,uuid,boolean)','95ad0a6b125f570fc2cb54b138b13024bff82413d2f20901188609a78fb614ac','3b91661ac04adcdaacdcb17b5b441b0453b73174b446244417176cb7fbaaa9c8',$remove$    perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext(p_payment_no));
$remove$,$anchor$  -- Use the subscriber deposit to settle outstanding invoices in oldest-first order.
$anchor$,$replacement$  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext(p_payment_no));

  -- Use the subscriber deposit to settle outstanding invoices in oldest-first order.
$replacement$)
 ) AS changes(signature,source_sha,target_sha,remove_text,anchor_text,replacement_text)
 LOOP
  fn:=change.signature::regprocedure::oid;
  SELECT p.prosrc,pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc' INTO STRICT body,ddl,metadata
  FROM pg_proc p WHERE p.oid=fn AND p.proowner='postgres'::regrole AND p.prosecdef=(change.signature LIKE 'public.powerhub_refund_subscriber_security_deposit(%');
  IF encode(sha256(convert_to(body,'UTF8')),'hex')<>change.source_sha
   OR cardinality(string_to_array(body,change.remove_text))<>2
   OR cardinality(string_to_array(body,change.anchor_text))<>2
   OR strpos(body,change.remove_text)=0
   OR NOT has_function_privilege('service_role',fn,'EXECUTE')
   OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_PAYMENT_NUMBER_RANK_SOURCE_DRIFT %',change.signature; END IF;
  target:=replace(replace(body,change.remove_text,''),change.anchor_text,change.replacement_text);
  IF encode(sha256(convert_to(target,'UTF8')),'hex')<>change.target_sha OR cardinality(string_to_array(ddl,body))<>2
  THEN RAISE EXCEPTION 'CB_A_PAYMENT_NUMBER_RANK_TARGET_DRIFT %',change.signature; END IF;
  expected:=replace(ddl,body,target); EXECUTE expected;
  IF NOT EXISTS(SELECT FROM pg_proc p WHERE p.oid=fn AND p.prosrc=target AND (to_jsonb(p)-'prosrc')=metadata)
   OR pg_get_functiondef(fn) IS DISTINCT FROM expected
  THEN RAISE EXCEPTION 'CB_A_PAYMENT_NUMBER_RANK_METADATA_DRIFT %',change.signature; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_PAYMENT_NUMBER_RANK_CANDIDATE_APPLIED changed_bodies=3 receipt_unchanged=true metadata_unchanged=true disposable_only=true';
END $payment_number_rank$;
