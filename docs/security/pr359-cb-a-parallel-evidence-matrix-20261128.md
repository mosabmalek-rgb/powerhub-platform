# PR359 — parallel CB-A evidence matrix (2026-11-28)

Pinned review parent: `a9a3b153bda3d4a2740e8f11827a166178a1da8b`. This is a non-authorizing review register. Evidence is scoped to its original commit and execution environment; no inherited PASS is a new-head result.

| Requirement | Pinned source / evidence | Result at parent | Remaining acceptance |
| --- | --- | --- | --- |
| Independent writer roots | writer inventory blob `2a3e79fbb281f9b09c9ed0648aeae4204c6a1330`; [run 46059207573](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/46059207573) | FAIL (wrong supplier relation) | Correct root, retain guard, verify report artifact and all CI gates on corrected head |
| Native IndexedDB repair / outbox | [job 140709075501](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/46059207573/job/140709075501) | PASS for disposable fixture, per recorded evidence | Full hosted HTTPS / multi-tab / session and live query race acceptance remains open |
| Real maintenance RPC deadlock | [job 140702257919](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/46057095786/job/140702257919) | Prior fixture PASS; not global lock order | HTTP transaction boundary and direct/indirect writer order |
| Real fuel RPC deadlock | [job 140706333302](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/46058373991/job/140706333302) | Prior fixture PASS; not global lock order | Optional readings, accounting/FK locks and HTTP boundary |
| Operational repair | `client/src/components/OfflineDeltaSyncRuntime.tsx` blob `1790777a3f518269ccd450f783f531dbebf2fa14` | PARTIAL; no repair arguments passed to pullDeltaPages | Certified version and post-commit cache reconciliation |
| Ownership / dependency | `docs/security/pr359-r4-root-dependency-attestation-20261123.md` blob `65050f66ab727cabbc2136e855e00fc2762d166d` | 978 provisional roots; zero signed approvals | Full executable relation DDL, managed edges and dynamic/runtime dependencies; per-object signed decision |
| Eleven historical gaps | `scripts/pr359-canonical/cb-b-gap-review-bundle.mjs` | Review-only | Reconcile approved SQL and ordering; no executable baseline authorization |
| Android PR 17 | [PR 17](https://github.com/mosabmalek-rgb/app-power-/pull/17), head `a93e6f572dd485eb9c8a64e1e8cdaedd249c67d6` | MERGED observed 2026-11-28 | Revalidate current Android main and runtime contracts separately |

## Runtime integration blocker

At the pinned runtime source, syncOne obtains a scope Web Lock and guards the current user, then rebuildSnapshot updates TanStack Query and persists offline queries before returning rows/cursor to pullDeltaPages. A repair-version checkpoint cannot certify the separate query-cache persistence boundary. Require tests for interrupted persistence, live query writes racing the snapshot, session replacement, and cross-tab cache reconciliation. Do not wire repairSnapshot or accept a caller-controlled repairVersion before a certified producer fix and these gates. No operational repair activation in this change.

## Negative gates

FULL_CALLER_CLOSURE_APPROVED=FALSE; GLOBAL_LOCK_ORDER_APPROVED=FALSE; SERVER_REPAIR_VERSION_ACTIVATED=FALSE; FULL_RUNTIME_BROWSER_ACCEPTANCE=FALSE; APP_OWNED_APPROVED=FALSE; SIGNED_OWNERSHIP_APPROVALS=0; CB_A_FINAL_APPROVED=FALSE; CB_B_CANONICAL_SQL_APPROVED=FALSE; MIGRATION_EPOCH_V2_APPROVED=FALSE; STAGING_INPLACE_GO=FALSE; PRODUCTION_INPLACE_GO=FALSE; PR359_MERGE_GO=FALSE.

## Verified checkpoints (2026-11-28; historical, exact heads)

- `02e7a518075ef0efdbed7a017a84ec5f66ea8225`: six green workflows, managed-edge schema boundary fixed; 14 real producer acceptance markers, 13 native Chromium markers, 48 managed reverse edges validated.
- `69658aa0c34f0349fb09bc18a639af90fb42f0a9`: six green workflows. [PostgreSQL job 141049241041](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/46167836735/job/141049241041) emitted three historical assignment/transition characterization and six candidate acceptance markers. Conversation-first locking and same-active-assignee no-op are candidate only; synthetic identity, capability, SLA and notification helpers do not establish real JWT, RLS, live broadcast, dynamic eligibility or global lock order.
- `9df873af0e9dbfdbd7e7fb679d42071c486ac85b`: six green workflows (CI 46168619216, PostgreSQL 46168619205, Admin Guard 46168619202, Security 46168619161, B5 46168619187, Docker Shadow 46168619191). [PostgreSQL job 141051712587](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/46168619205/job/141051712587) emitted three new real fuel/stock mixed markers (17 producer markers total). Shared advisory lock contention, rollback, overspend rejection and replay effects verified in disposable fixture, not full global lock order or hosted acceptance.

## Writer-root catalog capture and mixed maintenance/stock candidate

Read-only Staging capture: `docs/security/pr359-cb-a-writer-trigger-fk-capture-20261128.json`. Nine public relations, 34 enabled non-internal trigger bindings (exact function identity and definition SHA-256), 72 distinct FK constraints touching the roots (24 referencing relations, 14 referenced relations); all validated and non-deferrable. Delete actions: 43 RESTRICT, 14 SET NULL, 7 NO ACTION, 8 CASCADE; update actions all NO ACTION. Separate SELECTs, not an atomic snapshot. These are direct catalog edges, not transitive caller closure, and do not authorize cascades or destructive actions. Includes financial guard, inventory delta, operational delta, purchase/stocktake refresh and supplier-ledger trigger families. Review actual definitions, dynamic SQL, runtime call sites, internal FK enforcement and indirect trigger chains before accepting ownership/lock order.

New mixed maintenance/stock fixture in `supabase/tests/pr359_real_part_rpc_deadlock.sh` tests real add-part vs direct inventory adjustment with lock wait verified using pg_blocking_pids, rollback, moving-average costs, work-order totals, audit and delta, repeat replay and committed overspend rejection. **Pending CI on the new head.** All negative gates remain unchanged.

## Verified checkpoint: cfddb537e7d249bd71f97d755317b5ec4bc6f8d8

All six workflows passed: CI 46169728829, PostgreSQL 46169728873, Admin Guard 46169728817, Security 46169728803, B5 46169728847, Docker Shadow 46169728859. [PostgreSQL job 141055192517](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/46169728873/job/141055192517) emitted all three mixed maintenance/stock markers (20 producer acceptance markers total). This supersedes the previous pending status for this exact head, not global lock-order approval.

## Trigger function first-hop review

New read-only Staging evidence: `docs/security/pr359-cb-a-writer-trigger-function-review-20261128.json`. All 34 previously recorded bindings reconcile to 28 unique function identities and exact SHA-256 definitions. Effective anon/authenticated EXECUTE absent for all 28; service-role and security-definer metadata captured. First-hop lexical candidates include 20 distinct function identities and 20 relations. This does not resolve overloads, unqualified calls, dynamic SQL, comments, FK internal triggers, external runtime callers or transitive lock order. The new CI test binds the original trigger capture Git blob, validates hashes and candidate boundaries, and rejects malformed/unauthorized evidence. **Pending CI on the new head.** No hosted changes or approval.

## Verified checkpoint: 7e920ce0ffffdc1689e576cae7191e0fc4ed0a13

All six workflows passed: CI 46170572779, PostgreSQL 46170572882, Admin Guard 46170572758, Security 46170572734, B5 46170572851, Docker Shadow 46170572818. [CI job 141057832454](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/46170572779/job/141057832454) confirmed 34 bindings / 28 definitions and tampering rejection tests.

## First-hop definition and cursor-lock review

Read-only Staging capture: `docs/security/pr359-cb-a-writer-first-hop-review-20261128.json`, exactly 20 prior lexical candidate identities, 18 SECURITY DEFINER; all 20 effective anon/authenticated EXECUTE denied, service_role allowed. 27 distinct qualified relation candidates; 14 additional function identities not yet reviewed. The lexical lock evidence identifies four delta appenders (core, inventory, operational, fuel/maintenance) writing scope state before journal insertion and retention, and supplier ledger revision incrementing a separate scope without journal insertion. Fuel-alert evaluator contains SKIP LOCKED and alert-state row lock. CI tests validate identity coverage, definition digests, lexical candidate/lock evidence, cursor sequence and rejection of false approval. Pending new-head CI; neither lexical lock order nor absence of direct EXECUTE certifies all callers, cross-transaction lock ordering, hosted tenant isolation, alert processing completeness, or ownership.

## First-hop CI correction and second-hop review

Head `5b52fc5685b6118ec616b2c0a5d4d6cdf919897e`: CI 46171748987 failed on the first-hop identity/header assertion, [job 141061493624](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/46171748987/job/141061493624). PostgreSQL identity arguments omit default expressions; the fuel-alert evaluator has two DEFAULT NULL::bigint arguments. Fix pins the exact header and adds a negative test for modified defaults with recomputed digest. No SQL or ACL change.

Read-only second-hop evidence: `docs/security/pr359-cb-a-writer-second-hop-review-20261128.json`; 14 exact identities from the prior frontier, 10 SECURITY DEFINER, all 14 effective anon/authenticated EXECUTE denied and service_role allowed. Total 62 distinct reviewed identities across direct, first and second hop. Twenty qualified relation candidates in this layer; zero new qualified lexical function candidates outside the 62 in the captured search. This is finite lexical reachability, not resolved call graph closure. The report-window definition also has two default arguments, pinned exactly. CI checks previous blob bindings, definition hashes, candidate membership and unauthorized approval rejection. Pending new-head CI. Unqualified/dynamic calls, cross-transaction lock graph, FK internal triggers and application/runtime callers still require separate evidence. No hosted changes or approval.

## Reverse caller evidence and CI correction verification

At `2607f340bfbd39872a2554df001144a8247412ab`, [CI job 141062566464](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/46172093431/job/141062566464) confirmed all six first-/second-hop tests including exact default arguments. CI, PostgreSQL, Security, Admin Guard and B5 completed successfully; Docker Shadow was still running at the checked time. Do not infer a six-workflow green result until observed.

Read-only reverse search of public/private routine bodies and routine-to-routine pg_depend against the 62 reviewed identities: `docs/security/pr359-cb-a-writer-reverse-caller-review-20261128.json`. 62 matching caller routines, 107 qualified lexical edges; no bare unqualified match, catalog routine dependency or lexical EXECUTE signal among matched callers. 26 callers outside the forward-reviewed set, with captured exact definitions and hashes; 16 direct non-internal trigger bindings on 12 relations (supplier ledger/payments/purchases/receipts/returns, stocktakes/lines, tenants, maintenance alerts). No evidence of global absence of dynamic SQL: constructed names, quoted identifiers, other schemas, application/runtime paths and recursive reverse traversal are outside this capture. Three separate read-only SELECTs; no hosted modifications. New CI guard validates provenance, lexical edges, definition integrity and trigger bindings; pending new-head execution. No closure, ownership or global lock-order approval.

## Parallel financial/delta lock characterization candidate

`docs/security/pr359-cb-a-financial-delta-lock-review-20261128.md` records the accrual-period and settlement-site advisory namespaces, source/stock/delta boundary, and the actual scope-state broadcast helper. The real appender test in `supabase/tests/pr359_real_fuel_rpc_deadlock.sh` intentionally reverses fuel-event and fuel-reading cursor scopes, requires 40P01 and complete rollback, then tests consistent order with identical next cursors and unchanged fingerprints. This tests direct appender calls in a disposable database, not a real end-to-end financial producer transaction. Pending CI; no global lock order or hosted authorization.

## Verified reverse-caller checkpoint and application caller review

Head `d0ed3f099c26672558a6a9af2e4a484d4843a480` completed all six workflows (CI 46172782348, PostgreSQL 46172782428, Security 46172782359, Admin Guard 46172782391, B5 46172782374, Docker Shadow 46172782400). CI job 141064697521 emitted both reverse-caller evidence tests. Earlier head 2607f340 had five green gates and Docker Shadow cancelled; do not call it six-green.

Application source observed at this pinned head:
- `server/powerhub-maintenance-router.ts` blob 0071cfab43b16a3a1c691b6bfa5d0dc601e0f8bf: wrapper delegates to supabaseAdmin().rpc; only add-part uses bounded whole-RPC rollback retry.
- `server/powerhub-inventory-router.ts` blob fcf9e9ac33aac450a380831742b6ff1fc22d7dc6: direct stock, purchase, supplier, fuel and stocktake RPCs; fuel-fill opts into bounded rollback retry.
- `server/rolled-back-rpc-retry.ts` blob ef7c0b2f554db6c72281fdcb2799368e1c5ef38c: maximum three attempts, only 40P01/40001 with nonempty bounded key, no ambiguous transport retry. Do not extend opt-in to unproven operations.
- `client/src/components/OfflineDeltaSyncRuntime.tsx` blob 663a57d222c558c412ab2d9552fae6e48058bed5: rebuildSnapshot returns rows/cursor and deferred applyCache, captures competing query boundary, guards user/runtime and each persistence. This is newer than the original matrix observation; hosted acceptance, cross-tab/session, interrupted persistence and certified repair activation still open.

New runtime caller inventory scans the pinned tracked commit for names from all 88 reviewed identities, existing writer roots and selected inventory RPC roots. Records file/blob/line, literal and unparsed/nonliteral RPC candidates without source text; excludes tests, migrations, documentation and canonical audit tooling. CI requires known literal candidates for stock movement, fuel fill, maintenance part and inventory snapshot, and uploads the report with the earlier inventory. Scope remains lexical, not runtime/auth/transaction closure. Pending CI on combined head. Financial/delta appender tests from prepared commit remain pending as well.

## Verified combined checkpoint: 7d23590adc5e454ab098a320e1079b1eed56ec43

All six workflows passed (CI 46173643921, PostgreSQL 46173643790, Security 46173643713, Admin Guard 46173643725, B5 46173643771, Docker Shadow 46173643852). [PostgreSQL job 141067384744](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/46173643790/job/141067384744) confirmed reverse-order direct appender deadlock and ordered contention rollback. [CI job 141067385186](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/46173643921/job/141067385186) emitted three runtime caller inventory unit tests and report: 100 files, 30 literal target candidates, 9 nonliteral/unparsed; scanned synthetic merge commit 60de3dc1ae309397e04ee8924336a98d7833248b. GitHub compare from head to that merge commit: ahead 1, behind 0, zero changed files. No full caller or global lock order acceptance.

## Cross-producer measured fill / direct reading candidate

New disposable tests in supabase/tests/pr359_real_fuel_rpc_deadlock.sh: measured fill and standalone tank reading on distinct generators contend through the actual operational delta scope. No injected locks; require observed blocking then both commits, correct stock, all four readings, generator measurements, audit and projected journal rows. Replaying both exact requests must preserve result identities and complete cursor/journal fingerprints. Pending CI. This exercises one real mixed producer schedule, not universal lock order or HTTP/hosted behavior.

## Nonliteral application RPC candidate review

Downloaded actual artifact 15274952037 from CI 46173643921: nine candidates on five source files; all exact source blobs unchanged at cba0b460b2d129f91fba0d5e3b39e439e4fb1cfe. docs/security/pr359-cb-a-nonliteral-rpc-review-20261128.json enumerates seven literal-union/wrapper invocation locations, one apparently unused local helper (saveAdminRpc only occurs at declaration), and one TypeScript type signature false positive. The maintenance wrapper uses bounded rollback retry only for add-part; pull/snapshot dispatch passes access.tenantId and input.siteId; staff assignment preflight uses negative target ID; subscriber dispatch chooses opening-reading or ordinary creation. Browser chat send selects two literal RPCs; hosted permissions are not certified. New CI guard consumes actual generated report and rejects candidate/blob drift, missing review, and false approval. Pending CI. This is source-level evidence only, not complete runtime reachability, dynamic SQL, Android or hosted acceptance.

### Existing-scope prelock candidate (2026-11-28)

Disposable PostgreSQL candidate, not a migration: acquire actual `powerhub_sync_scope_state` row locks in deterministic `C` order over the complete declared existing-scope set before either real appender runs. A/B declare opposite input order and append in opposite business order; observe B blocked before any append, require both rollbacks and exact cursor reuse/fingerprint stability. Missing existing scope fails closed. No new scope creation, ACL/JWT acceptance, commit/replay or broader stock/financial/FK/trigger lock order is certified by this candidate. Pending CI. All approval flags remain false.

### Existing-scope prelock committed counterpart

Adds two committed transactions with opposite declaration and append order, exact per-scope cursor increments, four distinct synthetic tombstones, and persisted journal identity/cursor/payload checks. The existing rollback candidate remains intact. Disposable only; no new scope initialization, global lock order or hosted authorization. Pending CI.

### Missing-scope candidate and session replacement regression

A separate disposable candidate acquires deterministic transaction advisory keys (sorted actual bigint hash identities) before actual appenders create two previously absent maintenance-part scope states. No empty state or notification is intentionally emitted by prelock; prove no scope rows inside the prelocked transaction, A rollback, B commit in reverse order, exact cursor 1 per scope and two journal rows. Reject mismatched tenant/site. All writers would have to cooperate for this strategy; no integration into actual RPC/trigger paths, hosted Realtime, or global lock approval. Also add unit regression for superseded repair session during cache persistence before durable snapshot checkpoint. Pending CI.

### Actual fuel RPC cooperative prelock candidate

Two independent transactions declare both fuel scopes, then call actual measured fill and standalone reading RPCs in opposite business order. Verify lock wait, commits, stock/cost, readings, audit, actual Delta projections and exact replay with stable scope/journal fingerprint. Explicit fixture-only transaction prelude; other writers and financial/FK lock families remain outside proof. Distinct rollback/commit markers. Pending CI.

### Batched runtime fencing and operational RPC boundaries
- Effect-local scheduling: a disposed run must not consume a new effect's rerun; existing per-user locks serialize storage work. Check current authorization/online status before continuing old work. Unit tests cover gate coalescing and independent effect generations; not full hosted acceptance.
- Reject query invalidation between snapshot cache write and acknowledgement, with regression. No repairVersion activation.
- Read-only Staging capture of eight RPC definition SHA-256 fingerprints, selected lexical lock/write lines, owner, security mode and effective EXECUTE. Evidence checks are not full-definition integrity, fresh drift verification, ownership signatures or global lock approval. Stock, generator, purchase, account, financial triggers and noncooperating producers remain open.
- No hosted DDL, no migrations. Pending CI.

### Batched local durable fencing and evidence pinning

- Fence syncState writes before open, at queued IndexedDB transaction activation and after put success; pass the active-run guard from both success and failure paths. A native browser regression injects session replacement at request success and verifies rollback and reload, isolated from Outbox.
- Required Delta cache persistence rejects invalidated, fetching, paused or changed query state across async storage boundaries, and incomplete supplier aging snapshots fail closed rather than silently deleting and allowing a checkpoint. Native regression verifies invalidated query cannot overwrite the previously durable record.
- Pin all eight captured RPC identity/fingerprint pairs in independent assertions; reject a syntactically valid but changed digest. Still only archived catalog hashes, not full DDL proof or ownership approval.
- Pending CI; no hosted change, no activation of repairVersion or global lock authorization.

### Final request-success fences

Extend existing identity fencing to the final cursor put success event for incremental pages (bounded and unbounded) and snapshot replacement; close database connections if the run becomes obsolete during open. Required query-cache transactions now recheck query/identity at put success and abort before commit if superseded. Native Chromium exercises the actual transaction success race for page, snapshot, and query cache; verifies rollback, other protected stores and reload. This covers observed event boundaries, not an atomic cross-database session guarantee or hosted authorization. Pending CI.

### Full operational RPC definition recapture and retry contract review

Read-only Staging SELECT recaptures complete pg_get_functiondef text for the eight previously fingerprinted operational RPCs, in `docs/security/pr359-cb-a-operational-rpc-full-definitions-20261128.json`. All eight identities, SHA-256 values, security modes, owners, search paths and effective EXECUTE grants match the earlier archived capture. CI guard independently hashes each full definition against the pinned digests and rejects changed SQL even with a recomputed digest, changed grants, missing identities or false approval. This is function definition evidence only, not executable relation DDL or a baseline.

Observed lock boundaries (lexical, not complete runtime order): stocktake row and warehouse row before ordered item stock advisory keys; receipt operation/receipt/purchase/line before stock key; supplier return operation and optional company-account advisory/row before purchase/lines and stock keys; fuel fill operation and generator row before source stock key and nested fuel reading; transfer orders warehouse IDs before hashing stock keys. Internal trigger/FK locks, hash collisions, conditional paths and competing transactions remain unproven.

The two retry-enabled routers already cap keys at 150 (maintenance addPart and inventory fuel fill), matching both SQL definitions and the helper. Other SQL key limits: receipt, stock movement and fuel reading 180; transfer 170; supplier return 120. Do not widen retry to other writers or normalize keys. Existing retry behavior unchanged. Added SQL contract regression assertions. Pending CI on the prepared child. No hosted DDL, migration or approval.

### Operational dependency frontier (2026-11-29)

Read-only Staging catalog capture in `docs/security/pr359-cb-a-operational-dependency-frontier-20261129.json`, tied to the prior full-definition blob. Reconciles all 62 root/name lexical tokens from the eight producer bodies to 28 relations (26 tables and two sequences) and three routine names; all 26 observed tables have RLS enabled, not proof of correct policies or ownership. The previously uncaptured stocktake snapshot helper is retained with its full definition and pinned digest. Direct pg_depend contains only 16 language/schema dependencies for these PL/pgSQL roots, not their observed business calls. Captures 67 noninternal trigger bindings and 896 internal trigger bindings grouped by relation, function, enable mode and constraint type. Internal names and individual FK constraint identities are not retained by this grouped capture; FK graph expansion and execution-path analysis remain open. These figures cover the referenced relations, not every trigger firing per invocation. Added source/catalog reconciliation and negative tampering tests to the existing operational evidence suite. No hosted writes or ownership, caller closure or global lock order approval; pending CI.

Additional candidate lock inversion to characterize separately: fuel fill acquires the generator before calling the reading routine with derived keys (:level-before, :level-after, :operating-hours); a direct reading obtains its operation-key advisory lock before the generator. Identical derived/direct keys can imply conflicting order, but a real schedule and proof of reachability are still required; do not call this a reproduced deadlock or change the RPC contract on lexical evidence alone.

### Incident FK frontier and derived reading key contention candidate

Read-only Staging capture `docs/security/pr359-cb-a-operational-fk-frontier-20261129.json` accounts for 351 incident FK constraints across 141 source and 24 target relations. All validated, nondeferrable; delete actions 128 RESTRICT, 113 SET NULL, 61 CASCADE, 49 NO ACTION; updates all NO ACTION. Root-side internal FK trigger counts sum to 896, reconciling the prior grouped inventory. Seven cross-schema edges (six private-to-public.users and public.users-to-auth.users); preserve managed auth boundary. CI checks endpoint coverage, duplicate identity, counts, auth edge and false approval. Incident edges only; not transitive graph or ownership approval.

Disposable fuel race candidate appended to the existing real RPC shell fixture: fixture-only generator row prelude, direct reading obtains the exact derived advisory key before waiting on generator, then actual measured fill requests that key. Require observed blocking and granted advisory identity, one 40P01 victim, explicit rollback by survivor and identical durable business/audit/Delta fingerprint. Then commit the fill, verify effects, exact replay and conflicting direct reading rejection without side effects. Pending CI; not proof of a naturally scheduled HTTP deadlock, not an integrated fix. No hosted DDL or approval.

### Verified FK evidence and derived-key fixture correction

Head 13b72cae80feb8a3366375d3197c557114754ccb: five workflows succeeded; PostgreSQL Integration 46231652387 failed in job 141248557999 before the derived-key race, with P0001 STOCK_ADJUSTMENT_REASON_REQUIRED during initial adjustment_in. Existing stock guard correctly rejects absent notes. Supply a nonempty fixture reason; do not change production RPC or relax assertions. CI job 141248558183 confirmed both incident FK tests. Derived-key candidate still unproven until the corrected fixture executes.

### Operational trigger full definitions (2026-11-29)

Read-only Staging recapture in `docs/security/pr359-cb-a-operational-trigger-definitions-20261129.json`: 67 direct noninternal bindings reference exactly 47 distinct function identities (corrects earlier informal count of 46). All 37 previously recorded definitions match their historical SHA-256; ten newly captured definitions independently pinned. All 47 deny effective anon/authenticated EXECUTE; service_role recorded individually, including explicit denial on financial fixture cohort freeze. New tests enforce identity set, old sources, hashes and negative gates. A newly captured locked-settlement guard takes pg_advisory_xact_lock(NEW.site_id); company-account publisher, supplier purchase revision and field-reader reconciliation are further call frontiers. No ownership, caller closure, global lock order or hosted approval. Pending CI.

### Verified derived-key contention and trigger definitions

Head c6cdf5369977acc7eec862f859130e36de9a314d: all six workflows succeeded. PostgreSQL job 141263211222 emitted both derived-key candidate acceptance markers (actual 40P01 with a fixture generator prelude, rollback, retry/replay and payload conflict rejection); CI job 141263211397 confirmed both trigger definition tests. This is not a naturally scheduled HTTP proof or an integrated lock fix.

### Qualified trigger call frontier and local prelock candidate

Read-only Staging recapture `docs/security/pr359-cb-a-operational-trigger-call-frontier-20261129.json`: the 47 trigger definitions contain 52 distinct qualified caller/name edges. The seven prior evidence files contain 107 unique function identities; only one target name was missing from that union. Recaptured three callees, two matching old hashes and one newly captured field-reader reconciliation definition. Company-account fan-out iterates branch sites then all-branch cursor anchors; supplier purchase revision delegates to ledger revision; field-reader reconciliation locks settings rows with no explicit ordering before updating subscribers/audit. Name coverage is not overload resolution or full execution closure. New CI tests validate source links, 52 edges and three pinned definitions. Added disposable prelock candidate: acquire actual derived reading advisory keys before fill obtains generator lock, observe competing direct reading waiting on exact key, commit fill and require conflicting payload rejection, correct durable effects and stable exact replay. This tests only fill-first measured levels with a cooperative fixture prelude; reverse ordering and broader lock families remain unproved. No production RPC changes or hosted writes. Pending CI.

### Verified prelock candidate and trigger call evidence

Head 9dcc5a8aad0c00f34cd781d697e81a7a551198ce: all six workflows passed. PostgreSQL job 141340076641 emitted PR359_REAL_FUEL_DERIVED_KEY_PRELOCK_COLLISION_COMMIT_REPLAY_CANDIDATE_PASS; CI job 141340076649 confirmed both trigger call frontier tests. No integrated lock change or global order approval.

### Reverse derived-key candidate and exact trigger bindings

Read-only Staging capture `docs/security/pr359-cb-a-operational-trigger-bindings-20261129.json` matches all 67 prior noninternal bindings. Stores pg_get_triggerdef display text with pinned SHA-256, event/timing bit masks and deferred flags: 27 BEFORE, 40 AFTER, 66 row-level, one statement-level, one initially deferred constraint (account transaction site guard). CI checks identity/definition/event consistency and rejects tampering/false approval. This is not an executable baseline or a transitive firing graph. Added disposable reverse contention schedules: standalone operating-hours reading holds its actual derived key while fill prelocks all three keys; first direct commit forces payload collision and rolls back fill; then direct rollback allows measured fill commit, correct stock and audit/Delta effects, stable exact replay. No hosted change. Pending CI.

### Verified reverse prelock candidates and integrated disposable candidate

Head 443a8c40cf85b043aca0bef54e8b97828cd93cad: PostgreSQL Integration 46274227756, job 141381730852, emitted all five derived-key markers, including both Reading-first conflict and rollback. CI, Security, Admin Guard and B5 passed; Docker Shadow was still running at this observation. Candidate patch now executes inside the actual disposable fuel fill function (not a caller prelude), after input validation and before the generator lock. Sort and deduplicate signed bigint advisory identities including fill key and only applicable reading keys. Exact replay may now wait on applicable derived keys before returning; this is a behavior to review, not an approved production contract. No changed payload/key/ACL intended. Compare function metadata excluding body and restore original definition byte-for-byte. Repeat existing fill-first and reverse business assertions on fresh fixture without caller prelocks. Pending CI. No migration, no hosted DDL, no approvals. Optional no-reading/hours-only scenarios, cross-tenant/site, cross-family collisions and HTTP boundaries still need proof.

### Verified integrated candidate and optional reading matrix

Head c5c465a3ebf9e669e9fbfaef5159665614f6b5ee: PostgreSQL run 46274997690 job 141384139319 emitted all three integrated contention PASS markers and PR359_REAL_FUEL_INTEGRATED_DEFINITION_RESTORED_PASS. Global lock approval remains FALSE. Added four actual RPC combinations (none, paired levels, hours only, all readings), checking actual granted bigint advisory identities including absence of unused reading locks, stock/cost, readings, audit, Delta projections, exact replay and payload conflict fingerprints. Added wrong tenant/site generator-scope rejection; not authenticated tenant isolation. Candidate remains disposable; pending CI. Financial review distinguishes settlement lock families, supplier revision and company-account Delta scope fan-out; no hosted DDL or approval.

### Verified optional matrix; replay wait and mixed stock candidate

Head 24a3a2b29716d56b1b23859795256d6497cff3d9: all six workflows succeeded. PostgreSQL run 46275834769 job 141386787518 emitted OPTIONAL_LOCK_MATRIX_PASS, SCOPE_GUARD_PASS, all three integrated contention markers and DEFINITION_RESTORED_PASS. Added deterministic committed exact replay wait on the actual derived advisory key, requiring identical effects before and after, and reran real stock adjustment vs measured fill contention with the modified function (rollback, committed overspend rejection, valuation, six derived readings, audit and Delta projections). Pending CI. No unlocked replay optimization, no hosted DDL or global order approval.

### Verified measured stock and replay wait; D4 source guard composition

Head 4c43270cead429eac459465f671a2bbaf2ab7aa0: all six workflows passed. PostgreSQL run 46279896889 job 141399456178 emitted committed replay derived wait, stock rollback/replay/overspend, measured stock Delta replay and restored-definition PASS. Added read-only Staging fuel ledger table/column ACL and incident outbound FK evidence plus narrow lexical mutation query. Service-role append-only direct grants do not establish indirect immutability. The maintenance fixture does not load D4; compose the actual versioned D4 guard with the modified actual fuel function and a deliberately minimal close-status table/transaction. Observe exact month key wait, rollback then fill/Replay, commit then reject and unchanged effects. This does NOT execute the real close RPC or full statement; full financial close remains FALSE. Pending CI. No hosted writes.

### D4 source guard verified; independent Delta producer/reconciliation fixtures

Head adff5b61798df27a56b133509e094ead7f0523e1: all six workflows succeeded; PostgreSQL run 46280963348 job 141402795837 emitted D4_GUARD_ROLLBACK_REPLAY_PASS, D4_GUARD_COMMIT_REJECT_PASS and DEFINITION_RESTORED_PASS; full financial close remains FALSE. New CI-only script exercises actual company-account transaction triggers on distinct branches of a shared account, observes real blocking, compares latest published row against fresh projections for all four branch/all anchors, and explicitly records MATCH or STALE for concurrent commit. STALE is not an approval. It also tests actual supplier revision helper concurrent rollback/commit cursor increments, not full producer closure. Existing field fixture adds profile-trigger rollback across settings/subscribers/audit with full fingerprints. Pending CI. No hosted changes.

### Company Delta stale reproduction and candidate; supplier actual producers

Head 2bd4ac47ac815e5636efe4d6f897c68be6bad0ac: all six workflows succeeded. PostgreSQL run 46281861200 job 141405621492 reported company rollback MATCH but concurrent commit STALE; supplier helper commit/rollback and field reconciliation rollback PASS. This is a proven open defect, not accepted synchronization. New disposable candidate takes a tenant-scoped advisory lock before publication reads; strict MATCH required for commit/rollback and relink, tombstone and live projections required for unlink. Original definition and metadata restored. Added actual purchase confirmation RPC contention and cursor/audit/ledger/replay assertions. Pending CI. No production migration or global ordering approval.

### Company candidate narrow PASS; new late-lock inversion and supplier receipt tests

Head 648c0d7c2225ff16c3c826150f4e7070625c63ea: all six workflows passed. PostgreSQL run 46296869581 job 141452730104 confirmed original STALE, candidate COMMIT/ROLLBACK/RELINK MATCH, UNLINK PASS, definition restored; supplier actual purchase confirmation concurrency/replay PASS. New CI test forces a real cross-account row/advisory inversion with two transactions, requires 40P01 and unchanged committed fingerprints, then tests caller-side prelock before any source rows as a protocol only. Added actual receipt RPC contention, valuation, ledger, audit, cursor and replay checks. Pending CI. Candidate release and full producer approval remain FALSE.

### Late-lock inversion verified; actual manual movement and transfer composition

Head 9c8da615b12c81cefc83e33f842861cf493125ef: six workflows passed. PostgreSQL run 46298024805 job 141456334319 emitted late-lock inversion reproduced, atomic rollback, caller prelock protocol PASS, purchase receipt concurrency/replay PASS and restored company publisher definition. New disposable composition loads versioned idempotent movement/transfer RPCs into the existing real Delta fixture with explicitly synthetic missing supporting tables. Both candidate RPCs acquire the tenant advisory lock before operation-key/account locks, run as service_role, verify exact lock wait, rollback, opposite transfers, balances, operation ledger, audit, scoped Delta, replay/conflict and definition/metadata restoration. Pending CI. Replay also waits for tenant lock; cross-family and full caller closure still open. No hosted writes.

### Verified actual company RPC composition; replay and overspend frontier

Head 248432dabee884ee1afdbfb4ea368a681bec78f9: PostgreSQL Integration 46298880046 / job 141458978874 emitted PR359_COMPANY_ACTUAL_RPC_PRELOCK_CONCURRENCY_REPLAY_PASS, PR359_COMPANY_ACTUAL_RPC_PRELOCK_CONFLICT_PASS, PR359_COMPANY_ACTUAL_RPC_DEFINITIONS_RESTORED_PASS; original STALE and late-lock inversion remain characterized, supplier confirmation/receipt PASS. At observation CI, Security, Admin Guard and B5 passed; Docker Shadow still running. New disposable assertions require actual committed movement and transfer replay to wait on the exact tenant advisory key, return original IDs, and leave fingerprints unchanged. Add effective ACL, changed-transfer-payload and wrong-branch negatives; add concurrent withdrawals that individually fit the initial balance but collectively exceed it, requiring rejection of the second and matching scoped Delta, ledger, audit and replay. Pending CI; fixture-only, no performance benchmark, hosted write, global ordering or caller closure approval.

### Verified company RPC negatives and supplier payment/reversal contention

Head 6dcc04f8f49d4c12f4dffb1c6424f39d16be1db5: all six workflows succeeded. PostgreSQL 46299667784 / job 141461434376 emitted COMMITTED_REPLAY_WAIT_PASS, SCOPE_ACL_CONFLICT_PASS, CONCURRENT_OVERSPEND_REPLAY_PASS and restored definition PASS. Added actual supplier single/batch payment and flexible reversal RPC concurrency assertions in the existing disposable maintenance fixture. Dedicated cash account, independent sessions, rollback then commit, exact revision increments, payment/allocation/cash/ledger/audit reconciliation, committed replay fingerprint, concurrent over-allocation rejection and same-payment reversal exactly once. The supplier fixture uses its existing SQL test role and revision-only supplier stream; it does not compose actual company Delta, HTTP permissions or the full financial close. Pending CI. Global order and supplier full-producer approval remain FALSE. No hosted writes.

### Verified supplier payment producers; return and field-reader contention

Head ba78a7702d56ac13507c408e32d2a398cd8b427e: six workflows passed. PostgreSQL 46300796262 / job 141464982591 emitted SINGLE_BATCH_PAYMENT_CONCURRENCY_REPLAY_PASS, CONCURRENT_OVERALLOCATION_REJECT_PASS and BATCH_REVERSAL_CONCURRENCY_REPLAY_PASS. New actual return RPC races exercise rollback vs cash refund, return vs payment outstanding guard, same-line over-return rejection, stock quantity/value, supplier ledger, cash, audit, revision and exact replay fingerprints. Separate actual field fixture adds second site and concurrent membership/profile reconciliation, rollback and commit with tenant isolation. These do not establish global lock order, full company Delta composition, hosted acceptance or supplier producer closure. Pending CI. No hosted writes or migrations.

### Verified return and multi-site readers; mobile and C4 cross-source races

Head f7443d22de2f835b687331883ac20f99ba20a8a0: PostgreSQL 46301731119 / job 141467927917 emitted SUPPLIER_RETURN_PAYMENT_CONCURRENT_BALANCE_PASS, SUPPLIER_RETURN_STOCK_REFUND_CONCURRENCY_REPLAY_PASS and FIELD_MULTISITE_MEMBERSHIP_PROFILE_CONCURRENCY_PASS. CI/Security/Admin/B5 passed; Docker Shadow in progress at observation. New actual mobile RPC vs reassignment tests cover transfer commit rejection, transfer rollback acceptance, reading-first commit then owner transfer and original-actor replay fingerprint. New C4 close vs D4 guarded stock/purchase source tests use existing D4 disposable database with synthetic aggregate, cover stock-first blocker rejection and close-first purchase rejection, snapshot fingerprint and same-checker replay. These are not full financial statement or Android runtime acceptance. Pending CI. No hosted writes or gate changes.

### Verified mobile/C4 races; cross-family supplier lock inversion candidate

Head 628216f7cf365194a964228e1054ba8fc735d117: all six workflows passed; PostgreSQL 46302709797 / job 141471012700 emitted FIELD_MOBILE_TRANSFER_COMMIT_ROLLBACK_PASS, FIELD_MOBILE_READING_FIRST_REPLAY_PASS and D4_ACTUAL_CLOSE_STOCK_PURCHASE_RACE_PASS. New three-backend test composes actual single and batch payment RPCs, with a purchase-row barrier and observed pg_blocking_pids plus exact raw account advisory wait. Original is expected to reproduce native 40P01 from batch supplier FOR UPDATE versus single-payment FK KEY SHARE; require no durable effects. Test-only candidate moves supplier lock behind account lock and requires both rollback and commit, balance/allocation/ledger/audit/revision and replay invariants, exact original definition and metadata restoration. Pending CI; do not infer a production fix or global order. No migration/hosted writes.

### Verified supplier FK lock inversion; opening payable and mixed allocation

Head 0779616cdd9d8c6622c137c8fbe2ec2dd091d7d0: all six workflows passed. PostgreSQL 46303718499 / job 141474211326 emitted SUPPLIER_SINGLE_BATCH_FK_LOCK_INVERSION_REPRODUCED, SUPPLIER_SINGLE_BATCH_INVERSION_ATOMIC_ROLLBACK_PASS, SUPPLIER_ACCOUNT_BEFORE_SUPPLIER_CANDIDATE_PASS and SUPPLIER_BATCH_DEFINITION_RESTORED_PASS. The candidate remains test-only. New disposable coverage adds actual opening-balance creation/replay and changed-payload rejection, mixed opening/invoice batch allocation across separate cash accounts, rollback, compensating reversal and concurrent over-allocation rejection. Assert exact supplier revision changes, payable/ledger/cash reconciliation and replay fingerprints. Pending CI; no hosted writes, migration or global-order approval.

### Verified mixed supplier allocations; actual supplier/company cash Delta composition

Head 49bd050055db8da3952382651efb29cb7ffc2824: all six workflows passed; PostgreSQL 46305309551 / job 141479181135 emitted SUPPLIER_OPENING_BALANCE_CONCURRENCY_REPLAY_PASS and SUPPLIER_MIXED_OPENING_ALLOCATION_REVERSAL_CONCURRENCY_PASS. New disposable composition extracts original versioned Company Delta, source-site resolver and audit/deferred guard routines, adds only missing supporting schema and loads actual idempotent cash RPC migration. Exercises supplier payment vs manual withdrawal on one shared account across two sites, rollback, concurrent overspend rejection, same-key replay, reversal, branch scope and latest published rows vs live projection. Empty unrelated source tables and SQL fixture role are not proof of all producer/caller/HTTP coverage. Pending CI. Global order, full composition and rollout remain unapproved; no hosted writes.

### Verified supplier cash composition; mixed batch versus actual transfer

Head 324677b5b193b451f5e44e65544c2795f7cc3aef: all six workflows succeeded. PostgreSQL 46306315996 / job 141482345266 emitted PR359_SUPPLIER_COMPANY_CASH_DELTA_CONCURRENT_OVERSPEND_PASS and PR359_SUPPLIER_COMPANY_REVERSAL_BRANCH_DELTA_REPLAY_PASS; full composition and global lock order remain FALSE. New coverage composes actual mixed opening/invoice batch payment with actual cross-branch two-account transfer on the shared cash account; independent transaction rollback then commit, competing transfer rejection, allocation/ledger/audit, transfer pair/site checks, both accounts' scoped Delta, reversal and replay fingerprints. Pending CI; fixture-only, no hosted writes or migrations. Refund, account-link races and other writer families remain open.

### Verified mixed supplier batch and transfer; actual refund/link frontier

Head 8a03dd17133d20348f4a39618c485adf7fcaee0b: six workflows succeeded. PostgreSQL 46307350760 / job 141485627562 emitted PR359_SUPPLIER_COMPANY_BATCH_TRANSFER_CONCURRENT_OVERSPEND_PASS and PR359_SUPPLIER_COMPANY_BATCH_TRANSFER_REVERSAL_REPLAY_PASS. New disposable coverage adds a fresh fully paid and received purchase, actual supplier cash refund versus cross-branch withdrawal (rollback rejection, commit, stock valuation, ledger, audit and replay). Characterize original publisher during unlink versus another actual refund, report MATCH or STALE without promoting either to global approval. Check fresh unlinked branch rejection, relink and explicit fixture republish, replay fingerprint. No hosted writes, migration, or gate changes. Pending CI.

### Verified refund composition; original unlink/refund STALE and cross-family early prelock candidate

Head c3fd006e02fc8c02b265e9d883c1fdf5d82f1fe6: six workflows passed. PostgreSQL 46308550201 / job 141489417083 emitted PR359_SUPPLIER_COMPANY_REFUND_WITHDRAWAL_CONCURRENCY_REPLAY_PASS and PR359_SUPPLIER_COMPANY_REFUND_LINK_SCOPE_REPLAY_PASS, but also ORIGINAL_REFUND_UNLINK=STALE. New disposable candidate prepends the exact tenant advisory key to six real payment/batch/reversal/refund/movement/transfer RPC bodies before any source locks. The link writer uses explicit SQL prelock (protocol surrogate, not actual HTTP route). Require observed tenant-10 advisory waits, rollback and commit unlink/refund, tombstone, relink/movement, cross-account batch/deposit and transfer, reversal and replay fingerprints; restore definitions and metadata. Pending CI. No release approval, global ordering or hosted repair; other source families and real link callers remain open.

### Correct catalog metadata query before candidate execution

Head 0c1caf78143e3954b427533e0db2e08e50460b2a: CI, Security, Admin Guard, B5 and Docker Shadow passed; PostgreSQL 46396139073 / job 141770507900 failed with SQLSTATE 42703 before candidate installation because the metadata query used nonexistent pg_proc.prostrict rather than pg_proc.proisstrict. Earlier refund/unlink STALE and prior fixture assertions were reproduced. Correct the catalog attribute, retain all existing metadata comparisons and candidate concurrency assertions, require six routines before capture/install and emit a distinct install/metadata marker. No candidate concurrency outcome is established by the failed run. Pending CI; no hosted changes or gate changes.
