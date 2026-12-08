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


# Further candidate diagnostic; original historical replay remains failed.
later=()
while read -r expected filename; do
  file="supabase/migrations/$filename"
  [[ "$(git hash-object "$file")" == "$expected" ]] || exit 2
  later+=("$file")
done <<'MANIFEST'
67891fe81b0c17f049b1db47f80138b2d9419160 0021_powerhub_company_account_settings.sql
24f30eb51aef320c27f1c5b2c799a2a6efa2d8e1 0022_powerhub_branch_settings.sql
4fff04cd3aacbc85c130c0aa211022e6a6ace7bf 0023_powerhub_sms_package_request.sql
3627414e508d7830d5576d0d90cf433edf87dbe7 0024_powerhub_custom_permission_roles.sql
b8323a272f1ac78e58e4ffc76dd065baa81cf900 0025_powerhub_update_staff_permissions.sql
87870de8ceb9d318d5c417f678a9cb4c9b11c3b6 0026_powerhub_staff_profile_status.sql
451175230009a3a99a216529bb8d6d65690031b4 0027_powerhub_assign_existing_staff.sql
822f59ede1b3500b039a849ef2e5743e7031eb24 0028_powerhub_subscriber_portal_reads.sql
639585d73aeb2eddc87e8417639b59ecf340b7ac 0029_powerhub_save_site_portal_settings.sql
8c00615690ad4007a5fa8f8705e1f3878dce0515 0030_powerhub_upsert_employee_attendance.sql
711e94812f3b0608aa8551e36a68847c7f384c6f 0031_powerhub_create_employee.sql
9362335e4bbeda3f991215ec6b52021ebaba068e 0032_powerhub_update_employee.sql
637e3797d59b56d94d18e5c6ca9c3586ce4cd112 0033_powerhub_create_employee_adjustment.sql
e35980b56ec99c89f69c5d31feecb8de7a72982c 0034_powerhub_create_payroll_draft.sql
1e30810404fbd6a8512c1cd0395a7d58a762f39b 0035_powerhub_approve_payroll.sql
6356b83d61c944fb4de593f718790bb6007b9c31 0036_powerhub_payroll_advance_allocations.sql
bda0a274ab6ba1f5ce1fe635fdd800754e5e617d 0037_powerhub_pay_payroll.sql
7d113e052d5a30b64efb0e8fe9cddf0b0f088978 0038_powerhub_request_subscription_upgrade.sql
bdbfdc6e9cc3ae470114ac6481780e0dfaed50a7 0039_powerhub_normalize_subscriber_phones.sql
03189a23795d384e34c7016a8ca47746ffe4fc32 0040_powerhub_invoice_share_links.sql
0f449d2b2113e5afccfcb14b8442d169f1494e48 0041_powerhub_invoice_share_payload_contract.sql
5d088f52683c963efa96fe154a7b52a4ae05c931 0042_powerhub_update_report_branding.sql
586e4c0d85a9280b4273337528795254ac90d1e4 0043_powerhub_finance_overview.sql
2a9b81f673d2e906704fb2a8a18020bb13529fba 0044_powerhub_tweetsms_report.sql
4ddbb28e5e68c562ab01a1af8c871f7e75f50768 0045_powerhub_advanced_dashboard.sql
30a9f74fb04df33648e3f71307cad835dd143fc8 0046_powerhub_tweetsms_configuration.sql
bb29cf383e9ef079595e2fde88d1aea304b38c09 0047_powerhub_tweetsms_runtime_secrets.sql
94b1676cf96751234cf03a26cf156ad898991c06 0048_fix_powerhub_tweetsms_runtime_secrets.sql
039f7a76d52e6fea2193ce58b4179b33681df791 0049_powerhub_tenant_tweetsms_accounts.sql
5100a52765239cc732a39b6cd5cba8184635078b 0050_powerhub_sms_dispatch.sql
7585ed93c414a1e832ca992a351bf365183ce618 0051_powerhub_queue_invoice_sms.sql
f108a8979cecc03de3c17baf66bd754feab142bd 0052_powerhub_queue_selected_invoice_sms.sql
223f2e6ca3d02a6a71b8945e641e64fdd3f9d488 0053_powerhub_queue_payment_sms.sql
501e2ef73ac5f53b3d8c21b907160a5cba72df9e 0054_powerhub_create_generator_owner_subscription.sql
8c6cfaafe55200599a338afc33bfeee7afad34ea 0055_powerhub_owner_profile_upsert.sql
345866d4693a1c5a87dc7b4d571138621e964a36 0056_powerhub_bulk_upsert_subscribers.sql
345866d4693a1c5a87dc7b4d571138621e964a36 0057_powerhub_bulk_reference_semantics.sql
bc0bcd8c458ba047ff34f25c50c0d59cf4025af1 0058_fix_tweetsms_test_rpc.sql
cdfec772b9fdbf72da4868e3acdf6163ea968769 0059_fix_tweetsms_alert_column_ambiguity.sql
6a85063ea69f774295aa7979dab99798739abaa9 0060_admin_subscription_upgrade_enrichment_rpc.sql
0de22096f30c1da8a3cedc92cb0bdb09c3779c6f 0060_powerhub_request_owner_access_recovery.sql
MANIFEST
[[ "${#later[@]}" == 41 ]]
m54="${later[33]}"
m55="${later[34]}"
m60a="${later[39]}"
m60b="${later[40]}"
[[ "$m54" == */0054_powerhub_create_generator_owner_subscription.sql &&
   "$m55" == */0055_powerhub_owner_profile_upsert.sql &&
   "$m60a" == */0060_admin_subscription_upgrade_enrichment_rpc.sql &&
   "$m60b" == */0060_powerhub_request_owner_access_recovery.sql ]]
emit_migrations() {
  local migration_file
  for migration_file in "$@"; do
    printf '\\echo CB_A_DIAGNOSTIC_APPLY %s\n' "$(basename "$migration_file")"
    cat "$migration_file"
    printf '\n'
  done
}
emit_through_0021() {
  cat "$work/preflight.sql" "$work/prefix-guard.sql"
  printf '\\set VERBOSITY verbose\n'
  emit_migrations "$work/upstream.sql" "$migration" "$m6" "$m7" "$m8" "$m9" "$m10a" "$m10b" \
    "${extra[@]}" "${later[0]}"
}
m22="${later[1]}"
[[ "$m22" == */0022_powerhub_branch_settings.sql ]]
# Reproduce the original syntax error on the exact pinned historical bytes.
if { emit_through_0021; emit_migrations "$m22"; printf 'ROLLBACK;\n'; } | sql -qAt >"$work/0022-original.log" 2>&1; then
  echo CB_A_0022_EXPECTED_FAILURE_NOT_REPRODUCED >&2
  exit 1
fi
cat "$work/0022-original.log"
[[ "$(grep '^CB_A_DIAGNOSTIC_APPLY ' "$work/0022-original.log" | tail -1)" == "CB_A_DIAGNOSTIC_APPLY $(basename "$m22")" ]]
grep -Fq '42601: syntax error at or near "$"' "$work/0022-original.log"
echo PR359_CBA_ORIGINAL_0022_DELIMITER_FAILURE_REPRODUCED
# Only change the two exact delimiter lines in a disposable file; do not
# rewrite other function bodies, ACLs, data, or historical repository files.
node --input-type=module - "$m22" > "$work/0022-delimiter-candidate.sql" <<'NODE'
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
const source=readFileSync(process.argv[2],"utf8");
const start="set search_path=public,pg_temp as $\n";
const end="end; $;\n";
assert.equal(source.split(start).length,2);
assert.equal(source.split(end).length,2);
const fixed=source.replace(start,()=>start.replace("$",()=>"$$")).replace(end,()=>end.replace("$",()=>"$$"));
assert.equal(fixed.length,source.length+2);
process.stdout.write(fixed);
NODE
cat > "$work/0022-assert.sql" <<'SQL'
DO $verify$
DECLARE fn regprocedure;
BEGIN
 FOREACH fn IN ARRAY ARRAY[
   'public.powerhub_create_site(bigint,bigint,text,text,text,text)'::regprocedure,
   'public.powerhub_update_site_anomaly(bigint,bigint,bigint,integer)'::regprocedure,
   'public.powerhub_update_site(bigint,bigint,bigint,text,text,text,text,integer)'::regprocedure
 ] LOOP
  IF (SELECT prosecdef FROM pg_proc WHERE oid=fn)
     OR NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE')
     OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
               WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_0022_CANDIDATE_RPC_ACL'; END IF;
 END LOOP;
END $verify$;
ROLLBACK;
SQL
{ emit_through_0021; emit_migrations "$work/0022-delimiter-candidate.sql"; cat "$work/0022-assert.sql"; } | sql -qAt
[[ "$(printf "SELECT count(*) FROM supabase_migrations.schema_migrations;\n" | sql -qAt)" == 4 ]]
[[ "$(printf "SELECT to_regprocedure('public.powerhub_create_site(bigint,bigint,text,text,text,text)') IS NULL AND to_regprocedure('public.rls_auto_enable()') IS NULL AND NOT EXISTS(SELECT 1 FROM pg_event_trigger WHERE evtname='ensure_rls');\n" | sql -qAt)" == t ]]
echo PR359_CBA_0022_DELIMITER_CANDIDATE_ACL_ROLLBACK_PASS
emit_before_0054() {
  emit_through_0021
  emit_migrations "$work/0022-delimiter-candidate.sql" "${later[@]:2:31}"
}
# Require exact error location and SQLSTATE. ON_ERROR_STOP disconnect rolls back.
if { emit_before_0054; emit_migrations "$m54"; printf 'ROLLBACK;\n'; } | sql -qAt >"$work/0054-original.log" 2>&1; then
  echo CB_A_0054_EXPECTED_FAILURE_NOT_REPRODUCED >&2
  exit 1
fi
cat "$work/0054-original.log"
[[ "$(grep '^CB_A_DIAGNOSTIC_APPLY ' "$work/0054-original.log" | tail -1)" == "CB_A_DIAGNOSTIC_APPLY $(basename "$m54")" ]]
grep -Eq 'ERROR: +42883: function (public\.)?powerhub_create_generator_owner_subscription\(.*\) does not exist' "$work/0054-original.log"
echo PR359_CBA_ORIGINAL_0054_ACL_SIGNATURE_FAILURE_REPRODUCED
# Temporary ACL-only correction from the next pinned historical source.
node --input-type=module - "$m54" "$m55" > "$work/0054-acl-candidate.sql" <<'NODE'
import assert from "node:assert/strict";
import {readFileSync} from "node:fs";
const original=readFileSync(process.argv[2],"utf8");
const successor=readFileSync(process.argv[3],"utf8");
const prefixes=["revoke all on function public.powerhub_create_generator_owner_subscription(","grant execute on function public.powerhub_create_generator_owner_subscription("];
const suffixes=[") from public, anon, authenticated;",") to service_role;"];
function getAcl(source) {
  return prefixes.map((prefix,i)=>{
    const matches=source.split("\n").filter(line=>line.startsWith(prefix)&&line.endsWith(suffixes[i]));
    assert.equal(matches.length,1,"expected exactly one pinned ACL statement");
    return matches[0];
  });
}
const old=getAcl(original),next=getAcl(successor);
const signature=["bigint","uuid",...Array(15).fill("text"),"timestamptz"].join(", ");
assert.ok(original.includes("p_ends_at timestamptz default null")&&successor.includes("p_ends_at timestamptz default null"));
for(let i=0;i<2;i++) {
  assert.equal(next[i],prefixes[i]+signature+suffixes[i]);
  assert.notEqual(old[i],next[i]);
}
let fixed=original;
for(let i=0;i<2;i++) fixed=fixed.replace(old[i],()=>next[i]);
assert.deepEqual(getAcl(fixed),next);
let reversed=fixed;
for(let i=0;i<2;i++) reversed=reversed.replace(next[i],()=>old[i]);
assert.equal(reversed,original,"only the two original ACL statements may change");
process.stdout.write(fixed);
NODE
# Characterize the actual historical 0060 ACL before trying a restrictive
# diagnostic candidate. Never change the original file or global defaults.
cat > "$work/0060-acl-diagnostic.sql" <<'SQL'
DO $verify$
DECLARE fn regprocedure := to_regprocedure('public.powerhub_admin_subscription_upgrade_requests()');
        service_ok boolean; anon_ok boolean; auth_ok boolean; public_ok boolean;
        anon_direct boolean; auth_direct boolean;
BEGIN
 IF fn IS NULL OR NOT (SELECT prosecdef FROM pg_proc WHERE oid=fn)
 THEN RAISE EXCEPTION 'CB_A_0060_EXPECTED_ADMIN_RPC_MISSING'; END IF;
 service_ok:=has_function_privilege('service_role',fn,'EXECUTE');
 anon_ok:=has_function_privilege('anon',fn,'EXECUTE');
 auth_ok:=has_function_privilege('authenticated',fn,'EXECUTE');
 SELECT coalesce(bool_or(a.grantee=0 AND a.privilege_type='EXECUTE'),false),
        coalesce(bool_or(a.grantee='anon'::regrole AND a.privilege_type='EXECUTE'),false),
        coalesce(bool_or(a.grantee='authenticated'::regrole AND a.privilege_type='EXECUTE'),false)
 INTO public_ok,anon_direct,auth_direct
 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
 WHERE p.oid=fn;
 RAISE NOTICE 'CB_A_0060_ORIGINAL_ACL service=% anon=% authenticated=% public=% anon_direct=% authenticated_direct=%',
 service_ok,anon_ok,auth_ok,public_ok,anon_direct,auth_direct;
 IF NOT service_ok OR public_ok OR NOT (anon_ok OR auth_ok)
    OR anon_ok IS DISTINCT FROM anon_direct OR auth_ok IS DISTINCT FROM auth_direct
 THEN RAISE EXCEPTION 'CB_A_0060_UNEXPECTED_ACL_PROVENANCE'; END IF;
END $verify$;
-- Explicit, narrowly scoped revocation, in the rolled-back diagnostic only.
REVOKE ALL ON FUNCTION public.powerhub_admin_subscription_upgrade_requests() FROM PUBLIC, anon, authenticated;
DO $verify$
DECLARE fn regprocedure := 'public.powerhub_admin_subscription_upgrade_requests()'::regprocedure;
BEGIN
 IF NOT has_function_privilege('service_role',fn,'EXECUTE')
    OR has_function_privilege('anon',fn,'EXECUTE')
    OR has_function_privilege('authenticated',fn,'EXECUTE')
    OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
              WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_0060_RESTRICTIVE_ACL_CANDIDATE_FAILED'; END IF;
 RAISE NOTICE 'PR359_CBA_0060_DIRECT_ACL_EXPOSURE_REPRODUCED_AND_RESTRICTED_PASS';
END $verify$;
SQL
cat > "$work/later-assert.sql" <<'SQL'
DO $verify$
DECLARE signature text; fn regprocedure;
BEGIN
 FOREACH signature IN ARRAY ARRAY[
  'public.powerhub_create_generator_owner_subscription(bigint,uuid,text,text,text,text,text,text,text,text,text,text,text,text,text,text,text,timestamptz)',
  'public.powerhub_bulk_upsert_subscribers(bigint,bigint,bigint,jsonb,boolean,integer)',
  'public.powerhub_create_invoice_share_link(bigint,bigint,bigint,bigint,text,text,timestamptz)',
  'public.powerhub_queue_payment_sms(bigint,bigint,bigint,text,bigint,bigint,text,text)',
  'public.powerhub_admin_subscription_upgrade_requests()',
  'public.powerhub_admin_request_owner_access_recovery(bigint,bigint,text)'
 ] LOOP
  fn:=to_regprocedure(signature);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_LATER_PREFIX_MISSING: %',signature; END IF;
  IF NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE')
     OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
               WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_LATER_PREFIX_ACL: %',signature; END IF;
 END LOOP;
 IF NOT EXISTS(SELECT 1 FROM pg_class WHERE oid=to_regclass('public.payroll_adjustment_allocations') AND relrowsecurity)
 THEN RAISE EXCEPTION 'CB_A_LATER_PREFIX_PAYROLL_RLS'; END IF;
END $verify$;
SELECT 'CB_A_0060_DIGEST='||md5(string_agg(p.oid::regprocedure::text||'|'||pg_get_functiondef(p.oid)||'|'||
 coalesce(p.proacl::text,'')||'|'||p.prosecdef::text,E'\n' ORDER BY p.oid::regprocedure::text))
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public' AND p.prokind='f' AND p.proname LIKE 'powerhub_%';
ROLLBACK;
SQL
run_later_order() {
  local label="$1"; shift
  if ! { emit_before_0054
         emit_migrations "$work/0054-acl-candidate.sql" "${later[@]:34:5}" "$@"
         cat "$work/0060-acl-diagnostic.sql" "$work/later-assert.sql"; } | sql -qAt > "$work/later-$label.log" 2>&1; then
    cat "$work/later-$label.log" >&2
    return 1
  fi
  cat "$work/later-$label.log" >&2
  grep -E '^CB_A_0060_DIGEST=[a-f0-9]{32}$' "$work/later-$label.log"
}
digest_a="$(run_later_order A "$m60a" "$m60b")"
echo PR359_CBA_0054_AND_0060_ACL_CANDIDATES_ORDER_A_PASS
digest_b="$(run_later_order B "$m60b" "$m60a")"
echo PR359_CBA_0054_AND_0060_ACL_CANDIDATES_ORDER_B_PASS
[[ "$digest_a" == "$digest_b" && "$digest_a" =~ ^CB_A_0060_DIGEST=[a-f0-9]{32}$ ]]
[[ "$(printf "SELECT count(*) FROM supabase_migrations.schema_migrations;\n" | sql -qAt)" == 4 ]]
[[ "$(printf "SELECT to_regprocedure('public.rls_auto_enable()') IS NULL AND NOT EXISTS(SELECT 1 FROM pg_event_trigger WHERE evtname='ensure_rls') AND to_regclass('public.payroll_adjustment_allocations') IS NULL AND to_regprocedure('public.powerhub_admin_subscription_upgrade_requests()') IS NULL AND to_regprocedure('public.powerhub_admin_request_owner_access_recovery(bigint,bigint,text)') IS NULL;\n" | sql -qAt)" == t ]]
echo PR359_CBA_0060_CANDIDATE_FUNCTION_PARITY_ROLLBACK_PASS


# Advance beyond 0060 in a separate rollback transaction. Missing numerical
# versions 0063–0077 are not invented; only the six actual pinned files run.
post60=()
while read -r expected filename; do
  file="supabase/migrations/$filename"
  [[ "$(git hash-object "$file")" == "$expected" ]] || exit 2
  post60+=("$file")
done <<'MANIFEST'
d839efbca2d734f7e94e8c5c478df71850a7cf1c 0061_powerhub_invite_tenant_access.sql
687b9c1418c5c3b497b5ba62479ff24da211814a 0062_powerhub_admin_sms_plans.sql
b0289d047453343bd8b43854e47e8aaac39ce527 0078_p5_5_dashboard_hot_path_indexes.sql
dd8e334f6b9f8a92f860501e8b6a2dc5d3883143 0079_p5_5_dashboard_aggregate_read_models.sql
8a42cc7937bd99fe31eff2315151f6337b0e380a 0080_p5_5_collector_closed_at_index.sql
b145fba54744a1006baf3396a0260d3cf1c400a4 0081_p6_financial_rls_hardening_fixes.sql
MANIFEST
[[ "${#post60[@]}" == 6 ]]
cat > "$work/post60-assert.sql" <<'SQL'
DO $verify$
DECLARE fn regprocedure; idx text;
BEGIN
 FOREACH fn IN ARRAY ARRAY[
 'public.powerhub_admin_invite_tenant_access(bigint,bigint,bigint,text,text,text,text,timestamptz)'::regprocedure,
 'public.powerhub_admin_create_sms_plan(bigint,text,text,text,integer,boolean)'::regprocedure,
 'public.powerhub_admin_update_sms_plan(bigint,bigint,text,text,integer,boolean)'::regprocedure,
 'public.powerhub_dashboard_reading_kpis(bigint,bigint,timestamptz,timestamptz)'::regprocedure,
 'public.powerhub_dashboard_collector_performance(bigint,bigint,timestamptz,timestamptz)'::regprocedure
 ] LOOP
  IF NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE')
     OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
               WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_POST60_RPC_ACL: %',fn; END IF;
 END LOOP;
 FOREACH idx IN ARRAY ARRAY['collector_sessions_site_opened_at_idx','invoices_site_issue_date_idx',
 'expenses_site_created_at_idx','notification_messages_subscriber_status_idx','collector_sessions_site_closed_at_idx'] LOOP
  IF NOT EXISTS(SELECT 1 FROM pg_index WHERE indexrelid=to_regclass('public.'||idx) AND indisvalid)
  THEN RAISE EXCEPTION 'CB_A_POST60_INDEX: %',idx; END IF;
 END LOOP;
 IF NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.invoices'::regclass AND conname='invoices_billing_period_check' AND convalidated)
 THEN RAISE EXCEPTION 'CB_A_POST60_BILLING_CONSTRAINT'; END IF;
END $verify$;
ROLLBACK;
SQL
{ emit_before_0054
  emit_migrations "$work/0054-acl-candidate.sql" "${later[@]:34:5}" "$m60a" "$m60b"
  cat "$work/0060-acl-diagnostic.sql"
  emit_migrations "${post60[@]}"
  cat "$work/post60-assert.sql"
} | sql -qAt
[[ "$(printf "SELECT count(*) FROM supabase_migrations.schema_migrations;\n" | sql -qAt)" == 4 ]]
[[ "$(printf "SELECT to_regprocedure('public.rls_auto_enable()') IS NULL AND to_regprocedure('public.powerhub_admin_invite_tenant_access(bigint,bigint,bigint,text,text,text,text,timestamptz)') IS NULL AND to_regprocedure('public.powerhub_dashboard_reading_kpis(bigint,bigint,timestamptz,timestamptz)') IS NULL;\n" | sql -qAt)" == t ]]
echo PR359_CBA_PREFIX_0061_THROUGH_0081_CATALOG_ROLLBACK_PASS


# The remaining four-digit files in the pinned repository prefix.
post81=()
while read -r expected filename; do
  file="supabase/migrations/$filename"
  [[ "$(git hash-object "$file")" == "$expected" ]] || exit 2
  post81+=("$file")
done <<'MANIFEST'
9866249610e8c32f8be06368b3de497da2e08fd8 0082_p6_financial_rpc_runtime_fixes.sql
005d54da7d4fad81ff00ef2abe2791c2eea57300 0083_powerhub_atomic_mobile_approval_invoice_notifications.sql
ae8d979903de7de6858babb39307d59a059252f0 0084_powerhub_admin_branch_settings.sql
0964d2164399f8f8f5ec201978471b706ea79854 0085_reconcile_staging_security_tables.sql
6d36d188620e4d35bdd968f4de954df3d2400c0a 0086_accept_pending_invitations_supabase.sql
e21a86f8c1545abbd0be43e49729743e160d497f 0087_admin_sms_plan_rpcs.sql
ffd277fcac8e4bfcaea268155d55e3aae1bf479d 0088_admin_platform_access_rpcs.sql
c92d677797f0f6cd6c9970414e847ac6e93ba470 0089_reconcile_staff_rbac_and_company_account_rpcs.sql
MANIFEST
[[ "${#post81[@]}" == 8 ]]
# 0087 removes defaults from the two functions created by 0062. PostgreSQL
# rejects CREATE OR REPLACE in that case (42P13). Characterize a transactional
# RESTRICT drop/recreate with original 0087 bytes; never CASCADE or edit history.
cat > "$work/0087-defaults-preflight.sql" <<'SQL'
CREATE TEMP TABLE cba_0087_before ON COMMIT DROP AS
SELECT p.oid::regprocedure::text AS signature,p.proowner,p.prosecdef,p.proconfig,p.proacl,p.pronargdefaults
FROM pg_proc p
WHERE p.oid IN ('public.powerhub_admin_create_sms_plan(bigint,text,text,text,integer,boolean)'::regprocedure,
                'public.powerhub_admin_update_sms_plan(bigint,bigint,text,text,integer,boolean)'::regprocedure);
DO $verify$
BEGIN
 IF (SELECT count(*) FROM cba_0087_before)<>2
    OR (SELECT count(*) FROM cba_0087_before WHERE pronargdefaults IN (3,4) AND prosecdef
           AND proowner=(SELECT oid FROM pg_roles WHERE rolname=current_user))<>2
    OR (SELECT count(*) FROM cba_0087_before WHERE signature LIKE '%create_sms_plan%' AND pronargdefaults=3)<>1
    OR (SELECT count(*) FROM cba_0087_before WHERE signature LIKE '%update_sms_plan%' AND pronargdefaults=4)<>1
 THEN RAISE EXCEPTION 'CB_A_0087_UNEXPECTED_SOURCE_CONTRACT'; END IF;
END $verify$;
DROP FUNCTION public.powerhub_admin_create_sms_plan(bigint,text,text,text,integer,boolean) RESTRICT;
DROP FUNCTION public.powerhub_admin_update_sms_plan(bigint,bigint,text,text,integer,boolean) RESTRICT;
SQL
cat > "$work/0087-defaults-assert.sql" <<'SQL'
DO $verify$
DECLARE old record; fn regprocedure; actual record;
BEGIN
 FOR old IN SELECT * FROM cba_0087_before LOOP
  fn:=to_regprocedure(old.signature);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_0087_MISSING_FUNCTION: %',old.signature; END IF;
  SELECT p.proowner,p.prosecdef,p.proconfig,p.pronargdefaults INTO STRICT actual FROM pg_proc p WHERE p.oid=fn;
  IF actual.proowner IS DISTINCT FROM old.proowner
     OR actual.prosecdef IS DISTINCT FROM old.prosecdef
     OR actual.proconfig IS DISTINCT FROM old.proconfig
     OR actual.pronargdefaults<>0
     OR NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE')
     OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
       WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
     OR EXISTS(
       (SELECT grantor,grantee,privilege_type,is_grantable FROM aclexplode(old.proacl)
        EXCEPT SELECT grantor,grantee,privilege_type,is_grantable FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) WHERE p.oid=fn)
       UNION ALL
       (SELECT grantor,grantee,privilege_type,is_grantable FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) WHERE p.oid=fn
        EXCEPT SELECT grantor,grantee,privilege_type,is_grantable FROM aclexplode(old.proacl))
     )
  THEN RAISE EXCEPTION 'CB_A_0087_RECREATED_CONTRACT_MISMATCH: %',fn; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_0087_DEFAULT_REMOVAL_RESTRICT_ACL_CANDIDATE_PASS';
END $verify$;
SQL
cat > "$work/post81-assert.sql" <<'SQL'
DO $verify$
DECLARE fn regprocedure; rel text;
BEGIN
 FOREACH fn IN ARRAY ARRAY[
 'public.powerhub_approve_and_issue_mobile_reading(bigint,bigint,bigint,bigint,integer,timestamptz,text,numeric)'::regprocedure,
 'public.powerhub_admin_save_tenant_branch_settings(bigint,bigint,boolean,integer,text)'::regprocedure,
 'public.powerhub_accept_pending_platform_invitation(uuid,text)'::regprocedure,
 'public.powerhub_accept_pending_tenant_invitations(uuid,text)'::regprocedure,
 'public.powerhub_admin_invite_platform_access(bigint,text,text,text,timestamptz)'::regprocedure,
 'public.powerhub_admin_set_platform_account_status(bigint,bigint,text)'::regprocedure,
 'public.powerhub_admin_set_platform_access_role(bigint,bigint,text)'::regprocedure,
 'public.powerhub_create_company_account(bigint,bigint,bigint,text,text,text,numeric,text,bigint[])'::regprocedure,
 'public.powerhub_add_account_movement(bigint,bigint,bigint,bigint,text,numeric,text,text)'::regprocedure,
 'public.powerhub_transfer_company_accounts(bigint,bigint,bigint,bigint,bigint,numeric,text)'::regprocedure,
 'public.powerhub_update_staff_profile_permissions(bigint,bigint,bigint,bigint,bigint,jsonb)'::regprocedure
 ] LOOP
  IF NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE')
     OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
               WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_POST81_RPC_ACL: %',fn; END IF;
 END LOOP;
 FOREACH rel IN ARRAY ARRAY['platform_security_events','platform_security_settings'] LOOP
  IF NOT EXISTS(SELECT 1 FROM pg_class WHERE oid=to_regclass('public.'||rel) AND relrowsecurity)
  THEN RAISE EXCEPTION 'CB_A_POST81_SECURITY_RLS: %',rel; END IF;
 END LOOP;
END $verify$;
ROLLBACK;
SQL
emit_through_0089() {
  emit_before_0054
  emit_migrations "$work/0054-acl-candidate.sql" "${later[@]:34:5}" "$m60a" "$m60b"
  cat "$work/0060-acl-diagnostic.sql"
  emit_migrations "${post60[@]}" "${post81[@]:0:5}"
  cat "$work/0087-defaults-preflight.sql"
  emit_migrations "${post81[5]}"
  cat "$work/0087-defaults-assert.sql"
  emit_migrations "${post81[@]:6}"
}
{ emit_through_0089; cat "$work/post81-assert.sql"; } | sql -qAt
[[ "$(printf "SELECT count(*) FROM supabase_migrations.schema_migrations;\n" | sql -qAt)" == 4 ]]
[[ "$(printf "SELECT to_regprocedure('public.rls_auto_enable()') IS NULL AND to_regprocedure('public.powerhub_approve_and_issue_mobile_reading(bigint,bigint,bigint,bigint,integer,timestamptz,text,numeric)') IS NULL AND to_regprocedure('public.powerhub_accept_pending_platform_invitation(uuid,text)') IS NULL;\n" | sql -qAt)" == t ]]
[[ "$(printf "SELECT to_regprocedure('public.powerhub_admin_create_sms_plan(bigint,text,text,text,integer,boolean)') IS NULL AND to_regprocedure('public.powerhub_admin_update_sms_plan(bigint,bigint,text,text,integer,boolean)') IS NULL;\n" | sql -qAt)" == t ]]
echo PR359_CBA_PREFIX_0082_THROUGH_0089_CATALOG_ROLLBACK_PASS

# Whole dated-history candidate replay. The original local reset has already
# failed and the rollback diagnostics above have completed. Only this unlinked,
# disposable CI stack is changed; no historical ledger rows are synthesized.
# Unlike the prefix experiments, later migrations may contain transaction
# control, so do not claim a whole-history rollback transaction.
[[ -n "${RUNNER_TEMP:-}" && -n "${GITHUB_WORKSPACE:-}" ]] || exit 2
[[ "${LOCAL_PROJECT:-}" == "$RUNNER_TEMP/pr359-cba-local-schema" ]] || exit 2
[[ -f "$LOCAL_PROJECT/supabase/config.toml" && ! -e "$LOCAL_PROJECT/supabase/.temp/project-ref" ]] || exit 2
grep -Fxq 'project_id = "pr359-cba-local-schema"' "$LOCAL_PROJECT/supabase/config.toml"
[[ "$(docker_local inspect -f '{{.Name}}' "$source")" == /supabase_db_pr359-cba-local-schema ]] || exit 2

# Verify the complete filename set and every source blob before changing the
# disposable prefix. Lexical order is a candidate, not historical provenance.
dated=()
while read -r expected filename; do
  [[ "$expected" =~ ^[a-f0-9]{40}$ && "$filename" =~ ^[0-9]{8,}_[A-Za-z0-9_.-]+\.sql$ ]] || exit 2
  [[ "$(git hash-object "supabase/migrations/$filename")" == "$expected" ]] || exit 2
  dated+=("$filename")
done < scripts/pr359-cba-dated-migrations.manifest
[[ "${#dated[@]}" == 624 ]] || exit 2
printf '%s\n' "${dated[@]}" > "$work/dated-expected.txt"
find supabase/migrations -maxdepth 1 -type f -name '*.sql' -printf '%f\n' |
  grep -E '^[0-9]{8,}_' | LC_ALL=C sort > "$work/dated-actual.txt"
cmp "$work/dated-expected.txt" "$work/dated-actual.txt"
cut -d_ -f1 "$work/dated-expected.txt" | uniq -d > "$work/duplicate-actual.txt"
printf '%s\n' 20260916190000 20260922123000 20260926123000 20261013170000 > "$work/duplicate-expected.txt"
cmp "$work/duplicate-expected.txt" "$work/duplicate-actual.txt"
echo PR359_CBA_DATED_624_SOURCE_AND_DUPLICATE_MANIFEST_PASS

# Commit the already-characterized prefix on the throwaway local stack only.
# The workflow always destroys this stack without backup; do not use this
# path on a hosted or linked project. Retain the original reset failure.
[[ "$(tail -n1 "$work/post81-assert.sql")" == 'ROLLBACK;' ]] || exit 2
sed '$s/^ROLLBACK;$/COMMIT;/' "$work/post81-assert.sql" > "$work/post81-candidate-commit.sql"
{ emit_through_0089; cat "$work/post81-candidate-commit.sql"; } | sql -qAt
[[ "$(printf "SELECT count(*) FROM supabase_migrations.schema_migrations;\n" | sql -qAt)" == 4 ]]
echo PR359_CBA_DISPOSABLE_CANDIDATE_PREFIX_0089_COMMITTED

# The 0086/0088 definitions conflict with the three pinned September
# replacements (OUT row shape or parameter name changes). Execute only these
# explicit replacements atomically; preserve source bytes, owner and ACL.
emit_dated_contract_replacement() {
  local signature="$1" old_result="$2" new_result="$3" old_argnames="$4" new_argnames="$5" file="$6"
  local security_mode="${7:-definer}" acl_mode="${8:-source}" config_mode="${9:-preserve}"
  [[ "$security_mode" == definer || "$security_mode" == invoker ]] || return 2
  [[ "$acl_mode" == source || "$acl_mode" == preserve ]] || return 2
  case "$config_mode" in
    preserve) ;;
    platform_role_audit_path)
      [[ "$signature" == "public.powerhub_admin_set_platform_access_role(bigint,bigint,text)" && "$security_mode" == definer && "$acl_mode" == source ]] || return 2
      [[ "$(git hash-object "$file")" == 2db235d33f6f0edee5bfe9f8512d9caacdfa464f ]] || return 2;;
    *) return 2;;
  esac
  printf '%s\n' 'BEGIN;'
  printf "\\\\set cba_sig '%s'\n\\\\set cba_old_result '%s'\n\\\\set cba_new_result '%s'\n\\\\set cba_old_names '%s'\n\\\\set cba_new_names '%s'\n" \
    "$signature" "$old_result" "$new_result" "$old_argnames" "$new_argnames"
  printf "\\\\set cba_security_mode '%s'\n" "$security_mode"
  printf "\\\\set cba_config_mode '%s'\n" "$config_mode"
  cat <<'SQL'
CREATE TEMP TABLE cba_dated_rpc_before ON COMMIT DROP AS
SELECT p.oid::regprocedure::text AS signature, p.proowner,p.prosecdef,p.proconfig,p.proacl,
       pg_get_function_result(p.oid) AS result_type,array_to_string(p.proargnames,',') AS argnames
FROM pg_proc p WHERE p.oid=to_regprocedure(:'cba_sig');
SELECT set_config('cba.old_result', :'cba_old_result', true),
       set_config('cba.old_names', :'cba_old_names', true),
       set_config('cba.new_result', :'cba_new_result', true),
       set_config('cba.new_names', :'cba_new_names', true),
       set_config('cba.security_mode', :'cba_security_mode', true),
       set_config('cba.config_mode', :'cba_config_mode', true);
DO $verify$
BEGIN
 IF (SELECT count(*) FROM cba_dated_rpc_before)<>1 OR NOT EXISTS(
    SELECT 1 FROM cba_dated_rpc_before WHERE result_type=current_setting('cba.old_result')
      AND argnames=current_setting('cba.old_names')
      AND prosecdef=(current_setting('cba.security_mode')='definer')
      AND proowner=(SELECT oid FROM pg_roles WHERE rolname=current_user)
      AND has_function_privilege('service_role',signature,'EXECUTE')
      AND NOT has_function_privilege('anon',signature,'EXECUTE')
      AND NOT has_function_privilege('authenticated',signature,'EXECUTE')
      AND NOT EXISTS(SELECT 1 FROM aclexplode(proacl) a WHERE a.grantee=0)
 ) THEN
   RAISE NOTICE 'CB_A_DATED_RPC_SOURCE_DIAGNOSTIC: %', (SELECT jsonb_agg(jsonb_build_object('signature',signature,'result',result_type,'args',argnames,'config',proconfig,'definer',prosecdef,'owner',pg_get_userbyid(proowner))) FROM cba_dated_rpc_before);
   RAISE EXCEPTION 'CB_A_DATED_RPC_SOURCE_MISMATCH';
 END IF;
 IF current_setting('cba.config_mode')='platform_role_audit_path' AND NOT EXISTS(
   SELECT 1 FROM cba_dated_rpc_before WHERE proconfig=ARRAY['search_path=""']::text[]
 ) THEN RAISE EXCEPTION 'CB_A_PLATFORM_ROLE_AUDIT_PATH_SOURCE_MISMATCH'; END IF;
END $verify$;
SELECT format('DROP FUNCTION %s RESTRICT',signature) FROM cba_dated_rpc_before
\gexec
SQL
  cat "$file"
  printf '\n'
  if [[ "$config_mode" == platform_role_audit_path ]]; then
    # 221945 deliberately hardened the path to empty. 241700 restores a
    # broader path in the original source. Its role RPC references qualified
    # relations and built-ins; retain the audited path in the local candidate.
    # This is an explicit candidate divergence, not original historical parity.
    cat <<'SQL'
DO $path$
DECLARE fn regprocedure := 'public.powerhub_admin_set_platform_access_role(bigint,bigint,text)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND proconfig=ARRAY['search_path=public, pg_temp']::text[])
 THEN RAISE EXCEPTION 'CB_A_PLATFORM_ROLE_RECONCILIATION_PATH_SOURCE_MISMATCH'; END IF;
 ALTER FUNCTION public.powerhub_admin_set_platform_access_role(bigint,bigint,text) SET search_path = '';
 RAISE NOTICE 'PR359_CBA_PLATFORM_ROLE_AUDIT_PATH_RETAINED_CANDIDATE_ONLY';
END $path$;
SQL
  fi
  if [[ "$acl_mode" == preserve ]]; then
    # CREATE OR REPLACE preserves ACL; our explicit RESTRICT recreation does
    # not. The pinned deny-all migration contains no ACL statements. Restore
    # only the previously verified owner/service grant shape, atomically.
    cat <<'SQL'
DO $acl$
DECLARE old record;
BEGIN
 SELECT * INTO STRICT old FROM cba_dated_rpc_before;
 IF (SELECT count(*) FROM aclexplode(old.proacl))<>2
    OR NOT EXISTS(SELECT 1 FROM aclexplode(old.proacl) a WHERE a.grantee=old.proowner
      AND a.grantor=old.proowner AND a.privilege_type='EXECUTE' AND NOT a.is_grantable)
    OR NOT EXISTS(SELECT 1 FROM aclexplode(old.proacl) a JOIN pg_roles r ON r.oid=a.grantee
      WHERE r.rolname='service_role' AND a.grantor=old.proowner AND a.privilege_type='EXECUTE' AND NOT a.is_grantable)
 THEN RAISE EXCEPTION 'CB_A_DATED_PRESERVE_ACL_UNEXPECTED_SOURCE'; END IF;
 EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated',old.signature);
 EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role',old.signature);
END $acl$;
SQL
  fi
  cat <<'SQL'
DO $verify$
DECLARE old record; actual record; fn regprocedure;
BEGIN
 SELECT * INTO STRICT old FROM cba_dated_rpc_before;
 fn:=to_regprocedure(old.signature);
 IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_DATED_RPC_REPLACEMENT_MISSING'; END IF;
 SELECT p.proowner,p.prosecdef,p.proconfig,pg_get_function_result(p.oid) AS result_type,
        array_to_string(p.proargnames,',') AS argnames INTO STRICT actual FROM pg_proc p WHERE p.oid=fn;
 IF actual.proowner IS DISTINCT FROM old.proowner OR actual.prosecdef IS DISTINCT FROM old.prosecdef
    OR actual.proconfig IS DISTINCT FROM old.proconfig
    OR actual.result_type IS DISTINCT FROM current_setting('cba.new_result')
    OR actual.argnames IS DISTINCT FROM current_setting('cba.new_names')
    OR NOT has_function_privilege('service_role',fn,'EXECUTE')
    OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
    OR EXISTS(
       (SELECT grantor,grantee,privilege_type,is_grantable FROM aclexplode(old.proacl)
        EXCEPT SELECT grantor,grantee,privilege_type,is_grantable FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) WHERE p.oid=fn)
       UNION ALL
       (SELECT grantor,grantee,privilege_type,is_grantable FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) WHERE p.oid=fn
        EXCEPT SELECT grantor,grantee,privilege_type,is_grantable FROM aclexplode(old.proacl))
    )
 THEN RAISE EXCEPTION 'CB_A_DATED_RPC_REPLACEMENT_MISMATCH: %',fn; END IF;
 RAISE NOTICE 'PR359_CBA_DATED_RPC_RESTRICT_REPLACEMENT_PASS: %',fn;
END $verify$;
COMMIT;
SQL
}
# Supabase Cron is a real managed extension, not an application table.
# Enable only on the guarded, disposable local stack and disable its worker
# globally BEFORE creating any job metadata. Never emulate cron.job or run jobs.
cron_candidate_ready=false
cron_jobs_disabled() {
  [[ "$(sql -qAt -c "SELECT EXISTS(SELECT 1 FROM pg_settings WHERE name='cron.launch_active_jobs' AND context='sighup' AND setting='off');")" == t ]]
}
prepare_candidate_cron() {
  [[ "$cron_candidate_ready" == false ]] || return 2
  [[ "$(sql -qAt -c "SELECT current_database()='postgres' AND current_setting('cron.database_name',true)='postgres' AND EXISTS(SELECT 1 FROM pg_settings WHERE name='cron.launch_active_jobs' AND context='sighup') AND EXISTS(SELECT 1 FROM pg_available_extensions WHERE name='pg_cron') AND NOT EXISTS(SELECT 1 FROM pg_extension WHERE extname='pg_cron') AND to_regnamespace('cron') IS NULL;")" == t ]] ||
    { echo 'CB_A_CRON_LOCAL_PREREQUISITE_MISMATCH' >&2; return 1; }
  # PostgreSQL ALTER SYSTEM requires a privileged local role; this socket and
  # pinned container cannot target a hosted instance. The entire stack is deleted.
  docker_local exec -i "$source" psql -X -w -h /var/run/postgresql -U supabase_admin -d postgres -v ON_ERROR_STOP=1 -qAt \
    -c "ALTER SYSTEM SET cron.launch_active_jobs = 'off';"
  [[ "$(docker_local exec -i "$source" psql -X -w -h /var/run/postgresql -U supabase_admin -d postgres -v ON_ERROR_STOP=1 -qAt -c 'SELECT pg_reload_conf();')" == t ]]
  for ((attempt=0; attempt<50; attempt++)); do
    if cron_jobs_disabled; then break; fi
    sleep 0.2
  done
  cron_jobs_disabled || { echo 'CB_A_CRON_WORKER_NOT_DISABLED' >&2; return 1; }
  sql -qAt <<'SQL'
BEGIN;
CREATE EXTENSION pg_cron WITH SCHEMA pg_catalog;
DO $verify$
BEGIN
 IF current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
    OR NOT EXISTS(SELECT 1 FROM pg_depend d JOIN pg_extension e ON e.oid=d.refobjid
         WHERE e.extname='pg_cron' AND d.refclassid='pg_extension'::regclass
           AND d.classid='pg_class'::regclass AND d.objid=to_regclass('cron.job') AND d.deptype='e')
    OR to_regprocedure('cron.schedule(text,text,text)') IS NULL
    OR to_regprocedure('cron.unschedule(bigint)') IS NULL
    OR EXISTS(SELECT 1 FROM cron.job)
 THEN RAISE EXCEPTION 'CB_A_CRON_EXTENSION_OR_CATALOG_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_REAL_LOCAL_CRON_EXTENSION_DISABLED_WORKER_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
  cron_jobs_disabled || return 1
  cron_candidate_ready=true
}
emit_dated_file() {
  local file="$1"
  printf '\\set VERBOSITY verbose\n'
  case "$(basename "$file")" in
    20260912130000_powerhub_platform_access_invitation_rpcs.sql)
      emit_dated_contract_replacement 'public.powerhub_accept_pending_platform_invitation(uuid,text)' \
        'TABLE(accepted boolean, invitation_id bigint)' 'TABLE(accepted boolean, platform_role text, invitation_id bigint)' \
        'p_auth_user_id,p_email,accepted,invitation_id' 'p_auth_user_id,p_email,accepted,platform_role,invitation_id' "$file";;
    20260912132000_powerhub_admin_set_platform_account_status_rpc.sql)
      emit_dated_contract_replacement 'public.powerhub_admin_set_platform_account_status(bigint,bigint,text)' \
        'void' 'TABLE(success boolean, account_status text)' \
        'p_actor_user_id,p_target_user_id,p_account_status' 'p_actor_user_id,p_user_id,p_account_status,success,account_status' "$file";;
    20260912134000_powerhub_admin_set_platform_access_role_rpc.sql)
      emit_dated_contract_replacement 'public.powerhub_admin_set_platform_access_role(bigint,bigint,text)' \
        'void' 'TABLE(success boolean, platform_role text)' \
        'p_actor_user_id,p_target_user_id,p_platform_role' 'p_actor_user_id,p_user_id,p_platform_role,success,platform_role' "$file";;
    20260916180420_harden_public_powerhub_function_exec.sql)
      # Current DR bodies provide a non-authoritative prerequisite candidate.
      # Do not attach current triggers to this older catalog or invent history.
      printf '%s\n' 'BEGIN;'
      cat supabase/tests/fixtures/pr359_cba_staging_dr_legacy_helper_catalog_20261208.sql
      printf '\n'
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure;
BEGIN
 FOREACH fn IN ARRAY ARRAY[
   'public.powerhub_apply_trial_duration()'::regprocedure,
   'public.powerhub_apply_trial_duration_8_days()'::regprocedure,
   'public.powerhub_ensure_owner_main_site()'::regprocedure,
   'public.powerhub_subscriber_reference_immutable()'::regprocedure
 ] LOOP
  IF NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE')
     OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
       WHERE p.oid=fn AND a.grantee=0 AND a.privilege_type='EXECUTE')
  THEN RAISE EXCEPTION 'CB_A_DATED_HELPER_ACL: %',fn; END IF;
 END LOOP;
 IF EXISTS(SELECT 1 FROM pg_trigger WHERE tgfoid IN ('public.powerhub_apply_trial_duration()'::regprocedure,
       'public.powerhub_ensure_owner_main_site()'::regprocedure) AND NOT tgisinternal)
 THEN RAISE EXCEPTION 'CB_A_UNEXPECTED_LEGACY_HELPER_TRIGGER_ACTIVATION'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid='public.powerhub_ensure_owner_main_site()'::regprocedure AND prosecdef
     AND pg_get_userbyid(proowner)='postgres' AND proconfig=ARRAY['search_path=public, pg_temp'])
    OR NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid='public.powerhub_apply_trial_duration()'::regprocedure AND NOT prosecdef
     AND pg_get_userbyid(proowner)='postgres' AND proconfig=ARRAY['search_path=public, pg_temp'])
 THEN RAISE EXCEPTION 'CB_A_DATED_HELPER_SECURITY_CONTEXT'; END IF;
 RAISE NOTICE 'PR359_CBA_DATED_DR_HELPER_ACL_CANDIDATE_PASS; historical provenance and trigger parity unresolved';
END $verify$;
COMMIT;
SQL
      ;;
    20260920114622_powerhub_staff_permissions_deny_all_fix.sql)
      emit_dated_contract_replacement 'public.powerhub_update_staff_profile_permissions(bigint,bigint,bigint,bigint,bigint,jsonb)' \
        'TABLE(profile_id bigint, target_user_id bigint)' 'TABLE(profile_id bigint, target_user_id bigint, replayed boolean)' \
        'p_tenant_id,p_site_id,p_actor_user_id,p_profile_id,p_custom_role_id,p_permissions,profile_id,target_user_id' \
        'p_tenant_id,p_site_id,p_actor_user_id,p_profile_id,p_custom_role_id,p_permissions,profile_id,target_user_id,replayed' "$file" invoker preserve;;
    20260920143000_payment_documentation_financial_uniqueness.sql)
      # The September table source is missing from the repository. Reuse the
      # exact October staging-ledger table slice as a candidate, not history.
      printf '%s\n' 'BEGIN;'
      cat supabase/tests/fixtures/pr359_cba_staging_payment_documentation_ledger_20261208.sql
      printf '\n'
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE rel regclass := 'public.payment_documentation_requests'::regclass;
 idx text;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_class WHERE oid=rel AND relrowsecurity
       AND pg_get_userbyid(relowner)='postgres')
    OR has_table_privilege('anon',rel,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
    OR has_table_privilege('authenticated',rel,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
    OR NOT has_table_privilege('service_role',rel,'SELECT')
    OR NOT has_table_privilege('service_role',rel,'INSERT')
    OR NOT has_table_privilege('service_role',rel,'UPDATE')
    OR EXISTS(SELECT 1 FROM pg_class c CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a
       WHERE c.oid=rel AND a.grantee=0)
 THEN RAISE EXCEPTION 'CB_A_PAYMENT_DOCUMENTATION_LEDGER_ACL'; END IF;
 FOREACH idx IN ARRAY ARRAY['payment_documentation_requests_pending_invoice_uidx',
                            'payment_documentation_requests_payment_uidx'] LOOP
  IF NOT EXISTS(SELECT 1 FROM pg_index WHERE indexrelid=to_regclass('public.'||idx)
      AND indrelid=rel AND indisunique AND indisvalid AND indpred IS NOT NULL)
  THEN RAISE EXCEPTION 'CB_A_PAYMENT_DOCUMENTATION_LEDGER_INDEX: %',idx; END IF;
 END LOOP;
 IF (SELECT count(*) FROM pg_constraint WHERE conrelid=rel AND contype='f' AND convalidated)<>8
 THEN RAISE EXCEPTION 'CB_A_PAYMENT_DOCUMENTATION_LEDGER_FK_MISMATCH'; END IF;
 IF EXISTS(SELECT 1 FROM public.payment_documentation_requests)
 THEN RAISE EXCEPTION 'CB_A_PAYMENT_DOCUMENTATION_LEDGER_UNEXPECTED_DATA'; END IF;
 RAISE NOTICE 'PR359_CBA_PAYMENT_DOCUMENTATION_LEDGER_TABLE_CANDIDATE_PASS; September provenance unresolved';
END $verify$;
COMMIT;
SQL
      ;;
    20260920190000_powerhub_subscriber_portal_identity_policy.sql)
      # 0028 defines both portal readers with six OUT fields. The pinned
      # September source changes both to seven in one file, so replace them
      # together or neither. The source does not restate their ACL.
      printf '%s\n' 'BEGIN;'
      # Recover the exact, schema-only September 20 production ledger prefix.
      # This source predates the dated reader migration. Do not apply its later
      # reader definitions or public grants, or fabricate migration history.
      # The logo column still comes from the later October staging ledger.
      cat <<'SQL'
DO $guard$
BEGIN
 IF to_regprocedure('public.powerhub_subscriber_portal_logo_access(bigint)') IS NOT NULL
    OR to_regprocedure('public.powerhub_admin_set_tenant_feature_entitlement(bigint,bigint,text,boolean)') IS NOT NULL
    OR to_regclass('public.tenant_feature_entitlements') IS NOT NULL
    OR to_regclass('public.feature_catalog') IS NOT NULL
    OR to_regclass('public.tenant_feature_controls') IS NOT NULL
    OR EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.site_portal_settings'::regclass AND attname='logo_key' AND NOT attisdropped)
    OR EXISTS(SELECT 1 FROM public.tenants)
    OR EXISTS(SELECT 1 FROM public.site_portal_settings)
 THEN RAISE EXCEPTION 'CB_A_PORTAL_RECOVERY_REQUIRES_EXACT_EMPTY_PREFIX'; END IF;
END $guard$;
-- Staging ledger 20261010112205; original September column provenance unresolved.
-- sha256 55290f41d081986128a9a357a06256e7309ca9bfd344d89b7b68b8d5dee95d20
alter table public.site_portal_settings
  add column if not exists logo_key text;
-- Exact contiguous prefix of production ledger 20260920154059
-- powerhub_subscriber_portal_logo_package_entitlements_v4
-- Full ledger sha256 0b0068846757e7758afe8d24b35bac3f938bcfef80e0b9cd21b2d142f43db961

create table if not exists public.tenant_feature_entitlements (
  id bigint generated by default as identity primary key,
  tenant_id bigint not null references public.tenants(id) on delete cascade,
  feature_key text not null check (feature_key in ('subscriber_portal_logo')),
  is_enabled boolean not null default false,
  activated_by_user_id bigint references public.users(id) on delete set null,
  activated_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (tenant_id, feature_key)
);
alter table public.tenant_feature_entitlements enable row level security;
revoke all on public.tenant_feature_entitlements from public, anon, authenticated;
grant all on public.tenant_feature_entitlements to service_role;

create or replace function public.powerhub_subscriber_portal_logo_access(p_tenant_id bigint)
returns table(allowed boolean, policy text, package_code text, entitlement_enabled boolean)
language plpgsql stable security definer set search_path=public,pg_temp
as $$
declare
 v_global_enabled boolean:=false; v_package_code text; v_package jsonb;
 v_policy text:='not_included'; v_entitlement boolean; v_allowed boolean:=false;
begin
 select coalesce(ps.is_enabled,false) into v_global_enabled from public.platform_settings ps where ps.setting_key='subscriber_portal_logo' limit 1;
 select ts.package_code into v_package_code from public.tenant_subscriptions ts
 where ts.tenant_id=p_tenant_id and ts.status in ('trial','active') and (ts.ends_at is null or ts.ends_at>now())
 order by ts.created_at desc limit 1;
 if v_package_code is not null then
   select package_row into v_package from jsonb_array_elements(coalesce(
     (select ps.value->'packages' from public.platform_settings ps where ps.setting_key='subscription_package_catalog' and ps.is_enabled=true limit 1),
     '[]'::jsonb)) as package_row
   where package_row->>'code'=v_package_code and coalesce((package_row->>'active')::boolean,true)=true limit 1;
   if v_package is not null then
     v_policy:=case
       when v_package ? 'logoPolicy' then coalesce(v_package->>'logoPolicy','not_included')
       when coalesce((v_package->'features'->'logo'->>'included')::boolean,false) then 'included'
       when coalesce((v_package->'features'->'logo'->>'enabled')::boolean,false) then 'addon'
       else 'not_included' end;
   end if;
 end if;
 select e.is_enabled into v_entitlement from public.tenant_feature_entitlements e
 where e.tenant_id=p_tenant_id and e.feature_key='subscriber_portal_logo' limit 1;
 v_allowed:=v_global_enabled and v_policy in ('included','addon') and
   case when v_policy='included' then coalesce(v_entitlement,true)
        when v_policy='addon' then coalesce(v_entitlement,false)
        else false end;
 return query select v_allowed,v_policy,v_package_code,coalesce(v_entitlement,false);
end;
$$;
revoke all on function public.powerhub_subscriber_portal_logo_access(bigint) from public,anon,authenticated;
grant execute on function public.powerhub_subscriber_portal_logo_access(bigint) to service_role;

create or replace function public.powerhub_admin_set_tenant_feature_entitlement(
 p_actor_user_id bigint,p_tenant_id bigint,p_feature_key text,p_is_enabled boolean)
returns table(success boolean,tenant_id bigint,feature_key text,is_enabled boolean,policy text)
language plpgsql security definer set search_path=public,pg_temp
as $$
declare v_actor public.users%rowtype; v_tenant_exists boolean; v_access record; v_now timestamptz:=now();
begin
 select * into v_actor from public.users where id=p_actor_user_id and role='admin'
 and platform_role in ('platform_owner','platform_admin') and account_status='active' for update;
 if not found then raise exception 'PLATFORM_ADMIN_FORBIDDEN' using errcode='P0001'; end if;
 if p_feature_key<>'subscriber_portal_logo' then raise exception 'INVALID_FEATURE_KEY' using errcode='P0001'; end if;
 select exists(select 1 from public.tenants where id=p_tenant_id) into v_tenant_exists;
 if not v_tenant_exists then raise exception 'TENANT_NOT_FOUND' using errcode='P0001'; end if;
 select * into v_access from public.powerhub_subscriber_portal_logo_access(p_tenant_id);
 if p_is_enabled and coalesce(v_access.policy,'not_included')='not_included' then
   raise exception 'FEATURE_NOT_INCLUDED_IN_PACKAGE' using errcode='P0001';
 end if;
 insert into public.tenant_feature_entitlements(tenant_id,feature_key,is_enabled,activated_by_user_id,activated_at,created_at,updated_at)
 values(p_tenant_id,p_feature_key,p_is_enabled,case when p_is_enabled then p_actor_user_id else v_actor.id end,
 case when p_is_enabled then v_now else null end,v_now,v_now)
 on conflict(tenant_id,feature_key) do update set is_enabled=excluded.is_enabled,
 activated_by_user_id=excluded.activated_by_user_id,activated_at=excluded.activated_at,updated_at=v_now;
 insert into public.platform_security_events(event_type,severity,status,title,metadata,created_by_user_id)
 values('security_change','info','success',
 case when p_is_enabled then 'تفعيل شعار بوابة الاستعلام لاشتراك صاحب مولد' else 'إخفاء شعار بوابة الاستعلام لاشتراك صاحب مولد' end,
 jsonb_build_object('tenantId',p_tenant_id,'featureKey',p_feature_key,'isEnabled',p_is_enabled,'packagePolicy',v_access.policy,'packageCode',v_access.package_code),p_actor_user_id);
 return query select true,p_tenant_id,p_feature_key,p_is_enabled,coalesce(v_access.policy,'not_included');
end;
$$;
revoke all on function public.powerhub_admin_set_tenant_feature_entitlement(bigint,bigint,text,boolean) from public,anon,authenticated;
grant execute on function public.powerhub_admin_set_tenant_feature_entitlement(bigint,bigint,text,boolean) to service_role;

DO $verify$
DECLARE rel regclass := 'public.tenant_feature_entitlements'::regclass;
DECLARE fn regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_class WHERE oid=rel AND relrowsecurity AND pg_get_userbyid(relowner)='postgres')
    OR has_table_privilege('anon',rel,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
    OR has_table_privilege('authenticated',rel,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
    OR NOT has_table_privilege('service_role',rel,'SELECT,INSERT,UPDATE,DELETE')
    OR EXISTS(SELECT 1 FROM pg_class c CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a WHERE c.oid=rel AND a.grantee=0)
    OR EXISTS(SELECT 1 FROM public.tenant_feature_entitlements)
    OR to_regclass('public.feature_catalog') IS NOT NULL
    OR to_regclass('public.tenant_feature_controls') IS NOT NULL
    OR NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid=rel AND contype='c' AND convalidated AND pg_get_constraintdef(oid) ILIKE '%subscriber_portal_logo%' AND pg_get_constraintdef(oid) NOT ILIKE '%payment_documentation%')
 THEN RAISE EXCEPTION 'CB_A_PORTAL_PREREQUISITE_RELATION_ACL_OR_CHRONOLOGY'; END IF;
 FOREACH fn IN ARRAY ARRAY['public.powerhub_subscriber_portal_logo_access(bigint)'::regprocedure,
    'public.powerhub_admin_set_tenant_feature_entitlement(bigint,bigint,text,boolean)'::regprocedure] LOOP
  IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND prosecdef AND pg_get_userbyid(proowner)='postgres' AND proconfig=ARRAY['search_path=public, pg_temp'])
     OR NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
  THEN RAISE EXCEPTION 'CB_A_PORTAL_PREREQUISITE_FUNCTION_ACL: %',fn; END IF;
 END LOOP;
 IF pg_get_function_result('public.powerhub_admin_set_tenant_feature_entitlement(bigint,bigint,text,boolean)'::regprocedure)
    IS DISTINCT FROM 'TABLE(success boolean, tenant_id bigint, feature_key text, is_enabled boolean, policy text)'
 THEN RAISE EXCEPTION 'CB_A_PORTAL_ADMIN_RESULT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_PORTAL_SEPTEMBER_LEDGER_PREFIX_PASS; remaining historical provenance and policy parity unresolved';
END $verify$;
CREATE TEMP TABLE cba_portal_before ON COMMIT DROP AS
SELECT p.oid::regprocedure::text AS signature,p.proowner,p.prosecdef,p.provolatile,p.proconfig,p.proacl,
 pg_get_function_result(p.oid) AS result_type,array_to_string(p.proargnames,',') AS argnames
FROM pg_proc p WHERE p.oid IN (
 to_regprocedure('public.powerhub_subscriber_portal_list()'),
 to_regprocedure('public.powerhub_subscriber_portal_theme(text)'));
DO $verify$
DECLARE old record;
BEGIN
 IF (SELECT count(*) FROM cba_portal_before)<>2 THEN
  RAISE EXCEPTION 'CB_A_PORTAL_SOURCE_FUNCTIONS_MISSING';
 END IF;
 FOR old IN SELECT * FROM cba_portal_before LOOP
  IF old.result_type<>'TABLE(portal_code text, display_name text, primary_color text, accent_color text, site_name text, city text)'
     OR old.argnames IS DISTINCT FROM ((CASE WHEN old.signature LIKE '%theme(text)' THEN 'p_portal_code,' ELSE '' END)||'portal_code,display_name,primary_color,accent_color,site_name,city')
     OR old.proowner<>(SELECT oid FROM pg_roles WHERE rolname='postgres') OR NOT old.prosecdef
     OR old.provolatile<>'s' OR old.proconfig IS DISTINCT FROM ARRAY['search_path=""']
     OR NOT has_function_privilege('service_role',old.signature,'EXECUTE')
     OR has_function_privilege('anon',old.signature,'EXECUTE')
     OR has_function_privilege('authenticated',old.signature,'EXECUTE')
     OR (SELECT count(*) FROM aclexplode(old.proacl))<>2
     OR NOT EXISTS(SELECT 1 FROM aclexplode(old.proacl) a WHERE a.grantee=old.proowner AND a.grantor=old.proowner AND a.privilege_type='EXECUTE' AND NOT a.is_grantable)
     OR NOT EXISTS(SELECT 1 FROM aclexplode(old.proacl) a JOIN pg_roles r ON r.oid=a.grantee WHERE r.rolname='service_role' AND a.grantor=old.proowner AND a.privilege_type='EXECUTE' AND NOT a.is_grantable)
  THEN RAISE EXCEPTION 'CB_A_PORTAL_SOURCE_CONTRACT_OR_ACL_MISMATCH: %',old.signature; END IF;
 END LOOP;
 -- Check all known prerequisite objects together, before any DROP. Do not
 -- synthesize a policy helper or grant access based on a later live definition.
 RAISE NOTICE 'CB_A_PORTAL_PREREQUISITE_CENSUS logo_access=% logo_key=% entitlement_table=% platform_settings=% feature_catalog=% tenant_controls=%',
   to_regprocedure('public.powerhub_subscriber_portal_logo_access(bigint)') IS NOT NULL,
   EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.site_portal_settings'::regclass AND attname='logo_key' AND NOT attisdropped),
   to_regclass('public.tenant_feature_entitlements') IS NOT NULL,
   to_regclass('public.platform_settings') IS NOT NULL,
   to_regclass('public.feature_catalog') IS NOT NULL,
   to_regclass('public.tenant_feature_controls') IS NOT NULL;
 IF to_regprocedure('public.powerhub_subscriber_portal_logo_access(bigint)') IS NULL
    OR NOT EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.site_portal_settings'::regclass AND attname='logo_key' AND NOT attisdropped)
 THEN
  RAISE EXCEPTION 'CB_A_PORTAL_PREREQUISITES: logo_access_present=% logo_key_present=%',
   to_regprocedure('public.powerhub_subscriber_portal_logo_access(bigint)') IS NOT NULL,
   EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.site_portal_settings'::regclass AND attname='logo_key' AND NOT attisdropped);
 END IF;
END $verify$;
SELECT format('DROP FUNCTION %s RESTRICT',signature) FROM cba_portal_before ORDER BY signature
\gexec
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE old record; actual record; fn regprocedure;
BEGIN
 FOR old IN SELECT * FROM cba_portal_before LOOP
  fn:=to_regprocedure(old.signature);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_PORTAL_REPLACEMENT_MISSING: %',old.signature; END IF;
  EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated',old.signature);
  EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role',old.signature);
  SELECT p.proowner,p.prosecdef,p.provolatile,p.proconfig,pg_get_function_result(p.oid) AS result_type,
    array_to_string(p.proargnames,',') AS argnames INTO STRICT actual FROM pg_proc p WHERE p.oid=fn;
  IF actual.proowner IS DISTINCT FROM old.proowner OR actual.prosecdef IS DISTINCT FROM old.prosecdef
     OR actual.provolatile IS DISTINCT FROM old.provolatile OR actual.proconfig IS DISTINCT FROM old.proconfig
     OR actual.result_type<>'TABLE(portal_code text, display_name text, primary_color text, accent_color text, site_name text, city text, logo_key text)'
     OR actual.argnames<>old.argnames||',logo_key'
     OR NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(
       (SELECT grantor,grantee,privilege_type,is_grantable FROM aclexplode(old.proacl)
        EXCEPT SELECT grantor,grantee,privilege_type,is_grantable FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) WHERE p.oid=fn)
       UNION ALL
       (SELECT grantor,grantee,privilege_type,is_grantable FROM pg_proc p CROSS JOIN LATERAL aclexplode(p.proacl) WHERE p.oid=fn
        EXCEPT SELECT grantor,grantee,privilege_type,is_grantable FROM aclexplode(old.proacl)))
  THEN RAISE EXCEPTION 'CB_A_PORTAL_REPLACEMENT_CONTRACT_OR_ACL_MISMATCH: %',fn; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_PORTAL_DUAL_RESTRICT_REPLACEMENT_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20260919213000_powerhub_package_quotas.sql)
      # Exact schema/backfill slice from the earlier Production ledger
      # 20260919173457 powerhub_package_identity_and_branch_policy
      # full ledger sha256 89c800eeedfe6cbd337f25b74e81e16b0b55071f044b5196b1030d5ef086c3c4.
      # Recover the missing prerequisite, not its historical ledger entry,
      # commercial seed updates or unrelated branch RPC.
      [[ "$(git hash-object "$file")" == 0d7067a62609b1ac48662b24bf57546047a7c57f ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
DO $guard$
BEGIN
 IF EXISTS(SELECT 1 FROM public.tenant_subscriptions)
    OR EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.tenant_subscriptions'::regclass AND attname='package_code' AND NOT attisdropped)
    OR NOT EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.tenant_subscriptions'::regclass AND attname='plan' AND NOT attisdropped)
 THEN RAISE EXCEPTION 'CB_A_PACKAGE_CODE_UNEXPECTED_PREFIX'; END IF;
END $guard$;
alter table public.tenant_subscriptions
  add column if not exists package_code text;

update public.tenant_subscriptions
set package_code = case plan
  when 'starter' then 'basic'
  when 'professional' then 'advanced'
  when 'enterprise' then 'business'
  else package_code
end
where package_code is null or btrim(package_code) = '';

alter table public.tenant_subscriptions
  drop constraint if exists tenant_subscriptions_package_code_check;

alter table public.tenant_subscriptions
  add constraint tenant_subscriptions_package_code_check
  check (package_code is null or package_code in ('basic','advanced','professional','business','vip'));

create index if not exists idx_tenant_subscriptions_package_code
  on public.tenant_subscriptions(package_code);

comment on column public.tenant_subscriptions.package_code is
  'Authoritative PowerHub commercial package identity; plan is retained as legacy compatibility.';
DO $verify$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.tenant_subscriptions'::regclass AND attname='package_code' AND atttypid='text'::regtype AND NOT attnotnull AND NOT attisdropped)
    OR NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid='public.tenant_subscriptions'::regclass AND conname='tenant_subscriptions_package_code_check' AND contype='c' AND convalidated)
    OR NOT EXISTS(SELECT 1 FROM pg_index WHERE indexrelid=to_regclass('public.idx_tenant_subscriptions_package_code') AND indrelid='public.tenant_subscriptions'::regclass AND indisvalid)
 THEN RAISE EXCEPTION 'CB_A_PACKAGE_CODE_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_PACKAGE_CODE_SEPTEMBER_LEDGER_SCHEMA_CANDIDATE_PASS';
END $verify$;
SQL
      cat "$file"
      printf '\nCOMMIT;\n'
      ;;
    20260922150000_powerhub_five_package_subscription_authority.sql)
      # Two standalone dollar delimiters are malformed in this pinned source.
      # Fix only those exact delimiters; the original explicit function drops
      # remain RESTRICT and are not duplicated based on lookahead results.
      [[ "$(git hash-object "$file")" == daaf87d0f60e725b944e86aabde13b80964b45d5 ]] || return 2
      printf '%s\n' 'BEGIN;'
      python3 - "$file" <<'PY'
import pathlib, sys
source=pathlib.Path(sys.argv[1]).read_text()
assert source.count("\ndo $\n")==2 and source.count("\n$;\n")==2
import re
name="public.powerhub_create_generator_owner_subscription"
create=re.findall(r"(?ms)^create or replace function "+re.escape(name)+r"\(\n(.*?)^\)\nreturns table",source)
assert len(create)==1
args=re.findall(r"(?m)^\s*p_[a-z_0-9]+\s+(bigint|uuid|text|timestamptz|integer)\b",create[0])
assert args==["bigint","uuid"]+["text"]*15+["timestamptz","integer"]
signature=", ".join(args)
for prefix in ("drop function if exists ","revoke all on function ","grant execute on function "):
    assert source.count(prefix+name+"("+signature+")")==1
old="comment on function "+name+"("+", ".join(["bigint","uuid"]+["text"]*14+["timestamptz","integer"])+")"
assert source.count(old)==1
source=source.replace(old,"comment on function "+name+"("+signature+")")
print(source.replace("\ndo $\n","\ndo $$\n").replace("\n$;\n","\n$$;\n"))
PY
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure := 'public.powerhub_create_generator_owner_subscription(bigint,uuid,text,text,text,text,text,text,text,text,text,text,text,text,text,text,text,timestamptz,integer)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND prosecdef AND pg_get_userbyid(proowner)='postgres' AND proargnames[15]='p_package_code')
    OR NOT has_function_privilege('service_role',fn,'EXECUTE')
    OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
    OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
    OR obj_description(fn,'pg_proc') IS NULL
 THEN RAISE EXCEPTION 'CB_A_FIVE_PACKAGE_OWNER_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_FIVE_PACKAGE_OWNER_COMMENT_IDENTITY_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20260922161000_powerhub_staff_package_quotas_and_admin_overrides.sql)
      # Candidate reconstruction of two corrupted regex lines with the
      # same spliced terminal write/audit/return block. Verify exact duplicates.
      [[ "$(git hash-object "$file")" == 817ba35c7ea1265c422e5b0d02db5e38bd76f740 ]] || return 2
      printf '%s\n' 'BEGIN;'
      python3 - "$file" <<'PY'
import pathlib,sys
source=pathlib.Path(sys.argv[1]).read_text()
lines=source.splitlines()
assert len(lines)==69
assert lines[39].startswith("    if v_limit_text~") and lines[46].startswith("    v_override_limit_text:=v_override->>'fieldUserLimit'; if v_override_limit_text~")
assert lines[40:45]==lines[47:52]==lines[60:65]
assert lines[45]==" and v_limit_text::integer between 0 and 999 then v_limit:=v_limit_text::integer; end if;"
assert lines[52]==" and v_override_limit_text::integer between 0 and 999 then v_limit:=v_override_limit_text::integer; end if;"
lines=lines[:39]+["    if v_limit_text~'^[0-9]+$'"+lines[45],
    "    v_override_limit_text:=v_override->>'fieldUserLimit'; if v_override_limit_text~'^[0-9]+$'"+lines[52]]+lines[53:]
result="\n".join(lines)+"\n"
assert result.count("end; $$;")==1
assert result.count("insert into public.tenant_members(")==1
assert result.count("FIELD_USER_LIMIT_REACHED")==1
print(result,end="")
PY
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure := 'public.powerhub_assign_existing_staff(bigint,bigint,bigint,bigint,text,boolean)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND NOT prosecdef AND pg_get_userbyid(proowner)='postgres')
    OR NOT has_function_privilege('service_role',fn,'EXECUTE')
    OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
    OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
    OR strpos(pg_get_functiondef(fn),'FIELD_USER_LIMIT_REACHED')=0
    OR strpos(pg_get_functiondef(fn),'SUBACCOUNT_LIMIT_REACHED')=0
 THEN RAISE EXCEPTION 'CB_A_STAFF_RECONSTRUCTION_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_STAFF_CORRUPTED_SOURCE_RECONSTRUCTION_CANDIDATE_PASS; behavioral equivalence unresolved';
END $verify$;
COMMIT;
SQL
      ;;
    20260922154000_powerhub_upgrade_request_list_five_packages.sql)
      # This SQL reader requires renamed columns and an explicit OUT-shape
      # replacement. The source rename is present in 1600, which is later.
      # Move just that pinned DDL slice forward in the empty candidate; leave
      # all 1600 commercial settings and RPC definitions at their original slot.
      [[ "$(git hash-object "$file")" == 0cd1b8c04d7c2d49c30b9b02ba89f713453c08a3 ]] || return 2
      local later=supabase/migrations/20260922160000_powerhub_finalize_five_package_catalog_and_upgrade_requests.sql
      [[ "$(git hash-object "$later")" == 91cd4fedab31c5032ae48079b6e04e4394155205 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
CREATE TEMP TABLE cba_upgrade_reader_before ON COMMIT DROP AS
SELECT p.proowner,p.prosecdef,p.provolatile,p.proconfig,p.proacl,pg_get_function_result(p.oid) AS result_type
FROM pg_proc p WHERE p.oid=to_regprocedure('public.powerhub_admin_subscription_upgrade_requests()');
DO $guard$
DECLARE old record;
BEGIN
 SELECT * INTO STRICT old FROM cba_upgrade_reader_before;
 IF old.result_type IS DISTINCT FROM 'TABLE(id bigint, tenant_id bigint, current_plan text, requested_plan text, status text, note text, created_at timestamp with time zone, reviewed_at timestamp with time zone, tenant_name text, owner_name text, owner_email text)'
    OR old.proowner<>(SELECT oid FROM pg_roles WHERE rolname='postgres')
    OR NOT old.prosecdef OR old.provolatile<>'s'
    OR NOT has_function_privilege('service_role','public.powerhub_admin_subscription_upgrade_requests()','EXECUTE')
    OR has_function_privilege('anon','public.powerhub_admin_subscription_upgrade_requests()','EXECUTE')
    OR has_function_privilege('authenticated','public.powerhub_admin_subscription_upgrade_requests()','EXECUTE')
    OR EXISTS(SELECT 1 FROM aclexplode(old.proacl) a WHERE a.grantee=0)
    OR EXISTS(SELECT 1 FROM public.subscription_upgrade_requests)
    OR (SELECT count(*) FROM pg_attribute WHERE attrelid='public.subscription_upgrade_requests'::regclass AND attname IN ('current_plan','requested_plan') AND NOT attisdropped)<>2
    OR EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.subscription_upgrade_requests'::regclass AND attname IN ('current_package_code','requested_package_code') AND NOT attisdropped)
 THEN RAISE EXCEPTION 'CB_A_UPGRADE_READER_SOURCE_OR_SCHEMA_MISMATCH'; END IF;
END $guard$;
DROP FUNCTION public.powerhub_admin_subscription_upgrade_requests() RESTRICT;
SQL
      python3 - "$later" <<'PY'
import pathlib,sys
source=pathlib.Path(sys.argv[1]).read_text()
start="-- 2) Upgrade-request storage: rename legacy plan columns to package-code columns."
end="-- 3) Canonical owner request RPC."
assert source.count(start)==1 and source.count(end)==1
i,j=source.index(start),source.index(end)
assert i<j
print(source[i:j])
PY
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE old record; actual record;
DECLARE fn regprocedure := 'public.powerhub_admin_subscription_upgrade_requests()'::regprocedure;
BEGIN
 SELECT * INTO STRICT old FROM cba_upgrade_reader_before;
 SELECT p.proowner,p.prosecdef,p.provolatile,p.proconfig,p.proacl,pg_get_function_result(p.oid) AS result_type INTO STRICT actual FROM pg_proc p WHERE p.oid=fn;
 IF actual.result_type IS DISTINCT FROM replace(replace(old.result_type,'current_plan text','current_package_code text'),'requested_plan text','requested_package_code text')
    OR actual.proowner IS DISTINCT FROM old.proowner OR actual.prosecdef IS DISTINCT FROM old.prosecdef
    OR actual.provolatile IS DISTINCT FROM old.provolatile OR actual.proconfig IS DISTINCT FROM old.proconfig
    OR NOT has_function_privilege('service_role',fn,'EXECUTE')
    OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
    OR EXISTS((SELECT * FROM aclexplode(old.proacl) EXCEPT SELECT * FROM aclexplode(actual.proacl))
       UNION ALL (SELECT * FROM aclexplode(actual.proacl) EXCEPT SELECT * FROM aclexplode(old.proacl)))
    OR (SELECT count(*) FROM pg_constraint WHERE conrelid='public.subscription_upgrade_requests'::regclass AND conname IN ('subscription_upgrade_requests_current_package_code_check','subscription_upgrade_requests_requested_package_code_check') AND contype='c' AND convalidated)<>2
 THEN RAISE EXCEPTION 'CB_A_UPGRADE_READER_REPLACEMENT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_UPGRADE_READER_RENAME_AND_ACL_CANDIDATE_PASS; lexical chronology adjusted';
END $verify$;
COMMIT;
SQL
      ;;
    20260922160000_powerhub_finalize_five_package_catalog_and_upgrade_requests.sql)
      # The exact storage slice was already executed atomically at 1540.
      # Guard its complete presence before emitting all remaining source bytes.
      [[ "$(git hash-object "$file")" == 91cd4fedab31c5032ae48079b6e04e4394155205 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
DO $guard$
BEGIN
 IF (SELECT count(*) FROM pg_attribute WHERE attrelid='public.subscription_upgrade_requests'::regclass AND attname IN ('current_package_code','requested_package_code') AND NOT attisdropped)<>2
    OR EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.subscription_upgrade_requests'::regclass AND attname IN ('current_plan','requested_plan') AND NOT attisdropped)
    OR (SELECT count(*) FROM pg_constraint WHERE conrelid='public.subscription_upgrade_requests'::regclass AND conname IN ('subscription_upgrade_requests_current_package_code_check','subscription_upgrade_requests_requested_package_code_check') AND contype='c' AND convalidated)<>2
 THEN RAISE EXCEPTION 'CB_A_UPGRADE_RENAME_NOT_PREVIOUSLY_APPLIED'; END IF;
END $guard$;
SQL
      python3 - "$file" <<'PY'
import pathlib,sys
source=pathlib.Path(sys.argv[1]).read_text()
start="-- 2) Upgrade-request storage: rename legacy plan columns to package-code columns."
end="-- 3) Canonical owner request RPC."
assert source.count(start)==1 and source.count(end)==1
i,j=source.index(start),source.index(end)
assert i<j
print(source[:i]+source[j:])
PY
      printf '\nCOMMIT;\n'
      ;;
    20260922170000_powerhub_effective_quota_authority_and_addon_security.sql|20260925200000_powerhub_addon_lifecycle_production_reconciliation.sql)
      # Only the site writer's two malformed dollar delimiters are corrected.
      # No change to its body, quota calculation, or existing permissions.
      case "$(basename "$file")" in
        20260922170000_powerhub_effective_quota_authority_and_addon_security.sql)
          [[ "$(git hash-object "$file")" == db6777b00ba6f9d17ec201f3d4a93c353167422d ]] || return 2;;
        20260925200000_powerhub_addon_lifecycle_production_reconciliation.sql)
          [[ "$(git hash-object "$file")" == 1e3dfee8a432d22a4ea77af0deeec1ac05c3f66b ]] || return 2;;
        *) return 2;;
      esac
      printf '%s\n' 'BEGIN;'
      python3 - "$file" <<'PY' || return 2
import pathlib,sys
source=pathlib.Path(sys.argv[1]).read_text()
opening="set search_path=public,pg_temp as $\n"
closing="\nend; $;\n"
assert source.count(opening)==source.count(closing)==1
assert source.index("create or replace function public.powerhub_create_site(")<source.index(opening)<source.index(closing)<source.index("create or replace function public.powerhub_enforce_field_user_quota()")
print(source.replace(opening,"set search_path=public,pg_temp as $$\n").replace(closing,"\nend; $$;\n"))
PY
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure := 'public.powerhub_create_site(bigint,bigint,text,text,text,text)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND NOT prosecdef AND pg_get_userbyid(proowner)='postgres')
    OR NOT has_function_privilege('service_role',fn,'EXECUTE')
    OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
    OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
    OR strpos(pg_get_functiondef(fn),'powerhub_effective_tenant_quota')=0
 THEN RAISE EXCEPTION 'CB_A_EFFECTIVE_QUOTA_SITE_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_EFFECTIVE_QUOTA_SITE_DELIMITERS_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20260922190000_powerhub_platform_support_role_v1.sql)
      # The 172100 predecessor uses p_user_id; this source renames it.
      [[ "$(git hash-object "$file")" == 93b519486f364518c513a514d584d082b32e7ce3 ]] || return 2
      emit_dated_contract_replacement 'public.powerhub_admin_set_platform_access_role(bigint,bigint,text)' \
        'TABLE(success boolean, platform_role text)' 'TABLE(success boolean, platform_role text)' \
        'p_actor_user_id,p_user_id,p_platform_role,success,platform_role' \
        'p_actor_user_id,p_target_user_id,p_platform_role,success,platform_role' "$file";;
    20260924170000_powerhub_platform_support_production_reconciliation.sql)
      # 221945 (manifest entry 121) supersedes 221905: p_user_id and empty path.
      # Retain that hardened path in the candidate while restoring the new OUT shape.
      [[ "$(git hash-object "$file")" == 2db235d33f6f0edee5bfe9f8512d9caacdfa464f ]] || return 2
      emit_dated_contract_replacement 'public.powerhub_admin_set_platform_access_role(bigint,bigint,text)' \
        'TABLE(success boolean, platform_role text)' 'TABLE(success boolean, platform_role text, replayed boolean)' \
        'p_actor_user_id,p_user_id,p_platform_role,success,platform_role' \
        'p_actor_user_id,p_user_id,p_platform_role,success,platform_role,replayed' "$file" definer source platform_role_audit_path;;
    20260924190000_powerhub_device_lock_recovery.sql)
      # Restore only the schema from the missing 20260920152943 Production
      # ledger source before the release RPC. Keep the full source for hash
      # verification, but never replay its superseded function bodies or data.
      [[ "$(git hash-object "$file")" == d4ed5e230b4b69fbcb84ba568ab5643e233076b9 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat > "$work/device-ledger-source.sql" <<'DEVICE_LEDGER_SQL'

create table if not exists public.powerhub_user_device_locks (
  user_id uuid primary key references auth.users(id) on delete cascade,
  device_id uuid not null,
  locked_until timestamptz not null,
  last_seen_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.powerhub_user_device_locks enable row level security;

revoke all on table public.powerhub_user_device_locks from public, anon, authenticated;
grant select, insert, update, delete on table public.powerhub_user_device_locks to service_role;

create index if not exists powerhub_user_device_locks_locked_until_idx
  on public.powerhub_user_device_locks (locked_until);

create or replace function public.powerhub_claim_user_device(
  p_user_id uuid,
  p_device_id uuid,
  p_lease_until timestamptz
)
returns table(
  allowed boolean,
  locked_until timestamptz,
  active_device_id uuid
)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_existing public.powerhub_user_device_locks%rowtype;
begin
  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text, 0));

  select *
    into v_existing
  from public.powerhub_user_device_locks
  where user_id = p_user_id
  for update;

  if not found
     or v_existing.locked_until <= now()
     or v_existing.device_id = p_device_id then
    insert into public.powerhub_user_device_locks (
      user_id,
      device_id,
      locked_until,
      last_seen_at,
      updated_at
    )
    values (
      p_user_id,
      p_device_id,
      p_lease_until,
      now(),
      now()
    )
    on conflict (user_id) do update
      set device_id = excluded.device_id,
          locked_until = excluded.locked_until,
          last_seen_at = now(),
          updated_at = now();

    return query
      select true, p_lease_until, p_device_id;
    return;
  end if;

  return query
    select false, v_existing.locked_until, v_existing.device_id;
end;
$$;

revoke all on function public.powerhub_claim_user_device(uuid, uuid, timestamptz) from public, anon, authenticated;
grant execute on function public.powerhub_claim_user_device(uuid, uuid, timestamptz) to service_role;

create or replace function public.powerhub_release_user_device(
  p_user_id uuid,
  p_device_id uuid
)
returns boolean
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from public.powerhub_user_device_locks
  where user_id = p_user_id
    and device_id = p_device_id;

  return found;
end;
$$;

revoke all on function public.powerhub_release_user_device(uuid, uuid) from public, anon, authenticated;
grant execute on function public.powerhub_release_user_device(uuid, uuid) to service_role;
DEVICE_LEDGER_SQL
      python3 - "$work/device-ledger-source.sql" <<'PY' || return 2
import hashlib, pathlib, sys
source=pathlib.Path(sys.argv[1]).read_bytes()
assert hashlib.sha256(source).hexdigest()=="b0a25ee3af5a1277c4e889d684a37a79b8c8994274084c54db34de75e7b4e616", "CB_A_DEVICE_LEDGER_SOURCE_HASH_MISMATCH"
marker=b"create or replace function public.powerhub_claim_user_device("
assert source.count(marker)==1
prefix=source.split(marker)[0]
assert b"enable row level security" in prefix
assert b"grant select, insert, update, delete" in prefix
sys.stdout.buffer.write(prefix)
PY
      cat <<'SQL'
DO $verify$
DECLARE t regclass := 'public.powerhub_user_device_locks'::regclass;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_class WHERE oid=t AND relrowsecurity AND pg_get_userbyid(relowner)='postgres')
    OR EXISTS(SELECT 1 FROM pg_class c CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a WHERE c.oid=t AND a.grantee=0)
    OR has_table_privilege('anon',t,'SELECT,INSERT,UPDATE,DELETE')
    OR has_table_privilege('authenticated',t,'SELECT,INSERT,UPDATE,DELETE')
    OR NOT (has_table_privilege('service_role',t,'SELECT') AND has_table_privilege('service_role',t,'INSERT')
        AND has_table_privilege('service_role',t,'UPDATE') AND has_table_privilege('service_role',t,'DELETE'))
    OR NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid=t AND contype='p' AND convalidated)
    OR NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid=t AND confrelid='auth.users'::regclass AND contype='f' AND confdeltype='c' AND convalidated)
    OR NOT EXISTS(SELECT 1 FROM pg_index WHERE indrelid=t AND indexrelid=to_regclass('public.powerhub_user_device_locks_locked_until_idx') AND indisvalid)
 THEN RAISE EXCEPTION 'CB_A_DEVICE_LEDGER_SCHEMA_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_DEVICE_LEDGER_SCHEMA_CANDIDATE_PASS';
END $verify$;
SQL
      cat "$file"
      printf '\nCOMMIT;\n'
      ;;
    20260924210000_powerhub_device_lock_stale_recovery.sql)
      # The stale-recovery source omits the original per-user advisory lock.
      # Retain that exact original lock before the first SELECT in this
      # candidate, protecting concurrent claims on an initially empty table.
      [[ "$(git hash-object "$file")" == eb54ea0a07f1750689b874d2af68d8e6f93c715f ]] || return 2
      printf '%s\n' 'BEGIN;'
      python3 - "$file" <<'PY' || return 2
import pathlib, sys
source=pathlib.Path(sys.argv[1]).read_text()
old="begin\n  select *"
new="begin\n  perform pg_advisory_xact_lock(hashtextextended(p_user_id::text, 0));\n\n  select *"
assert source.count(old)==1 and "pg_advisory_xact_lock" not in source
print(source.replace(old,new))
PY
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure := 'public.powerhub_claim_user_device(uuid,uuid,timestamptz)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND prosecdef AND pg_get_userbyid(proowner)='postgres')
    OR NOT has_function_privilege('service_role',fn,'EXECUTE')
    OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
    OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
    OR strpos(pg_get_functiondef(fn),'pg_advisory_xact_lock(hashtextextended(p_user_id::text, 0))')=0
 THEN RAISE EXCEPTION 'CB_A_DEVICE_CLAIM_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_DEVICE_STALE_RECOVERY_LOCK_RETAINED_CANDIDATE_ONLY';
END $verify$;
COMMIT;
SQL
      ;;
    20261001170000_powerhub_dynamic_package_catalog_runtime.sql)
      # The pinned source has a complete 212-line prefix followed by an
      # orphaned tail of a weaker duplicate trigger and a byte-identical
      # upgrade RPC and ACL block. Retain the complete stricter prefix only.
      [[ "$(git hash-object "$file")" == 139701d5a9bc423adab5629291f37a4ee4214caa ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
DO $before$
DECLARE fn regprocedure := 'public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND NOT prosecdef AND pg_get_userbyid(proowner)='postgres'
       AND pg_get_function_result(oid)='TABLE(request_id bigint, requested_package_code text, already_requested boolean)'
       AND array_to_string(proargnames,',')='p_tenant_id,p_site_id,p_user_id,p_requested_package_code,request_id,requested_package_code,already_requested'
       AND proconfig=ARRAY['search_path=public, pg_temp']::text[])
    OR NOT has_function_privilege('service_role',fn,'EXECUTE')
    OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
    OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
 THEN RAISE EXCEPTION 'CB_A_DYNAMIC_CATALOG_UPGRADE_PREDECESSOR_MISMATCH'; END IF;
END $before$;
DROP FUNCTION public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text) RESTRICT;
SQL
      python3 - "$file" <<'PY' || return 2
import pathlib,sys
lines=pathlib.Path(sys.argv[1]).read_text().splitlines(keepends=True)
assert len(lines)==329
assert lines[130:203]==lines[247:320]
assert lines[204:212]==lines[321:329]
assert lines[212].startswith(") then raise exception 'INVALID_PACKAGE_CODE'")
assert "if code is null or code='' then continue;" in "".join(lines[212:247])
prefix="".join(lines[:212])
assert prefix.count("create or replace function public.powerhub_request_subscription_upgrade(")==1
assert prefix.count("create or replace function public.powerhub_sync_catalog_feature_policies()")==1
assert "code !~ '^[a-z0-9][a-z0-9_-]*$'" in prefix
# The complete prefix itself contains one malformed JSON key quotation.
bad="p->'features'->sms'"
good="p->'features'->'sms'"
assert prefix.count(bad)==1
prefix=prefix.replace(bad,good)
# Qualify the derived column, not the PL/pgSQL local variable. The
# wallet cutover at dated migration 284 exercises this trigger.
ambiguous="where code is null or code='' or code !~ '^[a-z0-9][a-z0-9_-]* service-only invoker boundary instead of promoting
# this writer to SECURITY DEFINER. Other historical functions stay unchanged.
marker="create or replace function public.powerhub_request_subscription_upgrade("
before,writer=prefix.split(marker)
assert writer.count("security definer")==1
writer=writer.replace("security definer","security invoker",1)
sys.stdout.write(before+marker+writer)
PY
      cat <<'SQL'
-- The source omits ACL for its new trigger function; close default PUBLIC.
REVOKE ALL ON FUNCTION public.powerhub_validate_tenant_package() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_validate_tenant_package() TO service_role;
DO $verify$
DECLARE fn regprocedure;
BEGIN
 FOREACH fn IN ARRAY ARRAY[
  'public.powerhub_catalog_package(text)'::regprocedure,
  'public.powerhub_validate_package_code(text)'::regprocedure,
  'public.powerhub_validate_tenant_package()'::regprocedure,
  'public.powerhub_sync_catalog_feature_policies()'::regprocedure,
  'public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text)'::regprocedure
 ] LOOP
  IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND prosecdef=(fn<>'public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text)'::regprocedure) AND pg_get_userbyid(proowner)='postgres')
     OR NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
  THEN RAISE EXCEPTION 'CB_A_DYNAMIC_CATALOG_ACL_MISMATCH: %',fn; END IF;
 END LOOP;
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid='public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text)'::regprocedure
       AND pg_get_function_result(oid)='TABLE(request_id bigint, requested_plan text, already_requested boolean)'
       AND array_to_string(proargnames,',')='p_tenant_id,p_site_id,p_user_id,p_requested_plan,request_id,requested_plan,already_requested')
 THEN RAISE EXCEPTION 'CB_A_DYNAMIC_CATALOG_UPGRADE_TARGET_MISMATCH'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.platform_settings'::regclass AND tgname='trg_powerhub_sync_catalog_feature_policies' AND tgfoid='public.powerhub_sync_catalog_feature_policies()'::regprocedure AND tgenabled='O')
 THEN RAISE EXCEPTION 'CB_A_DYNAMIC_CATALOG_TRIGGER_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_DYNAMIC_CATALOG_DUPLICATE_TAIL_CANDIDATE_PASS; historical equivalence unapproved';
END $verify$;
COMMIT;
SQL
      ;;
    20260928200000_revoke_public_helper_execute.sql)
      # Restore only the missing pure scheduling helper from the earlier
      # 20260923125220 Production migration ledger, not its superseded
      # invoice queue trigger or its notification data updates.
      [[ "$(git hash-object "$file")" == a6ded2b13688c795a9923717f0fcdfd969f279c9 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
DO $verify$
BEGIN
 IF to_regprocedure('public.powerhub_next_invoice_sms_run(timestamptz,text,text,timestamptz)') IS NOT NULL
    OR to_regprocedure('public.powerhub_sync_sms_lease()') IS NULL
    OR to_regprocedure('public.powerhub_touch_platform_announcement()') IS NULL
 THEN RAISE EXCEPTION 'CB_A_SMS_HELPER_SOURCE_STATE_MISMATCH'; END IF;
END $verify$;
SQL
      cat > "$work/invoice-sms-ledger-source.hex" <<'LEDGER_HEX'
0a616c746572207461626c65207075626c69632e74656e616e745f6d6573736167696e675f636f6e66696775726174696f6e730a202061646420636f
6c756d6e206966206e6f742065786973747320696e766f6963655f736d735f64656c69766572795f6d6f64652074657874206e6f74206e756c6c2064
656661756c742027696d6d656469617465272c0a202061646420636f6c756d6e206966206e6f742065786973747320696e766f6963655f736d735f63
79636c6520746578742c0a202061646420636f6c756d6e206966206e6f742065786973747320696e766f6963655f736d735f62617463685f616e6368
6f725f61742074696d657374616d70747a3b0a0a616c746572207461626c65207075626c69632e74656e616e745f6d6573736167696e675f636f6e66
696775726174696f6e730a202064726f7020636f6e73747261696e74206966206578697374732074656e616e745f6d6573736167696e675f636f6e66
696775726174696f6e735f696e766f6963655f736d735f64656c69766572795f6d6f64655f636865636b2c0a202064726f7020636f6e73747261696e
74206966206578697374732074656e616e745f6d6573736167696e675f636f6e66696775726174696f6e735f696e766f6963655f736d735f6379636c
655f636865636b3b0a0a616c746572207461626c65207075626c69632e74656e616e745f6d6573736167696e675f636f6e66696775726174696f6e73
0a202061646420636f6e73747261696e742074656e616e745f6d6573736167696e675f636f6e66696775726174696f6e735f696e766f6963655f736d
735f64656c69766572795f6d6f64655f636865636b0a2020636865636b2028696e766f6963655f736d735f64656c69766572795f6d6f646520696e20
2827696d6d656469617465272c27626174636865642729292c0a202061646420636f6e73747261696e742074656e616e745f6d6573736167696e675f
636f6e66696775726174696f6e735f696e766f6963655f736d735f6379636c655f636865636b0a2020636865636b2028696e766f6963655f736d735f
6379636c65206973206e756c6c206f7220696e766f6963655f736d735f6379636c6520696e202827375f64617973272c2731305f64617973272c2731
355f64617973272c276d6f6e74686c792729293b0a0a616c746572207461626c65207075626c69632e6e6f74696669636174696f6e5f6d6573736167
65730a202061646420636f6c756d6e206966206e6f7420657869737473207363686564756c65645f61742074696d657374616d70747a3b0a0a757064
617465207075626c69632e6e6f74696669636174696f6e5f6d657373616765730a736574207363686564756c65645f6174203d20636f616c65736365
287363686564756c65645f61742c20637265617465645f6174290a7768657265207363686564756c65645f6174206973206e756c6c3b0a0a616c7465
72207461626c65207075626c69632e6e6f74696669636174696f6e5f6d657373616765730a2020616c74657220636f6c756d6e207363686564756c65
645f6174207365742064656661756c74206e6f7728292c0a2020616c74657220636f6c756d6e207363686564756c65645f617420736574206e6f7420
6e756c6c3b0a0a63726561746520696e646578206966206e6f7420657869737473206e6f74696669636174696f6e5f6d657373616765735f736d735f
6475655f71756575655f6964780a20206f6e207075626c69632e6e6f74696669636174696f6e5f6d65737361676573202874656e616e745f69642c20
7374617475732c207363686564756c65645f61742c20637265617465645f6174290a20207768657265206368616e6e656c203d2027736d732720616e
64206576656e745f74797065203d2027696e766f6963655f6973737565642720616e6420737461747573203d202770656e64696e67273b0a0a637265
617465206f72207265706c6163652066756e6374696f6e207075626c69632e706f7765726875625f6e6578745f696e766f6963655f736d735f72756e
280a2020705f6e6f772074696d657374616d70747a2c0a2020705f6d6f646520746578742c0a2020705f6379636c6520746578742c0a2020705f616e
63686f722074696d657374616d70747a0a290a72657475726e732074696d657374616d70747a0a6c616e677561676520706c706773716c0a696d6d75
7461626c650a736574207365617263685f70617468203d207075626c69632c2070675f74656d700a6173202466756e6374696f6e240a6465636c6172
650a2020765f6e6f775f6c6f63616c2074696d657374616d703b0a2020765f616e63686f725f6c6f63616c2074696d657374616d703b0a2020765f63
616e6469646174655f6c6f63616c2074696d657374616d703b0a2020765f6379636c655f6461797320696e74656765723b0a2020765f6379636c6573
20696e74656765723b0a2020765f616e63686f725f6461746520646174653b0a2020765f6d6f6e74687320696e74656765723b0a2020765f74617267
65745f6d6f6e74685f737461727420646174653b0a2020765f7461726765745f6c6173745f64617920696e74656765723b0a2020765f746172676574
5f64617920696e74656765723b0a626567696e0a2020696620636f616c6573636528705f6d6f64652c2027696d6d6564696174652729203d2027696d
6d65646961746527207468656e0a2020202072657475726e20705f6e6f773b0a2020656e642069663b0a0a2020696620705f616e63686f7220697320
6e756c6c207468656e0a20202020726169736520657863657074696f6e2027494e564f4943455f534d535f42415443485f414e43484f525f52455155
49524544273b0a2020656e642069663b0a0a2020765f6e6f775f6c6f63616c203a3d20705f6e6f772061742074696d65207a6f6e652027417369612f
47617a61273b0a2020765f616e63686f725f6c6f63616c203a3d20705f616e63686f722061742074696d65207a6f6e652027417369612f47617a6127
3b0a0a2020696620765f616e63686f725f6c6f63616c203e20765f6e6f775f6c6f63616c207468656e0a2020202072657475726e20705f616e63686f
723b0a2020656e642069663b0a0a2020696620705f6379636c6520696e202827375f64617973272c2731305f64617973272c2731355f646179732729
207468656e0a20202020765f6379636c655f64617973203a3d206361736520705f6379636c650a2020202020207768656e2027375f64617973272074
68656e20370a2020202020207768656e202731305f6461797327207468656e2031300a202020202020656c73652031350a20202020656e643b0a0a20
202020765f6379636c6573203a3d20666c6f6f7228657874726163742865706f63682066726f6d2028765f6e6f775f6c6f63616c202d20765f616e63
686f725f6c6f63616c2929202f2028765f6379636c655f64617973202a20383634303029293a3a696e7465676572202b20313b0a20202020765f6361
6e6469646174655f6c6f63616c203a3d20765f616e63686f725f6c6f63616c202b206d616b655f696e74657276616c2864617973203d3e20765f6379
636c6573202a20765f6379636c655f64617973293b0a2020202072657475726e20765f63616e6469646174655f6c6f63616c2061742074696d65207a
6f6e652027417369612f47617a61273b0a2020656e642069663b0a0a2020696620705f6379636c65203d20276d6f6e74686c7927207468656e0a2020
2020765f616e63686f725f64617465203a3d20765f616e63686f725f6c6f63616c3a3a646174653b0a20202020765f6d6f6e746873203a3d20280a20
2020202020286578747261637428796561722066726f6d20765f6e6f775f6c6f63616c293a3a696e7465676572202d20657874726163742879656172
2066726f6d20765f616e63686f725f6c6f63616c293a3a696e746567657229202a2031320a2020202020202b2065787472616374286d6f6e74682066
726f6d20765f6e6f775f6c6f63616c293a3a696e7465676572202d2065787472616374286d6f6e74682066726f6d20765f616e63686f725f6c6f6361
6c293a3a696e74656765720a20202020293b0a0a20202020765f7461726765745f6d6f6e74685f7374617274203a3d2028765f616e63686f725f6461
7465202b206d616b655f696e74657276616c286d6f6e746873203d3e20677265617465737428765f6d6f6e7468732c20302929293a3a646174653b0a
20202020765f7461726765745f6d6f6e74685f7374617274203a3d20646174655f7472756e6328276d6f6e7468272c20765f7461726765745f6d6f6e
74685f7374617274293a3a646174653b0a20202020765f7461726765745f6c6173745f646179203a3d2065787472616374286461792066726f6d2028
765f7461726765745f6d6f6e74685f7374617274202b20696e74657276616c202731206d6f6e7468202d2031206461792729293a3a696e7465676572
3b0a20202020765f7461726765745f646179203a3d206c656173742865787472616374286461792066726f6d20765f616e63686f725f64617465293a
3a696e74656765722c20765f7461726765745f6c6173745f646179293b0a20202020765f63616e6469646174655f6c6f63616c203a3d2028765f7461
726765745f6d6f6e74685f7374617274202b2028765f7461726765745f646179202d203129293a3a64617465202b20765f616e63686f725f6c6f6361
6c3a3a74696d653b0a0a20202020696620765f63616e6469646174655f6c6f63616c203c3d20765f6e6f775f6c6f63616c207468656e0a2020202020
20765f7461726765745f6d6f6e74685f7374617274203a3d2028765f7461726765745f6d6f6e74685f7374617274202b20696e74657276616c202731
206d6f6e746827293a3a646174653b0a202020202020765f7461726765745f6c6173745f646179203a3d2065787472616374286461792066726f6d20
28765f7461726765745f6d6f6e74685f7374617274202b20696e74657276616c202731206d6f6e7468202d2031206461792729293a3a696e74656765
723b0a202020202020765f7461726765745f646179203a3d206c656173742865787472616374286461792066726f6d20765f616e63686f725f646174
65293a3a696e74656765722c20765f7461726765745f6c6173745f646179293b0a202020202020765f63616e6469646174655f6c6f63616c203a3d20
28765f7461726765745f6d6f6e74685f7374617274202b2028765f7461726765745f646179202d203129293a3a64617465202b20765f616e63686f72
5f6c6f63616c3a3a74696d653b0a20202020656e642069663b0a0a2020202072657475726e20765f63616e6469646174655f6c6f63616c2061742074
696d65207a6f6e652027417369612f47617a61273b0a2020656e642069663b0a0a2020726169736520657863657074696f6e2027494e564f4943455f
534d535f42415443485f4359434c455f494e56414c4944273b0a656e643b0a2466756e6374696f6e243b0a0a637265617465206f72207265706c6163
652066756e6374696f6e207075626c69632e706f7765726875625f71756575655f696e766f6963655f736d735f61667465725f697373756528290a72
657475726e7320747269676765720a6c616e677561676520706c706773716c0a736574207365617263685f70617468203d207075626c69632c207067
5f74656d700a6173202466756e6374696f6e240a6465636c6172650a2020765f73756273637269626572207075626c69632e73756273637269626572
7325726f77747970653b0a2020765f74656d706c61746520746578743b0a2020765f736d735f656e61626c656420626f6f6c65616e203a3d2066616c
73653b0a2020765f6175746f5f656e61626c656420626f6f6c65616e203a3d2066616c73653b0a2020765f64656c69766572795f6d6f646520746578
74203a3d2027696d6d656469617465273b0a2020765f6379636c6520746578743b0a2020765f616e63686f722074696d657374616d70747a3b0a2020
765f7363686564756c65645f61742074696d657374616d70747a3b0a2020765f72656e64657265645f7465787420746578743b0a626567696e0a2020
706572666f726d2070675f61647669736f72795f786163745f6c6f636b286e65772e6964293b0a0a202073656c656374202a0a20202020696e746f20
765f737562736372696265720a202066726f6d207075626c69632e73756273637269626572730a20207768657265206964203d206e65772e73756273
6372696265725f69640a20202020616e642074656e616e745f6964203d206e65772e74656e616e745f69640a20202020616e6420736974655f696420
3d206e65772e736974655f69643b0a0a20206966206e6f7420666f756e64207468656e0a2020202072657475726e206e65773b0a2020656e64206966
3b0a0a202073656c6563742069735f656e61626c656420616e6420636f616c65736365282876616c75652d3e3e27736d73456e61626c656427293a3a
626f6f6c65616e2c2074727565290a20202020696e746f20765f736d735f656e61626c65640a202066726f6d207075626c69632e706c6174666f726d
5f73657474696e67730a202077686572652073657474696e675f6b6579203d2027696e766f6963655f64656c69766572795f6368616e6e656c73273b
0a0a2020696620636f616c6573636528765f736d735f656e61626c65642c2066616c736529206973206e6f742074727565207468656e0a2020202072
657475726e206e65773b0a2020656e642069663b0a0a202073656c6563740a2020202069735f61637469766520616e64206175746f5f73656e645f61
667465725f617070726f76616c2c0a20202020636f616c6573636528696e766f6963655f736d735f64656c69766572795f6d6f64652c2027696d6d65
646961746527292c0a20202020696e766f6963655f736d735f6379636c652c0a20202020696e766f6963655f736d735f62617463685f616e63686f72
5f61740a2020696e746f20765f6175746f5f656e61626c65642c20765f64656c69766572795f6d6f64652c20765f6379636c652c20765f616e63686f
720a202066726f6d207075626c69632e74656e616e745f6d6573736167696e675f636f6e66696775726174696f6e730a202077686572652074656e61
6e745f6964203d206e65772e74656e616e745f69640a20202020616e64206368616e6e656c203d2027736d73270a20206c696d697420313b0a0a2020
696620636f616c6573636528765f6175746f5f656e61626c65642c2066616c736529206973206e6f742074727565207468656e0a2020202072657475
726e206e65773b0a2020656e642069663b0a0a202073656c65637420626f64790a20202020696e746f20765f74656d706c6174650a202066726f6d20
7075626c69632e74656e616e745f696e766f6963655f6d6573736167655f74656d706c617465730a202077686572652074656e616e745f6964203d20
6e65772e74656e616e745f69640a20202020616e64206368616e6e656c203d2027736d73270a20202020616e64206576656e745f74797065203d2027
696e766f6963655f697373756564270a20202020616e642069735f616374697665203d20747275650a20206f7264657220627920757064617465645f
617420646573630a20206c696d697420313b0a0a2020765f72656e64657265645f74657874203a3d20636f616c65736365280a20202020765f74656d
706c6174652c0a2020202027506f7765724875623a207b7b737562736372696265725f6e616d657d7dd88c20d981d8a7d8aad988d8b1d8aad983207b
7b696e766f6963655f6e6f7d7d20d984d984d981d8aad8b1d8a9207b7b62696c6c696e675f706572696f647d7d20d8a8d982d98ad985d8a9207b7b74
6f74616c5f616d6f756e747d7d2e20d8a7d984d8a7d8b3d8aad8add982d8a7d9823a207b7b6475655f646174657d7d2e270a2020293b0a0a2020765f
72656e64657265645f74657874203a3d207265706c61636528765f72656e64657265645f746578742c20277b7b737562736372696265725f6e616d65
7d7d272c20636f616c6573636528765f737562736372696265722e66756c6c5f6e616d652c20272729293b0a2020765f72656e64657265645f746578
74203a3d207265706c61636528765f72656e64657265645f746578742c20277b7b696e766f6963655f6e6f7d7d272c206e65772e696e766f6963655f
6e6f293b0a2020765f72656e64657265645f74657874203a3d207265706c61636528765f72656e64657265645f746578742c20277b7b62696c6c696e
675f706572696f647d7d272c206e65772e62696c6c696e675f706572696f64293b0a2020765f72656e64657265645f74657874203a3d207265706c61
636528765f72656e64657265645f746578742c20277b7b746f74616c5f616d6f756e747d7d272c206e65772e746f74616c5f616d6f756e743a3a7465
7874293b0a2020765f72656e64657265645f74657874203a3d207265706c61636528765f72656e64657265645f746578742c20277b7b6475655f6461
74657d7d272c20746f5f63686172286e65772e6475655f646174652061742074696d65207a6f6e652027417369612f47617a61272c2027595959592d
4d4d2d44442729293b0a0a2020765f7363686564756c65645f6174203a3d207075626c69632e706f7765726875625f6e6578745f696e766f6963655f
736d735f72756e286e6f7728292c20765f64656c69766572795f6d6f64652c20765f6379636c652c20765f616e63686f72293b0a0a2020696e736572
7420696e746f207075626c69632e6e6f74696669636174696f6e5f6d65737361676573280a2020202074656e616e745f69642c20696e766f6963655f
69642c20737562736372696265725f69642c206368616e6e656c2c206576656e745f747970652c20726563697069656e742c207374617475732c2073
63686564756c65645f61742c207061796c6f61640a2020290a202076616c75657320280a202020206e65772e74656e616e745f69642c0a202020206e
65772e69642c0a202020206e65772e737562736372696265725f69642c0a2020202027736d73272c0a2020202027696e766f6963655f697373756564
272c0a20202020636f616c6573636528765f737562736372696265722e70686f6e652c202727292c0a202020202770656e64696e67272c0a20202020
765f7363686564756c65645f61742c0a202020206a736f6e625f6275696c645f6f626a656374280a20202020202027696e766f6963654e6f272c206e
65772e696e766f6963655f6e6f2c0a2020202020202762696c6c696e67506572696f64272c206e65772e62696c6c696e675f706572696f642c0a2020
2020202027746f74616c416d6f756e74272c206e65772e746f74616c5f616d6f756e742c0a2020202020202772656e646572656454657874272c2076
5f72656e64657265645f746578742c0a202020202020277175657565644279272c2027696e766f6963655f6973737565272c0a202020202020276465
6c69766572794d6f6465272c20765f64656c69766572795f6d6f64652c0a202020202020276379636c65272c20765f6379636c652c0a202020202020
276261746368416e63686f724174272c20765f616e63686f720a20202020290a2020290a20206f6e20636f6e666c696374202874656e616e745f6964
2c20696e766f6963655f69642c206368616e6e656c2c206576656e745f74797065290a20202020776865726520696e766f6963655f6964206973206e
6f74206e756c6c20616e64206368616e6e656c203d2027736d732720616e64206576656e745f74797065203d2027696e766f6963655f697373756564
270a20202020646f206e6f7468696e673b0a0a202072657475726e206e65773b0a656e643b0a2466756e6374696f6e243b0a0a2d2d204b6565702065
78697374696e672071756575656420696e766f696365206d6573736167657320616c69676e6564207768656e20746865206f776e6572206368616e67
65732074686520626174636820706f6c6963792e0a757064617465207075626c69632e6e6f74696669636174696f6e5f6d65737361676573206e0a73
6574207363686564756c65645f6174203d207075626c69632e706f7765726875625f6e6578745f696e766f6963655f736d735f72756e280a20206e6f
7728292c0a2020636f616c6573636528632e696e766f6963655f736d735f64656c69766572795f6d6f64652c2027696d6d65646961746527292c0a20
20632e696e766f6963655f736d735f6379636c652c0a2020632e696e766f6963655f736d735f62617463685f616e63686f725f61740a290a66726f6d
207075626c69632e74656e616e745f6d6573736167696e675f636f6e66696775726174696f6e7320630a776865726520632e74656e616e745f696420
3d206e2e74656e616e745f69640a2020616e6420632e6368616e6e656c203d2027736d73270a2020616e64206e2e6368616e6e656c203d2027736d73
270a2020616e64206e2e6576656e745f74797065203d2027696e766f6963655f697373756564270a2020616e64206e2e737461747573203d20277065
6e64696e67270a2020616e6420636f616c65736365286e2e7061796c6f61642d3e3e277175657565644279272c20272729203d2027696e766f696365
5f6973737565270a2020616e6420632e69735f616374697665203d20747275650a2020616e6420632e6175746f5f73656e645f61667465725f617070
726f76616c203d20747275653b0a
LEDGER_HEX
      python3 - "$work/invoice-sms-ledger-source.hex" <<'PY' || return 2
import hashlib,pathlib,sys
source=bytes.fromhex(pathlib.Path(sys.argv[1]).read_text())
assert len(source)==7934
assert hashlib.sha256(source).hexdigest()=="8f44f43a66daf772c814cc570f8e59d9f4a961cfca975a4e549256da5d3b8343"
marker=b"create or replace function public.powerhub_next_invoice_sms_run("
end=b"\n$function$;"
assert source.count(marker)==1
start=source.index(marker)
definition=source[start:source.index(end,start)+len(end)]
assert b"immutable" in definition and b"at time zone 'Asia/Gaza'" in definition
assert b"create or replace function public.powerhub_queue_invoice_sms_after_issue" not in definition
sys.stdout.buffer.write(definition+b"\n")
PY
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure;
BEGIN
 FOREACH fn IN ARRAY ARRAY[
  'public.powerhub_next_invoice_sms_run(timestamptz,text,text,timestamptz)'::regprocedure,
  'public.powerhub_sync_sms_lease()'::regprocedure,
  'public.powerhub_touch_platform_announcement()'::regprocedure
 ] LOOP
  IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND NOT prosecdef AND pg_get_userbyid(proowner)='postgres')
     OR NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE')
     OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
  THEN RAISE EXCEPTION 'CB_A_SMS_HELPER_ACL_MISMATCH: %',fn; END IF;
 END LOOP;
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid='public.powerhub_next_invoice_sms_run(timestamptz,text,text,timestamptz)'::regprocedure AND provolatile='i' AND prorettype='timestamptz'::regtype)
    OR public.powerhub_next_invoice_sms_run('2026-01-01 10:00+02','immediate',NULL,NULL) IS DISTINCT FROM '2026-01-01 10:00+02'::timestamptz
    OR public.powerhub_next_invoice_sms_run('2026-01-01 10:00+02','batched','7_days','2026-01-01 10:00+02') IS DISTINCT FROM '2026-01-08 10:00+02'::timestamptz
    OR public.powerhub_next_invoice_sms_run('2026-01-31 10:00+02','batched','monthly','2026-01-31 10:00+02') IS DISTINCT FROM '2026-02-28 10:00+02'::timestamptz
 THEN RAISE EXCEPTION 'CB_A_SMS_SCHEDULE_BEHAVIOR_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_INVOICE_SMS_LEDGER_HELPER_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20261001191000_powerhub_dynamic_package_lifecycle_bridge.sql)
      # The preceding candidate has p_code and requested_plan contracts.
      # This pinned bridge renames both helper inputs and the upgrade RPC
      # input/OUT field. Recreate only these identities; retain owner,
      # effective ACL, search_path and security mode. RESTRICT is mandatory.
      [[ "$(git hash-object "$file")" == be123a7041df60e81462d390b9a71254ace15d31 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
CREATE TEMP TABLE cba_bridge_specs(
 sig text PRIMARY KEY, old_names text NOT NULL, new_names text NOT NULL,
 old_result text NOT NULL, new_result text NOT NULL, definer boolean NOT NULL
) ON COMMIT DROP;
INSERT INTO cba_bridge_specs VALUES
 ('public.powerhub_catalog_package(text)','p_code','p_package_code','jsonb','jsonb',true),
 ('public.powerhub_validate_package_code(text)','p_code','p_package_code','boolean','boolean',true),
 ('public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text)',
  'p_tenant_id,p_site_id,p_user_id,p_requested_plan,request_id,requested_plan,already_requested',
  'p_tenant_id,p_site_id,p_user_id,p_requested_package_code,request_id,requested_package_code,already_requested',
  'TABLE(request_id bigint, requested_plan text, already_requested boolean)',
  'TABLE(request_id bigint, requested_package_code text, already_requested boolean)',false);
CREATE TEMP TABLE cba_bridge_before ON COMMIT DROP AS
 SELECT s.*,p.proowner,p.proconfig,p.proacl,p.prosecdef,
   pg_get_function_result(p.oid) result_type,array_to_string(p.proargnames,',') argnames
 FROM cba_bridge_specs s JOIN pg_proc p ON p.oid=to_regprocedure(s.sig);
DO $verify$
BEGIN
 IF (SELECT count(*) FROM cba_bridge_before)<>3 OR EXISTS(
 SELECT 1 FROM cba_bridge_before b WHERE b.argnames IS DISTINCT FROM b.old_names
 OR b.result_type IS DISTINCT FROM b.old_result OR b.prosecdef IS DISTINCT FROM b.definer
 OR pg_get_userbyid(b.proowner)<>'postgres'
 OR b.proconfig IS DISTINCT FROM ARRAY['search_path=public, pg_temp']::text[]
 OR NOT has_function_privilege('service_role',b.sig,'EXECUTE')
 OR has_function_privilege('anon',b.sig,'EXECUTE') OR has_function_privilege('authenticated',b.sig,'EXECUTE')
 OR EXISTS(SELECT 1 FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) a WHERE a.grantee=0)
 ) THEN RAISE EXCEPTION 'CB_A_DYNAMIC_BRIDGE_PREDECESSOR_MISMATCH'; END IF;
END $verify$;
DROP FUNCTION public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text) RESTRICT;
DROP FUNCTION public.powerhub_validate_package_code(text) RESTRICT;
DROP FUNCTION public.powerhub_catalog_package(text) RESTRICT;
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE b record; a record; fn regprocedure;
BEGIN
 FOR b IN SELECT * FROM cba_bridge_before LOOP
  fn:=to_regprocedure(b.sig);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_DYNAMIC_BRIDGE_FUNCTION_MISSING: %',b.sig; END IF;
  SELECT p.proowner,p.proconfig,p.proacl,p.prosecdef,pg_get_function_result(p.oid) result_type,
   array_to_string(p.proargnames,',') argnames INTO STRICT a FROM pg_proc p WHERE p.oid=fn;
  IF a.proowner IS DISTINCT FROM b.proowner OR a.proconfig IS DISTINCT FROM b.proconfig
   OR a.prosecdef IS DISTINCT FROM b.definer OR a.argnames IS DISTINCT FROM b.new_names
   OR a.result_type IS DISTINCT FROM b.new_result
   OR NOT has_function_privilege('service_role',fn,'EXECUTE')
   OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
   OR EXISTS((SELECT * FROM aclexplode(coalesce(a.proacl,acldefault('f',a.proowner)))
              EXCEPT SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))))
             UNION ALL
             (SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner)))
              EXCEPT SELECT * FROM aclexplode(coalesce(a.proacl,acldefault('f',a.proowner)))))
  THEN RAISE EXCEPTION 'CB_A_DYNAMIC_BRIDGE_TARGET_MISMATCH: %',b.sig; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_DYNAMIC_BRIDGE_TRIPLE_RESTRICT_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20261001193000_powerhub_catalog_driven_legacy_guard_cleanup.sql)
      # Restore the exact table/index/RLS excerpt of Production ledger
      # 20260919125658 (full source SHA256 ce2eabea14b2024de0684e3a2d87b95b37667c59014d32287c19ba9a2740e89b).
      # No old owner lifecycle functions or data are replayed. Apply the
      # explicit service-only boundary from the intervening 20260927114000.
      [[ "$(git hash-object "$file")" == 995b66fc2034cc7bab46306198d2dd5941f843ca ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
DO $verify$
BEGIN
 IF to_regclass('public.generator_owner_provisioning_operations') IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_PROVISIONING_LEDGER_EXPECTED_ABSENT'; END IF;
END $verify$;
SQL
      cat > "$work/provisioning-ledger-excerpt.hex" <<'PROVISION_HEX'
637265617465207461626c65206966206e6f7420657869737473207075626c69632e67656e657261746f725f6f776e65725f70726f766973696f6e69
6e675f6f7065726174696f6e7320280a2020636c69656e745f6f7065726174696f6e5f69642075756964207072696d617279206b65792c0a20206163
746f725f757365725f696420626967696e74206e6f74206e756c6c207265666572656e636573207075626c69632e7573657273286964292c0a20206f
776e65725f656d61696c2074657874206e6f74206e756c6c2c0a2020726571756573745f66696e6765727072696e742074657874206e6f74206e756c
6c2c0a2020617574685f757365725f696420757569642c0a20207374617475732074657874206e6f74206e756c6c2064656661756c74202770656e64
696e672720636865636b202873746174757320696e20282770656e64696e67272c27636f6d706c657465642729292c0a202074656e616e745f696420
626967696e74207265666572656e636573207075626c69632e74656e616e7473286964292c0a20206f776e65725f757365725f696420626967696e74
207265666572656e636573207075626c69632e7573657273286964292c0a2020736974655f696420626967696e74207265666572656e636573207075
626c69632e7369746573286964292c0a2020737562736372697074696f6e5f696420626967696e74207265666572656e636573207075626c69632e74
656e616e745f737562736372697074696f6e73286964292c0a2020726573706f6e7365206a736f6e622c0a2020637265617465645f61742074696d65
7374616d70747a206e6f74206e756c6c2064656661756c74206e6f7728292c0a2020757064617465645f61742074696d657374616d70747a206e6f74
206e756c6c2064656661756c74206e6f7728290a293b0a0a63726561746520756e6971756520696e646578206966206e6f7420657869737473206765
6e657261746f725f6f776e65725f70726f766973696f6e696e675f617574685f756964780a20206f6e207075626c69632e67656e657261746f725f6f
776e65725f70726f766973696f6e696e675f6f7065726174696f6e7328617574685f757365725f6964290a2020776865726520617574685f75736572
5f6964206973206e6f74206e756c6c3b0a0a63726561746520696e646578206966206e6f74206578697374732067656e657261746f725f6f776e6572
5f70726f766973696f6e696e675f656d61696c5f6964780a20206f6e207075626c69632e67656e657261746f725f6f776e65725f70726f766973696f
6e696e675f6f7065726174696f6e73286c6f776572286f776e65725f656d61696c29293b0a0a616c746572207461626c65207075626c69632e67656e
657261746f725f6f776e65725f70726f766973696f6e696e675f6f7065726174696f6e7320656e61626c6520726f77206c6576656c20736563757269
74793b0a7265766f6b6520616c6c206f6e207461626c65207075626c69632e67656e657261746f725f6f776e65725f70726f766973696f6e696e675f
6f7065726174696f6e732066726f6d20616e6f6e2c61757468656e746963617465643b0a6772616e7420616c6c206f6e207461626c65207075626c69
632e67656e657261746f725f6f776e65725f70726f766973696f6e696e675f6f7065726174696f6e7320746f20736572766963655f726f6c653b0a0a
PROVISION_HEX
      python3 - "$work/provisioning-ledger-excerpt.hex" <<'PY' || return 2
import hashlib,pathlib,sys
source=bytes.fromhex(pathlib.Path(sys.argv[1]).read_text())
assert len(source)==1260
assert hashlib.sha256(source).hexdigest()=="a3760fb497c3ebcc0af70ada1f102559e0eeef3b0fa057bba460ad15446fbafd"
assert source.startswith(b"create table if not exists public.generator_owner_provisioning_operations (")
assert b"create or replace function" not in source.lower()
sys.stdout.buffer.write(source)
PY
      cat <<'SQL'
REVOKE ALL ON TABLE public.generator_owner_provisioning_operations FROM PUBLIC,anon,authenticated;
DO $verify$
DECLARE t regclass := 'public.generator_owner_provisioning_operations'::regclass;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_class WHERE oid=t AND relrowsecurity AND pg_get_userbyid(relowner)='postgres')
 OR NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid=t AND contype='p' AND convalidated)
 OR NOT EXISTS(SELECT 1 FROM pg_index WHERE indrelid=t AND indexrelid='public.generator_owner_provisioning_auth_uidx'::regclass AND indisunique AND indisvalid)
 OR NOT EXISTS(SELECT 1 FROM pg_index WHERE indrelid=t AND indexrelid='public.generator_owner_provisioning_email_idx'::regclass AND indisvalid)
 OR has_table_privilege('anon',t,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
 OR has_table_privilege('authenticated',t,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
 OR EXISTS(SELECT 1 FROM pg_class c CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a WHERE c.oid=t AND a.grantee=0)
 OR NOT has_table_privilege('service_role',t,'SELECT')
 OR NOT has_table_privilege('service_role',t,'INSERT')
 OR NOT has_table_privilege('service_role',t,'UPDATE')
 THEN RAISE EXCEPTION 'CB_A_PROVISIONING_LEDGER_SCHEMA_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_PROVISIONING_LEDGER_SCHEMA_CANDIDATE_PASS; full lifecycle parity unresolved';
END $verify$;
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
-- This source assumes an existing production RPC and omits its ACL.
-- Explicitly preserve the service-only boundary for a fresh recreation.
REVOKE ALL ON FUNCTION public.powerhub_admin_complete_generator_owner_provisioning(bigint,uuid,uuid,text,text,text,text,text,text,text,text,text,text,text,text,text,text,text,timestamptz,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_admin_complete_generator_owner_provisioning(bigint,uuid,uuid,text,text,text,text,text,text,text,text,text,text,text,text,text,text,text,timestamptz,integer) TO service_role;
DO $verify$
DECLARE fn regprocedure := 'public.powerhub_admin_complete_generator_owner_provisioning(bigint,uuid,uuid,text,text,text,text,text,text,text,text,text,text,text,text,text,text,text,timestamptz,integer)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND prosecdef AND pg_get_userbyid(proowner)='postgres')
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE')
 OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
 THEN RAISE EXCEPTION 'CB_A_PROVISIONING_COMPLETE_ACL_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_PROVISIONING_COMPLETE_ACL_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20261001210000_powerhub_sms_addon_and_topup_lifecycle.sql)
      # Production ledger 20260919073547: source SHA256
      # b957a96656c9ee557ebf81f98e4abcaefeeaaba6e690a0276ae1f5ef67048deb.
      # Restore only its exact subscription linkage excerpt in the disposable
      # candidate; the pinned October source owns the new lifecycle bodies.
      # Original chronology and runtime equivalence are NOT approved.
      [[ "$(git hash-object "$file")" == 8ff17311c44ffe9bb86cb87ed602d70a816ee100 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
CREATE TEMP TABLE cba_sms_table_before ON COMMIT DROP AS
 SELECT oid,relowner,relacl,relrowsecurity,relforcerowsecurity
 FROM pg_class WHERE oid='public.sms_package_requests'::regclass;
DO $verify$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.sms_package_requests'::regclass
 AND attname='subscription_id' AND NOT attisdropped)
 THEN RAISE EXCEPTION 'CB_A_SMS_SUBSCRIPTION_EXPECTED_ABSENT'; END IF;
END $verify$;
CREATE TEMP TABLE cba_sms_rpc_spec(
 sig text PRIMARY KEY,old_names text,new_names text,old_result text,new_result text,old_definer boolean
) ON COMMIT DROP;
INSERT INTO cba_sms_rpc_spec VALUES
 ('public.powerhub_admin_review_sms_package_request(bigint,bigint,text,integer,text)',
 'p_actor_user_id,p_request_id,p_status,p_approved_messages,p_note,success,tenant_id,site_id,status,approved_messages',
 'p_actor_user_id,p_request_id,p_status,p_approved_messages,p_note,success,tenant_id,site_id,status,approved_messages,replayed',
 'TABLE(success boolean, tenant_id bigint, site_id bigint, status text, approved_messages integer)',
 'TABLE(success boolean, tenant_id bigint, site_id bigint, status text, approved_messages integer, replayed boolean)',true),
 ('public.powerhub_request_sms_package(bigint,bigint,bigint,integer,text)',
 'p_tenant_id,p_site_id,p_user_id,p_requested_messages,p_note,request_id,request_status',
 'p_tenant_id,p_site_id,p_user_id,p_requested_messages,p_note,request_id,request_status,already_requested',
 'TABLE(request_id bigint, request_status text)',
 'TABLE(request_id bigint, request_status text, already_requested boolean)',false);
CREATE TEMP TABLE cba_sms_rpc_before ON COMMIT DROP AS
 SELECT s.*,p.proowner,p.proconfig,p.proacl,p.prosecdef,
 pg_get_function_result(p.oid) result_type,array_to_string(p.proargnames,',') argnames
 FROM cba_sms_rpc_spec s JOIN pg_proc p ON p.oid=to_regprocedure(s.sig);
DO $verify$
BEGIN
 IF (SELECT count(*) FROM cba_sms_rpc_before)<>2 OR EXISTS(
 SELECT 1 FROM cba_sms_rpc_before b WHERE b.argnames IS DISTINCT FROM b.old_names
 OR b.result_type IS DISTINCT FROM b.old_result OR b.prosecdef IS DISTINCT FROM b.old_definer
 OR pg_get_userbyid(b.proowner)<>'postgres'
 OR b.proconfig IS DISTINCT FROM ARRAY['search_path=public, pg_temp']::text[]
 OR NOT has_function_privilege('service_role',b.sig,'EXECUTE')
 OR has_function_privilege('anon',b.sig,'EXECUTE') OR has_function_privilege('authenticated',b.sig,'EXECUTE')
 OR EXISTS(SELECT 1 FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) a WHERE a.grantee=0))
 THEN
 RAISE NOTICE 'CB_A_SMS_RPC_PREDECESSOR_DIAGNOSTIC: %',(SELECT jsonb_agg(jsonb_build_object('sig',sig,'args',argnames,'result',result_type,'definer',prosecdef,'config',proconfig,'owner',pg_get_userbyid(proowner))) FROM cba_sms_rpc_before);
 RAISE EXCEPTION 'CB_A_SMS_RPC_PREDECESSOR_MISMATCH';
 END IF;
END $verify$;
SQL
      python3 - <<'PY' || return 2
import hashlib,sys
source=bytes.fromhex(
"616c746572207461626c65207075626c69632e736d735f7061636b6167655f72657175657374730a202061646420636f6c756d6e206966206e6f742065786973747320737562736372697074696f6e5f696420626967696e74207265666572656e636573207075626c69632e74656e616e745f737562736372697074696f6e7328696429206f6e2064656c65746520736574206e756c6c3b0a0a63726561746520696e646578206966206e6f742065786973747320736d735f7061636b6167655f72657175657374735f74656e616e745f737562736372697074696f6e5f7374617475735f6964780a20206f6e207075626c69632e736d735f7061636b6167655f7265717565737473202874656e616e745f69642c20737562736372697074696f6e5f69642c207374617475732c2072657669657765645f6174293b0a0a757064617465207075626c69632e736d735f7061636b6167655f726571756573747320720a73657420737562736372697074696f6e5f6964203d20280a202073656c6563742074732e69642066726f6d207075626c69632e74656e616e745f737562736372697074696f6e732074730a202077686572652074732e74656e616e745f6964203d20722e74656e616e745f69640a20206f726465722062792074732e637265617465645f617420646573632c2074732e696420646573630a20206c696d697420310a290a776865726520722e737562736372697074696f6e5f6964206973206e756c6c3b0a0a")
assert len(source)==553
assert hashlib.sha256(source).hexdigest()=="0a39638839aefbd15f80c20fbbb67e111d4fc830a6e7a01fb626ce2d9f1651c2"
sys.stdout.buffer.write(source)
PY
      cat <<'SQL'
-- The new source explicitly makes the owner-guarded request RPC DEFINER.
-- Recreate only the two changed OUT contracts, never cascade dependencies.
DROP FUNCTION public.powerhub_admin_review_sms_package_request(bigint,bigint,text,integer,text) RESTRICT;
DROP FUNCTION public.powerhub_request_sms_package(bigint,bigint,bigint,integer,text) RESTRICT;
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE b record; a record; fn regprocedure;
 t regclass:='public.sms_package_requests'::regclass;
 sub regclass:='public.tenant_subscriptions'::regclass;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid=t AND attname='subscription_id' AND atttypid='bigint'::regtype AND NOT attisdropped)
 OR NOT EXISTS(SELECT 1 FROM pg_constraint c WHERE c.conrelid=t AND c.confrelid=sub AND c.contype='f' AND c.confdeltype='n' AND c.convalidated
 AND c.conkey=ARRAY[(SELECT attnum FROM pg_attribute WHERE attrelid=t AND attname='subscription_id')]
 AND c.confkey=ARRAY[(SELECT attnum FROM pg_attribute WHERE attrelid=sub AND attname='id')])
 OR NOT EXISTS(SELECT 1 FROM pg_index WHERE indrelid=t AND indexrelid='public.sms_package_requests_tenant_subscription_status_idx'::regclass AND indisvalid
 AND pg_get_indexdef(indexrelid) LIKE '%(tenant_id, subscription_id, status, reviewed_at)')
 OR EXISTS(SELECT 1 FROM cba_sms_table_before tb JOIN pg_class c ON c.oid=tb.oid WHERE c.relowner IS DISTINCT FROM tb.relowner OR c.relacl IS DISTINCT FROM tb.relacl OR c.relrowsecurity IS DISTINCT FROM tb.relrowsecurity OR c.relforcerowsecurity IS DISTINCT FROM tb.relforcerowsecurity)
 THEN RAISE EXCEPTION 'CB_A_SMS_SUBSCRIPTION_LINK_MISMATCH'; END IF;
 FOR b IN SELECT * FROM cba_sms_rpc_before LOOP
  fn:=to_regprocedure(b.sig);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_SMS_RPC_MISSING: %',b.sig; END IF;
  SELECT p.proowner,p.proconfig,p.proacl,p.prosecdef,pg_get_function_result(p.oid) result_type,
  array_to_string(p.proargnames,',') argnames INTO STRICT a FROM pg_proc p WHERE p.oid=fn;
  IF a.proowner IS DISTINCT FROM b.proowner OR a.proconfig IS DISTINCT FROM b.proconfig
  OR NOT a.prosecdef OR a.argnames IS DISTINCT FROM b.new_names OR a.result_type IS DISTINCT FROM b.new_result
  OR NOT has_function_privilege('service_role',fn,'EXECUTE')
  OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
  OR EXISTS((SELECT * FROM aclexplode(coalesce(a.proacl,acldefault('f',a.proowner)))
             EXCEPT SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))))
            UNION ALL
            (SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner)))
             EXCEPT SELECT * FROM aclexplode(coalesce(a.proacl,acldefault('f',a.proowner)))))
  THEN RAISE EXCEPTION 'CB_A_SMS_RPC_TARGET_MISMATCH: %',b.sig; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_SMS_SUBSCRIPTION_LINK_AND_DUAL_RPC_CANDIDATE_PASS; runtime and historical equivalence unapproved';
END $verify$;
COMMIT;
SQL
      ;;
    20261002171000_powerhub_ai_support_knowledge_seed.sql|20261005113000_powerhub_ai_operational_knowledge.sql|20261006100000_powerhub_ai_operational_knowledge_expansion.sql)
      # Three source-pinned content seeds depend on an existing author.
      # In the empty candidate, retain and validate the exact payload, but
      # explicitly defer publishing until an authorized real actor exists.
      # Never create a synthetic account or disable the author FKs.
      case "$(basename "$file")" in
        20261002171000_powerhub_ai_support_knowledge_seed.sql)
          seed_sha=30e87fb901879e6f4ea49127a6aeb666205e6247
          seed_kind=initial; seed_count=16 ;;
        20261005113000_powerhub_ai_operational_knowledge.sql)
          seed_sha=413803223b7ead45b6551d6fb91452290dbe6db0
          seed_kind=operational; seed_count=2 ;;
        20261006100000_powerhub_ai_operational_knowledge_expansion.sql)
          seed_sha=9b888c8e084c0ecdae4caf99675c0edad961f4e8
          seed_kind=operational; seed_count=10 ;;
        *) return 2 ;;
      esac
      [[ "$(git hash-object "$file")" == "$seed_sha" ]] || return 2
      printf '%s\n' 'BEGIN;'
      python3 - "$file" "$seed_kind" <<'PY' || return 2
import pathlib,sys
source=pathlib.Path(sys.argv[1]).read_text()
kind=sys.argv[2]
if kind=="initial":
    start=source.index("with seed(")
    marker="\ninsert into public.chat_knowledge_articles("
    assert source.count(marker)==1
    print("CREATE TEMP TABLE cba_ai_seed_payload ON COMMIT DROP AS")
    print(source[start:source.index(marker)])
    print("SELECT * FROM seed;")
else:
    marker="select * from (values"
    end="\nwhere not exists (select 1 from public.chat_knowledge_articles a where a.primary_question=v.primary_question);"
    assert source.count(marker)==1 and source.count(end)==1
    print("CREATE TEMP TABLE cba_ai_seed_payload ON COMMIT DROP AS")
    print(source[source.index(marker):source.index(end)]+";")
PY
      printf "SELECT set_config('cba.seed_expected_count','%s',true),set_config('cba.seed_kind','%s',true);\n" "$seed_count" "$seed_kind"
      cat <<'SQL'
DO $verify$
DECLARE t regclass:='public.chat_knowledge_articles'::regclass;
BEGIN
 IF (SELECT count(*) FROM cba_ai_seed_payload)<>current_setting('cba.seed_expected_count')::integer
 OR (SELECT count(DISTINCT primary_question) FROM cba_ai_seed_payload)<>(SELECT count(*) FROM cba_ai_seed_payload)
 OR EXISTS(SELECT 1 FROM cba_ai_seed_payload WHERE nullif(btrim(title),'') IS NULL OR nullif(btrim(primary_question),'') IS NULL
 OR nullif(btrim(answer),'') IS NULL OR source IS DISTINCT FROM 'powerhub' OR status IS DISTINCT FROM 'published'
 OR jsonb_typeof(alternative_questions::jsonb) IS DISTINCT FROM 'array')
 OR (SELECT count(*) FROM pg_constraint c WHERE c.conrelid=t AND c.confrelid='public.users'::regclass AND c.contype='f' AND c.convalidated
 AND c.conname IN ('chat_knowledge_articles_created_by_user_id_fkey','chat_knowledge_articles_updated_by_user_id_fkey'))<>2
 THEN RAISE EXCEPTION 'CB_A_AI_SEED_PAYLOAD_OR_FK_MISMATCH'; END IF;
 -- A nonempty user catalog must use the original seed's intended author,
 -- and that author must be an active platform admin. Ambiguity fails closed.
 IF EXISTS(SELECT 1 FROM public.users) THEN
  IF current_setting('cba.seed_kind')='initial' THEN
   IF NOT EXISTS(SELECT 1 FROM (SELECT role,account_status,platform_role FROM public.users WHERE platform_role IS NOT NULL ORDER BY id LIMIT 1) u
     WHERE u.role='admin' AND u.account_status='active' AND u.platform_role IN ('platform_owner','platform_admin'))
   THEN RAISE EXCEPTION 'CB_A_AI_INITIAL_SEED_AUTHOR_NOT_APPROVED'; END IF;
  ELSE
   IF NOT EXISTS(SELECT 1 FROM public.users WHERE id=1 AND role='admin' AND account_status='active' AND platform_role IN ('platform_owner','platform_admin'))
   THEN RAISE EXCEPTION 'CB_A_AI_OPERATIONAL_SEED_AUTHOR_NOT_APPROVED'; END IF;
  END IF;
 END IF;
END $verify$;
SELECT EXISTS(SELECT 1 FROM public.users) AS cba_ai_seed_author_available \gset
SELECT set_config('cba.seed_articles_before',(SELECT count(*)::text FROM public.chat_knowledge_articles),true);
\if :cba_ai_seed_author_available
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
BEGIN
 IF EXISTS(SELECT 1 FROM cba_ai_seed_payload p WHERE NOT EXISTS(SELECT 1 FROM public.chat_knowledge_articles a WHERE a.primary_question=p.primary_question))
 THEN RAISE EXCEPTION 'CB_A_AI_SEED_ARTICLES_MISSING'; END IF;
 RAISE NOTICE 'PR359_CBA_AI_SEED_SOURCE_EXECUTED_CANDIDATE_ONLY rows=%',(SELECT count(*) FROM cba_ai_seed_payload);
END $verify$;
\else
DO $verify$
BEGIN
 IF EXISTS(SELECT 1 FROM public.users)
 OR (SELECT count(*) FROM public.chat_knowledge_articles)<>current_setting('cba.seed_articles_before')::bigint
 THEN RAISE EXCEPTION 'CB_A_AI_SEED_DEFERRAL_UNSAFE'; END IF;
 RAISE NOTICE 'PR359_CBA_AI_SEED_DATA_DEFERRED rows=%; real author bootstrap and seed acceptance REQUIRED',(SELECT count(*) FROM cba_ai_seed_payload);
END $verify$;
\endif
COMMIT;
SQL
      ;;
    20261004114500_powerhub_ai_search_actor_context.sql)
      # The pinned source DROPs its old three-argument overload and then
      # REVOKEs from that deleted identity. Move only the obsolete REVOKE
      # before the DROP, preserve the actor-aware function and fail closed.
      [[ "$(git hash-object "$file")" == 2f5afff2ded248cc58e0648a8be9ff9ae616c030 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
CREATE TEMP TABLE cba_ai_search_before ON COMMIT DROP AS
 SELECT proowner,proacl,proconfig,prosecdef,provolatile,proretset,prorettype,
 pg_get_function_result(oid) result_type,array_to_string(proargnames,',') argnames
 FROM pg_proc WHERE oid=to_regprocedure('public.chat_ai_search_knowledge(text,text,integer)');
DO $verify$
DECLARE fn regprocedure:=to_regprocedure('public.chat_ai_search_knowledge(text,text,integer)');
BEGIN
 IF fn IS NULL OR to_regprocedure('public.chat_ai_search_knowledge(text,text,integer,bigint,uuid)') IS NOT NULL
 OR NOT EXISTS(SELECT 1 FROM cba_ai_search_before b
 WHERE b.prosecdef AND b.provolatile='s' AND b.proretset
 AND pg_get_userbyid(b.proowner)='postgres' AND b.proconfig=ARRAY['search_path=""']::text[]
 AND b.argnames='p_query,p_category,p_limit,article_id,title,primary_question,alternative_questions,answer,category,linked_route,related_operation,score')
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR EXISTS(SELECT 1 FROM cba_ai_search_before b CROSS JOIN LATERAL aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) acl WHERE acl.grantee=0)
 THEN RAISE EXCEPTION 'CB_A_AI_SEARCH_PREDECESSOR_MISMATCH'; END IF;
END $verify$;
SQL
      python3 - "$file" <<'PY' || return 2
import pathlib,sys
s=pathlib.Path(sys.argv[1]).read_text()
drop="drop function if exists public.chat_ai_search_knowledge(text,text,integer);"
revoke="revoke all on function public.chat_ai_search_knowledge(text,text,integer) from public,anon,authenticated;"
old=drop+"\n"+revoke
assert s.count(old)==1 and s.rstrip().endswith(old)
new=revoke+"\n"+"drop function public.chat_ai_search_knowledge(text,text,integer) RESTRICT;"
print(s.replace(old,new))
PY
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure:=to_regprocedure('public.chat_ai_search_knowledge(text,text,integer,bigint,uuid)');
BEGIN
 IF to_regprocedure('public.chat_ai_search_knowledge(text,text,integer)') IS NOT NULL OR fn IS NULL
 OR NOT EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN cba_ai_search_before b WHERE p.oid=fn
 AND p.proowner=b.proowner AND p.proconfig=b.proconfig AND p.prosecdef=b.prosecdef
 AND p.provolatile=b.provolatile AND p.proretset=b.proretset AND p.prorettype=b.prorettype
 AND p.pronargdefaults=4
 AND pg_get_function_result(p.oid)=b.result_type
 AND array_to_string(p.proargnames,',')='p_query,p_category,p_limit,p_tenant_id,p_user_id,article_id,title,primary_question,alternative_questions,answer,category,linked_route,related_operation,score'
 AND NOT EXISTS((SELECT * FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) EXCEPT SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))))
 UNION ALL (SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) EXCEPT SELECT * FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))))))
 OR NOT has_function_privilege('service_role',fn,'EXECUTE') OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_AI_SEARCH_ACTOR_CONTRACT_MISMATCH'; END IF;
 -- Exercise a denied call; it must fail before reading any knowledge.
 BEGIN
  PERFORM * FROM public.chat_ai_search_knowledge('probe',NULL,1,NULL,NULL);
  RAISE EXCEPTION 'CB_A_AI_SEARCH_MISSING_ACTOR_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM <> 'UNAUTHORIZED' THEN RAISE; END IF;
 END;
 RAISE NOTICE 'PR359_CBA_AI_SEARCH_ACTOR_RESTRICT_CANDIDATE_PASS; full runtime acceptance unresolved';
END $verify$;
COMMIT;
SQL
      ;;
    20261005160000_chat_receipts_for_message.sql)
      # The original UUID-to-bigint predicate cannot compile. Do not repair it
      # by broadening tenant or platform access. Use the later exact, stricter
      # recipient-privacy body as a candidate-only chronology adjustment.
      # Preserve the October signature and explicit browser/service grants.
      [[ "$(git hash-object "$file")" == 282291544fb65e4ad96fcca8fb713e49dbc40bad ]] || return 2
      privacy_file=supabase/migrations/20261105130000_powerhub_chat_receipt_recipient_privacy.sql
      [[ "$(git hash-object "$privacy_file")" == 481f016f72dce343fb8dcff05c9d55e1ece7e12f ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
DO $verify$
BEGIN
 IF to_regprocedure('private.chat_current_user_id()') IS NULL
 OR to_regprocedure('private.chat_can_access_conversation(bigint)') IS NULL
 OR to_regprocedure('private.powerhub_has_platform_capability(text)') IS NULL
 OR NOT EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.chat_messages'::regclass AND attname='visibility' AND NOT attisdropped)
 THEN RAISE EXCEPTION 'CB_A_CHAT_RECEIPT_PRIVACY_PREREQUISITE_MISSING'; END IF;
END $verify$;
SQL
      python3 - "$file" "$privacy_file" <<'PY' || return 2
import pathlib,sys
old,new=(pathlib.Path(p).read_text() for p in sys.argv[1:])
start="CREATE OR REPLACE FUNCTION public.chat_receipts_for_message(p_message_id bigint)"
end="$function$;"
assert new.count(start)==1 and old.count("auth.uid()::bigint")==2
body=new[new.index(start):].split(end,1)[0]+end
assert "private.chat_can_access_conversation(c.id)" in body
assert "u.auth_user_id=auth.uid()" in body
assert "m.visibility = 'internal'" in body
assert "r.user_id = private.chat_current_user_id()" in body
assert "m.sender_user_id = private.chat_current_user_id()" in body
assert "auth.uid()::bigint" not in body
assert "c.tenant_id = m.tenant_id" in body
assert "manageSupportChat" in body
assert old.count(end)==1
print(body)
print(old.split(end,1)[1])
PY
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure:='public.chat_receipts_for_message(bigint)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND prosecdef AND proretset
 AND prorettype='public.chat_message_receipts'::regtype AND pg_get_userbyid(proowner)='postgres'
 AND proconfig=ARRAY['search_path=""']::text[])
 OR NOT has_function_privilege('authenticated',fn,'EXECUTE')
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE')
 OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) acl WHERE p.oid=fn AND acl.grantee=0)
 THEN RAISE EXCEPTION 'CB_A_CHAT_RECEIPT_PRIVACY_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_CHAT_RECEIPT_PRIVACY_CANDIDATE_PASS; later body used, behavioral equivalence unapproved';
END $verify$;
COMMIT;
SQL
      ;;
    20261006153000_powerhub_subaccount_archive_and_payment_rpc_reconciliation.sql)
      # September 171940 predecessor is INVOKER with three OUT columns.
      # The pinned October migration adds archive/replay columns and an
      # explicit service-only DEFINER boundary. Recreate only this identity.
      [[ "$(git hash-object "$file")" == bc844524eddeb4bd4603cda5e10c0350064b3230 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
CREATE TEMP TABLE cba_staff_status_before ON COMMIT DROP AS
 SELECT proowner,proconfig,proacl,prosecdef,
 pg_get_function_result(oid) result_type,array_to_string(proargnames,',') argnames
 FROM pg_proc WHERE oid=to_regprocedure('public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamptz,timestamptz,boolean)');
DO $verify$
DECLARE fn regprocedure:=to_regprocedure('public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamptz,timestamptz,boolean)');
BEGIN
 IF fn IS NULL OR NOT EXISTS(SELECT 1 FROM cba_staff_status_before b
 WHERE NOT b.prosecdef AND pg_get_userbyid(b.proowner)='postgres' AND b.proconfig=ARRAY['search_path=public, pg_temp']::text[]
 AND b.result_type='TABLE(profile_id bigint, is_active boolean, suspension_ends_at timestamp with time zone)'
 AND b.argnames='p_tenant_id,p_site_id,p_actor_user_id,p_profile_id,p_operation,p_suspension_started_at,p_suspension_ends_at,p_is_active,profile_id,is_active,suspension_ends_at')
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR EXISTS(SELECT 1 FROM cba_staff_status_before b CROSS JOIN LATERAL aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) acl WHERE acl.grantee=0)
 THEN
 RAISE NOTICE 'CB_A_STAFF_STATUS_PREDECESSOR_DIAGNOSTIC: %',(SELECT jsonb_agg(jsonb_build_object('result',result_type,'args',argnames,'definer',prosecdef,'config',proconfig)) FROM cba_staff_status_before);
 RAISE EXCEPTION 'CB_A_STAFF_STATUS_PREDECESSOR_MISMATCH';
 END IF;
END $verify$;
DROP FUNCTION public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamptz,timestamptz,boolean) RESTRICT;
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure:='public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamptz,timestamptz,boolean)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN cba_staff_status_before b WHERE p.oid=fn
 AND p.proowner=b.proowner AND p.proconfig=b.proconfig AND p.prosecdef
 AND pg_get_function_result(p.oid)='TABLE(profile_id bigint, is_active boolean, suspension_ends_at timestamp with time zone, archived_at timestamp with time zone, replayed boolean)'
 AND array_to_string(p.proargnames,',')=b.argnames||',archived_at,replayed'
 AND NOT EXISTS((SELECT * FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) EXCEPT SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))))
 UNION ALL (SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) EXCEPT SELECT * FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))))))
 OR NOT has_function_privilege('service_role',fn,'EXECUTE') OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_STAFF_STATUS_TARGET_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_STAFF_STATUS_ARCHIVE_REPLAY_CANDIDATE_PASS; runtime acceptance unresolved';
END $verify$;
COMMIT;
SQL
      ;;
    20260926123000_powerhub_upgrade_review_hardening.sql)
      [[ "$(git hash-object "$file")" == ae9100ff76d479576e3d7bab98a416b5b22d6e48 ]] || return 2
      emit_dated_contract_replacement 'public.powerhub_admin_review_subscription_upgrade_request(bigint,bigint,text,text)' \
        'TABLE(success boolean, package_code text)' 'TABLE(success boolean, package_code text, replayed boolean)' \
        'p_actor_user_id,p_request_id,p_decision,p_note,success,package_code' \
        'p_actor_user_id,p_request_id,p_decision,p_note,success,package_code,replayed' "$file";;
    20260922100000_powerhub_unified_feature_controls.sql)
      # Original CASE with two untyped NULL branches resolves to text, unlike
      # the integer UNION column. Preserve source bytes; type only that value.
      [[ "$(git hash-object "$file")" == 29cf82291362eddb86291c6875ff672947115710 ]] || return 2
      printf '%s\n' 'BEGIN;'
      python3 - "$file" <<'PY'
import pathlib, sys
source=pathlib.Path(sys.argv[1]).read_text()
old="case when coalesce(p->>'logoPolicy','not_included')='addon' then null else null end"
assert source.count(old)==1, "CB_A_FEATURE_UNION_SOURCE_MISMATCH"
print(source.replace(old,"null::integer"))
PY
      cat <<'SQL'
DO $verify$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.package_feature_policies'::regclass AND attname='default_limit' AND atttypid='integer'::regtype AND NOT attisdropped)
    OR EXISTS(SELECT 1 FROM public.package_feature_policies WHERE feature_key='subscriber_portal_logo' AND default_limit IS NOT NULL)
    OR NOT EXISTS(SELECT 1 FROM public.feature_catalog WHERE feature_key='subscriber_portal_logo')
 THEN RAISE EXCEPTION 'CB_A_FEATURE_UNION_CANDIDATE_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_FEATURE_UNION_TYPED_NULL_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20260920180000_platform_announcements_scheduler.sql)
      # Preserve the original migration bytes. The genuine scheduler records the
      # job, but the local worker remains globally disabled throughout replay.
      printf '%s\n' 'BEGIN;'
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
BEGIN
 IF current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
    OR (SELECT count(*) FROM cron.job WHERE jobname='powerhub-platform-announcements-publish')<>1
    OR NOT EXISTS(SELECT 1 FROM cron.job WHERE jobname='powerhub-platform-announcements-publish'
         AND schedule='* * * * *' AND btrim(command)='select public.powerhub_publish_due_platform_announcements();'
         AND username='postgres' AND database=current_database() AND active)
    OR NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=to_regprocedure('public.powerhub_publish_due_platform_announcements()')
         AND prosecdef AND pg_get_userbyid(proowner)='postgres'
         AND proconfig=ARRAY['search_path=public, pg_temp'])
 THEN RAISE EXCEPTION 'CB_A_CRON_ANNOUNCEMENT_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_CRON_ANNOUNCEMENT_METADATA_CANDIDATE_PASS; no job execution claimed';
END $verify$;
COMMIT;
SQL
      ;;
    *) cat "$file"; printf '\n';;
  esac
}

applied=0
deferred_seed_files=0
for filename in "${dated[@]}"; do
  file="supabase/migrations/$filename"
  echo "CB_A_DATED_CANDIDATE_APPLY $((applied+1))/${#dated[@]} $filename $(git hash-object "$file")"
  if [[ "$filename" == 20260920180000_platform_announcements_scheduler.sql ]]; then
    prepare_candidate_cron
  fi
  if [[ "$cron_candidate_ready" == true ]]; then
    cron_jobs_disabled || { echo 'CB_A_CRON_WORKER_NOT_DISABLED_BEFORE_MIGRATION' >&2; exit 1; }
  fi
  # A fresh session for each migration prevents leaked session settings from
  # influencing later files. ON_ERROR_STOP is retained; no skip-on-error.
  if ! emit_dated_file "$file" |
    sql -qAt -f - > "$work/dated-current.log" 2>&1; then
    cat "$work/dated-current.log" >&2
    echo "CB_A_DATED_CANDIDATE_BLOCKED applied=$applied next=$filename" >&2
    # Strict acceptance remains stopped. A separate read/rollback diagnostic
    # looks ahead without accepting, skipping or committing any migration.
    if [[ "$cron_candidate_ready" == true ]] && cron_jobs_disabled; then
      node scripts/pr359-cba-dated-lookahead.mjs "$source" "$applied" ||
        echo 'CB_A_LOOKAHEAD_DIAGNOSTIC_FAILED_NON_AUTHORIZING' >&2
    fi
    exit 1
  fi
  cat "$work/dated-current.log"
  if grep -q 'PR359_CBA_AI_SEED_DATA_DEFERRED' "$work/dated-current.log"; then
    deferred_seed_files=$((deferred_seed_files+1))
    echo "CB_A_DATED_CANDIDATE_DATA_DEBT files=$deferred_seed_files latest=$filename"
  fi
  if [[ "$cron_candidate_ready" == true ]]; then
    cron_jobs_disabled || { echo 'CB_A_CRON_WORKER_NOT_DISABLED_AFTER_MIGRATION' >&2; exit 1; }
  fi
  applied=$((applied+1))
done
[[ "$applied" == "${#dated[@]}" ]]
echo PR359_CBA_DATED_LEXICAL_CANDIDATE_EXECUTION_PASS
echo "CB_A_DATED_CANDIDATE_DEFERRED_SEED_FILES=$deferred_seed_files; SEED_DATA_ACCEPTANCE=FALSE"
# The lexical execution alone cannot approve duplicate ordering, object
# provenance, complete schema parity or the actual runtime contracts.
sql -At -F '|' < supabase/tests/pr359_cba_writer_catalog_preflight.sql
# Report current legacy trigger attachment separately from candidate success.
sql -qAt <<'SQL'
SELECT 'CB_A_LEGACY_HELPER_TRIGGER_PARITY='||
 CASE WHEN EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.tenant_subscriptions'::regclass
       AND tgname='trg_powerhub_trial_duration' AND tgfoid=to_regprocedure('public.powerhub_apply_trial_duration()') AND tgenabled='O')
       AND EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.tenant_subscriptions'::regclass
       AND tgname='trg_powerhub_owner_subscription_main_site' AND tgfoid=to_regprocedure('public.powerhub_ensure_owner_main_site()') AND tgenabled='O')
 THEN 'PRESENT_NOT_APPROVED' ELSE 'UNRESOLVED' END;
SQL
bash scripts/pr359-cba-compose-local.sh historical-candidate "$source"

echo 'HISTORICAL_REPLAY_ACCEPTANCE=FALSE; FULL_SCHEMA_ACCEPTANCE=FALSE; CB_A_FINAL_APPROVED=FALSE'
"
qualified="where x.code is null or x.code='' or x.code !~ '^[a-z0-9][a-z0-9_-]* service-only invoker boundary instead of promoting
# this writer to SECURITY DEFINER. Other historical functions stay unchanged.
marker="create or replace function public.powerhub_request_subscription_upgrade("
before,writer=prefix.split(marker)
assert writer.count("security definer")==1
writer=writer.replace("security definer","security invoker",1)
sys.stdout.write(before+marker+writer)
PY
      cat <<'SQL'
-- The source omits ACL for its new trigger function; close default PUBLIC.
REVOKE ALL ON FUNCTION public.powerhub_validate_tenant_package() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_validate_tenant_package() TO service_role;
DO $verify$
DECLARE fn regprocedure;
BEGIN
 FOREACH fn IN ARRAY ARRAY[
  'public.powerhub_catalog_package(text)'::regprocedure,
  'public.powerhub_validate_package_code(text)'::regprocedure,
  'public.powerhub_validate_tenant_package()'::regprocedure,
  'public.powerhub_sync_catalog_feature_policies()'::regprocedure,
  'public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text)'::regprocedure
 ] LOOP
  IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND prosecdef=(fn<>'public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text)'::regprocedure) AND pg_get_userbyid(proowner)='postgres')
     OR NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
  THEN RAISE EXCEPTION 'CB_A_DYNAMIC_CATALOG_ACL_MISMATCH: %',fn; END IF;
 END LOOP;
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid='public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text)'::regprocedure
       AND pg_get_function_result(oid)='TABLE(request_id bigint, requested_plan text, already_requested boolean)'
       AND array_to_string(proargnames,',')='p_tenant_id,p_site_id,p_user_id,p_requested_plan,request_id,requested_plan,already_requested')
 THEN RAISE EXCEPTION 'CB_A_DYNAMIC_CATALOG_UPGRADE_TARGET_MISMATCH'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.platform_settings'::regclass AND tgname='trg_powerhub_sync_catalog_feature_policies' AND tgfoid='public.powerhub_sync_catalog_feature_policies()'::regprocedure AND tgenabled='O')
 THEN RAISE EXCEPTION 'CB_A_DYNAMIC_CATALOG_TRIGGER_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_DYNAMIC_CATALOG_DUPLICATE_TAIL_CANDIDATE_PASS; historical equivalence unapproved';
END $verify$;
COMMIT;
SQL
      ;;
    20260928200000_revoke_public_helper_execute.sql)
      # Restore only the missing pure scheduling helper from the earlier
      # 20260923125220 Production migration ledger, not its superseded
      # invoice queue trigger or its notification data updates.
      [[ "$(git hash-object "$file")" == a6ded2b13688c795a9923717f0fcdfd969f279c9 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
DO $verify$
BEGIN
 IF to_regprocedure('public.powerhub_next_invoice_sms_run(timestamptz,text,text,timestamptz)') IS NOT NULL
    OR to_regprocedure('public.powerhub_sync_sms_lease()') IS NULL
    OR to_regprocedure('public.powerhub_touch_platform_announcement()') IS NULL
 THEN RAISE EXCEPTION 'CB_A_SMS_HELPER_SOURCE_STATE_MISMATCH'; END IF;
END $verify$;
SQL
      cat > "$work/invoice-sms-ledger-source.hex" <<'LEDGER_HEX'
0a616c746572207461626c65207075626c69632e74656e616e745f6d6573736167696e675f636f6e66696775726174696f6e730a202061646420636f
6c756d6e206966206e6f742065786973747320696e766f6963655f736d735f64656c69766572795f6d6f64652074657874206e6f74206e756c6c2064
656661756c742027696d6d656469617465272c0a202061646420636f6c756d6e206966206e6f742065786973747320696e766f6963655f736d735f63
79636c6520746578742c0a202061646420636f6c756d6e206966206e6f742065786973747320696e766f6963655f736d735f62617463685f616e6368
6f725f61742074696d657374616d70747a3b0a0a616c746572207461626c65207075626c69632e74656e616e745f6d6573736167696e675f636f6e66
696775726174696f6e730a202064726f7020636f6e73747261696e74206966206578697374732074656e616e745f6d6573736167696e675f636f6e66
696775726174696f6e735f696e766f6963655f736d735f64656c69766572795f6d6f64655f636865636b2c0a202064726f7020636f6e73747261696e
74206966206578697374732074656e616e745f6d6573736167696e675f636f6e66696775726174696f6e735f696e766f6963655f736d735f6379636c
655f636865636b3b0a0a616c746572207461626c65207075626c69632e74656e616e745f6d6573736167696e675f636f6e66696775726174696f6e73
0a202061646420636f6e73747261696e742074656e616e745f6d6573736167696e675f636f6e66696775726174696f6e735f696e766f6963655f736d
735f64656c69766572795f6d6f64655f636865636b0a2020636865636b2028696e766f6963655f736d735f64656c69766572795f6d6f646520696e20
2827696d6d656469617465272c27626174636865642729292c0a202061646420636f6e73747261696e742074656e616e745f6d6573736167696e675f
636f6e66696775726174696f6e735f696e766f6963655f736d735f6379636c655f636865636b0a2020636865636b2028696e766f6963655f736d735f
6379636c65206973206e756c6c206f7220696e766f6963655f736d735f6379636c6520696e202827375f64617973272c2731305f64617973272c2731
355f64617973272c276d6f6e74686c792729293b0a0a616c746572207461626c65207075626c69632e6e6f74696669636174696f6e5f6d6573736167
65730a202061646420636f6c756d6e206966206e6f7420657869737473207363686564756c65645f61742074696d657374616d70747a3b0a0a757064
617465207075626c69632e6e6f74696669636174696f6e5f6d657373616765730a736574207363686564756c65645f6174203d20636f616c65736365
287363686564756c65645f61742c20637265617465645f6174290a7768657265207363686564756c65645f6174206973206e756c6c3b0a0a616c7465
72207461626c65207075626c69632e6e6f74696669636174696f6e5f6d657373616765730a2020616c74657220636f6c756d6e207363686564756c65
645f6174207365742064656661756c74206e6f7728292c0a2020616c74657220636f6c756d6e207363686564756c65645f617420736574206e6f7420
6e756c6c3b0a0a63726561746520696e646578206966206e6f7420657869737473206e6f74696669636174696f6e5f6d657373616765735f736d735f
6475655f71756575655f6964780a20206f6e207075626c69632e6e6f74696669636174696f6e5f6d65737361676573202874656e616e745f69642c20
7374617475732c207363686564756c65645f61742c20637265617465645f6174290a20207768657265206368616e6e656c203d2027736d732720616e
64206576656e745f74797065203d2027696e766f6963655f6973737565642720616e6420737461747573203d202770656e64696e67273b0a0a637265
617465206f72207265706c6163652066756e6374696f6e207075626c69632e706f7765726875625f6e6578745f696e766f6963655f736d735f72756e
280a2020705f6e6f772074696d657374616d70747a2c0a2020705f6d6f646520746578742c0a2020705f6379636c6520746578742c0a2020705f616e
63686f722074696d657374616d70747a0a290a72657475726e732074696d657374616d70747a0a6c616e677561676520706c706773716c0a696d6d75
7461626c650a736574207365617263685f70617468203d207075626c69632c2070675f74656d700a6173202466756e6374696f6e240a6465636c6172
650a2020765f6e6f775f6c6f63616c2074696d657374616d703b0a2020765f616e63686f725f6c6f63616c2074696d657374616d703b0a2020765f63
616e6469646174655f6c6f63616c2074696d657374616d703b0a2020765f6379636c655f6461797320696e74656765723b0a2020765f6379636c6573
20696e74656765723b0a2020765f616e63686f725f6461746520646174653b0a2020765f6d6f6e74687320696e74656765723b0a2020765f74617267
65745f6d6f6e74685f737461727420646174653b0a2020765f7461726765745f6c6173745f64617920696e74656765723b0a2020765f746172676574
5f64617920696e74656765723b0a626567696e0a2020696620636f616c6573636528705f6d6f64652c2027696d6d6564696174652729203d2027696d
6d65646961746527207468656e0a2020202072657475726e20705f6e6f773b0a2020656e642069663b0a0a2020696620705f616e63686f7220697320
6e756c6c207468656e0a20202020726169736520657863657074696f6e2027494e564f4943455f534d535f42415443485f414e43484f525f52455155
49524544273b0a2020656e642069663b0a0a2020765f6e6f775f6c6f63616c203a3d20705f6e6f772061742074696d65207a6f6e652027417369612f
47617a61273b0a2020765f616e63686f725f6c6f63616c203a3d20705f616e63686f722061742074696d65207a6f6e652027417369612f47617a6127
3b0a0a2020696620765f616e63686f725f6c6f63616c203e20765f6e6f775f6c6f63616c207468656e0a2020202072657475726e20705f616e63686f
723b0a2020656e642069663b0a0a2020696620705f6379636c6520696e202827375f64617973272c2731305f64617973272c2731355f646179732729
207468656e0a20202020765f6379636c655f64617973203a3d206361736520705f6379636c650a2020202020207768656e2027375f64617973272074
68656e20370a2020202020207768656e202731305f6461797327207468656e2031300a202020202020656c73652031350a20202020656e643b0a0a20
202020765f6379636c6573203a3d20666c6f6f7228657874726163742865706f63682066726f6d2028765f6e6f775f6c6f63616c202d20765f616e63
686f725f6c6f63616c2929202f2028765f6379636c655f64617973202a20383634303029293a3a696e7465676572202b20313b0a20202020765f6361
6e6469646174655f6c6f63616c203a3d20765f616e63686f725f6c6f63616c202b206d616b655f696e74657276616c2864617973203d3e20765f6379
636c6573202a20765f6379636c655f64617973293b0a2020202072657475726e20765f63616e6469646174655f6c6f63616c2061742074696d65207a
6f6e652027417369612f47617a61273b0a2020656e642069663b0a0a2020696620705f6379636c65203d20276d6f6e74686c7927207468656e0a2020
2020765f616e63686f725f64617465203a3d20765f616e63686f725f6c6f63616c3a3a646174653b0a20202020765f6d6f6e746873203a3d20280a20
2020202020286578747261637428796561722066726f6d20765f6e6f775f6c6f63616c293a3a696e7465676572202d20657874726163742879656172
2066726f6d20765f616e63686f725f6c6f63616c293a3a696e746567657229202a2031320a2020202020202b2065787472616374286d6f6e74682066
726f6d20765f6e6f775f6c6f63616c293a3a696e7465676572202d2065787472616374286d6f6e74682066726f6d20765f616e63686f725f6c6f6361
6c293a3a696e74656765720a20202020293b0a0a20202020765f7461726765745f6d6f6e74685f7374617274203a3d2028765f616e63686f725f6461
7465202b206d616b655f696e74657276616c286d6f6e746873203d3e20677265617465737428765f6d6f6e7468732c20302929293a3a646174653b0a
20202020765f7461726765745f6d6f6e74685f7374617274203a3d20646174655f7472756e6328276d6f6e7468272c20765f7461726765745f6d6f6e
74685f7374617274293a3a646174653b0a20202020765f7461726765745f6c6173745f646179203a3d2065787472616374286461792066726f6d2028
765f7461726765745f6d6f6e74685f7374617274202b20696e74657276616c202731206d6f6e7468202d2031206461792729293a3a696e7465676572
3b0a20202020765f7461726765745f646179203a3d206c656173742865787472616374286461792066726f6d20765f616e63686f725f64617465293a
3a696e74656765722c20765f7461726765745f6c6173745f646179293b0a20202020765f63616e6469646174655f6c6f63616c203a3d2028765f7461
726765745f6d6f6e74685f7374617274202b2028765f7461726765745f646179202d203129293a3a64617465202b20765f616e63686f725f6c6f6361
6c3a3a74696d653b0a0a20202020696620765f63616e6469646174655f6c6f63616c203c3d20765f6e6f775f6c6f63616c207468656e0a2020202020
20765f7461726765745f6d6f6e74685f7374617274203a3d2028765f7461726765745f6d6f6e74685f7374617274202b20696e74657276616c202731
206d6f6e746827293a3a646174653b0a202020202020765f7461726765745f6c6173745f646179203a3d2065787472616374286461792066726f6d20
28765f7461726765745f6d6f6e74685f7374617274202b20696e74657276616c202731206d6f6e7468202d2031206461792729293a3a696e74656765
723b0a202020202020765f7461726765745f646179203a3d206c656173742865787472616374286461792066726f6d20765f616e63686f725f646174
65293a3a696e74656765722c20765f7461726765745f6c6173745f646179293b0a202020202020765f63616e6469646174655f6c6f63616c203a3d20
28765f7461726765745f6d6f6e74685f7374617274202b2028765f7461726765745f646179202d203129293a3a64617465202b20765f616e63686f72
5f6c6f63616c3a3a74696d653b0a20202020656e642069663b0a0a2020202072657475726e20765f63616e6469646174655f6c6f63616c2061742074
696d65207a6f6e652027417369612f47617a61273b0a2020656e642069663b0a0a2020726169736520657863657074696f6e2027494e564f4943455f
534d535f42415443485f4359434c455f494e56414c4944273b0a656e643b0a2466756e6374696f6e243b0a0a637265617465206f72207265706c6163
652066756e6374696f6e207075626c69632e706f7765726875625f71756575655f696e766f6963655f736d735f61667465725f697373756528290a72
657475726e7320747269676765720a6c616e677561676520706c706773716c0a736574207365617263685f70617468203d207075626c69632c207067
5f74656d700a6173202466756e6374696f6e240a6465636c6172650a2020765f73756273637269626572207075626c69632e73756273637269626572
7325726f77747970653b0a2020765f74656d706c61746520746578743b0a2020765f736d735f656e61626c656420626f6f6c65616e203a3d2066616c
73653b0a2020765f6175746f5f656e61626c656420626f6f6c65616e203a3d2066616c73653b0a2020765f64656c69766572795f6d6f646520746578
74203a3d2027696d6d656469617465273b0a2020765f6379636c6520746578743b0a2020765f616e63686f722074696d657374616d70747a3b0a2020
765f7363686564756c65645f61742074696d657374616d70747a3b0a2020765f72656e64657265645f7465787420746578743b0a626567696e0a2020
706572666f726d2070675f61647669736f72795f786163745f6c6f636b286e65772e6964293b0a0a202073656c656374202a0a20202020696e746f20
765f737562736372696265720a202066726f6d207075626c69632e73756273637269626572730a20207768657265206964203d206e65772e73756273
6372696265725f69640a20202020616e642074656e616e745f6964203d206e65772e74656e616e745f69640a20202020616e6420736974655f696420
3d206e65772e736974655f69643b0a0a20206966206e6f7420666f756e64207468656e0a2020202072657475726e206e65773b0a2020656e64206966
3b0a0a202073656c6563742069735f656e61626c656420616e6420636f616c65736365282876616c75652d3e3e27736d73456e61626c656427293a3a
626f6f6c65616e2c2074727565290a20202020696e746f20765f736d735f656e61626c65640a202066726f6d207075626c69632e706c6174666f726d
5f73657474696e67730a202077686572652073657474696e675f6b6579203d2027696e766f6963655f64656c69766572795f6368616e6e656c73273b
0a0a2020696620636f616c6573636528765f736d735f656e61626c65642c2066616c736529206973206e6f742074727565207468656e0a2020202072
657475726e206e65773b0a2020656e642069663b0a0a202073656c6563740a2020202069735f61637469766520616e64206175746f5f73656e645f61
667465725f617070726f76616c2c0a20202020636f616c6573636528696e766f6963655f736d735f64656c69766572795f6d6f64652c2027696d6d65
646961746527292c0a20202020696e766f6963655f736d735f6379636c652c0a20202020696e766f6963655f736d735f62617463685f616e63686f72
5f61740a2020696e746f20765f6175746f5f656e61626c65642c20765f64656c69766572795f6d6f64652c20765f6379636c652c20765f616e63686f
720a202066726f6d207075626c69632e74656e616e745f6d6573736167696e675f636f6e66696775726174696f6e730a202077686572652074656e61
6e745f6964203d206e65772e74656e616e745f69640a20202020616e64206368616e6e656c203d2027736d73270a20206c696d697420313b0a0a2020
696620636f616c6573636528765f6175746f5f656e61626c65642c2066616c736529206973206e6f742074727565207468656e0a2020202072657475
726e206e65773b0a2020656e642069663b0a0a202073656c65637420626f64790a20202020696e746f20765f74656d706c6174650a202066726f6d20
7075626c69632e74656e616e745f696e766f6963655f6d6573736167655f74656d706c617465730a202077686572652074656e616e745f6964203d20
6e65772e74656e616e745f69640a20202020616e64206368616e6e656c203d2027736d73270a20202020616e64206576656e745f74797065203d2027
696e766f6963655f697373756564270a20202020616e642069735f616374697665203d20747275650a20206f7264657220627920757064617465645f
617420646573630a20206c696d697420313b0a0a2020765f72656e64657265645f74657874203a3d20636f616c65736365280a20202020765f74656d
706c6174652c0a2020202027506f7765724875623a207b7b737562736372696265725f6e616d657d7dd88c20d981d8a7d8aad988d8b1d8aad983207b
7b696e766f6963655f6e6f7d7d20d984d984d981d8aad8b1d8a9207b7b62696c6c696e675f706572696f647d7d20d8a8d982d98ad985d8a9207b7b74
6f74616c5f616d6f756e747d7d2e20d8a7d984d8a7d8b3d8aad8add982d8a7d9823a207b7b6475655f646174657d7d2e270a2020293b0a0a2020765f
72656e64657265645f74657874203a3d207265706c61636528765f72656e64657265645f746578742c20277b7b737562736372696265725f6e616d65
7d7d272c20636f616c6573636528765f737562736372696265722e66756c6c5f6e616d652c20272729293b0a2020765f72656e64657265645f746578
74203a3d207265706c61636528765f72656e64657265645f746578742c20277b7b696e766f6963655f6e6f7d7d272c206e65772e696e766f6963655f
6e6f293b0a2020765f72656e64657265645f74657874203a3d207265706c61636528765f72656e64657265645f746578742c20277b7b62696c6c696e
675f706572696f647d7d272c206e65772e62696c6c696e675f706572696f64293b0a2020765f72656e64657265645f74657874203a3d207265706c61
636528765f72656e64657265645f746578742c20277b7b746f74616c5f616d6f756e747d7d272c206e65772e746f74616c5f616d6f756e743a3a7465
7874293b0a2020765f72656e64657265645f74657874203a3d207265706c61636528765f72656e64657265645f746578742c20277b7b6475655f6461
74657d7d272c20746f5f63686172286e65772e6475655f646174652061742074696d65207a6f6e652027417369612f47617a61272c2027595959592d
4d4d2d44442729293b0a0a2020765f7363686564756c65645f6174203a3d207075626c69632e706f7765726875625f6e6578745f696e766f6963655f
736d735f72756e286e6f7728292c20765f64656c69766572795f6d6f64652c20765f6379636c652c20765f616e63686f72293b0a0a2020696e736572
7420696e746f207075626c69632e6e6f74696669636174696f6e5f6d65737361676573280a2020202074656e616e745f69642c20696e766f6963655f
69642c20737562736372696265725f69642c206368616e6e656c2c206576656e745f747970652c20726563697069656e742c207374617475732c2073
63686564756c65645f61742c207061796c6f61640a2020290a202076616c75657320280a202020206e65772e74656e616e745f69642c0a202020206e
65772e69642c0a202020206e65772e737562736372696265725f69642c0a2020202027736d73272c0a2020202027696e766f6963655f697373756564
272c0a20202020636f616c6573636528765f737562736372696265722e70686f6e652c202727292c0a202020202770656e64696e67272c0a20202020
765f7363686564756c65645f61742c0a202020206a736f6e625f6275696c645f6f626a656374280a20202020202027696e766f6963654e6f272c206e
65772e696e766f6963655f6e6f2c0a2020202020202762696c6c696e67506572696f64272c206e65772e62696c6c696e675f706572696f642c0a2020
2020202027746f74616c416d6f756e74272c206e65772e746f74616c5f616d6f756e742c0a2020202020202772656e646572656454657874272c2076
5f72656e64657265645f746578742c0a202020202020277175657565644279272c2027696e766f6963655f6973737565272c0a202020202020276465
6c69766572794d6f6465272c20765f64656c69766572795f6d6f64652c0a202020202020276379636c65272c20765f6379636c652c0a202020202020
276261746368416e63686f724174272c20765f616e63686f720a20202020290a2020290a20206f6e20636f6e666c696374202874656e616e745f6964
2c20696e766f6963655f69642c206368616e6e656c2c206576656e745f74797065290a20202020776865726520696e766f6963655f6964206973206e
6f74206e756c6c20616e64206368616e6e656c203d2027736d732720616e64206576656e745f74797065203d2027696e766f6963655f697373756564
270a20202020646f206e6f7468696e673b0a0a202072657475726e206e65773b0a656e643b0a2466756e6374696f6e243b0a0a2d2d204b6565702065
78697374696e672071756575656420696e766f696365206d6573736167657320616c69676e6564207768656e20746865206f776e6572206368616e67
65732074686520626174636820706f6c6963792e0a757064617465207075626c69632e6e6f74696669636174696f6e5f6d65737361676573206e0a73
6574207363686564756c65645f6174203d207075626c69632e706f7765726875625f6e6578745f696e766f6963655f736d735f72756e280a20206e6f
7728292c0a2020636f616c6573636528632e696e766f6963655f736d735f64656c69766572795f6d6f64652c2027696d6d65646961746527292c0a20
20632e696e766f6963655f736d735f6379636c652c0a2020632e696e766f6963655f736d735f62617463685f616e63686f725f61740a290a66726f6d
207075626c69632e74656e616e745f6d6573736167696e675f636f6e66696775726174696f6e7320630a776865726520632e74656e616e745f696420
3d206e2e74656e616e745f69640a2020616e6420632e6368616e6e656c203d2027736d73270a2020616e64206e2e6368616e6e656c203d2027736d73
270a2020616e64206e2e6576656e745f74797065203d2027696e766f6963655f697373756564270a2020616e64206e2e737461747573203d20277065
6e64696e67270a2020616e6420636f616c65736365286e2e7061796c6f61642d3e3e277175657565644279272c20272729203d2027696e766f696365
5f6973737565270a2020616e6420632e69735f616374697665203d20747275650a2020616e6420632e6175746f5f73656e645f61667465725f617070
726f76616c203d20747275653b0a
LEDGER_HEX
      python3 - "$work/invoice-sms-ledger-source.hex" <<'PY' || return 2
import hashlib,pathlib,sys
source=bytes.fromhex(pathlib.Path(sys.argv[1]).read_text())
assert len(source)==7934
assert hashlib.sha256(source).hexdigest()=="8f44f43a66daf772c814cc570f8e59d9f4a961cfca975a4e549256da5d3b8343"
marker=b"create or replace function public.powerhub_next_invoice_sms_run("
end=b"\n$function$;"
assert source.count(marker)==1
start=source.index(marker)
definition=source[start:source.index(end,start)+len(end)]
assert b"immutable" in definition and b"at time zone 'Asia/Gaza'" in definition
assert b"create or replace function public.powerhub_queue_invoice_sms_after_issue" not in definition
sys.stdout.buffer.write(definition+b"\n")
PY
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure;
BEGIN
 FOREACH fn IN ARRAY ARRAY[
  'public.powerhub_next_invoice_sms_run(timestamptz,text,text,timestamptz)'::regprocedure,
  'public.powerhub_sync_sms_lease()'::regprocedure,
  'public.powerhub_touch_platform_announcement()'::regprocedure
 ] LOOP
  IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND NOT prosecdef AND pg_get_userbyid(proowner)='postgres')
     OR NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE')
     OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
  THEN RAISE EXCEPTION 'CB_A_SMS_HELPER_ACL_MISMATCH: %',fn; END IF;
 END LOOP;
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid='public.powerhub_next_invoice_sms_run(timestamptz,text,text,timestamptz)'::regprocedure AND provolatile='i' AND prorettype='timestamptz'::regtype)
    OR public.powerhub_next_invoice_sms_run('2026-01-01 10:00+02','immediate',NULL,NULL) IS DISTINCT FROM '2026-01-01 10:00+02'::timestamptz
    OR public.powerhub_next_invoice_sms_run('2026-01-01 10:00+02','batched','7_days','2026-01-01 10:00+02') IS DISTINCT FROM '2026-01-08 10:00+02'::timestamptz
    OR public.powerhub_next_invoice_sms_run('2026-01-31 10:00+02','batched','monthly','2026-01-31 10:00+02') IS DISTINCT FROM '2026-02-28 10:00+02'::timestamptz
 THEN RAISE EXCEPTION 'CB_A_SMS_SCHEDULE_BEHAVIOR_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_INVOICE_SMS_LEDGER_HELPER_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20261001191000_powerhub_dynamic_package_lifecycle_bridge.sql)
      # The preceding candidate has p_code and requested_plan contracts.
      # This pinned bridge renames both helper inputs and the upgrade RPC
      # input/OUT field. Recreate only these identities; retain owner,
      # effective ACL, search_path and security mode. RESTRICT is mandatory.
      [[ "$(git hash-object "$file")" == be123a7041df60e81462d390b9a71254ace15d31 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
CREATE TEMP TABLE cba_bridge_specs(
 sig text PRIMARY KEY, old_names text NOT NULL, new_names text NOT NULL,
 old_result text NOT NULL, new_result text NOT NULL, definer boolean NOT NULL
) ON COMMIT DROP;
INSERT INTO cba_bridge_specs VALUES
 ('public.powerhub_catalog_package(text)','p_code','p_package_code','jsonb','jsonb',true),
 ('public.powerhub_validate_package_code(text)','p_code','p_package_code','boolean','boolean',true),
 ('public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text)',
  'p_tenant_id,p_site_id,p_user_id,p_requested_plan,request_id,requested_plan,already_requested',
  'p_tenant_id,p_site_id,p_user_id,p_requested_package_code,request_id,requested_package_code,already_requested',
  'TABLE(request_id bigint, requested_plan text, already_requested boolean)',
  'TABLE(request_id bigint, requested_package_code text, already_requested boolean)',false);
CREATE TEMP TABLE cba_bridge_before ON COMMIT DROP AS
 SELECT s.*,p.proowner,p.proconfig,p.proacl,p.prosecdef,
   pg_get_function_result(p.oid) result_type,array_to_string(p.proargnames,',') argnames
 FROM cba_bridge_specs s JOIN pg_proc p ON p.oid=to_regprocedure(s.sig);
DO $verify$
BEGIN
 IF (SELECT count(*) FROM cba_bridge_before)<>3 OR EXISTS(
 SELECT 1 FROM cba_bridge_before b WHERE b.argnames IS DISTINCT FROM b.old_names
 OR b.result_type IS DISTINCT FROM b.old_result OR b.prosecdef IS DISTINCT FROM b.definer
 OR pg_get_userbyid(b.proowner)<>'postgres'
 OR b.proconfig IS DISTINCT FROM ARRAY['search_path=public, pg_temp']::text[]
 OR NOT has_function_privilege('service_role',b.sig,'EXECUTE')
 OR has_function_privilege('anon',b.sig,'EXECUTE') OR has_function_privilege('authenticated',b.sig,'EXECUTE')
 OR EXISTS(SELECT 1 FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) a WHERE a.grantee=0)
 ) THEN RAISE EXCEPTION 'CB_A_DYNAMIC_BRIDGE_PREDECESSOR_MISMATCH'; END IF;
END $verify$;
DROP FUNCTION public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text) RESTRICT;
DROP FUNCTION public.powerhub_validate_package_code(text) RESTRICT;
DROP FUNCTION public.powerhub_catalog_package(text) RESTRICT;
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE b record; a record; fn regprocedure;
BEGIN
 FOR b IN SELECT * FROM cba_bridge_before LOOP
  fn:=to_regprocedure(b.sig);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_DYNAMIC_BRIDGE_FUNCTION_MISSING: %',b.sig; END IF;
  SELECT p.proowner,p.proconfig,p.proacl,p.prosecdef,pg_get_function_result(p.oid) result_type,
   array_to_string(p.proargnames,',') argnames INTO STRICT a FROM pg_proc p WHERE p.oid=fn;
  IF a.proowner IS DISTINCT FROM b.proowner OR a.proconfig IS DISTINCT FROM b.proconfig
   OR a.prosecdef IS DISTINCT FROM b.definer OR a.argnames IS DISTINCT FROM b.new_names
   OR a.result_type IS DISTINCT FROM b.new_result
   OR NOT has_function_privilege('service_role',fn,'EXECUTE')
   OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
   OR EXISTS((SELECT * FROM aclexplode(coalesce(a.proacl,acldefault('f',a.proowner)))
              EXCEPT SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))))
             UNION ALL
             (SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner)))
              EXCEPT SELECT * FROM aclexplode(coalesce(a.proacl,acldefault('f',a.proowner)))))
  THEN RAISE EXCEPTION 'CB_A_DYNAMIC_BRIDGE_TARGET_MISMATCH: %',b.sig; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_DYNAMIC_BRIDGE_TRIPLE_RESTRICT_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20261001193000_powerhub_catalog_driven_legacy_guard_cleanup.sql)
      # Restore the exact table/index/RLS excerpt of Production ledger
      # 20260919125658 (full source SHA256 ce2eabea14b2024de0684e3a2d87b95b37667c59014d32287c19ba9a2740e89b).
      # No old owner lifecycle functions or data are replayed. Apply the
      # explicit service-only boundary from the intervening 20260927114000.
      [[ "$(git hash-object "$file")" == 995b66fc2034cc7bab46306198d2dd5941f843ca ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
DO $verify$
BEGIN
 IF to_regclass('public.generator_owner_provisioning_operations') IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_PROVISIONING_LEDGER_EXPECTED_ABSENT'; END IF;
END $verify$;
SQL
      cat > "$work/provisioning-ledger-excerpt.hex" <<'PROVISION_HEX'
637265617465207461626c65206966206e6f7420657869737473207075626c69632e67656e657261746f725f6f776e65725f70726f766973696f6e69
6e675f6f7065726174696f6e7320280a2020636c69656e745f6f7065726174696f6e5f69642075756964207072696d617279206b65792c0a20206163
746f725f757365725f696420626967696e74206e6f74206e756c6c207265666572656e636573207075626c69632e7573657273286964292c0a20206f
776e65725f656d61696c2074657874206e6f74206e756c6c2c0a2020726571756573745f66696e6765727072696e742074657874206e6f74206e756c
6c2c0a2020617574685f757365725f696420757569642c0a20207374617475732074657874206e6f74206e756c6c2064656661756c74202770656e64
696e672720636865636b202873746174757320696e20282770656e64696e67272c27636f6d706c657465642729292c0a202074656e616e745f696420
626967696e74207265666572656e636573207075626c69632e74656e616e7473286964292c0a20206f776e65725f757365725f696420626967696e74
207265666572656e636573207075626c69632e7573657273286964292c0a2020736974655f696420626967696e74207265666572656e636573207075
626c69632e7369746573286964292c0a2020737562736372697074696f6e5f696420626967696e74207265666572656e636573207075626c69632e74
656e616e745f737562736372697074696f6e73286964292c0a2020726573706f6e7365206a736f6e622c0a2020637265617465645f61742074696d65
7374616d70747a206e6f74206e756c6c2064656661756c74206e6f7728292c0a2020757064617465645f61742074696d657374616d70747a206e6f74
206e756c6c2064656661756c74206e6f7728290a293b0a0a63726561746520756e6971756520696e646578206966206e6f7420657869737473206765
6e657261746f725f6f776e65725f70726f766973696f6e696e675f617574685f756964780a20206f6e207075626c69632e67656e657261746f725f6f
776e65725f70726f766973696f6e696e675f6f7065726174696f6e7328617574685f757365725f6964290a2020776865726520617574685f75736572
5f6964206973206e6f74206e756c6c3b0a0a63726561746520696e646578206966206e6f74206578697374732067656e657261746f725f6f776e6572
5f70726f766973696f6e696e675f656d61696c5f6964780a20206f6e207075626c69632e67656e657261746f725f6f776e65725f70726f766973696f
6e696e675f6f7065726174696f6e73286c6f776572286f776e65725f656d61696c29293b0a0a616c746572207461626c65207075626c69632e67656e
657261746f725f6f776e65725f70726f766973696f6e696e675f6f7065726174696f6e7320656e61626c6520726f77206c6576656c20736563757269
74793b0a7265766f6b6520616c6c206f6e207461626c65207075626c69632e67656e657261746f725f6f776e65725f70726f766973696f6e696e675f
6f7065726174696f6e732066726f6d20616e6f6e2c61757468656e746963617465643b0a6772616e7420616c6c206f6e207461626c65207075626c69
632e67656e657261746f725f6f776e65725f70726f766973696f6e696e675f6f7065726174696f6e7320746f20736572766963655f726f6c653b0a0a
PROVISION_HEX
      python3 - "$work/provisioning-ledger-excerpt.hex" <<'PY' || return 2
import hashlib,pathlib,sys
source=bytes.fromhex(pathlib.Path(sys.argv[1]).read_text())
assert len(source)==1260
assert hashlib.sha256(source).hexdigest()=="a3760fb497c3ebcc0af70ada1f102559e0eeef3b0fa057bba460ad15446fbafd"
assert source.startswith(b"create table if not exists public.generator_owner_provisioning_operations (")
assert b"create or replace function" not in source.lower()
sys.stdout.buffer.write(source)
PY
      cat <<'SQL'
REVOKE ALL ON TABLE public.generator_owner_provisioning_operations FROM PUBLIC,anon,authenticated;
DO $verify$
DECLARE t regclass := 'public.generator_owner_provisioning_operations'::regclass;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_class WHERE oid=t AND relrowsecurity AND pg_get_userbyid(relowner)='postgres')
 OR NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid=t AND contype='p' AND convalidated)
 OR NOT EXISTS(SELECT 1 FROM pg_index WHERE indrelid=t AND indexrelid='public.generator_owner_provisioning_auth_uidx'::regclass AND indisunique AND indisvalid)
 OR NOT EXISTS(SELECT 1 FROM pg_index WHERE indrelid=t AND indexrelid='public.generator_owner_provisioning_email_idx'::regclass AND indisvalid)
 OR has_table_privilege('anon',t,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
 OR has_table_privilege('authenticated',t,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
 OR EXISTS(SELECT 1 FROM pg_class c CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a WHERE c.oid=t AND a.grantee=0)
 OR NOT has_table_privilege('service_role',t,'SELECT')
 OR NOT has_table_privilege('service_role',t,'INSERT')
 OR NOT has_table_privilege('service_role',t,'UPDATE')
 THEN RAISE EXCEPTION 'CB_A_PROVISIONING_LEDGER_SCHEMA_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_PROVISIONING_LEDGER_SCHEMA_CANDIDATE_PASS; full lifecycle parity unresolved';
END $verify$;
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
-- This source assumes an existing production RPC and omits its ACL.
-- Explicitly preserve the service-only boundary for a fresh recreation.
REVOKE ALL ON FUNCTION public.powerhub_admin_complete_generator_owner_provisioning(bigint,uuid,uuid,text,text,text,text,text,text,text,text,text,text,text,text,text,text,text,timestamptz,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_admin_complete_generator_owner_provisioning(bigint,uuid,uuid,text,text,text,text,text,text,text,text,text,text,text,text,text,text,text,timestamptz,integer) TO service_role;
DO $verify$
DECLARE fn regprocedure := 'public.powerhub_admin_complete_generator_owner_provisioning(bigint,uuid,uuid,text,text,text,text,text,text,text,text,text,text,text,text,text,text,text,timestamptz,integer)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND prosecdef AND pg_get_userbyid(proowner)='postgres')
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE')
 OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
 THEN RAISE EXCEPTION 'CB_A_PROVISIONING_COMPLETE_ACL_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_PROVISIONING_COMPLETE_ACL_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20261001210000_powerhub_sms_addon_and_topup_lifecycle.sql)
      # Production ledger 20260919073547: source SHA256
      # b957a96656c9ee557ebf81f98e4abcaefeeaaba6e690a0276ae1f5ef67048deb.
      # Restore only its exact subscription linkage excerpt in the disposable
      # candidate; the pinned October source owns the new lifecycle bodies.
      # Original chronology and runtime equivalence are NOT approved.
      [[ "$(git hash-object "$file")" == 8ff17311c44ffe9bb86cb87ed602d70a816ee100 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
CREATE TEMP TABLE cba_sms_table_before ON COMMIT DROP AS
 SELECT oid,relowner,relacl,relrowsecurity,relforcerowsecurity
 FROM pg_class WHERE oid='public.sms_package_requests'::regclass;
DO $verify$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.sms_package_requests'::regclass
 AND attname='subscription_id' AND NOT attisdropped)
 THEN RAISE EXCEPTION 'CB_A_SMS_SUBSCRIPTION_EXPECTED_ABSENT'; END IF;
END $verify$;
CREATE TEMP TABLE cba_sms_rpc_spec(
 sig text PRIMARY KEY,old_names text,new_names text,old_result text,new_result text,old_definer boolean
) ON COMMIT DROP;
INSERT INTO cba_sms_rpc_spec VALUES
 ('public.powerhub_admin_review_sms_package_request(bigint,bigint,text,integer,text)',
 'p_actor_user_id,p_request_id,p_status,p_approved_messages,p_note,success,tenant_id,site_id,status,approved_messages',
 'p_actor_user_id,p_request_id,p_status,p_approved_messages,p_note,success,tenant_id,site_id,status,approved_messages,replayed',
 'TABLE(success boolean, tenant_id bigint, site_id bigint, status text, approved_messages integer)',
 'TABLE(success boolean, tenant_id bigint, site_id bigint, status text, approved_messages integer, replayed boolean)',true),
 ('public.powerhub_request_sms_package(bigint,bigint,bigint,integer,text)',
 'p_tenant_id,p_site_id,p_user_id,p_requested_messages,p_note,request_id,request_status',
 'p_tenant_id,p_site_id,p_user_id,p_requested_messages,p_note,request_id,request_status,already_requested',
 'TABLE(request_id bigint, request_status text)',
 'TABLE(request_id bigint, request_status text, already_requested boolean)',false);
CREATE TEMP TABLE cba_sms_rpc_before ON COMMIT DROP AS
 SELECT s.*,p.proowner,p.proconfig,p.proacl,p.prosecdef,
 pg_get_function_result(p.oid) result_type,array_to_string(p.proargnames,',') argnames
 FROM cba_sms_rpc_spec s JOIN pg_proc p ON p.oid=to_regprocedure(s.sig);
DO $verify$
BEGIN
 IF (SELECT count(*) FROM cba_sms_rpc_before)<>2 OR EXISTS(
 SELECT 1 FROM cba_sms_rpc_before b WHERE b.argnames IS DISTINCT FROM b.old_names
 OR b.result_type IS DISTINCT FROM b.old_result OR b.prosecdef IS DISTINCT FROM b.old_definer
 OR pg_get_userbyid(b.proowner)<>'postgres'
 OR b.proconfig IS DISTINCT FROM ARRAY['search_path=public, pg_temp']::text[]
 OR NOT has_function_privilege('service_role',b.sig,'EXECUTE')
 OR has_function_privilege('anon',b.sig,'EXECUTE') OR has_function_privilege('authenticated',b.sig,'EXECUTE')
 OR EXISTS(SELECT 1 FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) a WHERE a.grantee=0))
 THEN
 RAISE NOTICE 'CB_A_SMS_RPC_PREDECESSOR_DIAGNOSTIC: %',(SELECT jsonb_agg(jsonb_build_object('sig',sig,'args',argnames,'result',result_type,'definer',prosecdef,'config',proconfig,'owner',pg_get_userbyid(proowner))) FROM cba_sms_rpc_before);
 RAISE EXCEPTION 'CB_A_SMS_RPC_PREDECESSOR_MISMATCH';
 END IF;
END $verify$;
SQL
      python3 - <<'PY' || return 2
import hashlib,sys
source=bytes.fromhex(
"616c746572207461626c65207075626c69632e736d735f7061636b6167655f72657175657374730a202061646420636f6c756d6e206966206e6f742065786973747320737562736372697074696f6e5f696420626967696e74207265666572656e636573207075626c69632e74656e616e745f737562736372697074696f6e7328696429206f6e2064656c65746520736574206e756c6c3b0a0a63726561746520696e646578206966206e6f742065786973747320736d735f7061636b6167655f72657175657374735f74656e616e745f737562736372697074696f6e5f7374617475735f6964780a20206f6e207075626c69632e736d735f7061636b6167655f7265717565737473202874656e616e745f69642c20737562736372697074696f6e5f69642c207374617475732c2072657669657765645f6174293b0a0a757064617465207075626c69632e736d735f7061636b6167655f726571756573747320720a73657420737562736372697074696f6e5f6964203d20280a202073656c6563742074732e69642066726f6d207075626c69632e74656e616e745f737562736372697074696f6e732074730a202077686572652074732e74656e616e745f6964203d20722e74656e616e745f69640a20206f726465722062792074732e637265617465645f617420646573632c2074732e696420646573630a20206c696d697420310a290a776865726520722e737562736372697074696f6e5f6964206973206e756c6c3b0a0a")
assert len(source)==553
assert hashlib.sha256(source).hexdigest()=="0a39638839aefbd15f80c20fbbb67e111d4fc830a6e7a01fb626ce2d9f1651c2"
sys.stdout.buffer.write(source)
PY
      cat <<'SQL'
-- The new source explicitly makes the owner-guarded request RPC DEFINER.
-- Recreate only the two changed OUT contracts, never cascade dependencies.
DROP FUNCTION public.powerhub_admin_review_sms_package_request(bigint,bigint,text,integer,text) RESTRICT;
DROP FUNCTION public.powerhub_request_sms_package(bigint,bigint,bigint,integer,text) RESTRICT;
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE b record; a record; fn regprocedure;
 t regclass:='public.sms_package_requests'::regclass;
 sub regclass:='public.tenant_subscriptions'::regclass;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid=t AND attname='subscription_id' AND atttypid='bigint'::regtype AND NOT attisdropped)
 OR NOT EXISTS(SELECT 1 FROM pg_constraint c WHERE c.conrelid=t AND c.confrelid=sub AND c.contype='f' AND c.confdeltype='n' AND c.convalidated
 AND c.conkey=ARRAY[(SELECT attnum FROM pg_attribute WHERE attrelid=t AND attname='subscription_id')]
 AND c.confkey=ARRAY[(SELECT attnum FROM pg_attribute WHERE attrelid=sub AND attname='id')])
 OR NOT EXISTS(SELECT 1 FROM pg_index WHERE indrelid=t AND indexrelid='public.sms_package_requests_tenant_subscription_status_idx'::regclass AND indisvalid
 AND pg_get_indexdef(indexrelid) LIKE '%(tenant_id, subscription_id, status, reviewed_at)')
 OR EXISTS(SELECT 1 FROM cba_sms_table_before tb JOIN pg_class c ON c.oid=tb.oid WHERE c.relowner IS DISTINCT FROM tb.relowner OR c.relacl IS DISTINCT FROM tb.relacl OR c.relrowsecurity IS DISTINCT FROM tb.relrowsecurity OR c.relforcerowsecurity IS DISTINCT FROM tb.relforcerowsecurity)
 THEN RAISE EXCEPTION 'CB_A_SMS_SUBSCRIPTION_LINK_MISMATCH'; END IF;
 FOR b IN SELECT * FROM cba_sms_rpc_before LOOP
  fn:=to_regprocedure(b.sig);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_SMS_RPC_MISSING: %',b.sig; END IF;
  SELECT p.proowner,p.proconfig,p.proacl,p.prosecdef,pg_get_function_result(p.oid) result_type,
  array_to_string(p.proargnames,',') argnames INTO STRICT a FROM pg_proc p WHERE p.oid=fn;
  IF a.proowner IS DISTINCT FROM b.proowner OR a.proconfig IS DISTINCT FROM b.proconfig
  OR NOT a.prosecdef OR a.argnames IS DISTINCT FROM b.new_names OR a.result_type IS DISTINCT FROM b.new_result
  OR NOT has_function_privilege('service_role',fn,'EXECUTE')
  OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
  OR EXISTS((SELECT * FROM aclexplode(coalesce(a.proacl,acldefault('f',a.proowner)))
             EXCEPT SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))))
            UNION ALL
            (SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner)))
             EXCEPT SELECT * FROM aclexplode(coalesce(a.proacl,acldefault('f',a.proowner)))))
  THEN RAISE EXCEPTION 'CB_A_SMS_RPC_TARGET_MISMATCH: %',b.sig; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_SMS_SUBSCRIPTION_LINK_AND_DUAL_RPC_CANDIDATE_PASS; runtime and historical equivalence unapproved';
END $verify$;
COMMIT;
SQL
      ;;
    20261002171000_powerhub_ai_support_knowledge_seed.sql|20261005113000_powerhub_ai_operational_knowledge.sql|20261006100000_powerhub_ai_operational_knowledge_expansion.sql)
      # Three source-pinned content seeds depend on an existing author.
      # In the empty candidate, retain and validate the exact payload, but
      # explicitly defer publishing until an authorized real actor exists.
      # Never create a synthetic account or disable the author FKs.
      case "$(basename "$file")" in
        20261002171000_powerhub_ai_support_knowledge_seed.sql)
          seed_sha=30e87fb901879e6f4ea49127a6aeb666205e6247
          seed_kind=initial; seed_count=16 ;;
        20261005113000_powerhub_ai_operational_knowledge.sql)
          seed_sha=413803223b7ead45b6551d6fb91452290dbe6db0
          seed_kind=operational; seed_count=2 ;;
        20261006100000_powerhub_ai_operational_knowledge_expansion.sql)
          seed_sha=9b888c8e084c0ecdae4caf99675c0edad961f4e8
          seed_kind=operational; seed_count=10 ;;
        *) return 2 ;;
      esac
      [[ "$(git hash-object "$file")" == "$seed_sha" ]] || return 2
      printf '%s\n' 'BEGIN;'
      python3 - "$file" "$seed_kind" <<'PY' || return 2
import pathlib,sys
source=pathlib.Path(sys.argv[1]).read_text()
kind=sys.argv[2]
if kind=="initial":
    start=source.index("with seed(")
    marker="\ninsert into public.chat_knowledge_articles("
    assert source.count(marker)==1
    print("CREATE TEMP TABLE cba_ai_seed_payload ON COMMIT DROP AS")
    print(source[start:source.index(marker)])
    print("SELECT * FROM seed;")
else:
    marker="select * from (values"
    end="\nwhere not exists (select 1 from public.chat_knowledge_articles a where a.primary_question=v.primary_question);"
    assert source.count(marker)==1 and source.count(end)==1
    print("CREATE TEMP TABLE cba_ai_seed_payload ON COMMIT DROP AS")
    print(source[source.index(marker):source.index(end)]+";")
PY
      printf "SELECT set_config('cba.seed_expected_count','%s',true),set_config('cba.seed_kind','%s',true);\n" "$seed_count" "$seed_kind"
      cat <<'SQL'
DO $verify$
DECLARE t regclass:='public.chat_knowledge_articles'::regclass;
BEGIN
 IF (SELECT count(*) FROM cba_ai_seed_payload)<>current_setting('cba.seed_expected_count')::integer
 OR (SELECT count(DISTINCT primary_question) FROM cba_ai_seed_payload)<>(SELECT count(*) FROM cba_ai_seed_payload)
 OR EXISTS(SELECT 1 FROM cba_ai_seed_payload WHERE nullif(btrim(title),'') IS NULL OR nullif(btrim(primary_question),'') IS NULL
 OR nullif(btrim(answer),'') IS NULL OR source IS DISTINCT FROM 'powerhub' OR status IS DISTINCT FROM 'published'
 OR jsonb_typeof(alternative_questions::jsonb) IS DISTINCT FROM 'array')
 OR (SELECT count(*) FROM pg_constraint c WHERE c.conrelid=t AND c.confrelid='public.users'::regclass AND c.contype='f' AND c.convalidated
 AND c.conname IN ('chat_knowledge_articles_created_by_user_id_fkey','chat_knowledge_articles_updated_by_user_id_fkey'))<>2
 THEN RAISE EXCEPTION 'CB_A_AI_SEED_PAYLOAD_OR_FK_MISMATCH'; END IF;
 -- A nonempty user catalog must use the original seed's intended author,
 -- and that author must be an active platform admin. Ambiguity fails closed.
 IF EXISTS(SELECT 1 FROM public.users) THEN
  IF current_setting('cba.seed_kind')='initial' THEN
   IF NOT EXISTS(SELECT 1 FROM (SELECT role,account_status,platform_role FROM public.users WHERE platform_role IS NOT NULL ORDER BY id LIMIT 1) u
     WHERE u.role='admin' AND u.account_status='active' AND u.platform_role IN ('platform_owner','platform_admin'))
   THEN RAISE EXCEPTION 'CB_A_AI_INITIAL_SEED_AUTHOR_NOT_APPROVED'; END IF;
  ELSE
   IF NOT EXISTS(SELECT 1 FROM public.users WHERE id=1 AND role='admin' AND account_status='active' AND platform_role IN ('platform_owner','platform_admin'))
   THEN RAISE EXCEPTION 'CB_A_AI_OPERATIONAL_SEED_AUTHOR_NOT_APPROVED'; END IF;
  END IF;
 END IF;
END $verify$;
SELECT EXISTS(SELECT 1 FROM public.users) AS cba_ai_seed_author_available \gset
SELECT set_config('cba.seed_articles_before',(SELECT count(*)::text FROM public.chat_knowledge_articles),true);
\if :cba_ai_seed_author_available
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
BEGIN
 IF EXISTS(SELECT 1 FROM cba_ai_seed_payload p WHERE NOT EXISTS(SELECT 1 FROM public.chat_knowledge_articles a WHERE a.primary_question=p.primary_question))
 THEN RAISE EXCEPTION 'CB_A_AI_SEED_ARTICLES_MISSING'; END IF;
 RAISE NOTICE 'PR359_CBA_AI_SEED_SOURCE_EXECUTED_CANDIDATE_ONLY rows=%',(SELECT count(*) FROM cba_ai_seed_payload);
END $verify$;
\else
DO $verify$
BEGIN
 IF EXISTS(SELECT 1 FROM public.users)
 OR (SELECT count(*) FROM public.chat_knowledge_articles)<>current_setting('cba.seed_articles_before')::bigint
 THEN RAISE EXCEPTION 'CB_A_AI_SEED_DEFERRAL_UNSAFE'; END IF;
 RAISE NOTICE 'PR359_CBA_AI_SEED_DATA_DEFERRED rows=%; real author bootstrap and seed acceptance REQUIRED',(SELECT count(*) FROM cba_ai_seed_payload);
END $verify$;
\endif
COMMIT;
SQL
      ;;
    20261004114500_powerhub_ai_search_actor_context.sql)
      # The pinned source DROPs its old three-argument overload and then
      # REVOKEs from that deleted identity. Move only the obsolete REVOKE
      # before the DROP, preserve the actor-aware function and fail closed.
      [[ "$(git hash-object "$file")" == 2f5afff2ded248cc58e0648a8be9ff9ae616c030 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
CREATE TEMP TABLE cba_ai_search_before ON COMMIT DROP AS
 SELECT proowner,proacl,proconfig,prosecdef,provolatile,proretset,prorettype,
 pg_get_function_result(oid) result_type,array_to_string(proargnames,',') argnames
 FROM pg_proc WHERE oid=to_regprocedure('public.chat_ai_search_knowledge(text,text,integer)');
DO $verify$
DECLARE fn regprocedure:=to_regprocedure('public.chat_ai_search_knowledge(text,text,integer)');
BEGIN
 IF fn IS NULL OR to_regprocedure('public.chat_ai_search_knowledge(text,text,integer,bigint,uuid)') IS NOT NULL
 OR NOT EXISTS(SELECT 1 FROM cba_ai_search_before b
 WHERE b.prosecdef AND b.provolatile='s' AND b.proretset
 AND pg_get_userbyid(b.proowner)='postgres' AND b.proconfig=ARRAY['search_path=""']::text[]
 AND b.argnames='p_query,p_category,p_limit,article_id,title,primary_question,alternative_questions,answer,category,linked_route,related_operation,score')
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR EXISTS(SELECT 1 FROM cba_ai_search_before b CROSS JOIN LATERAL aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) acl WHERE acl.grantee=0)
 THEN RAISE EXCEPTION 'CB_A_AI_SEARCH_PREDECESSOR_MISMATCH'; END IF;
END $verify$;
SQL
      python3 - "$file" <<'PY' || return 2
import pathlib,sys
s=pathlib.Path(sys.argv[1]).read_text()
drop="drop function if exists public.chat_ai_search_knowledge(text,text,integer);"
revoke="revoke all on function public.chat_ai_search_knowledge(text,text,integer) from public,anon,authenticated;"
old=drop+"\n"+revoke
assert s.count(old)==1 and s.rstrip().endswith(old)
new=revoke+"\n"+"drop function public.chat_ai_search_knowledge(text,text,integer) RESTRICT;"
print(s.replace(old,new))
PY
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure:=to_regprocedure('public.chat_ai_search_knowledge(text,text,integer,bigint,uuid)');
BEGIN
 IF to_regprocedure('public.chat_ai_search_knowledge(text,text,integer)') IS NOT NULL OR fn IS NULL
 OR NOT EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN cba_ai_search_before b WHERE p.oid=fn
 AND p.proowner=b.proowner AND p.proconfig=b.proconfig AND p.prosecdef=b.prosecdef
 AND p.provolatile=b.provolatile AND p.proretset=b.proretset AND p.prorettype=b.prorettype
 AND p.pronargdefaults=4
 AND pg_get_function_result(p.oid)=b.result_type
 AND array_to_string(p.proargnames,',')='p_query,p_category,p_limit,p_tenant_id,p_user_id,article_id,title,primary_question,alternative_questions,answer,category,linked_route,related_operation,score'
 AND NOT EXISTS((SELECT * FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) EXCEPT SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))))
 UNION ALL (SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) EXCEPT SELECT * FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))))))
 OR NOT has_function_privilege('service_role',fn,'EXECUTE') OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_AI_SEARCH_ACTOR_CONTRACT_MISMATCH'; END IF;
 -- Exercise a denied call; it must fail before reading any knowledge.
 BEGIN
  PERFORM * FROM public.chat_ai_search_knowledge('probe',NULL,1,NULL,NULL);
  RAISE EXCEPTION 'CB_A_AI_SEARCH_MISSING_ACTOR_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM <> 'UNAUTHORIZED' THEN RAISE; END IF;
 END;
 RAISE NOTICE 'PR359_CBA_AI_SEARCH_ACTOR_RESTRICT_CANDIDATE_PASS; full runtime acceptance unresolved';
END $verify$;
COMMIT;
SQL
      ;;
    20261005160000_chat_receipts_for_message.sql)
      # The original UUID-to-bigint predicate cannot compile. Do not repair it
      # by broadening tenant or platform access. Use the later exact, stricter
      # recipient-privacy body as a candidate-only chronology adjustment.
      # Preserve the October signature and explicit browser/service grants.
      [[ "$(git hash-object "$file")" == 282291544fb65e4ad96fcca8fb713e49dbc40bad ]] || return 2
      privacy_file=supabase/migrations/20261105130000_powerhub_chat_receipt_recipient_privacy.sql
      [[ "$(git hash-object "$privacy_file")" == 481f016f72dce343fb8dcff05c9d55e1ece7e12f ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
DO $verify$
BEGIN
 IF to_regprocedure('private.chat_current_user_id()') IS NULL
 OR to_regprocedure('private.chat_can_access_conversation(bigint)') IS NULL
 OR to_regprocedure('private.powerhub_has_platform_capability(text)') IS NULL
 OR NOT EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.chat_messages'::regclass AND attname='visibility' AND NOT attisdropped)
 THEN RAISE EXCEPTION 'CB_A_CHAT_RECEIPT_PRIVACY_PREREQUISITE_MISSING'; END IF;
END $verify$;
SQL
      python3 - "$file" "$privacy_file" <<'PY' || return 2
import pathlib,sys
old,new=(pathlib.Path(p).read_text() for p in sys.argv[1:])
start="CREATE OR REPLACE FUNCTION public.chat_receipts_for_message(p_message_id bigint)"
end="$function$;"
assert new.count(start)==1 and old.count("auth.uid()::bigint")==2
body=new[new.index(start):].split(end,1)[0]+end
assert "private.chat_can_access_conversation(c.id)" in body
assert "u.auth_user_id=auth.uid()" in body
assert "m.visibility = 'internal'" in body
assert "r.user_id = private.chat_current_user_id()" in body
assert "m.sender_user_id = private.chat_current_user_id()" in body
assert "auth.uid()::bigint" not in body
assert "c.tenant_id = m.tenant_id" in body
assert "manageSupportChat" in body
assert old.count(end)==1
print(body)
print(old.split(end,1)[1])
PY
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure:='public.chat_receipts_for_message(bigint)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND prosecdef AND proretset
 AND prorettype='public.chat_message_receipts'::regtype AND pg_get_userbyid(proowner)='postgres'
 AND proconfig=ARRAY['search_path=""']::text[])
 OR NOT has_function_privilege('authenticated',fn,'EXECUTE')
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE')
 OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) acl WHERE p.oid=fn AND acl.grantee=0)
 THEN RAISE EXCEPTION 'CB_A_CHAT_RECEIPT_PRIVACY_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_CHAT_RECEIPT_PRIVACY_CANDIDATE_PASS; later body used, behavioral equivalence unapproved';
END $verify$;
COMMIT;
SQL
      ;;
    20261006153000_powerhub_subaccount_archive_and_payment_rpc_reconciliation.sql)
      # September 171940 predecessor is INVOKER with three OUT columns.
      # The pinned October migration adds archive/replay columns and an
      # explicit service-only DEFINER boundary. Recreate only this identity.
      [[ "$(git hash-object "$file")" == bc844524eddeb4bd4603cda5e10c0350064b3230 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
CREATE TEMP TABLE cba_staff_status_before ON COMMIT DROP AS
 SELECT proowner,proconfig,proacl,prosecdef,
 pg_get_function_result(oid) result_type,array_to_string(proargnames,',') argnames
 FROM pg_proc WHERE oid=to_regprocedure('public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamptz,timestamptz,boolean)');
DO $verify$
DECLARE fn regprocedure:=to_regprocedure('public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamptz,timestamptz,boolean)');
BEGIN
 IF fn IS NULL OR NOT EXISTS(SELECT 1 FROM cba_staff_status_before b
 WHERE NOT b.prosecdef AND pg_get_userbyid(b.proowner)='postgres' AND b.proconfig=ARRAY['search_path=public, pg_temp']::text[]
 AND b.result_type='TABLE(profile_id bigint, is_active boolean, suspension_ends_at timestamp with time zone)'
 AND b.argnames='p_tenant_id,p_site_id,p_actor_user_id,p_profile_id,p_operation,p_suspension_started_at,p_suspension_ends_at,p_is_active,profile_id,is_active,suspension_ends_at')
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR EXISTS(SELECT 1 FROM cba_staff_status_before b CROSS JOIN LATERAL aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) acl WHERE acl.grantee=0)
 THEN
 RAISE NOTICE 'CB_A_STAFF_STATUS_PREDECESSOR_DIAGNOSTIC: %',(SELECT jsonb_agg(jsonb_build_object('result',result_type,'args',argnames,'definer',prosecdef,'config',proconfig)) FROM cba_staff_status_before);
 RAISE EXCEPTION 'CB_A_STAFF_STATUS_PREDECESSOR_MISMATCH';
 END IF;
END $verify$;
DROP FUNCTION public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamptz,timestamptz,boolean) RESTRICT;
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure:='public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamptz,timestamptz,boolean)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN cba_staff_status_before b WHERE p.oid=fn
 AND p.proowner=b.proowner AND p.proconfig=b.proconfig AND p.prosecdef
 AND pg_get_function_result(p.oid)='TABLE(profile_id bigint, is_active boolean, suspension_ends_at timestamp with time zone, archived_at timestamp with time zone, replayed boolean)'
 AND array_to_string(p.proargnames,',')=b.argnames||',archived_at,replayed'
 AND NOT EXISTS((SELECT * FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) EXCEPT SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))))
 UNION ALL (SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) EXCEPT SELECT * FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))))))
 OR NOT has_function_privilege('service_role',fn,'EXECUTE') OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_STAFF_STATUS_TARGET_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_STAFF_STATUS_ARCHIVE_REPLAY_CANDIDATE_PASS; runtime acceptance unresolved';
END $verify$;
COMMIT;
SQL
      ;;
    20260926123000_powerhub_upgrade_review_hardening.sql)
      [[ "$(git hash-object "$file")" == ae9100ff76d479576e3d7bab98a416b5b22d6e48 ]] || return 2
      emit_dated_contract_replacement 'public.powerhub_admin_review_subscription_upgrade_request(bigint,bigint,text,text)' \
        'TABLE(success boolean, package_code text)' 'TABLE(success boolean, package_code text, replayed boolean)' \
        'p_actor_user_id,p_request_id,p_decision,p_note,success,package_code' \
        'p_actor_user_id,p_request_id,p_decision,p_note,success,package_code,replayed' "$file";;
    20260922100000_powerhub_unified_feature_controls.sql)
      # Original CASE with two untyped NULL branches resolves to text, unlike
      # the integer UNION column. Preserve source bytes; type only that value.
      [[ "$(git hash-object "$file")" == 29cf82291362eddb86291c6875ff672947115710 ]] || return 2
      printf '%s\n' 'BEGIN;'
      python3 - "$file" <<'PY'
import pathlib, sys
source=pathlib.Path(sys.argv[1]).read_text()
old="case when coalesce(p->>'logoPolicy','not_included')='addon' then null else null end"
assert source.count(old)==1, "CB_A_FEATURE_UNION_SOURCE_MISMATCH"
print(source.replace(old,"null::integer"))
PY
      cat <<'SQL'
DO $verify$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.package_feature_policies'::regclass AND attname='default_limit' AND atttypid='integer'::regtype AND NOT attisdropped)
    OR EXISTS(SELECT 1 FROM public.package_feature_policies WHERE feature_key='subscriber_portal_logo' AND default_limit IS NOT NULL)
    OR NOT EXISTS(SELECT 1 FROM public.feature_catalog WHERE feature_key='subscriber_portal_logo')
 THEN RAISE EXCEPTION 'CB_A_FEATURE_UNION_CANDIDATE_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_FEATURE_UNION_TYPED_NULL_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20260920180000_platform_announcements_scheduler.sql)
      # Preserve the original migration bytes. The genuine scheduler records the
      # job, but the local worker remains globally disabled throughout replay.
      printf '%s\n' 'BEGIN;'
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
BEGIN
 IF current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
    OR (SELECT count(*) FROM cron.job WHERE jobname='powerhub-platform-announcements-publish')<>1
    OR NOT EXISTS(SELECT 1 FROM cron.job WHERE jobname='powerhub-platform-announcements-publish'
         AND schedule='* * * * *' AND btrim(command)='select public.powerhub_publish_due_platform_announcements();'
         AND username='postgres' AND database=current_database() AND active)
    OR NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=to_regprocedure('public.powerhub_publish_due_platform_announcements()')
         AND prosecdef AND pg_get_userbyid(proowner)='postgres'
         AND proconfig=ARRAY['search_path=public, pg_temp'])
 THEN RAISE EXCEPTION 'CB_A_CRON_ANNOUNCEMENT_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_CRON_ANNOUNCEMENT_METADATA_CANDIDATE_PASS; no job execution claimed';
END $verify$;
COMMIT;
SQL
      ;;
    *) cat "$file"; printf '\n';;
  esac
}

applied=0
deferred_seed_files=0
for filename in "${dated[@]}"; do
  file="supabase/migrations/$filename"
  echo "CB_A_DATED_CANDIDATE_APPLY $((applied+1))/${#dated[@]} $filename $(git hash-object "$file")"
  if [[ "$filename" == 20260920180000_platform_announcements_scheduler.sql ]]; then
    prepare_candidate_cron
  fi
  if [[ "$cron_candidate_ready" == true ]]; then
    cron_jobs_disabled || { echo 'CB_A_CRON_WORKER_NOT_DISABLED_BEFORE_MIGRATION' >&2; exit 1; }
  fi
  # A fresh session for each migration prevents leaked session settings from
  # influencing later files. ON_ERROR_STOP is retained; no skip-on-error.
  if ! emit_dated_file "$file" |
    sql -qAt -f - > "$work/dated-current.log" 2>&1; then
    cat "$work/dated-current.log" >&2
    echo "CB_A_DATED_CANDIDATE_BLOCKED applied=$applied next=$filename" >&2
    # Strict acceptance remains stopped. A separate read/rollback diagnostic
    # looks ahead without accepting, skipping or committing any migration.
    if [[ "$cron_candidate_ready" == true ]] && cron_jobs_disabled; then
      node scripts/pr359-cba-dated-lookahead.mjs "$source" "$applied" ||
        echo 'CB_A_LOOKAHEAD_DIAGNOSTIC_FAILED_NON_AUTHORIZING' >&2
    fi
    exit 1
  fi
  cat "$work/dated-current.log"
  if grep -q 'PR359_CBA_AI_SEED_DATA_DEFERRED' "$work/dated-current.log"; then
    deferred_seed_files=$((deferred_seed_files+1))
    echo "CB_A_DATED_CANDIDATE_DATA_DEBT files=$deferred_seed_files latest=$filename"
  fi
  if [[ "$cron_candidate_ready" == true ]]; then
    cron_jobs_disabled || { echo 'CB_A_CRON_WORKER_NOT_DISABLED_AFTER_MIGRATION' >&2; exit 1; }
  fi
  applied=$((applied+1))
done
[[ "$applied" == "${#dated[@]}" ]]
echo PR359_CBA_DATED_LEXICAL_CANDIDATE_EXECUTION_PASS
echo "CB_A_DATED_CANDIDATE_DEFERRED_SEED_FILES=$deferred_seed_files; SEED_DATA_ACCEPTANCE=FALSE"
# The lexical execution alone cannot approve duplicate ordering, object
# provenance, complete schema parity or the actual runtime contracts.
sql -At -F '|' < supabase/tests/pr359_cba_writer_catalog_preflight.sql
# Report current legacy trigger attachment separately from candidate success.
sql -qAt <<'SQL'
SELECT 'CB_A_LEGACY_HELPER_TRIGGER_PARITY='||
 CASE WHEN EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.tenant_subscriptions'::regclass
       AND tgname='trg_powerhub_trial_duration' AND tgfoid=to_regprocedure('public.powerhub_apply_trial_duration()') AND tgenabled='O')
       AND EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.tenant_subscriptions'::regclass
       AND tgname='trg_powerhub_owner_subscription_main_site' AND tgfoid=to_regprocedure('public.powerhub_ensure_owner_main_site()') AND tgenabled='O')
 THEN 'PRESENT_NOT_APPROVED' ELSE 'UNRESOLVED' END;
SQL
bash scripts/pr359-cba-compose-local.sh historical-candidate "$source"

echo 'HISTORICAL_REPLAY_ACCEPTANCE=FALSE; FULL_SCHEMA_ACCEPTANCE=FALSE; CB_A_FINAL_APPROVED=FALSE'
"
assert prefix.count(ambiguous)==1
prefix=prefix.replace(ambiguous,qualified)
# Preserve the preceding service-only invoker boundary instead of promoting
# this writer to SECURITY DEFINER. Other historical functions stay unchanged.
marker="create or replace function public.powerhub_request_subscription_upgrade("
before,writer=prefix.split(marker)
assert writer.count("security definer")==1
writer=writer.replace("security definer","security invoker",1)
sys.stdout.write(before+marker+writer)
PY
      cat <<'SQL'
-- The source omits ACL for its new trigger function; close default PUBLIC.
REVOKE ALL ON FUNCTION public.powerhub_validate_tenant_package() FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_validate_tenant_package() TO service_role;
DO $verify$
DECLARE fn regprocedure;
BEGIN
 FOREACH fn IN ARRAY ARRAY[
  'public.powerhub_catalog_package(text)'::regprocedure,
  'public.powerhub_validate_package_code(text)'::regprocedure,
  'public.powerhub_validate_tenant_package()'::regprocedure,
  'public.powerhub_sync_catalog_feature_policies()'::regprocedure,
  'public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text)'::regprocedure
 ] LOOP
  IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND prosecdef=(fn<>'public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text)'::regprocedure) AND pg_get_userbyid(proowner)='postgres')
     OR NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
  THEN RAISE EXCEPTION 'CB_A_DYNAMIC_CATALOG_ACL_MISMATCH: %',fn; END IF;
 END LOOP;
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid='public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text)'::regprocedure
       AND pg_get_function_result(oid)='TABLE(request_id bigint, requested_plan text, already_requested boolean)'
       AND array_to_string(proargnames,',')='p_tenant_id,p_site_id,p_user_id,p_requested_plan,request_id,requested_plan,already_requested')
 THEN RAISE EXCEPTION 'CB_A_DYNAMIC_CATALOG_UPGRADE_TARGET_MISMATCH'; END IF;
 IF NOT EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.platform_settings'::regclass AND tgname='trg_powerhub_sync_catalog_feature_policies' AND tgfoid='public.powerhub_sync_catalog_feature_policies()'::regprocedure AND tgenabled='O')
 THEN RAISE EXCEPTION 'CB_A_DYNAMIC_CATALOG_TRIGGER_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_DYNAMIC_CATALOG_DUPLICATE_TAIL_CANDIDATE_PASS; historical equivalence unapproved';
END $verify$;
COMMIT;
SQL
      ;;
    20260928200000_revoke_public_helper_execute.sql)
      # Restore only the missing pure scheduling helper from the earlier
      # 20260923125220 Production migration ledger, not its superseded
      # invoice queue trigger or its notification data updates.
      [[ "$(git hash-object "$file")" == a6ded2b13688c795a9923717f0fcdfd969f279c9 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
DO $verify$
BEGIN
 IF to_regprocedure('public.powerhub_next_invoice_sms_run(timestamptz,text,text,timestamptz)') IS NOT NULL
    OR to_regprocedure('public.powerhub_sync_sms_lease()') IS NULL
    OR to_regprocedure('public.powerhub_touch_platform_announcement()') IS NULL
 THEN RAISE EXCEPTION 'CB_A_SMS_HELPER_SOURCE_STATE_MISMATCH'; END IF;
END $verify$;
SQL
      cat > "$work/invoice-sms-ledger-source.hex" <<'LEDGER_HEX'
0a616c746572207461626c65207075626c69632e74656e616e745f6d6573736167696e675f636f6e66696775726174696f6e730a202061646420636f
6c756d6e206966206e6f742065786973747320696e766f6963655f736d735f64656c69766572795f6d6f64652074657874206e6f74206e756c6c2064
656661756c742027696d6d656469617465272c0a202061646420636f6c756d6e206966206e6f742065786973747320696e766f6963655f736d735f63
79636c6520746578742c0a202061646420636f6c756d6e206966206e6f742065786973747320696e766f6963655f736d735f62617463685f616e6368
6f725f61742074696d657374616d70747a3b0a0a616c746572207461626c65207075626c69632e74656e616e745f6d6573736167696e675f636f6e66
696775726174696f6e730a202064726f7020636f6e73747261696e74206966206578697374732074656e616e745f6d6573736167696e675f636f6e66
696775726174696f6e735f696e766f6963655f736d735f64656c69766572795f6d6f64655f636865636b2c0a202064726f7020636f6e73747261696e
74206966206578697374732074656e616e745f6d6573736167696e675f636f6e66696775726174696f6e735f696e766f6963655f736d735f6379636c
655f636865636b3b0a0a616c746572207461626c65207075626c69632e74656e616e745f6d6573736167696e675f636f6e66696775726174696f6e73
0a202061646420636f6e73747261696e742074656e616e745f6d6573736167696e675f636f6e66696775726174696f6e735f696e766f6963655f736d
735f64656c69766572795f6d6f64655f636865636b0a2020636865636b2028696e766f6963655f736d735f64656c69766572795f6d6f646520696e20
2827696d6d656469617465272c27626174636865642729292c0a202061646420636f6e73747261696e742074656e616e745f6d6573736167696e675f
636f6e66696775726174696f6e735f696e766f6963655f736d735f6379636c655f636865636b0a2020636865636b2028696e766f6963655f736d735f
6379636c65206973206e756c6c206f7220696e766f6963655f736d735f6379636c6520696e202827375f64617973272c2731305f64617973272c2731
355f64617973272c276d6f6e74686c792729293b0a0a616c746572207461626c65207075626c69632e6e6f74696669636174696f6e5f6d6573736167
65730a202061646420636f6c756d6e206966206e6f7420657869737473207363686564756c65645f61742074696d657374616d70747a3b0a0a757064
617465207075626c69632e6e6f74696669636174696f6e5f6d657373616765730a736574207363686564756c65645f6174203d20636f616c65736365
287363686564756c65645f61742c20637265617465645f6174290a7768657265207363686564756c65645f6174206973206e756c6c3b0a0a616c7465
72207461626c65207075626c69632e6e6f74696669636174696f6e5f6d657373616765730a2020616c74657220636f6c756d6e207363686564756c65
645f6174207365742064656661756c74206e6f7728292c0a2020616c74657220636f6c756d6e207363686564756c65645f617420736574206e6f7420
6e756c6c3b0a0a63726561746520696e646578206966206e6f7420657869737473206e6f74696669636174696f6e5f6d657373616765735f736d735f
6475655f71756575655f6964780a20206f6e207075626c69632e6e6f74696669636174696f6e5f6d65737361676573202874656e616e745f69642c20
7374617475732c207363686564756c65645f61742c20637265617465645f6174290a20207768657265206368616e6e656c203d2027736d732720616e
64206576656e745f74797065203d2027696e766f6963655f6973737565642720616e6420737461747573203d202770656e64696e67273b0a0a637265
617465206f72207265706c6163652066756e6374696f6e207075626c69632e706f7765726875625f6e6578745f696e766f6963655f736d735f72756e
280a2020705f6e6f772074696d657374616d70747a2c0a2020705f6d6f646520746578742c0a2020705f6379636c6520746578742c0a2020705f616e
63686f722074696d657374616d70747a0a290a72657475726e732074696d657374616d70747a0a6c616e677561676520706c706773716c0a696d6d75
7461626c650a736574207365617263685f70617468203d207075626c69632c2070675f74656d700a6173202466756e6374696f6e240a6465636c6172
650a2020765f6e6f775f6c6f63616c2074696d657374616d703b0a2020765f616e63686f725f6c6f63616c2074696d657374616d703b0a2020765f63
616e6469646174655f6c6f63616c2074696d657374616d703b0a2020765f6379636c655f6461797320696e74656765723b0a2020765f6379636c6573
20696e74656765723b0a2020765f616e63686f725f6461746520646174653b0a2020765f6d6f6e74687320696e74656765723b0a2020765f74617267
65745f6d6f6e74685f737461727420646174653b0a2020765f7461726765745f6c6173745f64617920696e74656765723b0a2020765f746172676574
5f64617920696e74656765723b0a626567696e0a2020696620636f616c6573636528705f6d6f64652c2027696d6d6564696174652729203d2027696d
6d65646961746527207468656e0a2020202072657475726e20705f6e6f773b0a2020656e642069663b0a0a2020696620705f616e63686f7220697320
6e756c6c207468656e0a20202020726169736520657863657074696f6e2027494e564f4943455f534d535f42415443485f414e43484f525f52455155
49524544273b0a2020656e642069663b0a0a2020765f6e6f775f6c6f63616c203a3d20705f6e6f772061742074696d65207a6f6e652027417369612f
47617a61273b0a2020765f616e63686f725f6c6f63616c203a3d20705f616e63686f722061742074696d65207a6f6e652027417369612f47617a6127
3b0a0a2020696620765f616e63686f725f6c6f63616c203e20765f6e6f775f6c6f63616c207468656e0a2020202072657475726e20705f616e63686f
723b0a2020656e642069663b0a0a2020696620705f6379636c6520696e202827375f64617973272c2731305f64617973272c2731355f646179732729
207468656e0a20202020765f6379636c655f64617973203a3d206361736520705f6379636c650a2020202020207768656e2027375f64617973272074
68656e20370a2020202020207768656e202731305f6461797327207468656e2031300a202020202020656c73652031350a20202020656e643b0a0a20
202020765f6379636c6573203a3d20666c6f6f7228657874726163742865706f63682066726f6d2028765f6e6f775f6c6f63616c202d20765f616e63
686f725f6c6f63616c2929202f2028765f6379636c655f64617973202a20383634303029293a3a696e7465676572202b20313b0a20202020765f6361
6e6469646174655f6c6f63616c203a3d20765f616e63686f725f6c6f63616c202b206d616b655f696e74657276616c2864617973203d3e20765f6379
636c6573202a20765f6379636c655f64617973293b0a2020202072657475726e20765f63616e6469646174655f6c6f63616c2061742074696d65207a
6f6e652027417369612f47617a61273b0a2020656e642069663b0a0a2020696620705f6379636c65203d20276d6f6e74686c7927207468656e0a2020
2020765f616e63686f725f64617465203a3d20765f616e63686f725f6c6f63616c3a3a646174653b0a20202020765f6d6f6e746873203a3d20280a20
2020202020286578747261637428796561722066726f6d20765f6e6f775f6c6f63616c293a3a696e7465676572202d20657874726163742879656172
2066726f6d20765f616e63686f725f6c6f63616c293a3a696e746567657229202a2031320a2020202020202b2065787472616374286d6f6e74682066
726f6d20765f6e6f775f6c6f63616c293a3a696e7465676572202d2065787472616374286d6f6e74682066726f6d20765f616e63686f725f6c6f6361
6c293a3a696e74656765720a20202020293b0a0a20202020765f7461726765745f6d6f6e74685f7374617274203a3d2028765f616e63686f725f6461
7465202b206d616b655f696e74657276616c286d6f6e746873203d3e20677265617465737428765f6d6f6e7468732c20302929293a3a646174653b0a
20202020765f7461726765745f6d6f6e74685f7374617274203a3d20646174655f7472756e6328276d6f6e7468272c20765f7461726765745f6d6f6e
74685f7374617274293a3a646174653b0a20202020765f7461726765745f6c6173745f646179203a3d2065787472616374286461792066726f6d2028
765f7461726765745f6d6f6e74685f7374617274202b20696e74657276616c202731206d6f6e7468202d2031206461792729293a3a696e7465676572
3b0a20202020765f7461726765745f646179203a3d206c656173742865787472616374286461792066726f6d20765f616e63686f725f64617465293a
3a696e74656765722c20765f7461726765745f6c6173745f646179293b0a20202020765f63616e6469646174655f6c6f63616c203a3d2028765f7461
726765745f6d6f6e74685f7374617274202b2028765f7461726765745f646179202d203129293a3a64617465202b20765f616e63686f725f6c6f6361
6c3a3a74696d653b0a0a20202020696620765f63616e6469646174655f6c6f63616c203c3d20765f6e6f775f6c6f63616c207468656e0a2020202020
20765f7461726765745f6d6f6e74685f7374617274203a3d2028765f7461726765745f6d6f6e74685f7374617274202b20696e74657276616c202731
206d6f6e746827293a3a646174653b0a202020202020765f7461726765745f6c6173745f646179203a3d2065787472616374286461792066726f6d20
28765f7461726765745f6d6f6e74685f7374617274202b20696e74657276616c202731206d6f6e7468202d2031206461792729293a3a696e74656765
723b0a202020202020765f7461726765745f646179203a3d206c656173742865787472616374286461792066726f6d20765f616e63686f725f646174
65293a3a696e74656765722c20765f7461726765745f6c6173745f646179293b0a202020202020765f63616e6469646174655f6c6f63616c203a3d20
28765f7461726765745f6d6f6e74685f7374617274202b2028765f7461726765745f646179202d203129293a3a64617465202b20765f616e63686f72
5f6c6f63616c3a3a74696d653b0a20202020656e642069663b0a0a2020202072657475726e20765f63616e6469646174655f6c6f63616c2061742074
696d65207a6f6e652027417369612f47617a61273b0a2020656e642069663b0a0a2020726169736520657863657074696f6e2027494e564f4943455f
534d535f42415443485f4359434c455f494e56414c4944273b0a656e643b0a2466756e6374696f6e243b0a0a637265617465206f72207265706c6163
652066756e6374696f6e207075626c69632e706f7765726875625f71756575655f696e766f6963655f736d735f61667465725f697373756528290a72
657475726e7320747269676765720a6c616e677561676520706c706773716c0a736574207365617263685f70617468203d207075626c69632c207067
5f74656d700a6173202466756e6374696f6e240a6465636c6172650a2020765f73756273637269626572207075626c69632e73756273637269626572
7325726f77747970653b0a2020765f74656d706c61746520746578743b0a2020765f736d735f656e61626c656420626f6f6c65616e203a3d2066616c
73653b0a2020765f6175746f5f656e61626c656420626f6f6c65616e203a3d2066616c73653b0a2020765f64656c69766572795f6d6f646520746578
74203a3d2027696d6d656469617465273b0a2020765f6379636c6520746578743b0a2020765f616e63686f722074696d657374616d70747a3b0a2020
765f7363686564756c65645f61742074696d657374616d70747a3b0a2020765f72656e64657265645f7465787420746578743b0a626567696e0a2020
706572666f726d2070675f61647669736f72795f786163745f6c6f636b286e65772e6964293b0a0a202073656c656374202a0a20202020696e746f20
765f737562736372696265720a202066726f6d207075626c69632e73756273637269626572730a20207768657265206964203d206e65772e73756273
6372696265725f69640a20202020616e642074656e616e745f6964203d206e65772e74656e616e745f69640a20202020616e6420736974655f696420
3d206e65772e736974655f69643b0a0a20206966206e6f7420666f756e64207468656e0a2020202072657475726e206e65773b0a2020656e64206966
3b0a0a202073656c6563742069735f656e61626c656420616e6420636f616c65736365282876616c75652d3e3e27736d73456e61626c656427293a3a
626f6f6c65616e2c2074727565290a20202020696e746f20765f736d735f656e61626c65640a202066726f6d207075626c69632e706c6174666f726d
5f73657474696e67730a202077686572652073657474696e675f6b6579203d2027696e766f6963655f64656c69766572795f6368616e6e656c73273b
0a0a2020696620636f616c6573636528765f736d735f656e61626c65642c2066616c736529206973206e6f742074727565207468656e0a2020202072
657475726e206e65773b0a2020656e642069663b0a0a202073656c6563740a2020202069735f61637469766520616e64206175746f5f73656e645f61
667465725f617070726f76616c2c0a20202020636f616c6573636528696e766f6963655f736d735f64656c69766572795f6d6f64652c2027696d6d65
646961746527292c0a20202020696e766f6963655f736d735f6379636c652c0a20202020696e766f6963655f736d735f62617463685f616e63686f72
5f61740a2020696e746f20765f6175746f5f656e61626c65642c20765f64656c69766572795f6d6f64652c20765f6379636c652c20765f616e63686f
720a202066726f6d207075626c69632e74656e616e745f6d6573736167696e675f636f6e66696775726174696f6e730a202077686572652074656e61
6e745f6964203d206e65772e74656e616e745f69640a20202020616e64206368616e6e656c203d2027736d73270a20206c696d697420313b0a0a2020
696620636f616c6573636528765f6175746f5f656e61626c65642c2066616c736529206973206e6f742074727565207468656e0a2020202072657475
726e206e65773b0a2020656e642069663b0a0a202073656c65637420626f64790a20202020696e746f20765f74656d706c6174650a202066726f6d20
7075626c69632e74656e616e745f696e766f6963655f6d6573736167655f74656d706c617465730a202077686572652074656e616e745f6964203d20
6e65772e74656e616e745f69640a20202020616e64206368616e6e656c203d2027736d73270a20202020616e64206576656e745f74797065203d2027
696e766f6963655f697373756564270a20202020616e642069735f616374697665203d20747275650a20206f7264657220627920757064617465645f
617420646573630a20206c696d697420313b0a0a2020765f72656e64657265645f74657874203a3d20636f616c65736365280a20202020765f74656d
706c6174652c0a2020202027506f7765724875623a207b7b737562736372696265725f6e616d657d7dd88c20d981d8a7d8aad988d8b1d8aad983207b
7b696e766f6963655f6e6f7d7d20d984d984d981d8aad8b1d8a9207b7b62696c6c696e675f706572696f647d7d20d8a8d982d98ad985d8a9207b7b74
6f74616c5f616d6f756e747d7d2e20d8a7d984d8a7d8b3d8aad8add982d8a7d9823a207b7b6475655f646174657d7d2e270a2020293b0a0a2020765f
72656e64657265645f74657874203a3d207265706c61636528765f72656e64657265645f746578742c20277b7b737562736372696265725f6e616d65
7d7d272c20636f616c6573636528765f737562736372696265722e66756c6c5f6e616d652c20272729293b0a2020765f72656e64657265645f746578
74203a3d207265706c61636528765f72656e64657265645f746578742c20277b7b696e766f6963655f6e6f7d7d272c206e65772e696e766f6963655f
6e6f293b0a2020765f72656e64657265645f74657874203a3d207265706c61636528765f72656e64657265645f746578742c20277b7b62696c6c696e
675f706572696f647d7d272c206e65772e62696c6c696e675f706572696f64293b0a2020765f72656e64657265645f74657874203a3d207265706c61
636528765f72656e64657265645f746578742c20277b7b746f74616c5f616d6f756e747d7d272c206e65772e746f74616c5f616d6f756e743a3a7465
7874293b0a2020765f72656e64657265645f74657874203a3d207265706c61636528765f72656e64657265645f746578742c20277b7b6475655f6461
74657d7d272c20746f5f63686172286e65772e6475655f646174652061742074696d65207a6f6e652027417369612f47617a61272c2027595959592d
4d4d2d44442729293b0a0a2020765f7363686564756c65645f6174203a3d207075626c69632e706f7765726875625f6e6578745f696e766f6963655f
736d735f72756e286e6f7728292c20765f64656c69766572795f6d6f64652c20765f6379636c652c20765f616e63686f72293b0a0a2020696e736572
7420696e746f207075626c69632e6e6f74696669636174696f6e5f6d65737361676573280a2020202074656e616e745f69642c20696e766f6963655f
69642c20737562736372696265725f69642c206368616e6e656c2c206576656e745f747970652c20726563697069656e742c207374617475732c2073
63686564756c65645f61742c207061796c6f61640a2020290a202076616c75657320280a202020206e65772e74656e616e745f69642c0a202020206e
65772e69642c0a202020206e65772e737562736372696265725f69642c0a2020202027736d73272c0a2020202027696e766f6963655f697373756564
272c0a20202020636f616c6573636528765f737562736372696265722e70686f6e652c202727292c0a202020202770656e64696e67272c0a20202020
765f7363686564756c65645f61742c0a202020206a736f6e625f6275696c645f6f626a656374280a20202020202027696e766f6963654e6f272c206e
65772e696e766f6963655f6e6f2c0a2020202020202762696c6c696e67506572696f64272c206e65772e62696c6c696e675f706572696f642c0a2020
2020202027746f74616c416d6f756e74272c206e65772e746f74616c5f616d6f756e742c0a2020202020202772656e646572656454657874272c2076
5f72656e64657265645f746578742c0a202020202020277175657565644279272c2027696e766f6963655f6973737565272c0a202020202020276465
6c69766572794d6f6465272c20765f64656c69766572795f6d6f64652c0a202020202020276379636c65272c20765f6379636c652c0a202020202020
276261746368416e63686f724174272c20765f616e63686f720a20202020290a2020290a20206f6e20636f6e666c696374202874656e616e745f6964
2c20696e766f6963655f69642c206368616e6e656c2c206576656e745f74797065290a20202020776865726520696e766f6963655f6964206973206e
6f74206e756c6c20616e64206368616e6e656c203d2027736d732720616e64206576656e745f74797065203d2027696e766f6963655f697373756564
270a20202020646f206e6f7468696e673b0a0a202072657475726e206e65773b0a656e643b0a2466756e6374696f6e243b0a0a2d2d204b6565702065
78697374696e672071756575656420696e766f696365206d6573736167657320616c69676e6564207768656e20746865206f776e6572206368616e67
65732074686520626174636820706f6c6963792e0a757064617465207075626c69632e6e6f74696669636174696f6e5f6d65737361676573206e0a73
6574207363686564756c65645f6174203d207075626c69632e706f7765726875625f6e6578745f696e766f6963655f736d735f72756e280a20206e6f
7728292c0a2020636f616c6573636528632e696e766f6963655f736d735f64656c69766572795f6d6f64652c2027696d6d65646961746527292c0a20
20632e696e766f6963655f736d735f6379636c652c0a2020632e696e766f6963655f736d735f62617463685f616e63686f725f61740a290a66726f6d
207075626c69632e74656e616e745f6d6573736167696e675f636f6e66696775726174696f6e7320630a776865726520632e74656e616e745f696420
3d206e2e74656e616e745f69640a2020616e6420632e6368616e6e656c203d2027736d73270a2020616e64206e2e6368616e6e656c203d2027736d73
270a2020616e64206e2e6576656e745f74797065203d2027696e766f6963655f697373756564270a2020616e64206e2e737461747573203d20277065
6e64696e67270a2020616e6420636f616c65736365286e2e7061796c6f61642d3e3e277175657565644279272c20272729203d2027696e766f696365
5f6973737565270a2020616e6420632e69735f616374697665203d20747275650a2020616e6420632e6175746f5f73656e645f61667465725f617070
726f76616c203d20747275653b0a
LEDGER_HEX
      python3 - "$work/invoice-sms-ledger-source.hex" <<'PY' || return 2
import hashlib,pathlib,sys
source=bytes.fromhex(pathlib.Path(sys.argv[1]).read_text())
assert len(source)==7934
assert hashlib.sha256(source).hexdigest()=="8f44f43a66daf772c814cc570f8e59d9f4a961cfca975a4e549256da5d3b8343"
marker=b"create or replace function public.powerhub_next_invoice_sms_run("
end=b"\n$function$;"
assert source.count(marker)==1
start=source.index(marker)
definition=source[start:source.index(end,start)+len(end)]
assert b"immutable" in definition and b"at time zone 'Asia/Gaza'" in definition
assert b"create or replace function public.powerhub_queue_invoice_sms_after_issue" not in definition
sys.stdout.buffer.write(definition+b"\n")
PY
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure;
BEGIN
 FOREACH fn IN ARRAY ARRAY[
  'public.powerhub_next_invoice_sms_run(timestamptz,text,text,timestamptz)'::regprocedure,
  'public.powerhub_sync_sms_lease()'::regprocedure,
  'public.powerhub_touch_platform_announcement()'::regprocedure
 ] LOOP
  IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND NOT prosecdef AND pg_get_userbyid(proowner)='postgres')
     OR NOT has_function_privilege('service_role',fn,'EXECUTE')
     OR has_function_privilege('anon',fn,'EXECUTE')
     OR has_function_privilege('authenticated',fn,'EXECUTE')
     OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
  THEN RAISE EXCEPTION 'CB_A_SMS_HELPER_ACL_MISMATCH: %',fn; END IF;
 END LOOP;
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid='public.powerhub_next_invoice_sms_run(timestamptz,text,text,timestamptz)'::regprocedure AND provolatile='i' AND prorettype='timestamptz'::regtype)
    OR public.powerhub_next_invoice_sms_run('2026-01-01 10:00+02','immediate',NULL,NULL) IS DISTINCT FROM '2026-01-01 10:00+02'::timestamptz
    OR public.powerhub_next_invoice_sms_run('2026-01-01 10:00+02','batched','7_days','2026-01-01 10:00+02') IS DISTINCT FROM '2026-01-08 10:00+02'::timestamptz
    OR public.powerhub_next_invoice_sms_run('2026-01-31 10:00+02','batched','monthly','2026-01-31 10:00+02') IS DISTINCT FROM '2026-02-28 10:00+02'::timestamptz
 THEN RAISE EXCEPTION 'CB_A_SMS_SCHEDULE_BEHAVIOR_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_INVOICE_SMS_LEDGER_HELPER_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20261001191000_powerhub_dynamic_package_lifecycle_bridge.sql)
      # The preceding candidate has p_code and requested_plan contracts.
      # This pinned bridge renames both helper inputs and the upgrade RPC
      # input/OUT field. Recreate only these identities; retain owner,
      # effective ACL, search_path and security mode. RESTRICT is mandatory.
      [[ "$(git hash-object "$file")" == be123a7041df60e81462d390b9a71254ace15d31 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
CREATE TEMP TABLE cba_bridge_specs(
 sig text PRIMARY KEY, old_names text NOT NULL, new_names text NOT NULL,
 old_result text NOT NULL, new_result text NOT NULL, definer boolean NOT NULL
) ON COMMIT DROP;
INSERT INTO cba_bridge_specs VALUES
 ('public.powerhub_catalog_package(text)','p_code','p_package_code','jsonb','jsonb',true),
 ('public.powerhub_validate_package_code(text)','p_code','p_package_code','boolean','boolean',true),
 ('public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text)',
  'p_tenant_id,p_site_id,p_user_id,p_requested_plan,request_id,requested_plan,already_requested',
  'p_tenant_id,p_site_id,p_user_id,p_requested_package_code,request_id,requested_package_code,already_requested',
  'TABLE(request_id bigint, requested_plan text, already_requested boolean)',
  'TABLE(request_id bigint, requested_package_code text, already_requested boolean)',false);
CREATE TEMP TABLE cba_bridge_before ON COMMIT DROP AS
 SELECT s.*,p.proowner,p.proconfig,p.proacl,p.prosecdef,
   pg_get_function_result(p.oid) result_type,array_to_string(p.proargnames,',') argnames
 FROM cba_bridge_specs s JOIN pg_proc p ON p.oid=to_regprocedure(s.sig);
DO $verify$
BEGIN
 IF (SELECT count(*) FROM cba_bridge_before)<>3 OR EXISTS(
 SELECT 1 FROM cba_bridge_before b WHERE b.argnames IS DISTINCT FROM b.old_names
 OR b.result_type IS DISTINCT FROM b.old_result OR b.prosecdef IS DISTINCT FROM b.definer
 OR pg_get_userbyid(b.proowner)<>'postgres'
 OR b.proconfig IS DISTINCT FROM ARRAY['search_path=public, pg_temp']::text[]
 OR NOT has_function_privilege('service_role',b.sig,'EXECUTE')
 OR has_function_privilege('anon',b.sig,'EXECUTE') OR has_function_privilege('authenticated',b.sig,'EXECUTE')
 OR EXISTS(SELECT 1 FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) a WHERE a.grantee=0)
 ) THEN RAISE EXCEPTION 'CB_A_DYNAMIC_BRIDGE_PREDECESSOR_MISMATCH'; END IF;
END $verify$;
DROP FUNCTION public.powerhub_request_subscription_upgrade(bigint,bigint,bigint,text) RESTRICT;
DROP FUNCTION public.powerhub_validate_package_code(text) RESTRICT;
DROP FUNCTION public.powerhub_catalog_package(text) RESTRICT;
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE b record; a record; fn regprocedure;
BEGIN
 FOR b IN SELECT * FROM cba_bridge_before LOOP
  fn:=to_regprocedure(b.sig);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_DYNAMIC_BRIDGE_FUNCTION_MISSING: %',b.sig; END IF;
  SELECT p.proowner,p.proconfig,p.proacl,p.prosecdef,pg_get_function_result(p.oid) result_type,
   array_to_string(p.proargnames,',') argnames INTO STRICT a FROM pg_proc p WHERE p.oid=fn;
  IF a.proowner IS DISTINCT FROM b.proowner OR a.proconfig IS DISTINCT FROM b.proconfig
   OR a.prosecdef IS DISTINCT FROM b.definer OR a.argnames IS DISTINCT FROM b.new_names
   OR a.result_type IS DISTINCT FROM b.new_result
   OR NOT has_function_privilege('service_role',fn,'EXECUTE')
   OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
   OR EXISTS((SELECT * FROM aclexplode(coalesce(a.proacl,acldefault('f',a.proowner)))
              EXCEPT SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))))
             UNION ALL
             (SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner)))
              EXCEPT SELECT * FROM aclexplode(coalesce(a.proacl,acldefault('f',a.proowner)))))
  THEN RAISE EXCEPTION 'CB_A_DYNAMIC_BRIDGE_TARGET_MISMATCH: %',b.sig; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_DYNAMIC_BRIDGE_TRIPLE_RESTRICT_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20261001193000_powerhub_catalog_driven_legacy_guard_cleanup.sql)
      # Restore the exact table/index/RLS excerpt of Production ledger
      # 20260919125658 (full source SHA256 ce2eabea14b2024de0684e3a2d87b95b37667c59014d32287c19ba9a2740e89b).
      # No old owner lifecycle functions or data are replayed. Apply the
      # explicit service-only boundary from the intervening 20260927114000.
      [[ "$(git hash-object "$file")" == 995b66fc2034cc7bab46306198d2dd5941f843ca ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
DO $verify$
BEGIN
 IF to_regclass('public.generator_owner_provisioning_operations') IS NOT NULL
 THEN RAISE EXCEPTION 'CB_A_PROVISIONING_LEDGER_EXPECTED_ABSENT'; END IF;
END $verify$;
SQL
      cat > "$work/provisioning-ledger-excerpt.hex" <<'PROVISION_HEX'
637265617465207461626c65206966206e6f7420657869737473207075626c69632e67656e657261746f725f6f776e65725f70726f766973696f6e69
6e675f6f7065726174696f6e7320280a2020636c69656e745f6f7065726174696f6e5f69642075756964207072696d617279206b65792c0a20206163
746f725f757365725f696420626967696e74206e6f74206e756c6c207265666572656e636573207075626c69632e7573657273286964292c0a20206f
776e65725f656d61696c2074657874206e6f74206e756c6c2c0a2020726571756573745f66696e6765727072696e742074657874206e6f74206e756c
6c2c0a2020617574685f757365725f696420757569642c0a20207374617475732074657874206e6f74206e756c6c2064656661756c74202770656e64
696e672720636865636b202873746174757320696e20282770656e64696e67272c27636f6d706c657465642729292c0a202074656e616e745f696420
626967696e74207265666572656e636573207075626c69632e74656e616e7473286964292c0a20206f776e65725f757365725f696420626967696e74
207265666572656e636573207075626c69632e7573657273286964292c0a2020736974655f696420626967696e74207265666572656e636573207075
626c69632e7369746573286964292c0a2020737562736372697074696f6e5f696420626967696e74207265666572656e636573207075626c69632e74
656e616e745f737562736372697074696f6e73286964292c0a2020726573706f6e7365206a736f6e622c0a2020637265617465645f61742074696d65
7374616d70747a206e6f74206e756c6c2064656661756c74206e6f7728292c0a2020757064617465645f61742074696d657374616d70747a206e6f74
206e756c6c2064656661756c74206e6f7728290a293b0a0a63726561746520756e6971756520696e646578206966206e6f7420657869737473206765
6e657261746f725f6f776e65725f70726f766973696f6e696e675f617574685f756964780a20206f6e207075626c69632e67656e657261746f725f6f
776e65725f70726f766973696f6e696e675f6f7065726174696f6e7328617574685f757365725f6964290a2020776865726520617574685f75736572
5f6964206973206e6f74206e756c6c3b0a0a63726561746520696e646578206966206e6f74206578697374732067656e657261746f725f6f776e6572
5f70726f766973696f6e696e675f656d61696c5f6964780a20206f6e207075626c69632e67656e657261746f725f6f776e65725f70726f766973696f
6e696e675f6f7065726174696f6e73286c6f776572286f776e65725f656d61696c29293b0a0a616c746572207461626c65207075626c69632e67656e
657261746f725f6f776e65725f70726f766973696f6e696e675f6f7065726174696f6e7320656e61626c6520726f77206c6576656c20736563757269
74793b0a7265766f6b6520616c6c206f6e207461626c65207075626c69632e67656e657261746f725f6f776e65725f70726f766973696f6e696e675f
6f7065726174696f6e732066726f6d20616e6f6e2c61757468656e746963617465643b0a6772616e7420616c6c206f6e207461626c65207075626c69
632e67656e657261746f725f6f776e65725f70726f766973696f6e696e675f6f7065726174696f6e7320746f20736572766963655f726f6c653b0a0a
PROVISION_HEX
      python3 - "$work/provisioning-ledger-excerpt.hex" <<'PY' || return 2
import hashlib,pathlib,sys
source=bytes.fromhex(pathlib.Path(sys.argv[1]).read_text())
assert len(source)==1260
assert hashlib.sha256(source).hexdigest()=="a3760fb497c3ebcc0af70ada1f102559e0eeef3b0fa057bba460ad15446fbafd"
assert source.startswith(b"create table if not exists public.generator_owner_provisioning_operations (")
assert b"create or replace function" not in source.lower()
sys.stdout.buffer.write(source)
PY
      cat <<'SQL'
REVOKE ALL ON TABLE public.generator_owner_provisioning_operations FROM PUBLIC,anon,authenticated;
DO $verify$
DECLARE t regclass := 'public.generator_owner_provisioning_operations'::regclass;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_class WHERE oid=t AND relrowsecurity AND pg_get_userbyid(relowner)='postgres')
 OR NOT EXISTS(SELECT 1 FROM pg_constraint WHERE conrelid=t AND contype='p' AND convalidated)
 OR NOT EXISTS(SELECT 1 FROM pg_index WHERE indrelid=t AND indexrelid='public.generator_owner_provisioning_auth_uidx'::regclass AND indisunique AND indisvalid)
 OR NOT EXISTS(SELECT 1 FROM pg_index WHERE indrelid=t AND indexrelid='public.generator_owner_provisioning_email_idx'::regclass AND indisvalid)
 OR has_table_privilege('anon',t,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
 OR has_table_privilege('authenticated',t,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
 OR EXISTS(SELECT 1 FROM pg_class c CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a WHERE c.oid=t AND a.grantee=0)
 OR NOT has_table_privilege('service_role',t,'SELECT')
 OR NOT has_table_privilege('service_role',t,'INSERT')
 OR NOT has_table_privilege('service_role',t,'UPDATE')
 THEN RAISE EXCEPTION 'CB_A_PROVISIONING_LEDGER_SCHEMA_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_PROVISIONING_LEDGER_SCHEMA_CANDIDATE_PASS; full lifecycle parity unresolved';
END $verify$;
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
-- This source assumes an existing production RPC and omits its ACL.
-- Explicitly preserve the service-only boundary for a fresh recreation.
REVOKE ALL ON FUNCTION public.powerhub_admin_complete_generator_owner_provisioning(bigint,uuid,uuid,text,text,text,text,text,text,text,text,text,text,text,text,text,text,text,timestamptz,integer) FROM PUBLIC,anon,authenticated;
GRANT EXECUTE ON FUNCTION public.powerhub_admin_complete_generator_owner_provisioning(bigint,uuid,uuid,text,text,text,text,text,text,text,text,text,text,text,text,text,text,text,timestamptz,integer) TO service_role;
DO $verify$
DECLARE fn regprocedure := 'public.powerhub_admin_complete_generator_owner_provisioning(bigint,uuid,uuid,text,text,text,text,text,text,text,text,text,text,text,text,text,text,text,timestamptz,integer)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND prosecdef AND pg_get_userbyid(proowner)='postgres')
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE')
 OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a WHERE p.oid=fn AND a.grantee=0)
 THEN RAISE EXCEPTION 'CB_A_PROVISIONING_COMPLETE_ACL_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_PROVISIONING_COMPLETE_ACL_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20261001210000_powerhub_sms_addon_and_topup_lifecycle.sql)
      # Production ledger 20260919073547: source SHA256
      # b957a96656c9ee557ebf81f98e4abcaefeeaaba6e690a0276ae1f5ef67048deb.
      # Restore only its exact subscription linkage excerpt in the disposable
      # candidate; the pinned October source owns the new lifecycle bodies.
      # Original chronology and runtime equivalence are NOT approved.
      [[ "$(git hash-object "$file")" == 8ff17311c44ffe9bb86cb87ed602d70a816ee100 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
CREATE TEMP TABLE cba_sms_table_before ON COMMIT DROP AS
 SELECT oid,relowner,relacl,relrowsecurity,relforcerowsecurity
 FROM pg_class WHERE oid='public.sms_package_requests'::regclass;
DO $verify$
BEGIN
 IF EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.sms_package_requests'::regclass
 AND attname='subscription_id' AND NOT attisdropped)
 THEN RAISE EXCEPTION 'CB_A_SMS_SUBSCRIPTION_EXPECTED_ABSENT'; END IF;
END $verify$;
CREATE TEMP TABLE cba_sms_rpc_spec(
 sig text PRIMARY KEY,old_names text,new_names text,old_result text,new_result text,old_definer boolean
) ON COMMIT DROP;
INSERT INTO cba_sms_rpc_spec VALUES
 ('public.powerhub_admin_review_sms_package_request(bigint,bigint,text,integer,text)',
 'p_actor_user_id,p_request_id,p_status,p_approved_messages,p_note,success,tenant_id,site_id,status,approved_messages',
 'p_actor_user_id,p_request_id,p_status,p_approved_messages,p_note,success,tenant_id,site_id,status,approved_messages,replayed',
 'TABLE(success boolean, tenant_id bigint, site_id bigint, status text, approved_messages integer)',
 'TABLE(success boolean, tenant_id bigint, site_id bigint, status text, approved_messages integer, replayed boolean)',true),
 ('public.powerhub_request_sms_package(bigint,bigint,bigint,integer,text)',
 'p_tenant_id,p_site_id,p_user_id,p_requested_messages,p_note,request_id,request_status',
 'p_tenant_id,p_site_id,p_user_id,p_requested_messages,p_note,request_id,request_status,already_requested',
 'TABLE(request_id bigint, request_status text)',
 'TABLE(request_id bigint, request_status text, already_requested boolean)',false);
CREATE TEMP TABLE cba_sms_rpc_before ON COMMIT DROP AS
 SELECT s.*,p.proowner,p.proconfig,p.proacl,p.prosecdef,
 pg_get_function_result(p.oid) result_type,array_to_string(p.proargnames,',') argnames
 FROM cba_sms_rpc_spec s JOIN pg_proc p ON p.oid=to_regprocedure(s.sig);
DO $verify$
BEGIN
 IF (SELECT count(*) FROM cba_sms_rpc_before)<>2 OR EXISTS(
 SELECT 1 FROM cba_sms_rpc_before b WHERE b.argnames IS DISTINCT FROM b.old_names
 OR b.result_type IS DISTINCT FROM b.old_result OR b.prosecdef IS DISTINCT FROM b.old_definer
 OR pg_get_userbyid(b.proowner)<>'postgres'
 OR b.proconfig IS DISTINCT FROM ARRAY['search_path=public, pg_temp']::text[]
 OR NOT has_function_privilege('service_role',b.sig,'EXECUTE')
 OR has_function_privilege('anon',b.sig,'EXECUTE') OR has_function_privilege('authenticated',b.sig,'EXECUTE')
 OR EXISTS(SELECT 1 FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) a WHERE a.grantee=0))
 THEN
 RAISE NOTICE 'CB_A_SMS_RPC_PREDECESSOR_DIAGNOSTIC: %',(SELECT jsonb_agg(jsonb_build_object('sig',sig,'args',argnames,'result',result_type,'definer',prosecdef,'config',proconfig,'owner',pg_get_userbyid(proowner))) FROM cba_sms_rpc_before);
 RAISE EXCEPTION 'CB_A_SMS_RPC_PREDECESSOR_MISMATCH';
 END IF;
END $verify$;
SQL
      python3 - <<'PY' || return 2
import hashlib,sys
source=bytes.fromhex(
"616c746572207461626c65207075626c69632e736d735f7061636b6167655f72657175657374730a202061646420636f6c756d6e206966206e6f742065786973747320737562736372697074696f6e5f696420626967696e74207265666572656e636573207075626c69632e74656e616e745f737562736372697074696f6e7328696429206f6e2064656c65746520736574206e756c6c3b0a0a63726561746520696e646578206966206e6f742065786973747320736d735f7061636b6167655f72657175657374735f74656e616e745f737562736372697074696f6e5f7374617475735f6964780a20206f6e207075626c69632e736d735f7061636b6167655f7265717565737473202874656e616e745f69642c20737562736372697074696f6e5f69642c207374617475732c2072657669657765645f6174293b0a0a757064617465207075626c69632e736d735f7061636b6167655f726571756573747320720a73657420737562736372697074696f6e5f6964203d20280a202073656c6563742074732e69642066726f6d207075626c69632e74656e616e745f737562736372697074696f6e732074730a202077686572652074732e74656e616e745f6964203d20722e74656e616e745f69640a20206f726465722062792074732e637265617465645f617420646573632c2074732e696420646573630a20206c696d697420310a290a776865726520722e737562736372697074696f6e5f6964206973206e756c6c3b0a0a")
assert len(source)==553
assert hashlib.sha256(source).hexdigest()=="0a39638839aefbd15f80c20fbbb67e111d4fc830a6e7a01fb626ce2d9f1651c2"
sys.stdout.buffer.write(source)
PY
      cat <<'SQL'
-- The new source explicitly makes the owner-guarded request RPC DEFINER.
-- Recreate only the two changed OUT contracts, never cascade dependencies.
DROP FUNCTION public.powerhub_admin_review_sms_package_request(bigint,bigint,text,integer,text) RESTRICT;
DROP FUNCTION public.powerhub_request_sms_package(bigint,bigint,bigint,integer,text) RESTRICT;
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE b record; a record; fn regprocedure;
 t regclass:='public.sms_package_requests'::regclass;
 sub regclass:='public.tenant_subscriptions'::regclass;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid=t AND attname='subscription_id' AND atttypid='bigint'::regtype AND NOT attisdropped)
 OR NOT EXISTS(SELECT 1 FROM pg_constraint c WHERE c.conrelid=t AND c.confrelid=sub AND c.contype='f' AND c.confdeltype='n' AND c.convalidated
 AND c.conkey=ARRAY[(SELECT attnum FROM pg_attribute WHERE attrelid=t AND attname='subscription_id')]
 AND c.confkey=ARRAY[(SELECT attnum FROM pg_attribute WHERE attrelid=sub AND attname='id')])
 OR NOT EXISTS(SELECT 1 FROM pg_index WHERE indrelid=t AND indexrelid='public.sms_package_requests_tenant_subscription_status_idx'::regclass AND indisvalid
 AND pg_get_indexdef(indexrelid) LIKE '%(tenant_id, subscription_id, status, reviewed_at)')
 OR EXISTS(SELECT 1 FROM cba_sms_table_before tb JOIN pg_class c ON c.oid=tb.oid WHERE c.relowner IS DISTINCT FROM tb.relowner OR c.relacl IS DISTINCT FROM tb.relacl OR c.relrowsecurity IS DISTINCT FROM tb.relrowsecurity OR c.relforcerowsecurity IS DISTINCT FROM tb.relforcerowsecurity)
 THEN RAISE EXCEPTION 'CB_A_SMS_SUBSCRIPTION_LINK_MISMATCH'; END IF;
 FOR b IN SELECT * FROM cba_sms_rpc_before LOOP
  fn:=to_regprocedure(b.sig);
  IF fn IS NULL THEN RAISE EXCEPTION 'CB_A_SMS_RPC_MISSING: %',b.sig; END IF;
  SELECT p.proowner,p.proconfig,p.proacl,p.prosecdef,pg_get_function_result(p.oid) result_type,
  array_to_string(p.proargnames,',') argnames INTO STRICT a FROM pg_proc p WHERE p.oid=fn;
  IF a.proowner IS DISTINCT FROM b.proowner OR a.proconfig IS DISTINCT FROM b.proconfig
  OR NOT a.prosecdef OR a.argnames IS DISTINCT FROM b.new_names OR a.result_type IS DISTINCT FROM b.new_result
  OR NOT has_function_privilege('service_role',fn,'EXECUTE')
  OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
  OR EXISTS((SELECT * FROM aclexplode(coalesce(a.proacl,acldefault('f',a.proowner)))
             EXCEPT SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))))
            UNION ALL
            (SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner)))
             EXCEPT SELECT * FROM aclexplode(coalesce(a.proacl,acldefault('f',a.proowner)))))
  THEN RAISE EXCEPTION 'CB_A_SMS_RPC_TARGET_MISMATCH: %',b.sig; END IF;
 END LOOP;
 RAISE NOTICE 'PR359_CBA_SMS_SUBSCRIPTION_LINK_AND_DUAL_RPC_CANDIDATE_PASS; runtime and historical equivalence unapproved';
END $verify$;
COMMIT;
SQL
      ;;
    20261002171000_powerhub_ai_support_knowledge_seed.sql|20261005113000_powerhub_ai_operational_knowledge.sql|20261006100000_powerhub_ai_operational_knowledge_expansion.sql)
      # Three source-pinned content seeds depend on an existing author.
      # In the empty candidate, retain and validate the exact payload, but
      # explicitly defer publishing until an authorized real actor exists.
      # Never create a synthetic account or disable the author FKs.
      case "$(basename "$file")" in
        20261002171000_powerhub_ai_support_knowledge_seed.sql)
          seed_sha=30e87fb901879e6f4ea49127a6aeb666205e6247
          seed_kind=initial; seed_count=16 ;;
        20261005113000_powerhub_ai_operational_knowledge.sql)
          seed_sha=413803223b7ead45b6551d6fb91452290dbe6db0
          seed_kind=operational; seed_count=2 ;;
        20261006100000_powerhub_ai_operational_knowledge_expansion.sql)
          seed_sha=9b888c8e084c0ecdae4caf99675c0edad961f4e8
          seed_kind=operational; seed_count=10 ;;
        *) return 2 ;;
      esac
      [[ "$(git hash-object "$file")" == "$seed_sha" ]] || return 2
      printf '%s\n' 'BEGIN;'
      python3 - "$file" "$seed_kind" <<'PY' || return 2
import pathlib,sys
source=pathlib.Path(sys.argv[1]).read_text()
kind=sys.argv[2]
if kind=="initial":
    start=source.index("with seed(")
    marker="\ninsert into public.chat_knowledge_articles("
    assert source.count(marker)==1
    print("CREATE TEMP TABLE cba_ai_seed_payload ON COMMIT DROP AS")
    print(source[start:source.index(marker)])
    print("SELECT * FROM seed;")
else:
    marker="select * from (values"
    end="\nwhere not exists (select 1 from public.chat_knowledge_articles a where a.primary_question=v.primary_question);"
    assert source.count(marker)==1 and source.count(end)==1
    print("CREATE TEMP TABLE cba_ai_seed_payload ON COMMIT DROP AS")
    print(source[source.index(marker):source.index(end)]+";")
PY
      printf "SELECT set_config('cba.seed_expected_count','%s',true),set_config('cba.seed_kind','%s',true);\n" "$seed_count" "$seed_kind"
      cat <<'SQL'
DO $verify$
DECLARE t regclass:='public.chat_knowledge_articles'::regclass;
BEGIN
 IF (SELECT count(*) FROM cba_ai_seed_payload)<>current_setting('cba.seed_expected_count')::integer
 OR (SELECT count(DISTINCT primary_question) FROM cba_ai_seed_payload)<>(SELECT count(*) FROM cba_ai_seed_payload)
 OR EXISTS(SELECT 1 FROM cba_ai_seed_payload WHERE nullif(btrim(title),'') IS NULL OR nullif(btrim(primary_question),'') IS NULL
 OR nullif(btrim(answer),'') IS NULL OR source IS DISTINCT FROM 'powerhub' OR status IS DISTINCT FROM 'published'
 OR jsonb_typeof(alternative_questions::jsonb) IS DISTINCT FROM 'array')
 OR (SELECT count(*) FROM pg_constraint c WHERE c.conrelid=t AND c.confrelid='public.users'::regclass AND c.contype='f' AND c.convalidated
 AND c.conname IN ('chat_knowledge_articles_created_by_user_id_fkey','chat_knowledge_articles_updated_by_user_id_fkey'))<>2
 THEN RAISE EXCEPTION 'CB_A_AI_SEED_PAYLOAD_OR_FK_MISMATCH'; END IF;
 -- A nonempty user catalog must use the original seed's intended author,
 -- and that author must be an active platform admin. Ambiguity fails closed.
 IF EXISTS(SELECT 1 FROM public.users) THEN
  IF current_setting('cba.seed_kind')='initial' THEN
   IF NOT EXISTS(SELECT 1 FROM (SELECT role,account_status,platform_role FROM public.users WHERE platform_role IS NOT NULL ORDER BY id LIMIT 1) u
     WHERE u.role='admin' AND u.account_status='active' AND u.platform_role IN ('platform_owner','platform_admin'))
   THEN RAISE EXCEPTION 'CB_A_AI_INITIAL_SEED_AUTHOR_NOT_APPROVED'; END IF;
  ELSE
   IF NOT EXISTS(SELECT 1 FROM public.users WHERE id=1 AND role='admin' AND account_status='active' AND platform_role IN ('platform_owner','platform_admin'))
   THEN RAISE EXCEPTION 'CB_A_AI_OPERATIONAL_SEED_AUTHOR_NOT_APPROVED'; END IF;
  END IF;
 END IF;
END $verify$;
SELECT EXISTS(SELECT 1 FROM public.users) AS cba_ai_seed_author_available \gset
SELECT set_config('cba.seed_articles_before',(SELECT count(*)::text FROM public.chat_knowledge_articles),true);
\if :cba_ai_seed_author_available
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
BEGIN
 IF EXISTS(SELECT 1 FROM cba_ai_seed_payload p WHERE NOT EXISTS(SELECT 1 FROM public.chat_knowledge_articles a WHERE a.primary_question=p.primary_question))
 THEN RAISE EXCEPTION 'CB_A_AI_SEED_ARTICLES_MISSING'; END IF;
 RAISE NOTICE 'PR359_CBA_AI_SEED_SOURCE_EXECUTED_CANDIDATE_ONLY rows=%',(SELECT count(*) FROM cba_ai_seed_payload);
END $verify$;
\else
DO $verify$
BEGIN
 IF EXISTS(SELECT 1 FROM public.users)
 OR (SELECT count(*) FROM public.chat_knowledge_articles)<>current_setting('cba.seed_articles_before')::bigint
 THEN RAISE EXCEPTION 'CB_A_AI_SEED_DEFERRAL_UNSAFE'; END IF;
 RAISE NOTICE 'PR359_CBA_AI_SEED_DATA_DEFERRED rows=%; real author bootstrap and seed acceptance REQUIRED',(SELECT count(*) FROM cba_ai_seed_payload);
END $verify$;
\endif
COMMIT;
SQL
      ;;
    20261004114500_powerhub_ai_search_actor_context.sql)
      # The pinned source DROPs its old three-argument overload and then
      # REVOKEs from that deleted identity. Move only the obsolete REVOKE
      # before the DROP, preserve the actor-aware function and fail closed.
      [[ "$(git hash-object "$file")" == 2f5afff2ded248cc58e0648a8be9ff9ae616c030 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
CREATE TEMP TABLE cba_ai_search_before ON COMMIT DROP AS
 SELECT proowner,proacl,proconfig,prosecdef,provolatile,proretset,prorettype,
 pg_get_function_result(oid) result_type,array_to_string(proargnames,',') argnames
 FROM pg_proc WHERE oid=to_regprocedure('public.chat_ai_search_knowledge(text,text,integer)');
DO $verify$
DECLARE fn regprocedure:=to_regprocedure('public.chat_ai_search_knowledge(text,text,integer)');
BEGIN
 IF fn IS NULL OR to_regprocedure('public.chat_ai_search_knowledge(text,text,integer,bigint,uuid)') IS NOT NULL
 OR NOT EXISTS(SELECT 1 FROM cba_ai_search_before b
 WHERE b.prosecdef AND b.provolatile='s' AND b.proretset
 AND pg_get_userbyid(b.proowner)='postgres' AND b.proconfig=ARRAY['search_path=""']::text[]
 AND b.argnames='p_query,p_category,p_limit,article_id,title,primary_question,alternative_questions,answer,category,linked_route,related_operation,score')
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR EXISTS(SELECT 1 FROM cba_ai_search_before b CROSS JOIN LATERAL aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) acl WHERE acl.grantee=0)
 THEN RAISE EXCEPTION 'CB_A_AI_SEARCH_PREDECESSOR_MISMATCH'; END IF;
END $verify$;
SQL
      python3 - "$file" <<'PY' || return 2
import pathlib,sys
s=pathlib.Path(sys.argv[1]).read_text()
drop="drop function if exists public.chat_ai_search_knowledge(text,text,integer);"
revoke="revoke all on function public.chat_ai_search_knowledge(text,text,integer) from public,anon,authenticated;"
old=drop+"\n"+revoke
assert s.count(old)==1 and s.rstrip().endswith(old)
new=revoke+"\n"+"drop function public.chat_ai_search_knowledge(text,text,integer) RESTRICT;"
print(s.replace(old,new))
PY
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure:=to_regprocedure('public.chat_ai_search_knowledge(text,text,integer,bigint,uuid)');
BEGIN
 IF to_regprocedure('public.chat_ai_search_knowledge(text,text,integer)') IS NOT NULL OR fn IS NULL
 OR NOT EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN cba_ai_search_before b WHERE p.oid=fn
 AND p.proowner=b.proowner AND p.proconfig=b.proconfig AND p.prosecdef=b.prosecdef
 AND p.provolatile=b.provolatile AND p.proretset=b.proretset AND p.prorettype=b.prorettype
 AND p.pronargdefaults=4
 AND pg_get_function_result(p.oid)=b.result_type
 AND array_to_string(p.proargnames,',')='p_query,p_category,p_limit,p_tenant_id,p_user_id,article_id,title,primary_question,alternative_questions,answer,category,linked_route,related_operation,score'
 AND NOT EXISTS((SELECT * FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) EXCEPT SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))))
 UNION ALL (SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) EXCEPT SELECT * FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))))))
 OR NOT has_function_privilege('service_role',fn,'EXECUTE') OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_AI_SEARCH_ACTOR_CONTRACT_MISMATCH'; END IF;
 -- Exercise a denied call; it must fail before reading any knowledge.
 BEGIN
  PERFORM * FROM public.chat_ai_search_knowledge('probe',NULL,1,NULL,NULL);
  RAISE EXCEPTION 'CB_A_AI_SEARCH_MISSING_ACTOR_ACCEPTED';
 EXCEPTION WHEN raise_exception THEN
  IF SQLERRM <> 'UNAUTHORIZED' THEN RAISE; END IF;
 END;
 RAISE NOTICE 'PR359_CBA_AI_SEARCH_ACTOR_RESTRICT_CANDIDATE_PASS; full runtime acceptance unresolved';
END $verify$;
COMMIT;
SQL
      ;;
    20261005160000_chat_receipts_for_message.sql)
      # The original UUID-to-bigint predicate cannot compile. Do not repair it
      # by broadening tenant or platform access. Use the later exact, stricter
      # recipient-privacy body as a candidate-only chronology adjustment.
      # Preserve the October signature and explicit browser/service grants.
      [[ "$(git hash-object "$file")" == 282291544fb65e4ad96fcca8fb713e49dbc40bad ]] || return 2
      privacy_file=supabase/migrations/20261105130000_powerhub_chat_receipt_recipient_privacy.sql
      [[ "$(git hash-object "$privacy_file")" == 481f016f72dce343fb8dcff05c9d55e1ece7e12f ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
DO $verify$
BEGIN
 IF to_regprocedure('private.chat_current_user_id()') IS NULL
 OR to_regprocedure('private.chat_can_access_conversation(bigint)') IS NULL
 OR to_regprocedure('private.powerhub_has_platform_capability(text)') IS NULL
 OR NOT EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.chat_messages'::regclass AND attname='visibility' AND NOT attisdropped)
 THEN RAISE EXCEPTION 'CB_A_CHAT_RECEIPT_PRIVACY_PREREQUISITE_MISSING'; END IF;
END $verify$;
SQL
      python3 - "$file" "$privacy_file" <<'PY' || return 2
import pathlib,sys
old,new=(pathlib.Path(p).read_text() for p in sys.argv[1:])
start="CREATE OR REPLACE FUNCTION public.chat_receipts_for_message(p_message_id bigint)"
end="$function$;"
assert new.count(start)==1 and old.count("auth.uid()::bigint")==2
body=new[new.index(start):].split(end,1)[0]+end
assert "private.chat_can_access_conversation(c.id)" in body
assert "u.auth_user_id=auth.uid()" in body
assert "m.visibility = 'internal'" in body
assert "r.user_id = private.chat_current_user_id()" in body
assert "m.sender_user_id = private.chat_current_user_id()" in body
assert "auth.uid()::bigint" not in body
assert "c.tenant_id = m.tenant_id" in body
assert "manageSupportChat" in body
assert old.count(end)==1
print(body)
print(old.split(end,1)[1])
PY
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure:='public.chat_receipts_for_message(bigint)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=fn AND prosecdef AND proretset
 AND prorettype='public.chat_message_receipts'::regtype AND pg_get_userbyid(proowner)='postgres'
 AND proconfig=ARRAY['search_path=""']::text[])
 OR NOT has_function_privilege('authenticated',fn,'EXECUTE')
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE')
 OR EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) acl WHERE p.oid=fn AND acl.grantee=0)
 THEN RAISE EXCEPTION 'CB_A_CHAT_RECEIPT_PRIVACY_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_CHAT_RECEIPT_PRIVACY_CANDIDATE_PASS; later body used, behavioral equivalence unapproved';
END $verify$;
COMMIT;
SQL
      ;;
    20261006153000_powerhub_subaccount_archive_and_payment_rpc_reconciliation.sql)
      # September 171940 predecessor is INVOKER with three OUT columns.
      # The pinned October migration adds archive/replay columns and an
      # explicit service-only DEFINER boundary. Recreate only this identity.
      [[ "$(git hash-object "$file")" == bc844524eddeb4bd4603cda5e10c0350064b3230 ]] || return 2
      printf '%s\n' 'BEGIN;'
      cat <<'SQL'
CREATE TEMP TABLE cba_staff_status_before ON COMMIT DROP AS
 SELECT proowner,proconfig,proacl,prosecdef,
 pg_get_function_result(oid) result_type,array_to_string(proargnames,',') argnames
 FROM pg_proc WHERE oid=to_regprocedure('public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamptz,timestamptz,boolean)');
DO $verify$
DECLARE fn regprocedure:=to_regprocedure('public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamptz,timestamptz,boolean)');
BEGIN
 IF fn IS NULL OR NOT EXISTS(SELECT 1 FROM cba_staff_status_before b
 WHERE NOT b.prosecdef AND pg_get_userbyid(b.proowner)='postgres' AND b.proconfig=ARRAY['search_path=public, pg_temp']::text[]
 AND b.result_type='TABLE(profile_id bigint, is_active boolean, suspension_ends_at timestamp with time zone)'
 AND b.argnames='p_tenant_id,p_site_id,p_actor_user_id,p_profile_id,p_operation,p_suspension_started_at,p_suspension_ends_at,p_is_active,profile_id,is_active,suspension_ends_at')
 OR NOT has_function_privilege('service_role',fn,'EXECUTE')
 OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 OR EXISTS(SELECT 1 FROM cba_staff_status_before b CROSS JOIN LATERAL aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) acl WHERE acl.grantee=0)
 THEN
 RAISE NOTICE 'CB_A_STAFF_STATUS_PREDECESSOR_DIAGNOSTIC: %',(SELECT jsonb_agg(jsonb_build_object('result',result_type,'args',argnames,'definer',prosecdef,'config',proconfig)) FROM cba_staff_status_before);
 RAISE EXCEPTION 'CB_A_STAFF_STATUS_PREDECESSOR_MISMATCH';
 END IF;
END $verify$;
DROP FUNCTION public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamptz,timestamptz,boolean) RESTRICT;
SQL
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
DECLARE fn regprocedure:='public.powerhub_update_staff_profile_status(bigint,bigint,bigint,bigint,text,timestamptz,timestamptz,boolean)'::regprocedure;
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_proc p CROSS JOIN cba_staff_status_before b WHERE p.oid=fn
 AND p.proowner=b.proowner AND p.proconfig=b.proconfig AND p.prosecdef
 AND pg_get_function_result(p.oid)='TABLE(profile_id bigint, is_active boolean, suspension_ends_at timestamp with time zone, archived_at timestamp with time zone, replayed boolean)'
 AND array_to_string(p.proargnames,',')=b.argnames||',archived_at,replayed'
 AND NOT EXISTS((SELECT * FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) EXCEPT SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))))
 UNION ALL (SELECT * FROM aclexplode(coalesce(b.proacl,acldefault('f',b.proowner))) EXCEPT SELECT * FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))))))
 OR NOT has_function_privilege('service_role',fn,'EXECUTE') OR has_function_privilege('anon',fn,'EXECUTE') OR has_function_privilege('authenticated',fn,'EXECUTE')
 THEN RAISE EXCEPTION 'CB_A_STAFF_STATUS_TARGET_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_STAFF_STATUS_ARCHIVE_REPLAY_CANDIDATE_PASS; runtime acceptance unresolved';
END $verify$;
COMMIT;
SQL
      ;;
    20260926123000_powerhub_upgrade_review_hardening.sql)
      [[ "$(git hash-object "$file")" == ae9100ff76d479576e3d7bab98a416b5b22d6e48 ]] || return 2
      emit_dated_contract_replacement 'public.powerhub_admin_review_subscription_upgrade_request(bigint,bigint,text,text)' \
        'TABLE(success boolean, package_code text)' 'TABLE(success boolean, package_code text, replayed boolean)' \
        'p_actor_user_id,p_request_id,p_decision,p_note,success,package_code' \
        'p_actor_user_id,p_request_id,p_decision,p_note,success,package_code,replayed' "$file";;
    20260922100000_powerhub_unified_feature_controls.sql)
      # Original CASE with two untyped NULL branches resolves to text, unlike
      # the integer UNION column. Preserve source bytes; type only that value.
      [[ "$(git hash-object "$file")" == 29cf82291362eddb86291c6875ff672947115710 ]] || return 2
      printf '%s\n' 'BEGIN;'
      python3 - "$file" <<'PY'
import pathlib, sys
source=pathlib.Path(sys.argv[1]).read_text()
old="case when coalesce(p->>'logoPolicy','not_included')='addon' then null else null end"
assert source.count(old)==1, "CB_A_FEATURE_UNION_SOURCE_MISMATCH"
print(source.replace(old,"null::integer"))
PY
      cat <<'SQL'
DO $verify$
BEGIN
 IF NOT EXISTS(SELECT 1 FROM pg_attribute WHERE attrelid='public.package_feature_policies'::regclass AND attname='default_limit' AND atttypid='integer'::regtype AND NOT attisdropped)
    OR EXISTS(SELECT 1 FROM public.package_feature_policies WHERE feature_key='subscriber_portal_logo' AND default_limit IS NOT NULL)
    OR NOT EXISTS(SELECT 1 FROM public.feature_catalog WHERE feature_key='subscriber_portal_logo')
 THEN RAISE EXCEPTION 'CB_A_FEATURE_UNION_CANDIDATE_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_FEATURE_UNION_TYPED_NULL_CANDIDATE_PASS';
END $verify$;
COMMIT;
SQL
      ;;
    20260920180000_platform_announcements_scheduler.sql)
      # Preserve the original migration bytes. The genuine scheduler records the
      # job, but the local worker remains globally disabled throughout replay.
      printf '%s\n' 'BEGIN;'
      cat "$file"
      printf '\n'
      cat <<'SQL'
DO $verify$
BEGIN
 IF current_setting('cron.launch_active_jobs',true) IS DISTINCT FROM 'off'
    OR (SELECT count(*) FROM cron.job WHERE jobname='powerhub-platform-announcements-publish')<>1
    OR NOT EXISTS(SELECT 1 FROM cron.job WHERE jobname='powerhub-platform-announcements-publish'
         AND schedule='* * * * *' AND btrim(command)='select public.powerhub_publish_due_platform_announcements();'
         AND username='postgres' AND database=current_database() AND active)
    OR NOT EXISTS(SELECT 1 FROM pg_proc WHERE oid=to_regprocedure('public.powerhub_publish_due_platform_announcements()')
         AND prosecdef AND pg_get_userbyid(proowner)='postgres'
         AND proconfig=ARRAY['search_path=public, pg_temp'])
 THEN RAISE EXCEPTION 'CB_A_CRON_ANNOUNCEMENT_CONTRACT_MISMATCH'; END IF;
 RAISE NOTICE 'PR359_CBA_CRON_ANNOUNCEMENT_METADATA_CANDIDATE_PASS; no job execution claimed';
END $verify$;
COMMIT;
SQL
      ;;
    *) cat "$file"; printf '\n';;
  esac
}

applied=0
deferred_seed_files=0
for filename in "${dated[@]}"; do
  file="supabase/migrations/$filename"
  echo "CB_A_DATED_CANDIDATE_APPLY $((applied+1))/${#dated[@]} $filename $(git hash-object "$file")"
  if [[ "$filename" == 20260920180000_platform_announcements_scheduler.sql ]]; then
    prepare_candidate_cron
  fi
  if [[ "$cron_candidate_ready" == true ]]; then
    cron_jobs_disabled || { echo 'CB_A_CRON_WORKER_NOT_DISABLED_BEFORE_MIGRATION' >&2; exit 1; }
  fi
  # A fresh session for each migration prevents leaked session settings from
  # influencing later files. ON_ERROR_STOP is retained; no skip-on-error.
  if ! emit_dated_file "$file" |
    sql -qAt -f - > "$work/dated-current.log" 2>&1; then
    cat "$work/dated-current.log" >&2
    echo "CB_A_DATED_CANDIDATE_BLOCKED applied=$applied next=$filename" >&2
    # Strict acceptance remains stopped. A separate read/rollback diagnostic
    # looks ahead without accepting, skipping or committing any migration.
    if [[ "$cron_candidate_ready" == true ]] && cron_jobs_disabled; then
      node scripts/pr359-cba-dated-lookahead.mjs "$source" "$applied" ||
        echo 'CB_A_LOOKAHEAD_DIAGNOSTIC_FAILED_NON_AUTHORIZING' >&2
    fi
    exit 1
  fi
  cat "$work/dated-current.log"
  if grep -q 'PR359_CBA_AI_SEED_DATA_DEFERRED' "$work/dated-current.log"; then
    deferred_seed_files=$((deferred_seed_files+1))
    echo "CB_A_DATED_CANDIDATE_DATA_DEBT files=$deferred_seed_files latest=$filename"
  fi
  if [[ "$cron_candidate_ready" == true ]]; then
    cron_jobs_disabled || { echo 'CB_A_CRON_WORKER_NOT_DISABLED_AFTER_MIGRATION' >&2; exit 1; }
  fi
  applied=$((applied+1))
done
[[ "$applied" == "${#dated[@]}" ]]
echo PR359_CBA_DATED_LEXICAL_CANDIDATE_EXECUTION_PASS
echo "CB_A_DATED_CANDIDATE_DEFERRED_SEED_FILES=$deferred_seed_files; SEED_DATA_ACCEPTANCE=FALSE"
# The lexical execution alone cannot approve duplicate ordering, object
# provenance, complete schema parity or the actual runtime contracts.
sql -At -F '|' < supabase/tests/pr359_cba_writer_catalog_preflight.sql
# Report current legacy trigger attachment separately from candidate success.
sql -qAt <<'SQL'
SELECT 'CB_A_LEGACY_HELPER_TRIGGER_PARITY='||
 CASE WHEN EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.tenant_subscriptions'::regclass
       AND tgname='trg_powerhub_trial_duration' AND tgfoid=to_regprocedure('public.powerhub_apply_trial_duration()') AND tgenabled='O')
       AND EXISTS(SELECT 1 FROM pg_trigger WHERE tgrelid='public.tenant_subscriptions'::regclass
       AND tgname='trg_powerhub_owner_subscription_main_site' AND tgfoid=to_regprocedure('public.powerhub_ensure_owner_main_site()') AND tgenabled='O')
 THEN 'PRESENT_NOT_APPROVED' ELSE 'UNRESOLVED' END;
SQL
bash scripts/pr359-cba-compose-local.sh historical-candidate "$source"

echo 'HISTORICAL_REPLAY_ACCEPTANCE=FALSE; FULL_SCHEMA_ACCEPTANCE=FALSE; CB_A_FINAL_APPROVED=FALSE'
