# Staging ledger aliases: recorded content, not replay authority

Use the read-only ledger content collector and the existing drift checker in
digest mode. The collector returns only labels and digests, not statement text.
The checker compares nonempty single stored entries with files after trimming
outer ASCII whitespace only. A difference includes formatting or comments and
is not by itself a semantic SQL difference. Missing or multiple stored entries
per record are not reconstructed.

On 26 December 2026 at 12:37 UTC, Staging returned 553 complete ledger records.
Against exact candidate revision `08f7384a6f5bb2b9686976f915e59f0597a2041f`, 105
same-name/different-version records were classified: 60 uniquely matched the
recorded statement text, 34 lacked an exact text match, and 11 remained
ambiguous. The count is of remote records, not distinct local files. This
narrows the manual review; it does not mark any file safe to run or change any
migration identity. Exact text evidence does not establish physical catalog
equivalence. Recheck a fresh target snapshot, independently prove schema
effects, and preserve the source ledger; no automatic repair is authorized.
