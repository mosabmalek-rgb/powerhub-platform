-- Candidate-only: distinguish numeric refundable-deposit reconciliation from policy approval.
-- No new GL code, journal, cash movement or change to the existing five checks.
BEGIN;
DO $deposit_gate$
DECLARE fn oid:=to_regprocedure('public.powerhub_financial_gl_subledger_reconciliation(bigint,bigint,text)');
 original text; expected text; prior_metadata jsonb; next_metadata jsonb;
 anchors text[]:=ARRAY[
  ' v_rows jsonb; v_bad bigint; v_mismatch bigint; v_gl_entries bigint;',
  E' INTO v_bad,v_mismatch FROM jsonb_array_elements(v_rows) x;\n RETURN jsonb_build_object',
  ' ''checks'',v_rows,',
  ' v_rows:=jsonb_build_array('
 ];
 replacements text[]:=ARRAY[
  E' v_rows jsonb; v_bad bigint; v_mismatch bigint; v_gl_entries bigint;\n v_deposit_events bigint; v_deposit_receipts numeric; v_deposit_net numeric; v_deposit_gl_net numeric; v_deposit_gl_line_count bigint; v_deposit_source_count bigint; v_deposit_unmapped bigint; v_deposit_invalid_lots bigint; v_deposit_cash numeric; v_deposit_wallet numeric; v_deposit_cash_count bigint;',
  $a$ INTO v_bad,v_mismatch FROM jsonb_array_elements(v_rows) x;
 -- A zero net liability is not evidence that receipts, applications and refunds
 -- were mapped to approved GL accounts. Preserve the existing check counts;
 -- this separately counts the deposit domain as unresolved until policy approval,
 -- even if every candidate event is mapped and numeric balances agree.
 SELECT count(*),coalesce(sum(l.amount) FILTER(WHERE l.entry_type='receipt' AND l.direction='credit'),0),
  coalesce(sum(CASE WHEN l.direction='credit' THEN l.amount ELSE -l.amount END),0)
 INTO v_deposit_events,v_deposit_receipts,v_deposit_net
 FROM public.subscriber_balance_ledger l
 WHERE l.tenant_id=p_tenant_id AND l.site_id=p_site_id
 AND l.balance_type='security_deposit' AND l.created_at<v_cutoff;
 -- Each validated source produces exactly one liability line; multiple ledger
 -- rows for the same payment or application are one source. Detect extra GL
 -- lines even when their credits and debits cancel to a zero net difference.
 SELECT count(DISTINCT CASE WHEN l.entry_type='application' THEN
   jsonb_build_array('application',l.subscriber_id,l.invoice_id,l.metadata->>'settlementOperationId')
   ELSE jsonb_build_array(l.entry_type,l.payment_id) END)
 INTO v_deposit_source_count
 FROM public.subscriber_balance_ledger l
 WHERE l.tenant_id=p_tenant_id AND l.site_id=p_site_id
 AND l.balance_type='security_deposit' AND l.created_at<v_cutoff;
 -- Expose numerical reconciliation independently of policy certification.
 SELECT coalesce(sum(CASE WHEN l.side='credit' THEN l.amount ELSE -l.amount END),0),count(*)
 INTO v_deposit_gl_net,v_deposit_gl_line_count
 FROM public.financial_gl_lines l JOIN public.financial_gl_entries e ON e.id=l.entry_id
 WHERE e.tenant_id=p_tenant_id AND e.site_id=p_site_id AND e.period<=p_period
 AND l.account_code='2260';
 SELECT count(*) INTO v_deposit_unmapped
 FROM public.subscriber_balance_ledger l
 WHERE l.tenant_id=p_tenant_id AND l.site_id=p_site_id AND l.balance_type='security_deposit'
 AND l.created_at<v_cutoff
 AND (CASE WHEN l.entry_type='application' THEN
 NOT EXISTS(SELECT 1 FROM public.billing_adjustments b
   JOIN public.financial_gl_entries e ON e.tenant_id=b.tenant_id AND e.site_id=b.site_id
    AND e.source_type='deposit_application' AND e.source_id=b.id::text AND e.source_revision=1
   WHERE b.tenant_id=l.tenant_id AND b.site_id=l.site_id AND b.subscriber_id=l.subscriber_id
    AND b.invoice_id=l.invoice_id AND b.adjustment_type='security_deposit_applied' AND b.state='applied'
    AND b.created_at<v_cutoff AND b.metadata->>'operationId'=l.metadata->>'settlementOperationId'
    AND l.direction='debit' AND l.payment_id IS NULL AND e.period<=p_period
    AND e.accounting_policy_version='subscriber-refundable-deposit-application-candidate-v1'
    AND b.amount=(SELECT sum(k.amount) FROM public.subscriber_balance_ledger k
       WHERE k.tenant_id=b.tenant_id AND k.site_id=b.site_id AND k.subscriber_id=b.subscriber_id
        AND k.invoice_id=b.invoice_id AND k.balance_type='security_deposit' AND k.entry_type='application'
        AND k.direction='debit' AND k.created_at<v_cutoff AND k.metadata->>'settlementOperationId'=b.metadata->>'operationId')
    AND (SELECT count(*) FROM public.financial_gl_lines gl WHERE gl.entry_id=e.id)=2
    AND EXISTS(SELECT 1 FROM public.financial_gl_lines gl WHERE gl.entry_id=e.id
       AND gl.account_code='2260' AND gl.side='debit' AND gl.amount=b.amount)
    AND EXISTS(SELECT 1 FROM public.financial_gl_lines gl WHERE gl.entry_id=e.id
       AND gl.account_code='1200' AND gl.side='credit' AND gl.amount=b.amount))
 ELSE (l.entry_type NOT IN ('receipt','refund') OR l.payment_id IS NULL OR NOT EXISTS(
   SELECT 1 FROM public.financial_gl_entries e
   JOIN public.payments p ON p.tenant_id=e.tenant_id AND p.site_id=e.site_id
      AND p.id=l.payment_id AND p.subscriber_id=l.subscriber_id
   JOIN public.account_transactions t ON t.tenant_id=p.tenant_id AND t.site_id=p.site_id AND t.related_payment_id=p.id
   JOIN public.company_accounts ca ON ca.tenant_id=t.tenant_id AND ca.id=t.account_id
   WHERE e.tenant_id=l.tenant_id AND e.site_id=l.site_id AND e.source_type='payment'
   AND e.source_id=l.payment_id::text AND e.source_revision=1 AND e.period<=p_period
   AND p.status='completed' AND p.invoice_id IS NULL AND p.paid_at<v_cutoff
   AND p.amount>0 AND p.amount=t.amount AND t.occurred_at<v_cutoff
   AND t.related_supplier_return_id IS NULL
   AND p.payment_purpose=CASE WHEN l.entry_type='receipt' THEN 'security_deposit' ELSE 'security_deposit_refund' END
   AND l.direction=CASE WHEN l.entry_type='receipt' THEN 'credit' ELSE 'debit' END
   AND t.transaction_type=CASE WHEN l.entry_type='receipt' THEN 'deposit' ELSE 'withdrawal' END
   AND ca.account_type IN ('cash','jawwal_pay','palpay','bank_of_palestine','other')
   AND (SELECT count(*) FROM public.account_transactions x WHERE x.tenant_id=p.tenant_id AND x.related_payment_id=p.id)=1
   AND p.amount=(SELECT sum(k.amount) FROM public.subscriber_balance_ledger k
     WHERE k.tenant_id=l.tenant_id AND k.site_id=l.site_id AND k.payment_id=l.payment_id
       AND k.subscriber_id=l.subscriber_id AND k.created_at<v_cutoff
       AND k.balance_type='security_deposit' AND k.entry_type=l.entry_type AND k.direction=l.direction)
   AND EXISTS(SELECT 1 FROM public.financial_gl_lines gl WHERE gl.entry_id=e.id
       AND gl.account_code=CASE WHEN ca.account_type='cash' THEN '1010' ELSE '1020' END
       AND gl.side=CASE WHEN l.entry_type='receipt' THEN 'debit' ELSE 'credit' END AND gl.amount=p.amount)
   AND e.accounting_policy_version=CASE WHEN l.entry_type='receipt'
    THEN 'subscriber-refundable-deposit-receipt-candidate-v1'
    ELSE 'subscriber-refundable-deposit-refund-candidate-v1' END
   AND (SELECT count(*) FROM public.financial_gl_lines gl WHERE gl.entry_id=e.id)=2
   AND EXISTS(SELECT 1 FROM public.financial_gl_lines gl WHERE gl.entry_id=e.id
     AND gl.account_code='2260' AND gl.side=l.direction
     AND gl.amount=(SELECT sum(k.amount) FROM public.subscriber_balance_ledger k
       WHERE k.tenant_id=l.tenant_id AND k.site_id=l.site_id AND k.payment_id=l.payment_id
       AND k.subscriber_id=l.subscriber_id AND k.created_at<v_cutoff
       AND k.balance_type='security_deposit' AND k.entry_type=l.entry_type AND k.direction=l.direction)))) END);
 -- Aggregate equality cannot prove that the debit consumed a valid receipt lot.
 -- Evaluate at the report cutoff so later-period consumption cannot alter earlier reports.
 SELECT count(*) INTO v_deposit_invalid_lots
 FROM public.subscriber_balance_ledger l
 LEFT JOIN public.subscriber_balance_ledger r ON r.id=l.source_ledger_id
 WHERE l.tenant_id=p_tenant_id AND l.site_id=p_site_id
   AND l.balance_type='security_deposit' AND l.created_at<v_cutoff
   AND l.entry_type IN ('application','refund')
   AND (l.direction IS DISTINCT FROM 'debit' OR l.amount IS NULL OR l.amount<=0
     OR r.id IS NULL OR r.tenant_id IS DISTINCT FROM l.tenant_id
     OR r.site_id IS DISTINCT FROM l.site_id OR r.subscriber_id IS DISTINCT FROM l.subscriber_id
     OR r.balance_type IS DISTINCT FROM 'security_deposit'
     OR r.entry_type IS DISTINCT FROM 'receipt' OR r.direction IS DISTINCT FROM 'credit'
     OR r.amount IS NULL OR r.amount<l.amount OR r.created_at IS NULL OR r.created_at>=v_cutoff
     OR (SELECT coalesce(sum(u.amount),0) FROM public.subscriber_balance_ledger u
         WHERE u.source_ledger_id=r.id AND u.balance_type='security_deposit'
           AND u.entry_type IN ('application','refund') AND u.direction='debit'
           AND u.created_at<v_cutoff)>r.amount);
 IF v_deposit_events>0 OR v_deposit_gl_line_count>0 THEN v_bad:=v_bad+1; END IF;
 RETURN jsonb_build_object$a$,
  $a$ 'checks',v_rows,
 'securityDepositAccounting',jsonb_build_object(
  'status',CASE WHEN v_deposit_events=0 AND v_deposit_gl_line_count=0 THEN 'NOT_APPLICABLE'
    WHEN v_deposit_events=0 AND v_deposit_gl_line_count>0 THEN 'BLOCKED_UNMAPPED_LIABILITY'
    WHEN v_deposit_invalid_lots<>0 THEN 'BLOCKED_INVALID_RECEIPT_LOT'
    WHEN v_deposit_unmapped<>0 THEN 'BLOCKED_UNMAPPED_LIABILITY'
    WHEN v_deposit_source_count<>v_deposit_gl_line_count THEN 'BLOCKED_UNMAPPED_LIABILITY'
    WHEN v_deposit_net IS DISTINCT FROM v_deposit_gl_net THEN 'BLOCKED_LIABILITY_DIFFERENCE'
    ELSE 'MATCHED_NUMERICALLY_NOT_CERTIFIED' END,
  'policyApprovalStatus',CASE WHEN v_deposit_events=0 AND v_deposit_gl_line_count=0
    THEN 'NOT_APPLICABLE' ELSE 'PENDING_ACCOUNTING_MAPPING_APPROVAL' END,
  'eventCount',v_deposit_events,'receiptAmount',v_deposit_receipts,'ledgerNet',v_deposit_net,
  'glLiabilityNet',v_deposit_gl_net,'glLiabilityLineCount',v_deposit_gl_line_count,'expectedLiabilitySourceCount',v_deposit_source_count,'liabilityDifference',v_deposit_net-v_deposit_gl_net,
  'unmappedEventCount',v_deposit_unmapped,'invalidReceiptLotEventCount',v_deposit_invalid_lots,
  'candidateNumericallyMatched',v_deposit_invalid_lots=0 AND v_deposit_unmapped=0 AND v_deposit_net=v_deposit_gl_net AND v_deposit_source_count=v_deposit_gl_line_count,
  'accountingMappingApproved',false,'includedInDifferenceCount',false),$a$,
  $a$ -- Count only verified, posted refundable-deposit receipts as cash inflow.
 -- Unknown deposits remain blocked; withdrawals are already included above.
 SELECT coalesce(sum(t.amount) FILTER(WHERE ca.account_type='cash'),0),
        coalesce(sum(t.amount) FILTER(WHERE ca.account_type<>'cash'),0),count(*)
 INTO v_deposit_cash,v_deposit_wallet,v_deposit_cash_count
 FROM public.account_transactions t
 JOIN public.company_accounts ca ON ca.id=t.account_id AND ca.tenant_id=t.tenant_id
 JOIN public.payments p ON p.id=t.related_payment_id AND p.tenant_id=t.tenant_id AND p.site_id=t.site_id
 JOIN public.financial_gl_entries e ON e.tenant_id=p.tenant_id AND e.site_id=p.site_id
   AND e.source_type='payment' AND e.source_id=p.id::text AND e.source_revision=1
 WHERE t.tenant_id=p_tenant_id AND t.site_id=p_site_id AND t.occurred_at<v_cutoff
   AND t.transaction_type='deposit' AND t.related_supplier_return_id IS NULL
   AND p.payment_purpose='security_deposit' AND p.status='completed'
   AND p.invoice_id IS NULL AND p.paid_at<v_cutoff AND p.amount=t.amount AND t.amount>0
   AND e.period<=p_period AND e.accounting_policy_version='subscriber-refundable-deposit-receipt-candidate-v1'
   AND (SELECT count(*) FROM public.account_transactions x
       WHERE x.tenant_id=t.tenant_id AND x.related_payment_id=p.id)=1
   AND (SELECT count(*) FROM public.subscriber_balance_ledger l
       WHERE l.tenant_id=p.tenant_id AND l.site_id=p.site_id AND l.payment_id=p.id
         AND l.subscriber_id=p.subscriber_id AND l.balance_type='security_deposit'
         AND l.entry_type='receipt' AND l.direction='credit' AND l.amount=p.amount
         AND l.created_at<v_cutoff)=1
   AND (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=e.id)=2
   AND EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=e.id
       AND l.account_code=CASE WHEN ca.account_type='cash' THEN '1010' ELSE '1020' END
       AND l.side='debit' AND l.amount=p.amount)
   AND EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=e.id
       AND l.account_code='2260' AND l.side='credit' AND l.amount=p.amount)
   AND ca.account_type IN ('cash','jawwal_pay','palpay','bank_of_palestine','other');
 s_cash:=s_cash+v_deposit_cash;
 s_wallet:=s_wallet+v_deposit_wallet;
 v_cash_unknown:=greatest(0,v_cash_unknown-v_deposit_cash_count);
 v_rows:=jsonb_build_array($a$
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
-- Candidate-only source-specific correction evidence. Never creates an inverse
-- journal or marks a correction executable. Existing approval and ACL stay intact.
DO $deposit_correction_evidence$
DECLARE fn oid:=to_regprocedure('public.powerhub_financial_gl_correction_readiness(bigint,bigint,text,integer,bigint)');
 original text; expected text; before_metadata jsonb; after_metadata jsonb;
 old_anchor text:=$a$    'accountingCertification','NOT_CERTIFIED'));$a$;
 new_anchor text:=$a$    'depositCorrection',CASE
     WHEN e.accounting_policy_version='subscriber-refundable-deposit-receipt-candidate-v1' AND e.source_type='payment' THEN
       jsonb_build_object('kind','RECEIPT','requiresOperationalCorrection',true,'executionAuthorized',false,
        'sourceAmount',(SELECT p.amount FROM public.payments p
           WHERE p.tenant_id=e.tenant_id AND p.site_id=e.site_id AND p.id::text=e.source_id
             AND p.payment_purpose='security_deposit'),
        'dependentAllocationCount',(SELECT count(*) FROM public.subscriber_balance_ledger u
           JOIN public.subscriber_balance_ledger r ON r.id=u.source_ledger_id
           WHERE r.tenant_id=e.tenant_id AND r.site_id=e.site_id
             AND r.payment_id::text=e.source_id AND r.balance_type='security_deposit'
             AND r.entry_type='receipt' AND r.direction='credit'),
        'dependentAllocationAmount',(SELECT coalesce(sum(u.amount),0) FROM public.subscriber_balance_ledger u
           JOIN public.subscriber_balance_ledger r ON r.id=u.source_ledger_id
           WHERE r.tenant_id=e.tenant_id AND r.site_id=e.site_id
             AND r.payment_id::text=e.source_id AND r.balance_type='security_deposit'
             AND r.entry_type='receipt' AND r.direction='credit'))
     WHEN e.accounting_policy_version='subscriber-refundable-deposit-refund-candidate-v1' AND e.source_type='payment' THEN
       jsonb_build_object('kind','REFUND','requiresOperationalCorrection',true,'executionAuthorized',false,
        'sourceAmount',(SELECT p.amount FROM public.payments p
           WHERE p.tenant_id=e.tenant_id AND p.site_id=e.site_id AND p.id::text=e.source_id
             AND p.payment_purpose='security_deposit_refund'),
        'allocationCount',(SELECT count(*) FROM public.subscriber_balance_ledger l
           WHERE l.tenant_id=e.tenant_id AND l.site_id=e.site_id AND l.payment_id::text=e.source_id
             AND l.balance_type='security_deposit' AND l.entry_type='refund' AND l.direction='debit'))
     WHEN e.accounting_policy_version='subscriber-refundable-deposit-application-candidate-v1' AND e.source_type='deposit_application' THEN
       jsonb_build_object('kind','APPLICATION','requiresOperationalCorrection',true,'executionAuthorized',false,
        'sourceAmount',(SELECT b.amount FROM public.billing_adjustments b
           WHERE b.tenant_id=e.tenant_id AND b.site_id=e.site_id AND b.id::text=e.source_id
             AND b.adjustment_type='security_deposit_applied'),
        'invoiceId',(SELECT b.invoice_id FROM public.billing_adjustments b
           WHERE b.tenant_id=e.tenant_id AND b.site_id=e.site_id AND b.id::text=e.source_id
             AND b.adjustment_type='security_deposit_applied'))
     ELSE NULL END,
    'accountingCertification','NOT_CERTIFIED'));$a$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable correction evidence only'; END IF;
 IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_DEPOSIT_CORRECTION_REPORT_MISSING'; END IF;
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_CORRECTION_REPORT_ANCHOR_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF before_metadata IS DISTINCT FROM after_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_CORRECTION_REPORT_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_CORRECTION_SOURCE_EVIDENCE_INSTALL_PASS; read only; no execution authority';
END $deposit_correction_evidence$;
COMMIT;
