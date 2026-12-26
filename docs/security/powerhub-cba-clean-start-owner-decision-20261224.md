# PowerHub CB-A: clean-start baseline decision

**Decision (2026-12-24, 17:03 Gaza):** The platform owner selected the clean-start route. Start from the independently restored repaired candidate on an empty launch database. Keep the original migration history and its failure evidence archived; do not import trial tenants, identities, balances, payment, or queue rows from either hosted trial database.

## Exact evidence for the selected starting point

- Integration PR #363, commit `d051efce731e12eaf99233674a50292dfd0fb7ca`, tree `cd217a38fbdbfb9bcb4514b8b56e31f086536615`.
- [Independent restore and composition, run 51592589640](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/51592589640). Verified baseline candidate artifact `17771882096`; GitHub artifact digest `sha256:d50e2b97f3d509e053ec66c7577a8cf27a2f397061055a91416cd490c6877518`. Preserve/pin by digest, not by run name. The digest is for the GitHub artifact, not an inner archive.
- [Unified run 51592589576](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/51592589576) succeeded while reporting `CB_A_FINAL_ACCEPTANCE=FALSE`. Isolated run 51592589582 and broader regression run 51592589647 also succeeded on that revision.
- Original historical replay remains `HISTORICAL_REPLAY_ACCEPTANCE=FALSE`. Original history is not the chosen launch install path; its archival integrity remains required. Repaired replay is not original replay.

## Fail-closed launch boundary (conditions, not approval to execute)

1. Build from the verified repaired package, not a dump of either trial database. Reverify archive manifests, candidate provenance, dependency/role/ACL/RLS parity and independent restore on the chosen release revision. Preserve historical artifacts separately; defer executable ownership changes until independently approved.
2. Use only approved reference and knowledge seed contents before operations begin. Require an authorized Auth-linked launch author; do not transfer trial user identities. Verify runtime records, financial transactions, leases and queues start empty; no opening balances are copied from trial records.
3. Require a distinct target identity and new target-scoped credentials. Inventory caller/worker producers and ingress on both hosts; prove legacy trial workers, credentials, schedules, and callbacks cannot write to the clean target. No legacy trial-row reconciliation is needed **only after** the isolation and empty-start conditions are proved. The new system must still pass V2 preflight before enabling messaging; do not repoint or trigger real providers to obtain proof.
4. Keep CB-A engineering gates separate: unified receipt/GL evidence, payment visibility on the clean path, remaining lock-order/caller closure, exact installed dependencies, and release ownership. The matched hosted operational rehearsal is owner-deferred, not run, and not passed; do not provision or request it as part of this stage.
5. This decision authorizes baseline selection only. It does not authorize deployment, merging to main, hosted changes, deletion, trial credential or worker changes, provider traffic, message sends, releases, ownership transfers, or any final acceptance flag.

Current decision: `CLEAN_START_ROUTE_OWNER_APPROVED`. Current stage: `CB_A_FINAL_ACCEPTANCE=FALSE`; CB-B not started.
