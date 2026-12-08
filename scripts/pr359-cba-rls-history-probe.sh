#!/usr/bin/env bash
# Diagnostic only: this is not a historical migration, canonical source, or restore approval.
# It runs after the original local replay failed, in a rolled-back transaction.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$#" == 0 && "${GITHUB_ACTIONS:-}" == true &&
   "${GITHUB_REF:-}" == refs/heads/test/cba-runtime-integration-20261207 ]] || exit 2
source=supabase_db_pr359-cba-local-schema
docker_local() { docker --host unix:///var/run/docker.sock "$@"; }
[[ "$(docker_local inspect -f '{{.Name}}' "$source")" == "/$source" ]] || exit 2
[[ "$(docker_local inspect -f '{{.State.Running}}' "$source")" == true ]] || exit 2
source="$(docker_local inspect -f '{{.Id}}' "$source")"
[[ "$source" =~ ^[a-f0-9]{64}$ ]] || exit 2
sql() { docker_local exec -i "$source" psql -X -w -h /var/run/postgresql -U postgres -d postgres -v ON_ERROR_STOP=1 "$@"; }
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
migration=supabase/migrations/0005_restrict_rls_event_trigger.sql
[[ "$(git hash-object "$migration")" == df8b565d89f58827780fa720df850cdd81765d51 ]] || exit 2

# Reuse the genuine, pinned upstream Studio template as an experiment;
# it is NOT authenticated evidence of the original PowerHub object.
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
  --connect-timeout 15 --max-time 90 \
  'https://raw.githubusercontent.com/supabase/supabase/390048592eb092b5616c9800a0d1cb2efd69deb2/apps/studio/components/interfaces/Database/Triggers/EventTriggersList/EventTriggers.constants.ts' \
  -o "$work/upstream.ts"
[[ "$(git hash-object "$work/upstream.ts")" == e42e7d981bf4ea45ffc11a2e96d82065a9cb13fa ]] || exit 2
node --input-type=module - "$work/upstream.ts" > "$work/upstream.sql" <<'NODE'
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
const text = readFileSync(process.argv[2], "utf8");
const marker = "export const AUTO_ENABLE_RLS_EVENT_TRIGGER_SQL = safeSql" + String.fromCharCode(96);
assert.equal(text.split(marker).length, 2);
const body = text.split(marker)[1].split(String.fromCharCode(96))[0];
assert.ok(body.includes("CREATE OR REPLACE FUNCTION rls_auto_enable()"));
assert.ok(body.includes("CREATE EVENT TRIGGER ensure_rls"));
assert.ok(!body.includes("$" + "{"), "unexpected template interpolation");
process.stdout.write(body);
NODE
# Do not proceed if the original failure was at a different migration, if the
# source object already exists, or if a different trigger would be replaced.
cat > "$work/preflight.sql" <<'SQL'
BEGIN;
SET LOCAL statement_timeout='30s';
SET LOCAL lock_timeout='5s';
SET LOCAL search_path=public,pg_catalog;
DO $preflight$
BEGIN
 IF current_database()<>'postgres'
    OR to_regclass('supabase_migrations.schema_migrations') IS NULL
 THEN RAISE EXCEPTION 'CB_A_RLS_PROBE_LOCAL_LEDGER_REQUIRED'; END IF;
 IF (SELECT count(*) FROM supabase_migrations.schema_migrations WHERE version IN ('0001','0002','0003','0004'))<>4
    OR (SELECT count(*) FROM supabase_migrations.schema_migrations)<>4
    OR to_regprocedure('public.rls_auto_enable()') IS NOT NULL
    OR EXISTS(SELECT 1 FROM pg_event_trigger WHERE evtname='ensure_rls')
 THEN RAISE EXCEPTION 'CB_A_RLS_PROBE_UNEXPECTED_PREFIX'; END IF;
 IF to_regclass('public.pr359_cba_rls_probe_table') IS NOT NULL
    OR to_regclass('public.pr359_cba_rls_probe_ctas') IS NOT NULL
    OR to_regnamespace('pr359_cba_rls_probe_private') IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_RLS_PROBE_NAME_COLLISION'; END IF;
 -- Reproduce the exact missing prerequisite in the already-failed prefix.
 BEGIN
  REVOKE ALL ON FUNCTION public.rls_auto_enable() FROM PUBLIC;
  RAISE EXCEPTION 'CB_A_RLS_PROBE_ORIGINAL_FAILURE_NOT_REPRODUCED';
 EXCEPTION WHEN undefined_function THEN NULL;
 END;
END $preflight$;
SQL
cat > "$work/assert.sql" <<'SQL'
CREATE TABLE public.pr359_cba_rls_probe_table(id bigint);
CREATE TABLE public.pr359_cba_rls_probe_ctas AS SELECT 1 AS id;
CREATE SCHEMA pr359_cba_rls_probe_private;
CREATE TABLE pr359_cba_rls_probe_private.probe(id bigint);
DO $verify$
DECLARE fn regprocedure := to_regprocedure('public.rls_auto_enable()');
BEGIN
 IF fn IS NULL OR NOT EXISTS (
   SELECT 1 FROM pg_event_trigger WHERE evtname='ensure_rls'
      AND evtfoid=fn AND evtenabled IN ('O','A') AND evtevent='ddl_command_end'
 ) THEN RAISE EXCEPTION 'CB_A_RLS_PROBE_TRIGGER_MISSING'; END IF;
 IF has_function_privilege('anon',fn,'EXECUTE')
    OR has_function_privilege('authenticated',fn,'EXECUTE')
    OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
      WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_RLS_PROBE_EXECUTE_EXPOSURE'; END IF;
 IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid='public.pr359_cba_rls_probe_table'::regclass)
    OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid='public.pr359_cba_rls_probe_ctas'::regclass)
    OR (SELECT relrowsecurity FROM pg_class WHERE oid='pr359_cba_rls_probe_private.probe'::regclass)
 THEN RAISE EXCEPTION 'CB_A_RLS_PROBE_SCOPE_MISMATCH'; END IF;
END $verify$;
ROLLBACK;
SQL
# Run exactly the original three revocations between the pinned upstream
# template and the assertions, without changing the repository migration bytes.
cat "$work/preflight.sql" "$work/upstream.sql" "$migration" "$work/assert.sql" | sql
sql <<'SQL'
DO $cleanup$
BEGIN
 IF to_regprocedure('public.rls_auto_enable()') IS NOT NULL
    OR EXISTS(SELECT 1 FROM pg_event_trigger WHERE evtname='ensure_rls')
    OR to_regclass('public.pr359_cba_rls_probe_table') IS NOT NULL
    OR to_regclass('public.pr359_cba_rls_probe_ctas') IS NOT NULL
    OR to_regnamespace('pr359_cba_rls_probe_private') IS NOT NULL
    OR (SELECT count(*) FROM supabase_migrations.schema_migrations)<>4
 THEN RAISE EXCEPTION 'CB_A_RLS_PROBE_ROLLBACK_MISMATCH'; END IF;
END $cleanup$;
SQL
echo PR359_CBA_PINNED_UPSTREAM_0005_CHARACTERIZATION_PASS

# Extend the experiment to the first duplicate migration version. These exact
# files are independently pinned; neither ordering is claimed to be historical.
m6=supabase/migrations/0006_powerhub_remaining_schema.sql
m7=supabase/migrations/0007_powerhub_private_storage.sql
m8=supabase/migrations/0008_powerhub_public_assets.sql
m9=supabase/migrations/0009_powerhub_create_subscriber_rpc.sql
m10a=supabase/migrations/0010_fix_subscriber_create_rpc_ambiguity.sql
m10b=supabase/migrations/0010_powerhub_update_subscriber_rpc.sql
[[ "$(git hash-object "$m6")" == 7275c097264891f3a2d180c99d456f49d10c630e ]]
[[ "$(git hash-object "$m7")" == 3653524d85e9e3035ef9b40a47353d40f2b492c9 ]]
[[ "$(git hash-object "$m8")" == 10ce0a836bf7f2e18e28556dbab7b1c4fd3a4e4d ]]
[[ "$(git hash-object "$m9")" == b905b54a3f1f9555643d6982692c515ec757a7a6 ]]
[[ "$(git hash-object "$m10a")" == 1feed54cfc6f59abfec361b11f3b513ce7d65089 ]]
[[ "$(git hash-object "$m10b")" == 816213b5cc4707da3d1df421f6ad3febc5c33980 ]]

cat > "$work/prefix-guard.sql" <<'SQL'
DO $guard$
BEGIN
 IF to_regclass('public.user_quick_action_preferences') IS NOT NULL
    OR EXISTS(SELECT 1 FROM storage.buckets WHERE id IN ('powerhub-private','powerhub-public'))
    OR to_regprocedure('public.powerhub_create_subscriber(bigint,bigint,bigint,text,text,text,text,text,text,uuid,integer)') IS NOT NULL
    OR to_regprocedure('public.powerhub_update_subscriber(bigint,bigint,bigint,bigint,text,text,text,text,text,timestamptz,uuid)') IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_PREFIX_PROBE_UNEXPECTED_OBJECTS'; END IF;
END $guard$;
SQL
cat > "$work/prefix-assert.sql" <<'SQL'
DO $verify$
DECLARE fn regprocedure;
BEGIN
 IF to_regclass('public.user_quick_action_preferences') IS NULL
    OR NOT (SELECT relrowsecurity FROM pg_class WHERE oid='public.user_quick_action_preferences'::regclass)
    OR NOT EXISTS(SELECT 1 FROM storage.buckets WHERE id='powerhub-private' AND public=false AND file_size_limit=10485760)
    OR NOT EXISTS(SELECT 1 FROM storage.buckets WHERE id='powerhub-public' AND public=true AND file_size_limit=5242880)
 THEN RAISE EXCEPTION 'CB_A_PREFIX_PROBE_SCHEMA_OR_STORAGE_MISMATCH'; END IF;
 FOR fn IN SELECT x::regprocedure FROM unnest(ARRAY[
   'public.powerhub_create_subscriber(bigint,bigint,bigint,text,text,text,text,text,text,uuid,integer)',
   'public.powerhub_update_subscriber(bigint,bigint,bigint,bigint,text,text,text,text,text,timestamptz,uuid)'
 ]) x LOOP
   IF NOT has_function_privilege('service_role',fn,'EXECUTE')
      OR has_function_privilege('anon',fn,'EXECUTE')
      OR has_function_privilege('authenticated',fn,'EXECUTE')
      OR (SELECT prosecdef FROM pg_proc WHERE oid=fn)
   THEN RAISE EXCEPTION 'CB_A_PREFIX_PROBE_WRITER_ACL_MISMATCH'; END IF;
 END LOOP;
 IF has_function_privilege('anon','public.rls_auto_enable()','EXECUTE')
    OR has_function_privilege('authenticated','public.rls_auto_enable()','EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_PREFIX_PROBE_RLS_ACL_DRIFT'; END IF;
END $verify$;
-- Compare the two exact function definitions, security mode and ACL across
-- the two orders; do not expose row data or persist a migration ledger.
SELECT md5(string_agg(pg_get_functiondef(p.oid)||'|'||coalesce(p.proacl::text,'')||'|'||p.prosecdef::text,
                      E'\n' ORDER BY p.oid::regprocedure::text))
FROM pg_proc p
WHERE p.oid IN (
 'public.powerhub_create_subscriber(bigint,bigint,bigint,text,text,text,text,text,text,uuid,integer)'::regprocedure,
 'public.powerhub_update_subscriber(bigint,bigint,bigint,bigint,text,text,text,text,text,timestamptz,uuid)'::regprocedure
);
ROLLBACK;
SQL
run_prefix_order() {
  cat "$work/preflight.sql" "$work/prefix-guard.sql" "$work/upstream.sql" "$migration" \
      "$m6" "$m7" "$m8" "$m9" "$1" "$2" "$work/prefix-assert.sql" | sql -qAt
}
order_a="$(run_prefix_order "$m10a" "$m10b")"
[[ "$order_a" =~ ^[a-f0-9]{32}$ ]]
echo PR359_CBA_PREFIX_0005_THROUGH_0010_A_PASS
order_b="$(run_prefix_order "$m10b" "$m10a")"
[[ "$order_b" =~ ^[a-f0-9]{32}$ ]]
echo PR359_CBA_PREFIX_0005_THROUGH_0010_B_PASS
[[ "$order_a" == "$order_b" ]] || { echo PR359_CBA_DUPLICATE_0010_WRITER_DEFINITION_MISMATCH >&2; exit 1; }
# Run the same absent-object guard after rollback, with no modifications.
{ printf 'BEGIN READ ONLY;\n'; cat "$work/prefix-guard.sql"; printf 'ROLLBACK;\n'; } | sql -q
[[ "$(printf "SELECT count(*) FROM supabase_migrations.schema_migrations;\n" | sql -qAt)" == 4 ]]
[[ "$(printf "SELECT to_regprocedure('public.rls_auto_enable()') IS NULL AND NOT EXISTS(SELECT 1 FROM pg_event_trigger WHERE evtname='ensure_rls');\n" | sql -qAt)" == t ]]
echo PR359_CBA_DUPLICATE_0010_ORDER_WRITER_PARITY_PASS
echo PR359_CBA_PREFIX_DIAGNOSTIC_ROLLBACK_PASS

# Extend the rolled-back diagnostic through 0020. Exact historical bytes only.
# The 0011–0020 files define RPCs; this checks catalog exposure, not business behavior.
extra=()
while read -r expected filename; do
  file="supabase/migrations/$filename"
  [[ "$(git hash-object "$file")" == "$expected" ]] || exit 2
  extra+=("$file")
done <<'MANIFEST'
b23bcd2f100c365ddacd1b5b081188bba62e7d25 0011_powerhub_create_reading_rpc.sql
a2efca1a3aefffedab48c124af2bc1a14c696345 0012_powerhub_pending_reading_mutations.sql
49aab9f5b0d45e6b5ccd82bca5241fe53cd82391 0013_powerhub_approve_and_issue_invoice.sql
1c802e63eaea26d12cba7ce55196379d5981286a 0014_powerhub_create_payment_rpc.sql
111d0717acb2cf3c2ef2c1a287e9916996659175 0015_powerhub_create_expense_rpc.sql
072c9613a9b2f5c5c0520b1985ef3f171a6fd338 0016_powerhub_company_account_mutations.sql
aa9b67b7a75b6a5b16a49cf6e381b4355ac7f69a 0017_powerhub_collector_sessions.sql
dcddff9a7026003de2511ce92ee7a1423b44e527 0018_powerhub_financial_settlements.sql
568032cfc48ac6239680cc442f53dc1473991d2d 0019_powerhub_financial_settlement_status.sql
5b139638915fbca4d8648ecf6e66bfa27360eb5f 0020_powerhub_exceptional_locked_edit.sql
MANIFEST
[[ "${#extra[@]}" == 10 ]]
cat > "$work/extended-signatures.sql" <<'SQL'
CREATE TEMP TABLE cba_prefix_expected_rpc(signature text PRIMARY KEY) ON COMMIT DROP;
INSERT INTO cba_prefix_expected_rpc SELECT unnest(ARRAY[
   'public.powerhub_create_reading(bigint,bigint,bigint,bigint,uuid,timestamptz,numeric,text,text,text,text,boolean,boolean,boolean)',
   'public.powerhub_update_pending_reading(bigint,bigint,bigint,bigint,integer,numeric,timestamptz,text)',
   'public.powerhub_delete_pending_reading(bigint,bigint,bigint,bigint,integer)',
   'public.powerhub_approve_reading(bigint,bigint,bigint,bigint,integer)',
   'public.powerhub_issue_invoice_from_reading(bigint,bigint,bigint,bigint,bigint,text,timestamptz,numeric,uuid)',
   'public.powerhub_create_payment(bigint,bigint,bigint,bigint,bigint,text,numeric,text,bigint,text,text,text,text,text,bigint,uuid)',
   'public.powerhub_create_expense(bigint,bigint,bigint,bigint,text,text,numeric,text)',
   'public.powerhub_create_company_account(bigint,bigint,bigint,text,text,text,numeric,text,bigint[])',
   'public.powerhub_add_account_movement(bigint,bigint,bigint,bigint,text,numeric,text,text)',
   'public.powerhub_transfer_company_accounts(bigint,bigint,bigint,bigint,bigint,numeric,text)',
   'public.powerhub_open_collector_session(bigint,bigint,bigint,numeric,text)',
   'public.powerhub_close_collector_session(bigint,bigint,bigint,bigint,numeric,text,boolean)',
   'public.powerhub_create_financial_settlement(bigint,bigint,bigint,timestamptz,timestamptz,numeric,numeric,numeric,text)',
   'public.powerhub_set_financial_settlement_status(bigint,bigint,bigint,bigint,text)',
   'public.powerhub_exceptional_locked_edit(bigint,bigint,bigint,text,bigint,text,text,text,timestamptz,text)'
]);
SQL
cat > "$work/extended-guard.sql" <<'SQL'
DO $guard$
BEGIN
 IF EXISTS(SELECT 1 FROM cba_prefix_expected_rpc WHERE to_regprocedure(signature) IS NOT NULL)
 THEN RAISE EXCEPTION 'CB_A_EXTENDED_PREFIX_PREEXISTING_RPC'; END IF;
END $guard$;
SQL
cat > "$work/extended-assert.sql" <<'SQL'
DO $check$
DECLARE item record; fn regprocedure;
BEGIN
 FOR item IN SELECT signature FROM cba_prefix_expected_rpc LOOP
   fn := to_regprocedure(item.signature);
   IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_EXTENDED_PREFIX_MISSING_RPC: %',item.signature; END IF;
   IF NOT has_function_privilege('service_role',fn,'EXECUTE')
      OR has_function_privilege('anon',fn,'EXECUTE')
      OR has_function_privilege('authenticated',fn,'EXECUTE')
      OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
                 WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
   THEN RAISE EXCEPTION 'CB_A_EXTENDED_PREFIX_RPC_ACL: %',item.signature; END IF;
 END LOOP;
END $check$;
SELECT md5(string_agg(e.signature||'|'||pg_get_functiondef(p.oid)||'|'||coalesce(p.proacl::text,'')||'|'||p.prosecdef::text,
                      E'\n' ORDER BY e.signature))
FROM cba_prefix_expected_rpc e JOIN pg_proc p ON p.oid=to_regprocedure(e.signature);
ROLLBACK;
SQL
run_extended_order() {
  cat "$work/preflight.sql" "$work/prefix-guard.sql" "$work/extended-signatures.sql" "$work/extended-guard.sql" \
      "$work/upstream.sql" "$migration" "$m6" "$m7" "$m8" "$m9" "$1" "$2" \
      "${extra[@]}" "$work/extended-assert.sql" | sql -qAt
}
extended_a="$(run_extended_order "$m10a" "$m10b")"
[[ "$extended_a" =~ ^[a-f0-9]{32}$ ]]
echo PR359_CBA_PREFIX_0011_THROUGH_0020_A_CATALOG_PASS
extended_b="$(run_extended_order "$m10b" "$m10a")"
[[ "$extended_b" =~ ^[a-f0-9]{32}$ ]]
echo PR359_CBA_PREFIX_0011_THROUGH_0020_B_CATALOG_PASS
[[ "$extended_a" == "$extended_b" ]] || { echo PR359_CBA_EXTENDED_PREFIX_RPC_PARITY_MISMATCH >&2; exit 1; }
# Recreate the temporary signature list solely to confirm all RPCs rolled back.
{ printf 'BEGIN;\n'; cat "$work/extended-signatures.sql" "$work/extended-guard.sql" "$work/prefix-guard.sql"; printf 'ROLLBACK;\n'; } | sql -q
[[ "$(printf "SELECT count(*) FROM supabase_migrations.schema_migrations;\n" | sql -qAt)" == 4 ]]
[[ "$(printf "SELECT to_regprocedure('public.rls_auto_enable()') IS NULL AND NOT EXISTS(SELECT 1 FROM pg_event_trigger WHERE evtname='ensure_rls');\n" | sql -qAt)" == t ]]
echo PR359_CBA_EXTENDED_PREFIX_RPC_PARITY_ROLLBACK_PASS

echo 'HISTORICAL_REPLAY_ACCEPTANCE=FALSE; FULL_SCHEMA_ACCEPTANCE=FALSE; CB_A_FINAL_APPROVED=FALSE'
