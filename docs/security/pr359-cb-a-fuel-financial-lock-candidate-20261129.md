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
