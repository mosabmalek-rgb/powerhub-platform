# CB-A fuel and financial lock candidate matrix (review only)

Source head: 443a8c40cf85b043aca0bef54e8b97828cd93cad. Captured definitions: pr359-cb-a-operational-rpc-full-definitions-20261128.json and pr359-cb-a-operational-trigger-call-frontier-20261129.json. This is lexical review, not transitive order proof.

| Writer | Observed explicit order | Candidate/remaining proof |
|---|---|---|
| Fuel fill | fill operation -> generator row -> stock key -> nested reading key | sorted actual fill + applicable reading bigint IDs before generator; stock and downstream triggers remain open |
| Standalone fuel reading | reading operation -> generator row -> prior/correction row | unchanged; test both contention directions and correction |
| Stocktake | stocktake row -> warehouse row -> ordered item keys | compare against receipt/transfer/stock mutation |
| Purchase receipt | operation -> receipt/purchase/line -> stock | compare supplier revision and Delta triggers |
| Supplier return | operation -> optional company-account advisory/row -> purchase/lines -> stock | compare settlement and accrual-period guards |
| Stock transfer | warehouse order -> stock advisory keys | compare signed hash ordering and row/FK order |
| Maintenance part | work order -> stock movement RPC | compare generator/stock and financial triggers |
| Locked settlement guard | site_id advisory key | same bigint namespace as hashed operation IDs: cross-family collision review open |
| Company account Delta | branch sites then all-branch cursor anchors | derive actual scope key ordering with finance mutations |
| Field reader reconciliation | settings rows FOR UPDATE without explicit order | concurrent multi-user/site reconciliation and audit isolation |

No runtime callers or ownership are approved by this matrix. No new retry targets, no destructive allowlist, no hosted changes. Candidate must remain disposable until independently reviewed and verified.

## Expanded cross-family review

The existing D4 source guard sorts logical tenant/site/period scopes before acquiring `powerhub:accrual-period:` hash keys. The settlement source guard uses a different `powerhub-financial-settlement-site:` hash family from the raw bigint `NEW.site_id` locked-settlement guard; do not conflate them or infer mutual exclusion from their names. All single-bigint advisory locks share a lock identity space, including hashed fuel keys; signed numeric sorting of only fuel keys cannot certify order across those families.

Supplier purchase revision selects purchase tenant/site/supplier/status then delegates for confirmed, partially received and received states. `powerhub_bump_supplier_ledger_revision` validates the site and supplier and upserts `(tenant_id,site_id,'supplier_ledger')` in `powerhub_sync_scope_state`; this is a row/unique-index lock, not an advisory family. Review receipt, return and payment paths before prelocking scopes, particularly initialization and trigger ordering.

`powerhub_publish_company_account_delta` filters extra site IDs to the tenant, deduplicates and sorts them, publishes `company_accounts` branch scopes first, then `company_accounts_all` for every tenant site sorted by site ID. This is not a general lexicographic order across all Delta scopes. Need actual account link/unlink, account mutation and financial posting transactions with both scope families; verify tombstones, projections, rollback and exact replay, not merely direct appender calls. Reconciliation locks settings rows with no ORDER BY and may clear subscriber assignments tenant/site-wide when fewer than two eligible readers remain; test real membership/profile changes with overlapping settings and verify audit behavior before any order rewrite.

Source evidence: `pr359-cb-a-financial-delta-lock-review-20261128.md`, `pr359-cb-a-writer-first-hop-review-20261128.json`, `pr359-cb-a-operational-trigger-definitions-20261129.json` and `pr359-cb-a-operational-trigger-call-frontier-20261129.json`. These are archived read-only definitions, not fresh hosted verification. No full caller closure or global lock approval.

## Replay safety boundary

The archived trigger bindings include `powerhub_delta_fuel_events_operational` on INSERT/UPDATE/DELETE, but do not establish which runtime roles can mutate or remove a committed event. Do not assume immutable replay evidence or introduce an unlocked SELECT fast path solely to avoid a derived-key wait. The new fixture holds a derived lock without business writes, verifies the exact wait identity and unchanged business fingerprint after release. This characterizes the integrated candidate trade-off, not a production latency measurement. Before any optimization, establish mutation callers, effective DML grants and row-level policy coverage, including foreign-key effects and isolation-level behavior. Mixed measured fuel vs actual stock adjustment now repeats both existing contention orders while the candidate body is installed; financial-close and HTTP paths remain open.

## Financial source composition and replay mutation frontier

The existing `inventory_maintenance_phase_c.sql` inherits the inventory fixture but does not install the D4 source guard or real close writer. New CI composition loads only the actual guard function from 20261114130000 and binds it to inventory stock movements; a synthetic review transaction uses the actual `powerhub:accrual-period:tenant:site:month` identity. The real close RPC on Staging uses this key before the review row, real statement and fingerprint. The new test is a narrower source guard proof; actual close/source statement, financial settlement status RPC and HTTP remain separate acceptance gates.

Staging read-only mutation evidence in `pr359-cb-a-fuel-replay-mutation-frontier-20261129.json` records the direct ACL, column UPDATE capability, source FKs and a limited routine regex. Existing append-only ACL migration is 20261022211000. No unlocked Replay path is approved until indirect writes/FK actions and transaction behavior are resolved.
