-- Disposable candidate only. Standard and discounted receipts must take the
-- same row locks in the same order, before either changes the invoice.
-- The collector session row orders receipt vs. close in both directions.
BEGIN;
DO $collector_lane$
DECLARE
  target record;
  routine oid;
  original text;
  expected text;
  metadata_before jsonb;
  metadata_after jsonb;
  close_lock text:='  perform pg_advisory_xact_lock(p_session_id);'||chr(10);
  session_check text:=$o$  if p_collector_session_id is not null and not exists(select 1 from public.collector_sessions where id=p_collector_session_id and tenant_id=p_tenant_id and site_id=p_site_id and collector_user_id=p_user_id and status='open') then raise exception 'COLLECTOR_SESSION_NOT_OPEN' using errcode='P0001'; end if;$o$;
  session_lock text:=$n$  if p_collector_session_id is not null then
    perform 1 from public.collector_sessions
    where id=p_collector_session_id and tenant_id=p_tenant_id and site_id=p_site_id
      and collector_user_id=p_user_id and status='open'
    for share;
    if not found then raise exception 'COLLECTOR_SESSION_NOT_OPEN' using errcode='P0001'; end if;
  end if;$n$;
  discount_subscriber_check text:=$o$  if not exists(select 1 from public.subscribers where id=p_subscriber_id and tenant_id=p_tenant_id and site_id=p_site_id  ) then raise exception 'SUBSCRIBER_OUT_OF_SCOPE_OR_INACTIVE' using errcode='P0001'; end if;$o$;
  subscriber_lock text:=$n$  perform 1 from public.subscribers
  where id=p_subscriber_id and tenant_id=p_tenant_id and site_id=p_site_id
    and service_status='active' and archived_at is null
  for update;
  if not found then raise exception 'SUBSCRIBER_OUT_OF_SCOPE_OR_INACTIVE' using errcode='P0001'; end if;$n$;
  account_lock text:='select * into v_account from public.company_accounts where id=p_company_account_id and tenant_id=p_tenant_id and is_active=true for update';
  invoice_lock text:='perform pg_advisory_xact_lock(p_invoice_id);';
  close_row text:='select * into v_session from public.collector_sessions where id=p_session_id and tenant_id=p_tenant_id and site_id=p_site_id for update';
  close_total text:='into v_expected from public.payments where collector_session_id=p_session_id';
BEGIN
  IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
     OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
     OR pg_is_in_recovery() THEN
    RAISE EXCEPTION 'CB_A_COLLECTOR_LOCK_DISPOSABLE_ONLY';
  END IF;
  FOR target IN SELECT * FROM (VALUES
    ('standard','public.powerhub_create_payment(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid)'),
    ('discount','public.powerhub_create_payment_with_discount(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid,numeric,text)'),
    ('close','public.powerhub_close_collector_session(bigint,bigint,bigint,bigint,numeric,text,boolean)')
  ) AS x(lane,signature) LOOP
    routine:=to_regprocedure(target.signature);
    SELECT pg_get_functiondef(oid),to_jsonb(p)-'prosrc' INTO STRICT original,metadata_before
      FROM pg_catalog.pg_proc p WHERE oid=routine;
    IF target.lane='close' THEN
      IF (length(original)-length(replace(original,close_lock,'')))/length(close_lock)<>1
         OR strpos(original,close_row)<=strpos(original,close_lock)
         OR strpos(original,close_total)<=strpos(original,close_row) THEN
        RAISE EXCEPTION 'CB_A_COLLECTOR_CLOSE_ANCHOR_DRIFT';
      END IF;
      expected:=replace(original,close_lock,'');
    ELSE
      IF (length(original)-length(replace(original,session_check,'')))/length(session_check)<>1
         OR strpos(original,session_lock)>0 THEN
        RAISE EXCEPTION 'CB_A_COLLECTOR_RECEIPT_ANCHOR_DRIFT: %',target.lane;
      END IF;
      expected:=replace(original,session_check,session_lock);
      IF target.lane='discount' THEN
        IF (length(original)-length(replace(original,discount_subscriber_check,'')))/length(discount_subscriber_check)<>1 THEN
          RAISE EXCEPTION 'CB_A_COLLECTOR_DISCOUNT_ANCHOR_DRIFT';
        END IF;
        expected:=replace(expected,discount_subscriber_check,subscriber_lock);
      END IF;
      IF strpos(expected,subscriber_lock)=0
         OR strpos(expected,account_lock)<=strpos(expected,subscriber_lock)
         OR strpos(expected,session_lock)<=strpos(expected,account_lock)
         OR strpos(expected,invoice_lock)<=strpos(expected,session_lock) THEN
        RAISE EXCEPTION 'CB_A_COLLECTOR_PAYMENT_ORDER_DRIFT: %',target.lane;
      END IF;
    END IF;
    EXECUTE expected;
    SELECT to_jsonb(p)-'prosrc' INTO STRICT metadata_after FROM pg_catalog.pg_proc p WHERE oid=routine;
    IF metadata_after IS DISTINCT FROM metadata_before OR pg_get_functiondef(routine) IS DISTINCT FROM expected THEN
      RAISE EXCEPTION 'CB_A_COLLECTOR_LOCK_METADATA_DRIFT: %',target.lane;
    END IF;
  END LOOP;
  RAISE NOTICE 'PR359_CBA_COLLECTOR_LOCK_ORDER_INSTALL_PASS; standard and discounted receipts; scoped session close; no ACL changes; global order not certified';
END;
$collector_lane$;
COMMIT;
