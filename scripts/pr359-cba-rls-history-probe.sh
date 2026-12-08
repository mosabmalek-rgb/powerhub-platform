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
echo 'HISTORICAL_REPLAY_ACCEPTANCE=FALSE; FULL_SCHEMA_ACCEPTANCE=FALSE; CB_A_FINAL_APPROVED=FALSE'
