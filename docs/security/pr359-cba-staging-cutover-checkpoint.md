# Staging reinitialization: execution checkpoint

The approved target is Supabase `powerhub-staging-dr` (`iyuryuhaylhisjfcrwkz`) only. The backup condition was waived for this target. Do not point Pages at it, run the disposable restore artifact there, change Production, or start a provider send to obtain evidence.

| Before any destructive step | Current evidence or next requirement |
| --- | --- |
| Isolate the target | Read-only Staging inventory: zero active database jobs, zero queued pg_net requests, and no Edge Functions. The registered `cron.launch_active_jobs` setting is **on** (server configuration context, not a session setting). The three application roles have no direct cron schema access; no literal app-schema wrapper was found. Neither this nor a zero queue establishes the external callback or writer boundary. Verify the provider registrations, deployment/receiver binding, and target-scoped credentials without invoking send paths. |
| Reconcile restored schema with Staging | Restore the exact reviewed candidate in isolation; keep managed Auth, Storage, and Realtime schemas and effective grants intact. Do not treat alias or hash matches in the existing migration ledger as permission to replay historical DDL. Require an install and rollback rehearsal covering the exact differences, and stop before data removal if the installation cannot finish or would alter managed access. |
| Separate trial identities from the first owner | Staging still has trial sessions and no eligible first owner. Plan the new owner through supported Auth, not a historical initializer or a copied trial account. The disposable app proves the exact owner-only read rejects the platform-admin role; this does not designate an actual owner. Verify no copied identities, old sessions, application records, or files in the prepared candidate. |
| Keep the published apps separate | Pages and the released Android app have not been moved to the prepared launch pairing. Do not repoint either application until its exact build and data source are approved, and keep nonfinancial Android readings separate. |

The checked-in probes and disposable suites are non-authorizing. A blank queue, paused job rows, the owner login witness, or a successful GitHub run does not authorize reinitialization or release by itself. No hosted modification has been performed by this checkpoint.
