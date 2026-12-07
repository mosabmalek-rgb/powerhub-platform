# CB-A historical replay blocker — 2026-12-07

Non-authorizing. No migration changes, hosted writes, source pin changes or approval.

- Candidate head 018effeaeb910ebae5c2a9f9c2884fcb3d0a8e93: isolated contracts run 47873306025 PASS; broader caller regression run 47873306051 PASS.
- Local historical replay run 47873305969, job 146818318971: local Supabase CLI 3.5.0 starts and resets target 127.0.0.1:54322; 700 repository migration files copied. 0001–0004 applied; 0005_restrict_rls_event_trigger.sql failed SQLSTATE 42883 at revoke on public.rls_auto_enable(). Draft composition was not reached. Cleanup succeeded.
- Exact migration blob df8b565d89f58827780fa720df850cdd81765d51 contains three revocations. Default-branch lexical search returned this file, not a verified CREATE definition. No claim of exhaustive source closure.
- Read-only pg_catalog inspection of the identified powerhub-staging-dr project on 2026-12-07 returned zero rows for public.rls_auto_enable() and zero rows for the function name across schemas. This does not establish historical ownership or why the object is missing. No hosted DDL or data writes.
- Do not add a dummy event-trigger function, change historical migration bytes, skip the migration, or treat a successful partial replay as a canonical schema.
- Obtain the historical provider-managed-object disposition, verified source provenance and an independently approved canonical bootstrap plan. Keep original migration bytes intact.
- The candidate catalog smoke check in 025ce5dbb159d468c5aeb10cd2939c3988c7b867 is linked as a later-stage check; it does not solve the replay blocker. A clean replay is a distinct goal from restored-catalog runtime acceptance. A permitted disposable restored-catalog route requires reviewed provenance, isolation and actual runtime evidence; no hosted restoration is authorized here.

FULL_SCHEMA_ACCEPTANCE=FALSE
FULL_CALLER_CLOSURE_APPROVED=FALSE
CB_A_FINAL_APPROVED=FALSE
CB_B_CANONICAL_SQL_APPROVED=FALSE
