# CB-A: cross-family accrual lock boundary

Keep the independently verified lower-site-first settlement ordering for inter-site transfers. Do not add a calendar-before-account lock to that transfer in isolation. Three existing normal operations first hold a company account row and subsequently enter the accrual-period guard for the same tenant, site and effective Gaza period:

- The expense creation contract obtains the account row before inserting the linked expense (`20260930163000_powerhub_expense_account_linkage.sql`); its expense trigger takes the accrual-period lock (`20261114120000_powerhub_financial_d3_source_period_guard.sql`). The candidate collector overlay keeps the scoped account-row lock.
- The supplier return contract obtains the refund account row before inserting the inventory movement (`20261022183000` revision of `powerhub_inventory_return_to_supplier`); the inventory movement trigger takes the same accrual-period lock for the movement's period (`20261114130000_powerhub_financial_d4_operational_source_period_guard.sql`).

- The payroll payment contract locks the payroll row and the linked company account before inserting a period-guarded expense, then updates the period-guarded payroll row (`20261104203839_powerhub_payroll_expense_account_linkage.sql`). Payroll may touch its payroll period as well as the linked expense period.

The proposed transfer-only change would acquire those resources in reverse order. Withhold it while reviewing remaining writers, their triggers and foreign keys. Before adopting a common order, require source-bound coverage of the competing writers and restored-candidate checks of normal expense, supplier return, payroll, inter-site transfer and close across shared scopes, including existing rollback and replay behavior. This observation is not global lock-order acceptance or authorization to change either hosted environment.
