-- Disposable candidate: source-backed receipt and cash refund posting. 2260 is proposed
-- for refundable subscriber deposits, distinct from advances (2250).
-- No historical backfill, release or accounting certification.
BEGIN;
DO $deposit_posting$
DECLARE fn oid; original text; expected text; prior_metadata jsonb; next_metadata jsonb;
 old_anchor text; new_anchor text;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable deposit posting only'; END IF;
 fn:=to_regprocedure('public.powerhub_financial_gl_source_plan(bigint,bigint,text,bigint)');
 IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_DEPOSIT_PLAN_MISSING'; END IF;
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT prior_metadata,original FROM pg_proc p WHERE p.oid=fn;
 old_anchor:=$a$  IF NOT FOUND OR pay.status<>'completed' OR pay.amount<=0$a$;
 new_anchor:=$a$  IF FOUND AND pay.payment_purpose='security_deposit' THEN
   -- Require a unique receipt and cash movement at the same source scope.
   -- Applications and corrections are deliberately not mapped here.
   IF pay.status<>'completed' OR pay.amount<=0 OR pay.amount<>round(pay.amount,2)
     OR pay.invoice_id IS NOT NULL OR pay.invoice_applied_amount IS DISTINCT FROM 0::numeric
     OR pay.subscriber_credit_amount IS DISTINCT FROM 0::numeric
   THEN RAISE EXCEPTION 'GL_DEPOSIT_RECEIPT_INVALID' USING ERRCODE='22023'; END IF;
   SELECT count(*) INTO v_count FROM public.subscriber_balance_ledger l
    WHERE l.tenant_id=p_tenant_id AND l.payment_id=pay.id;
   IF v_count<>1 OR NOT EXISTS(
     SELECT 1 FROM public.subscriber_balance_ledger l
     WHERE l.tenant_id=p_tenant_id AND l.site_id=p_site_id
       AND l.payment_id=pay.id AND l.subscriber_id=pay.subscriber_id
       AND l.balance_type='security_deposit' AND l.entry_type='receipt'
       AND l.direction='credit' AND l.amount=pay.amount)
   THEN RAISE EXCEPTION 'GL_DEPOSIT_RECEIPT_LEDGER_MISMATCH' USING ERRCODE='22023'; END IF;
   SELECT count(*) INTO v_count FROM public.account_transactions t
    WHERE t.tenant_id=p_tenant_id AND t.related_payment_id=pay.id;
   IF v_count<>1 THEN RAISE EXCEPTION 'GL_DEPOSIT_CASH_LINK_MISSING' USING ERRCODE='22023'; END IF;
   SELECT * INTO STRICT a FROM public.account_transactions t
    WHERE t.tenant_id=p_tenant_id AND t.related_payment_id=pay.id FOR SHARE;
   IF a.site_id IS DISTINCT FROM p_site_id OR a.transaction_type<>'deposit'
     OR a.amount IS DISTINCT FROM pay.amount OR a.amount<=0
   THEN RAISE EXCEPTION 'GL_DEPOSIT_CASH_MISMATCH' USING ERRCODE='22023'; END IF;
   SELECT * INTO ca FROM public.company_accounts WHERE id=a.account_id AND tenant_id=p_tenant_id;
   IF NOT FOUND OR ca.account_type NOT IN ('cash','jawwal_pay','palpay','bank_of_palestine','other')
   THEN RAISE EXCEPTION 'GL_DEPOSIT_CASH_ACCOUNT_UNKNOWN' USING ERRCODE='22023'; END IF;
   v_cash_account:=CASE WHEN ca.account_type='cash' THEN '1010' ELSE '1020' END;
   v_period:=to_char(pay.paid_at AT TIME ZONE 'Asia/Gaza','YYYY-MM');
   v_lines:=jsonb_build_array(
    jsonb_build_object('code',v_cash_account,'side','debit','amount',pay.amount),
    jsonb_build_object('code','2260','side','credit','amount',pay.amount));
   SELECT jsonb_build_object('payment',to_jsonb(pay),'movement',to_jsonb(a),
    'receipt',to_jsonb(l),'accountType',ca.account_type)
    INTO STRICT v_payload FROM public.subscriber_balance_ledger l
    WHERE l.tenant_id=p_tenant_id AND l.payment_id=pay.id;
   v_policy:='subscriber-refundable-deposit-receipt-candidate-v1';
  ELSIF FOUND AND pay.payment_purpose='security_deposit_refund' THEN
   IF pay.status IS DISTINCT FROM 'completed' OR pay.amount IS NULL OR pay.amount<=0
     OR pay.amount<>round(pay.amount,2) OR pay.invoice_id IS NOT NULL
     OR pay.invoice_applied_amount IS DISTINCT FROM 0::numeric
     OR pay.subscriber_credit_amount IS DISTINCT FROM 0::numeric
   THEN RAISE EXCEPTION 'GL_DEPOSIT_REFUND_INVALID' USING ERRCODE='22023'; END IF;
   -- Refunds may consume several receipt lots. Verify every lot and the exact
   -- sum, rather than assuming a single debit equal to the payment amount.
   SELECT count(*),coalesce(sum(l.amount),0) INTO v_count,v_sum
   FROM public.subscriber_balance_ledger l
   WHERE l.tenant_id=p_tenant_id AND l.payment_id=pay.id;
   IF v_count<1 OR v_sum IS DISTINCT FROM pay.amount OR EXISTS(
     SELECT 1 FROM public.subscriber_balance_ledger l
     LEFT JOIN public.subscriber_balance_ledger r ON r.id=l.source_ledger_id
     LEFT JOIN public.financial_gl_entries e ON e.tenant_id=p_tenant_id AND e.site_id=p_site_id
       AND e.source_type='payment' AND e.source_id=r.payment_id::text AND e.source_revision=1
     WHERE l.tenant_id=p_tenant_id AND l.payment_id=pay.id AND (
       l.site_id IS DISTINCT FROM p_site_id OR l.subscriber_id IS DISTINCT FROM pay.subscriber_id
       OR l.balance_type IS DISTINCT FROM 'security_deposit' OR l.entry_type IS DISTINCT FROM 'refund'
       OR l.direction IS DISTINCT FROM 'debit' OR l.invoice_id IS NOT NULL OR l.amount<=0
       OR r.id IS NULL OR r.tenant_id IS DISTINCT FROM p_tenant_id OR r.site_id IS DISTINCT FROM p_site_id
       OR r.subscriber_id IS DISTINCT FROM pay.subscriber_id OR r.balance_type IS DISTINCT FROM 'security_deposit'
       OR r.entry_type IS DISTINCT FROM 'receipt' OR r.direction IS DISTINCT FROM 'credit'
       OR r.amount<l.amount OR e.id IS NULL OR e.accounting_policy_version IS DISTINCT FROM 'subscriber-refundable-deposit-receipt-candidate-v1'
       OR NOT EXISTS(SELECT 1 FROM public.financial_gl_lines gl WHERE gl.entry_id=e.id
         AND gl.account_code='2260' AND gl.side='credit' AND gl.amount=r.amount)
       OR (SELECT coalesce(sum(used.amount),0) FROM public.subscriber_balance_ledger used
           WHERE used.source_ledger_id=r.id AND used.balance_type='security_deposit'
             AND used.entry_type IN ('application','refund') AND used.direction='debit')>r.amount))
   THEN RAISE EXCEPTION 'GL_DEPOSIT_REFUND_LEDGER_MISMATCH' USING ERRCODE='22023'; END IF;
   SELECT count(*) INTO v_count FROM public.account_transactions t
    WHERE t.tenant_id=p_tenant_id AND t.related_payment_id=pay.id;
   IF v_count<>1 THEN RAISE EXCEPTION 'GL_DEPOSIT_REFUND_CASH_LINK_MISSING' USING ERRCODE='22023'; END IF;
   SELECT * INTO STRICT a FROM public.account_transactions t
    WHERE t.tenant_id=p_tenant_id AND t.related_payment_id=pay.id FOR SHARE;
   IF a.site_id IS DISTINCT FROM p_site_id OR a.transaction_type IS DISTINCT FROM 'withdrawal'
     OR a.amount IS DISTINCT FROM pay.amount
   THEN RAISE EXCEPTION 'GL_DEPOSIT_REFUND_CASH_MISMATCH' USING ERRCODE='22023'; END IF;
   SELECT * INTO ca FROM public.company_accounts WHERE id=a.account_id AND tenant_id=p_tenant_id;
   IF NOT FOUND OR ca.account_type NOT IN ('cash','jawwal_pay','palpay','bank_of_palestine','other')
   THEN RAISE EXCEPTION 'GL_DEPOSIT_REFUND_CASH_ACCOUNT_UNKNOWN' USING ERRCODE='22023'; END IF;
   v_cash_account:=CASE WHEN ca.account_type='cash' THEN '1010' ELSE '1020' END;
   v_period:=to_char(pay.paid_at AT TIME ZONE 'Asia/Gaza','YYYY-MM');
   v_lines:=jsonb_build_array(
    jsonb_build_object('code','2260','side','debit','amount',pay.amount),
    jsonb_build_object('code',v_cash_account,'side','credit','amount',pay.amount));
   SELECT jsonb_build_object('payment',to_jsonb(pay),'movement',to_jsonb(a),
    'refunds',jsonb_agg(to_jsonb(l) ORDER BY l.id),'accountType',ca.account_type)
    INTO STRICT v_payload FROM public.subscriber_balance_ledger l
    WHERE l.tenant_id=p_tenant_id AND l.payment_id=pay.id;
   v_policy:='subscriber-refundable-deposit-refund-candidate-v1';
  ELSE
  IF NOT FOUND OR pay.status<>'completed' OR pay.amount<=0$a$;
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_PLAN_ANCHOR_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor);
 old_anchor:=$a$  v_policy:='payment-receivable-and-prepayment-v1';
 ELSIF p_source_type='expense' THEN$a$;
 new_anchor:=$a$  v_policy:='payment-receivable-and-prepayment-v1';
  END IF;
 ELSIF p_source_type='expense' THEN$a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_PLAN_END_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT next_metadata FROM pg_proc p WHERE p.oid=fn;
 IF next_metadata IS DISTINCT FROM prior_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_PLAN_METADATA_DRIFT'; END IF;
 fn:=to_regprocedure('public.powerhub_financial_gl_post_source(bigint,bigint,text,bigint,bigint)');
 IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_DEPOSIT_POST_MISSING'; END IF;
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT prior_metadata,original FROM pg_proc p WHERE p.oid=fn;
 old_anchor:=$a$ PERFORM public.powerhub_financial_gl_seed_chart(p_tenant_id);$a$;
 new_anchor:=$a$ PERFORM public.powerhub_financial_gl_seed_chart(p_tenant_id);
 IF v_policy IN ('subscriber-refundable-deposit-receipt-candidate-v1','subscriber-refundable-deposit-refund-candidate-v1') THEN
  INSERT INTO public.financial_gl_accounts(tenant_id,code,name,account_class,normal_side,is_contra)
  VALUES(p_tenant_id,'2260','تأمينات المشتركين المستردة','liability','credit',false)
  ON CONFLICT(tenant_id,code) DO NOTHING;
  IF NOT EXISTS(SELECT 1 FROM public.financial_gl_accounts a WHERE a.tenant_id=p_tenant_id
   AND a.code='2260' AND a.name='تأمينات المشتركين المستردة'
   AND a.account_class='liability' AND a.normal_side='credit' AND NOT a.is_contra)
  THEN RAISE EXCEPTION 'GL_DEPOSIT_ACCOUNT_CATALOG_CONFLICT' USING ERRCODE='23514'; END IF;
 END IF;$a$;
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_POST_ANCHOR_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor);
 -- The existing liability check executes after the period/site locks.
 old_anchor:=$a$(v_line->>'code') IN ('2300','2400')$a$;
 new_anchor:=$a$(v_line->>'code') IN ('2260','2300','2400')$a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_LIABILITY_GUARD_ANCHOR_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT next_metadata FROM pg_proc p WHERE p.oid=fn;
 IF next_metadata IS DISTINCT FROM prior_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_POST_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_RECEIPT_POSTING_CANDIDATE_INSTALL_PASS; receipt and refund; provisional chart mapping; no certification';
END $deposit_posting$;
-- A1: one refund payment can consume multiple original receipt lots.
-- Preserve the existing operation fingerprint, source checks and ACL.
DO $refund_lot_replay$
DECLARE fn oid:=to_regprocedure('public.powerhub_refund_subscriber_security_deposit(bigint,bigint,bigint,bigint,numeric,text,bigint,text,text,uuid,boolean)');
 original text; expected text; before_metadata jsonb; after_metadata jsonb;
 old_anchor text:=$a$         or not exists(
           select 1 from public.subscriber_balance_ledger l
           where l.payment_id=v_payment_id and l.tenant_id=p_tenant_id and l.site_id=p_site_id
             and l.subscriber_id=p_subscriber_id and l.balance_type='security_deposit'
             and l.entry_type='refund' and l.direction='debit' and l.amount=v_existing_payment.amount
         ) then$a$;
 new_anchor text:=$a$         or (select coalesce(sum(l.amount),0) from public.subscriber_balance_ledger l
           where l.payment_id=v_payment_id and l.tenant_id=p_tenant_id and l.site_id=p_site_id
             and l.subscriber_id=p_subscriber_id and l.balance_type='security_deposit'
             and l.entry_type='refund' and l.direction='debit') is distinct from v_existing_payment.amount
         or exists(
           select 1 from public.subscriber_balance_ledger l
           left join public.subscriber_balance_ledger r on r.id=l.source_ledger_id
           where l.payment_id=v_payment_id and (
             l.tenant_id is distinct from p_tenant_id or l.site_id is distinct from p_site_id
             or l.subscriber_id is distinct from p_subscriber_id
             or l.balance_type is distinct from 'security_deposit' or l.entry_type is distinct from 'refund'
             or l.direction is distinct from 'debit' or l.amount<=0
             or r.id is null or r.tenant_id is distinct from p_tenant_id or r.site_id is distinct from p_site_id
             or r.subscriber_id is distinct from p_subscriber_id or r.balance_type is distinct from 'security_deposit'
             or r.entry_type is distinct from 'receipt' or r.direction is distinct from 'credit'
             or r.amount<l.amount)
         ) then$a$;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable refund lot replay only'; END IF;
 IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_REFUND_LOT_REPLAY_MISSING'; END IF;
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_REFUND_LOT_REPLAY_ANCHOR_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor);
 -- The application portion must reconcile to the original settlement, even
 -- when there is no cash payout. Compare both lot allocation and adjustment totals.
 old_anchor:=$a$    if coalesce((v_operation.response->>'appliedToInvoices')::numeric,0)>0
       and not exists(
         select 1 from public.subscriber_balance_ledger l
         where l.tenant_id=p_tenant_id and l.site_id=p_site_id and l.subscriber_id=p_subscriber_id
           and l.balance_type='security_deposit' and l.entry_type='application'
           and l.direction='debit' and l.metadata->>'settlementOperationId'=p_client_operation_id::text
       ) then$a$;
 new_anchor:=$a$    if (select coalesce(sum(l.amount),0) from public.subscriber_balance_ledger l
         where l.tenant_id=p_tenant_id and l.site_id=p_site_id and l.subscriber_id=p_subscriber_id
           and l.balance_type='security_deposit' and l.entry_type='application'
           and l.direction='debit' and l.metadata->>'settlementOperationId'=p_client_operation_id::text)
       is distinct from coalesce((v_operation.response->>'appliedToInvoices')::numeric,0)
       or (select coalesce(sum(b.amount),0) from public.billing_adjustments b
         where b.tenant_id=p_tenant_id and b.site_id=p_site_id and b.subscriber_id=p_subscriber_id
           and b.adjustment_type='security_deposit_applied' and b.state='applied'
           and b.metadata->>'operationId'=p_client_operation_id::text)
       is distinct from coalesce((v_operation.response->>'appliedToInvoices')::numeric,0)
       or exists (
         select 1 from public.subscriber_balance_ledger l
         left join public.subscriber_balance_ledger r on r.id=l.source_ledger_id
         where l.tenant_id=p_tenant_id and l.site_id=p_site_id and l.subscriber_id=p_subscriber_id
           and l.balance_type='security_deposit' and l.entry_type='application'
           and l.metadata->>'settlementOperationId'=p_client_operation_id::text
           and (l.direction is distinct from 'debit' or l.amount<=0 or l.invoice_id is null
             or r.id is null or r.tenant_id is distinct from p_tenant_id
             or r.site_id is distinct from p_site_id or r.subscriber_id is distinct from p_subscriber_id
             or r.balance_type is distinct from 'security_deposit' or r.entry_type is distinct from 'receipt'
             or r.direction is distinct from 'credit' or r.amount<l.amount
             or not exists(select 1 from public.billing_adjustments b
               where b.tenant_id=l.tenant_id and b.site_id=l.site_id and b.subscriber_id=l.subscriber_id
                 and b.invoice_id=l.invoice_id and b.adjustment_type='security_deposit_applied'
                 and b.state='applied' and b.metadata->>'operationId'=p_client_operation_id::text
                 and b.amount=(select sum(x.amount) from public.subscriber_balance_ledger x
                   where x.tenant_id=l.tenant_id and x.site_id=l.site_id and x.subscriber_id=l.subscriber_id
                     and x.invoice_id=l.invoice_id and x.balance_type='security_deposit'
                     and x.entry_type='application' and x.direction='debit'
                     and x.metadata->>'settlementOperationId'=p_client_operation_id::text))))
       then$a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_APPLICATION_REPLAY_ANCHOR_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF before_metadata IS DISTINCT FROM after_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_REFUND_LOT_REPLAY_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_REFUND_LOT_REPLAY_CANDIDATE_INSTALL_PASS';
END $refund_lot_replay$;
-- Source-backed noncash settlement: debit refundable deposit liability,
-- credit receivables. Only a real applied billing adjustment is a source.
DO $deposit_application$
DECLARE fn oid; original text; expected text; before_metadata jsonb; after_metadata jsonb;
 old_anchor text; new_anchor text;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable deposit application only'; END IF;
 SELECT pg_get_constraintdef(c.oid) INTO STRICT original FROM pg_constraint c
 WHERE c.conrelid='public.financial_gl_entries'::regclass
 AND c.conname='financial_gl_entries_source_type_check' AND c.convalidated;
 old_anchor:='''payroll_payment''::text]';
 new_anchor:='''payroll_payment''::text, ''deposit_application''::text]';
 IF original NOT LIKE '%''service_recognition''%' OR original LIKE '%''deposit_application''%'
 OR (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_APPLICATION_SOURCE_CHECK_DRIFT'; END IF;
 EXECUTE 'ALTER TABLE public.financial_gl_entries DROP CONSTRAINT financial_gl_entries_source_type_check';
 EXECUTE 'ALTER TABLE public.financial_gl_entries ADD CONSTRAINT financial_gl_entries_source_type_check '||replace(original,old_anchor,new_anchor);
 fn:=to_regprocedure('public.powerhub_financial_gl_source_plan(bigint,bigint,text,bigint)');
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 old_anchor:='''payroll_payment'',''account_movement'')';
 new_anchor:='''payroll_payment'',''account_movement'',''deposit_application'')';
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_APPLICATION_PLAN_SCOPE_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor);
 old_anchor:=$a$ IF p_source_type='invoice' THEN$a$;
 new_anchor:=$a$ IF p_source_type='deposit_application' THEN
  SELECT b.amount,to_char(b.created_at AT TIME ZONE 'Asia/Gaza','YYYY-MM'),
    jsonb_build_object('adjustment',to_jsonb(b),'lots',q.lots)
   INTO v_amount,v_period,v_payload
  FROM public.billing_adjustments b
  JOIN public.invoices inv ON inv.id=b.invoice_id AND inv.tenant_id=b.tenant_id
    AND inv.site_id=b.site_id AND inv.subscriber_id=b.subscriber_id
  CROSS JOIN LATERAL (
   SELECT count(*) AS n,coalesce(sum(l.amount),0) AS total,jsonb_agg(to_jsonb(l) ORDER BY l.id) AS lots
   FROM public.subscriber_balance_ledger l
   WHERE l.tenant_id=b.tenant_id AND l.site_id=b.site_id AND l.subscriber_id=b.subscriber_id
     AND l.invoice_id=b.invoice_id AND l.balance_type='security_deposit' AND l.entry_type='application'
     AND l.direction='debit' AND l.payment_id IS NULL
     AND l.metadata->>'settlementOperationId'=b.metadata->>'operationId'
  ) q
  WHERE b.id=p_source_id AND b.tenant_id=p_tenant_id AND b.site_id=p_site_id
   AND b.adjustment_type='security_deposit_applied' AND b.state='applied'
   AND b.amount>0 AND b.amount=round(b.amount,2) AND q.n>0 AND q.total=b.amount
   AND coalesce(b.metadata->>'operationId','')<>'' AND inv.credit_applied_amount>=b.amount
   AND inv.status IN ('issued','overdue','partially_paid','paid') AND b.created_at>=inv.issue_date
   AND b.idempotency_key='security-deposit:settlement:'||(b.metadata->>'operationId')||':invoice:'||b.invoice_id::text
   AND EXISTS(SELECT 1 FROM public.financial_gl_entries e JOIN public.financial_gl_lines gl ON gl.entry_id=e.id
     WHERE e.tenant_id=b.tenant_id AND e.site_id=b.site_id AND e.source_type='invoice'
     AND e.source_id=inv.id::text AND e.source_revision=1
     AND e.period<=to_char(b.created_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')
     AND gl.account_code='1200' AND gl.side='debit' AND gl.amount=inv.total_amount)
   AND NOT EXISTS(SELECT 1 FROM public.subscriber_balance_ledger l
      LEFT JOIN public.subscriber_balance_ledger r ON r.id=l.source_ledger_id
      WHERE l.tenant_id=b.tenant_id AND l.site_id=b.site_id AND l.subscriber_id=b.subscriber_id
       AND l.invoice_id=b.invoice_id AND l.balance_type='security_deposit' AND l.entry_type='application'
       AND l.metadata->>'settlementOperationId'=b.metadata->>'operationId'
       AND (l.direction IS DISTINCT FROM 'debit' OR l.amount<=0 OR l.payment_id IS NOT NULL
        OR r.id IS NULL OR r.tenant_id IS DISTINCT FROM b.tenant_id OR r.site_id IS DISTINCT FROM b.site_id
        OR r.subscriber_id IS DISTINCT FROM b.subscriber_id OR r.entry_type IS DISTINCT FROM 'receipt'
        OR r.balance_type IS DISTINCT FROM 'security_deposit' OR r.direction IS DISTINCT FROM 'credit'
        OR r.created_at>l.created_at OR (SELECT coalesce(sum(u.amount),0)
          FROM public.subscriber_balance_ledger u WHERE u.source_ledger_id=r.id
            AND u.entry_type IN ('application','refund') AND u.direction='debit')>r.amount
        OR NOT EXISTS(SELECT 1 FROM public.financial_gl_entries e JOIN public.financial_gl_lines gl ON gl.entry_id=e.id
          WHERE e.tenant_id=b.tenant_id AND e.site_id=b.site_id AND e.source_type='payment'
          AND e.source_id=r.payment_id::text AND e.source_revision=1
          AND e.accounting_policy_version='subscriber-refundable-deposit-receipt-candidate-v1'
          AND e.period<=to_char(b.created_at AT TIME ZONE 'Asia/Gaza','YYYY-MM')
          AND gl.account_code='2260' AND gl.side='credit' AND gl.amount=r.amount)))
   FOR SHARE OF b,inv;
  IF NOT FOUND THEN RAISE EXCEPTION 'GL_DEPOSIT_APPLICATION_UNVERIFIED' USING ERRCODE='22023'; END IF;
  v_lines:=jsonb_build_array(jsonb_build_object('code','2260','side','debit','amount',v_amount),
   jsonb_build_object('code','1200','side','credit','amount',v_amount));
  v_policy:='subscriber-refundable-deposit-application-candidate-v1';
 ELSIF p_source_type='invoice' THEN$a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_APPLICATION_PLAN_BRANCH_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF before_metadata IS DISTINCT FROM after_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_APPLICATION_PLAN_METADATA_DRIFT'; END IF;
 -- Existing GL posting enforces opening, actor, period/site serialization,
 -- exact replay and available 2260 liability. Add the receivable cap for
 -- this source only; do not change payment or unrelated source policies.
 fn:=to_regprocedure('public.powerhub_financial_gl_post_source(bigint,bigint,text,bigint,bigint)');
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 old_anchor:=$a$(v_line->>'code') IN ('1300','1700')$a$;
 new_anchor:=$a$((v_line->>'code') IN ('1300','1700') OR
       (p_source_type='deposit_application' AND v_line->>'code'='1200'))$a$;
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_APPLICATION_ASSET_GUARD_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF before_metadata IS DISTINCT FROM after_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_APPLICATION_POST_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_APPLICATION_GL_CANDIDATE_INSTALL_PASS; no certification';
END $deposit_application$;
-- Preserve original invoice identity after a separately posted settlement.
-- Do not allow new invoice postings with unverified credits.
DO $deposit_integrity$
DECLARE fn oid; original text; expected text; before_metadata jsonb; after_metadata jsonb;
 old_anchor text; new_anchor text;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable deposit integrity only'; END IF;
 fn:=to_regprocedure('public.powerhub_financial_gl_source_plan(bigint,bigint,text,bigint)');
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 old_anchor:=$a$     OR i.credit_applied_amount<>0 OR i.cycle_start_at IS NULL OR i.cycle_end_at IS NULL$a$;
 new_anchor:=$a$     OR i.credit_applied_amount<0 OR i.cycle_start_at IS NULL OR i.cycle_end_at IS NULL
     OR (i.credit_applied_amount<>0 AND (
       NOT EXISTS(SELECT 1 FROM public.financial_gl_entries e
        WHERE e.tenant_id=i.tenant_id AND e.site_id=i.site_id AND e.source_type='invoice'
          AND e.source_id=i.id::text AND e.source_revision=1
          AND e.accounting_policy_version='invoice-receivable-v1-defer-service')
       OR i.credit_applied_amount IS DISTINCT FROM
        (SELECT coalesce(sum(b.amount),0) FROM public.billing_adjustments b
         WHERE b.tenant_id=i.tenant_id AND b.site_id=i.site_id AND b.subscriber_id=i.subscriber_id
           AND b.invoice_id=i.id AND b.adjustment_type='security_deposit_applied' AND b.state='applied')
       OR EXISTS(SELECT 1 FROM public.billing_adjustments b
          WHERE b.tenant_id=i.tenant_id AND b.site_id=i.site_id AND b.subscriber_id=i.subscriber_id
           AND b.invoice_id=i.id AND b.adjustment_type='security_deposit_applied' AND b.state='applied'
           AND NOT EXISTS(SELECT 1 FROM public.financial_gl_entries e
            WHERE e.tenant_id=b.tenant_id AND e.site_id=b.site_id AND e.source_type='deposit_application'
              AND e.source_id=b.id::text AND e.source_revision=1
              AND e.accounting_policy_version='subscriber-refundable-deposit-application-candidate-v1'
              AND (SELECT count(*) FROM public.financial_gl_lines gl WHERE gl.entry_id=e.id)=2
              AND EXISTS(SELECT 1 FROM public.financial_gl_lines gl WHERE gl.entry_id=e.id
                AND gl.account_code='2260' AND gl.side='debit' AND gl.amount=b.amount)
              AND EXISTS(SELECT 1 FROM public.financial_gl_lines gl WHERE gl.entry_id=e.id
                AND gl.account_code='1200' AND gl.side='credit' AND gl.amount=b.amount)))
     ))$a$;
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_INVOICE_INTEGRITY_ANCHOR_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor);
 old_anchor:='''creditApplied'',i.credit_applied_amount,';
 new_anchor:='''creditApplied'',0::numeric(14,2),';
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_INVOICE_FINGERPRINT_ANCHOR_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF before_metadata IS DISTINCT FROM after_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_INVOICE_INTEGRITY_METADATA_DRIFT'; END IF;
 fn:=to_regprocedure('public.powerhub_financial_gl_source_integrity(bigint,bigint,text)');
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 old_anchor:='''stock_movement'',''payroll'',''payroll_payment'') THEN';
 new_anchor:='''stock_movement'',''payroll'',''payroll_payment'',''deposit_application'') THEN';
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_SOURCE_INTEGRITY_ANCHOR_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF before_metadata IS DISTINCT FROM after_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_SOURCE_INTEGRITY_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_SOURCE_INTEGRITY_CANDIDATE_INSTALL_PASS';
END $deposit_integrity$;
-- Distinguish receipt, refund and noncash application in source coverage.
DO $deposit_coverage$
DECLARE fn oid; original text; expected text; before_metadata jsonb; after_metadata jsonb;
 old_anchor text; new_anchor text;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable deposit coverage only'; END IF;
 fn:=to_regprocedure('public.powerhub_financial_gl_source_coverage_raw(bigint,bigint,text)');
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 old_anchor:=$a$ v_payment_ledger_mismatches bigint;v_payment_missing_ledger bigint;$a$;
 new_anchor:=$a$ v_payment_ledger_mismatches bigint;v_payment_missing_ledger bigint;
 v_deposit_applications bigint;v_deposit_applications_missing bigint;$a$;
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_COVERAGE_DECLARATION_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor);
 old_anchor:=$a$          coalesce(p.invoice_applied_amount,0)+
            coalesce(p.subscriber_credit_amount,0)<>p.amount OR$a$;
 new_anchor:=$a$          (CASE WHEN p.payment_purpose IN ('security_deposit','security_deposit_refund')
             THEN p.invoice_id IS NOT NULL OR coalesce(p.invoice_applied_amount,0)<>0
                 OR coalesce(p.subscriber_credit_amount,0)<>0
             ELSE coalesce(p.invoice_applied_amount,0)+coalesce(p.subscriber_credit_amount,0)<>p.amount
           END) OR$a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_COVERAGE_AMOUNT_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 old_anchor:=$a$        a.site_id=p.site_id AND a.transaction_type='collection') AS correct_count,$a$;
 new_anchor:=$a$        a.site_id=p.site_id AND a.transaction_type=CASE
          WHEN p.payment_purpose='security_deposit_refund' THEN 'withdrawal'
          WHEN p.payment_purpose='security_deposit' THEN 'deposit'
          ELSE 'collection' END) AS correct_count,$a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_COVERAGE_MOVEMENT_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 old_anchor:=$a$ v_missing:=v_invoice_unposted+v_invoice_missing_cycle+v_payments_unposted+$a$;
 new_anchor:=$a$ SELECT count(*),count(*) FILTER(WHERE NOT EXISTS(
   SELECT 1 FROM public.financial_gl_entries e
   WHERE e.tenant_id=b.tenant_id AND e.site_id=b.site_id
     AND e.source_type='deposit_application' AND e.source_id=b.id::text
     AND e.source_revision=1 AND e.period<=p_period
     AND e.accounting_policy_version='subscriber-refundable-deposit-application-candidate-v1'))
 INTO v_deposit_applications,v_deposit_applications_missing
 FROM public.billing_adjustments b
 WHERE b.tenant_id=p_tenant_id AND b.site_id=p_site_id
   AND b.adjustment_type='security_deposit_applied' AND b.state='applied'
   AND b.created_at<v_end;
 v_missing:=v_deposit_applications_missing+v_invoice_unposted+v_invoice_missing_cycle+v_payments_unposted+$a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_COVERAGE_MISSING_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 old_anchor:='    ''payments'',jsonb_build_object(''inScope'',v_payments_total,';
 new_anchor:=$a$    'depositApplications',jsonb_build_object('throughPeriod',v_deposit_applications,
      'missingGL',v_deposit_applications_missing),
    'payments',jsonb_build_object('inScope',v_payments_total,$a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_COVERAGE_REPORT_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF before_metadata IS DISTINCT FROM after_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_DEPOSIT_COVERAGE_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_DEPOSIT_SOURCE_COVERAGE_CANDIDATE_INSTALL_PASS';
END $deposit_coverage$;

-- Use the same restored-lot proof for both FIFO application and refund.
-- The restoration relation is read-only to service_role until an atomic
-- correction writer, invoice and GL acceptance are installed.
DO $restored_lot_allocator$
DECLARE fn oid:=to_regprocedure('public.powerhub_refund_subscriber_security_deposit(bigint,bigint,bigint,bigint,numeric,text,bigint,text,text,uuid,boolean)');
 original text; expected text; before_metadata jsonb; after_metadata jsonb; old_anchor text; new_anchor text;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable restored lot allocator only'; END IF;
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 old_anchor:=$a$      select coalesce(sum(r.amount),0)::numeric(14,2) into v_receipt_used
      from public.subscriber_balance_ledger r
      where r.source_ledger_id=v_receipt.id and r.entry_type in ('application','refund');$a$;
 new_anchor:=$a$      v_receipt_used:=v_receipt.amount-public.powerhub_cba_deposit_receipt_lot_balance(
       p_tenant_id,p_site_id,p_subscriber_id,v_receipt.id,'infinity'::timestamptz);$a$;
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>2
 THEN RAISE EXCEPTION 'CB_A_RESTORED_LOT_ALLOCATOR_ANCHOR_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF before_metadata IS DISTINCT FROM after_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_RESTORED_LOT_ALLOCATOR_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_LOT_ALLOCATOR_INSTALL_PASS; two FIFO paths; no execution approval';
END $restored_lot_allocator$;

-- Reuse the same scoped restoration proof when validating GL source lots.
-- Otherwise a valid second allocation after restoration would appear to
-- exceed the original receipt. Do not change source fingerprints or lines.
DO $restored_lot_gl_validation$
DECLARE fn oid:=to_regprocedure('public.powerhub_financial_gl_source_plan(bigint,bigint,text,bigint)');
 original text; expected text; before_metadata jsonb; after_metadata jsonb;
 old_anchor text; new_anchor text;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable restored lot GL only'; END IF;
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 old_anchor:=$a$(SELECT coalesce(sum(used.amount),0) FROM public.subscriber_balance_ledger used
           WHERE used.source_ledger_id=r.id AND used.balance_type='security_deposit'
             AND used.entry_type IN ('application','refund') AND used.direction='debit')>r.amount$a$;
 new_anchor:=$a$CASE WHEN r.id IS NULL OR r.tenant_id IS DISTINCT FROM p_tenant_id
       OR r.site_id IS DISTINCT FROM p_site_id OR r.subscriber_id IS DISTINCT FROM pay.subscriber_id
       OR r.balance_type IS DISTINCT FROM 'security_deposit' OR r.entry_type IS DISTINCT FROM 'receipt'
       OR r.direction IS DISTINCT FROM 'credit' THEN true
       ELSE public.powerhub_cba_deposit_receipt_lot_balance(p_tenant_id,p_site_id,pay.subscriber_id,r.id,'infinity'::timestamptz)<0 END$a$;
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_RESTORED_LOT_REFUND_GL_ANCHOR_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor);
 old_anchor:=$a$(SELECT coalesce(sum(u.amount),0)
          FROM public.subscriber_balance_ledger u WHERE u.source_ledger_id=r.id
            AND u.entry_type IN ('application','refund') AND u.direction='debit')>r.amount$a$;
 new_anchor:=$a$CASE WHEN r.id IS NULL OR r.tenant_id IS DISTINCT FROM b.tenant_id
        OR r.site_id IS DISTINCT FROM b.site_id OR r.subscriber_id IS DISTINCT FROM b.subscriber_id
        OR r.balance_type IS DISTINCT FROM 'security_deposit' OR r.entry_type IS DISTINCT FROM 'receipt'
        OR r.direction IS DISTINCT FROM 'credit' THEN true
        ELSE public.powerhub_cba_deposit_receipt_lot_balance(b.tenant_id,b.site_id,b.subscriber_id,r.id,'infinity'::timestamptz)<0 END$a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_RESTORED_LOT_APPLICATION_GL_ANCHOR_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF before_metadata IS DISTINCT FROM after_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected
 THEN RAISE EXCEPTION 'CB_A_RESTORED_LOT_GL_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_RESTORED_LOT_GL_VALIDATION_INSTALL_PASS; refund and application; source fingerprints unchanged';
END $restored_lot_gl_validation$;

-- Install source-backed noncash reversal as a distinct immutable GL source.
DO $application_reversal$
DECLARE fn oid; original text; expected text; before_metadata jsonb; after_metadata jsonb;
 old_anchor text; new_anchor text; n integer;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable application reversal only'; END IF;
 SELECT pg_get_constraintdef(c.oid) INTO STRICT original FROM pg_constraint c
 WHERE c.conrelid='public.financial_gl_entries'::regclass
 AND c.conname='financial_gl_entries_source_type_check' AND c.convalidated;
 old_anchor:='''deposit_application''::text]';
 new_anchor:='''deposit_application''::text, ''deposit_application_reversal''::text]';
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1
 THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_CHECK_DRIFT'; END IF;
 EXECUTE 'ALTER TABLE public.financial_gl_entries DROP CONSTRAINT financial_gl_entries_source_type_check';
 EXECUTE 'ALTER TABLE public.financial_gl_entries ADD CONSTRAINT financial_gl_entries_source_type_check '||replace(original,old_anchor,new_anchor);
 fn:=to_regprocedure('public.powerhub_financial_gl_source_plan(bigint,bigint,text,bigint)');
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 expected:=original;
 old_anchor:='''account_movement'',''deposit_application'')';
 new_anchor:='''account_movement'',''deposit_application'',''deposit_application_reversal'')';
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1 THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_SCOPE_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 old_anchor:=$a$ IF p_source_type='deposit_application' THEN$a$;
 new_anchor:=$a$ IF p_source_type='deposit_application_reversal' THEN
  v_payload:=public.powerhub_cba_deposit_application_reversal_payload(p_tenant_id,p_site_id,p_source_id);
  v_amount:=(v_payload->'request'->>'amount')::numeric;
  v_period:=v_payload->'execution'->>'period';
  v_reversal_id:=(v_payload->'request'->>'original_gl_id')::bigint;
  v_lines:=jsonb_build_array(jsonb_build_object('code','1200','side','debit','amount',v_amount),
    jsonb_build_object('code','2260','side','credit','amount',v_amount));
  v_policy:='subscriber-refundable-deposit-application-reversal-candidate-v1';
 ELSIF p_source_type='deposit_application' THEN$a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1 THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_BRANCH_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 old_anchor:=$a$AND inv.credit_applied_amount>=b.amount$a$;
 new_anchor:=$a$AND (inv.credit_applied_amount>=b.amount OR EXISTS(
    SELECT 1 FROM public.financial_deposit_application_corrections_cba c
    JOIN public.financial_deposit_application_executions_cba x ON x.operation_id=c.operation_id
    JOIN public.financial_gl_entries e ON e.tenant_id=c.tenant_id AND e.site_id=c.site_id
       AND e.reverses_entry_id=c.original_gl_id AND e.source_type='deposit_application_reversal'
       AND e.source_id=c.adjustment_id::text
    WHERE c.tenant_id=b.tenant_id AND c.site_id=b.site_id AND c.adjustment_id=b.id
      AND c.invoice_id=b.invoice_id AND c.amount=b.amount
      AND e.source_fingerprint=encode(sha256(convert_to(public.powerhub_cba_deposit_application_reversal_payload(c.tenant_id,c.site_id,c.adjustment_id)::text,'UTF8')),'hex')))$a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1 THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_ORIGINAL_REPLAY_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 old_anchor:=$a$OR (i.credit_applied_amount<>0 AND ($a$;
 new_anchor:=$a$OR ((i.credit_applied_amount<>0 OR EXISTS(SELECT 1 FROM public.billing_adjustments b
      WHERE b.tenant_id=i.tenant_id AND b.site_id=i.site_id AND b.invoice_id=i.id
        AND b.adjustment_type='security_deposit_applied' AND b.state='applied')) AND ($a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1 THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_INVOICE_GUARD_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 old_anchor:=$a$AND b.invoice_id=i.id AND b.adjustment_type='security_deposit_applied' AND b.state='applied')
       OR EXISTS$a$;
 new_anchor:=$a$AND b.invoice_id=i.id AND b.adjustment_type='security_deposit_applied' AND b.state='applied')
       -(SELECT coalesce(sum(c.amount),0) FROM public.financial_deposit_application_corrections_cba c
        JOIN public.financial_deposit_application_executions_cba x ON x.operation_id=c.operation_id
        JOIN public.financial_gl_entries e ON e.tenant_id=c.tenant_id AND e.site_id=c.site_id
          AND e.reverses_entry_id=c.original_gl_id AND e.source_type='deposit_application_reversal'
          AND e.source_id=c.adjustment_id::text
        WHERE c.tenant_id=i.tenant_id AND c.site_id=i.site_id AND c.invoice_id=i.id
          AND e.source_fingerprint=encode(sha256(convert_to(public.powerhub_cba_deposit_application_reversal_payload(c.tenant_id,c.site_id,c.adjustment_id)::text,'UTF8')),'hex'))
       OR EXISTS$a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1 THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_INVOICE_NET_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF before_metadata IS DISTINCT FROM after_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_PLAN_METADATA_DRIFT'; END IF;
 fn:=to_regprocedure('public.powerhub_financial_gl_source_integrity(bigint,bigint,text)');
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 old_anchor:='''payroll_payment'',''deposit_application'') THEN';
 new_anchor:='''payroll_payment'',''deposit_application'',''deposit_application_reversal'') THEN';
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1 THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_INTEGRITY_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor); EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF before_metadata IS DISTINCT FROM after_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_INTEGRITY_METADATA_DRIFT'; END IF;
 fn:=to_regprocedure('public.powerhub_financial_gl_reversal_source_proof(bigint,bigint,bigint,bigint)');
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 old_anchor:=$a$ IF o.source_type='supplier_ledger' OR r.source_type='supplier_ledger' THEN$a$;
 new_anchor:=$a$ IF o.source_type='deposit_application' OR r.source_type='deposit_application_reversal' THEN
   IF o.source_type<>'deposit_application' OR r.source_type<>'deposit_application_reversal'
     OR o.source_id IS DISTINCT FROM r.source_id OR r.source_id !~ '^[0-9]{1,18}$'
     OR r.accounting_policy_version<>'subscriber-refundable-deposit-application-reversal-candidate-v1'
   THEN RETURN 'BLOCKED_INTEGRITY'; END IF;
   BEGIN
    IF r.source_fingerprint IS DISTINCT FROM encode(sha256(convert_to(
       public.powerhub_cba_deposit_application_reversal_payload(p_tenant_id,p_site_id,r.source_id::bigint)::text,'UTF8')),'hex')
    THEN RETURN 'BLOCKED_INTEGRITY'; END IF;
   EXCEPTION WHEN SQLSTATE '22023' OR SQLSTATE '23514' OR SQLSTATE 'P0002' THEN RETURN 'BLOCKED_INTEGRITY'; END;
   RETURN 'SOURCE_BACKED_REVERSAL_VALID';
 END IF;
 IF o.source_type='supplier_ledger' OR r.source_type='supplier_ledger' THEN$a$;
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1 THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_PROOF_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor); EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF before_metadata IS DISTINCT FROM after_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected THEN RAISE EXCEPTION 'CB_A_APPLICATION_REVERSAL_PROOF_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_APPLICATION_REVERSAL_SOURCE_INSTALL_PASS; disposable only';
END $application_reversal$;

-- Include approved reversal sources in coverage; an execution without its
-- exact journal remains missing evidence rather than disappearing from totals.
DO $application_reversal_coverage$
DECLARE fn oid:=to_regprocedure('public.powerhub_financial_gl_source_coverage_raw(bigint,bigint,text)');
 original text; expected text; before_metadata jsonb; after_metadata jsonb; old_anchor text; new_anchor text;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' OR current_user<>'postgres'
 THEN RAISE EXCEPTION 'disposable reversal coverage only'; END IF;
 SELECT to_jsonb(p)-'prosrc',pg_get_functiondef(p.oid) INTO STRICT before_metadata,original FROM pg_proc p WHERE p.oid=fn;
 old_anchor:=$a$v_deposit_applications bigint;v_deposit_applications_missing bigint;$a$;
 new_anchor:=$a$v_deposit_applications bigint;v_deposit_applications_missing bigint;
 v_deposit_reversals bigint;v_deposit_reversals_missing bigint;$a$;
 IF (length(original)-length(replace(original,old_anchor,'')))/length(old_anchor)<>1 THEN RAISE EXCEPTION 'CB_A_REVERSAL_COVERAGE_DECLARATION_DRIFT'; END IF;
 expected:=replace(original,old_anchor,new_anchor);
 old_anchor:=$a$ v_missing:=v_deposit_applications_missing+v_invoice_unposted+$a$;
 new_anchor:=$a$ SELECT count(*),count(*) FILTER(WHERE NOT EXISTS(
   SELECT 1 FROM public.financial_gl_entries e
   WHERE e.tenant_id=c.tenant_id AND e.site_id=c.site_id
     AND e.source_type='deposit_application_reversal' AND e.source_id=c.adjustment_id::text
     AND e.source_revision=1 AND e.period<=p_period AND e.reverses_entry_id=c.original_gl_id
     AND public.powerhub_financial_gl_reversal_source_proof(c.tenant_id,c.site_id,c.original_gl_id,e.id)='SOURCE_BACKED_REVERSAL_VALID'))
 INTO v_deposit_reversals,v_deposit_reversals_missing
 FROM public.financial_deposit_application_corrections_cba c
 JOIN public.financial_deposit_application_executions_cba x ON x.operation_id=c.operation_id
 WHERE c.tenant_id=p_tenant_id AND c.site_id=p_site_id AND x.approved_at<v_end;
 v_missing:=v_deposit_reversals_missing+v_deposit_applications_missing+v_invoice_unposted+$a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1 THEN RAISE EXCEPTION 'CB_A_REVERSAL_COVERAGE_COUNT_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 old_anchor:=$a$    'depositApplications',jsonb_build_object('throughPeriod',v_deposit_applications,$a$;
 new_anchor:=$a$    'depositApplicationReversals',jsonb_build_object('throughPeriod',v_deposit_reversals,
      'missingGL',v_deposit_reversals_missing),
    'depositApplications',jsonb_build_object('throughPeriod',v_deposit_applications,$a$;
 IF (length(expected)-length(replace(expected,old_anchor,'')))/length(old_anchor)<>1 THEN RAISE EXCEPTION 'CB_A_REVERSAL_COVERAGE_REPORT_DRIFT'; END IF;
 expected:=replace(expected,old_anchor,new_anchor);
 EXECUTE expected;
 SELECT to_jsonb(p)-'prosrc' INTO STRICT after_metadata FROM pg_proc p WHERE p.oid=fn;
 IF before_metadata IS DISTINCT FROM after_metadata OR pg_get_functiondef(fn) IS DISTINCT FROM expected THEN RAISE EXCEPTION 'CB_A_REVERSAL_COVERAGE_METADATA_DRIFT'; END IF;
 RAISE NOTICE 'PR359_CBA_APPLICATION_REVERSAL_COVERAGE_INSTALL_PASS';
END $application_reversal_coverage$;
COMMIT;
