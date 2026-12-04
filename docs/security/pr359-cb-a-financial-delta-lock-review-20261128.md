# PR359 — financial / delta lock boundary review (2026-11-28)

Read-only Staging catalog definitions on review parent `d0ed3f099c26672558a6a9af2e4a484d4843a480`. Scope is static statement order, not proof of full runtime locking or hosted acceptance.

| Boundary | Observed order / risk |
| --- | --- |
| D4 accrual guard | Collects old/new and historical correction scopes; sorts tenant/site/month before advisory lock `powerhub:accrual-period:`. |
| Settlement source guard | Sorts tenant/site/mode/time/date; uses separate `powerhub-financial-settlement-site:` advisory lock before locked-period checks. |
| Stock RPCs | Stock-operation and warehouse/item advisory locks precede source writes; source triggers may then acquire financial locks. |
| Delta appenders | Scope-state row lock then journal insert and retention. Two transactions may acquire distinct scopes in reverse order. |
| Realtime | Scope-state AFTER INSERT/UPDATE trigger calls private broadcaster; invokes `realtime.send` for site and tenant topics. Hosted runtime transaction effects are not certified by disposable appender fixtures. |

Candidate characterization in `supabase/tests/pr359_real_fuel_rpc_deadlock.sh`: two actual appender functions, two scopes, observe blocking using pg_blocking_pids, require real 40P01 in reverse order; compare full scope/journal fingerprints before/after both rollbacks. Consistent order case requires both transactions to complete and reuse next cursors after rollback. Synthetic delete journal entries never delete source rows. Pending CI, no global ordering or producer-path approval.

## Captured function definitions

### `private.powerhub_broadcast_delta_scope_revision()`

SHA-256: `36303923b80282f86680b1c7fc79d59fc5f1e36035dc1e5c84c346f76bbed923`

```sql
CREATE OR REPLACE FUNCTION private.powerhub_broadcast_delta_scope_revision()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_payload jsonb := jsonb_build_object('version', 1);
  v_site_topic text;
  v_tenant_topic text;
BEGIN
  IF TG_OP = 'UPDATE'
     AND NEW.last_cursor IS NOT DISTINCT FROM OLD.last_cursor
     AND NEW.retained_from_cursor IS NOT DISTINCT FROM OLD.retained_from_cursor THEN
    RETURN NEW;
  END IF;

  v_site_topic := 'powerhub:tenant:' || NEW.tenant_id::text || ':site:' || NEW.site_id::text;
  v_tenant_topic := 'powerhub:tenant:' || NEW.tenant_id::text || ':all';

  -- The marker intentionally contains no row data or entity identifiers.
  PERFORM realtime.send(v_payload, 'powerhub_delta_changed', v_site_topic, true);
  PERFORM realtime.send(v_payload, 'powerhub_delta_changed', v_tenant_topic, true);
  RETURN NEW;
END
$function$
```

### `public.powerhub_financial_accrual_guard_d4_sources()`

SHA-256: `a6aa56a29c3e420b7ec2ae04c5fd039ff2b6581eeafa8d1b0993ca4b3165485c`

```sql
CREATE OR REPLACE FUNCTION public.powerhub_financial_accrual_guard_d4_sources()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'public', 'pg_temp'
AS $function$
DECLARE
  v_old jsonb; v_new jsonb; v_row jsonb;
  v_changed boolean:=true;
  v_scopes jsonb:='[]'::jsonb;
  v_tenant bigint;v_site bigint;v_period text;v_date text;
  v_parent bigint;v_ref_field text;v_ref_id bigint;v_ref record;
  v_scope record;
BEGIN
 IF TG_TABLE_NAME NOT IN
  ('payroll_runs','payroll_items','supplier_purchases','inventory_stock_movements')
 THEN RAISE EXCEPTION 'D4_UNSUPPORTED_SOURCE' USING ERRCODE='22023';END IF;
 IF TG_OP<>'INSERT' THEN v_old:=to_jsonb(OLD);END IF;
 IF TG_OP<>'DELETE' THEN v_new:=to_jsonb(NEW);END IF;

 IF TG_OP='UPDATE' THEN
  IF TG_TABLE_NAME='payroll_runs' THEN
   v_changed:=ROW(OLD.tenant_id,OLD.site_id,OLD.period,OLD.status,
     OLD.total_gross,OLD.total_deductions,OLD.total_net,
     OLD.paid_from_account_id,OLD.approved_by_user_id,OLD.paid_at)
   IS DISTINCT FROM ROW(NEW.tenant_id,NEW.site_id,NEW.period,NEW.status,
     NEW.total_gross,NEW.total_deductions,NEW.total_net,
     NEW.paid_from_account_id,NEW.approved_by_user_id,NEW.paid_at);
  ELSIF TG_TABLE_NAME='payroll_items' THEN
   v_changed:=ROW(OLD.payroll_run_id,OLD.employee_id,OLD.base_amount,
       OLD.extra_amount,OLD.advance_deduction,OLD.other_deduction,OLD.net_amount)
   IS DISTINCT FROM ROW(NEW.payroll_run_id,NEW.employee_id,NEW.base_amount,
       NEW.extra_amount,NEW.advance_deduction,NEW.other_deduction,NEW.net_amount);
  ELSIF TG_TABLE_NAME='supplier_purchases' THEN
   v_changed:=ROW(OLD.tenant_id,OLD.site_id,OLD.supplier_id,OLD.warehouse_id,
     OLD.invoice_date,OLD.status,OLD.subtotal_amount,OLD.discount_amount,
     OLD.tax_amount,OLD.other_charges_amount,OLD.total_amount,
     OLD.payment_mode,OLD.received_at,OLD.confirmed_at,OLD.cancelled_at,
     OLD.supplier_invoice_no)
   IS DISTINCT FROM ROW(NEW.tenant_id,NEW.site_id,NEW.supplier_id,NEW.warehouse_id,
     NEW.invoice_date,NEW.status,NEW.subtotal_amount,NEW.discount_amount,
     NEW.tax_amount,NEW.other_charges_amount,NEW.total_amount,
     NEW.payment_mode,NEW.received_at,NEW.confirmed_at,NEW.cancelled_at,
     NEW.supplier_invoice_no);
  ELSE
   v_changed:=ROW(OLD.tenant_id,OLD.site_id,OLD.item_id,OLD.warehouse_id,
     OLD.generator_id,OLD.movement_type,OLD.quantity,OLD.unit_cost,
     OLD.total_cost_amount,OLD.occurred_at,OLD.reversal_of_movement_id,
     OLD.corrects_movement_id,OLD.source_issue_movement_id,OLD.purchase_id,
     OLD.purchase_line_id,OLD.operation_key)
   IS DISTINCT FROM ROW(NEW.tenant_id,NEW.site_id,NEW.item_id,NEW.warehouse_id,
     NEW.generator_id,NEW.movement_type,NEW.quantity,NEW.unit_cost,
     NEW.total_cost_amount,NEW.occurred_at,NEW.reversal_of_movement_id,
     NEW.corrects_movement_id,NEW.source_issue_movement_id,NEW.purchase_id,
     NEW.purchase_line_id,NEW.operation_key);
  END IF;
 END IF;
 IF NOT v_changed THEN
  IF TG_OP='DELETE' THEN RETURN OLD;END IF;
  RETURN NEW;
 END IF;

 -- Both old and new financial scopes are locked in a stable order.
 FOR v_row IN
  SELECT v_old WHERE v_old IS NOT NULL
  UNION ALL SELECT v_new WHERE v_new IS NOT NULL
 LOOP
  IF TG_TABLE_NAME='payroll_items' THEN
   v_parent:=(v_row->>'payroll_run_id')::bigint;
   SELECT p.tenant_id,p.site_id,p.period INTO v_tenant,v_site,v_period
     FROM public.payroll_runs p WHERE p.id=v_parent;
   IF NOT FOUND THEN
     RAISE EXCEPTION 'D4_PAYROLL_PARENT_MISSING' USING ERRCODE='23503';
   END IF;
  ELSE
   v_tenant:=(v_row->>'tenant_id')::bigint;
   v_site:=(v_row->>'site_id')::bigint;
   IF TG_TABLE_NAME='payroll_runs' THEN
    v_period:=v_row->>'period';
   ELSIF TG_TABLE_NAME='supplier_purchases' THEN
    v_period:=to_char((v_row->>'invoice_date')::date,'YYYY-MM');
   ELSE
    v_period:=to_char(((v_row->>'occurred_at')::timestamptz AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM');
   END IF;
  END IF;
  IF v_tenant IS NULL OR v_tenant<=0 THEN
    RAISE EXCEPTION 'D4_INVALID_TENANT' USING ERRCODE='22023';END IF;
  -- Company-wide payroll_run (site_id NULL) is NOT a site-scoped source.
  -- It requires a separate central allocation/close design; do not invent
  -- allocation to a branch, nor assert that site close certifies it.
  IF v_site IS NOT NULL THEN
   IF v_site<=0 OR v_period IS NULL OR
      v_period !~ '^[0-9]{4}-(0[1-9]|1[0-2])$' OR left(v_period,4)='0000'
   THEN RAISE EXCEPTION 'D4_INVALID_SOURCE_SCOPE_OR_PERIOD' USING ERRCODE='22023'; END IF;
   v_scopes:=v_scopes||jsonb_build_array(jsonb_build_object(
     'tenant',v_tenant,'site',v_site,'period',v_period));
  END IF;

  -- Reversal/correction of a historical consumption changes the original
  -- month’s recognized cost even if the reversing movement is dated later.
  IF TG_TABLE_NAME='inventory_stock_movements' THEN
   FOREACH v_ref_field IN ARRAY ARRAY[
     'reversal_of_movement_id','corrects_movement_id','source_issue_movement_id'
   ] LOOP
     v_ref_id:=NULLIF(v_row->>v_ref_field,'')::bigint;
     IF v_ref_id IS NULL THEN CONTINUE;END IF;
     SELECT m.tenant_id,m.site_id,m.occurred_at INTO v_ref
       FROM public.inventory_stock_movements m WHERE m.id=v_ref_id;
     IF NOT FOUND OR v_ref.tenant_id IS DISTINCT FROM v_tenant
       OR v_ref.site_id IS DISTINCT FROM v_site THEN
       RAISE EXCEPTION 'D4_INVALID_CROSS_SCOPE_MOVEMENT_REFERENCE' USING ERRCODE='42501';
     END IF;
     v_scopes:=v_scopes||jsonb_build_array(jsonb_build_object(
       'tenant',v_ref.tenant_id,'site',v_ref.site_id,
       'period',to_char((v_ref.occurred_at AT TIME ZONE 'Asia/Gaza')::date,'YYYY-MM')));
   END LOOP;
  END IF;
 END LOOP;

 FOR v_scope IN
   SELECT DISTINCT x.tenant,x.site,x.period
   FROM jsonb_to_recordset(v_scopes) AS x(tenant bigint,site bigint,period text)
   ORDER BY x.tenant,x.site,x.period
 LOOP
   PERFORM pg_advisory_xact_lock(hashtextextended(
     'powerhub:accrual-period:'||v_scope.tenant||':'||v_scope.site||':'||v_scope.period,0));
   IF EXISTS(SELECT 1 FROM public.financial_accrual_period_reviews r
     WHERE r.tenant_id=v_scope.tenant AND r.site_id=v_scope.site
       AND r.period=v_scope.period AND r.status='locked')
   THEN RAISE EXCEPTION 'D4_ACCRUAL_SOURCE_PERIOD_LOCKED' USING ERRCODE='22023';
   END IF;
 END LOOP;
 IF TG_OP='DELETE' THEN RETURN OLD;END IF;
 RETURN NEW;
END
$function$
```

### `public.powerhub_guard_financial_settlement_source_write()`

SHA-256: `50cc6129d30067a49b4887036d432e6f6d30d0c38841fd5ca6dc4dcdcc63cd78`

```sql
CREATE OR REPLACE FUNCTION public.powerhub_guard_financial_settlement_source_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public', 'pg_temp'
AS $function$
DECLARE
  v_scopes jsonb := '[]'::jsonb;
  v_scope record;
  v_link record;
  v_locked boolean;
BEGIN
  CASE TG_TABLE_NAME
    WHEN 'payments' THEN
      IF TG_OP='UPDATE' THEN
        IF ROW(OLD.id,OLD.tenant_id,OLD.site_id,OLD.amount,OLD.invoice_applied_amount,
                 OLD.subscriber_credit_amount,OLD.payment_purpose,OLD.status,OLD.paid_at)
             IS NOT DISTINCT FROM
             ROW(NEW.id,NEW.tenant_id,NEW.site_id,NEW.amount,NEW.invoice_applied_amount,
                 NEW.subscriber_credit_amount,NEW.payment_purpose,NEW.status,NEW.paid_at) THEN
          RETURN NEW;
        END IF;
      END IF;

      IF TG_OP<>'INSERT' THEN
        IF OLD.status='completed' THEN
        v_scopes := v_scopes || jsonb_build_array(jsonb_build_object(
          'tenant_id',OLD.tenant_id,'site_id',OLD.site_id,
          'guard_mode','timestamp','event_at',OLD.paid_at
        ));
        END IF;
      END IF;
      IF TG_OP<>'DELETE' THEN
        IF NEW.status='completed' THEN
        v_scopes := v_scopes || jsonb_build_array(jsonb_build_object(
          'tenant_id',NEW.tenant_id,'site_id',NEW.site_id,
          'guard_mode','timestamp','event_at',NEW.paid_at
        ));
        END IF;
      END IF;

    WHEN 'inventory_stock_movements' THEN
      IF TG_OP='UPDATE' THEN
        IF ROW(OLD.id,OLD.tenant_id,OLD.site_id,OLD.movement_type,OLD.quantity,OLD.unit_cost,
                 OLD.total_cost_amount,OLD.occurred_at,OLD.reversal_of_movement_id,
                 OLD.corrects_movement_id,OLD.source_issue_movement_id)
             IS NOT DISTINCT FROM
             ROW(NEW.id,NEW.tenant_id,NEW.site_id,NEW.movement_type,NEW.quantity,NEW.unit_cost,
                 NEW.total_cost_amount,NEW.occurred_at,NEW.reversal_of_movement_id,
                 NEW.corrects_movement_id,NEW.source_issue_movement_id) THEN
          RETURN NEW;
        END IF;
      END IF;
      IF TG_OP<>'INSERT' THEN
        v_scopes:=v_scopes||jsonb_build_array(jsonb_build_object(
          'tenant_id',OLD.tenant_id,'site_id',OLD.site_id,
          'guard_mode','timestamp','event_at',OLD.occurred_at
        ));
      END IF;
      IF TG_OP<>'DELETE' THEN
        v_scopes:=v_scopes||jsonb_build_array(jsonb_build_object(
          'tenant_id',NEW.tenant_id,'site_id',NEW.site_id,
          'guard_mode','timestamp','event_at',NEW.occurred_at
        ));
      END IF;

    WHEN 'expenses' THEN
      IF TG_OP='UPDATE' THEN
        IF ROW(OLD.id,OLD.tenant_id,OLD.site_id,OLD.amount,OLD.category,OLD.occurred_at)
             IS NOT DISTINCT FROM
             ROW(NEW.id,NEW.tenant_id,NEW.site_id,NEW.amount,NEW.category,NEW.occurred_at) THEN
          RETURN NEW;
        END IF;
      END IF;

      IF TG_OP<>'INSERT' THEN
        v_scopes := v_scopes || jsonb_build_array(jsonb_build_object(
          'tenant_id',OLD.tenant_id,'site_id',OLD.site_id,
          'guard_mode','timestamp','event_at',OLD.occurred_at
        ));
      END IF;
      IF TG_OP<>'DELETE' THEN
        v_scopes := v_scopes || jsonb_build_array(jsonb_build_object(
          'tenant_id',NEW.tenant_id,'site_id',NEW.site_id,
          'guard_mode','timestamp','event_at',NEW.occurred_at
        ));
      END IF;

    WHEN 'account_transactions' THEN
      IF TG_OP='UPDATE' THEN
        IF ROW(OLD.id,OLD.tenant_id,OLD.site_id,OLD.account_id,OLD.transaction_type,
                 OLD.amount,OLD.occurred_at,OLD.related_payment_id,OLD.related_expense_id,
                 OLD.related_supplier_payment_id,OLD.related_supplier_return_id)
             IS NOT DISTINCT FROM
             ROW(NEW.id,NEW.tenant_id,NEW.site_id,NEW.account_id,NEW.transaction_type,
                 NEW.amount,NEW.occurred_at,NEW.related_payment_id,NEW.related_expense_id,
                 NEW.related_supplier_payment_id,NEW.related_supplier_return_id) THEN
          RETURN NEW;
        END IF;
      END IF;

      IF TG_OP<>'INSERT' THEN
        v_scopes := v_scopes || jsonb_build_array(jsonb_build_object(
          'tenant_id',OLD.tenant_id,'site_id',OLD.site_id,
          'guard_mode','account_transaction','event_at',OLD.occurred_at
        ));
      END IF;
      IF TG_OP<>'DELETE' THEN
        v_scopes := v_scopes || jsonb_build_array(jsonb_build_object(
          'tenant_id',NEW.tenant_id,'site_id',NEW.site_id,
          'guard_mode','account_transaction','event_at',NEW.occurred_at
        ));
      END IF;

    WHEN 'supplier_payments' THEN
      IF TG_OP='UPDATE' THEN
        IF ROW(OLD.id,OLD.tenant_id,OLD.site_id,OLD.amount,OLD.payment_date,
                 OLD.status,OLD.account_transaction_id)
             IS NOT DISTINCT FROM
             ROW(NEW.id,NEW.tenant_id,NEW.site_id,NEW.amount,NEW.payment_date,
                 NEW.status,NEW.account_transaction_id) THEN
          RETURN NEW;
        END IF;
      END IF;

      IF TG_OP<>'INSERT' THEN
        IF OLD.status='posted' THEN
        v_scopes := v_scopes || jsonb_build_array(jsonb_build_object(
          'tenant_id',OLD.tenant_id,'site_id',OLD.site_id,
          'guard_mode','utc_date','event_date',OLD.payment_date
        ));
        END IF;
      END IF;
      IF TG_OP<>'DELETE' THEN
        IF NEW.status='posted' THEN
        v_scopes := v_scopes || jsonb_build_array(jsonb_build_object(
          'tenant_id',NEW.tenant_id,'site_id',NEW.site_id,
          'guard_mode','utc_date','event_date',NEW.payment_date
        ));
        END IF;
      END IF;

    WHEN 'supplier_purchase_returns' THEN
      IF TG_OP='UPDATE' THEN
        IF ROW(OLD.id,OLD.tenant_id,OLD.site_id,OLD.status,OLD.return_date,
                 OLD.total_credit_amount,OLD.refund_amount)
             IS NOT DISTINCT FROM
             ROW(NEW.id,NEW.tenant_id,NEW.site_id,NEW.status,NEW.return_date,
                 NEW.total_credit_amount,NEW.refund_amount) THEN
          RETURN NEW;
        END IF;
      END IF;

      IF TG_OP<>'INSERT' THEN
        IF OLD.status='posted' THEN
        v_scopes := v_scopes || jsonb_build_array(jsonb_build_object(
          'tenant_id',OLD.tenant_id,'site_id',OLD.site_id,
          'guard_mode','utc_date','event_date',OLD.return_date
        ));
        END IF;
      END IF;
      IF TG_OP<>'DELETE' THEN
        IF NEW.status='posted' THEN
        v_scopes := v_scopes || jsonb_build_array(jsonb_build_object(
          'tenant_id',NEW.tenant_id,'site_id',NEW.site_id,
          'guard_mode','utc_date','event_date',NEW.return_date
        ));
        END IF;
      END IF;

    WHEN 'supplier_purchases' THEN
      IF TG_OP='UPDATE' THEN
        IF ROW(OLD.id,OLD.tenant_id,OLD.site_id,OLD.status,OLD.invoice_date,OLD.total_amount)
             IS NOT DISTINCT FROM
             ROW(NEW.id,NEW.tenant_id,NEW.site_id,NEW.status,NEW.invoice_date,NEW.total_amount) THEN
          RETURN NEW;
        END IF;
      END IF;

      IF TG_OP<>'INSERT' THEN
        IF OLD.status IN ('confirmed','partially_received','received') THEN
        v_scopes := v_scopes || jsonb_build_array(jsonb_build_object(
          'tenant_id',OLD.tenant_id,'site_id',OLD.site_id,
          'guard_mode','utc_date','event_date',OLD.invoice_date
        ));
        END IF;
      END IF;
      IF TG_OP<>'DELETE' THEN
        IF NEW.status IN ('confirmed','partially_received','received') THEN
        v_scopes := v_scopes || jsonb_build_array(jsonb_build_object(
          'tenant_id',NEW.tenant_id,'site_id',NEW.site_id,
          'guard_mode','utc_date','event_date',NEW.invoice_date
        ));
        END IF;
      END IF;

    WHEN 'company_accounts' THEN
      IF TG_OP='UPDATE' THEN
        IF ROW(OLD.id,OLD.tenant_id,OLD.opening_balance,OLD.created_at)
             IS NOT DISTINCT FROM
             ROW(NEW.id,NEW.tenant_id,NEW.opening_balance,NEW.created_at) THEN
          RETURN NEW;
        END IF;
      END IF;

      IF TG_OP<>'INSERT' THEN
        FOR v_link IN
          SELECT cas.tenant_id,cas.site_id
          FROM public.company_account_sites cas
          WHERE cas.tenant_id=OLD.tenant_id AND cas.account_id=OLD.id
          ORDER BY cas.tenant_id,cas.site_id
        LOOP
          v_scopes := v_scopes || jsonb_build_array(jsonb_build_object(
            'tenant_id',v_link.tenant_id,'site_id',v_link.site_id,'guard_mode','all'
          ));
        END LOOP;
      END IF;
      IF TG_OP<>'DELETE' THEN
        FOR v_link IN
          SELECT cas.tenant_id,cas.site_id
          FROM public.company_account_sites cas
          WHERE cas.tenant_id=NEW.tenant_id AND cas.account_id=NEW.id
          ORDER BY cas.tenant_id,cas.site_id
        LOOP
          v_scopes := v_scopes || jsonb_build_array(jsonb_build_object(
            'tenant_id',v_link.tenant_id,'site_id',v_link.site_id,'guard_mode','all'
          ));
        END LOOP;
      END IF;

    WHEN 'company_account_sites' THEN
      IF TG_OP='UPDATE' THEN
        IF ROW(OLD.tenant_id,OLD.account_id,OLD.site_id)
             IS NOT DISTINCT FROM
             ROW(NEW.tenant_id,NEW.account_id,NEW.site_id) THEN
          RETURN NEW;
        END IF;
      END IF;

      -- The settlement fingerprint records the complete siteIds array for
      -- every linked company account. Changing one link can therefore change
      -- the snapshot of every site linked to that account, not just OLD/NEW.
      IF TG_OP<>'INSERT' THEN
        v_scopes := v_scopes || COALESCE((
          SELECT jsonb_agg(jsonb_build_object(
            'tenant_id',cas.tenant_id,'site_id',cas.site_id,'guard_mode','all'
          ))
          FROM public.company_account_sites cas
          WHERE cas.tenant_id=OLD.tenant_id AND cas.account_id=OLD.account_id
        ),'[]'::jsonb);
      END IF;
      IF TG_OP<>'DELETE' THEN
        v_scopes := v_scopes || COALESCE((
          SELECT jsonb_agg(jsonb_build_object(
            'tenant_id',cas.tenant_id,'site_id',cas.site_id,'guard_mode','all'
          ))
          FROM public.company_account_sites cas
          WHERE cas.tenant_id=NEW.tenant_id AND cas.account_id=NEW.account_id
        ),'[]'::jsonb) || jsonb_build_array(jsonb_build_object(
          'tenant_id',NEW.tenant_id,'site_id',NEW.site_id,'guard_mode','all'
        ));
      END IF;

    ELSE
      RAISE EXCEPTION 'FINANCIAL_SETTLEMENT_GUARD_UNSUPPORTED_TABLE: %',TG_TABLE_NAME
        USING ERRCODE='P0001';
  END CASE;

  IF v_scopes='[]'::jsonb THEN
    IF TG_OP='DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
  END IF;

  -- Sort all old/new tenant-site scopes before taking advisory locks. This is
  -- important for a row moving between branches and avoids lock-order inversion.
  FOR v_scope IN
    SELECT DISTINCT s.tenant_id,s.site_id,s.guard_mode,s.event_at,s.event_date
    FROM jsonb_to_recordset(v_scopes) AS s(
      tenant_id bigint,site_id bigint,guard_mode text,event_at timestamptz,event_date date
    )
    WHERE s.tenant_id IS NOT NULL AND s.tenant_id>0
      AND s.site_id IS NOT NULL AND s.site_id>0
    ORDER BY s.tenant_id,s.site_id,s.guard_mode,s.event_at NULLS FIRST,s.event_date NULLS FIRST
  LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended(
      'powerhub-financial-settlement-site:'||
        v_scope.tenant_id::text||':'||v_scope.site_id::text,0
    ));

    IF v_scope.guard_mode='timestamp' THEN
      SELECT EXISTS(
        SELECT 1 FROM public.financial_settlements fs
        WHERE fs.tenant_id=v_scope.tenant_id AND fs.site_id=v_scope.site_id
          AND fs.status='locked'
          AND fs.period_start<=v_scope.event_at
          AND fs.period_end>=v_scope.event_at
      ) INTO v_locked;
    ELSIF v_scope.guard_mode='account_transaction' THEN
      -- Every prior cash movement is part of the opening cash balance.
      SELECT EXISTS(
        SELECT 1 FROM public.financial_settlements fs
        WHERE fs.tenant_id=v_scope.tenant_id AND fs.site_id=v_scope.site_id
          AND fs.status='locked'
          AND fs.period_end>=v_scope.event_at
      ) INTO v_locked;
    ELSIF v_scope.guard_mode='utc_date' THEN
      SELECT EXISTS(
        SELECT 1 FROM public.financial_settlements fs
        WHERE fs.tenant_id=v_scope.tenant_id AND fs.site_id=v_scope.site_id
          AND fs.status='locked'
          AND (fs.period_start AT TIME ZONE 'UTC')::date<=v_scope.event_date
          AND (fs.period_end AT TIME ZONE 'UTC')::date>=v_scope.event_date
      ) INTO v_locked;
    ELSIF v_scope.guard_mode='all' THEN
      SELECT EXISTS(
        SELECT 1 FROM public.financial_settlements fs
        WHERE fs.tenant_id=v_scope.tenant_id AND fs.site_id=v_scope.site_id
          AND fs.status='locked'
      ) INTO v_locked;
    ELSE
      RAISE EXCEPTION 'FINANCIAL_SETTLEMENT_GUARD_INVALID_MODE: %',v_scope.guard_mode
        USING ERRCODE='P0001';
    END IF;

    IF v_locked THEN
      RAISE EXCEPTION 'FINANCIAL_PERIOD_LOCKED' USING ERRCODE='P0001';
    END IF;
  END LOOP;

  IF TG_OP='DELETE' THEN RETURN OLD; ELSE RETURN NEW; END IF;
END;
$function$
```

All negative gates remain false. No hosted modifications.
