#!/usr/bin/env bash
# Persistent test-only data contract. No application, scheduler, queue or provider.
set -euo pipefail
db() {
  docker exec -i cba-sql-fixture-postgres psql -X -w -U postgres \
    -d ph_external_checkpoint_test -qAt -v ON_ERROR_STOP=1
}
expect() {
  local wanted="$1" actual
  actual="$(db)"
  if [[ "$actual" != "$wanted" ]]; then
    printf 'checkpoint fixture expected %s got %s\n' "$wanted" "$actual" >&2
    exit 1
  fi
}
db <<'SQL'
DO $$
BEGIN
  IF current_database() <> 'ph_external_checkpoint_test'
     OR current_user <> 'postgres'
     OR EXISTS (SELECT FROM pg_tables WHERE schemaname NOT IN ('pg_catalog','information_schema'))
     OR EXISTS (SELECT FROM pg_extension WHERE extname <> 'plpgsql')
  THEN RAISE EXCEPTION 'disposable empty checkpoint database required'; END IF;
END $$;
CREATE TABLE fixture_checkpoint (
  cycle_key text PRIMARY KEY CHECK (cycle_key IN ('synthetic-complete','synthetic-review')),
  revision integer NOT NULL CHECK (revision >= 0),
  phase text NOT NULL CHECK (phase IN ('invoice_dispatch','unified_automation')),
  state text NOT NULL CHECK (state IN ('pending','in_progress','deferred','needs_reconciliation')),
  planned_count integer NOT NULL CHECK (planned_count BETWEEN 0 AND 4),
  reserved_calls integer NOT NULL CHECK (reserved_calls BETWEEN 0 AND 40),
  deferred_observed integer CHECK (deferred_observed >= 0),
  CHECK ((state = 'deferred') = (deferred_observed IS NOT NULL))
);
INSERT INTO fixture_checkpoint VALUES
 ('synthetic-complete',0,'invoice_dispatch','pending',4,37,NULL),
 ('synthetic-review',0,'invoice_dispatch','pending',4,37,NULL);
SQL

# Start the synthetic phase and commit before the process exits.
expect 1 <<'SQL'
UPDATE fixture_checkpoint SET revision=1,state='in_progress'
 WHERE cycle_key='synthetic-complete' AND revision=0 AND state='pending'
 RETURNING revision;
SQL
# A separate database client observes the committed start. No send is performed.
expect '1|in_progress|4|37' <<'SQL'
SELECT revision,state,planned_count,reserved_calls FROM fixture_checkpoint
 WHERE cycle_key='synthetic-complete';
SQL
# Persist a synthetic deferred outcome; no message IDs or execution cursor.
expect 2 <<'SQL'
UPDATE fixture_checkpoint SET revision=2,state='deferred',deferred_observed=196
 WHERE cycle_key='synthetic-complete' AND revision=1 AND state='in_progress'
 RETURNING revision;
SQL
# A fresh process may inspect an exact receipt but cannot finish the old revision again.
expect '0|exact_replay' <<'SQL'
WITH retry AS (
  UPDATE fixture_checkpoint SET revision=2,state='deferred',deferred_observed=196
   WHERE cycle_key='synthetic-complete' AND revision=1 AND state='in_progress' RETURNING 1
)
SELECT (SELECT count(*) FROM retry),
 CASE WHEN revision=2 AND phase='invoice_dispatch' AND state='deferred'
      AND planned_count=4 AND reserved_calls=37 AND deferred_observed=196
      THEN 'exact_replay' ELSE 'unconfirmed' END
 FROM fixture_checkpoint WHERE cycle_key='synthetic-complete';
SQL
# Conflicting receipt cannot change the durable outcome.
expect '0|needs_review|196' <<'SQL'
WITH retry AS (
  UPDATE fixture_checkpoint SET revision=2,state='deferred',deferred_observed=195
   WHERE cycle_key='synthetic-complete' AND revision=1 AND state='in_progress' RETURNING 1
)
SELECT (SELECT count(*) FROM retry),
 CASE WHEN deferred_observed=195 THEN 'exact_replay' ELSE 'needs_review' END,
 deferred_observed FROM fixture_checkpoint WHERE cycle_key='synthetic-complete';
SQL

# Another synthetic start is durable. Simulate an interrupted finish transaction:
# the client exits without COMMIT, so only the start remains committed.
expect 1 <<'SQL'
UPDATE fixture_checkpoint SET revision=1,state='in_progress'
 WHERE cycle_key='synthetic-review' AND revision=0 AND state='pending'
 RETURNING revision;
SQL
expect 2 <<'SQL'
BEGIN;
UPDATE fixture_checkpoint SET revision=2,state='deferred',deferred_observed=196
 WHERE cycle_key='synthetic-review' AND revision=1 AND state='in_progress'
 RETURNING revision;
SQL
expect '1|in_progress|t' <<'SQL'
SELECT revision,state,deferred_observed IS NULL FROM fixture_checkpoint
 WHERE cycle_key='synthetic-review';
SQL
# Explicit review disposition, not rescheduling or retransmission.
expect 2 <<'SQL'
UPDATE fixture_checkpoint SET revision=2,state='needs_reconciliation'
 WHERE cycle_key='synthetic-review' AND revision=1 AND state='in_progress'
 RETURNING revision;
SQL
# Neither a stale finish nor a newly attempted start nor next-phase progression
# may modify this unresolved test record.
expect '0|0|0|2|needs_reconciliation|invoice_dispatch' <<'SQL'
WITH stale_finish AS (
 UPDATE fixture_checkpoint SET revision=2,state='deferred',deferred_observed=196
  WHERE cycle_key='synthetic-review' AND revision=1 AND state='in_progress' RETURNING 1
), new_start AS (
 UPDATE fixture_checkpoint SET revision=3,state='in_progress'
  WHERE cycle_key='synthetic-review' AND revision=2 AND state='pending' RETURNING 1
), next_phase AS (
 UPDATE fixture_checkpoint SET revision=3,phase='unified_automation',state='pending'
  WHERE cycle_key='synthetic-review' AND revision=2 AND state='deferred' RETURNING 1
)
SELECT (SELECT count(*) FROM stale_finish),(SELECT count(*) FROM new_start),
 (SELECT count(*) FROM next_phase),revision,state,phase
 FROM fixture_checkpoint WHERE cycle_key='synthetic-review';
SQL
echo 'PR359_CBA_EXTERNAL_CHECKPOINT_FIXTURE_PASS synthetic_contract_only=true execution_authorized=false platform_bound_verified=false'
