#!/usr/bin/env bash
# Actual isolated metadata planning after the untouched v1 custody fixture.
set -euo pipefail
db() {
  docker exec -i cba-sql-fixture-postgres psql -X -w -U postgres \
    -d ph_external_checkpoint_candidate_v1 -qAt -v ON_ERROR_STOP=1
}
expect() {
  local wanted="$1" actual
  actual="$(db <<< "$2")"
  [[ "$actual" == "$wanted" ]] || { echo 'candidate continuation assertion mismatch' >&2; exit 1; }
}
reject() {
  local code="$1" actual
  if actual="$(db <<< "$2" 2>&1)"; then echo 'candidate continuation unexpectedly accepted' >&2; exit 1; fi
  grep -Fq "$code" <<< "$actual" || { echo 'candidate continuation rejection category mismatch' >&2; exit 1; }
}
key_for() {
  printf "(SELECT checkpoint_key FROM powerhub_private.cba_external_schedule_checkpoint_v1 WHERE occurrence_sha=repeat('%s',64))" "$1"
}
reserve() {
  printf "powerhub_private.cba_external_schedule_reserve_v1(repeat('a',64),2,repeat('%s',40),'notification_cycle',repeat('%s',64),'invoice_dispatch',0,repeat('d',64),repeat('e',64),40,4,1,37)" "${2:-b}" "$1"
}
finish() {
  printf "powerhub_private.cba_external_schedule_finish_v1(%s,repeat('a',64),repeat('b',40),repeat('%s',64),1,repeat('d',64),repeat('e',64),repeat('2',64),'deferred',repeat('f',64),repeat('1',64),4,2,false)" "$(key_for "$1")" "$1"
}
plan() {
  local occ="$1" request="$2" discovery="$3" binding="${4:-a}" source="${5:-b}" phase="${6:-invoice_dispatch}" rev="${7:-2}" receipt="${8:-2}" budget="${9:-40}" planned="${10:-1}" tenants="${11:-1}" reserved="${12:-13}"
  printf "powerhub_private.cba_external_schedule_plan_continuation_v2(%s,repeat('%s',64),2,repeat('%s',40),'notification_cycle',repeat('%s',64),'%s',%s,repeat('%s',64),repeat('%s',64),repeat('%s',64),%s,%s,%s,%s)" "$(key_for "$occ")" "$binding" "$source" "$occ" "$phase" "$rev" "$receipt" "$request" "$discovery" "$budget" "$planned" "$tenants" "$reserved"
}
observe() {
  local occ="$1" observation="$2" content="$3" count="$4" receipt="${5:-2}"
  printf "powerhub_private.cba_external_schedule_observe_continuation_v2(%s,repeat('a',64),2,repeat('b',40),'notification_cycle',repeat('%s',64),'invoice_dispatch',2,repeat('%s',64),repeat('%s',64),repeat('%s',64),%s)" "$(key_for "$occ")" "$occ" "$receipt" "$observation" "$content" "$count"
}
status() {
  printf "SELECT concat_ws('|',j->>'disposition',j->>'predecessorRevision',j->>'predecessorState',j->>'reconciliationRequired',j->>'freshSyntheticObservationVerified',j->>'authoritativeDiscoveryVerified',j->>'authoritativeEffectVerified',j->>'continuationAuthorized',j->>'executionAuthorized',j->>'activationAuthorized',j->>'releaseAuthorized') FROM (SELECT %s AS j) q;" "$1"
}
# A definite eligible-looking receipt from before v2 has no trustworthy
# receipt-origin evidence. Never fabricate one during candidate installation.
expect reserved "SELECT $(reserve 3)->>'disposition';"
expect receipt_recorded "SELECT $(finish 3)->>'disposition';"
db < supabase/candidates/pr359_cba_external_schedule_continuation_plan_v2.sql
expect '4|4|t|t' "SELECT concat_ws('|',
 (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='powerhub_private' AND c.relkind='r' AND c.relname LIKE '%continuation%v2'),
 (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='powerhub_private' AND c.relkind='r' AND c.relname LIKE '%continuation%v2' AND c.relrowsecurity),
 NOT EXISTS(SELECT FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a WHERE n.nspname='powerhub_private' AND c.relkind='r' AND a.grantee<>c.relowner),
 NOT EXISTS(SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE n.nspname='powerhub_private' AND (a.grantee<>p.proowner OR p.prosecdef)));"
reject CBA_EXTERNAL_CONTINUATION_RECEIPT_PRIOR_COMMIT_UNVERIFIED "SELECT $(observe 3 4 e 2);"
# Receipt captured in the same top-level transaction is not a committed prior
# boundary. Even a subtransaction cannot make its origin look independent.
reject CBA_EXTERNAL_CONTINUATION_RECEIPT_PRIOR_COMMIT_UNVERIFIED "BEGIN; SELECT $(reserve 5); SAVEPOINT s; SELECT $(finish 5); RELEASE SAVEPOINT s; SELECT $(observe 5 4 e 2); COMMIT;"
expect 0 "SELECT count(*) FROM powerhub_private.cba_external_schedule_checkpoint_v1 WHERE occurrence_sha=repeat('5',64);"
# New ordinary synthetic predecessor; no actual queue or effect. The v1 fixture
# itself remains untouched and its disputed/uncertain/backlog cases are reused.
for occ in 1 2; do
  expect reserved "SELECT $(reserve "$occ")->>'disposition';"
  expect receipt_recorded "SELECT $(finish "$occ")->>'disposition';"
done
reject CBA_EXTERNAL_CONTINUATION_SCOPE_UNVERIFIED "$(status "$(plan 1 3 4 9)")"
reject CBA_EXTERNAL_CONTINUATION_SCOPE_UNVERIFIED "$(status "$(plan 1 3 4 a c)")"
reject CBA_EXTERNAL_CONTINUATION_SCOPE_UNVERIFIED "$(status "$(plan 1 3 4 a b unified_dispatch)")"
reject CBA_EXTERNAL_CONTINUATION_SCOPE_UNVERIFIED "$(status "$(plan 1 3 4 a b invoice_dispatch 1)")"
reject CBA_EXTERNAL_CONTINUATION_PREDECESSOR_UNVERIFIED "$(status "$(plan 1 3 4 a b invoice_dispatch 2 8)")"
reject CBA_EXTERNAL_CONTINUATION_PREDECESSOR_UNVERIFIED "$(status "$(plan 9 3 4)")" # possible backlog only
reject CBA_EXTERNAL_CONTINUATION_PREDECESSOR_UNVERIFIED "$(status "$(plan 4 3 4 a b invoice_dispatch 2 5)")" # uncertain
reject CBA_EXTERNAL_CONTINUATION_PREDECESSOR_UNVERIFIED "$(status "$(plan 0 3 4)")" # completed
reject CBA_EXTERNAL_CONTINUATION_PREDECESSOR_DISPUTED "$(status "$(plan c 3 4)")"
reject CBA_EXTERNAL_CONTINUATION_DISCOVERY_UNVERIFIED "$(status "$(plan 1 3 4)")"
reject CBA_EXTERNAL_CONTINUATION_DISCOVERY_UNVERIFIED "SELECT $(observe 1 e a 2);"
reject CBA_EXTERNAL_CONTINUATION_PREDECESSOR_UNVERIFIED "SELECT $(observe 1 4 e 2 8);"
reject CBA_EXTERNAL_CONTINUATION_DISCOVERY_UNVERIFIED "SELECT $(observe 1 4 e 201);"
# An uncommitted observation must not be usable even after releasing its
# savepoint; the transaction rolls back and subsequent client sees no row.
reject CBA_EXTERNAL_CONTINUATION_OBSERVATION_PRIOR_COMMIT_UNVERIFIED "BEGIN; SAVEPOINT s; SELECT $(observe 1 4 e 2); RELEASE SAVEPOINT s; $(status "$(plan 1 3 4)") COMMIT;"
expect 0 "SELECT count(*) FROM powerhub_private.cba_external_schedule_continuation_observation_v2 WHERE checkpoint_key=$(key_for 1);"
expect observation_recorded "SELECT $(observe 1 4 e 2)->>'disposition';"
expect exact_replay "SELECT $(observe 1 4 e 2)->>'disposition';"
reject CBA_EXTERNAL_CONTINUATION_OBSERVATION_REUSED "SELECT $(observe 2 4 e 2);"
expect observation_recorded "SELECT $(observe 2 7 e 2)->>'disposition';"
# Same content hash may recur (even the previous reservation plan hash);
# new bounded aggregate observation has independent durable identity.
expect '2|2|1' "SELECT concat_ws('|',count(*),count(DISTINCT observation_sha),count(DISTINCT discovery_content_sha)) FROM powerhub_private.cba_external_schedule_continuation_observation_v2;"
reject CBA_EXTERNAL_CONTINUATION_DISCOVERY_UNVERIFIED "$(status "$(plan 1 3 7)")"
reject CBA_EXTERNAL_CONTINUATION_BUDGET_UNVERIFIED "$(status "$(plan 1 3 4 a b invoice_dispatch 2 2 40 1 1 14)")"
expect 0 "SELECT count(*) FROM powerhub_private.cba_external_schedule_continuation_plan_v2;"

# Independent clients race for a single metadata request. Both see terminal
# predecessor revision 2, not a new reservation/revision or execution authority.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
db <<< "$(status "$(plan 1 3 4)")" >"$tmp/a" & a=$!
db <<< "$(status "$(plan 1 3 4)")" >"$tmp/b" & b=$!
wait "$a"; wait "$b"
test "$(sort "$tmp/a" "$tmp/b")" = "$(printf '%s\n' 'exact_replay|2|deferred|false|true|false|false|false|false|false|false' 'plan_recorded|2|deferred|false|true|false|false|false|false|false|false')"
reject CBA_EXTERNAL_CONTINUATION_PLAN_IDENTITY_REUSED "$(status "$(plan 2 3 7 a b invoice_dispatch 2 2 3 0 0 3)")"
reject CBA_EXTERNAL_CONTINUATION_DISCOVERY_UNVERIFIED "$(status "$(plan 2 6 4)")"
# A disconnected client before COMMIT leaves observation but no new planning row.
expect 'plan_recorded|2|deferred|false|true|false|false|false|false|false|false' "BEGIN; $(status "$(plan 2 6 7 a b invoice_dispatch 2 2 3 0 0 3)")"
expect '1|0' "SELECT concat_ws('|',
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_continuation_observation_v2 WHERE checkpoint_key=$(key_for 2)),
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_continuation_plan_v2 WHERE checkpoint_key=$(key_for 2)));"
expect 'plan_recorded|2|deferred|false|true|false|false|false|false|false|false' "$(status "$(plan 2 6 7 a b invoice_dispatch 2 2 3 0 0 3)")"
# Zero planned work is not evidence of completion or advancement.
expect '0|3|t' "SELECT concat_ws('|',planned,reserved_calls,NOT continuation_authorized) FROM powerhub_private.cba_external_schedule_continuation_plan_v2 WHERE checkpoint_key=$(key_for 2);"
expect 'reconciliation_required|2|deferred|true|true|false|false|false|false|false|false' "$(status "$(plan 1 5 4)")"
expect 'reconciliation_required|2|deferred|true|true|false|false|false|false|false|false' "$(status "$(plan 1 5 4 a b invoice_dispatch 2 2 40 2 1 21)")"
expect 'reconciliation_required|2|deferred|true|true|false|false|false|false|false|false' "$(status "$(plan 1 5 4 a b invoice_dispatch 2 2 40 2 1 21)")"
expect 'reconciliation_required|2|deferred|true|true|false|false|false|false|false|false' "$(status "$(plan 1 3 4)")"
expect '1|2|2|t' "SELECT concat_ws('|',
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_continuation_audit_v2 WHERE checkpoint_key=$(key_for 1) AND event_kind='plan_recorded'),
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_continuation_audit_v2 WHERE checkpoint_key=$(key_for 1) AND event_kind='plan_conflict'),
 (SELECT count(DISTINCT evidence_sha) FROM powerhub_private.cba_external_schedule_continuation_audit_v2 WHERE checkpoint_key=$(key_for 1) AND event_kind='plan_conflict'),
 (SELECT observation_sha=repeat('4',64) FROM powerhub_private.cba_external_schedule_continuation_plan_v2 WHERE checkpoint_key=$(key_for 1)));"
# A later v1 source conflict makes even exact v2 replay ineligible. Original
# terminal receipt and stored plan remain unchanged and no progress is inferred.
expect 'reconciliation_required|false|true|false' "SELECT concat_ws('|',j->>'disposition',j->>'freshSyntheticObservationVerified',j->>'planningOnly',j->>'authoritativeDiscoveryVerified') FROM (SELECT $(observe 2 7 e 1) AS j) q;"
reject CBA_EXTERNAL_CONTINUATION_OBSERVATION_DISPUTED "$(status "$(plan 2 6 7 a b invoice_dispatch 2 2 3 0 0 3)")"
expect reconciliation_required "SELECT $(reserve 2 c)->>'disposition';"
reject CBA_EXTERNAL_CONTINUATION_PREDECESSOR_DISPUTED "$(status "$(plan 2 6 7 a b invoice_dispatch 2 2 3 0 0 3)")"
expect '10|10|2|t|t' "SELECT concat_ws('|',
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_checkpoint_v1),
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_receipt_v1),
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_continuation_plan_v2),
 (SELECT bool_and(c.revision=2 AND c.state='deferred' AND r.receipt_sha=q.predecessor_receipt_sha) FROM powerhub_private.cba_external_schedule_continuation_plan_v2 q JOIN powerhub_private.cba_external_schedule_checkpoint_v1 c USING(checkpoint_key) JOIN powerhub_private.cba_external_schedule_receipt_v1 r USING(checkpoint_key)),
 NOT EXISTS(SELECT FROM powerhub_private.cba_external_schedule_continuation_plan_v2 WHERE NOT isolation_only OR NOT planning_only OR NOT fresh_synthetic_observation_verified OR authoritative_discovery_verified OR authoritative_effect_verified OR continuation_authorized OR execution_authorized OR activation_authorized OR release_authorized));"
expect '2|2|t' "SELECT concat_ws('|',
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_continuation_receipt_origin_v2),
 (SELECT count(*) FROM powerhub_private.cba_external_schedule_continuation_observation_v2),
 (SELECT bool_and(o.receipt_originating_xact=r.originating_xact AND o.originating_xact<>r.originating_xact) FROM powerhub_private.cba_external_schedule_continuation_observation_v2 o JOIN powerhub_private.cba_external_schedule_continuation_receipt_origin_v2 r USING(checkpoint_key)));"
echo 'PR359_CBA_EXTERNAL_CONTINUATION_PLAN_CANDIDATE_PASS planning_only=true prior_receipt_commit=true prior_observation_commit=true old_receipt_origin_denied=true same_transaction_rollback=true owner_only=true disposable_only=true stable_predecessor=true concurrent_exact_replay=true canonical_conflict_custody=true interrupted_plan_rolled_back=true unknown_backlog_denied=true source_dispute_denied=true cross_scope_denied=true no_successor_reservation=true fresh_synthetic_observation_verified=true authoritative_discovery_verified=false authoritative_effect_verified=false continuation_authorized=false execution_authorized=false activation_authorized=false release_authorized=false'
