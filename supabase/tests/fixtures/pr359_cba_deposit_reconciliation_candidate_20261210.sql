-- Candidate-only: make unsupported refundable-deposit accounting visible.
-- No new GL code, journal, cash movement or change to the existing five checks.
BEGIN;
DO $deposit_gate$
DECLARE fn oid:=to_regprocedure('public.powerhub_financial_gl_subledger_reconciliation(bigint,bigint,text)');
 original text; expected text; prior_metadata jsonb; next_metadata jsonb;
 anchors text[]:=ARRAY[
  ' v_rows jsonb; v_bad bigint; v_mismatch bigint; v_gl_entries bigint;',
  E' INTO v_bad,v_mismatch FROM jsonb_array_elements(v_rows) x;\n RETURN jsonb_build_object',
  ' ''checks'',v_rows,'
 ];
 replacements text[]:=ARRAY[
  E' v_rows jsonb; v_bad bigint; v_mismatch bigint; v_gl_entries bigint;\n v_deposit_events bigint; v_deposit_receipts numeric; v_deposit_net numeric;',
  $a$ INTO v_bad,v_mismatch FROM jsonb_array_elements(v_rows) x;
 -- A zero net liability is not evidence that receipts, applications and refunds
 -- were mapped to approved GL accounts. Preserve the existing check counts;
 -- this separately counts the unmapped liability domain as one unresolved item.
 SELECT count(*),coalesce(sum(l.amount) FILTER(WHERE l.entry_type='receipt' AND l.direction='credit'),0),
  coalesce(sum(CASE WHEN l.direction='credit' THEN l.amount ELSE -l.amount END),0)
 INTO v_deposit_events,v_deposit_receipts,v_deposit_net
 FROM public.subscriber_balance_ledger l
 WHERE l.tenant_id=p_tenant_id AND l.site_id=p_site_id
 AND l.balance_type='security_deposit' AND l.created_at<v_cutoff;
 IF v_deposit_events>0 THEN v_bad:=v_bad+1; END IF;
 RETURN jsonb_build_object$a$,
  $a$ 'checks',v_rows,
 'securityDepositAccounting',jsonb_build_object(
  'status',CASE WHEN v_deposit_events=0 THEN 'NOT_APPLICABLE' ELSE 'BLOCKED_UNMAPPED_LIABILITY' END,
  'eventCount',v_deposit_events,'receiptAmount',v_deposit_receipts,'ledgerNet',v_deposit_net,
  'accountingMappingApproved',false,'includedInDifferenceCount',false),$a$
 ];
 i integer;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable deposit reporting only'; END IF;
 IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_DEPOSIT_REPORT_MISSING'; END IF;
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT prior_metadata,original FROM pg_proc p WHERE p.oid=fn;
 expected:=original;
 FOR i IN 1..array_length(anchors,1) LOOP
  IF (length(expected)-length(replace(expected,anchors[i],'')))/length(anchors[i])<>1
  THEN RAISE EXCEPTION 'CB_A_DEPOSIT_REPORT_ANCHOR_DRIFT %',i; END IF;
  expected:=replace(expected,anchors[i],replacements[i]);
 END LOOP;
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT next_metadata FROM pg_proc p WHERE p.oid=fn;
 IF next_metadata IS DISTINCT FROM prior_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_REPORT_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_REPORT_GATE_INSTALL_PASS; liability scope explicit; no GL policy change';
END $deposit_gate$;
COMMIT;
