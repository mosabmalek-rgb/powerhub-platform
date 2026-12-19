-- Disposable candidate only. Standard and discounted receipts must take the
-- same row locks in the same order, before either changes the invoice.
-- The collector session row orders receipt vs. close in both directions.
-- The scoped invoice row is the common payment lock. Do not also lock the
-- raw invoice ID: that key overlaps the legacy bigint account/subscriber keys.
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
  raw_pattern constant text:='perform[[:space:]]+pg_advisory_xact_lock[(](p_account_id|p_company_account_id|p_refund_company_account_id)[)];';
  detect_pattern constant text:='pg_advisory_xact_lock[[:space:]]*[(][[:space:]]*(p_account_id|p_company_account_id|p_refund_company_account_id)[[:space:]]*[)]';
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
    IF rest !~* row_pattern OR rest !~* ('([.]|[[:space:]])id[[:space:]]*=[[:space:]]*'||account_param||'([[:space:]]|[)])')
       OR rest !~* '([.]|[[:space:]])tenant_id[[:space:]]*=[[:space:]]*p_tenant_id([[:space:]]|[)])'
       OR rest !~* 'for[[:space:]]+update([[:space:]]|[)]|$)' THEN
      RAISE EXCEPTION 'CB_A_ACCOUNT_ROW_SCOPE_DRIFT: %',target.oid::regprocedure;
    END IF;
    expected:=regexp_replace(original,raw_pattern,'','i');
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
  inter_site_accrual_locks constant text:=$accrual$v_period:=to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM');
 PERFORM pg_advisory_xact_lock(hashtextextended(
   'powerhub:accrual-period:'||p_tenant_id::text||':'||least(p_from_site_id,p_to_site_id)::text||':'||v_period,0));
 PERFORM pg_advisory_xact_lock(hashtextextended(
   'powerhub:accrual-period:'||p_tenant_id::text||':'||greatest(p_from_site_id,p_to_site_id)::text||':'||v_period,0));
 $accrual$;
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
         OR strpos(expected,'powerhub-financial-settlement-site:')<>0
         OR strpos(expected,'powerhub:accrual-period:')<>0 THEN
        RAISE EXCEPTION 'CB_A_INTER_SITE_SETTLEMENT_PRELOCK_SOURCE_DRIFT';
      END IF;
      -- Take calendar locks before touching account rows; the same
      -- transaction date applies to both ledger rows and period checks.
      expected:=replace(expected,replacement,inter_site_accrual_locks||replacement);
      expected:=replace(expected,inter_site_period_anchor,inter_site_settlement_locks);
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
COMMIT;
