# CB-A local database metadata gap — non-authorizing evidence

Source commit: `1ee1b089c953be51fc7230d28ebfbb08722b9bcd`.
Source workflow: https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48294145110/job/148268995306

The disposable candidate applied 624/624 dated migrations and emitted local template catalog parity. The original historical replay remains failed.

Observed database-level comparison (source local database versus disposable clone):

| Category | Result |
|---|---|
| Owner equality | true |
| Raw database ACL equality | false |
| Database properties equality | true |
| Database-role settings equality | false |
| Source-only normalized grant tuples | 5 |
| Clone-only normalized grant tuples | 0 |
| Source-only database-role settings | 2 |
| Clone-only database-role settings | 0 |

These are counts, not a determination of intended production permissions or settings. Neither the clone nor the source is a production authority. Do not copy privileges or settings automatically.

Acceptance requirements: identify the intended baseline ownership and dependencies; explicitly review the required database-level privileges and role settings against that baseline; keep environment-specific and test configuration separate; independently verify the resulting clean database and document evidence on the exact accepted commit. No hosted change, identity transfer or final acceptance is implied.

FULL_SCHEMA_ACCEPTANCE=FALSE
OWNERSHIP_APPROVED=FALSE
CB_A_FINAL_APPROVED=FALSE
