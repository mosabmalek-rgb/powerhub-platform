#!/usr/bin/env bash
# Exercise the actual owner-only schema candidate on dedicated disposable PostgreSQL.
# No scheduler, queue, provider, credentials, actual effect, or hosted database.
set -euo pipefail
db() {
  docker exec -i cba-sql-fixture-postgres psql -X -w -U postgres \
    -d ph_external_checkpoint_candidate_v1 -qAt -v ON_ERROR_STOP=1
}
expect() {
  local wanted="$1" query="$2" actual
  actual="$(db <<< "$query")"
  if [[ "$actual" != "$wanted" ]]; then
    printf 'candidate checkpoint assertion failed (expected finite synthetic outcome)\n' >&2
    exit 1
  fi
}
reject() {
  local code="$1" query="$2" actual
  if actual="$(db <<< "$query" 2>&1)"; then
    echo 'candidate checkpoint unexpectedly accepted' >&2
    exit 1
  fi
  grep -Fq "$code" <<< "$actual" || { echo 'candidate checkpoint rejection category mismatch' >&2; exit 1; }
}
db < supabase/candidates/pr359_cba_external_schedule_checkpoint_store_v1.sql

# Only candidate owner metadata objects exist. No mounted app/role access or effect API.
expect '3|3|7|t|t' "SELECT concat_ws('|',
 (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='powerhub_private' AND c.relkind='r'),
 (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='powerhub_private' AND c.relkind='r' AND c.relrowsecurity),
 (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='powerhub_private' AND NOT p.prosecdef),
 NOT EXISTS(SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a WHERE n.nspname='powerhub_private' AND c.relkind='r' AND a.grantee<>c.relowner),
 NOT EXISTS(SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE n.nspname='powerhub_private' AND a.grantee<>p.proowner));"
expect t "SELECT NOT EXISTS(SELECT FROM pg_roles r WHERE rolname IN ('anon','authenticated','service_role') AND (has_schema_privilege(r.oid,'powerhub_private','USAGE') OR EXISTS(SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='powerhub_private' AND has_function_privilege(r.oid,p.oid,'EXECUTE')) OR EXISTS(SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='powerhub_private' AND c.relkind='r' AND (has_table_privilege(r.oid,c.oid,'SELECT') OR has_table_privilege(r.oid,c.oid,'INSERT') OR has_table_privilege(r.oid,c.oid,'UPDATE') OR has_table_privilege(r.oid,c.oid,'DELETE')))));"

# Fixed synthetic scope only. Treat all opaque hashes as test references, not
# authoritative handoff/effect proof. The only supported source estimate is invoice_dispatch.
reserve() {
  local occurrence="$1" reservation="$2" plan="$3" budget="${4:-40}" planned="${5:-4}" tenants="${6:-1}" reserved="${7:-37}" phase="${8:-invoice_dispatch}" source="${9:-b}"
  printf "powerhub_private.cba_external_schedule_reserve_v1(repeat('a',64),2,repeat('%s',40),'notification_cycle',repeat('%s',64),'%s',0,repeat('%s',64),repeat('%s',64),%s,%s,%s,%s)" "$source" "$occurrence" "$phase" "$reservation" "$plan" "$budget" "$planned" "$tenants" "$reserved"
}
key_for() {
  printf "(SELECT checkpoint_key FROM powerhub_private.cba_external_schedule_checkpoint_v1 WHERE occurrence_sha=repeat('%s',64))" "$1"
}
finish() {
  local occurrence="$1" reservation="$2" plan="$3" receipt="$4" terminal="$5" observed="$6" deferred="$7" backlog="$8" binding="${9:-a}"
  printf "powerhub_private.cba_external_schedule_finish_v1(%s,repeat('%s',64),repeat('b',40),repeat('%s',64),1,repeat('%s',64),repeat('%s',64),repeat('%s',64),'%s',repeat('f',64),repeat('1',64),%s,%s,%s)" "$(key_for "$occurrence")" "$binding" "$occurrence" "$reservation" "$plan" "$receipt" "$terminal" "$observed" "$deferred" "$backlog"
}
uncertain() {
  local occurrence="$1" reservation="$2" plan="$3" evidence="$4" reason="$5" handoff="${6:-NULL}"
  printf "powerhub_private.cba_external_schedule_uncertain_v1(%s,repeat('a',64),repeat('b',40),repeat('%s',64),1,repeat('%s',64),repeat('%s',64),repeat('%s',64),%s,'%s')" "$(key_for "$occurrence")" "$occurrence" "$reservation" "$plan" "$evidence" "$handoff" "$reason"
}
disposition() {
  printf "SELECT concat_ws('|',j->>'disposition',j->>'revision',j->>'state',j->>'reconciliationRequired',j->>'executionAuthorized',j->>'continuationAuthorized',j->>'authoritativeEffectVerified') FROM (SELECT %s AS j) q;" "$1"
}
reject CBA_EXTERNAL_CHECKPOINT_PHASE_BOUND_UNVERIFIED "SELECT $(reserve c d e 40 4 1 37 unified_dispatch);"
reject CBA_EXTERNAL_CHECKPOINT_BUDGET_UNVERIFIED "SELECT $(reserve c d e 40 4 1 39);"
reject CBA_EXTERNAL_CHECKPOINT_BUDGET_UNVERIFIED "SELECT $(reserve c d e 41 4 1 37);"
expect 0 "SELECT count(*) FROM powerhub_private.cba_external_schedule_checkpoint_v1;"
# Durable reservation and exact source binding; fresh clients inspect after commit.
expect 'reserved|1|in_progress|false|false|false|false' "$(disposition "$(reserve c d e)")"
expect 'exact_replay|1|in_progress|false|false|false|false' "$(disposition "$(reserve c d e)")"
reject CBA_EXTERNAL_CHECKPOINT_SCOPE_UNVERIFIED "$(disposition "$(finish c d e 2 deferred 4 3 false 9)")"
expect '1|in_progress|0' "SELECT concat_ws('|',revision,state,(SELECT count(*) FROM powerhub_private.cba_external_schedule_receipt_v1)) FROM powerhub_private.cba_external_schedule_checkpoint_v1 WHERE occurrence_sha=repeat('c',64);"
# Confirmed synthetic metadata receipt survives a later client, but is not actual effect proof.
expect 'receipt_recorded|2|deferred|false|false|false|false' "$(disposition "$(finish c d e 2 deferred 4 3 false)")"
expect 'exact_replay|2|deferred|false|false|false|false' "$(disposition "$(finish c d e 2 deferred 4 3 false)")"
expect 'reconciliation_required|2|deferred|true|false|false|false' "$(disposition "$(finish c d e 3 deferred 4 2 false)")"
expect '2|deferred|3|t|f|2|1' "SELECT concat_ws('|',c.revision,c.state,r.known_deferred,r.synthetic_only,r.authoritative_effect_verified,
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_audit_v1 a WHERE a.checkpoint_key=c.checkpoint_key AND a.event_kind IN ('reserved','receipt_recorded')),
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_audit_v1 a WHERE a.checkpoint_key=c.checkpoint_key AND a.event_kind='receipt_conflict'))
 FROM powerhub_private.cba_external_schedule_checkpoint_v1 c JOIN powerhub_private.cba_external_schedule_receipt_v1 r USING(checkpoint_key) WHERE c.occurrence_sha=repeat('c',64);"

# Same supplied receipt digest, distinct typed attempted counters: two conflicts,
# exact attempted replay is not another audit event.
expect 'reconciliation_required|2|deferred|true|false|false|false' "$(disposition "$(finish c d e 3 deferred 4 1 false)")"
expect 'reconciliation_required|2|deferred|true|false|false|false' "$(disposition "$(finish c d e 3 deferred 4 1 false)")"
expect '2|2' "SELECT concat_ws('|',count(*),count(DISTINCT evidence_sha)) FROM powerhub_private.cba_external_schedule_audit_v1 WHERE checkpoint_key=$(key_for c) AND event_kind='receipt_conflict';"

# Simulate an interrupted finish transaction. New connection sees only committed start;
# no receipt or audit from the interrupted transaction survives. No effect is replayed.
expect 'reserved|1|in_progress|false|false|false|false' "$(disposition "$(reserve 4 d e)")"
expect 'receipt_recorded|2|completed|false|false|false|false' "BEGIN; $(disposition "$(finish 4 d e 2 completed 4 0 false)")"
expect '1|in_progress|0|1' "SELECT concat_ws('|',c.revision,c.state,
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_receipt_v1 r WHERE r.checkpoint_key=c.checkpoint_key),
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_audit_v1 a WHERE a.checkpoint_key=c.checkpoint_key))
 FROM powerhub_private.cba_external_schedule_checkpoint_v1 c WHERE c.occurrence_sha=repeat('4',64);"
expect 'reconciliation_required|2|needs_reconciliation|true|false|false|false' "$(disposition "$(uncertain 4 d e 5 interrupted)")"
expect 'exact_replay|2|needs_reconciliation|true|false|false|false' "$(disposition "$(uncertain 4 d e 5 interrupted)")"
expect 'reconciliation_required|2|needs_reconciliation|true|false|false|false' "$(disposition "$(uncertain 4 d e 5 outcome_unconfirmed)")"
expect 'reconciliation_required|2|needs_reconciliation|true|false|false|false' "$(disposition "$(uncertain 4 d e 5 receipt_conflict)")"
expect 'reconciliation_required|2|needs_reconciliation|true|false|false|false' "$(disposition "$(uncertain 4 d e 5 receipt_conflict)")"
expect '2|2' "SELECT concat_ws('|',count(*),count(DISTINCT evidence_sha)) FROM powerhub_private.cba_external_schedule_audit_v1 WHERE checkpoint_key=$(key_for 4) AND event_kind='reconciliation_conflict';"
expect 'reconciliation_required|2|needs_reconciliation|true|false|false|false' "$(disposition "$(finish 4 d e 2 completed 4 0 false)")"
expect 'needs_reconciliation|t|t|t' "SELECT concat_ws('|',r.terminal_state,r.observed_calls IS NULL,r.effect_receipt_sha IS NULL,r.possible_backlog IS NULL)
 FROM powerhub_private.cba_external_schedule_receipt_v1 r JOIN powerhub_private.cba_external_schedule_checkpoint_v1 c USING(checkpoint_key) WHERE c.occurrence_sha=repeat('4',64);"

# Malformed or over-budget terminal metadata cannot be accepted or followed
# by a later ordinary finish. Record uncertainty separately, never replay.
expect 'reserved|1|in_progress|false|false|false|false' "$(disposition "$(reserve 6 d e)")"
expect 'reconciliation_required|1|in_progress|true|false|false|false' "$(disposition "$(finish 6 d e 2 completed 38 0 false)")"
expect 'reconciliation_required|1|in_progress|true|false|false|false' "$(disposition "$(finish 6 d e 2 completed 39 0 false)")"
expect 'reconciliation_required|1|in_progress|true|false|false|false' "$(disposition "$(finish 6 d e 2 completed 39 0 false)")"
expect '2|2' "SELECT concat_ws('|',count(*),count(DISTINCT evidence_sha)) FROM powerhub_private.cba_external_schedule_audit_v1 WHERE checkpoint_key=$(key_for 6) AND event_kind='receipt_conflict';"
expect 'reconciliation_required|1|in_progress|true|false|false|false' "$(disposition "$(finish 6 d e 2 completed 4 0 false)")"
expect 'reconciliation_required|2|needs_reconciliation|true|false|false|false' "$(disposition "$(uncertain 6 d e 5 budget_unverified)")"

# Two independent clients compete for exactly the same reservation.
# One commits; the other observes the exact replay. No second effect or work unit.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
db <<< "$(disposition "$(reserve 7 d e)")" >"$tmp/a" & a=$!
db <<< "$(disposition "$(reserve 7 d e)")" >"$tmp/b" & b=$!
wait "$a"; wait "$b"
test "$(sort "$tmp/a" "$tmp/b")" = "$(printf '%s\n' 'exact_replay|1|in_progress|false|false|false|false' 'reserved|1|in_progress|false|false|false|false')"
expect '1|1' "SELECT concat_ws('|',(SELECT count(*) FROM powerhub_private.cba_external_schedule_checkpoint_v1 WHERE occurrence_sha=repeat('7',64)),
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_audit_v1 a JOIN powerhub_private.cba_external_schedule_checkpoint_v1 c USING(checkpoint_key)
 WHERE c.occurrence_sha=repeat('7',64) AND a.event_kind='reserved'));"
expect 'reconciliation_required|1|in_progress|true|false|false|false' "$(disposition "$(reserve 7 8 e)")"
expect 'reconciliation_required|1|in_progress|true|false|false|false' "$(disposition "$(reserve 7 8 f)")"
expect 'reconciliation_required|1|in_progress|true|false|false|false' "$(disposition "$(reserve 7 8 f)")"
expect '2|2' "SELECT concat_ws('|',count(*),count(DISTINCT evidence_sha)) FROM powerhub_private.cba_external_schedule_audit_v1 WHERE checkpoint_key=$(key_for 7) AND event_kind='reservation_conflict';"
expect 'reconciliation_required|1|in_progress|true|false|false|false' "$(disposition "$(finish 7 d e 2 completed 4 0 false)")"
expect 'reconciliation_required|2|needs_reconciliation|true|false|false|false' "$(disposition "$(uncertain 7 d e 5 receipt_conflict)")"


# Known deferral and possible backlog are different; a possible backlog with
# no known deferred rows is not completion or permission to advance.
expect 'reserved|1|in_progress|false|false|false|false' "$(disposition "$(reserve 9 d e 3 0 0 3)")"
expect 'receipt_recorded|2|deferred|false|false|false|false' "$(disposition "$(finish 9 d e 2 deferred 0 0 true)")"
expect 'deferred|0|t' "SELECT concat_ws('|',r.terminal_state,r.known_deferred,r.possible_backlog) FROM powerhub_private.cba_external_schedule_receipt_v1 r JOIN powerhub_private.cba_external_schedule_checkpoint_v1 c USING(checkpoint_key) WHERE c.occurrence_sha=repeat('9',64);"
# A durable opaque handoff reference with uncertain effect is not proof of any
# provider outcome. Preserve it without a terminal success or retry.
expect 'reserved|1|in_progress|false|false|false|false' "$(disposition "$(reserve 8 d e)")"
expect 'reconciliation_required|2|needs_reconciliation|true|false|false|false' "$(disposition "$(uncertain 8 d e 5 outcome_unconfirmed "repeat('f',64)")")"
expect 'needs_reconciliation|t|t|t' "SELECT concat_ws('|',r.terminal_state,r.handoff_sha=repeat('f',64),r.effect_receipt_sha IS NULL,r.observed_calls IS NULL) FROM powerhub_private.cba_external_schedule_receipt_v1 r JOIN powerhub_private.cba_external_schedule_checkpoint_v1 c USING(checkpoint_key) WHERE c.occurrence_sha=repeat('8',64);"


# A definite synthetic completed metadata receipt is also terminal; it
# does not authorize a successor or establish any authoritative effect.
expect 'reserved|1|in_progress|false|false|false|false' "$(disposition "$(reserve 0 d e)")"
expect 'receipt_recorded|2|completed|false|false|false|false' "$(disposition "$(finish 0 d e 2 completed 4 0 false)")"
expect 'exact_replay|2|completed|false|false|false|false' "$(disposition "$(finish 0 d e 2 completed 4 0 false)")"

# A new source revision cannot create a second reservation for the stable
# occurrence. Different attempted plan/source metadata remain distinct.
expect 'reconciliation_required|2|completed|true|false|false|false' "$(disposition "$(reserve 0 d e 40 4 1 37 invoice_dispatch c)")"
expect 'reconciliation_required|2|completed|true|false|false|false' "$(disposition "$(reserve 0 d f 40 4 1 37 invoice_dispatch c)")"
expect 'reconciliation_required|2|completed|true|false|false|false' "$(disposition "$(reserve 0 d f 40 4 1 37 invoice_dispatch c)")"
expect '1|t|2|2' "SELECT concat_ws('|',count(*),bool_and(source_revision=repeat('b',40)),
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_audit_v1 WHERE checkpoint_key=$(key_for 0) AND event_kind='source_revision_conflict'),
 (SELECT count(DISTINCT evidence_sha) FROM powerhub_private.cba_external_schedule_audit_v1 WHERE checkpoint_key=$(key_for 0) AND event_kind='source_revision_conflict'))
 FROM powerhub_private.cba_external_schedule_checkpoint_v1 WHERE occurrence_sha=repeat('0',64);"
# Receipt ref uniqueness is per checkpoint, not an authoritative cross-system dedupe claim.
expect '3|3' "SELECT concat_ws('|',count(*),count(DISTINCT checkpoint_key)) FROM powerhub_private.cba_external_schedule_receipt_v1 WHERE receipt_sha=repeat('2',64);"

# Receipts and audit cannot be rewritten by the candidate interface.
reject CBA_EXTERNAL_CHECKPOINT_IDENTITY_IMMUTABLE "UPDATE powerhub_private.cba_external_schedule_checkpoint_v1 SET source_revision=repeat('c',40) WHERE checkpoint_key=$(key_for 0);"
reject CBA_EXTERNAL_CHECKPOINT_RECEIPT_IMMUTABLE "TRUNCATE powerhub_private.cba_external_schedule_receipt_v1;"
reject CBA_EXTERNAL_CHECKPOINT_RECEIPT_IMMUTABLE "TRUNCATE powerhub_private.cba_external_schedule_audit_v1;"
reject CBA_EXTERNAL_CHECKPOINT_RECEIPT_IMMUTABLE "UPDATE powerhub_private.cba_external_schedule_receipt_v1 SET known_deferred=0 WHERE checkpoint_key=$(key_for c);"
reject CBA_EXTERNAL_CHECKPOINT_RECEIPT_IMMUTABLE "DELETE FROM powerhub_private.cba_external_schedule_audit_v1 WHERE checkpoint_key=$(key_for c);"
expect '7|7|t|t' "SELECT concat_ws('|',
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_checkpoint_v1),
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_receipt_v1),
 NOT EXISTS(SELECT FROM powerhub_private.cba_external_schedule_checkpoint_v1 WHERE NOT isolation_only OR live_actor_binding_verified OR authoritative_effect_verified OR execution_authorized OR activation_authorized OR continuation_authorized OR release_authorized),
 NOT EXISTS(SELECT FROM powerhub_private.cba_external_schedule_receipt_v1 WHERE NOT synthetic_only OR authoritative_effect_verified));"
echo 'PR359_CBA_EXTERNAL_CHECKPOINT_STORE_CANDIDATE_PASS owner_only=true disposable_only=true reservation_cas=true stable_occurrence_revision_conflict=true canonical_conflict_fingerprint=true exact_receipt_replay=true conflict_preserved=true interrupted_finish_rolled_back=true malformed_budget_refused=true unresolved_no_continuation=true authoritative_effect_verified=false cross_boundary_protocol_verified=false activation_authorized=false execution_authorized=false release_authorized=false'
