# CB-A — repeatable candidate schema extraction (non-authorizing)

Two independent local historical-candidate builds produced expanded packages:
- [48331635195 / 16300138301](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48331635195/artifacts/16300138301), revision 7f9966ef32eb5754a23f69ff49d70e000714e7fc
- [48333623360 / 16302140718](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48333623360/artifacts/16302140718), revision 414f4600c5b0693c313ad228a53383491a5790ef

Observed on downloaded packages: all six file checksums match each package's manifest; 700 migration entries and 43 explicit build inputs match exactly. The original SQL files are unchanged. Only the paired random pg_dump restriction keys differ in the SQL text. Comparison-only SHA256 (replace the paired wrapper keys with <comparison-only>, retain all other bytes):

| File | Comparison SHA256 |
| --- | --- |
| public-schema.sql | 2863ec9dd18253ef0392bfa4ecacdf85dba6420ac2e287db14e1d5ae340e3865 |
| application-schema.sql | f835c262d2e4b2e8a7b8e699e6f5afccf1f0965808fcb3cda2567068d280b550 |
| candidate-catalog.json (raw) | f55a6bb6f782f56702efec7fc7a8c1de1097ba17b307c2ae0aa2f956da4fa80d |

Historical 978, candidate 1033, matched 968, historical-only 10, candidate-only 65. Neither independent execution of the extracted SQL nor per-object ownership is proven. Original historical replay still fails. Do not modify hosted data or promote any approval.

Use the comparison-only tool with two previously extracted package directories and identical source inventories. It does not remove restrictions from SQL on disk or execute SQL.

## Independently restored exact candidate — 2026-12-09

Verified revision `1928624956f315c02f1d264a6b1f5aa6fdfd1506`, [run 48391555774, job 148623934753](https://github.com/mosabmalek-rgb/powerhub-platform/actions/runs/48391555774/job/148623934753), successful independent restore on a separately started unlinked stack. Source package artifact 16329936404 and parity report artifact 16327519006.

| Measure | Observed |
| --- | --- |
| Object identities and strict metadata | 1033/1033 |
| Normalized-only or substantive differences | 0 |
| Object grant tuples | 1033/1033; zero missing or extra |
| Final creation defaults | 7/7 |
| SQL sections | 3867/3867; order equal |
| Comparison-only application schema SHA256 (both) | f835c262d2e4b2e8a7b8e699e6f5afccf1f0965808fcb3cda2567068d280b550 |
| Empty operational relations after restore | 37/37 |

Both reviewed legacy physical column layouts match exactly. The strict comparator emitted PR359_CBA_INDEPENDENT_RESTORE_CATALOG_DDL_ACL_PARITY_PASS. This supersedes the earlier statement that independent execution is unproven, for this exact revision and extracted application schema scope only. Original unmodified historical replay remains failed; corrected candidate dated execution 624/624 is separate evidence. The historical 978-object comparison still has 10 historical-only, 65 candidate-only, and 99 changed shared identities (174 review entries); ownership and dependency closure are not approved. No release or full schema approval flag changes.
