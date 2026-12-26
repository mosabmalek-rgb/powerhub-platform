-- Disposable candidate only. Standard and discounted receipts must take the
-- same row locks in the same order, before either changes the invoice.
-- The collector session row orders receipt vs. close in both directions.
-- The scoped invoice row is the common payment lock. Do not also lock the
-- raw invoice ID: that key overlaps the legacy bigint account/subscriber keys.
BEGIN;
-- Bind the four original Staging-matching inventory routines before any overlay.
DO $inventory_legacy_pins$
DECLARE expected record; installed text[];
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_INVENTORY_PIN_NOT_DISPOSABLE'; END IF;
 FOR expected IN SELECT * FROM (VALUES
   ('powerhub_inventory_post_stocktake','d28af33875312d97199abd2cbe30e3c09aba6222f4aef4db1d13b47084fb9f58'),
   ('powerhub_inventory_purchase_auto_receive','99f2a095e3273a79755e90d77fbe8fbb4589e820af6f13a17c0fac7b3298798b'),
   ('powerhub_inventory_receive_purchase','b6e29d458d800ad8720382897a37b553e501dcf6c93d1c226075453c23c13095'),
   ('powerhub_inventory_record_fuel_fill','7c7a4e45ffe66ee720c7a69ef2c16cc86d18175738f6cd72083d4cb208cfb36f')
 ) AS x(name,digest) LOOP
   SELECT array_agg(pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex'))
   INTO installed FROM pg_proc p
   WHERE p.proname=expected.name AND p.pronamespace='public'::regnamespace AND p.prokind='f';
   IF installed IS DISTINCT FROM ARRAY[expected.digest] THEN
     RAISE EXCEPTION 'CB_A_INVENTORY_LEGACY_DIGEST_DRIFT: %',expected.name;
   END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_INVENTORY_LEGACY_PINS_PASS routines=4 hosted_install_authorized=false';
END
$inventory_legacy_pins$;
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
  raw_invoice_pattern constant text:='pg_advisory_xact_lock[[:space:]]*[(][[:space:]]*p_invoice_id[[:space:]]*[)]';
  invoice_lock constant text:='perform pg_advisory_xact_lock(p_invoice_id);';
  invoice_row constant text:='select * into v_invoice from public.invoices where id=p_invoice_id and tenant_id=p_tenant_id and site_id=p_site_id and subscriber_id=p_subscriber_id for update;';
  legacy_invoice_writer_count integer;
  close_row text:='select * into v_session from public.collector_sessions where id=p_session_id and tenant_id=p_tenant_id and site_id=p_site_id for update';
  close_total text:='into v_expected from public.payments where collector_session_id=p_session_id';
BEGIN
  IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
     OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
     OR pg_is_in_recovery() THEN
    RAISE EXCEPTION 'CB_A_COLLECTOR_LOCK_DISPOSABLE_ONLY';
  END IF;
  SELECT count(*) INTO legacy_invoice_writer_count
  FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public' AND p.prokind IN ('f','p') AND p.prosrc ~* raw_invoice_pattern;
  IF legacy_invoice_writer_count<>2 THEN
    RAISE EXCEPTION 'CB_A_RAW_INVOICE_LOCK_COHORT_DRIFT: %',legacy_invoice_writer_count;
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
      IF (length(expected)-length(replace(expected,invoice_lock,'')))/length(invoice_lock)<>1
         OR strpos(expected,invoice_row)<=strpos(expected,invoice_lock) THEN
        RAISE EXCEPTION 'CB_A_SCOPED_INVOICE_ROW_LOCK_DRIFT: %',target.lane;
      END IF;
      expected:=replace(expected,
        CASE WHEN target.lane='standard' THEN '    ' ELSE '  ' END||invoice_lock||chr(10),'');
      IF expected ~* raw_invoice_pattern
         OR strpos(expected,subscriber_lock)=0
         OR strpos(expected,account_lock)<=strpos(expected,subscriber_lock)
         OR strpos(expected,session_lock)<=strpos(expected,account_lock)
         OR strpos(expected,invoice_row)<=strpos(expected,session_lock) THEN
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
  RAISE NOTICE 'PR359_CBA_SCOPED_INVOICE_ROW_LOCK_INSTALL_PASS; two raw invoice keys removed; scoped invoice row locks retained';
END;
$collector_lane$;
-- All installed reading writers already serialize on the same meter-reading row.
-- Move the whole cohort together so an unrelated bigint key cannot block them.
DO $reading_lane$
DECLARE
  sig text; routine oid; original text; expected text; lock_line text; metadata_before jsonb; metadata_after jsonb;
  cohort integer;
  lock_pattern constant text:='pg_advisory_xact_lock[[:space:]]*[(][[:space:]]*p_reading_id[[:space:]]*[)]';
  anchor constant text:='perform pg_advisory_xact_lock(p_reading_id);'||chr(10);
  ambiguous_return constant text:='returning updated_at into v_updated_at;';
  qualified_return constant text:='returning meter_readings.updated_at into v_updated_at;';
  row_pattern constant text:='[[:space:]]*select r[.][*] into v_reading[[:space:]]+from public[.]meter_readings r[[:space:]][^;]*for update';
BEGIN
  SELECT count(*) INTO cohort
  FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
  WHERE n.nspname='public' AND p.prokind IN ('f','p') AND p.prosrc ~* lock_pattern;
  IF cohort<>5 THEN RAISE EXCEPTION 'CB_A_RAW_READING_LOCK_COHORT_DRIFT: %',cohort; END IF;
  FOREACH sig IN ARRAY ARRAY[
    'public.powerhub_update_pending_reading(bigint,bigint,bigint,bigint,integer,numeric,timestamptz,text)',
    'public.powerhub_delete_pending_reading(bigint,bigint,bigint,bigint,integer)',
    'public.powerhub_approve_reading(bigint,bigint,bigint,bigint,integer)',
    'public.powerhub_issue_invoice_from_reading(bigint,bigint,bigint,bigint,bigint,text,timestamptz,numeric,uuid)',
    'public.powerhub_approve_and_issue_mobile_reading(bigint,bigint,bigint,bigint,integer,timestamptz,text,numeric)'
  ] LOOP
    routine:=to_regprocedure(sig);
    SELECT pg_get_functiondef(oid),to_jsonb(p)-'prosrc' INTO STRICT original,metadata_before
    FROM pg_catalog.pg_proc p WHERE oid=routine;
    -- The very next statement must still lock the target reading row before
    -- status/version checks. Scope clauses themselves are left unchanged.
    IF (length(original)-length(replace(original,anchor,'')))/length(anchor)<>1 OR
       substring(original FROM strpos(original,anchor)+length(anchor)) !~* ('^'||row_pattern) THEN
      RAISE EXCEPTION 'CB_A_READING_ROW_LOCK_ANCHOR_DRIFT: %',sig;
    END IF;
    lock_line:=split_part(left(original,strpos(original,anchor)-1),chr(10),-1);
    IF lock_line !~ '^[ ]+$' THEN RAISE EXCEPTION 'CB_A_READING_LOCK_LINE_DRIFT: %',sig; END IF;
    expected:=replace(original,chr(10)||lock_line||anchor,chr(10));
    IF sig LIKE 'public.powerhub_update_pending_reading(%' THEN
      -- The function's OUT parameter has the same name as the table column.
      -- The restored invocation exposed SQLSTATE 42702 on this return path.
      IF (length(expected)-length(replace(expected,ambiguous_return,'')))/length(ambiguous_return)<>1 THEN
        RAISE EXCEPTION 'CB_A_READING_RETURN_ANCHOR_DRIFT';
      END IF;
      expected:=replace(expected,ambiguous_return,qualified_return);
    END IF;
    IF expected ~* lock_pattern OR expected=original THEN
      RAISE EXCEPTION 'CB_A_RAW_READING_LOCK_NOT_REMOVED: %',sig;
    END IF;
    EXECUTE expected;
    SELECT to_jsonb(p)-'prosrc' INTO STRICT metadata_after FROM pg_catalog.pg_proc p WHERE oid=routine;
    IF metadata_after IS DISTINCT FROM metadata_before OR pg_get_functiondef(routine) IS DISTINCT FROM expected THEN
      RAISE EXCEPTION 'CB_A_READING_LOCK_METADATA_DRIFT: %',sig;
    END IF;
  END LOOP;
  RAISE NOTICE 'PR359_CBA_SCOPED_READING_ROW_LOCK_INSTALL_PASS; all five installed routines; retained row locking and ACLs';
END;
$reading_lane$;
-- Subscriber metadata and both reading entry points already lock the same
-- subscriber row. The legacy purge must join that protocol before looking up
-- dependents; preserve its exact eligibility predicate and privilege metadata.
DO $subscriber_lane$
DECLARE
  target record; routine oid; original text; expected text; lock_indent text;
  metadata_before jsonb; metadata_after jsonb; cohort integer;
  raw_pattern constant text:='pg_advisory_xact_lock[[:space:]]*[(][[:space:]]*p_subscriber_id[[:space:]]*[)]';
  anchor constant text:='perform pg_advisory_xact_lock(p_subscriber_id);'||chr(10);
  row_pattern constant text:='^[[:space:]]*select (subscriber[.])?[*] into (v_existing|v_subscriber)[[:space:]]+from public[.]subscribers[^;]*for update';
  purge_old constant text:='if not exists(select 1 from public.subscribers where id=p_subscriber_id and archived_at is not null and purge_started_at is not null and purge_after_at<=now()) then return false; end if;';
  purge_new constant text:=$purge$perform 1 from public.subscribers where id=p_subscriber_id
   and archived_at is not null and purge_started_at is not null and purge_after_at<=now()
   for no key update;
 if not found then return false; end if;$purge$;
BEGIN
  SELECT count(*) INTO cohort FROM pg_catalog.pg_proc p
    JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.prokind IN ('f','p') AND p.prosrc ~* raw_pattern;
  IF cohort<>4 THEN RAISE EXCEPTION 'CB_A_RAW_SUBSCRIBER_LOCK_COHORT_DRIFT: %',cohort; END IF;
  FOR target IN SELECT * FROM (VALUES
    ('public.powerhub_update_subscriber(bigint,bigint,bigint,bigint,text,text,text,text,text,timestamptz,uuid)',false),
    ('public.powerhub_create_reading(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,boolean)',false),
    ('public.powerhub_mobile_create_field_reading(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,text,double precision,double precision)',false),
    ('public.powerhub_finalize_expired_subscriber_purge(bigint)',true)
  ) v(signature,purge) LOOP
    routine:=to_regprocedure(target.signature);
    SELECT pg_get_functiondef(oid),to_jsonb(p)-'prosrc' INTO STRICT original,metadata_before
      FROM pg_catalog.pg_proc p WHERE oid=routine;
    IF (length(original)-length(replace(original,anchor,'')))/length(anchor)<>1 THEN
      RAISE EXCEPTION 'CB_A_SUBSCRIBER_LOCK_ANCHOR_DRIFT: %',target.signature;
    END IF;
    IF target.purge THEN
      IF (length(original)-length(replace(original,purge_old,'')))/length(purge_old)<>1
         OR strpos(original,purge_old)<=strpos(original,anchor) THEN
        RAISE EXCEPTION 'CB_A_SUBSCRIBER_PURGE_ANCHOR_DRIFT';
      END IF;
      expected:=replace(original,purge_old,purge_new);
    ELSE
      IF substring(original FROM strpos(original,anchor)+length(anchor)) !~* row_pattern THEN
        RAISE EXCEPTION 'CB_A_SUBSCRIBER_ROW_LOCK_ANCHOR_DRIFT: %',target.signature;
      END IF;
      expected:=original;
    END IF;
    lock_indent:=split_part(left(original,strpos(original,anchor)-1),chr(10),-1);
    IF lock_indent !~ '^[ ]+$' THEN RAISE EXCEPTION 'CB_A_SUBSCRIBER_LOCK_LINE_DRIFT'; END IF;
    expected:=replace(expected,chr(10)||lock_indent||anchor,chr(10));
    IF expected ~* raw_pattern OR expected=original THEN
      RAISE EXCEPTION 'CB_A_RAW_SUBSCRIBER_LOCK_NOT_REMOVED: %',target.signature;
    END IF;
    EXECUTE expected;
    SELECT to_jsonb(p)-'prosrc' INTO STRICT metadata_after FROM pg_catalog.pg_proc p WHERE oid=routine;
    IF metadata_after IS DISTINCT FROM metadata_before OR pg_get_functiondef(routine) IS DISTINCT FROM expected THEN
      RAISE EXCEPTION 'CB_A_SUBSCRIBER_LOCK_METADATA_DRIFT: %',target.signature;
    END IF;
  END LOOP;
  RAISE NOTICE 'PR359_CBA_SCOPED_SUBSCRIBER_ROW_LOCK_INSTALL_PASS; four installed routines; ACLs unchanged';
END;
$subscriber_lane$;
-- All selected routines must already take the same scoped account row
-- immediately after the legacy numeric key. Preserve business lock order,
-- operation locks, privileges, and existing balance/scope checks.
DO $account_lane$
DECLARE
  target record; original text; expected text; rest text; account_param text;
  metadata_before jsonb; metadata_after jsonb; total integer:=0; movement integer:=0;
  raw_pattern constant text:='perform[[:space:]]+pg_advisory_xact_lock[(](p_account_id|p_company_account_id|p_refund_company_account_id|v_payment[.]company_account_id)[)];';
  detect_pattern constant text:='pg_advisory_xact_lock[[:space:]]*[(][[:space:]]*(p_account_id|p_company_account_id|p_refund_company_account_id|v_payment[.]company_account_id)[[:space:]]*[)]';
  row_pattern constant text:='^[[:space:]]*(select ([a-z][a-z0-9_]*[.])?[*] into v_account|if not exists[(]select 1)[[:space:]]+from public[.]company_accounts([[:space:]]+(as[[:space:]]+)?[a-z][a-z0-9_]*)?[[:space:]]+where ';
BEGIN
  FOR target IN SELECT p.oid,p.proname
    FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.prokind IN ('f','p') AND p.prosrc ~* detect_pattern
    ORDER BY p.oid::regprocedure::text LOOP
    IF NOT (target.proname = ANY(ARRAY[
       'powerhub_add_account_movement','powerhub_add_account_movement_idempotent',
       'powerhub_update_company_account_phone','powerhub_update_company_account_opening_balance',
       'powerhub_update_company_account_sites','powerhub_inventory_record_supplier_payment',
       'powerhub_inventory_record_supplier_payment_batch','powerhub_inventory_return_to_supplier',
       'powerhub_inventory_reverse_supplier_payment','powerhub_inventory_reverse_supplier_payment_flexible',
       'powerhub_issue_employee_advance','powerhub_repay_employee_advance','powerhub_create_expense_with_account'
    ])) THEN
      RAISE EXCEPTION 'CB_A_UNREVIEWED_RAW_ACCOUNT_LOCK: %',target.oid::regprocedure;
    END IF;
    SELECT pg_get_functiondef(oid),to_jsonb(p)-'prosrc' INTO STRICT original,metadata_before
      FROM pg_catalog.pg_proc p WHERE oid=target.oid;
    IF (SELECT count(*) FROM regexp_matches(original,raw_pattern,'gi'))<>1 THEN
      RAISE EXCEPTION 'CB_A_ACCOUNT_LOCK_ANCHOR_DRIFT: %',target.oid::regprocedure;
    END IF;
    account_param:=(regexp_match(original,raw_pattern,'i'))[1];
    rest:=(regexp_split_to_array(original,raw_pattern,'i'))[2];
    rest:=split_part(rest,';',1);
    IF rest !~* row_pattern OR rest !~* ('([.]|[[:space:]])id[[:space:]]*=[[:space:]]*'||replace(account_param,'.','[.]')||'([[:space:]]|[)])')
       OR rest !~* '([.]|[[:space:]])tenant_id[[:space:]]*=[[:space:]]*p_tenant_id([[:space:]]|[)])'
       OR rest !~* 'for[[:space:]]+update([[:space:]]|[)]|$)' THEN
      RAISE EXCEPTION 'CB_A_ACCOUNT_ROW_SCOPE_DRIFT: %',target.oid::regprocedure;
    END IF;
    expected:=regexp_replace(original,raw_pattern,'','i');
    -- The OUT parameter account_id shadows an unqualified link column.
    -- Keep the whole scoped replacement under the same parent row lock.
    IF target.proname='powerhub_update_company_account_sites' THEN
      IF (SELECT count(*) FROM regexp_matches(expected,
         'delete from public.company_account_sites where tenant_id=p_tenant_id and account_id=p_account_id;', 'g'))<>1
      THEN RAISE EXCEPTION 'CB_A_ACCOUNT_SITE_REPLACE_SOURCE_DRIFT'; END IF;
      expected:=replace(expected,
        'delete from public.company_account_sites where tenant_id=p_tenant_id and account_id=p_account_id;',
        'delete from public.company_account_sites AS link where link.tenant_id=p_tenant_id and link.account_id=p_account_id;');
    END IF;
    IF expected ~* detect_pattern THEN
      RAISE EXCEPTION 'CB_A_RAW_ACCOUNT_LOCK_NOT_REMOVED: %',target.oid::regprocedure;
    END IF;
    EXECUTE expected;
    SELECT to_jsonb(p)-'prosrc' INTO STRICT metadata_after FROM pg_catalog.pg_proc p WHERE oid=target.oid;
    IF metadata_after IS DISTINCT FROM metadata_before OR pg_get_functiondef(target.oid) IS DISTINCT FROM expected THEN
      RAISE EXCEPTION 'CB_A_ACCOUNT_LOCK_METADATA_DRIFT: %',target.oid::regprocedure;
    END IF;
    total:=total+1;
    IF target.proname='powerhub_add_account_movement_idempotent' THEN movement:=movement+1; END IF;
    RAISE NOTICE 'PR359_CBA_ACCOUNT_ROW_LOCK_WRITER %',target.oid::regprocedure;
  END LOOP;
  IF total<2 OR movement<>1 THEN
    RAISE EXCEPTION 'CB_A_ACCOUNT_LOCK_COHORT_DRIFT: total %, idempotent movement %',total,movement;
  END IF;
  RAISE NOTICE 'PR359_CBA_SCOPED_ACCOUNT_ROW_LOCK_INSTALL_PASS; routines=%; operation locks and ACLs unchanged',total;
END;
$account_lane$;
-- Single-document payment holds cash then inserts a supplier FK child.
-- Batch holds the supplier before cash. Keep supplier mutation serialized
-- while allowing the FK's KEY SHARE to proceed alongside the batch.
DO $supplier_batch_fk_lane$
DECLARE
 target regprocedure := 'public.powerhub_inventory_record_supplier_payment_batch(bigint,bigint,bigint,bigint,bigint,numeric,date,text,text,text,jsonb)'::regprocedure;
 anchor constant text := 'where s.tenant_id=p_tenant_id and s.id=p_supplier_id for update;';
 replacement constant text := 'where s.tenant_id=p_tenant_id and s.id=p_supplier_id for no key update;';
 account_anchor constant text := 'where ca.tenant_id=p_tenant_id and ca.id=p_company_account_id for update;';
 original text; expected text; before_meta jsonb; after_meta jsonb;
BEGIN
 SELECT pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc' INTO STRICT original,before_meta
 FROM pg_catalog.pg_proc p WHERE p.oid=target;
 IF (length(original)-length(replace(original,anchor,'')))<>length(anchor)
  OR (length(original)-length(replace(original,account_anchor,'')))<>length(account_anchor)
  OR strpos(original,anchor)>=strpos(original,account_anchor)
  OR strpos(original,'if not v_supplier.is_active')=0
 THEN RAISE EXCEPTION 'CB_A_SUPPLIER_BATCH_FK_LOCK_ANCHOR_DRIFT'; END IF;
 expected:=replace(original,anchor,replacement);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_meta FROM pg_catalog.pg_proc p WHERE p.oid=target;
 IF after_meta IS DISTINCT FROM before_meta OR pg_get_functiondef(target) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_SUPPLIER_BATCH_FK_LOCK_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_SUPPLIER_BATCH_FK_COMPATIBLE_LOCK_INSTALL_PASS; same supplier scoping and ACLs';
END;
$supplier_batch_fk_lane$;
-- Keep the existing operation/account/purchase/stock order, but acquire this
-- new movement's D4 month before INSERT takes the settlement-site mutex.
-- A returned purchase's business return_date still governs its settlement
-- guard. The stock movement uses returned_at (transaction timestamp) instead.
DO $supplier_calendar_lane$
DECLARE
 target regprocedure := 'public.powerhub_inventory_return_to_supplier(bigint,bigint,bigint,bigint,date,text,text,text,jsonb,numeric,bigint)'::regprocedure;
 d4 regprocedure := 'public.powerhub_financial_accrual_guard_d4_sources()'::regprocedure;
 original text; expected text; before_meta jsonb; after_meta jsonb;
 insert_anchor constant text := E'  insert into public.supplier_purchase_returns(\n';
 stored_anchor constant text := E'  ) returning * into v_return;\n\n  for v_line in';
BEGIN
 SELECT pg_get_functiondef(oid),to_jsonb(p)-'prosrc' INTO STRICT original,before_meta FROM pg_proc p WHERE p.oid=target;
 IF (length(original)-length(replace(original,insert_anchor,'')))/length(insert_anchor)<>1
    OR (length(original)-length(replace(original,stored_anchor,'')))/length(stored_anchor)<>1
    OR strpos(original,'return;')=0 OR strpos(original,':inventory-stock:')=0
    OR strpos(original,'return;')>=strpos(original,':inventory-stock:')
    OR strpos(original,':inventory-stock:')>=strpos(original,insert_anchor)
    OR strpos(original,'v_return.returned_at,p_user_id')<=strpos(original,stored_anchor)
    OR (SELECT pg_get_expr(d.adbin,d.adrelid) FROM pg_attrdef d JOIN pg_attribute a
          ON a.attrelid=d.adrelid AND a.attnum=d.adnum
        WHERE d.adrelid='public.supplier_purchase_returns'::regclass AND a.attname='returned_at')
       IS DISTINCT FROM 'now()'
    OR strpos(pg_get_functiondef(d4),$expr$to_char(((v_row->>'occurred_at')::timestamptz AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM')$expr$)=0
    OR strpos(pg_get_functiondef(d4),$expr$'powerhub:accrual-period:'||v_scope.tenant||':'||v_scope.site||':'||v_scope.period$expr$)=0
 THEN RAISE EXCEPTION 'CB_A_SUPPLIER_CALENDAR_SOURCE_DRIFT'; END IF;
 expected:=replace(original,insert_anchor,$prelock$
  perform pg_advisory_xact_lock(hashtextextended(
    'powerhub:accrual-period:'||p_tenant_id||':'||p_site_id||':'||
    to_char((now() AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM'),0));
$prelock$||insert_anchor);
 expected:=replace(expected,stored_anchor,$stored$  ) returning * into v_return;
  if v_return.returned_at is distinct from now() then
    raise exception 'CB_A_SUPPLIER_CALENDAR_TIMESTAMP_DRIFT';
  end if;

  for v_line in$stored$);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_meta FROM pg_proc p WHERE p.oid=target;
 IF after_meta IS DISTINCT FROM before_meta OR pg_get_functiondef(target) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_SUPPLIER_CALENDAR_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_SUPPLIER_STOCK_CALENDAR_SETTLEMENT_CANDIDATE_INSTALLED; replay path unchanged, global approval false';
END
$supplier_calendar_lane$;
-- The per-site draft key does not serialize two sites using tenant-wide
-- employees. Order that shared employee-key prefix independent of UI input.
DO $payroll_draft_employee_lane$
DECLARE
 target regprocedure := 'public.powerhub_create_payroll_draft(bigint,bigint,bigint,text,jsonb)'::regprocedure;
 original text; expected text; before_meta jsonb; after_meta jsonb;
 anchor constant text := 'for v_item in select * from jsonb_to_recordset(p_items) as x(employee_id bigint,extra_amount numeric,advance_deduction numeric,other_deduction numeric,notes text)';
 employee_key constant text := $key$pg_advisory_xact_lock(hashtextextended(p_tenant_id::text||':employee-payroll:'||v_item.employee_id::text,0))$key$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'CB_A_PAYROLL_DRAFT_ORDER_DISPOSABLE_ONLY'; END IF;
 SELECT pg_get_functiondef(oid),to_jsonb(p)-'prosrc' INTO STRICT original,before_meta FROM pg_proc p WHERE p.oid=target;
 IF (length(original)-length(replace(original,anchor||chr(10),'')))/length(anchor||chr(10))<>1
    OR strpos(original,'DUPLICATE_PAYROLL_EMPLOYEE') NOT BETWEEN 1 AND strpos(original,anchor)-1
    OR strpos(original,employee_key)<=strpos(original,anchor)
    OR strpos(original,'insert into public.payroll_runs')<=strpos(original,employee_key)
 THEN RAISE EXCEPTION 'CB_A_PAYROLL_DRAFT_ORDER_SOURCE_DRIFT'; END IF;
 expected:=replace(original,anchor||chr(10),anchor||' order by x.employee_id'||chr(10));
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_meta FROM pg_proc p WHERE p.oid=target;
 IF after_meta IS DISTINCT FROM before_meta OR pg_get_functiondef(target) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_PAYROLL_DRAFT_ORDER_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_PAYROLL_DRAFT_CANONICAL_EMPLOYEE_PREFIX_INSTALLED global_order_approved=false';
END
$payroll_draft_employee_lane$;
-- Keep the payroll run first. Acquire scoped allocations and advances in
-- stable adjustment order before the cash account, then both calendar months.
DO $payroll_calendar_lane$
DECLARE
 target regprocedure := 'public.powerhub_pay_payroll(bigint,bigint,bigint,bigint,bigint)'::regprocedure;
 original text; expected text; before_meta jsonb; after_meta jsonb;
 staging_digest constant text := '8cd186ccc77f2657f419d25470dc3fd33668f69ecef929c33fbd0333aaeb0587';
 restored_digest constant text := '809a9e972cc240e9f17bfb2503b26c5e2878891421745c490fe9e95908acd8b8';
 insert_anchor constant text := '  insert into public.expenses(';
 account_anchor constant text := '  select * into v_account from public.company_accounts';
 allocation_lock constant text := 'for update of a,e';
 prelock constant text := $allocations$
  perform a.id
    from public.payroll_adjustment_allocations a
    join public.employee_adjustments e on e.id=a.adjustment_id
    where a.payroll_run_id=p_payroll_run_id and e.tenant_id=p_tenant_id and e.site_id=p_site_id
    order by e.id,a.id for update of a,e;
$allocations$;

BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
    OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_PAYROLL_PIN_NOT_DISPOSABLE'; END IF;
 IF (SELECT count(*) FROM pg_proc WHERE pronamespace='public'::regnamespace
      AND proname='powerhub_pay_payroll' AND prokind='f')<>1
 THEN RAISE EXCEPTION 'CB_A_PAYROLL_PAYOUT_OVERLOAD_DRIFT'; END IF;
 SELECT pg_get_functiondef(oid),to_jsonb(p)-'prosrc' INTO STRICT original,before_meta FROM pg_proc p WHERE oid=target;
 IF pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(original,'UTF8')),'hex') IS DISTINCT FROM staging_digest
 THEN RAISE EXCEPTION 'CB_A_PAYROLL_PAYOUT_LEGACY_DIGEST_DRIFT'; END IF;
 IF (length(original)-length(replace(original,insert_anchor,'')))/length(insert_anchor)<>1
    OR (length(original)-length(replace(original,'v_expected_recovery numeric(14,2);','')))/length('v_expected_recovery numeric(14,2);')<>1
    OR strpos(original,$state$v_run.status <> 'approved'$state$)=0
    OR (length(original)-length(replace(original,account_anchor,'')))/length(account_anchor)<>1
    OR (length(original)-length(replace(original,allocation_lock,'')))/length(allocation_lock)<>1
    OR strpos(original,allocation_lock)<=strpos(original,insert_anchor)
    OR strpos(original,'where a.payroll_run_id=p_payroll_run_id and e.tenant_id=p_tenant_id and e.site_id=p_site_id for update of a,e')=0
    OR strpos(original,$state$v_run.status <> 'approved'$state$)>=strpos(original,'select * into v_account from public.company_accounts')
    OR strpos(original,'select * into v_account from public.company_accounts')>=strpos(original,insert_anchor)
    OR strpos(original,'update public.payroll_runs set status=')<=strpos(original,insert_anchor)
    OR (SELECT pg_get_expr(d.adbin,d.adrelid) FROM pg_attrdef d JOIN pg_attribute a
        ON a.attrelid=d.adrelid AND a.attnum=d.adnum
        WHERE d.adrelid='public.expenses'::regclass AND a.attname='occurred_at') IS DISTINCT FROM 'now()'
    OR strpos(pg_get_functiondef('public.powerhub_financial_accrual_guard_source_write()'::regprocedure),
      $expr$to_char((v_event::timestamptz AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM')$expr$)=0
    OR strpos(pg_get_functiondef('public.powerhub_financial_accrual_guard_d4_sources()'::regprocedure),
      $expr$v_period:=v_row->>'period';$expr$)=0
 THEN RAISE EXCEPTION 'CB_A_PAYROLL_CALENDAR_SOURCE_DRIFT'; END IF;
 expected:=replace(original,insert_anchor,$prelock$
  for v_candidate_month in
    select distinct months.month_key from (values (v_run.period),
      (to_char((now() AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM'))) months(month_key)
    order by months.month_key
  loop
    perform pg_advisory_xact_lock(hashtextextended(
      'powerhub:accrual-period:'||p_tenant_id||':'||p_site_id||':'||v_candidate_month,0));
  end loop;
$prelock$||insert_anchor);
 expected:=replace(expected,'v_expected_recovery numeric(14,2);','v_expected_recovery numeric(14,2); v_candidate_month text;');
 -- The existing recovery loop keeps its row/status checks and reuses these
 -- same locks. A writer without allocations takes no extra row locks.
 expected:=replace(expected,account_anchor,prelock||account_anchor);

 IF pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(expected,'UTF8')),'hex') IS DISTINCT FROM restored_digest
 THEN RAISE EXCEPTION 'CB_A_PAYROLL_PAYOUT_CANDIDATE_DIGEST_DRIFT'; END IF;
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_meta FROM pg_proc p WHERE oid=target;
 IF after_meta IS DISTINCT FROM before_meta OR pg_get_functiondef(target) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_PAYROLL_CALENDAR_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_PAYROLL_CALENDAR_SETTLEMENT_CANDIDATE_INSTALLED; row peers unchanged, global approval false';
END
$payroll_calendar_lane$;
-- Pair writers need a physical row order, not only ordered bigint keys.
-- Fetch the two records as before after taking tenant-scoped low/high locks.
DO $transfer_lane$
DECLARE
  sig text; routine oid; original text; expected text; metadata_before jsonb; metadata_after jsonb;
  cohort integer;
  raw_pattern constant text:='pg_advisory_xact_lock[[:space:]]*[(][[:space:]]*(least|greatest)[(]p_from_account_id,[[:space:]]*p_to_account_id[)][[:space:]]*[)]';
  anchor constant text:='perform[[:space:]]+pg_advisory_xact_lock[(]least[(]p_from_account_id,[[:space:]]*p_to_account_id[)][)];[[:space:]]+perform[[:space:]]+pg_advisory_xact_lock[(]greatest[(]p_from_account_id,[[:space:]]*p_to_account_id[)][)];';
  replacement constant text:=$new$PERFORM 1 FROM public.company_accounts a
   WHERE a.tenant_id=p_tenant_id AND a.id IN (p_from_account_id,p_to_account_id)
   ORDER BY a.id FOR UPDATE;$new$;
  inter_site_period_anchor constant text:=$period$v_period:=to_char(clock_timestamp() AT TIME ZONE 'Asia/Gaza','YYYY-MM');$period$;
  inter_site_calendar_locks constant text:=$calendar_locks$PERFORM pg_advisory_xact_lock(hashtextextended(
   'powerhub:accrual-period:'||p_tenant_id||':'||least(p_from_site_id,p_to_site_id)||':'||v_period,0));
 PERFORM pg_advisory_xact_lock(hashtextextended(
   'powerhub:accrual-period:'||p_tenant_id||':'||greatest(p_from_site_id,p_to_site_id)||':'||v_period,0));
 $calendar_locks$;
  inter_site_transaction_period constant text:=$tx_month$v_period:=to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM');
 $tx_month$;
  inter_site_period_still_current constant text:=$period_check$IF v_period IS DISTINCT FROM to_char(clock_timestamp() AT TIME ZONE 'Asia/Gaza','YYYY-MM') THEN
   RAISE EXCEPTION 'B310_TRANSFER_PERIOD_CHANGED_WHILE_WAITING' USING ERRCODE='40001';
 END IF;
 $period_check$;
  inter_site_settlement_locks constant text:=$site_locks$PERFORM pg_advisory_xact_lock(hashtextextended(
   'powerhub-financial-settlement-site:'||p_tenant_id::text||':'||least(p_from_site_id,p_to_site_id)::text,0));
 PERFORM pg_advisory_xact_lock(hashtextextended(
   'powerhub-financial-settlement-site:'||p_tenant_id::text||':'||greatest(p_from_site_id,p_to_site_id)::text,0));
 $site_locks$;
  row_pair constant text:='^[[:space:]]*select [*] into (v_source|v_from)[[:space:]]+from public[.]company_accounts[[:space:]]+where (id=p_from_account_id and tenant_id=p_tenant_id|tenant_id=p_tenant_id and id=p_from_account_id)[[:space:]]+for update;[[:space:]]+select [*] into (v_destination|v_to)[[:space:]]+from public[.]company_accounts[[:space:]]+where (id=p_to_account_id and tenant_id=p_tenant_id|tenant_id=p_tenant_id and id=p_to_account_id)[[:space:]]+for update;';
BEGIN
  SELECT count(*) INTO cohort FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.prokind IN ('f','p') AND p.prosrc ~* raw_pattern;
  IF cohort<>3 THEN RAISE EXCEPTION 'CB_A_TRANSFER_RAW_LOCK_COHORT_DRIFT: %',cohort; END IF;
  FOREACH sig IN ARRAY ARRAY[
    'public.powerhub_transfer_company_accounts(bigint,bigint,bigint,bigint,bigint,numeric,text)',
    'public.powerhub_transfer_company_accounts_idempotent(bigint,bigint,bigint,bigint,bigint,numeric,text,uuid)',
    'public.powerhub_transfer_company_accounts_inter_site_idempotent(bigint,bigint,bigint,bigint,bigint,bigint,numeric,text,uuid)'
  ] LOOP
    routine:=to_regprocedure(sig);
    SELECT pg_get_functiondef(p.oid),to_jsonb(p)-'prosrc' INTO STRICT original,metadata_before
      FROM pg_catalog.pg_proc p WHERE p.oid=routine;
    IF (SELECT count(*) FROM regexp_matches(original,anchor,'gi'))<>1
       OR (regexp_split_to_array(original,anchor,'i'))[2] !~* row_pair THEN
      RAISE EXCEPTION 'CB_A_TRANSFER_ROW_LOCK_ANCHOR_DRIFT: %',sig;
    END IF;
    expected:=regexp_replace(original,anchor,replacement,'i');
    IF sig LIKE 'public.powerhub_transfer_company_accounts_inter_site_idempotent(%' THEN
      -- Each transaction-row trigger takes the same site key. Prelock the
      -- full batch in the trigger's numeric scope order.
      IF (length(expected)-length(replace(expected,inter_site_period_anchor,'')))/length(inter_site_period_anchor)<>1
         OR strpos(expected,inter_site_period_anchor)<=strpos(expected,replacement)
         OR strpos(expected,inter_site_period_anchor)>=strpos(expected,'INSERT INTO public.account_transactions')
         OR strpos(expected,'powerhub:accrual-period:')<>0
         OR (SELECT pg_get_expr(d.adbin,d.adrelid) FROM pg_attrdef d JOIN pg_attribute a
             ON a.attrelid=d.adrelid AND a.attnum=d.adnum
             WHERE d.adrelid='public.account_transactions'::regclass AND a.attname='occurred_at')
            IS DISTINCT FROM 'now()'
         OR strpos(expected,'powerhub-financial-settlement-site:')<>0 THEN
        RAISE EXCEPTION 'CB_A_INTER_SITE_SETTLEMENT_PRELOCK_SOURCE_DRIFT';
      END IF;
      expected:=replace(expected,inter_site_period_anchor,inter_site_transaction_period||
        inter_site_calendar_locks||inter_site_settlement_locks||inter_site_period_still_current);
    END IF;
    IF expected ~* raw_pattern THEN RAISE EXCEPTION 'CB_A_TRANSFER_RAW_LOCK_NOT_REMOVED: %',sig; END IF;
    EXECUTE expected;
    SELECT to_jsonb(p)-'prosrc' INTO STRICT metadata_after FROM pg_catalog.pg_proc p WHERE p.oid=routine;
    IF metadata_after IS DISTINCT FROM metadata_before OR pg_get_functiondef(routine) IS DISTINCT FROM expected THEN
      RAISE EXCEPTION 'CB_A_TRANSFER_ROW_LOCK_METADATA_DRIFT: %',sig;
    END IF;
  END LOOP;
  RAISE NOTICE 'PR359_CBA_ACCOUNT_TRANSFER_ROW_ORDER_INSTALL_PASS; three writers; ascending scoped rows; operation locks and ACLs unchanged';
END;
$transfer_lane$;
-- GL transfer readers keep both share locks, but take them in the same
-- numeric account order as the candidate transfer writers.
DO $gl_transfer_account_lane$
DECLARE
 lane record; target regprocedure; original text; expected text;
 before_meta jsonb; after_meta jsonb; extra text;
BEGIN
 FOR lane IN SELECT * FROM (VALUES
  ('public.powerhub_financial_gl_source_plan(bigint,bigint,text,bigint)',
   $pair$  SELECT * INTO ca FROM public.company_accounts ac
  WHERE ac.tenant_id=p_tenant_id AND ac.id=a.account_id FOR SHARE;
  SELECT * INTO destination_account FROM public.company_accounts ac
  WHERE ac.tenant_id=p_tenant_id AND ac.id=incoming.account_id FOR SHARE;$pair$,
   'a.account_id,incoming.account_id'),
  ('public.powerhub_financial_gl_post_inter_site_source(bigint,bigint,bigint,bigint)',
   $pair$ SELECT * INTO v_from FROM public.company_accounts a
 WHERE a.tenant_id=p_tenant_id AND a.id=v_src.account_id FOR SHARE;
 SELECT * INTO v_to FROM public.company_accounts a
 WHERE a.tenant_id=p_tenant_id AND a.id=v_dst.account_id FOR SHARE;$pair$,
   'v_src.account_id,v_dst.account_id')
 ) AS p(signature,pair,ids) LOOP
  target:=to_regprocedure(lane.signature);
  SELECT pg_get_functiondef(oid),to_jsonb(p)-'prosrc' INTO STRICT original,before_meta
  FROM pg_proc p WHERE oid=target;
  IF (length(original)-length(replace(original,lane.pair,'')))/length(lane.pair)<>1
  THEN RAISE EXCEPTION 'CB_A_GL_TRANSFER_ACCOUNT_PAIR_DRIFT: %',lane.signature; END IF;
  extra:=format($sorted$ PERFORM 1 FROM public.company_accounts sorted_account
 WHERE sorted_account.tenant_id=p_tenant_id AND sorted_account.id IN (%s)
 ORDER BY sorted_account.id FOR SHARE;
$sorted$,lane.ids);
  expected:=replace(original,lane.pair,extra||lane.pair);
  EXECUTE expected;
  SELECT to_jsonb(p)-'prosrc' INTO STRICT after_meta FROM pg_proc p WHERE oid=target;
  IF after_meta IS DISTINCT FROM before_meta OR pg_get_functiondef(target) IS DISTINCT FROM expected
  THEN RAISE EXCEPTION 'CB_A_GL_TRANSFER_ACCOUNT_METADATA_DRIFT: %',lane.signature; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_GL_TRANSFER_SHARE_ORDER_CANDIDATE_INSTALLED; both readers; no global acceptance';
END
$gl_transfer_account_lane$;
-- Serialize inter-site posting against both exact accrual close keys.
-- The check for locked reviews must run after waiting on both months.
DO $gl_inter_site_period_lane$
DECLARE
 target regprocedure := 'public.powerhub_financial_gl_post_inter_site_source(bigint,bigint,bigint,bigint)'::regprocedure;
 original text; expected text; before_meta jsonb; after_meta jsonb;
 anchor constant text := $anchor$ v_period:=to_char(v_src.occurred_at AT TIME ZONE 'Asia/Gaza','YYYY-MM');
 IF EXISTS(SELECT 1 FROM public.financial_accrual_period_reviews r$anchor$;
 replacement constant text := $rank$ v_period:=to_char(v_src.occurred_at AT TIME ZONE 'Asia/Gaza','YYYY-MM');
 PERFORM pg_advisory_xact_lock(hashtextextended(
   'powerhub:accrual-period:'||p_tenant_id||':'||least(v_from_site,v_to_site)||':'||v_period,0));
 PERFORM pg_advisory_xact_lock(hashtextextended(
   'powerhub:accrual-period:'||p_tenant_id||':'||greatest(v_from_site,v_to_site)||':'||v_period,0));
 IF EXISTS(SELECT 1 FROM public.financial_accrual_period_reviews r$rank$;
BEGIN
 SELECT pg_get_functiondef(oid),to_jsonb(p)-'prosrc' INTO STRICT original,before_meta FROM pg_proc p WHERE oid=target;
 IF (length(original)-length(replace(original,anchor,'')))/length(anchor)<>1
    OR strpos(original,anchor)>=strpos(original,'''powerhub:gl-site:''')
 THEN RAISE EXCEPTION 'CB_A_GL_INTER_SITE_PERIOD_ORDER_SOURCE_DRIFT'; END IF;
 expected:=replace(original,anchor,replacement);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_meta FROM pg_proc p WHERE oid=target;
 IF after_meta IS DISTINCT FROM before_meta OR pg_get_functiondef(target) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_GL_INTER_SITE_PERIOD_ORDER_METADATA_DRIFT'; END IF;
END
$gl_inter_site_period_lane$;
-- Disposable candidate: preserve the payment -> account ordering used by
-- supplier reversals; acquire the posting month and GL site only afterward.
-- The same correction key still serializes request/approve/replay.
DO $supplier_correction_approval_lane$
DECLARE
 target regprocedure := 'public.powerhub_financial_supplier_payment_correction_approve_post(bigint,bigint,bigint,bigint)'::regprocedure;
 original text; expected text; before_meta jsonb; after_meta jsonb;
 month_and_gl constant text := $pair$ PERFORM pg_advisory_xact_lock(hashtextextended(
   'powerhub:accrual-period:'||p_tenant_id||':'||p_site_id||':'||v_current_period,0));
 PERFORM pg_advisory_xact_lock(hashtextextended(
   'powerhub:gl-site:'||p_tenant_id||':'||p_site_id,0));
$pair$;
 source_and_account constant text := $rows$ SELECT * INTO p FROM public.supplier_payments
 WHERE id=c.payment_id AND tenant_id=p_tenant_id AND site_id=p_site_id FOR UPDATE;
 IF p.status<>'posted' THEN RAISE EXCEPTION 'B416_PAYMENT_NOT_POSTED' USING ERRCODE='22023';END IF;
 SELECT * INTO ca FROM public.company_accounts
 WHERE id=p.company_account_id AND tenant_id=p_tenant_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'B416_COMPANY_ACCOUNT_NOT_FOUND' USING ERRCODE='22023';END IF;
$rows$;
 readiness_anchor constant text := $ready$ v_info:=public.powerhub_financial_supplier_payment_correction_readiness($ready$;
 replay_anchor constant text := $posted$ IF c.status='posted' THEN
$posted$;
 replay_lock_prefix constant text := $replay$
   IF c.approved_by_user_id IS DISTINCT FROM p_approver_id THEN
     RAISE EXCEPTION 'B416_CORRECTION_POST_REPLAY_CONFLICT' USING ERRCODE='23505';
   END IF;
   -- The nested GL proof takes shared row locks. Do not hold the
   -- calendar/GL site while waiting for the payment or account.
   BEGIN
     SELECT x.* INTO p FROM public.supplier_payments x
     WHERE x.id=c.payment_id AND x.tenant_id=p_tenant_id AND x.site_id=p_site_id
     FOR SHARE NOWAIT;
     IF FOUND THEN
       PERFORM 1 FROM public.company_accounts a
       WHERE a.id=p.company_account_id AND a.tenant_id=p_tenant_id
       FOR SHARE NOWAIT;
     END IF;
   EXCEPTION WHEN lock_not_available THEN
     RAISE EXCEPTION 'B416_POSTED_REPLAY_SOURCE_BUSY' USING ERRCODE='40001';
   END;
$replay$;
BEGIN
 SELECT pg_get_functiondef(oid),to_jsonb(p)-'prosrc' INTO STRICT original,before_meta
 FROM pg_proc p WHERE p.oid=target;
 IF (length(original)-length(replace(original,month_and_gl,'')))/length(month_and_gl)<>1
 OR (length(original)-length(replace(original,source_and_account,'')))/length(source_and_account)<>1
 OR (length(original)-length(replace(original,readiness_anchor,'')))/length(readiness_anchor)<>1
 OR (length(original)-length(replace(original,replay_anchor,'')))/length(replay_anchor)<>1
 OR strpos(original,'B416_MAKER_CANNOT_APPROVE_OWN_CORRECTION')>=strpos(original,replay_anchor)
 OR strpos(original,'B416_CORRECTION_STATE_INVALID')>=strpos(original,readiness_anchor)
 OR strpos(original,'B416_CORRECTION_PERIOD_CHANGED_WHILE_WAITING')<=strpos(original,source_and_account)
 THEN RAISE EXCEPTION 'CB_A_SUPPLIER_CORRECTION_LOCK_SOURCE_DRIFT'; END IF;
 expected:=replace(replace(original,month_and_gl,''),source_and_account,'');
 -- Retain the existing posted proof and serialization. Start with
 -- shared source/account locks so contention errors are retryable.
 expected:=replace(expected,replay_anchor,replay_anchor||replay_lock_prefix||month_and_gl);
 expected:=replace(expected,readiness_anchor,source_and_account||month_and_gl||readiness_anchor);
 expected:=replace(expected,'-- Consistent advisory lock hierarchy with GL posting: period, site, then payment.',
 '-- Resolve scope before serializing the correction; acquire GL locks after the source/account rows.');
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_meta FROM pg_proc p WHERE p.oid=target;
 IF after_meta IS DISTINCT FROM before_meta OR pg_get_functiondef(target) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_SUPPLIER_CORRECTION_LOCK_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_SUPPLIER_CORRECTION_ACCOUNT_BEFORE_PERIOD_CANDIDATE_INSTALLED; exact eligibility and guards retained; global approval false';
END
$supplier_correction_approval_lane$;
-- Validate and lock all receipt lines before taking distinct warehouse/item
-- keys. Supplier returns use the same item order. No receipt/Delta write may
-- run while the transaction still needs to acquire a stock key.
DO $purchase_receipt_stock_lane$
DECLARE
 target regprocedure := 'public.powerhub_inventory_receive_purchase(bigint,bigint,bigint,bigint,date,text,text,jsonb)'::regprocedure;
 original text; expected text; before_meta jsonb; after_meta jsonb;
 var_anchor constant text := '  v_stock_movement_id bigint;';
 header_anchor constant text := '  insert into public.supplier_purchase_receipts(';
 validation constant text := $lines$  for v_line in
    select l.purchase_line_id,l.quantity
    from jsonb_to_recordset(p_lines) as l(purchase_line_id bigint, quantity numeric)
    order by l.purchase_line_id
  loop
    select l.* into v_purchase_line
    from public.supplier_purchase_lines as l
    where l.tenant_id=p_tenant_id and l.purchase_id=v_purchase.id and l.id=v_line.purchase_line_id
    for update;
    if not found then raise exception 'PURCHASE_LINE_NOT_FOUND' using errcode='P0001'; end if;
    if v_line.quantity > v_purchase_line.quantity-v_purchase_line.received_quantity then
      raise exception 'OVER_RECEIPT' using errcode='P0001';
    end if;

$lines$;
 old_lock constant text := $lock$    perform pg_advisory_xact_lock(hashtextextended(
      p_tenant_id::text||':inventory-stock:'||v_purchase.warehouse_id::text||':'||v_purchase_line.item_id::text,0
    ));

$lock$;
 prelock constant text := $plan$    if round(v_line.quantity*v_purchase_line.units_to_base_factor,3)<=0 then
      raise exception 'INVALID_RECEIPT_LINES' using errcode='P0001';
    end if;
    v_candidate_receipt_items:=array_append(v_candidate_receipt_items,v_purchase_line.item_id);
  end loop;

  for v_candidate_receipt_item in
    select distinct ids.item_id from unnest(v_candidate_receipt_items) as ids(item_id)
    order by ids.item_id
  loop
    perform pg_advisory_xact_lock(hashtextextended(
      p_tenant_id::text||':inventory-stock:'||v_purchase.warehouse_id::text||':'||v_candidate_receipt_item::text,0
    ));
  end loop;

$plan$;
 needle text;
BEGIN
 SELECT pg_get_functiondef(oid),to_jsonb(p)-'prosrc' INTO STRICT original,before_meta FROM pg_proc p WHERE oid=target;
 FOREACH needle IN ARRAY ARRAY[var_anchor,header_anchor,validation,old_lock] LOOP
  IF (length(original)-length(replace(original,needle,'')))/length(needle)<>1
  THEN RAISE EXCEPTION 'CB_A_RECEIPT_STOCK_SOURCE_DRIFT'; END IF;
 END LOOP;
 IF strpos(original,'return;')=0 OR strpos(original,'return;')>=strpos(original,header_anchor)
    OR strpos(original,header_anchor)>=strpos(original,validation)
    OR strpos(original,validation)>=strpos(original,old_lock)
    OR strpos(original,$status$v_purchase.status not in ('confirmed','partially_received')$status$)=0
    OR strpos(original,'DUPLICATE_PURCHASE_LINE')=0
 THEN RAISE EXCEPTION 'CB_A_RECEIPT_STOCK_ORDER_DRIFT'; END IF;
 expected:=replace(original,var_anchor,var_anchor||E'\n  v_candidate_receipt_items bigint[]:=ARRAY[]::bigint[];\n  v_candidate_receipt_item bigint;');
 expected:=replace(expected,old_lock,'');
 expected:=replace(expected,header_anchor,validation||prelock||header_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_meta FROM pg_proc p WHERE oid=target;
 IF after_meta IS DISTINCT FROM before_meta OR pg_get_functiondef(target) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_RECEIPT_STOCK_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_RECEIPT_STOCK_BEFORE_DELTA_CANDIDATE_INSTALLED; validation and replay retained; global approval false';
END
$purchase_receipt_stock_lane$;
COMMIT;
