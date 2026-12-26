#!/usr/bin/env bash
# Emit one psql input stream; never connect to a DB or take credentials.
set -euo pipefail
here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cat <<'SQL'
\set ON_ERROR_STOP on
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL TIME ZONE 'UTC';
SET LOCAL statement_timeout = '30s';
SET LOCAL lock_timeout = '2s';
-- An authorized reporting session must already see the complete inputs.
-- A row-filtered session could otherwise report a misleading empty queue.
DO $visibility$
DECLARE input_table regclass;
BEGIN
  FOREACH input_table IN ARRAY ARRAY[
    'public.tenants'::regclass, 'public.subscribers'::regclass,
    'public.invoices'::regclass, 'public.payments'::regclass,
    'public.notification_messages'::regclass,
    'public.powerhub_message_automations'::regclass,
    'public.powerhub_message_automation_runs'::regclass,
    'public.powerhub_payment_completion_events_v2'::regclass,
    'public.powerhub_payment_completion_targets_v2'::regclass
  ] LOOP
    IF NOT has_table_privilege(input_table,'SELECT') OR row_security_active(input_table) THEN
      RAISE EXCEPTION 'CB_A_A2_SNAPSHOT_REPORTING_VISIBILITY_REQUIRED' USING ERRCODE='42501';
    END IF;
  END LOOP;
END $visibility$;
SQL
cat -- "$here/pr359-cba-a2-handoff-catalog-gate.sql"
cat <<'SQL'
-- Derive the V2 tenant from the same input as the legacy diagnostic.
\set cba_preflight_tenant_id :cba_legacy_tenant_id
SELECT transaction_timestamp() AS snapshot_utc,
       current_setting('transaction_isolation') AS snapshot_isolation,
       current_setting('transaction_read_only')::boolean AS read_only,
       false AS cutover_authorized;
SQL
cat -- "$here/pr359-cba-a2-cutover-preflight.sql" "$here/pr359-cba-a2-legacy-payment-window.sql"
printf '\nROLLBACK;\n'
