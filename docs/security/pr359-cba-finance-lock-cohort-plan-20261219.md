# Finance lock cohort: candidate preparation, not approved for installation

The expense, supplier return and payroll changes belong in one disposable
candidate with adjacent source writers. A transfer-only calendar prelock is
not part of this plan. Existing settlement ordering remains unchanged until
the cohort can prove a consistent order.

| Path | Period keys to select before applying the new rank | Other scope that must be revalidated |
|---|---|---|
| Expense with account | Current transaction date in Asia/Gaza; use the exact timestamp persisted by the writer. | Authorized active account and branch mapping while holding the scoped account row; draft no account posting on error. |
| Supplier return | Current transaction month from persisted returned_at, not user-entered return_date. Keep settlement checks bound to return_date where the existing guard requires it. Include any original periods if a path inserts a linked correction movement. | Purchase/header/line, warehouse, item and optional refund account; after locks, recompute outstanding stock and payable state and reject scope drift. |
| Payroll payout | Both original payroll-run month and current transaction month, deduplicated and ordered for the exact tenant/site. | Resolve original month without a row lock; after taking the agreed period/row order, re-read row by exact tenant/site/id and reject changes before any financial write. |

The source contract demonstrates why changing only these three routines is
insufficient. Normal stock movement, fuel issue, and purchase receipt hold the
same warehouse/item stock key before D4 enters the accrual period. Supplier
return moving calendar before that key would add the opposite edge. Payroll
approval holds the run row before D4, so moving payout's calendar ahead of that
row also requires approval and other payroll-state writers to adopt the same
defined order. Do not guess the rank for publication-state rows or FK checks.

Before adding an installed overlay: inventory the current definitions and
trigger/FK edges of all stock and payroll peers; bind exact source/catalog
identities; ensure replays do not take a newer unrelated business period
before returning their prior result. On a disposable restored database, observe
actual waiter PID and exact canonical key with a valid expense, return, or
payroll operation and ordinary calendar, stock or payroll serialization.
Verify resulting ledger/stock/expense/audit deltas and exact replay once, and
unchanged state on rollback or stale scope. Include payroll crossing months,
same-period deduplication, historical inventory movement references and
settlement's separately interpreted dates. Keep global acceptance false until
Delta, other writer families and runtime/external callers are covered.

## Disposable partial rank candidate

This candidate leaves established row and stock acquisition in place and
targets the two known settlement-before-calendar edges:

- Supplier return: operation, scoped account if applicable, purchase/lines,
  sorted stock keys, D4 movement month, then settlement. The business return
  date stays with settlement; the transaction timestamp supplies the movement
  month. Returns replay before any new month lock.
- Payroll payout: operation, payroll row, scoped account, distinct sorted
  original/current months, then settlement. The paid-status update keeps the
  original D4 check. Approval and not-approved/duplicate behavior are untouched.

The restored checks observe specific waiter and blocker IDs and assert the
writer has no settlement lock when it waits for the canonical month. They also
check no cash posting survives rollback. This is not a universal rank: it does
not rearrange source-vs-account conflicts around B416/close, or certify other
stock, FK, publication, and external writer paths. Global acceptance remains
false.

## Remaining account versus period edge

The pinned B4.16 supplier correction approval reads the correction, takes the
current Gaza period and GL site keys, serializes the correction, then locks
the supplier payment and its tenant-scoped company account before the refund.
The expense RPC retains the opposite account-before-period order. The source
contract binds both directions; the scopes can overlap when the two operations
use the same tenant, site, account, and month. This is evidence of an ordering
conflict in reviewed source, not evidence of an observed runtime deadlock.

The correction chooses its month with the wall clock and revalidates it after
waiting; expense uses the transaction timestamp. A repair must preserve this
distinction, posted replay, maker/checker and GL evidence. Do not move the
account lock above the correction and payment locks without accounting for
the ordinary supplier-payment reversal path.

The candidate also aligns the GL readers' same-site and cross-site transfer
account pairs with the writers' ascending ID order. It retains shared row
locks, tenant scope, original source-role assignment and ledger checks.
The restored witness reads the actual high-to-low transfer plan and checks
that waiting on the low row does not already hold the high row.
This change does not move calendar or GL site locks in B4.16.

A separate disposable B4.16 candidate keeps the correction key and review row
first, then takes the payment and its scoped account before the posting month
and GL site. Readiness is rechecked under those locks, and the original
wall-clock month check still runs before writes. Posted replay retains month
and site serialization and does not take a new account lock or post a refund.
Installed source checks are not transactional approval evidence: the release
still needs authorized maker/checker, real documented opening, concurrent
expense, rollback, postings and exact replay tests on the restored database.

## Multi-line receiving and Delta ordering

The historical receipt writes its receipt header before the first stock
key, then takes warehouse/item keys in purchase-line order; those line IDs
do not establish item order. The header emits the receipt Delta cursor, and
supplier return already takes sorted item keys before downstream writes.

The disposable candidate validates and locks all scoped lines after the
purchase row, takes distinct item keys in ascending order, then writes the
header. Exact replay returns before these new locks. The restored witness
uses a two-line receipt with descending item order and separate blockers for
the lowest stock key and the receipt Delta cursor. It checks explicit waiter
identity, key ownership, rollback, exact cost and quantity, and replay.
This does not certify every FK/Delta/period ordering or hosted parity.
