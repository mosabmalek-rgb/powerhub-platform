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
END $ordered$;
COMMIT;
