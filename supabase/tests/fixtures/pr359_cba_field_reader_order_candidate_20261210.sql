-- A3: deterministic settings-row acquisition for field-reader reconciliation.
-- Local candidate only; preserve signature, function metadata and behavior.
BEGIN;
DO $ordered$
DECLARE
 fn oid; sig text; checked integer:=0;
 original text; expected text; before_metadata jsonb; after_metadata jsonb;
 old_anchor text:=E'     for update\n  loop';
 new_anchor text:=E'     order by settings.tenant_id, settings.site_id\n     for update\n  loop';
BEGIN
 IF current_database() NOT IN ('pr359_runtime_integration_test','field_reading_distribution_test')
 OR current_user<>'postgres' THEN RAISE EXCEPTION 'disposable ordered reconciliation only'; END IF;
 -- Both signatures are reachable: the explicit-time expiry path and the
 -- legacy membership/profile/user trigger path. Never leave one unordered.
 FOREACH sig IN ARRAY ARRAY['public.powerhub_reconcile_field_reader_selection_at(bigint,bigint,bigint,timestamp with time zone)','public.powerhub_reconcile_field_reader_selection(bigint,bigint,bigint)'] LOOP
 fn:=to_regprocedure(sig);
 IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_FIELD_ORDER_MISSING_ROUTINE: %',sig; END IF;
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 OR position('from public.field_reading_distribution_settings settings' IN original)=0
 OR position(new_anchor IN original)>0 THEN RAISE EXCEPTION 'CB_A_FIELD_ORDER_SOURCE_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF after_metadata IS DISTINCT FROM before_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_FIELD_ORDER_METADATA_OR_DEFINITION_DRIFT'; END IF;
 checked:=checked+1;
 END LOOP;
 IF checked<>2 THEN RAISE EXCEPTION 'CB_A_FIELD_ORDER_INCOMPLETE'; END IF;
 RAISE NOTICE 'PR359_CBA_FIELD_RECONCILIATION_ORDER_INSTALL_PASS; tenant/site ordering only; metadata unchanged';
 RAISE NOTICE 'PR359_CBA_FIELD_RECONCILIATION_BOTH_ENTRYPOINTS_PASS functions=%',checked;
-- The scheduler previously iterated by reader, reopening site ranges for
 -- every candidate in the same transaction. Retain its bounded reader batch,
 -- but process only its snapshot of touched sites in tenant/site/reader order.
 fn:=to_regprocedure('public.powerhub_reconcile_expired_field_readers(timestamp with time zone,integer)');
 IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_FIELD_BATCH_MISSING_ROUTINE'; END IF;
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid)
 INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 old_anchor:=$old$
  for v_candidate in
    select distinct settings.tenant_id, selected.reader_id
      from public.field_reading_distribution_settings settings
      cross join lateral unnest(settings.reader_user_ids) selected(reader_id)
      join public.tenant_members membership
        on membership.tenant_id = settings.tenant_id
       and membership.user_id = selected.reader_id
     where settings.is_enabled = true
       and membership.expires_at is not null
       and membership.expires_at <= p_at
     order by settings.tenant_id, selected.reader_id
     limit greatest(1, least(1000, coalesce(p_batch_size, 200)))
  loop
    perform public.powerhub_reconcile_field_reader_selection_at(
      v_candidate.tenant_id,
      v_candidate.reader_id,
      null,
      p_at
    );
    v_processed := v_processed + 1;
  end loop;
$old$;
 new_anchor:=$new$
  for v_candidate in
    with candidates as materialized (
      select distinct settings.tenant_id, selected.reader_id
        from public.field_reading_distribution_settings settings
        cross join lateral unnest(settings.reader_user_ids) selected(reader_id)
        join public.tenant_members membership
          on membership.tenant_id = settings.tenant_id
         and membership.user_id = selected.reader_id
       where settings.is_enabled = true
         and membership.expires_at is not null
         and membership.expires_at <= p_at
       order by settings.tenant_id, selected.reader_id
       limit greatest(1, least(1000, coalesce(p_batch_size, 200)))
    )
    select c.tenant_id, s.site_id, c.reader_id,
           row_number() over (partition by c.tenant_id, c.reader_id order by s.site_id) as reader_site_number
      from candidates c
      join public.field_reading_distribution_settings s on s.tenant_id = c.tenant_id
     where c.reader_id = any(s.reader_user_ids)
        or exists (
          select 1 from public.subscribers subscriber
           where subscriber.tenant_id = s.tenant_id
             and subscriber.site_id = s.site_id
             and subscriber.assigned_reader_user_id = c.reader_id
        )
     order by c.tenant_id, s.site_id, c.reader_id
  loop
    perform public.powerhub_reconcile_field_reader_selection_at(
      v_candidate.tenant_id,
      v_candidate.reader_id,
      v_candidate.site_id,
      p_at
    );
    if v_candidate.reader_site_number = 1 then
      v_processed := v_processed + 1;
    end if;
  end loop;
$new$;
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 OR position(new_anchor IN original)>0 THEN RAISE EXCEPTION 'CB_A_FIELD_BATCH_SOURCE_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF after_metadata IS DISTINCT FROM before_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_FIELD_BATCH_METADATA_OR_DEFINITION_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_FIELD_EXPIRY_BATCH_ORDER_INSTALL_PASS; tenant/site/reader; metadata unchanged';
END $ordered$;
COMMIT;
