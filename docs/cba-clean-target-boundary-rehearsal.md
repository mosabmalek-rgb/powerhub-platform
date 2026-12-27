# Clean target boundary rehearsal

The isolated SQL fixture tests a database-owned, single-row seal identifying an
exact project, migration epoch, application revision and baseline digest.
A prepared seal, wrong tuple, or rolled-back install must not match. A runtime
role only receives a Boolean answer; it cannot read or write the stored tuple.
A browser role cannot call the checker. This is a disposable contract test,
not a schema migration or a claim about current hosted credentials.

For a real installation the privileged installer must establish the target
identity outside SQL, verify managed schema preservation, install the clean
catalog and seeds, and record the exact seal in the same transaction. Existing
trial sessions, credentials, schedulers and external callbacks must be fenced
and independently verified. The trusted client/server tuple must come from a
verified build and approved target, never directly from a request. Connection
identity and the seal must both match before enabling writers. A positive seal
does not prove provider delivery, first-owner eligibility or release approval.

The fixture deliberately does not change the reviewed trial-origin denylist,
mount a live handler, or expose any hosted credential. A paused cron task
or matching application URL alone is not evidence of a clean target.

The disposable visibility rehearsal uses separate PostgreSQL sessions for the
installer, a current runtime reader, and a runtime reader holding a repeatable
read snapshot. The runtime denies a prepared or uncommitted seal, continues to
deny after rollback, and accepts the exact tuple only from a snapshot taken
after commit. A different application revision is still denied. The disposable
objects and roles are dropped afterward. This does not activate or approve a
hosted project.
