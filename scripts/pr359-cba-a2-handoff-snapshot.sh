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
-- Derive the V2 tenant from the same input as the legacy diagnostic.
\set cba_preflight_tenant_id :cba_legacy_tenant_id
SELECT transaction_timestamp() AS snapshot_utc,
       current_setting('transaction_isolation') AS snapshot_isolation,
       current_setting('transaction_read_only')::boolean AS read_only,
       false AS cutover_authorized;
SQL
cat -- "$here/pr359-cba-a2-cutover-preflight.sql" "$here/pr359-cba-a2-legacy-payment-window.sql"
printf '\nROLLBACK;\n'
