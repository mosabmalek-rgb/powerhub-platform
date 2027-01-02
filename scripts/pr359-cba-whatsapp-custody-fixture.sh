#!/usr/bin/env bash
set -euo pipefail
# Execute exclusively in the already-isolated GitHub runner on loopback.
[[ "${GITHUB_ACTIONS:-}" == true && "${PGHOST:-}" == 127.0.0.1 ]]
[[ "${PGDATABASE:-}" == ph_whatsapp_custody_fixture ]]
sql() {
  docker exec -i -e PGPASSWORD -e 'PGOPTIONS=-c statement_timeout=15000 -c lock_timeout=10000' \
    cba-sql-fixture-postgres psql -h 127.0.0.1 -U postgres -d "$PGDATABASE" -X -qAt -v ON_ERROR_STOP=1 "$@"
}
sql < scripts/pr359-cba-whatsapp-custody-fixture.sql
op=c90da1dc-3d7f-41ec-9865-bd4c13388849
claim="INSERT INTO wa_fixture.attempt VALUES (1,2,'$op',200,NULL,'started')
  ON CONFLICT (tenant_id,site_id,operation_id) DO NOTHING RETURNING 1"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
for n in {1..8}; do
  sql -c "$claim" > "$tmp/claim-${n}" &
  pids[${n}]=$!
done
for n in {1..8}; do wait "${pids[n]}"; done
[[ "$(cat "$tmp"/claim-*)" == 1 ]]
# Fresh clients observe the committed attempt. Crashing after admission cannot
# produce a second admission, even after marking the result uncertain.
[[ "$(sql -c "$claim")" == '' ]]
[[ "$(sql -c "UPDATE wa_fixture.attempt SET state='needs_reconciliation'
  WHERE (tenant_id,site_id,operation_id,state)=(1,2,'$op','started') RETURNING 1")" == 1 ]]
[[ "$(sql -c "$claim")" == '' ]]
# Receipts can be retained before the send reply exists; duplicate statuses are
# replay-safe. An identical ID from a different sender or tenant stays separate.
sql -c "INSERT INTO wa_fixture.status_evidence VALUES
 (1,200,'wamid.fixture','read'),(1,200,'wamid.fixture','sent'),
 (1,200,'wamid.fixture','read'),(1,201,'wamid.fixture','read'),
 (3,200,'wamid.fixture','read') ON CONFLICT DO NOTHING"
[[ "$(sql -c "SELECT count(*) FROM wa_fixture.status_evidence WHERE tenant_id=1 AND sender_id=200 AND provider_id='wamid.fixture'")" == 2 ]]
[[ "$(sql -c "SELECT count(*) FROM wa_fixture.attempt a JOIN wa_fixture.status_evidence s USING (tenant_id,sender_id,provider_id)")" == 0 ]]
# Later trusted evidence can bind exactly one pending attempt. Wrong scope and
# subsequent conflicting results cannot replace the bound ID.
finish="UPDATE wa_fixture.attempt SET state='provider_received',provider_id='wamid.fixture'
 WHERE (tenant_id,site_id,operation_id,sender_id)=(1,2,'$op',200)
 AND state IN ('started','needs_reconciliation') RETURNING 1"
[[ "$(sql -c "${finish/=(1,2/=(3,2}")" == '' ]]
[[ "$(sql -c "${finish/200)/201)}")" == '' ]]
[[ "$(sql -c "$finish")" == 1 ]]
[[ "$(sql -c "${finish/wamid.fixture/wamid.conflict}")" == '' ]]
[[ "$(sql -c "$claim")" == '' ]]
[[ "$(sql -c "SELECT CASE WHEN bool_or(s.status='read') THEN 'read' END
 FROM wa_fixture.attempt a JOIN wa_fixture.status_evidence s USING (tenant_id,sender_id,provider_id)
 WHERE a.tenant_id=1 AND a.site_id=2 AND a.operation_id='$op' AND s.sender_id=200")" == read ]]
echo 'CB_A_WHATSAPP_CUSTODY_FIXTURE_PASS native_claims=8 admitted=1 early_status_retained=true real_sends=0 acceptance=false'
node scripts/pr359-cba-whatsapp-native-attempt-rehearsal.mjs \
  docker exec -i -e PGPASSWORD -e 'PGOPTIONS=-c statement_timeout=15000 -c lock_timeout=10000' \
  cba-sql-fixture-postgres psql -h 127.0.0.1 -U postgres -d "$PGDATABASE" -X -qAt -v ON_ERROR_STOP=1
