# Staging reinitialization: execution checkpoint

The approved target is Supabase `powerhub-staging-dr` (`iyuryuhaylhisjfcrwkz`) only. The backup condition was waived for this target. Do not point Pages at it, run the disposable restore artifact there, change Production, or start a provider send to obtain evidence.

| Before any destructive step | Current evidence or next requirement |
| --- | --- |
| Isolate the target | Read-only Staging inventory: zero active database jobs, zero queued pg_net requests, and no Edge Functions. The registered `cron.launch_active_jobs` setting is **on** (server configuration context, not a session setting). The three application roles have no direct cron schema access; no literal app-schema wrapper was found. Neither this nor a zero queue establishes the external callback or writer boundary. Verify the provider registrations, deployment/receiver binding, and target-scoped credentials without invoking send paths. |
| Reconcile restored schema with Staging | Restore the exact reviewed candidate in isolation; keep managed Auth, Storage, and Realtime schemas and effective grants intact. Do not treat alias or hash matches in the existing migration ledger as permission to replay historical DDL. Require an install and rollback rehearsal covering the exact differences, and stop before data removal if the installation cannot finish or would alter managed access. |
| Separate trial identities from the first owner | Staging still has trial sessions and no eligible first owner. Plan the new owner through supported Auth, not a historical initializer or a copied trial account. The disposable app proves the exact owner-only read rejects the platform-admin role; this does not designate an actual owner. Verify no copied identities, old sessions, application records, or files in the prepared candidate. |
| Keep the published apps separate | Pages and the released Android app have not been moved to the prepared launch pairing. Do not repoint either application until its exact build and data source are approved, and keep nonfinancial Android readings separate. |

The checked-in probes and disposable suites are non-authorizing. A blank queue, paused job rows, the owner login witness, or a successful GitHub run does not authorize reinitialization or release by itself. No hosted modification has been performed by this checkpoint.

## Lock-cohort difference requiring installation, not loose constraints

The five missing incoming GL constraints belong to three absent deposit-correction tables (receipt, application, and refund recovery). Staging already has the referenced GL table and its composite unique key. Do not add standalone constraints or rerun the historical ledger. Rehearse the whole correction storage dependency group, with its reviewed grants and parent-key checks, before wiring or activating any writer. Compare the six differing routine definitions separately; the five dependency checks do not settle those routine differences.

The unified restored report now checks all five exact constraint definitions and rejects an unexpected extra relationship to the GL table in the three tables. This tests catalog shape, not an installed Staging writer, global order, or authorization.

## Isolated deposit storage rehearsal and observed routine-body drift

The dependency group includes five tables (the three above, lot restorations, and execution approvals) and 22 foreign keys. On exact revision `67d782e447e5203560a535583b14d6beb517fd56`, native PostgreSQL CI job 160794863746 verified no partial install on a busy GL parent, a missing composite parent key, a late managed-policy change, or an unexpected late application grant. All five tables and 22 validated keys installed together in the synthetic database, with RLS and no new application-role privileges. This is not a Staging migration.

The Dec 26 21:05 UTC read-only Staging comparison used `scripts/pr359-cba-staging-routine-delta.sql` and candidate artifact 17930784466 (SHA-256 `21458f2f928fa68210476579c7aecc42f90a2a68b1e6fc3b730e14d8b8ac0e53`). For all six routines, the identity and return signatures, owner, SECURITY DEFINER state, and observed anon/authenticated/service-role execution agree; the function bodies differ. A count is a lexical occurrence, not a dynamic lock acquisition.

| Public routine suffix | Exclusive/shared advisory markers and UPDATE-row markers: Staging → candidate |
| --- | --- |
| `guard_locked_financial_settlement` | 1/0/0 → 1/0/0, but only the candidate has the two-integer bigint site split |
| `inventory_post_stocktake` | 1/0/3 → 1/0/3; matching counts do not resolve its body drift |
| `inventory_purchase_auto_receive` | 1/0/1 → 4/0/2 |
| `inventory_receive_purchase` | 2/0/3 → 2/1/4 |
| `inventory_record_fuel_fill` | 2/0/1 → 3/0/1 |
| `pay_payroll` | 1/0/3 → 2/0/4 |

The settlement guard is a concrete example of why matching counts are insufficient: a different lock-key representation can have a different coordination boundary. The manual-receipt restored witness likewise cannot be reused as proof for Staging, which lacks its shared-advisory marker. Keep routine replacement and caller/trigger/lock-key compatibility separate from the inert-table installation. These observations neither certify a global lock order nor authorize hosted changes.

The Dec 26 21:35 UTC read-only follow-up matched the installed Staging settlement guard to the exact legacy digest `3cec9832f31b1efd08b1050dfb0a7b8417493a8e82d1a618a950344e22cd145f`. The isolated transformation changes only the legacy raw site advisory call; it creates independently restored digest `edeb1973b92bbde5f1b071d2b803907cab83ae1c854d825170410b57119028bc`. The disposable fixture now checks both hashes before replacement and still rejects trigger or metadata drift. This narrows one routine's transition, not the inventory/payroll routines, external writers, or global lock ordering. Do not run the fixture on Staging.

Dec 27 00:05 Gaza: all four Staging inventory definitions (manual receipt, automatic receipt, stocktake, and fuel fill) matched their repository migration definitions exactly. The disposable composition now requires the four exact legacy fingerprints before the collector overlay and the four restored fingerprints before committing the inventory overlay. It rejects missing or duplicate same-name overloads rather than guessing. These are safeguards on the isolated composition, not a hosted installer or permission to replay the corresponding legacy migrations. Payroll and external callers remain separate.

Dec 27 00:35 Gaza: native isolated composition job 160828572642 verified all four original and all four output inventory fingerprints. The sixth differing routine, payroll payout, now has separate exact before/after fingerprints and a same-name overload guard. Read-only Staging matched the repository's legacy payout digest; a local database reproduced the archived output digest with the existing overlay and rejected both wrong-input and wrong-output fingerprints. This covers the definition transition for the six selected routines; it does not certify all callers, target concurrency, or hosted installation.

Dec 27 01:05 Gaza: the six staged routine definition transitions passed in isolated native PostgreSQL (historical-schema job 160839553756 and its independent restore). A separate attachment comparison found two candidate-only triggers on the adjacent relations: V2 completion on `payments`, and package validation on `tenants`. They are separate prerequisites, not part of the inert storage install. The inert A2 rehearsal now rejects even renamed or disabled direct payment capture attachments with a V2 reference. It holds the payments DDL fence until commit; the separate read-only preview does not take that write-blocking lock. The improved preview passed on Staging without granting installation or writer activation. Indirect and external capture still require separate verification.

Dec 27 01:35 Gaza: read-only Staging observation confirmed the tenant-package attachment and its handler are absent, although the validator and catalog helper exist. One of the three trial tenant records has a blank package code. The clean-start plan must not copy this row or silently assign it a package. The independent restore now exercises the real package attachment against the approved catalog using an explicit synthetic ID and rolls back: blank, absent and unknown codes are rejected on create; a mixed-case valid code is normalized; an invalid package update is rejected; and a status update does not rewrite the package. No hosted tenant or owner is created.

Dec 27 02:05 Gaza: independent restore job 160862693499 confirmed the first-company package test and verified that it left neither a tenant nor a message. The combined synthetic Staging rehearsal now puts the five inert deposit tables in the same transaction as the messaging and offline structures and the archival bootstrap grant change. A missing GL parent key or late policy change must roll back all three workstreams and preserve the original bootstrap grant. A successful rehearsal still contains no new application writers or hosted authorization.

Dec 27 02:35 Gaza: native PostgreSQL job 160872026838 passed the combined A1/A2/A4 rollback rehearsal. The unified read-only preview now checks the six usable immediate parent-key constraints and presence of all five correction relations, without acquiring the installer locks or exposing rows. Staging returned six usable keys and zero installed correction relations; the A2/A4 legacy schema checks also passed. This does not prove a busy parent can be acquired on Staging, preserve managed policies through hosted DDL, activate writers, or authorize installation.
