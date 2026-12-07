# CB-A — independent review handoff: mobile cycle validation candidate

Status: PENDING INDEPENDENT REVIEW. Prepared 2026-12-06. No signature, ownership promotion, authorization approval or release decision.

## Exact review scope

- Current green platform checkout: `a8a254db4108977abac6ebb21d5f4b6b8c6b9c8a`.
- Reviewed-source base: `9732d97ddc1e09c8242b4253332f7afd927d3809`.
- Deferred candidate: `1356790d7e0aa9781ce5d3c838e5239dda2d1a71`.
- Current/base mobile API blob: `b1dc71a6be81565298236c6239c56911f5c95e71`.
- Candidate mobile API blob: `a9c8a3a21510204596c91f342e1516e5a2be911f`.
- Base route test blob: `07373d384354e132ce65c3a312f27069d43fac67`.
- Candidate route test blob: `32945dceefc7099215032c5ae922a785d589eeff`.

[Candidate comparison](https://github.com/mosabmalek-rgb/powerhub-platform/compare/9732d97ddc1e09c8242b4253332f7afd927d3809...1356790d7e0aa9781ce5d3c838e5239dda2d1a71)

Direct source comparison found the bytes before and after resolveMobileReadingCycle identical between base and candidate. The changed function validates returned cycle identity, explicit-offset timestamps and ordered bounds; it preserves original timestamp strings on success. The RPC and its parameters are unchanged. This is a limited author-side source comparison, not an independent security review or proof of all runtime callers.

Four existing call sites in the base (lines 640, 758, 835, 910) require review together. Check error propagation and consistency of cycle metadata at each site.

## Required review and acceptance before reintegration

- [ ] Independent reviewer verifies the exact source and test blobs and the candidate diff, including unchanged session/authentication code and all four callers.
- [ ] Verify explicit-offset timestamp grammar and actual PostgreSQL-returned precision. The candidate compares JavaScript millisecond timestamps; it has not established sub-millisecond ordering or containment of the requested instant. Resolve those semantics or document justified constraints before approval.
- [ ] Validate complete/error RPC response handling, and ensure invalid metadata cannot advance a cursor or publish a partial snapshot. Exercise the current cycle endpoint and both subscriber paths.
- [ ] Run route and Delta contract tests against the candidate, with deterministic times matching the cycle window; verify all existing authorization and session regression tests remain intact.
- [ ] Confirm matching Android contract with head `5c4852f571a8a2285ca1d8f3e0ef329f667f2e3a` (Android CI 47653665132 passed). A signed APK and actual end-to-end acceptance remain outstanding.
- [ ] Record reviewer identity, scope, exact reviewed revision, findings, disposition, and approval evidence in the established independent review process. Do not change the pinned-source gate merely to permit execution.

## Evidence and limits

Candidate CI 47654505721 and Docker Shadow 47654505751 stopped at the source-review gate. The candidate's route tests were not accepted. Revert 25b2c6434895c471d4922a31165adeef467eb7f0 restored the previously pinned source and six green workflows. No hosted mutation or guard update is required to review this packet.

Current checkout PostgreSQL 47661200055/job 146118917529 confirms compound normalized replay and preflight candidate markers, while legacy replay and full caller closure remain unapproved. These are independent of the deferred mobile source candidate.

Reviewer: UNASSIGNED / UNSIGNED.
Decision: PENDING.
CB_A_FINAL_APPROVED=FALSE; CB_B_CANONICAL_SQL_APPROVED=FALSE; PR359_MERGE_GO=FALSE.
