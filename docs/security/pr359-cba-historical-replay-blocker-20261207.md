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

## 2026-12-08 — upstream source provenance and acceptance boundary

Latest verified historical replay: [48015160955/job 147302332913](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48015160955/job/147302332913), exact integration revision `229a7d4c5c62bd6accc8ef646d8c342083d30a95`, still fails at 0005 with SQLSTATE 42883. The two candidate regression workflows 48015160936 and 48015160729 succeeded.

A new upstream provenance lead is the **official Supabase Studio** source, not an inferred PostgreSQL default:
- [EventTriggers.constants.ts at upstream commit 390048592eb092b5616c9800a0d1cb2efd69deb2](https://github.com/supabase/supabase/blob/390048592eb092b5616c9800a0d1cb2efd69deb2/apps/studio/components/interfaces/Database/Triggers/EventTriggersList/EventTriggers.constants.ts), blob e42e7d981bf4ea45ffc11a2e96d82065a9cb13fa.
- [AutoEnableRLSNotice.tsx at the same upstream commit](https://github.com/supabase/supabase/blob/390048592eb092b5616c9800a0d1cb2efd69deb2/apps/studio/components/ui/AutoEnableRLSNotice.tsx), blob 237394acaeb9551bd8032b5e7ad257b28e0be459.
- [Official event triggers guide](https://supabase.com/docs/guides/database/postgres/event-triggers).

The Studio template creates an automatic RLS event trigger and its associated function. Studio invokes that template through a user-facing create action. This supports an optional dashboard-origin hypothesis; it does not prove that PowerHub used this template, that its historical definition matched the current upstream blob, or that it is a mandatory managed object. The Studio source and current documentation also differ in error handling and identifier formatting. Do not silently substitute either for the historical function.

Independent review must determine the disposition, using authenticated historical project evidence if available, and explicitly approve the canonical bootstrap treatment. Existing historical SQL is unchanged, and the protected restore workflow is unchanged. No hosted DDL, no approval or release status changes.

The disposable composed-catalog assertion now checks quota policy validity and resolver/summary parity within one read-only repeatable snapshot, and reports catalog-only success separately from exercised quota rows. It has not run on the restored schema. Full schema acceptance remains FALSE.

## 2026-12-08 — exact-head diagnostic extension

On candidate `92a5ad9fb04c2474acdde3f6e671ebd2b0b990fe`, [job 147528785819](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48081020279/job/147528785819) directly confirmed SQLSTATE 42883 for original replay and the five successful diagnostic markers: PINNED_UPSTREAM_0005_CHARACTERIZATION, PREFIX_0005_THROUGH_0010_A/B, DUPLICATE_0010_ORDER_WRITER_PARITY, PREFIX_DIAGNOSTIC_ROLLBACK (all PR359_CBA_..._PASS). Original replay remains failed.

The next candidate extends the same disposable rollback probe through exact blobs 0011–0020, in both 0010 orderings, and checks 15 exact reading/invoicing/payment/account/settlement RPC signatures for service_role access and absence of PUBLIC/anon/authenticated EXECUTE. Definition/ACL/security-mode parity and rollback are required. This is a proposed catalog diagnostic; its results are not yet observed. It does not execute the business RPCs, prove their ownership, or approve any migration order. The five later duplicate versions remain unresolved. No hosted writes or historical migration modifications.

## 2026-12-08 — observed 0020 diagnostic and next exact-source candidate

Candidate `e70b8c502fbf4abc0830d21b3b93f0f2d123837e`, [job 147538609852](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48083783529/job/147538609852): original replay FAIL at 0005; diagnostic through 0020 in both 0010 orders PASS, with all 15 RPC ACL/definition and rollback assertions PASS. Isolated and broader regression workflows 48083783692 and 48083783426 PASS.

Source inspection identified another potential historical blocker: pinned 0054 blob 501e2ef73ac5f53b3d8c21b907160a5cba72df9e creates a function ending in timestamptz but its REVOKE and GRANT reference different text-only arities. Pinned 0055 blob 8c6cfaafe55200599a338afc33bfeee7afad34ea has ACL statements matching the intended signature. The new diagnostic pins all 41 files 0021–0060; it must reproduce the original 0054 undefined-function failure before attempting an explicitly temporary ACL-only correction sourced from 0055. If an earlier file fails, the marker identifies that file and the diagnostic stops. Both 0060 orderings are then attempted separately, with sensitive RPC ACL and function-definition parity checks plus rollback. 0056 and 0057 are distinct migration versions with identical source blobs; both remain in the experiment. No source modification, no approved historical treatment, no hosted writes, no gate change. Results of this new candidate are not yet observed.

## 2026-12-08 — observed 0022 blocker and diagnostic-only correction

Candidate `88307fff946435069a3417d6fe8b22fd9b4f377d`: [historical job 147542874781](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48084961293/job/147542874781) again passed all 0005–0020 diagnostics, then applied 0021 and stopped at original 0022 with SQLSTATE 42601, syntax error at or near "$". Isolated and broader regressions 48084960858 and 48084961023 succeeded. Neither 0054 nor 0060 was reached. Exact 0022 blob 24f30eb51aef320c27f1c5b2c799a2a6efa2d8e1 uses single-dollar delimiters in the first function only. New experiment requires reproduction of that exact error, then changes only the two delimiters in a temporary file, verifies the three branch RPCs are invoker and service-role-only, verifies rollback, and continues toward 0054. It also repairs the diagnostic digest grep literal. No historical bytes, hosted schemas, or approvals change. New tests pending actual CI evidence.

## 2026-12-08 — observed 0022 candidate success, 0054 actual failure

Candidate `456a9b474e2bd975f3bf3da60b901fe31db14fcd`, [job 147545423257](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48085689027/job/147545423257): original 0022 SQLSTATE 42601 reproduced; temporary delimiter candidate, three branch RPC ACL checks and rollback PASS. The extended diagnostic then reached 0054 and reproduced the exact SQLSTATE 42883 for the text-only ACL signature. The temporary 0054 transform did not run successfully because its JavaScript matcher expected a semicolon immediately after the closing parenthesis rather than the actual FROM/TO clause. This candidate corrects the matcher, validates the exact 0055 signature and both statements, and verifies that reversing only those changes reproduces every original byte. The transform was exercised on the two pinned source strings before commit. Actual database evidence for the corrected 0054 candidate and both 0060 orders is pending. Isolated and broader regressions for the prior head PASS. The composed catalog check additionally rejects explicit PUBLIC EXECUTE and journal grants to PUBLIC/anon/authenticated. No historical source edit, hosted write or acceptance gate change.

## 2026-12-08 — 0060 ACL mismatch observed

Candidate `f1415cea5d194653cf6daea8b504292793743421`, [job 147547899506](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48086385299/job/147547899506): 0054 original failure reproduced; corrected 0054 and subsequent 0055–0059 and both 0060 files in order A executed; strict ACL assertion failed specifically for public.powerhub_admin_subscription_upgrade_requests(). Order B was not reached. Original 0060 blob 6a85063ea69f774295aa7979dab99798739abaa9 revokes PUBLIC only. Direct role grants are a hypothesis, not yet observed. New diagnostic records effective and direct EXECUTE for the relevant roles, requires service_role access, no PUBLIC EXECUTE, and a direct anon/authenticated grant explaining exposure before attempting a narrowly scoped temporary REVOKE. It retains all previous strict assertions and compares both orders with rollback. If the observed privilege provenance differs, fail closed. This is not an authorized historical migration rewrite, production security finding, or proof of final schema acceptance. Prior isolated and broader runs 48086385454 and 48086385279 PASS.

## 2026-12-08 — observed 0060 parity and parallel composition improvements

Candidate `5fb3453e62b099379a19b53e294138e0add492d0`, [job 147550087409](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48087000054/job/147550087409): both 0060 orders passed after temporary restrictive ACL correction; service=t anon=t authenticated=t public=f anon_direct=t authenticated_direct=t before correction in both orders. Function digests match; rollback passed. Original replay still FAIL at 0005. Isolated and broader regression runs 48087000049 and 48086999987 PASS. New separate diagnostic extends the pinned prefix through actual files 0061,0062,0078–0081 (no invented missing versions), with RPC ACL, index and constraint checks. In parallel, composition now checks all six writer ACLs before installation, compares normalized owner/security/config/ACL fingerprints after installation, and executes bounded read-only A2 negative paths under service_role before cleanup. Mock protocol covers ACL failure, drift, and runtime failure. This is not full functional, concurrent, finance or HTTPS acceptance. No hosted write, no source history change, no gate approval. New results pending CI.

## 2026-12-08 — 0081 evidence and parallel functional changes

Candidate `fdb42968e86459cbaf64aec7002af71f65f9fefb`, [job 147553336977](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48087902710/job/147553336977): diagnostic 0061–0081 catalog, ACL, indexes, constraint and rollback PASS; original replay FAIL at 0005. Isolated and broader runs 48087902439 and 48087902453 PASS (including mock composition protocol, not actual full composition). New pinned prefix diagnostic covers eight actual files 0082–0089 with eleven RPC ACL and security table RLS assertions. A1 draft now rejects NULL lifecycle actions and conflicting same-ID replay actions, with synthetic regression verifying no persisted effects. A2 adds actual draft positive service_role payment completion, claim, queue, link/audit, replay and finish on synthetic fixture, with transaction-local test grants. It does not prove restored-catalog ACLs, real writer paths or HTTPS acceptance. No historical bytes or hosted writes. New CI evidence pending.
