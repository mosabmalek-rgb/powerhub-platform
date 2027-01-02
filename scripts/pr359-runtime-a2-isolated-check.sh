#!/usr/bin/env bash
set -euo pipefail
test "${PGHOST:-}" = 127.0.0.1
test "${PGPORT:-}" = 5432
test "${PGDATABASE:-}" = pr359_runtime_integration_test
test "${GITHUB_ACTIONS:-}" = true
test "${GITHUB_REF:-}" = refs/heads/test/cba-runtime-integration-20261207
psql -X -w -v ON_ERROR_STOP=1 -f supabase/tests/unified_invoice_issued_automation.sql
psql -X -w -v ON_ERROR_STOP=1 -f supabase/tests/pr359_runtime_a2_isolated_setup.sql
# Preserve the actual A2 definitions verbatim. Exclude A1 and guarded writer
# patches, since this is the existing invoice fixture, not a full catalog.
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
printf '%s\n' 'BEGIN;' "DO \$guard\$ BEGIN IF current_database()<>'pr359_runtime_integration_test' THEN RAISE EXCEPTION 'fixture only'; END IF; END \$guard\$;" > "$tmp"
awk '/^-- The candidate queue must durably persist the payment identity/{copy=1} /^-- Disposable catalog composition only:/{copy=0} copy' docs/security/pr359-cb-a-runtime-integration-draft-20261207.sql >> "$tmp"
grep -Fxq 'ALTER TABLE public.notification_messages ADD COLUMN IF NOT EXISTS payment_id bigint;' "$tmp"
grep -q '^CREATE FUNCTION public.powerhub_queue_automation_page_v2(' "$tmp"
grep -q '^CREATE FUNCTION public.powerhub_claim_unified_automation_run_v2(' "$tmp"
printf '%s\n' 'COMMIT;' >> "$tmp"
psql -X -w -v ON_ERROR_STOP=1 -f "$tmp"
psql -X -w -v ON_ERROR_STOP=1 -f supabase/tests/pr359_runtime_a2_isolated_assert.sql
psql -X -w -v ON_ERROR_STOP=1 -f supabase/tests/pr359_cba_a2_service_role_fixture.sql
# Rehearse the historical input in an isolated pre-cutover catalog. Install
# the same definition patches as the clean candidate without changing any
# production guard; the synthetic legacy rows are all rolled back.
{
 printf '%s\n' 'BEGIN;' 'ALTER TABLE public.notification_messages ADD COLUMN producer_attempt_id uuid;'
 sed -n '/^DO \$queue_provenance\$/,/^END \$page_provenance\$;/p' supabase/tests/fixtures/pr359_cba_legacy_automation_cutover_candidate_20261213.sql
 cat supabase/tests/pr359_cba_a2_database_replay_fence.sql
 printf '%s\n' 'ROLLBACK;'
} | psql -X -w -v ON_ERROR_STOP=1
