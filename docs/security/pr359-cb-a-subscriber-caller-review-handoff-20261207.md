# CB-A subscriber caller source-review handoff — 2026-12-07

Status: **pending independent review; not accepted; no release authorization**.

## Candidate and known-good checkpoint

- Reviewed runtime baseline: `7af7bb1ed8118c1a1da7c077994b6c890e458653`; all six workflows succeeded.
- Candidate: [`1b717316fabb50bd75913d17c0f119c646654fea`](https://github.com/mosabmalek-rgb/powerhub-platform/commit/1b717316fabb50bd75913d17c0f119c646654fea). It is retained in the branch history; restore the previously reviewed runtime source and paired test file while review is outstanding.
- `server/powerhub.ts`: reviewed blob `4a19352875df5553c7e98689eacaf29a19925f51`; candidate blob `2610affcccbe0459c43730d34a33b4cfa3aa08c8`.
- `server/powerhub.core-lists-supabase.test.ts`: reviewed blob `ec3009e3849602a9ea9f55586f7a69656bb4b3c6`; candidate blob `17cd65a17caacf71bd4d793ed53efab72cde97fb`.
- [CI failure](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/47788602087/job/146524938751): the nonliteral caller source-review inventory rejected changed source identity. The four existing nonliteral candidates in this file remain nine total across five files in the report; this does not establish the correctness of the changed source. New functional tests were not reached. Native Chromium job 146524938288 succeeded. PostgreSQL 47788602251, Security 47788601972, B5 47788601955 and Admin Guard 47788601997 succeeded; Docker Shadow 47788602044 was in progress at preparation time.

## Review scope and decisions required

The candidate adds best-effort advisory blocked-attempt recording at the existing online quota refusal and explicit business-error translations for subscriber entitlement and lifecycle refusals. It does not change authorization, admission criteria, current quota metadata, or replay semantics. The additional preflight database reads and potential audit write must be reviewed for latency, failure behavior and deduplication. Check that no create writer is invoked on refusal, no alert failure changes the refusal outcome, and all error classifications retain their intended client behavior. The candidate contains targeted regression tests for these assertions, but no successful execution of those tests is asserted.

This change is not a substitute for coordinated authoritative quota/intent integration. Review the subscriber caller together with the selected database contract, compound writer and historical replay policy, and verify the actual source inventory, including unchanged nonliteral calls, before any future reviewed pin update. Keep the negative approval flags and existing reviewer requirements. The earlier [mobile cycle handoff](pr359-cb-a-mobile-cycle-review-handoff-20261206.md) is also pending; combine independent review scheduling, not approval semantics.

## Required next evidence

1. Independent reviewer disposition of the exact candidate and any revised candidate, recorded against the applicable source identity.
2. Coordinated caller/database behavior review for fresh admission, verified replay, legacy reconciliation and scope checks; no reliance on advisory read alone.
3. Execute focused functional tests and full repository CI on the exact reviewed integration head. Verify cross-session capacity behavior and the applicable browser/Android acceptance separately.
4. Preserve the existing release boundaries: no hosted changes, no repair activation, no merge, no claim of full caller, ownership or global lock-order approval from CI.

The source-review gate, its inventory and pinned review evidence are not modified by this restoration.
