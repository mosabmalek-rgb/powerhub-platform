-- A1: independent non-mutating accounting acceptance at the committed fixture.
-- The policy proposal is not a human accounting certificate or rollout permission.
-- Source-plan fingerprints acquire FOR SHARE on their sources. PostgreSQL
-- forbids that in READ ONLY even though no application rows are changed.
-- Use one repeatable-read snapshot, verify zero application DML and ROLLBACK.
BEGIN ISOLATION LEVEL REPEATABLE READ READ WRITE;
SET LOCAL statement_timeout='60s';
DO $guard$
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 OR current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off' OR pg_is_in_recovery()
 THEN RAISE EXCEPTION 'CB_A_ACCOUNTING_DISPOSABLE_ONLY'; END IF;
END $guard$;
SET LOCAL ROLE service_role;
DO $accounting$
DECLARE t bigint; s bigint; pp text:=to_char(now() AT TIME ZONE 'Asia/Gaza','YYYY-MM'); r record; 
 originals bigint[]:='{}'; outcomes bigint[]:='{}'; operations uuid[]:='{}'; audits bigint;
 original_payment public.payments%ROWTYPE; outcome_payment public.payments%ROWTYPE;
 original_tx public.account_transactions%ROWTYPE; outcome_tx public.account_transactions%ROWTYPE;
 account_type text; debit_code text; credit_code text; result jsonb; report jsonb;
 receipts int:=0; refunds int:=0; applications int:=0;
 cutoff timestamptz; period_key text; subscriber_mismatches bigint; subscriber_count bigint; liability_unbound bigint; scoped_net numeric; lot_net numeric; journal_net numeric; periods_verified integer:=0; integrity jsonb;
BEGIN
 SELECT x.id,y.id INTO STRICT t,s FROM public.tenants x JOIN public.sites y ON y.tenant_id=x.id WHERE x.slug='cba-correction-race-fixture';
 -- Both asset and liability definitions must match the proposed chart.
 IF (SELECT count(*) FROM public.financial_gl_accounts a WHERE a.tenant_id=t AND
  ((a.code IN ('1010','1020','1200') AND a.account_class='asset' AND a.normal_side='debit')
  OR (a.code='2260' AND a.account_class='liability' AND a.normal_side='credit')) AND NOT a.is_contra)<>4
 THEN RAISE EXCEPTION 'CB_A_ACCOUNTING_CHART_MISMATCH'; END IF;
 FOR r IN
  SELECT 'receipt' family,c.operation_id,c.amount,c.requested_by,c.approved_by,c.original_gl_id,c.original_fingerprint,
   c.original_payment_id original_id,c.refund_payment_id outcome_id,c.refund_gl_id outcome_gl,c.reason,c.refund_document_reference reference
  FROM public.financial_deposit_receipt_corrections_cba c WHERE c.tenant_id=t AND c.site_id=s AND c.approved_by IS NOT NULL
  UNION ALL
  SELECT 'refund',c.operation_id,c.amount,c.requested_by,c.approved_by,c.original_gl_id,c.original_fingerprint,
   c.refund_payment_id,c.recovery_payment_id,c.recovery_gl_id,c.reason,c.recovery_reference
  FROM public.financial_deposit_refund_recoveries_cba c WHERE c.tenant_id=t AND c.site_id=s AND c.approved_by IS NOT NULL
  UNION ALL
  SELECT 'application',c.operation_id,c.amount,c.requested_by,x.approved_by,c.original_gl_id,c.original_fingerprint,
   c.adjustment_id,c.invoice_id,e.id,c.reason,NULL::text
  FROM public.financial_deposit_application_corrections_cba c
  JOIN public.financial_deposit_application_executions_cba x ON x.operation_id=c.operation_id
  JOIN public.financial_gl_entries e ON e.tenant_id=c.tenant_id AND e.site_id=c.site_id AND e.source_type='deposit_application_reversal'
    AND e.source_id=c.adjustment_id::text AND e.reverses_entry_id=c.original_gl_id
  WHERE c.tenant_id=t AND c.site_id=s
 LOOP
  IF r.requested_by=r.approved_by OR r.amount<=0 OR r.operation_id=ANY(operations)
   OR r.original_gl_id=ANY(originals) OR r.outcome_gl=ANY(outcomes)
   OR NOT EXISTS(SELECT 1 FROM public.financial_gl_entries e WHERE e.id=r.original_gl_id AND e.tenant_id=t AND e.site_id=s AND e.source_fingerprint=r.original_fingerprint)
   OR NOT EXISTS(SELECT 1 FROM public.financial_gl_entries e JOIN public.financial_gl_entries o ON o.id=r.original_gl_id
      WHERE e.id=r.outcome_gl AND e.tenant_id=t AND e.site_id=s AND e.posted_by_user_id=r.approved_by AND e.period>=o.period AND e.period<=pp)
  THEN RAISE EXCEPTION 'CB_A_ACCOUNTING_SOURCE_IDENTITY %',r.family; END IF;
  originals:=array_append(originals,r.original_gl_id);outcomes:=array_append(outcomes,r.outcome_gl);operations:=array_append(operations,r.operation_id);
  IF r.family='application' THEN
   applications:=applications+1;debit_code:='1200';credit_code:='2260';
   IF public.powerhub_financial_gl_reversal_source_proof(t,s,r.original_gl_id,r.outcome_gl) IS DISTINCT FROM 'SOURCE_BACKED_REVERSAL_VALID'
    OR (SELECT coalesce(sum(x.amount),0) FROM public.financial_deposit_application_lot_restorations_cba x WHERE x.tenant_id=t AND x.site_id=s AND x.correction_operation_id=r.operation_id) IS DISTINCT FROM r.amount
    OR NOT EXISTS(SELECT 1 FROM public.invoices i WHERE i.id=r.outcome_id AND i.tenant_id=t AND i.site_id=s AND i.credit_applied_amount=0 AND i.balance_due=80)
   THEN RAISE EXCEPTION 'CB_A_ACCOUNTING_NONCASH_SOURCE'; END IF;
   SELECT count(*) INTO audits FROM public.audit_logs a WHERE a.tenant_id=t AND a.site_id=s AND a.user_id=r.approved_by
    AND a.entity_type='invoice' AND a.entity_id=r.outcome_id::text AND a.action='deposit_application_corrected'
    AND a.metadata->>'operationId'=r.operation_id::text AND a.metadata->>'makerId'=r.requested_by::text
    AND a.metadata->>'originalAdjustmentId'=r.original_id::text AND a.metadata->>'reason'=r.reason
    AND (a.after_data->>'balanceDue')::numeric-(a.before_data->>'balanceDue')::numeric=r.amount
    AND (a.before_data->>'creditAppliedAmount')::numeric-(a.after_data->>'creditAppliedAmount')::numeric=r.amount;
  ELSE
   SELECT * INTO STRICT original_payment FROM public.payments p WHERE p.id=r.original_id AND p.tenant_id=t AND p.site_id=s;
   SELECT * INTO STRICT outcome_payment FROM public.payments p WHERE p.id=r.outcome_id AND p.tenant_id=t AND p.site_id=s;
   SELECT * INTO STRICT original_tx FROM public.account_transactions a WHERE a.related_payment_id=r.original_id AND a.tenant_id=t AND a.site_id=s;
   SELECT * INTO STRICT outcome_tx FROM public.account_transactions a WHERE a.related_payment_id=r.outcome_id AND a.tenant_id=t AND a.site_id=s;
   SELECT ca.account_type INTO STRICT account_type FROM public.company_accounts ca WHERE ca.id=original_tx.account_id AND ca.tenant_id=t;
   IF original_payment.amount<>r.amount OR outcome_payment.amount<>r.amount OR original_payment.subscriber_id IS DISTINCT FROM outcome_payment.subscriber_id
     OR original_payment.status<>'completed' OR outcome_payment.status<>'completed' OR outcome_payment.client_operation_id IS DISTINCT FROM r.operation_id::text
     OR original_tx.account_id<>outcome_tx.account_id OR original_tx.amount<>r.amount OR outcome_tx.amount<>r.amount
     OR account_type NOT IN ('cash','jawwal_pay','palpay','bank_of_palestine','other')
     OR NOT EXISTS(SELECT 1 FROM public.financial_gl_entries e WHERE e.id=r.outcome_gl AND e.tenant_id=t AND e.site_id=s AND e.source_type='payment' AND e.source_id=r.outcome_id::text AND e.source_revision=1)
   THEN RAISE EXCEPTION 'CB_A_ACCOUNTING_FUNDS_SOURCE %',r.family; END IF;
   IF r.family='receipt' THEN
    receipts:=receipts+1;debit_code:='2260';credit_code:=CASE WHEN account_type='cash' THEN '1010' ELSE '1020' END;
    IF original_payment.payment_purpose<>'security_deposit' OR outcome_payment.payment_purpose<>'security_deposit_refund'
     OR original_tx.transaction_type<>'deposit' OR outcome_tx.transaction_type<>'withdrawal' THEN RAISE EXCEPTION 'CB_A_ACCOUNTING_RECEIPT_FLOW'; END IF;
   ELSE
    refunds:=refunds+1;debit_code:=CASE WHEN account_type='cash' THEN '1010' ELSE '1020' END;credit_code:='2260';
    IF original_payment.payment_purpose<>'security_deposit_refund' OR outcome_payment.payment_purpose<>'security_deposit'
     OR original_tx.transaction_type<>'withdrawal' OR outcome_tx.transaction_type<>'deposit' THEN RAISE EXCEPTION 'CB_A_ACCOUNTING_REFUND_FLOW'; END IF;
   END IF;
   SELECT count(*) INTO audits FROM public.audit_logs a WHERE a.tenant_id=t AND a.site_id=s AND a.user_id=r.approved_by
    AND a.entity_type='subscriber_balance' AND a.entity_id=r.original_id::text
    AND a.action=CASE WHEN r.family='receipt' THEN 'deposit_receipt_compensated' ELSE 'deposit_refund_recovered' END
    AND a.after_data->>'operationId'=r.operation_id::text AND a.after_data->>'makerId'=r.requested_by::text
    AND a.after_data->>'checkerId'=r.approved_by::text AND a.after_data->>'reason'=r.reason
    AND a.after_data->>'originalGLId'=r.original_gl_id::text
    AND a.after_data->>(CASE WHEN r.family='receipt' THEN 'refundDocumentReference' ELSE 'recoveryReference' END)=r.reference
    AND a.after_data->>(CASE WHEN r.family='receipt' THEN 'refundPaymentId' ELSE 'recoveryPaymentId' END)=r.outcome_id::text
    AND a.after_data->>(CASE WHEN r.family='receipt' THEN 'refundGLId' ELSE 'recoveryGLId' END)=r.outcome_gl::text;
  END IF;
  IF audits<>1 OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=r.outcome_gl)<>2
   OR (SELECT count(*) FROM public.financial_gl_lines l WHERE l.entry_id=r.original_gl_id)<>2
   OR NOT EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=r.outcome_gl AND l.tenant_id=t AND l.site_id=s AND l.side='debit' AND l.account_code=debit_code AND l.amount=r.amount)
   OR NOT EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=r.outcome_gl AND l.tenant_id=t AND l.site_id=s AND l.side='credit' AND l.account_code=credit_code AND l.amount=r.amount)
   OR NOT EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=r.original_gl_id AND l.tenant_id=t AND l.site_id=s AND l.side='credit' AND l.account_code=debit_code AND l.amount=r.amount)
   OR NOT EXISTS(SELECT 1 FROM public.financial_gl_lines l WHERE l.entry_id=r.original_gl_id AND l.tenant_id=t AND l.site_id=s AND l.side='debit' AND l.account_code=credit_code AND l.amount=r.amount)
  THEN RAISE EXCEPTION 'CB_A_ACCOUNTING_DOUBLE_ENTRY_OR_AUDIT %',r.family; END IF;
 END LOOP;
 IF ROW(receipts,refunds,applications) IS DISTINCT FROM ROW(3,3,3) OR cardinality(operations)<>9
  OR EXISTS(SELECT 1 FROM unnest(originals) o JOIN unnest(outcomes) n ON o=n)
 THEN RAISE EXCEPTION 'CB_A_ACCOUNTING_CORRECTION_COVERAGE'; END IF;
 report:=public.powerhub_financial_gl_subledger_reconciliation(t,s,pp);
 result:=public.powerhub_financial_gl_subledger_document_audit(t,s,pp);
 IF (result->>'sourceCount')::int<>27 OR (result->>'mismatchCount')::int<>0 OR (result->>'orphanGLEntryCount')::int<>0
 OR result->>'accountingCertification'<>'NOT_CERTIFIED' OR (result->>'isApproved')::boolean IS DISTINCT FROM false
 OR (report->'securityDepositAccounting'->>'candidateNumericallyMatched')::boolean IS DISTINCT FROM true
 OR (report->'securityDepositAccounting'->>'liabilityDifference')::numeric IS DISTINCT FROM 0::numeric
 OR (report->'securityDepositAccounting'->>'unmappedEventCount')::int<>0
 OR (report->'securityDepositAccounting'->>'invalidReceiptLotEventCount')::int<>0
 THEN RAISE EXCEPTION 'CB_A_ACCOUNTING_DOCUMENT_CLOSURE source_count=% mismatches=% orphans=%',result->>'sourceCount',result->>'mismatchCount',result->>'orphanGLEntryCount'; END IF;
 -- Independently reconcile every refundable-deposit customer against the
 -- actual unspent receipt lots and GL liability lines, as of two consecutive
 -- Gaza period ends. Equal totals cannot conceal cross-customer offsets.
 FOREACH period_key IN ARRAY ARRAY[to_char((pp||'-01')::date-interval '1 month','YYYY-MM'),pp] LOOP
  cutoff:=(((period_key||'-01')::date+interval '1 month')::timestamp AT TIME ZONE 'Asia/Gaza');
  WITH liability_lines AS MATERIALIZED (
   SELECT e.id,e.source_type,e.source_id,l.amount,l.side,
    CASE WHEN e.source_type='payment' THEN p.subscriber_id
         WHEN e.source_type IN ('deposit_application','deposit_application_reversal') THEN b.subscriber_id END subscriber_id
   FROM public.financial_gl_entries e
   JOIN public.financial_gl_lines l ON l.entry_id=e.id AND l.tenant_id=e.tenant_id AND l.site_id=e.site_id AND l.account_code='2260'
   LEFT JOIN public.payments p ON e.source_type='payment' AND p.id::text=e.source_id AND p.tenant_id=e.tenant_id AND p.site_id=e.site_id
   LEFT JOIN public.billing_adjustments b ON e.source_type IN ('deposit_application','deposit_application_reversal')
      AND b.id::text=e.source_id AND b.tenant_id=e.tenant_id AND b.site_id=e.site_id
   WHERE e.tenant_id=t AND e.site_id=s AND e.period<=period_key
  ), ledger AS (
   SELECT l.subscriber_id,sum(CASE WHEN l.direction='credit' THEN l.amount ELSE -l.amount END) AS net
   FROM public.subscriber_balance_ledger l WHERE l.tenant_id=t AND l.site_id=s
    AND l.balance_type='security_deposit' AND l.created_at<cutoff GROUP BY l.subscriber_id
  ), lots AS (
   SELECT l.subscriber_id,sum(public.powerhub_cba_deposit_receipt_lot_balance(t,s,l.subscriber_id,l.id,cutoff)) AS net
   FROM public.subscriber_balance_ledger l WHERE l.tenant_id=t AND l.site_id=s
    AND l.balance_type='security_deposit' AND l.entry_type='receipt' AND l.direction='credit' AND l.created_at<cutoff
   GROUP BY l.subscriber_id
  ), gl AS (
   SELECT l.subscriber_id,sum(CASE WHEN l.side='credit' THEN l.amount ELSE -l.amount END) AS net
   FROM liability_lines l WHERE l.subscriber_id IS NOT NULL GROUP BY l.subscriber_id
  ), keys AS (
   SELECT subscriber_id FROM ledger UNION SELECT subscriber_id FROM lots UNION SELECT subscriber_id FROM gl
  ), checked AS (
   SELECT k.subscriber_id,coalesce(l.net,0) ledger_net,coalesce(o.net,0) lot_net,coalesce(g.net,0) gl_net
   FROM keys k LEFT JOIN ledger l USING(subscriber_id) LEFT JOIN lots o USING(subscriber_id) LEFT JOIN gl g USING(subscriber_id)
  )
  SELECT count(*),count(*) FILTER(WHERE c.subscriber_id IS NULL OR c.ledger_net<0 OR c.ledger_net<>c.lot_net OR c.ledger_net<>c.gl_net),
   coalesce(sum(c.ledger_net),0),coalesce(sum(c.lot_net),0),coalesce(sum(c.gl_net),0),
   (SELECT count(*) FROM liability_lines x WHERE x.subscriber_id IS NULL)
  INTO subscriber_count,subscriber_mismatches,scoped_net,lot_net,journal_net,liability_unbound FROM checked c;
  IF subscriber_count=0 OR subscriber_mismatches<>0 OR liability_unbound<>0 OR scoped_net IS DISTINCT FROM lot_net OR scoped_net IS DISTINCT FROM journal_net
  THEN RAISE EXCEPTION 'CB_A_ACCOUNTING_SUBSCRIBER_CLOSURE period=% mismatches=% unbound=%',period_key,subscriber_mismatches,liability_unbound; END IF;
  integrity:=public.powerhub_financial_gl_source_integrity(t,s,period_key);
  IF (integrity->>'isClean')::boolean IS DISTINCT FROM true
   OR (integrity->>'checkedEntries')::bigint IS DISTINCT FROM
     (SELECT count(*) FROM public.financial_gl_entries e WHERE e.tenant_id=t AND e.site_id=s AND e.period<=period_key)
   OR (integrity->>'driftedEntries')::bigint IS DISTINCT FROM 0::bigint
   OR (integrity->>'invalidSources')::bigint IS DISTINCT FROM 0::bigint
   OR (integrity->>'unauditedEntries')::bigint IS DISTINCT FROM 0::bigint
  THEN RAISE EXCEPTION 'CB_A_ACCOUNTING_SOURCE_INTEGRITY period=%',period_key; END IF;
  periods_verified:=periods_verified+1;
 END LOOP;
 IF periods_verified<>2 OR scoped_net IS DISTINCT FROM 223::numeric
 THEN RAISE EXCEPTION 'CB_A_ACCOUNTING_PERIOD_CLOSURE'; END IF;
 RAISE NOTICE 'PR359_CBA_ACCOUNTING_SUBSCRIBER_PERIOD_CLOSURE_PASS periods=2 unbound_liability_lines=0 subscriber_mismatches=0 receipt_lots=ledger=GL source_integrity=true current_liability=223';
 RAISE NOTICE 'PR359_CBA_ACCOUNTING_DOCUMENT_CLOSURE_PASS nine_corrections=9 paired_journals=18 unique_audits=9 documents=27 discrepancies=0; no accounting certification';
END $accounting$;
RESET ROLE;
DO $no_writes$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_stat_xact_user_tables WHERE schemaname IN ('public','private','powerhub_private')
  AND (n_tup_ins<>0 OR n_tup_upd<>0 OR n_tup_del<>0))
 THEN RAISE EXCEPTION 'CB_A_ACCOUNTING_AUDIT_MUTATED_APPLICATION_DATA'; END IF;
 RAISE NOTICE 'PR359_CBA_ACCOUNTING_AUDIT_ZERO_APPLICATION_DML_PASS; source row locks only';
END $no_writes$;
ROLLBACK;
-- Emit evidence only after successful rollback; psql ON_ERROR_STOP is required.
SELECT jsonb_build_object('format','powerhub-cba-accounting-document-closure-v1','scope','independent disposable restore only',
 'receiptCorrections',3,'refundRecoveries',3,'applicationReversals',3,'distinctOriginalJournals',9,'distinctOutcomeJournals',9,
 'makerCheckerAuditMatches',9,'matchedDocuments',27,'documentMismatches',0,'orphanJournalEntries',0,'liabilityDifference',0,
 'chartClassAndNormalSideVerified',true,'subscriberPeriodCutoffsVerified',2,'subscriberLiabilityMismatches',0,'unboundLiabilityLines',0,'receiptLotsMatchLedgerAndGL',true,'allPostedSourceFingerprintsVerified',true,'currentLiability',223,'applicationTableWrites',0,'sourceLockTransactionRolledBack',true,'accountingCertification','NOT_CERTIFIED','accountingMappingApproved',false,'releaseAuthorized',false)::text;
