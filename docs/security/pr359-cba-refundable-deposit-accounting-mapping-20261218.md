# CB-A — refundable-deposit accounting policy review candidate (2026-12-18)

Scope: refundable subscriber deposits, their applications to issued invoices, and three source-backed correction families. This proposal is a technical mapping, not a professional accounting certification, external approval, or authorization to enable hosted correction endpoints.

| Event | Debit | Credit | Evidence and economic effect |
|---|---|---|---|
| Receipt | 1010 cash / 1020 electronic | 2260 refundable deposit liability | One completed payment, one matching funds movement, receipt lot; no revenue. |
| Refund | 2260 | original 1010 / 1020 | Completed refund, one funds withdrawal, valid allocation to receipt lots; not collection. |
| Application | 2260 | 1200 subscriber receivable | Approved adjustment and receipt lot allocation; no funds movement, no revenue. |
| Unused receipt compensation | 2260 | original 1010 / 1020 | New source-backed refund, original retained; separate maker and reviewer. |
| Recovery of prior refund | original 1010 / 1020 | 2260 | New actual recovery receipt and document reference; no collection revenue. |
| Application reversal | 1200 | 2260 | Reversal references original journal, reinstates exact lot and invoice receivable; no cash or new invoice. |

Amounts are positive, recorded to two decimal places; corrections belong to the approved current Asia/Gaza period, preserve original closed periods, and are never a substitute for an undocumented opening balance. Exact replay is not a second event. Original funds account is retained, not guessed. No netting of liabilities across subscribers, sites or tenants. The independent disposable acceptance must verify nine correction pairs and their original documents, 27 document sources, chart class and normal side, and zero document mismatch/orphan counts.

Open approval: the authorized accounting policy holder must accept this exact mapping and opening/recognition policy for the real organization, with separately identified preparer and approver and evidence of actual source documents, before any certification or hosted cutover. Supplier, stock, payroll, service recognition, taxation and opening balances remain separately scoped; no global financial statements approval is implied. Keep NOT_CERTIFIED and all release guards unchanged.
