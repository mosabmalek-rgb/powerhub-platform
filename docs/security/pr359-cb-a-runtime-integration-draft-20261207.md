# CB-A executable integration draft (A1/A2.1), 2026-12-07

**Unlinked, untested, not approved. Do not merge, deploy, or apply this SQL to hosted environments.**

Parent: `30c7602e83a29b5de1002665d99f2af4aac5f63b`. Repository-only schema basis, not current deployed catalog evidence.

- A1: real-table SQL resolver and summary contract with nullable quota/remaining, reusing the same candidate entitlement semantics. This is only the read-side SQL; actual writer, admin, owner and UI integration is still required, as are source and lock approvals.
- A2.1: executable draft against `public.payments` and `public.powerhub_message_automations` plus the actual payment scheduler page caller. Journal capture occurs inside the payment transaction, without a historical backfill. A2.2 atomic link/queue and A2.3 attempt fencing are **not** implemented in this draft. Do not activate this caller independently.
- Provisional choice: record eligible automations at first completion, including scheduled ones. Re-enable of an originally eligible automation can resume its backlog; new automations do not inherit backlog. Cancel/refund excludes fresh discovery while status is not completed; first-event identity is retained on recompletion. These choices need product and independent review, including concurrent automation state changes, payment deletes/reuse, scope immutability and historical pending-event drain at cutover.
- The page excludes messages already associated with another occurrence and retains same-occurrence persisted messages for the existing accounting path. Verify malformed/mismatched historical operations cannot be hidden by this filtering before approval. No approval flag or source pin changes.
- Full production schema disposable execution, role/trigger inventory, query plan/index measurement, updated scheduler mocks, actual concurrent integration tests and HTTPS acceptance are outstanding. The script is outside the release migration directory; conversion to an approved forward migration requires reviewed DDL and ACL/RLS. No fallback to created_at is intentionally proposed.

## Follow-up draft — real run-table attempt ownership

The three multi-session fixture markers were observed on 30c7602e83a29b5de1002665d99f2af4aac5f63b, PostgreSQL run 47860222657/job 146771997100; all six workflows succeeded. No runtime approval. The draft now includes additive v2 claim/touch/finish RPCs on the real automation run table, UUID identity generated in the actual worker, and exact-attempt finalization read-back. It removes the unused previous-run lookup for the journal-based payment path. Historical message page filtering now only hides well-formed matching messages from another occurrence. SQL execution restricted to pr359_runtime_integration_test. Existing legacy workers must be drained before any cutover; queue writes still require the same transaction fence, so this is not complete A2.3 or deployable. Cross-session, all-status, and caller tests against the full schema still required. No source pin, approval flag or hosted mutation.

## Follow-up draft — atomic prepared page

The periodic worker now renders without persistent link writes, then submits each prepared page to one attempt-fenced RPC. The RPC verifies operation identities, scoped source records, current attempt, and active template; it creates optional link/audit and message in one transaction, preserves existing rows, and checks the lease again before commit. The provisional lock key, source-row locking order, template/recipient staleness policy and compatibility with all legacy writers need independent review; the SQL trusts the service-side renderer to bind the generated URL to its hash. Payment historical replay behavior still needs reconciliation if invoice association changes. Page-wide rollback and response-loss reconciliation, full schema execution, scheduler mocks, load and cross-session tests are pending. No hosted changes, no release migration, no source repinning. Do not link or activate independently of the remaining quota integration and review.

## Follow-up draft — A1 leaf writer and owner quota wiring

The exact successful fixture anchors are reused for plain/offline-numbered and opening-reading writer composition in the disposable SQL draft. Deposit composition, bulk, lifecycle and global ordering remain to be reviewed against the full schema (do not deploy the partial writer changes). The owner read caller now requires the v2 summary, rejects malformed/ambiguous rows, and represents unlimited as null rather than a numeric sentinel. The creation caller no longer rejects at an advisory preflight before the authoritative replay branch; existing writer parameters are preserved with nullable limit only in this unlinked draft. Owner alert refreshes count/limit together; the existing zero-limit alert policy is unchanged and needs review. Both owner quota cards represent unlimited explicitly and the dashboard has a regression test for zero versus unlimited. Admin report wiring, disabled-feature UI, legacy cache compatibility, exact writer definitions, source review and existing mock/source-assertion updates are pending. No full schema execution or new CI asserted. Source pins are unchanged; the changed powerhub.ts must be independently reviewed before linking.

## Follow-up draft — admin quota and remaining writer composition

Admin detail, feature matrix and owner usage report now consume the exact same v2 summary with bounded concurrency of eight. The report derives subscriber count and limit from one row rather than independent observations; other resource quota behavior is unchanged. Owner and admin cards distinguish unlimited from zero and owner cards indicate disabled admission. Admin feature detail retains explicit null rather than falling back to the catalog. Restore and bulk use guarded catalog patches that preserve the existing function ACL and unrelated body; any mismatch aborts the disposable transaction. Deposit delegation and exact full-schema anchors must still be verified. Report row limits for unrelated data are unchanged. Full integration, source pins, actual caller/mocks, and SQL execution remain outstanding; no release or hosted action.

## Local focused verification and historical-operation alignment

On 2026-12-07, independently copied the exact TypeScript quota helper from d6ebd9b37b2019305a293172b681c76bd0788ada and verified its Git blob with git hash-object: ae9e88c01dcea3cc51509b394dfd6215024acf3a. Local tsc --noEmit --strict --target es2022 passed. Node 22.16.0 --experimental-strip-types executed 369 test scenarios/checks (180 valid policy combinations, 180 rejected inverted admission combinations, 7 malformed responses, 2 bounded-concurrency/dedup assertions); peak 8. Output {"checks":369,"peak":8,"pass":true}. The dependency-free reproduction is included with only the import path adapted. This is NOT a full repository CI run. PostgreSQL and Docker were unavailable locally. Source-review gate remains intact; no pin changed. No new PR/branch with hosted preview or production side effects was created.

Aligned page discovery, historical replay and atomic queue verification to require matching invoice association, operation key, automation and valid occurrence payload. A changed invoice association is treated as an explicit unresolved conflict, not silently ignored or resent; product review of legitimate later allocation/deallocation remains necessary. These scheduler/SQL modifications are untested. Full schema and current mock/source-test integration remain blockers. The stable PR359 head was still 30c7602e83a29b5de1002665d99f2af4aac5f63b at verification; candidate was five commits ahead and zero behind.

## Isolated CI first execution

Run 47867287962 on e19f15ea15892e4f25933956cd2fada8c9529709: quota parser 369 checks passed; focused Vitest 2 files / 7 tests passed. Full TypeScript failed TS2345 at payment subscriber ID array (inferred unknown[]); PostgreSQL 17 failed compiling queue RPC because of truncated regex anchors/quotes. Fixed explicit Set<number> and restored both anchored patterns. Added stale-finalization and invalid-link-hash assertions. No test result claimed for the revised commit until the new run is observed. Full schema and review still pending. No source-pin or release flag changes.


## Verified mixed-writer composition evidence — 2026-12-09

On 92552a33eb47565c93511005cb716006aefa98db (historical job 148118085757, run 48250101724), and again on 7145eafee06371d5aef7f8fbc5573ece737991d6 (job 148121724678, run 48251196347), all six directional mixed-admission cases passed with observed advisory lock contention: plain/opening, opening/plain, offline/deposit, deposit/offline, restore/bulk, bulk/restore. This covers all six writer types but not all possible pairs or replay permutations. Runtime role, positive automation and payment visibility groups also passed. The historical job remained red; original replay is not accepted. The late synthetic pending payment failed the existing payment split check before the discovery assertions ran. ba0b2b90037c13ae6e3dfabf78e0c0b5e65b237c corrects the fixture classification and adds a sequential lease recovery test, not full concurrent producer acceptance. Its isolated and broader caller workflows passed; its PostgreSQL run 48256760197 was still running at verification.

This batch adds independent tenant fixtures for exact retry at full capacity after a second, different writer consumes the last slot. The three modes check opening reading identity and timestamp, offline number claim identity, and deposit payment/account/ledger cardinality, as well as unchanged quota and operation journal. These are unexecuted until PostgreSQL confirms their markers. No release migration, source approval pin, hosted write or CB-A final acceptance flag is changed.


## Verified capacity retry and lease evidence — 2026-12-09

On ba0b2b90037c13ae6e3dfabf78e0c0b5e65b237c (run 48256760197, job 148140323803), expired lease replay and late-status discovery both passed, with all six contention cases green. On 3d06655ef408259197b5486bcd5b9e6c602b5cfb (run 48258015996, job 148144466513), all three exact-capacity retry modes (opening/offline/deposit) passed, and the previous A2 and contention markers repeated. Both isolated and broader workflows on 3d06655 passed. The original historical replay remains red. No financial approval acceptance for the synthetic old payment or concurrent producer acceptance is implied.

This follow-up extends the late-status characterization to commit the actual newer payment's queued receipt and completed first occurrence before the old source completes. The next occurrence must contain only the late source, with the newer message retained exactly once; the synthetic old source is not enqueued or delivered. New assertions remain pending until observed in PostgreSQL. No hosted changes or approval flags.


## Candidate A5 metadata comparison — 2026-12-09

Platform 44a2c3633cc27c9dc53dfdb0414a79aebfdc83ee: isolated and broader CI passed; historical job 148149451116/run 48259490454 emitted the 624-migration candidate execution, capacity replay, expired lease and late-only rediscovery markers. The original replay remains failed. Android 9f0383c0eea3a3732a2345e15f43784af8c73387 passed Android CI 48259337424 (pull_request event, job 148148920421). This is build/test evidence, not real device or HTTPS acceptance.

Extend the disposable template-copy comparison to column/default, constraint, index, trigger, policy and local dependency catalog rows. Observe database owner/ACL, selected database properties and database-specific role settings separately, without logging values or making changes. Matching local metadata does not establish hosted identity, ownership or dependency closure; a measured difference remains unresolved. Malformed observations abort the candidate composition and the existing cleanup protocol remains. New CI evidence is pending. No source pin, release migration, approval flag or hosted state changes.


## Candidate A3 inventory and A5 type correction — 2026-12-09

On 3be1be6f76ece207893f793b790a5dd623a3d6c7, isolated and broader workflows passed. Historical job 148154481516/run 48260973686 reached the 624-migration candidate marker and then failed the expanded catalog query because concatenation of PostgreSQL internal "char" dependency type was ambiguous. Explicit text cast corrects this query only; no catalog comparison is claimed for the failed run.

A3: extend the existing pinned lexical caller inventory with 12 named candidate RPC contracts and separate per-contract literal-call and mention evidence. Run the inventory and its tests as an independent job, retaining exact commit and blob provenance; missing candidate references fail the inventory. This does not resolve nonliteral calls, generated sources, indirect SQL dependencies, runtime behavior or global lock order. Historical evidence pins remain unchanged. No hosted action or approval flags.

## Concurrent queue candidate — 2026-12-09

On de921ba8664cf64e38687645f7ebe6ccddb87a12 the isolated checks and six broader jobs passed. Caller inventory job 148157733843 recorded 88 reference identities, 109 matching files, 43 literal target candidates and nine nonliteral/unparsed candidates. This is lexical evidence, not full caller acceptance. Historical run 48261941106 was still running when this batch began.

New independent disposable fixture creates a real payment and claims a run, then submits the identical prepared page from two local sessions. Require observed blocking, no visible message before commit, one after both commits, successful finish and exclusion from the next occurrence. No delivery, hosted access, release DDL or flags. This tests same-attempt concurrent exact retry; different-attempt expiry and full global lock ordering remain separate. New markers require real PostgreSQL evidence.

## Exact nonliteral source reconciliation and A5 observation — 2026-12-09

Historical job 148157734432/run 48261941106 on de921ba8664cf64e38687645f7ebe6ccddb87a12 passed expanded template catalog parity and all then-present candidate runtime groups. Local database metadata observed acl_owner=f, properties=t, role_settings=f; original replay remains failed. No inference about hosted database settings. This batch separates owner equality and ACL equality; observed differences remain unresolved without any mutation.

Author source inspection of the nine lexical nonliteral sites across five files on 3fd36547dd89bf332e67f6d2e1214bc51413ae09 found five sites with unchanged historical blobs and four in the changed server/powerhub.ts blob. The three inline unions remain at the same lines; the subscriber local union moved from 2867 to 2877, with the deposit invocation a separate literal site. Support helper has only its declaration in the exact file, maintenance wrapper targets checked, storage site is a type declaration. The separate source-review packet records these exact current identities and target candidates; the inventory now fails on missing, changed or stale sites. Historical review pins are not replaced. This is author-side lexical target reconciliation only, not complete authorization, runtime or lock-order closure. New CI required. No hosted changes or approval flags.

## Verified concurrent queue, source review and metadata diagnostics — 2026-12-09

On 3fd36547dd89bf332e67f6d2e1214bc51413ae09 (historical job 148161301185) and d1d076248a86ac7bd7f28bbb7adcda83b9a02386 (historical job 148165527489), real same-attempt queue contention and one-message replay passed. On d1d0762, all ten isolated/broader jobs passed, including source-bound nonliteral sites 9/9. Expanded local catalog comparison passed; owner and selected properties match, raw database ACL and database-specific settings differ. Original historical replay remains failed.

This follow-up aligns canonical cycle identity whitespace and browser inward lower-bound validation with the accepted Android candidate. Adds tests for malformed keys and pre-epoch boundaries. These are limited contract regressions, not real integrated runtime acceptance. A5 adds read-only counts of normalized direct/default grant tuple and per-database setting differences; no names, identities, values, grants, or settings are disclosed or changed. No effective inherited privilege or hosted parity approval is claimed. All new results are pending exact-head CI; no source review pins or approval flags changed.

## Compound opening/deposit replay candidate — 2026-12-09

On 3fcc96975451a0c4b7bb3e8ece76aaaa55b3682f all ten isolated and broader jobs succeeded. Source-bound nonliteral census 9/9. Historical job 148172502263 still running when this batch began. New eighth quota fixture exercises the actual combined subscriber creation, opening reading and security deposit RPC, then consumes the second slot via a plain writer and retries the exact original operation. Require identical opening and deposit IDs, reading instant/value, one approved zero-consumption baseline, one receipt/account/ledger row, unchanged quota, two operation journal entries and no invoice. This is exact retry, not altered-intent refusal, legacy replay reconciliation or GL acceptance. Pending exact-head execution. No hosted changes or approval flags.

## Compound rollback and retry candidate — 2026-12-09

On 3fcc96975451a0c4b7bb3e8ece76aaaa55b3682f historical job 148172502263 confirmed source-only direct/default grant tuples 5, clone-only 0, source-only database settings 2, clone-only 0; no hosted equivalence or changes. Candidate runtime groups and catalog comparison passed, original replay remains failed. On 4a4d5b89ab002438f41fa76c5829e935e20aef81 ten isolated/broader jobs passed; its compound capacity SQL was still running at verification.

Add ninth local quota fixture with real compound operation, force subtransaction rollback after verifying actual effects, verify no business rows/operations/mobile journal residue and unchanged quota, repeat the exact original operation then replay it and assert one reading, payment, account transaction and liability ledger entry, two journal entries and no invoice. This is an isolated subtransaction rollback test, not proof of every failure point, changed-intent validation, legacy reconciliation or GL acceptance. Pending PostgreSQL execution. No hosted changes or approval flags.
