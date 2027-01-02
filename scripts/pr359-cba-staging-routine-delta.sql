-- Read-only fingerprints and lexical lock markers. Never returns source bodies or SQL arguments.
-- Run identically on the restored candidate and the intended target. Marker counts
-- are triage only: they do not establish call reachability, lock keys or lock order.
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SET LOCAL search_path=pg_catalog;
WITH reviewed(name) AS (
  VALUES ('powerhub_guard_locked_financial_settlement'),
    ('powerhub_inventory_post_stocktake'),
    ('powerhub_inventory_purchase_auto_receive'),
    ('powerhub_inventory_receive_purchase'),
    ('powerhub_inventory_record_fuel_fill'),
    ('powerhub_pay_payroll')
)
SELECT r.name, p.oid IS NOT NULL AS present,
  pg_get_function_identity_arguments(p.oid) AS args,
  pg_get_function_result(p.oid) AS result,
  pg_get_userbyid(p.proowner) AS owner, p.prosecdef AS definer,
  p.provolatile AS volatility, l.lanname AS language,
  encode(sha256(convert_to(pg_get_functiondef(p.oid),'UTF8')),'hex') AS definition_sha256,
  encode(sha256(convert_to(p.prosrc,'UTF8')),'hex') AS body_sha256,
  has_function_privilege('anon',p.oid,'EXECUTE') AS anon_execute,
  has_function_privilege('authenticated',p.oid,'EXECUTE') AS authenticated_execute,
  has_function_privilege('service_role',p.oid,'EXECUTE') AS service_execute,
  CASE WHEN p.oid IS NOT NULL THEN
    (SELECT count(*) FROM regexp_matches(p.prosrc, 'pg_advisory_xact_lock[[:space:]]*[(]', 'gi')) END AS advisory_exclusive_sites,
  CASE WHEN p.oid IS NOT NULL THEN
    (SELECT count(*) FROM regexp_matches(p.prosrc, 'pg_advisory_xact_lock_shared[[:space:]]*[(]', 'gi')) END AS advisory_shared_sites,
  CASE WHEN p.oid IS NOT NULL THEN
    (SELECT count(*) FROM regexp_matches(p.prosrc, '\mFOR[[:space:]]+(NO[[:space:]]+KEY[[:space:]]+)?UPDATE\M', 'gi')) END AS update_row_lock_sites,
  p.prosrc ~ '2147483648' AND p.prosrc ~ '4294967295' AS bigint_site_split_marker,
  p.prosrc ~ 'SETTLEMENT_PERIOD_OVERLAP' AS settlement_overlap_marker
FROM reviewed r
LEFT JOIN pg_proc p ON p.proname=r.name AND p.prokind='f' AND p.pronamespace='public'::regnamespace
LEFT JOIN pg_language l ON l.oid=p.prolang
ORDER BY r.name, args;
ROLLBACK;
