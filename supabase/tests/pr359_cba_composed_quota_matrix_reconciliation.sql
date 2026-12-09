-- Final read-only reconciliation after all 30 committed quota race cases.
-- Independently count stored business outcomes, not the individual PASS markers.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
DO $matrix_reconciliation$
DECLARE
 fixture record; quota record; actual_active bigint; expected_readings integer;
 expected_deposits integer; expected_claims integer; checked integer:=0;
 total_active bigint:=0; total_readings bigint:=0; total_deposits bigint:=0;
 total_claims bigint:=0; total_collections numeric:=0;
BEGIN
 IF current_database()<>'pr359_runtime_integration_test' THEN
  RAISE EXCEPTION 'disposable matrix reconciliation only';
 END IF;
 FOR fixture IN
  WITH writers(name) AS (VALUES ('plain'),('opening'),('offline'),('deposit'),('restore'),('bulk')),
  expected AS (
   SELECT CASE WHEN a.name='plain' AND b.name='opening' THEN 'manual-two'
               WHEN a.name='opening' AND b.name='plain' THEN 'reverse-two'
               ELSE a.name||'-'||b.name END AS suffix, a.name AS winner
   FROM writers a CROSS JOIN writers b WHERE a.name<>b.name
  )
  SELECT e.suffix,e.winner,t.id AS tenant_id,s.id AS site_id
  FROM expected e LEFT JOIN public.tenants t ON t.slug='cba-quota-race-fixture-'||e.suffix
  LEFT JOIN public.sites s ON s.tenant_id=t.id
  ORDER BY e.suffix
 LOOP
  IF fixture.tenant_id IS NULL OR fixture.site_id IS NULL THEN
   RAISE EXCEPTION 'CB_A_MATRIX_RECONCILIATION_MISSING_FIXTURE';
  END IF;
  SELECT * INTO STRICT quota FROM public.powerhub_subscriber_quota_summary_v2(fixture.tenant_id);
  SELECT count(*) INTO actual_active FROM public.subscribers s
    WHERE s.tenant_id=fixture.tenant_id AND s.archived_at IS NULL;
  expected_readings:=CASE WHEN fixture.winner='opening' THEN 1 ELSE 0 END;
  expected_deposits:=CASE WHEN fixture.winner='deposit' THEN 1 ELSE 0 END;
  expected_claims:=CASE WHEN fixture.winner='offline' THEN 1 ELSE 0 END;
  IF actual_active<>2
   OR ROW(quota.current_count,quota.quota_limit,quota.remaining,quota.can_create) IS DISTINCT FROM ROW(2,2,0,false)
   OR EXISTS(SELECT 1 FROM public.subscribers s WHERE s.tenant_id=fixture.tenant_id AND s.site_id IS DISTINCT FROM fixture.site_id)
   OR (SELECT count(*) FROM public.meter_readings m WHERE m.tenant_id=fixture.tenant_id)<>expected_readings
   OR (SELECT count(*) FROM public.meter_readings m JOIN public.subscribers s ON s.id=m.subscriber_id AND s.tenant_id=m.tenant_id AND s.site_id=m.site_id
       WHERE m.tenant_id=fixture.tenant_id AND m.site_id=fixture.site_id AND m.is_opening_baseline AND m.status='approved' AND m.reading_value=10 AND m.consumption_kwh=0)<>expected_readings
   OR EXISTS(SELECT 1 FROM public.invoices i WHERE i.tenant_id=fixture.tenant_id)
   OR (SELECT count(*) FROM public.powerhub_offline_number_claims c WHERE c.tenant_id=fixture.tenant_id)<>expected_claims
   OR (SELECT count(*) FROM public.payments p WHERE p.tenant_id=fixture.tenant_id)<>expected_deposits
   OR (SELECT count(*) FROM public.payments p JOIN public.subscribers s ON s.id=p.subscriber_id AND s.tenant_id=p.tenant_id AND s.site_id=p.site_id
       WHERE p.tenant_id=fixture.tenant_id AND p.site_id=fixture.site_id AND p.payment_purpose='security_deposit' AND p.amount=75 AND p.status='completed')<>expected_deposits
   OR (SELECT count(*) FROM public.account_transactions t WHERE t.tenant_id=fixture.tenant_id)<>expected_deposits
   OR (SELECT count(*) FROM public.account_transactions t JOIN public.payments p ON p.id=t.related_payment_id AND p.tenant_id=t.tenant_id
       WHERE t.tenant_id=fixture.tenant_id AND t.amount=75)<>expected_deposits
   OR (SELECT count(*) FROM public.subscriber_balance_ledger l WHERE l.tenant_id=fixture.tenant_id)<>expected_deposits
   OR (SELECT count(*) FROM public.subscriber_balance_ledger l JOIN public.payments p ON p.id=l.payment_id AND p.tenant_id=l.tenant_id
       WHERE l.tenant_id=fixture.tenant_id AND l.balance_type='security_deposit' AND l.entry_type='receipt' AND l.direction='credit' AND l.amount=75)<>expected_deposits
  THEN RAISE EXCEPTION 'CB_A_MATRIX_RECONCILIATION_MISMATCH: %',fixture.suffix; END IF;
  checked:=checked+1;
  total_active:=total_active+actual_active;
  total_readings:=total_readings+(SELECT count(*) FROM public.meter_readings WHERE tenant_id=fixture.tenant_id);
  total_deposits:=total_deposits+(SELECT count(*) FROM public.payments WHERE tenant_id=fixture.tenant_id);
  total_claims:=total_claims+(SELECT count(*) FROM public.powerhub_offline_number_claims WHERE tenant_id=fixture.tenant_id);
  total_collections:=total_collections+(SELECT coalesce(sum(amount),0) FROM public.account_transactions WHERE tenant_id=fixture.tenant_id);
 END LOOP;
 IF checked<>30 OR total_active<>60 OR total_readings<>5 OR total_deposits<>5 OR total_claims<>5 OR total_collections<>375
  OR (SELECT count(*) FROM public.tenants WHERE slug LIKE 'cba-quota-race-fixture-%')<>30
 THEN RAISE EXCEPTION 'CB_A_MATRIX_RECONCILIATION_TOTALS'; END IF;
 RAISE NOTICE 'PR359_CBA_MATRIX_FINAL_RECONCILIATION_PASS cases=30 active=60 opening_readings=5 deposits=5 claims=5 collections=375; local only';
END $matrix_reconciliation$;
ROLLBACK;
