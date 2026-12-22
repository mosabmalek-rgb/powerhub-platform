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
   WHEN l.entry_type='reversal' THEN jsonb_build_array('application_reversal',l.metadata->>'correctionOperationId')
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
 WHEN l.entry_type='reversal' THEN
 NOT EXISTS(SELECT 1 FROM public.financial_deposit_application_lot_restorations_cba x
   JOIN public.financial_deposit_application_corrections_cba c ON c.operation_id=x.correction_operation_id
   JOIN public.financial_deposit_application_executions_cba a ON a.operation_id=c.operation_id
   JOIN public.financial_gl_entries e ON e.tenant_id=c.tenant_id AND e.site_id=c.site_id
      AND e.source_type='deposit_application_reversal' AND e.source_id=c.adjustment_id::text
      AND e.reverses_entry_id=c.original_gl_id AND e.source_revision=1
   WHERE x.restoration_ledger_id=l.id AND x.tenant_id=l.tenant_id AND x.site_id=l.site_id AND x.subscriber_id=l.subscriber_id
    AND c.tenant_id=l.tenant_id AND c.site_id=l.site_id AND x.amount=l.amount
    AND x.created_at=l.created_at AND x.created_at<v_cutoff AND a.approved_at<v_cutoff
    AND e.period<=p_period AND e.period=a.period
    AND l.direction='credit' AND l.payment_id IS NULL
    AND public.powerhub_financial_gl_reversal_source_proof(c.tenant_id,c.site_id,c.original_gl_id,e.id)='SOURCE_BACKED_REVERSAL_VALID')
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
     OR CASE WHEN r.id IS NULL OR r.tenant_id IS DISTINCT FROM l.tenant_id OR r.site_id IS DISTINCT FROM l.site_id
       OR r.subscriber_id IS DISTINCT FROM l.subscriber_id OR r.balance_type IS DISTINCT FROM 'security_deposit'
       OR r.entry_type IS DISTINCT FROM 'receipt' OR r.direction IS DISTINCT FROM 'credit'
       OR r.created_at>=v_cutoff THEN true
       ELSE NOT public.powerhub_cba_deposit_receipt_lot_valid(l.tenant_id,l.site_id,l.subscriber_id,r.id,v_cutoff) END);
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
-- Candidate only: compensate a single wholly unused receipt via the existing
-- refund and GL writers. No generic reversal, no historical rewrite, no hosted execution.
CREATE TABLE public.financial_deposit_receipt_corrections_cba (
 operation_id uuid PRIMARY KEY,
 tenant_id bigint NOT NULL, site_id bigint NOT NULL,
 original_payment_id bigint NOT NULL REFERENCES public.payments(id),
 original_gl_id bigint NOT NULL,
 original_fingerprint text NOT NULL,
 amount numeric(14,2) NOT NULL CHECK(amount>0),
 requested_by bigint NOT NULL REFERENCES public.users(id),
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 10 AND 500),
 refund_document_reference text NOT NULL CHECK(length(btrim(refund_document_reference)) BETWEEN 8 AND 160),
 requested_at timestamptz NOT NULL DEFAULT now(),
 approved_by bigint REFERENCES public.users(id),
 approved_at timestamptz,
 refund_payment_id bigint UNIQUE REFERENCES public.payments(id),
 refund_gl_id bigint UNIQUE,
 UNIQUE(tenant_id,site_id,original_payment_id),
 UNIQUE(tenant_id,refund_document_reference),
 FOREIGN KEY(original_gl_id,tenant_id,site_id) REFERENCES public.financial_gl_entries(id,tenant_id,site_id),
 FOREIGN KEY(refund_gl_id,tenant_id,site_id) REFERENCES public.financial_gl_entries(id,tenant_id,site_id),
 CHECK((approved_by IS NULL AND approved_at IS NULL AND refund_payment_id IS NULL AND refund_gl_id IS NULL)
 OR (approved_by IS NOT NULL AND approved_by<>requested_by AND approved_at IS NOT NULL
     AND refund_payment_id IS NOT NULL AND refund_gl_id IS NOT NULL))
);
ALTER TABLE public.financial_deposit_receipt_corrections_cba ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.financial_deposit_receipt_corrections_cba FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT,INSERT,UPDATE ON public.financial_deposit_receipt_corrections_cba TO service_role;

CREATE FUNCTION public.powerhub_cba_deposit_unused_receipt_source(
 p_tenant bigint,p_site bigint,p_payment bigint
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path=pg_catalog,public,pg_temp AS $source$
DECLARE p public.payments%ROWTYPE; g public.financial_gl_entries%ROWTYPE;
 l public.subscriber_balance_ledger%ROWTYPE; m public.account_transactions%ROWTYPE;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;
 SELECT * INTO STRICT p FROM public.payments x WHERE x.tenant_id=p_tenant AND x.site_id=p_site
  AND x.id=p_payment AND x.payment_purpose='security_deposit' AND x.status='completed';
 SELECT * INTO STRICT g FROM public.financial_gl_entries x WHERE x.tenant_id=p_tenant AND x.site_id=p_site
  AND x.source_type='payment' AND x.source_id=p.id::text AND x.source_revision=1
  AND x.accounting_policy_version='subscriber-refundable-deposit-receipt-candidate-v1';
 SELECT * INTO STRICT l FROM public.subscriber_balance_ledger x WHERE x.tenant_id=p_tenant
  AND x.site_id=p_site AND x.payment_id=p.id AND x.subscriber_id=p.subscriber_id
  AND x.balance_type='security_deposit' AND x.entry_type='receipt' AND x.direction='credit';
 SELECT * INTO STRICT m FROM public.account_transactions x WHERE x.tenant_id=p_tenant
  AND x.site_id=p_site AND x.related_payment_id=p.id AND x.transaction_type='deposit';
 IF p.amount<=0 OR l.amount IS DISTINCT FROM p.amount OR m.amount IS DISTINCT FROM p.amount
  OR g.reverses_entry_id IS NOT NULL
  OR EXISTS(SELECT 1 FROM public.financial_gl_entries x WHERE x.reverses_entry_id=g.id)
  OR EXISTS(SELECT 1 FROM public.subscriber_balance_ledger x WHERE x.source_ledger_id=l.id)
  -- A prior fully allocated receipt is history, not available money. Only
  -- the selected unused receipt may contribute to the current balance.
  OR (SELECT coalesce(sum(CASE x.direction WHEN 'credit' THEN x.amount ELSE -x.amount END),0)
       FROM public.subscriber_balance_ledger x WHERE x.tenant_id=p_tenant
       AND x.site_id=p_site AND x.subscriber_id=p.subscriber_id AND x.balance_type='security_deposit')
       IS DISTINCT FROM p.amount
  OR EXISTS(SELECT 1 FROM public.subscriber_balance_ledger x
       WHERE x.tenant_id=p_tenant AND x.site_id=p_site AND x.subscriber_id=p.subscriber_id
        AND x.balance_type='security_deposit' AND NOT (
         (x.entry_type='receipt' AND x.direction='credit' AND x.source_ledger_id IS NULL)
         OR (x.entry_type IN ('application','refund') AND x.direction='debit'
          AND EXISTS(SELECT 1 FROM public.subscriber_balance_ledger q
           WHERE q.id=x.source_ledger_id AND q.tenant_id=x.tenant_id AND q.site_id=x.site_id
            AND q.subscriber_id=x.subscriber_id AND q.balance_type='security_deposit'
            AND q.entry_type='receipt' AND q.direction='credit' AND q.created_at<=x.created_at))))
  OR EXISTS(SELECT 1 FROM public.subscriber_balance_ledger q
       WHERE q.tenant_id=p_tenant AND q.site_id=p_site AND q.subscriber_id=p.subscriber_id
        AND q.balance_type='security_deposit' AND q.entry_type='receipt' AND q.direction='credit'
        AND q.id<>l.id AND q.amount IS DISTINCT FROM (
          SELECT coalesce(sum(u.amount),0) FROM public.subscriber_balance_ledger u
          WHERE u.source_ledger_id=q.id AND u.tenant_id=q.tenant_id AND u.site_id=q.site_id
            AND u.subscriber_id=q.subscriber_id AND u.balance_type='security_deposit'
            AND u.entry_type IN ('application','refund') AND u.direction='debit'))
  OR EXISTS(SELECT 1 FROM public.invoices i WHERE i.tenant_id=p_tenant AND i.site_id=p_site
       AND i.subscriber_id=p.subscriber_id AND i.balance_due>0 AND i.status NOT IN ('draft','cancelled','paid'))
 THEN RAISE EXCEPTION 'CBA_DEPOSIT_CORRECTION_REQUIRES_UNUSED_SINGLE_RECEIPT' USING ERRCODE='22023'; END IF;
 RETURN jsonb_build_object('subscriberId',p.subscriber_id,'receiptLedgerId',l.id,'accountId',m.account_id,
  'method',p.payment_method,'amount',p.amount,'glId',g.id,'fingerprint',g.source_fingerprint);
END $source$;

CREATE FUNCTION public.powerhub_cba_deposit_receipt_correction_request(
 p_tenant bigint,p_site bigint,p_payment bigint,p_maker bigint,p_operation uuid,p_reason text,p_reference text
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,public,pg_temp AS $request$
DECLARE c public.financial_deposit_receipt_corrections_cba%ROWTYPE; v jsonb;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;
 IF p_operation IS NULL OR length(coalesce(btrim(p_reason),'')) NOT BETWEEN 10 AND 500
  OR length(coalesce(btrim(p_reference),'')) NOT BETWEEN 8 AND 160
  OR public.powerhub_financial_gl_authorized_actor(p_tenant,p_site,p_maker) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CBA_DEPOSIT_CORRECTION_REQUEST_DENIED' USING ERRCODE='42501'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:cba-deposit-correction:'||p_tenant||':'||p_site||':'||p_payment,0));
 SELECT * INTO c FROM public.financial_deposit_receipt_corrections_cba
 WHERE tenant_id=p_tenant AND site_id=p_site AND original_payment_id=p_payment FOR UPDATE;
 IF FOUND THEN
  IF c.operation_id IS DISTINCT FROM p_operation OR c.requested_by IS DISTINCT FROM p_maker
    OR c.reason IS DISTINCT FROM btrim(p_reason)
    OR c.refund_document_reference IS DISTINCT FROM btrim(p_reference)
  THEN RAISE EXCEPTION 'CBA_DEPOSIT_CORRECTION_REQUEST_CONFLICT' USING ERRCODE='23505'; END IF;
  RETURN jsonb_build_object('operationId',c.operation_id,'status',CASE WHEN c.approved_by IS NULL THEN 'pending_review' ELSE 'compensated' END,'replayed',true);
 END IF;
 v:=public.powerhub_cba_deposit_unused_receipt_source(p_tenant,p_site,p_payment);
 INSERT INTO public.financial_deposit_receipt_corrections_cba(operation_id,tenant_id,site_id,original_payment_id,
  original_gl_id,original_fingerprint,amount,requested_by,reason,refund_document_reference)
 VALUES(p_operation,p_tenant,p_site,p_payment,(v->>'glId')::bigint,v->>'fingerprint',(v->>'amount')::numeric,p_maker,btrim(p_reason),btrim(p_reference));
 RETURN jsonb_build_object('operationId',p_operation,'status','pending_review','replayed',false);
END $request$;

CREATE FUNCTION public.powerhub_cba_deposit_receipt_correction_approve(
 p_tenant bigint,p_site bigint,p_operation uuid,p_checker bigint
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,public,pg_temp AS $approve$
DECLARE c public.financial_deposit_receipt_corrections_cba%ROWTYPE; v jsonb; x record;
 original_post jsonb; refund_post jsonb; period_key text; original_period text; original_receipt_id bigint;
 refund_id bigint; v_refund_entry_id bigint; was_replay boolean;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;
 IF public.powerhub_financial_gl_authorized_actor(p_tenant,p_site,p_checker) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CBA_DEPOSIT_CORRECTION_APPROVER_DENIED' USING ERRCODE='42501'; END IF;
 SELECT * INTO STRICT c FROM public.financial_deposit_receipt_corrections_cba
  WHERE tenant_id=p_tenant AND site_id=p_site AND operation_id=p_operation;
 -- The original posted payment may belong to a closed/older period.
 -- post_source re-acquires that period even on exact replay. Acquire both
 -- periods chronologically BEFORE the site lock; never nest an older
 -- period acquisition behind the site gate. Match writer transaction time.
 period_key:=to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM');
 SELECT e.period INTO STRICT original_period FROM public.financial_gl_entries e
 WHERE e.id=c.original_gl_id AND e.tenant_id=p_tenant AND e.site_id=p_site
 AND e.source_type='payment' AND e.source_id=c.original_payment_id::text AND e.source_revision=1;
 IF original_period IS NULL OR original_period>period_key
 OR to_char(clock_timestamp() AT TIME ZONE 'Asia/Gaza','YYYY-MM')<>period_key
 THEN RAISE EXCEPTION 'CBA_CORRECTION_PERIOD_SCOPE_CHANGED' USING ERRCODE='40001'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:'||p_tenant||':'||p_site||':'||original_period,0));
 IF original_period<>period_key THEN
  PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:'||p_tenant||':'||p_site||':'||period_key,0));
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:gl-site:'||p_tenant||':'||p_site,0));
 PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:cba-deposit-correction:'||p_tenant||':'||p_site||':'||c.original_payment_id,0));
 SELECT * INTO STRICT c FROM public.financial_deposit_receipt_corrections_cba
  WHERE tenant_id=p_tenant AND site_id=p_site AND operation_id=p_operation FOR UPDATE;
 IF c.requested_by=p_checker THEN RAISE EXCEPTION 'CBA_DEPOSIT_CORRECTION_SELF_APPROVAL' USING ERRCODE='22023'; END IF;
 was_replay:=c.approved_by IS NOT NULL;
 IF was_replay THEN
  IF c.approved_by IS DISTINCT FROM p_checker THEN RAISE EXCEPTION 'CBA_DEPOSIT_CORRECTION_REPLAY_CONFLICT' USING ERRCODE='23505'; END IF;
  refund_id:=c.refund_payment_id; v_refund_entry_id:=c.refund_gl_id;
 ELSE
  -- Match the existing refund writer's operation lock before taking subscriber lock.
  PERFORM pg_advisory_xact_lock(hashtextextended('security-deposit-refund:'||p_operation::text,0));
  PERFORM 1 FROM public.subscribers s JOIN public.payments p ON p.subscriber_id=s.id
   WHERE s.tenant_id=p_tenant AND s.site_id=p_site AND p.tenant_id=p_tenant AND p.site_id=p_site
   AND p.id=c.original_payment_id FOR UPDATE OF s;
  v:=public.powerhub_cba_deposit_unused_receipt_source(p_tenant,p_site,c.original_payment_id);
  IF (v->>'glId')::bigint IS DISTINCT FROM c.original_gl_id
   OR v->>'fingerprint' IS DISTINCT FROM c.original_fingerprint
   OR (v->>'amount')::numeric IS DISTINCT FROM c.amount
   OR to_char(clock_timestamp() AT TIME ZONE 'Asia/Gaza','YYYY-MM')<>period_key
  THEN RAISE EXCEPTION 'CBA_DEPOSIT_CORRECTION_SOURCE_CHANGED' USING ERRCODE='40001'; END IF;
  -- Freeze the source date before the nested plan takes its own period
  -- lock. A stale or drifted source must not acquire an unreviewed period.
  PERFORM 1 FROM public.payments source_payment
   WHERE source_payment.id=c.original_payment_id AND source_payment.tenant_id=p_tenant AND source_payment.site_id=p_site
    AND to_char(source_payment.paid_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')=original_period
   FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'CBA_CORRECTION_ORIGINAL_PERIOD_CHANGED' USING ERRCODE='40001'; END IF;
  -- Expense writers may already own this account while waiting for our
  -- period. Preserve both period guards but never wait back on their cash row.
  -- The nested writer checks the account normally and reuses this row lock.
  BEGIN
   PERFORM 1 FROM public.company_accounts a
    WHERE a.tenant_id=p_tenant AND a.id=(v->>'accountId')::bigint AND a.is_active=true
    FOR UPDATE NOWAIT;
   IF NOT FOUND THEN RAISE EXCEPTION 'COMPANY_ACCOUNT_NOT_FOUND' USING ERRCODE='P0001'; END IF;
  EXCEPTION WHEN lock_not_available THEN
   RAISE EXCEPTION 'CBA_DEPOSIT_APPROVAL_ACCOUNT_BUSY' USING ERRCODE='40001';
  END;
  original_post:=public.powerhub_financial_gl_post_source(p_tenant,p_site,'payment',c.original_payment_id,p_checker);
  IF (original_post->>'alreadyPosted')::boolean IS DISTINCT FROM true
   OR (original_post->>'entryId')::bigint IS DISTINCT FROM c.original_gl_id
  THEN RAISE EXCEPTION 'CBA_DEPOSIT_CORRECTION_ORIGINAL_GL_PROOF' USING ERRCODE='23514'; END IF;
  SELECT * INTO STRICT x FROM public.powerhub_refund_subscriber_security_deposit(
   p_tenant,p_site,p_checker,(v->>'subscriberId')::bigint,c.amount,
   'CBA-DC-'||p_operation::text,(v->>'accountId')::bigint,v->>'method',
   'CBA-DC-'||p_operation::text,p_operation,false);
  IF x.replayed IS DISTINCT FROM false OR x.payment_id IS NULL OR x.refunded_amount IS DISTINCT FROM c.amount
    OR x.applied_to_invoices IS DISTINCT FROM 0::numeric OR x.security_deposit_balance IS DISTINCT FROM 0::numeric
    OR x.terminated IS DISTINCT FROM false
  THEN RAISE EXCEPTION 'CBA_DEPOSIT_CORRECTION_REFUND_PROOF' USING ERRCODE='23514'; END IF;
  refund_id:=x.payment_id;
  refund_post:=public.powerhub_financial_gl_post_source(p_tenant,p_site,'payment',refund_id,p_checker);
  IF refund_post->>'status' IS DISTINCT FROM 'posted' OR (refund_post->>'alreadyPosted')::boolean IS DISTINCT FROM false
  THEN RAISE EXCEPTION 'CBA_DEPOSIT_CORRECTION_GL_POST' USING ERRCODE='23514'; END IF;
  v_refund_entry_id:=(refund_post->>'entryId')::bigint;
 END IF;
 SELECT id INTO STRICT original_receipt_id FROM public.subscriber_balance_ledger
  WHERE tenant_id=p_tenant AND site_id=p_site AND payment_id=c.original_payment_id
   AND balance_type='security_deposit' AND entry_type='receipt' AND direction='credit' AND amount=c.amount;
 IF NOT EXISTS(SELECT 1 FROM public.financial_gl_entries e WHERE e.id=c.original_gl_id
   AND e.tenant_id=p_tenant AND e.site_id=p_site AND e.source_fingerprint=c.original_fingerprint)
 OR NOT EXISTS(SELECT 1 FROM public.financial_gl_entries e WHERE e.id=v_refund_entry_id AND e.tenant_id=p_tenant AND e.site_id=p_site
   AND e.source_type='payment' AND e.source_id=refund_id::text AND e.accounting_policy_version='subscriber-refundable-deposit-refund-candidate-v1')
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.source_ledger_id=original_receipt_id)<>1
 OR NOT EXISTS(SELECT 1 FROM public.subscriber_balance_ledger l WHERE l.tenant_id=p_tenant AND l.site_id=p_site
   AND l.source_ledger_id=original_receipt_id AND l.payment_id=refund_id AND l.entry_type='refund' AND l.direction='debit' AND l.amount=c.amount)
 OR NOT EXISTS(SELECT 1 FROM public.payments p WHERE p.id=refund_id AND p.tenant_id=p_tenant AND p.site_id=p_site
   AND p.payment_purpose='security_deposit_refund' AND p.status='completed' AND p.amount=c.amount AND p.client_operation_id=p_operation::text)
 OR NOT EXISTS(SELECT 1 FROM public.account_transactions a JOIN public.account_transactions b ON b.account_id=a.account_id
   WHERE a.tenant_id=p_tenant AND a.site_id=p_site AND a.related_payment_id=c.original_payment_id AND a.transaction_type='deposit'
   AND b.tenant_id=p_tenant AND b.site_id=p_site AND b.related_payment_id=refund_id AND b.transaction_type='withdrawal'
   AND a.amount=c.amount AND b.amount=c.amount)
 OR (SELECT count(*) FROM public.financial_gl_lines WHERE entry_id=c.original_gl_id)<>2
 OR (SELECT count(*) FROM public.financial_gl_lines gl WHERE gl.entry_id=v_refund_entry_id)<>2
 OR EXISTS(SELECT 1 FROM public.financial_gl_lines a WHERE a.entry_id=c.original_gl_id AND NOT EXISTS(
   SELECT 1 FROM public.financial_gl_lines b WHERE b.entry_id=v_refund_entry_id AND b.account_code=a.account_code
    AND b.side=CASE a.side WHEN 'debit' THEN 'credit' ELSE 'debit' END AND b.amount=a.amount))
 THEN RAISE EXCEPTION 'CBA_DEPOSIT_CORRECTION_COMPENSATION_PROOF' USING ERRCODE='23514'; END IF;
 IF NOT was_replay THEN
  UPDATE public.financial_deposit_receipt_corrections_cba SET approved_by=p_checker,approved_at=clock_timestamp(),
    refund_payment_id=refund_id,refund_gl_id=v_refund_entry_id WHERE operation_id=p_operation;
  INSERT INTO public.audit_logs(tenant_id,site_id,user_id,entity_type,entity_id,action,after_data)
  VALUES(p_tenant,p_site,p_checker,'subscriber_balance',c.original_payment_id::text,'deposit_receipt_compensated',
   jsonb_build_object('operationId',p_operation,'makerId',c.requested_by,'checkerId',p_checker,'reason',c.reason,
    'originalGLId',c.original_gl_id,'refundPaymentId',refund_id,'refundGLId',v_refund_entry_id,
    'refundDocumentReference',c.refund_document_reference));
 END IF;
 RETURN jsonb_build_object('operationId',p_operation,'status','compensated','refundPaymentId',refund_id,
  'refundGLEntryId',v_refund_entry_id,'replayed',was_replay,'accountingCertification','NOT_CERTIFIED');
END $approve$;
REVOKE ALL ON FUNCTION public.powerhub_cba_deposit_unused_receipt_source(bigint,bigint,bigint),
 public.powerhub_cba_deposit_receipt_correction_request(bigint,bigint,bigint,bigint,uuid,text,text),
 public.powerhub_cba_deposit_receipt_correction_approve(bigint,bigint,uuid,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_deposit_unused_receipt_source(bigint,bigint,bigint),
 public.powerhub_cba_deposit_receipt_correction_request(bigint,bigint,bigint,bigint,uuid,text,text),
 public.powerhub_cba_deposit_receipt_correction_approve(bigint,bigint,uuid,bigint) TO service_role;

-- Refund recovery is a NEW confirmed receipt, never an assertion that cash
-- previously paid out was never paid. No application reversal is implied.
CREATE TABLE public.financial_deposit_refund_recoveries_cba (
 operation_id uuid PRIMARY KEY,
 tenant_id bigint NOT NULL, site_id bigint NOT NULL,
 refund_payment_id bigint NOT NULL REFERENCES public.payments(id),
 original_gl_id bigint NOT NULL,
 original_fingerprint text NOT NULL,
 amount numeric(14,2) NOT NULL CHECK(amount>0),
 requested_by bigint NOT NULL REFERENCES public.users(id),
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 10 AND 500),
 recovery_reference text NOT NULL CHECK(length(btrim(recovery_reference)) BETWEEN 8 AND 160),
 requested_at timestamptz NOT NULL DEFAULT now(),
 approved_by bigint REFERENCES public.users(id),
 approved_at timestamptz,
 recovery_payment_id bigint UNIQUE REFERENCES public.payments(id),
 recovery_gl_id bigint UNIQUE,
 UNIQUE(tenant_id,site_id,refund_payment_id),
 UNIQUE(tenant_id,recovery_reference),
 FOREIGN KEY(original_gl_id,tenant_id,site_id) REFERENCES public.financial_gl_entries(id,tenant_id,site_id),
 FOREIGN KEY(recovery_gl_id,tenant_id,site_id) REFERENCES public.financial_gl_entries(id,tenant_id,site_id),
 CHECK((approved_by IS NULL AND approved_at IS NULL AND recovery_payment_id IS NULL AND recovery_gl_id IS NULL)
 OR (approved_by IS NOT NULL AND approved_by<>requested_by AND approved_at IS NOT NULL
     AND recovery_payment_id IS NOT NULL AND recovery_gl_id IS NOT NULL))
);
ALTER TABLE public.financial_deposit_refund_recoveries_cba ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.financial_deposit_refund_recoveries_cba FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT,INSERT,UPDATE ON public.financial_deposit_refund_recoveries_cba TO service_role;

CREATE FUNCTION public.powerhub_cba_deposit_refund_recovery_request(
 p_tenant bigint,p_site bigint,p_refund bigint,p_maker bigint,p_operation uuid,p_reason text,p_reference text
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,public,pg_temp AS $request$
DECLARE c public.financial_deposit_refund_recoveries_cba%ROWTYPE; p public.payments%ROWTYPE; g public.financial_gl_entries%ROWTYPE;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;
 IF p_operation IS NULL OR length(coalesce(btrim(p_reason),'')) NOT BETWEEN 10 AND 500
  OR length(coalesce(btrim(p_reference),'')) NOT BETWEEN 8 AND 160
  OR public.powerhub_financial_gl_authorized_actor(p_tenant,p_site,p_maker) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CBA_REFUND_RECOVERY_REQUEST_DENIED' USING ERRCODE='42501'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:cba-deposit-recovery:'||p_tenant||':'||p_site||':'||p_refund,0));
 SELECT * INTO c FROM public.financial_deposit_refund_recoveries_cba
 WHERE tenant_id=p_tenant AND site_id=p_site AND refund_payment_id=p_refund FOR UPDATE;
 IF FOUND THEN
  IF c.operation_id IS DISTINCT FROM p_operation OR c.requested_by IS DISTINCT FROM p_maker
   OR c.reason IS DISTINCT FROM btrim(p_reason) OR c.recovery_reference IS DISTINCT FROM btrim(p_reference)
  THEN RAISE EXCEPTION 'CBA_REFUND_RECOVERY_REQUEST_CONFLICT' USING ERRCODE='23505'; END IF;
  RETURN jsonb_build_object('operationId',c.operation_id,'status',CASE WHEN c.approved_by IS NULL THEN 'pending_review' ELSE 'recovered' END,'replayed',true);
 END IF;
 SELECT * INTO STRICT p FROM public.payments x WHERE x.tenant_id=p_tenant AND x.site_id=p_site
  AND x.id=p_refund AND x.payment_purpose='security_deposit_refund' AND x.status='completed';
 SELECT * INTO STRICT g FROM public.financial_gl_entries x WHERE x.tenant_id=p_tenant AND x.site_id=p_site
  AND x.source_type='payment' AND x.source_id=p.id::text AND x.source_revision=1
  AND x.accounting_policy_version='subscriber-refundable-deposit-refund-candidate-v1';
 IF p.amount<=0 OR g.reverses_entry_id IS NOT NULL
  OR EXISTS(SELECT 1 FROM public.financial_gl_entries x WHERE x.reverses_entry_id=g.id)
  OR EXISTS(SELECT 1 FROM public.financial_deposit_receipt_corrections_cba x WHERE x.refund_payment_id=p.id)
 THEN RAISE EXCEPTION 'CBA_REFUND_RECOVERY_SOURCE_UNSUPPORTED' USING ERRCODE='22023'; END IF;
 INSERT INTO public.financial_deposit_refund_recoveries_cba(operation_id,tenant_id,site_id,refund_payment_id,
  original_gl_id,original_fingerprint,amount,requested_by,reason,recovery_reference)
 VALUES(p_operation,p_tenant,p_site,p.id,g.id,g.source_fingerprint,p.amount,p_maker,btrim(p_reason),btrim(p_reference));
 RETURN jsonb_build_object('operationId',p_operation,'status','pending_review','replayed',false);
END $request$;

CREATE FUNCTION public.powerhub_cba_deposit_refund_recovery_approve(
 p_tenant bigint,p_site bigint,p_operation uuid,p_checker bigint
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,public,pg_temp AS $approve$
DECLARE c public.financial_deposit_refund_recoveries_cba%ROWTYPE;
 p public.payments%ROWTYPE; m public.account_transactions%ROWTYPE; x record;
 original_post jsonb; recovery_post jsonb; period_key text; original_period text; v_payment bigint; v_entry bigint; was_replay boolean;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;
 IF public.powerhub_financial_gl_authorized_actor(p_tenant,p_site,p_checker) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CBA_REFUND_RECOVERY_APPROVER_DENIED' USING ERRCODE='42501'; END IF;
 SELECT * INTO STRICT c FROM public.financial_deposit_refund_recoveries_cba
 WHERE tenant_id=p_tenant AND site_id=p_site AND operation_id=p_operation;
 -- The original posted payment may belong to a closed/older period.
 -- post_source re-acquires that period even on exact replay. Acquire both
 -- periods chronologically BEFORE the site lock; never nest an older
 -- period acquisition behind the site gate. Match writer transaction time.
 period_key:=to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM');
 SELECT e.period INTO STRICT original_period FROM public.financial_gl_entries e
 WHERE e.id=c.original_gl_id AND e.tenant_id=p_tenant AND e.site_id=p_site
 AND e.source_type='payment' AND e.source_id=c.refund_payment_id::text AND e.source_revision=1;
 IF original_period IS NULL OR original_period>period_key
 OR to_char(clock_timestamp() AT TIME ZONE 'Asia/Gaza','YYYY-MM')<>period_key
 THEN RAISE EXCEPTION 'CBA_CORRECTION_PERIOD_SCOPE_CHANGED' USING ERRCODE='40001'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:'||p_tenant||':'||p_site||':'||original_period,0));
 IF original_period<>period_key THEN
  PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:'||p_tenant||':'||p_site||':'||period_key,0));
 END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:gl-site:'||p_tenant||':'||p_site,0));
 PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:cba-deposit-recovery:'||p_tenant||':'||p_site||':'||c.refund_payment_id,0));
 SELECT * INTO STRICT c FROM public.financial_deposit_refund_recoveries_cba
 WHERE tenant_id=p_tenant AND site_id=p_site AND operation_id=p_operation FOR UPDATE;
 IF c.requested_by=p_checker THEN RAISE EXCEPTION 'CBA_REFUND_RECOVERY_SELF_APPROVAL' USING ERRCODE='22023'; END IF;
 was_replay:=c.approved_by IS NOT NULL;
 IF was_replay AND c.approved_by IS DISTINCT FROM p_checker
 THEN RAISE EXCEPTION 'CBA_REFUND_RECOVERY_REPLAY_CONFLICT' USING ERRCODE='23505'; END IF;
 SELECT * INTO STRICT p FROM public.payments y WHERE y.tenant_id=p_tenant AND y.site_id=p_site
  AND y.id=c.refund_payment_id AND y.payment_purpose='security_deposit_refund' AND y.status='completed';
 SELECT * INTO STRICT m FROM public.account_transactions y WHERE y.tenant_id=p_tenant AND y.site_id=p_site
  AND y.related_payment_id=p.id AND y.transaction_type='withdrawal';
 IF p.amount IS DISTINCT FROM c.amount OR m.amount IS DISTINCT FROM c.amount
 OR NOT EXISTS(SELECT 1 FROM public.financial_gl_entries g WHERE g.id=c.original_gl_id
  AND g.tenant_id=p_tenant AND g.site_id=p_site AND g.source_fingerprint=c.original_fingerprint
  AND g.source_type='payment' AND g.source_id=p.id::text AND g.accounting_policy_version='subscriber-refundable-deposit-refund-candidate-v1')
 THEN RAISE EXCEPTION 'CBA_REFUND_RECOVERY_SOURCE_CHANGED' USING ERRCODE='23514'; END IF;
 IF was_replay THEN
  v_payment:=c.recovery_payment_id; v_entry:=c.recovery_gl_id;
 ELSE
  PERFORM pg_advisory_xact_lock(hashtextextended('security-deposit-receipt:'||p_operation::text,0));
  PERFORM 1 FROM public.subscribers s WHERE s.tenant_id=p_tenant AND s.site_id=p_site AND s.id=p.subscriber_id FOR UPDATE;
  IF NOT FOUND OR to_char(clock_timestamp() AT TIME ZONE 'Asia/Gaza','YYYY-MM')<>period_key
   OR EXISTS(SELECT 1 FROM public.financial_gl_entries g WHERE g.reverses_entry_id=c.original_gl_id)
   OR EXISTS(SELECT 1 FROM public.financial_deposit_receipt_corrections_cba y WHERE y.refund_payment_id=p.id)
  THEN RAISE EXCEPTION 'CBA_REFUND_RECOVERY_SOURCE_CHANGED' USING ERRCODE='40001'; END IF;
  -- Freeze the source date before the nested plan takes its own period
  -- lock. A stale or drifted source must not acquire an unreviewed period.
  PERFORM 1 FROM public.payments source_payment
   WHERE source_payment.id=c.refund_payment_id AND source_payment.tenant_id=p_tenant AND source_payment.site_id=p_site
    AND to_char(source_payment.paid_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')=original_period
   FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'CBA_CORRECTION_ORIGINAL_PERIOD_CHANGED' USING ERRCODE='40001'; END IF;
  -- Expense writers may already own this account while waiting for our
  -- period. Preserve both period guards but never wait back on their cash row.
  -- The nested writer checks the account normally and reuses this row lock.
  BEGIN
   PERFORM 1 FROM public.company_accounts a
    WHERE a.tenant_id=p_tenant AND a.id=m.account_id AND a.is_active=true
    FOR UPDATE NOWAIT;
   IF NOT FOUND THEN RAISE EXCEPTION 'COMPANY_ACCOUNT_NOT_FOUND' USING ERRCODE='P0001'; END IF;
  EXCEPTION WHEN lock_not_available THEN
   RAISE EXCEPTION 'CBA_DEPOSIT_APPROVAL_ACCOUNT_BUSY' USING ERRCODE='40001';
  END;
  original_post:=public.powerhub_financial_gl_post_source(p_tenant,p_site,'payment',p.id,p_checker);
  IF (original_post->>'alreadyPosted')::boolean IS DISTINCT FROM true
    OR (original_post->>'entryId')::bigint IS DISTINCT FROM c.original_gl_id
  THEN RAISE EXCEPTION 'CBA_REFUND_RECOVERY_ORIGINAL_GL_PROOF' USING ERRCODE='23514'; END IF;
  -- The checker attests actual recovered funds using the external reference.
  -- The existing receipt writer retains its normal authorization and period checks.
  SELECT * INTO STRICT x FROM public.powerhub_record_security_deposit_receipt(
   p_tenant,p_site,p_checker,p.subscriber_id,'CBA-DR-'||p_operation::text,c.amount,m.account_id,
   p.payment_method,c.recovery_reference,p_operation);
  IF x.replayed IS DISTINCT FROM false OR x.payment_id IS NULL
  THEN RAISE EXCEPTION 'CBA_REFUND_RECOVERY_RECEIPT_PROOF' USING ERRCODE='23514'; END IF;
  v_payment:=x.payment_id;
  recovery_post:=public.powerhub_financial_gl_post_source(p_tenant,p_site,'payment',v_payment,p_checker);
  IF recovery_post->>'status' IS DISTINCT FROM 'posted' OR (recovery_post->>'alreadyPosted')::boolean IS DISTINCT FROM false
  THEN RAISE EXCEPTION 'CBA_REFUND_RECOVERY_GL_POST' USING ERRCODE='23514'; END IF;
  v_entry:=(recovery_post->>'entryId')::bigint;
 END IF;
 IF NOT EXISTS(SELECT 1 FROM public.payments y WHERE y.id=v_payment AND y.tenant_id=p_tenant AND y.site_id=p_site
   AND y.subscriber_id=p.subscriber_id AND y.amount=c.amount AND y.payment_purpose='security_deposit'
   AND y.status='completed' AND y.client_operation_id=p_operation::text AND y.reference_no=c.recovery_reference)
 OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=p_tenant AND l.site_id=p_site AND l.payment_id=v_payment
   AND l.subscriber_id=p.subscriber_id AND l.balance_type='security_deposit' AND l.entry_type='receipt'
   AND l.direction='credit' AND l.amount=c.amount AND l.source_ledger_id IS NULL)<>1
 OR (SELECT count(*) FROM public.account_transactions y WHERE y.tenant_id=p_tenant AND y.site_id=p_site
   AND y.related_payment_id=v_payment AND y.account_id=m.account_id AND y.transaction_type='deposit' AND y.amount=c.amount)<>1
 OR NOT EXISTS(SELECT 1 FROM public.financial_gl_entries g WHERE g.id=v_entry AND g.tenant_id=p_tenant AND g.site_id=p_site
   AND g.source_type='payment' AND g.source_id=v_payment::text AND g.accounting_policy_version='subscriber-refundable-deposit-receipt-candidate-v1')
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=c.original_gl_id)<>2
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=v_entry)<>2
 OR EXISTS(SELECT 1 FROM public.financial_gl_lines a WHERE a.entry_id=c.original_gl_id AND NOT EXISTS(
   SELECT 1 FROM public.financial_gl_lines b WHERE b.entry_id=v_entry AND b.account_code=a.account_code
    AND b.side=CASE a.side WHEN 'debit' THEN 'credit' ELSE 'debit' END AND b.amount=a.amount))
 THEN RAISE EXCEPTION 'CBA_REFUND_RECOVERY_PROOF' USING ERRCODE='23514'; END IF;
 IF NOT was_replay THEN
  UPDATE public.financial_deposit_refund_recoveries_cba SET approved_by=p_checker,approved_at=clock_timestamp(),
   recovery_payment_id=v_payment,recovery_gl_id=v_entry WHERE operation_id=p_operation;
  INSERT INTO public.audit_logs(tenant_id,site_id,user_id,entity_type,entity_id,action,after_data)
  VALUES(p_tenant,p_site,p_checker,'subscriber_balance',p.id::text,'deposit_refund_recovered',
   jsonb_build_object('operationId',p_operation,'makerId',c.requested_by,'checkerId',p_checker,'reason',c.reason,
    'recoveryReference',c.recovery_reference,'originalGLId',c.original_gl_id,'recoveryPaymentId',v_payment,'recoveryGLId',v_entry));
 END IF;
 RETURN jsonb_build_object('operationId',p_operation,'status','recovered','recoveryPaymentId',v_payment,
  'recoveryGLEntryId',v_entry,'replayed',was_replay,'accountingCertification','NOT_CERTIFIED');
END $approve$;
REVOKE ALL ON FUNCTION public.powerhub_cba_deposit_refund_recovery_request(bigint,bigint,bigint,bigint,uuid,text,text),
 public.powerhub_cba_deposit_refund_recovery_approve(bigint,bigint,uuid,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_deposit_refund_recovery_request(bigint,bigint,bigint,bigint,uuid,text,text),
 public.powerhub_cba_deposit_refund_recovery_approve(bigint,bigint,uuid,bigint) TO service_role;

-- Noncash application corrections require an immutable, independently
-- reviewable request before any new invoice, receipt-lot or GL movement.
-- This candidate records intent only. No approval or execution is implied.
CREATE TABLE public.financial_deposit_application_corrections_cba (
 operation_id uuid PRIMARY KEY,
 tenant_id bigint NOT NULL, site_id bigint NOT NULL,
 adjustment_id bigint NOT NULL REFERENCES public.billing_adjustments(id),
 invoice_id bigint NOT NULL REFERENCES public.invoices(id),
 original_gl_id bigint NOT NULL,
 original_fingerprint text NOT NULL,
 amount numeric(14,2) NOT NULL CHECK(amount>0),
 source_snapshot jsonb NOT NULL,
 requested_by bigint NOT NULL REFERENCES public.users(id),
 reason text NOT NULL CHECK(length(btrim(reason)) BETWEEN 10 AND 500),
 requested_at timestamptz NOT NULL DEFAULT now(),
 UNIQUE(tenant_id,site_id,adjustment_id),
 FOREIGN KEY(original_gl_id,tenant_id,site_id) REFERENCES public.financial_gl_entries(id,tenant_id,site_id)
);
ALTER TABLE public.financial_deposit_application_corrections_cba ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.financial_deposit_application_corrections_cba FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT,INSERT ON public.financial_deposit_application_corrections_cba TO service_role;

CREATE FUNCTION public.powerhub_cba_deposit_application_correction_request(
 p_tenant bigint,p_site bigint,p_adjustment bigint,p_maker bigint,p_operation uuid,p_reason text
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,public,pg_temp AS $request$
DECLARE c public.financial_deposit_application_corrections_cba%ROWTYPE;
 b public.billing_adjustments%ROWTYPE; i public.invoices%ROWTYPE; g public.financial_gl_entries%ROWTYPE;
 plan jsonb; lots jsonb; snap jsonb; lot_amount numeric;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;
 IF p_operation IS NULL OR length(coalesce(btrim(p_reason),'')) NOT BETWEEN 10 AND 500
   OR public.powerhub_financial_gl_authorized_actor(p_tenant,p_site,p_maker) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CBA_APPLICATION_CORRECTION_REQUEST_DENIED' USING ERRCODE='42501'; END IF;
 PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:cba-application-correction:'||p_tenant||':'||p_site||':'||p_adjustment,0));
 SELECT * INTO c FROM public.financial_deposit_application_corrections_cba
 WHERE tenant_id=p_tenant AND site_id=p_site AND adjustment_id=p_adjustment;
 IF FOUND THEN
  IF c.operation_id IS DISTINCT FROM p_operation OR c.requested_by IS DISTINCT FROM p_maker
   OR c.reason IS DISTINCT FROM btrim(p_reason)
  THEN RAISE EXCEPTION 'CBA_APPLICATION_CORRECTION_REQUEST_CONFLICT' USING ERRCODE='23505'; END IF;
  RETURN jsonb_build_object('operationId',c.operation_id,'status',CASE WHEN EXISTS(
    SELECT 1 FROM public.financial_deposit_application_executions_cba ex WHERE ex.operation_id=c.operation_id)
    THEN 'corrected' ELSE 'pending_review' END,'replayed',true,'executionAuthorized',false);
 END IF;
 SELECT * INTO STRICT b FROM public.billing_adjustments x WHERE x.tenant_id=p_tenant AND x.site_id=p_site
  AND x.id=p_adjustment AND x.adjustment_type='security_deposit_applied' AND x.state='applied';
 SELECT * INTO STRICT i FROM public.invoices x WHERE x.tenant_id=p_tenant AND x.site_id=p_site
  AND x.id=b.invoice_id AND x.subscriber_id=b.subscriber_id;
 SELECT * INTO STRICT g FROM public.financial_gl_entries x WHERE x.tenant_id=p_tenant AND x.site_id=p_site
  AND x.source_type='deposit_application' AND x.source_id=b.id::text AND x.source_revision=1
  AND x.accounting_policy_version='subscriber-refundable-deposit-application-candidate-v1';
 plan:=public.powerhub_financial_gl_source_plan(p_tenant,p_site,'deposit_application',p_adjustment);
 SELECT coalesce(sum(l.amount),0),jsonb_agg(jsonb_build_object('allocation',to_jsonb(l),'receipt',to_jsonb(r)) ORDER BY l.id)
 INTO lot_amount,lots
 FROM public.subscriber_balance_ledger l JOIN public.subscriber_balance_ledger r ON r.id=l.source_ledger_id
 WHERE l.tenant_id=p_tenant AND l.site_id=p_site AND l.subscriber_id=b.subscriber_id AND l.invoice_id=b.invoice_id
  AND l.balance_type='security_deposit' AND l.entry_type='application' AND l.direction='debit'
  AND l.metadata->>'settlementOperationId'=b.metadata->>'operationId'
  AND r.tenant_id=l.tenant_id AND r.site_id=l.site_id AND r.subscriber_id=l.subscriber_id
  AND r.balance_type='security_deposit' AND r.entry_type='receipt' AND r.direction='credit';
 IF b.amount<=0 OR lot_amount IS DISTINCT FROM b.amount OR lots IS NULL
  OR plan->>'sourceFingerprint' IS DISTINCT FROM g.source_fingerprint
  OR g.reverses_entry_id IS NOT NULL OR EXISTS(SELECT 1 FROM public.financial_gl_entries x WHERE x.reverses_entry_id=g.id)
  OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=g.id)<>2
  OR NOT EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=g.id AND l.account_code='2260' AND l.side='debit' AND l.amount=b.amount)
  OR NOT EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=g.id AND l.account_code='1200' AND l.side='credit' AND l.amount=b.amount)
 THEN RAISE EXCEPTION 'CBA_APPLICATION_CORRECTION_SOURCE_UNVERIFIED' USING ERRCODE='23514'; END IF;
 snap:=jsonb_build_object('adjustment',to_jsonb(b),'invoice',to_jsonb(i),'originalGL',to_jsonb(g),'lots',lots);
 INSERT INTO public.financial_deposit_application_corrections_cba(operation_id,tenant_id,site_id,adjustment_id,
  invoice_id,original_gl_id,original_fingerprint,amount,source_snapshot,requested_by,reason)
 VALUES(p_operation,p_tenant,p_site,b.id,i.id,g.id,g.source_fingerprint,b.amount,snap,p_maker,btrim(p_reason));
 RETURN jsonb_build_object('operationId',p_operation,'status','pending_review','replayed',false,'executionAuthorized',false);
END $request$;
REVOKE ALL ON FUNCTION public.powerhub_cba_deposit_application_correction_request(bigint,bigint,bigint,bigint,uuid,text) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_deposit_application_correction_request(bigint,bigint,bigint,bigint,uuid,text) TO service_role;

-- Calculate a current, source-backed noncash correction plan for a separate
-- reviewer. This is not a posting function and does not authorize execution.
CREATE FUNCTION public.powerhub_cba_deposit_application_correction_preview(
 p_tenant bigint,p_site bigint,p_operation uuid,p_reviewer bigint
) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path=pg_catalog,public,pg_temp AS $preview$
DECLARE c public.financial_deposit_application_corrections_cba%ROWTYPE;
 b public.billing_adjustments%ROWTYPE; i public.invoices%ROWTYPE; g public.financial_gl_entries%ROWTYPE;
 lots jsonb; plan jsonb; amount_sum numeric; current_deposit numeric; period_key text;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;
 IF public.powerhub_financial_gl_authorized_actor(p_tenant,p_site,p_reviewer) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CBA_APPLICATION_PREVIEW_DENIED' USING ERRCODE='42501'; END IF;
 SELECT * INTO STRICT c FROM public.financial_deposit_application_corrections_cba
 WHERE tenant_id=p_tenant AND site_id=p_site AND operation_id=p_operation;
 IF c.requested_by=p_reviewer THEN RAISE EXCEPTION 'CBA_APPLICATION_PREVIEW_SELF_REVIEW' USING ERRCODE='22023'; END IF;
 SELECT * INTO STRICT b FROM public.billing_adjustments x WHERE x.id=c.adjustment_id AND x.tenant_id=p_tenant AND x.site_id=p_site;
 SELECT * INTO STRICT i FROM public.invoices x WHERE x.id=c.invoice_id AND x.tenant_id=p_tenant AND x.site_id=p_site AND x.subscriber_id=b.subscriber_id;
 SELECT * INTO STRICT g FROM public.financial_gl_entries x WHERE x.id=c.original_gl_id AND x.tenant_id=p_tenant AND x.site_id=p_site;
 SELECT coalesce(sum(l.amount),0),jsonb_agg(jsonb_build_object('allocation',to_jsonb(l),'receipt',to_jsonb(r)) ORDER BY l.id)
 INTO amount_sum,lots FROM public.subscriber_balance_ledger l JOIN public.subscriber_balance_ledger r ON r.id=l.source_ledger_id
 WHERE l.tenant_id=p_tenant AND l.site_id=p_site AND l.subscriber_id=b.subscriber_id AND l.invoice_id=b.invoice_id
  AND l.balance_type='security_deposit' AND l.entry_type='application' AND l.direction='debit'
  AND l.metadata->>'settlementOperationId'=b.metadata->>'operationId';
 IF c.source_snapshot IS DISTINCT FROM jsonb_build_object('adjustment',to_jsonb(b),'invoice',to_jsonb(i),'originalGL',to_jsonb(g),'lots',lots)
 OR c.amount IS DISTINCT FROM amount_sum OR b.amount IS DISTINCT FROM c.amount
 OR g.source_fingerprint IS DISTINCT FROM c.original_fingerprint
 OR EXISTS(SELECT 1 FROM public.financial_gl_entries x WHERE x.reverses_entry_id=g.id)
 THEN RAISE EXCEPTION 'CBA_APPLICATION_PREVIEW_STALE' USING ERRCODE='40001'; END IF;
 plan:=public.powerhub_financial_gl_source_plan(p_tenant,p_site,'deposit_application',c.adjustment_id);
 IF plan->>'sourceFingerprint' IS DISTINCT FROM c.original_fingerprint
 OR i.credit_applied_amount<c.amount OR i.balance_due+c.amount>i.total_amount
 OR i.status NOT IN ('issued','overdue','partially_paid','paid')
 THEN RAISE EXCEPTION 'CBA_APPLICATION_PREVIEW_UNVERIFIED' USING ERRCODE='22023'; END IF;
 SELECT s.security_deposit INTO STRICT current_deposit FROM public.powerhub_subscriber_balance_snapshot(p_tenant,p_site,b.subscriber_id) s;
 period_key:=to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM');
 IF current_deposit<0 OR EXISTS(SELECT 1 FROM public.financial_accrual_period_reviews x
   WHERE x.tenant_id=p_tenant AND x.site_id=p_site AND x.period=period_key AND x.status='locked')
 THEN RAISE EXCEPTION 'CBA_APPLICATION_PREVIEW_PERIOD_OR_BALANCE' USING ERRCODE='22023'; END IF;
 RETURN jsonb_build_object('operationId',p_operation,'status','preview_only','executionAuthorized',false,
  'accountingCertification','NOT_CERTIFIED','amount',c.amount,'period',period_key,
  'invoiceId',i.id,'subscriberId',b.subscriber_id,'originalGLId',g.id,
  'invoiceCreditBefore',i.credit_applied_amount,'invoiceCreditAfter',i.credit_applied_amount-c.amount,
  'receivableBefore',i.balance_due,'receivableAfter',i.balance_due+c.amount,
  'depositBefore',current_deposit,'depositAfter',current_deposit+c.amount,
  'cashDelta',0,'paymentDelta',0,'paymentCompletionEventDelta',0,
  'lotRestorations',(SELECT jsonb_agg(jsonb_build_object('allocationId',(j->'allocation'->>'id')::bigint,
     'receiptId',(j->'receipt'->>'id')::bigint,'amount',(j->'allocation'->>'amount')::numeric)
     ORDER BY (j->'allocation'->>'id')::bigint) FROM jsonb_array_elements(lots) j),
  'proposedLines',jsonb_build_array(jsonb_build_object('code','1200','side','debit','amount',c.amount),
    jsonb_build_object('code','2260','side','credit','amount',c.amount)));
END $preview$;
REVOKE ALL ON FUNCTION public.powerhub_cba_deposit_application_correction_preview(bigint,bigint,uuid,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_deposit_application_correction_preview(bigint,bigint,uuid,bigint) TO service_role;

-- A restored allocation must point to both the consumed debit and its
-- original receipt. A separate credit ledger row restores the balance,
-- without pretending that a cash receipt took place. Execution remains
-- disabled until the allocator and all historical GL reports use this proof.
CREATE TABLE public.financial_deposit_application_lot_restorations_cba (
 allocation_id bigint PRIMARY KEY REFERENCES public.subscriber_balance_ledger(id),
 receipt_id bigint NOT NULL REFERENCES public.subscriber_balance_ledger(id),
 correction_operation_id uuid NOT NULL REFERENCES public.financial_deposit_application_corrections_cba(operation_id),
 tenant_id bigint NOT NULL, site_id bigint NOT NULL, subscriber_id bigint NOT NULL,
 amount numeric(14,2) NOT NULL CHECK(amount>0),
 restoration_ledger_id bigint NOT NULL UNIQUE REFERENCES public.subscriber_balance_ledger(id),
 created_at timestamptz NOT NULL DEFAULT now(),
 CHECK(allocation_id<>receipt_id AND restoration_ledger_id<>allocation_id AND restoration_ledger_id<>receipt_id)
);
ALTER TABLE public.financial_deposit_application_lot_restorations_cba ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.financial_deposit_application_lot_restorations_cba FROM PUBLIC,anon,authenticated,service_role;
-- Read-only until a complete atomic execution contract is installed.
GRANT SELECT ON public.financial_deposit_application_lot_restorations_cba TO service_role;

CREATE FUNCTION public.powerhub_cba_deposit_receipt_lot_balance(
 p_tenant bigint,p_site bigint,p_subscriber bigint,p_receipt bigint,p_cutoff timestamptz
) RETURNS numeric LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path=pg_catalog,public,pg_temp AS $lot$
DECLARE receipt public.subscriber_balance_ledger%ROWTYPE; debits numeric; restored numeric;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;
 IF p_cutoff IS NULL THEN RAISE EXCEPTION 'CBA_LOT_CUTOFF_REQUIRED' USING ERRCODE='22023'; END IF;
 SELECT * INTO STRICT receipt FROM public.subscriber_balance_ledger l
 WHERE l.id=p_receipt AND l.tenant_id=p_tenant AND l.site_id=p_site AND l.subscriber_id=p_subscriber
  AND l.balance_type='security_deposit' AND l.entry_type='receipt' AND l.direction='credit'
  AND l.created_at<p_cutoff;
 SELECT coalesce(sum(l.amount),0) INTO debits FROM public.subscriber_balance_ledger l
 WHERE l.source_ledger_id=receipt.id AND l.tenant_id=p_tenant AND l.site_id=p_site
  AND l.subscriber_id=p_subscriber AND l.balance_type='security_deposit'
  AND l.entry_type IN ('refund','application') AND l.direction='debit' AND l.created_at<p_cutoff;
 IF EXISTS(SELECT 1 FROM public.subscriber_balance_ledger l WHERE l.source_ledger_id=receipt.id
   AND l.created_at<p_cutoff AND (l.tenant_id IS DISTINCT FROM p_tenant OR l.site_id IS DISTINCT FROM p_site
    OR l.subscriber_id IS DISTINCT FROM p_subscriber OR l.balance_type IS DISTINCT FROM 'security_deposit'
    OR l.entry_type NOT IN ('refund','application') OR l.direction IS DISTINCT FROM 'debit' OR l.created_at<receipt.created_at))
 THEN RAISE EXCEPTION 'CBA_LOT_ALLOCATION_INVALID' USING ERRCODE='23514'; END IF;
 IF EXISTS(SELECT 1 FROM public.financial_deposit_application_lot_restorations_cba x
   JOIN public.subscriber_balance_ledger a ON a.id=x.allocation_id
   JOIN public.subscriber_balance_ledger l ON l.id=x.restoration_ledger_id
   JOIN public.financial_deposit_application_corrections_cba c ON c.operation_id=x.correction_operation_id
   LEFT JOIN public.financial_deposit_application_executions_cba ex ON ex.operation_id=c.operation_id
   WHERE x.receipt_id=receipt.id AND x.created_at<p_cutoff AND
    (ex.operation_id IS NULL OR ex.approved_by=c.requested_by OR ex.approved_at IS DISTINCT FROM x.created_at
     OR ex.period IS DISTINCT FROM to_char(x.created_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')
     OR x.tenant_id IS DISTINCT FROM p_tenant OR x.site_id IS DISTINCT FROM p_site OR x.subscriber_id IS DISTINCT FROM p_subscriber
     OR a.tenant_id IS DISTINCT FROM p_tenant OR a.site_id IS DISTINCT FROM p_site OR a.subscriber_id IS DISTINCT FROM p_subscriber
     OR a.balance_type IS DISTINCT FROM 'security_deposit' OR a.entry_type IS DISTINCT FROM 'application'
     OR a.direction IS DISTINCT FROM 'debit' OR a.source_ledger_id IS DISTINCT FROM receipt.id OR a.amount IS DISTINCT FROM x.amount
     OR c.tenant_id IS DISTINCT FROM p_tenant OR c.site_id IS DISTINCT FROM p_site OR c.invoice_id IS DISTINCT FROM a.invoice_id
     OR NOT EXISTS(SELECT 1 FROM jsonb_array_elements(c.source_snapshot->'lots') j
       WHERE (j->'allocation'->>'id')::bigint=a.id AND (j->'receipt'->>'id')::bigint=receipt.id
         AND (j->'allocation'->>'amount')::numeric=x.amount)
     OR l.tenant_id IS DISTINCT FROM p_tenant OR l.site_id IS DISTINCT FROM p_site OR l.subscriber_id IS DISTINCT FROM p_subscriber
     OR l.balance_type IS DISTINCT FROM 'security_deposit' OR l.entry_type IS DISTINCT FROM 'reversal'
     OR l.direction IS DISTINCT FROM 'credit' OR l.amount IS DISTINCT FROM x.amount OR l.payment_id IS NOT NULL
     OR l.source_ledger_id IS NOT NULL OR l.invoice_id IS NOT NULL
     OR l.metadata->>'correctionOperationId' IS DISTINCT FROM x.correction_operation_id::text
     OR l.metadata->>'allocationId' IS DISTINCT FROM x.allocation_id::text
     OR l.metadata->>'receiptId' IS DISTINCT FROM receipt.id::text
     OR a.created_at>l.created_at OR l.created_at IS DISTINCT FROM x.created_at))
 THEN RAISE EXCEPTION 'CBA_LOT_RESTORATION_INVALID' USING ERRCODE='23514'; END IF;
 SELECT coalesce(sum(x.amount),0) INTO restored FROM public.financial_deposit_application_lot_restorations_cba x
 WHERE x.receipt_id=receipt.id AND x.created_at<p_cutoff;
 IF restored>debits OR receipt.amount-debits+restored<0 OR receipt.amount-debits+restored>receipt.amount
 THEN RAISE EXCEPTION 'CBA_LOT_BALANCE_INVALID' USING ERRCODE='23514'; END IF;
 RETURN receipt.amount-debits+restored;
END $lot$;
REVOKE ALL ON FUNCTION public.powerhub_cba_deposit_receipt_lot_balance(bigint,bigint,bigint,bigint,timestamptz) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_deposit_receipt_lot_balance(bigint,bigint,bigint,bigint,timestamptz) TO service_role;

-- Disposable-only execution. Separate immutable approval evidence from the
-- request; no cash/payment records are created. A post or report failure rolls
-- the entire correction back, including restored lots and invoice changes.
CREATE TABLE public.financial_deposit_application_executions_cba (
 operation_id uuid PRIMARY KEY REFERENCES public.financial_deposit_application_corrections_cba(operation_id),
 approved_by bigint NOT NULL REFERENCES public.users(id),
 approved_at timestamptz NOT NULL,
 period text NOT NULL CHECK(period ~ '^[0-9]{4}-(0[1-9]|1[0-2])$')
);
ALTER TABLE public.financial_deposit_application_executions_cba ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.financial_deposit_application_executions_cba FROM PUBLIC,anon,authenticated,service_role;
GRANT SELECT,INSERT ON public.financial_deposit_application_executions_cba TO service_role;
GRANT INSERT ON public.financial_deposit_application_lot_restorations_cba TO service_role;

CREATE FUNCTION public.powerhub_cba_deposit_application_correction_approve(
 p_tenant bigint,p_site bigint,p_operation uuid,p_checker bigint
) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER
SET search_path=pg_catalog,public,pg_temp AS $approve$
DECLARE c public.financial_deposit_application_corrections_cba%ROWTYPE;
 x public.financial_deposit_application_executions_cba%ROWTYPE;
 i public.invoices%ROWTYPE; preview jsonb; posted jsonb; report jsonb; j jsonb;
 period_key text; at_time timestamptz; credit_id bigint; subscriber bigint;
 v_entry bigint; was_replay boolean; old_cash bigint; old_payments bigint; old_events bigint;
 new_due numeric; new_credit numeric; balance_after numeric;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;
 IF public.powerhub_financial_gl_authorized_actor(p_tenant,p_site,p_checker) IS DISTINCT FROM true
 THEN RAISE EXCEPTION 'CBA_APPLICATION_APPROVE_DENIED' USING ERRCODE='42501'; END IF;
 SELECT * INTO STRICT c FROM public.financial_deposit_application_corrections_cba
 WHERE tenant_id=p_tenant AND site_id=p_site AND operation_id=p_operation;
 IF c.requested_by=p_checker THEN RAISE EXCEPTION 'CBA_APPLICATION_PREVIEW_SELF_REVIEW' USING ERRCODE='22023'; END IF;
 SELECT * INTO x FROM public.financial_deposit_application_executions_cba WHERE operation_id=p_operation;
 period_key:=CASE WHEN FOUND THEN x.period ELSE to_char(clock_timestamp() AT TIME ZONE 'Asia/Gaza','YYYY-MM') END;
 PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:accrual-period:'||p_tenant||':'||p_site||':'||period_key,0));
 PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:gl-site:'||p_tenant||':'||p_site,0));
 PERFORM pg_advisory_xact_lock(hashtextextended('powerhub:cba-application-correction:'||p_tenant||':'||p_site||':'||c.adjustment_id,0));
 SELECT * INTO STRICT c FROM public.financial_deposit_application_corrections_cba
 WHERE tenant_id=p_tenant AND site_id=p_site AND operation_id=p_operation;
 SELECT * INTO x FROM public.financial_deposit_application_executions_cba WHERE operation_id=p_operation;
 was_replay:=FOUND;
 IF was_replay THEN
  IF x.approved_by IS DISTINCT FROM p_checker THEN RAISE EXCEPTION 'CBA_APPLICATION_APPROVAL_REPLAY_CONFLICT' USING ERRCODE='23505'; END IF;
 ELSE
  subscriber:=(c.source_snapshot->'invoice'->>'subscriber_id')::bigint;
  PERFORM 1 FROM public.subscribers s WHERE s.id=subscriber AND s.tenant_id=p_tenant AND s.site_id=p_site FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'CBA_APPLICATION_SUBSCRIBER_MISSING'; END IF;
  SELECT * INTO STRICT i FROM public.invoices iv WHERE iv.id=c.invoice_id AND iv.tenant_id=p_tenant AND iv.site_id=p_site AND iv.subscriber_id=subscriber FOR UPDATE;
  preview:=public.powerhub_cba_deposit_application_correction_preview(p_tenant,p_site,p_operation,p_checker);
  -- A single currently effective application may follow any number of
  -- independently proven historical reversals. Never erase historical rows.
  IF (preview->>'period') IS DISTINCT FROM period_key
   OR i.credit_applied_amount IS DISTINCT FROM c.amount
   OR (SELECT count(*) FROM public.billing_adjustments b WHERE b.tenant_id=p_tenant AND b.site_id=p_site
       AND b.invoice_id=i.id AND b.adjustment_type='security_deposit_applied' AND b.state='applied'
       AND NOT EXISTS(SELECT 1 FROM public.financial_deposit_application_corrections_cba h
         JOIN public.financial_deposit_application_executions_cba ex ON ex.operation_id=h.operation_id
         JOIN public.financial_gl_entries e ON e.tenant_id=h.tenant_id AND e.site_id=h.site_id
           AND e.source_type='deposit_application_reversal' AND e.source_id=h.adjustment_id::text
           AND e.reverses_entry_id=h.original_gl_id
         WHERE h.tenant_id=b.tenant_id AND h.site_id=b.site_id AND h.adjustment_id=b.id
           AND h.invoice_id=b.invoice_id AND h.amount=b.amount
           AND public.powerhub_financial_gl_reversal_source_proof(h.tenant_id,h.site_id,h.original_gl_id,e.id)='SOURCE_BACKED_REVERSAL_VALID'))<>1
   OR EXISTS(SELECT 1 FROM public.financial_deposit_application_lot_restorations_cba l WHERE l.correction_operation_id=p_operation)
  THEN RAISE EXCEPTION 'CBA_APPLICATION_APPROVAL_SCOPE_UNSUPPORTED' USING ERRCODE='22023'; END IF;
  new_due:=(preview->>'receivableAfter')::numeric; new_credit:=(preview->>'invoiceCreditAfter')::numeric;
  SELECT count(*) INTO old_cash FROM public.account_transactions t WHERE t.tenant_id=p_tenant AND t.site_id=p_site;
  SELECT count(*) INTO old_payments FROM public.payments p WHERE p.tenant_id=p_tenant AND p.site_id=p_site;
  SELECT count(*) INTO old_events FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=p_tenant AND e.site_id=p_site;
  at_time:=clock_timestamp();
  IF to_char(at_time AT TIME ZONE 'Asia/Gaza','YYYY-MM')<>period_key THEN RAISE EXCEPTION 'CBA_APPLICATION_PERIOD_CHANGED' USING ERRCODE='40001'; END IF;
  INSERT INTO public.financial_deposit_application_executions_cba(operation_id,approved_by,approved_at,period)
  VALUES(p_operation,p_checker,at_time,period_key);
  FOR j IN SELECT value FROM jsonb_array_elements(preview->'lotRestorations') ORDER BY (value->>'allocationId')::bigint LOOP
   INSERT INTO public.subscriber_balance_ledger(tenant_id,site_id,subscriber_id,balance_type,entry_type,direction,amount,
    idempotency_key,created_by_user_id,metadata,created_at)
   VALUES(p_tenant,p_site,subscriber,'security_deposit','reversal','credit',(j->>'amount')::numeric,
    'cba-application-restoration:'||p_operation::text||':'||(j->>'allocationId'),p_checker,
    jsonb_build_object('correctionOperationId',p_operation,'allocationId',(j->>'allocationId')::bigint,'receiptId',(j->>'receiptId')::bigint),at_time)
   RETURNING id INTO credit_id;
   INSERT INTO public.financial_deposit_application_lot_restorations_cba(allocation_id,receipt_id,correction_operation_id,
    tenant_id,site_id,subscriber_id,amount,restoration_ledger_id,created_at)
   VALUES((j->>'allocationId')::bigint,(j->>'receiptId')::bigint,p_operation,p_tenant,p_site,subscriber,(j->>'amount')::numeric,credit_id,at_time);
   PERFORM public.powerhub_cba_deposit_receipt_lot_balance(p_tenant,p_site,subscriber,(j->>'receiptId')::bigint,'infinity'::timestamptz);
  END LOOP;
  UPDATE public.invoices SET credit_applied_amount=new_credit,balance_due=new_due,
   status=CASE WHEN new_due=0 THEN 'paid' WHEN coalesce(paid_amount,0)+new_credit>0 THEN 'partially_paid'
    WHEN due_date<now() THEN 'overdue' ELSE 'issued' END,updated_at=now()
   WHERE id=i.id AND tenant_id=p_tenant AND site_id=p_site AND subscriber_id=subscriber;
  INSERT INTO public.invoice_lines(tenant_id,invoice_id,line_type,description,quantity,unit_price,amount,display_order)
   VALUES(p_tenant,i.id,'other','عكس تسوية تأمين المشترك',1,c.amount,c.amount,
    coalesce((SELECT max(l.display_order)+1 FROM public.invoice_lines l WHERE l.tenant_id=p_tenant AND l.invoice_id=i.id),1));
  INSERT INTO public.audit_logs(tenant_id,site_id,user_id,entity_type,entity_id,action,before_data,after_data,metadata)
   VALUES(p_tenant,p_site,p_checker,'invoice',i.id::text,'deposit_application_corrected',
    jsonb_build_object('balanceDue',i.balance_due,'creditAppliedAmount',i.credit_applied_amount),
    jsonb_build_object('balanceDue',new_due,'creditAppliedAmount',new_credit),
    jsonb_build_object('operationId',p_operation,'originalAdjustmentId',c.adjustment_id,'makerId',c.requested_by,'reason',c.reason));
  SELECT q.security_deposit INTO STRICT balance_after FROM public.powerhub_subscriber_balance_snapshot(p_tenant,p_site,subscriber) q;
  IF balance_after IS DISTINCT FROM (preview->>'depositAfter')::numeric
   OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=p_tenant AND t.site_id=p_site)<>old_cash
   OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=p_tenant AND p.site_id=p_site)<>old_payments
   OR (SELECT count(*) FROM public.powerhub_payment_completion_events_v2 e WHERE e.tenant_id=p_tenant AND e.site_id=p_site)<>old_events
  THEN RAISE EXCEPTION 'CBA_APPLICATION_OPERATIONAL_RECONCILIATION' USING ERRCODE='23514'; END IF;
 END IF;
 posted:=public.powerhub_financial_gl_post_source(p_tenant,p_site,'deposit_application_reversal',c.adjustment_id,p_checker);
 v_entry:=(posted->>'entryId')::bigint;
 IF posted->>'status' IS DISTINCT FROM 'posted' OR (posted->>'alreadyPosted')::boolean IS DISTINCT FROM was_replay
 OR NOT EXISTS(SELECT 1 FROM public.financial_gl_entries e WHERE e.id=v_entry AND e.tenant_id=p_tenant AND e.site_id=p_site AND e.reverses_entry_id=c.original_gl_id)
 THEN RAISE EXCEPTION 'CBA_APPLICATION_REVERSAL_GL_PROOF' USING ERRCODE='23514'; END IF;
 IF NOT was_replay THEN
  report:=public.powerhub_financial_gl_subledger_reconciliation(p_tenant,p_site,period_key);
  IF (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
  THEN RAISE EXCEPTION 'CBA_APPLICATION_REVERSAL_REPORT_MISMATCH' USING ERRCODE='23514'; END IF;
 END IF;
 RETURN jsonb_build_object('operationId',p_operation,'status','corrected','replayed',was_replay,
  'glEntryId',v_entry,'amount',c.amount,'accountingCertification','NOT_CERTIFIED');
END $approve$;
REVOKE ALL ON FUNCTION public.powerhub_cba_deposit_application_correction_approve(bigint,bigint,uuid,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_deposit_application_correction_approve(bigint,bigint,uuid,bigint) TO service_role;

-- Canonical immutable evidence for posting and replay of the noncash reversal.
CREATE FUNCTION public.powerhub_cba_deposit_application_reversal_payload(
 p_tenant bigint,p_site bigint,p_adjustment bigint
) RETURNS jsonb LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path=pg_catalog,public,pg_temp AS $payload$
DECLARE c public.financial_deposit_application_corrections_cba%ROWTYPE;
 x public.financial_deposit_application_executions_cba%ROWTYPE;
 g public.financial_gl_entries%ROWTYPE; restorations jsonb; amount_sum numeric; n bigint; j record;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'CBA_DISPOSABLE_ONLY'; END IF;
 SELECT * INTO c FROM public.financial_deposit_application_corrections_cba
 WHERE tenant_id=p_tenant AND site_id=p_site AND adjustment_id=p_adjustment;
 IF NOT FOUND THEN RAISE EXCEPTION 'CBA_APPLICATION_REVERSAL_REQUEST_MISSING' USING ERRCODE='22023'; END IF;
 SELECT * INTO x FROM public.financial_deposit_application_executions_cba WHERE operation_id=c.operation_id;
 IF NOT FOUND OR x.approved_by=c.requested_by OR x.approved_at<c.requested_at
 OR x.period IS DISTINCT FROM to_char(x.approved_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')
 THEN RAISE EXCEPTION 'CBA_APPLICATION_REVERSAL_APPROVAL_INVALID' USING ERRCODE='22023'; END IF;
 SELECT * INTO g FROM public.financial_gl_entries e WHERE e.id=c.original_gl_id AND e.tenant_id=p_tenant AND e.site_id=p_site;
 IF NOT FOUND OR g.source_type<>'deposit_application' OR g.source_id<>p_adjustment::text
 OR g.accounting_policy_version<>'subscriber-refundable-deposit-application-candidate-v1'
 OR g.source_fingerprint IS DISTINCT FROM c.original_fingerprint OR g.reverses_entry_id IS NOT NULL OR x.period<g.period
 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=g.id)<>2
 OR NOT EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=g.id AND l.account_code='2260' AND l.side='debit' AND l.amount=c.amount)
 OR NOT EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=g.id AND l.account_code='1200' AND l.side='credit' AND l.amount=c.amount)
 THEN RAISE EXCEPTION 'CBA_APPLICATION_REVERSAL_ORIGINAL_INVALID' USING ERRCODE='23514'; END IF;
 SELECT count(*),coalesce(sum(l.amount),0),jsonb_agg(to_jsonb(l) ORDER BY l.allocation_id)
 INTO n,amount_sum,restorations FROM public.financial_deposit_application_lot_restorations_cba l
 WHERE l.correction_operation_id=c.operation_id;
 IF n<>jsonb_array_length(c.source_snapshot->'lots') OR amount_sum IS DISTINCT FROM c.amount
 OR EXISTS(SELECT 1 FROM public.financial_deposit_application_lot_restorations_cba l WHERE l.correction_operation_id=c.operation_id
  AND (l.tenant_id IS DISTINCT FROM p_tenant OR l.site_id IS DISTINCT FROM p_site OR l.subscriber_id IS DISTINCT FROM (c.source_snapshot->'invoice'->>'subscriber_id')::bigint
    OR l.created_at IS DISTINCT FROM x.approved_at))
 THEN RAISE EXCEPTION 'CBA_APPLICATION_REVERSAL_RESTORATION_MISMATCH' USING ERRCODE='23514'; END IF;
 FOR j IN SELECT l.receipt_id,l.subscriber_id FROM public.financial_deposit_application_lot_restorations_cba l
  WHERE l.correction_operation_id=c.operation_id LOOP
  PERFORM public.powerhub_cba_deposit_receipt_lot_balance(p_tenant,p_site,j.subscriber_id,j.receipt_id,'infinity'::timestamptz);
 END LOOP;
 RETURN jsonb_build_object('request',to_jsonb(c),'execution',to_jsonb(x),'restorations',restorations);
END $payload$;
REVOKE ALL ON FUNCTION public.powerhub_cba_deposit_application_reversal_payload(bigint,bigint,bigint) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_deposit_application_reversal_payload(bigint,bigint,bigint) TO service_role;

-- Reports must return a blocked state rather than throw on an invalid lot.
CREATE FUNCTION public.powerhub_cba_deposit_receipt_lot_valid(
 p_tenant bigint,p_site bigint,p_subscriber bigint,p_receipt bigint,p_cutoff timestamptz
) RETURNS boolean LANGUAGE plpgsql STABLE SECURITY INVOKER
SET search_path=pg_catalog,public,pg_temp AS $valid$
BEGIN
 RETURN public.powerhub_cba_deposit_receipt_lot_balance(p_tenant,p_site,p_subscriber,p_receipt,p_cutoff)>=0;
EXCEPTION WHEN SQLSTATE '23514' OR SQLSTATE '22023' OR SQLSTATE 'P0002' OR SQLSTATE 'P0003' THEN RETURN false;
END $valid$;
REVOKE ALL ON FUNCTION public.powerhub_cba_deposit_receipt_lot_valid(bigint,bigint,bigint,bigint,timestamptz) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_cba_deposit_receipt_lot_valid(bigint,bigint,bigint,bigint,timestamptz) TO service_role;

-- A1: document-level audit must not classify refundable deposits as invoice
-- collections. Preserve original routine identity, ACL, scope, and certification.
DO $document_gate$
DECLARE fn oid:=to_regprocedure('public.powerhub_financial_gl_subledger_document_audit(bigint,bigint,text)');
 original text; expected text; before_meta jsonb; after_meta jsonb; i integer;
 anchors text[]:=ARRAY[
  $a$   AND e.source_type IN ('invoice','payment','supplier_ledger','stock_movement')$a$,
  $a$   coalesce(sum(l.amount) FILTER (WHERE l.account_code='5100' AND l.side='debit'),0) cost_debit$a$,
  $a$    i.total_amount::numeric extra_1,0::numeric extra_2,$a$,
  $a$    coalesce(p.subscriber_credit_amount,0),$a$,
  $a$    l.debit_amount,l.credit_amount,$a$,
  $a$    0::numeric,
    CASE WHEN m.total_cost_amount$a$,
  $a$   AND (m.operation_key IS NULL OR m.operation_key NOT LIKE 'trf:%')
 ),
 checked AS ($a$,
  $a$    WHEN 'payment' THEN g.cash_debit$a$,
  $a$    WHEN s.source_type='payment' AND
      (g.cash_debit<>s.expected_amount$a$,
  $a$  OR (e.source_type='supplier_ledger' AND NOT EXISTS$a$
 ];
 replacements text[]:=ARRAY[
  $a$   AND e.source_type IN ('invoice','payment','supplier_ledger','stock_movement','deposit_application','deposit_application_reversal')$a$,
  $a$   coalesce(sum(l.amount) FILTER (WHERE l.account_code='5100' AND l.side='debit'),0) cost_debit,
   coalesce(sum(l.amount) FILTER (WHERE l.account_code='2260' AND l.side='debit'),0) deposit_debit,
   coalesce(sum(l.amount) FILTER (WHERE l.account_code='2260' AND l.side='credit'),0) deposit_credit$a$,
  $a$    i.total_amount::numeric extra_1,0::numeric extra_2,NULL::text payment_purpose,$a$,
  $a$    coalesce(p.subscriber_credit_amount,0),p.payment_purpose,$a$,
  $a$    l.debit_amount,l.credit_amount,NULL::text,$a$,
  $a$    0::numeric,NULL::text,
    CASE WHEN m.total_cost_amount$a$,
  $a$   AND (m.operation_key IS NULL OR m.operation_key NOT LIKE 'trf:%')
  UNION ALL
  SELECT 'deposit_application',b.id::text,b.amount,0::numeric,0::numeric,NULL::text,
   CASE WHEN b.state<>'applied' THEN 'DEPOSIT_APPLICATION_STATE_REVIEW' ELSE NULL END
  FROM public.billing_adjustments b
  WHERE b.tenant_id=p_tenant_id AND b.site_id=p_site_id AND b.adjustment_type='security_deposit_applied'
   AND b.created_at<v_cutoff
  UNION ALL
  SELECT 'deposit_application_reversal',c.adjustment_id::text,c.amount,0::numeric,0::numeric,NULL::text,
   CASE WHEN x.approved_by=c.requested_by THEN 'DEPOSIT_REVERSAL_REVIEW' ELSE NULL END
  FROM public.financial_deposit_application_corrections_cba c
  JOIN public.financial_deposit_application_executions_cba x ON x.operation_id=c.operation_id
  WHERE c.tenant_id=p_tenant_id AND c.site_id=p_site_id AND x.approved_at<v_cutoff
 ),
 checked AS ($a$,
  $a$    WHEN 'payment' THEN CASE WHEN s.payment_purpose='security_deposit_refund' THEN g.deposit_debit ELSE g.cash_debit END
    WHEN 'deposit_application' THEN g.deposit_debit
    WHEN 'deposit_application_reversal' THEN g.ar_debit$a$,
  $a$    WHEN s.source_type='payment' AND s.payment_purpose IN ('security_deposit','security_deposit_refund') THEN
      CASE WHEN g.line_count=2 AND s.extra_1=0 AND s.extra_2=0
       AND EXISTS (
        SELECT 1 FROM public.payments p
        JOIN public.account_transactions t ON t.tenant_id=p.tenant_id AND t.site_id=p.site_id AND t.related_payment_id=p.id
        JOIN public.company_accounts ca ON ca.tenant_id=t.tenant_id AND ca.id=t.account_id
        JOIN public.financial_gl_entries e ON e.id=g.entry_id AND e.tenant_id=p.tenant_id AND e.site_id=p.site_id
        WHERE p.tenant_id=p_tenant_id AND p.site_id=p_site_id AND p.id::text=s.source_id
         AND p.status='completed' AND p.invoice_id IS NULL AND p.amount=t.amount
         AND p.payment_purpose=s.payment_purpose AND t.occurred_at<v_cutoff
         AND t.related_expense_id IS NULL AND t.related_supplier_payment_id IS NULL AND t.related_supplier_return_id IS NULL
         AND ca.account_type IN ('cash','jawwal_pay','palpay','bank_of_palestine','other')
         AND t.transaction_type=CASE WHEN s.payment_purpose='security_deposit' THEN 'deposit' ELSE 'withdrawal' END
         AND e.source_revision=1
         AND e.accounting_policy_version=CASE WHEN s.payment_purpose='security_deposit' THEN 'subscriber-refundable-deposit-receipt-candidate-v1' ELSE 'subscriber-refundable-deposit-refund-candidate-v1' END
         AND (SELECT count(*) FROM public.account_transactions y WHERE y.tenant_id=p.tenant_id AND y.related_payment_id=p.id)=1
         AND EXISTS (SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=e.id AND l.tenant_id=p.tenant_id AND l.site_id=p.site_id
           AND l.account_code=CASE WHEN ca.account_type='cash' THEN '1010' ELSE '1020' END
           AND l.side=CASE WHEN s.payment_purpose='security_deposit' THEN 'debit' ELSE 'credit' END AND l.amount=p.amount)
         AND EXISTS (SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=e.id AND l.tenant_id=p.tenant_id AND l.site_id=p.site_id
           AND l.account_code='2260' AND l.side=CASE WHEN s.payment_purpose='security_deposit' THEN 'credit' ELSE 'debit' END AND l.amount=p.amount)
         AND p.amount=(SELECT sum(l.amount) FROM public.subscriber_balance_ledger l
           WHERE l.tenant_id=p.tenant_id AND l.site_id=p.site_id AND l.subscriber_id=p.subscriber_id AND l.payment_id=p.id
            AND l.balance_type='security_deposit' AND l.created_at<v_cutoff
            AND l.entry_type=CASE WHEN s.payment_purpose='security_deposit' THEN 'receipt' ELSE 'refund' END
            AND l.direction=CASE WHEN s.payment_purpose='security_deposit' THEN 'credit' ELSE 'debit' END)
       ) THEN 'MATCHED' ELSE 'DEPOSIT_PAYMENT_DOCUMENT_MISMATCH' END
    WHEN s.source_type='deposit_application' THEN
      CASE WHEN g.line_count=2 AND g.deposit_debit=s.expected_amount AND g.ar_credit=s.expected_amount
       AND EXISTS (SELECT 1 FROM public.billing_adjustments b JOIN public.financial_gl_entries e ON e.id=g.entry_id AND e.tenant_id=b.tenant_id AND e.site_id=b.site_id
        WHERE b.tenant_id=p_tenant_id AND b.site_id=p_site_id AND b.id::text=s.source_id
         AND e.source_revision=1 AND e.accounting_policy_version='subscriber-refundable-deposit-application-candidate-v1'
         AND b.amount=(SELECT sum(l.amount) FROM public.subscriber_balance_ledger l
          WHERE l.tenant_id=b.tenant_id AND l.site_id=b.site_id AND l.subscriber_id=b.subscriber_id AND l.invoice_id=b.invoice_id
           AND l.balance_type='security_deposit' AND l.entry_type='application' AND l.direction='debit'
           AND l.created_at<v_cutoff AND l.metadata->>'settlementOperationId'=b.metadata->>'operationId'))
       THEN 'MATCHED' ELSE 'DEPOSIT_APPLICATION_DOCUMENT_MISMATCH' END
    WHEN s.source_type='deposit_application_reversal' THEN
      CASE WHEN g.line_count=2 AND g.ar_debit=s.expected_amount AND g.deposit_credit=s.expected_amount
       AND EXISTS (SELECT 1 FROM public.financial_deposit_application_corrections_cba c
        JOIN public.financial_deposit_application_executions_cba x ON x.operation_id=c.operation_id
        JOIN public.financial_gl_entries e ON e.id=g.entry_id AND e.tenant_id=c.tenant_id AND e.site_id=c.site_id
        WHERE c.tenant_id=p_tenant_id AND c.site_id=p_site_id AND c.adjustment_id::text=s.source_id
         AND e.source_revision=1 AND e.period=x.period AND e.reverses_entry_id=c.original_gl_id
         AND x.approved_at<v_cutoff AND x.approved_by<>c.requested_by
         AND public.powerhub_financial_gl_reversal_source_proof(c.tenant_id,c.site_id,c.original_gl_id,e.id)='SOURCE_BACKED_REVERSAL_VALID')
       THEN 'MATCHED' ELSE 'DEPOSIT_REVERSAL_DOCUMENT_MISMATCH' END
    WHEN s.source_type='payment' AND
      (g.cash_debit<>s.expected_amount$a$,
  $a$  OR (e.source_type='deposit_application' AND NOT EXISTS
    (SELECT 1 FROM public.billing_adjustments b WHERE b.tenant_id=e.tenant_id AND b.site_id=e.site_id
      AND b.id::text=e.source_id AND b.adjustment_type='security_deposit_applied' AND b.created_at<v_cutoff))
  OR (e.source_type='deposit_application_reversal' AND NOT EXISTS
    (SELECT 1 FROM public.financial_deposit_application_corrections_cba c
      JOIN public.financial_deposit_application_executions_cba x ON x.operation_id=c.operation_id
      WHERE c.tenant_id=e.tenant_id AND c.site_id=e.site_id AND c.adjustment_id::text=e.source_id AND x.approved_at<v_cutoff))
  OR (e.source_type='supplier_ledger' AND NOT EXISTS$a$
 ];
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres' OR fn IS NULL
 THEN RAISE EXCEPTION 'CB_A_DOCUMENT_GATE_DISPOSABLE_ONLY'; END IF;
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_meta,original FROM pg_proc p WHERE p.oid=fn;
 expected:=original;
 FOR i IN 1..array_length(anchors,1) LOOP
  IF length(expected)-length(replace(expected,anchors[i],''))<>length(anchors[i])
  THEN RAISE EXCEPTION 'CB_A_DOCUMENT_AUDIT_ANCHOR_DRIFT %',i; END IF;
  expected:=replace(expected,anchors[i],replacements[i]);
 END LOOP;
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_meta FROM pg_proc p WHERE p.oid=fn;
 IF after_meta IS DISTINCT FROM before_meta OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_DOCUMENT_AUDIT_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_DOCUMENT_AUDIT_INSTALL_PASS; distinct receipt/refund/application/reversal; certification unchanged';
END $document_gate$;
COMMIT;
