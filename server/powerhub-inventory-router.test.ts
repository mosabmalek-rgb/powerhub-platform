import { describe, expect, it, vi } from "vitest";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { TRPCError } from "@trpc/server";

const state = vi.hoisted(() => ({
  access: vi.fn(),
  siteAccess: vi.fn(),
  from: vi.fn(),
  rpc: vi.fn(),
}));

vi.mock("./powerhub-supabase", () => ({
  requireSupabaseSiteRole: state.access,
  requireSupabaseSiteAnyCapability: state.siteAccess,
  resolveSupabaseSiteCapabilityAccess: state.siteAccess,
}));

vi.mock("./supabase-admin", () => ({
  supabaseAdmin: () => ({ from: state.from, rpc: state.rpc }),
}));

describe("PowerHub inventory catalog and supplier API", () => {
  it("returns only the three tenant-scoped stocktake UI capabilities for offline draft hints", async () => {
    state.siteAccess.mockReset().mockResolvedValue({
      tenantId: 44, role: "manager", permissions: ["manageStocktakes"],
      allowedCapabilities: ["manageStocktakes"],
      usesPermissionOverride: true,
    });
    state.from.mockClear();
    state.rpc.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.stocktakeOfflineAccess;
    const result = await query._def.resolver({
      ctx: { user: { id: 77 } },
      input: { siteId: 7 },
    });
    expect(result).toEqual({
      tenantId: 44,
      canViewStocktakes: false,
      canManageStocktakes: true,
      canApproveStocktakes: false,
    });
    expect(state.siteAccess).toHaveBeenCalledWith(77, 7, ["viewStocktakes", "manageStocktakes", "approveStocktakes"]);
    expect(state.from).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("denies the offline stocktake capability projection when no stocktake capability is granted", async () => {
    state.siteAccess.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.stocktakeOfflineAccess;
    await expect(query._def.resolver({
      ctx: { user: { id: 77 } },
      input: { siteId: 7 },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
  });
  it("checks the individual inventory-management capability before inserting a catalog item", async () => {
    state.from.mockClear();
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.createItem;

    await expect(mutation._def.resolver({
      ctx: { user: { id: 99 } },
      input: {
        siteId: 3,
        name: "Diesel",
        category: "fuel",
        accountingTreatment: "expense_on_issue",
        baseUnit: "liter",
        reorderPoint: 20,
      },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });

    expect(state.access).toHaveBeenCalledWith(99, 3, expect.any(Array), "createInventoryItems");
    expect(state.from).not.toHaveBeenCalled();
  });

  it("passes an explicit accounting treatment to the atomic catalog RPC", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      id: 501, tenant_id: 44, category: "other", accounting_treatment: "capital_asset",
    }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.createItem;
    const result = await mutation._def.resolver({
      ctx: { user: { id: 99 } },
      input: {
        siteId: 3, name: "Alternator assembly", category: "other",
        accountingTreatment: "capital_asset", baseUnit: "piece", reorderPoint: 0,
      },
    });
    expect(result.accounting_treatment).toBe("capital_asset");
    expect(state.access).toHaveBeenCalledWith(99, 3, expect.any(Array), "createInventoryItems");
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_create_item_v2", expect.objectContaining({
      p_tenant_id: 44, p_site_id: 3, p_user_id: 99, p_category: "other",
      p_accounting_treatment: "capital_asset",
    }));
  });

  it("requires supplier-directory visibility before reading supplier data", async () => {
    state.from.mockClear();
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.listSuppliers;

    await expect(query._def.resolver({
      ctx: { user: { id: 22 } },
      input: { siteId: 7 },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });

    expect(state.access).toHaveBeenCalledWith(22, 7, expect.any(Array), "viewSuppliers");
    expect(state.from).not.toHaveBeenCalled();
  });

  it("routes authorized supplier-directory reads through the tenant-scoped admin client", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockClear();
    const rows = [{ id: 9, tenant_id: 44, name: "Approved Supplier", is_active: true }];
    const supplierQuery: any = {
      select: vi.fn().mockReturnThis(),
      eq: vi.fn().mockReturnThis(),
      order: vi.fn().mockReturnThis(),
      limit: vi.fn().mockReturnThis(),
      or: vi.fn().mockReturnThis(),
      then: (resolve: (value: unknown) => unknown, reject?: (reason: unknown) => unknown) =>
        Promise.resolve({ data: rows, error: null }).then(resolve, reject),
    };
    state.from.mockReset().mockReturnValue(supplierQuery);
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.listSuppliers;
    const result = await query._def.resolver({
      ctx: { user: { id: 22 } },
      input: { siteId: 7, includeInactive: false, search: "Approved" },
    });

    expect(result).toEqual(rows);
    expect(state.access).toHaveBeenCalledWith(22, 7, expect.any(Array), "viewSuppliers");
    expect(state.from).toHaveBeenCalledWith("suppliers");
    expect(supplierQuery.eq).toHaveBeenCalledWith("tenant_id", 44);
    expect(supplierQuery.eq).toHaveBeenCalledWith("is_active", true);
    expect(supplierQuery.order).toHaveBeenCalledWith("name", { ascending: true });
    expect(supplierQuery.limit).toHaveBeenCalledWith(500);
    expect(supplierQuery.or).toHaveBeenCalledWith("name.ilike.%Approved%,supplier_code.ilike.%Approved%,phone.ilike.%Approved%");
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("requires supplier-management capability before creating a supplier", async () => {
    state.from.mockClear();
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.createSupplier;

    await expect(mutation._def.resolver({
      ctx: { user: { id: 12 } },
      input: { siteId: 4, name: "Supplier A" },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });

    expect(state.access).toHaveBeenCalledWith(12, 4, expect.any(Array), "createSuppliers");
    expect(state.from).not.toHaveBeenCalled();
  });

  it("requires purchase visibility before reading the purchase ledger", async () => {
    state.from.mockClear();
    state.siteAccess.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.listPurchases;

    await expect(query._def.resolver({ ctx: { user: { id: 45 } }, input: { siteId: 6 } }))
      .rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.siteAccess).toHaveBeenCalledWith(45, 6, ["viewPurchases", "manageSupplierPayments", "receiveInventory", "adjustInventory"]);
    expect(state.from).not.toHaveBeenCalled();
  });

  it("stops purchase-detail hydration when the invoice is absent from the authorized tenant and site", async () => {
    state.siteAccess.mockReset().mockResolvedValue({
      tenantId: 44,
      canViewFinancials: true,
      allowedCapabilities: ["viewPurchases"],
    });
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockClear();
    const purchaseQuery: any = {
      select: vi.fn().mockReturnThis(),
      eq: vi.fn().mockReturnThis(),
      maybeSingle: vi.fn().mockResolvedValue({ data: null, error: null }),
    };
    state.from.mockReset().mockReturnValue(purchaseQuery);

    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.getPurchase;
    await expect(query._def.resolver({
      ctx: { user: { id: 45 } },
      input: { siteId: 6, purchaseId: 92 },
    })).rejects.toMatchObject({ code: "NOT_FOUND" });

    expect(state.from).toHaveBeenCalledTimes(1);
    expect(state.from).toHaveBeenCalledWith("supplier_purchases");
    expect(purchaseQuery.eq).toHaveBeenCalledWith("tenant_id", 44);
    expect(purchaseQuery.eq).toHaveBeenCalledWith("site_id", 6);
    expect(purchaseQuery.eq).toHaveBeenCalledWith("id", 92);
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("requires purchase creation, approval, and supplier-payment capabilities independently for walk-in purchases", async () => {
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.createWalkInPurchase;
    const input = { siteId: 6, warehouseId: 3, companyAccountId: 2,
      invoiceDate: "2026-11-09", paymentDate: "2026-11-09", operationKey: "walk-in:test:1",
      lines: [{ itemId: 9, quantity: 2, unit: "liter", unitsToBaseFactor: 1,
        unitPrice: 4, discountAmount: 0, taxAmount: 0 }] };
    for (const failAt of ["createPurchases", "approvePurchases", "manageSupplierPayments"]) {
      state.rpc.mockClear();
      state.access.mockReset().mockImplementation(async (_user, _site, _roles, capability) => {
        if (capability === failAt) throw new TRPCError({ code: "FORBIDDEN" });
        return { tenantId: 44 };
      });
      await expect(mutation._def.resolver({ ctx: { user: { id: 45 } }, input }))
        .rejects.toMatchObject({ code: "FORBIDDEN" });
      expect(state.rpc).not.toHaveBeenCalled();
    }
  });

  it("uses ONE atomic walk-in purchase RPC with a stable operation key", async () => {
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.createWalkInPurchase;
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      purchase_id: 71, purchase_number: "PUR-20261109-000001", payment_id: 20,
      total_amount: 8, replayed: false,
    }], error: null });
    const result = await mutation._def.resolver({ ctx: { user: { id: 45 } },
      input: { siteId: 6, warehouseId: 3, companyAccountId: 2,
        invoiceDate: "2026-11-09", paymentDate: "2026-11-09", operationKey: "walk-in:test:stable",
        lines: [{ itemId: 9, quantity: 2, unit: "liter",
          unitsToBaseFactor: 1, unitPrice: 4, discountAmount: 0, taxAmount: 0 }] },
    });
    expect(result.purchase_id).toBe(71);
    expect(state.rpc).toHaveBeenCalledTimes(1);
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_create_walk_in_immediate_purchase",
      expect.objectContaining({ p_tenant_id: 44, p_site_id: 6, p_user_id: 45,
        p_company_account_id: 2, p_operation_key: "walk-in:test:stable" }));
  });

  it("requires createPurchases before calling the purchase draft RPC", async () => {
    state.rpc.mockClear();
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.createPurchase;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 45 } },
      input: { siteId: 6, supplierId: 2, warehouseId: 3, operationKey: "purchase:test:1",
        lines: [{ itemId: 9, quantity: 2, unit: "liter", unitsToBaseFactor: 1, unitPrice: 4, discountAmount: 0, taxAmount: 0 }] },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenCalledWith(45, 6, expect.any(Array), "createPurchases");
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("forwards a purchase draft and stable idempotency key to the atomic RPC", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({ data: [{ purchase_id: 71, purchase_number: "PUR-20261021-000001", replayed: false }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.createPurchase;
    const result = await mutation._def.resolver({
      ctx: { user: { id: 45 } },
      input: {
        siteId: 6, supplierId: 2, warehouseId: 3, supplierInvoiceNo: "INV-71",
        invoiceDate: "2026-10-21", paymentTermsDays: 30, operationKey: "purchase:test:stable-key",
        lines: [{ itemId: 9, quantity: 2.5, unit: "case", unitsToBaseFactor: 4,
          unitPrice: 20.25, discountAmount: 1, taxAmount: 0.5, notes: "test line" }],
      },
    });
    expect(result.purchase_id).toBe(71);
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_create_purchase", expect.objectContaining({
      p_tenant_id: 44, p_site_id: 6, p_user_id: 45, p_operation_key: "purchase:test:stable-key",
      p_lines: [{ item_id: 9, quantity: 2.5, unit: "case", units_to_base_factor: 4,
        unit_price: 20.25, discount_amount: 1, tax_amount: 0.5, notes: "test line" }],
    }));
  });

  it("requires approval capability before confirming a purchase", async () => {
    state.rpc.mockClear();
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.confirmPurchase;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 12 } }, input: { siteId: 8, purchaseId: 71 },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenCalledWith(12, 8, expect.any(Array), "approvePurchases");
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("requires receiving capability before recording a stock receipt", async () => {
    state.rpc.mockClear();
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.receivePurchase;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 13 } },
      input: { siteId: 8, purchaseId: 71, operationKey: "receipt:test:1",
        lines: [{ purchaseLineId: 91, quantity: 2 }] },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenCalledWith(13, 8, expect.any(Array), "receiveInventory");
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("requires manageSupplierPayments before querying company-account options", async () => {
    state.from.mockClear();
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.listSupplierPaymentOptions;
    await expect(query._def.resolver({
      ctx: { user: { id: 80 } }, input: { siteId: 7 },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenCalledWith(80, 7, expect.any(Array), "manageSupplierPayments");
    expect(state.from).not.toHaveBeenCalled();
  });

  it("requires branch-scoped supplier-payment access before reading payment history", async () => {
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    state.from.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.listSupplierPaymentHistory;

    await expect(query._def.resolver({
      ctx: { user: { id: 81 } }, input: { siteId: 7, limit: 50 },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });

    expect(state.access).toHaveBeenCalledWith(81, 7, expect.any(Array), "manageSupplierPayments");
    expect(state.from).not.toHaveBeenCalled();
  });

  it("loads payment document references only from the selected branch and matching supplier", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    const paymentRows = [{
      id: 501, tenant_id: 44, site_id: 7, supplier_id: 4, company_account_id: 100,
      amount: "10.00", payment_date: "2026-11-07", status: "posted",
    }];
    const allocationRows = [
      { payment_id: 501, purchase_id: 92, supplier_ledger_entry_id: null, amount: "4.00" },
      { payment_id: 501, purchase_id: null, supplier_ledger_entry_id: 300, amount: "6.00" },
    ];
    const dataByTable: Record<string, { data: any[]; error: null }> = {
      supplier_payments: { data: paymentRows, error: null },
      supplier_payment_allocations: { data: allocationRows, error: null },
      suppliers: { data: [{ id: 4, name: "Supplier A", supplier_code: "SUP-4" }], error: null },
      company_accounts: { data: [{ id: 100, name: "Main Account", account_type: "cash" }], error: null },
      supplier_purchases: { data: [{
        id: 92, tenant_id: 44, site_id: 7, supplier_id: 4, purchase_number: "PUR-92",
      }], error: null },
      supplier_ledger_entries: { data: [{
        id: 300, tenant_id: 44, site_id: 7, supplier_id: 4, entry_type: "opening_balance",
        purchase_id: null, supplier_payment_id: null, reference_no: "OPEN-300", description: null,
      }], error: null },
    };
    const queries = new Map<string, any>();
    state.from.mockReset().mockImplementation((table: string) => {
      const query: any = {
        select: vi.fn().mockReturnThis(),
        eq: vi.fn().mockReturnThis(),
        in: vi.fn().mockReturnThis(),
        is: vi.fn().mockReturnThis(),
        order: vi.fn().mockReturnThis(),
        limit: vi.fn().mockReturnThis(),
        then: (resolve: (value: any) => unknown, reject?: (reason: unknown) => unknown) =>
          Promise.resolve(dataByTable[table] ?? { data: [], error: null }).then(resolve, reject),
      };
      queries.set(table, query);
      return query;
    });

    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.listSupplierPaymentHistory;
    const result = await query._def.resolver({
      ctx: { user: { id: 82 } }, input: { siteId: 7, limit: 50 },
    });

    expect(result).toHaveLength(1);
    expect(result[0].allocations).toEqual([
      {
        purchase_id: 92, supplier_ledger_entry_id: null, amount: 4,
        document_type: "purchase_invoice", document_reference: "PUR-92",
      },
      {
        purchase_id: null, supplier_ledger_entry_id: 300, amount: 6,
        document_type: "opening_balance", document_reference: "OPEN-300",
      },
    ]);
    expect(queries.get("supplier_purchases").eq).toHaveBeenCalledWith("tenant_id", 44);
    expect(queries.get("supplier_purchases").eq).toHaveBeenCalledWith("site_id", 7);
    expect(queries.get("supplier_purchases").in).toHaveBeenCalledWith("supplier_id", [4]);
    expect(queries.get("supplier_ledger_entries").eq).toHaveBeenCalledWith("tenant_id", 44);
    expect(queries.get("supplier_ledger_entries").eq).toHaveBeenCalledWith("site_id", 7);
    expect(queries.get("supplier_ledger_entries").in).toHaveBeenCalledWith("supplier_id", [4]);
    expect(queries.get("supplier_ledger_entries").eq).toHaveBeenCalledWith("entry_type", "opening_balance");
    expect(queries.get("supplier_ledger_entries").is).toHaveBeenCalledWith("purchase_id", null);
    expect(queries.get("supplier_ledger_entries").is).toHaveBeenCalledWith("supplier_payment_id", null);
  });

  it("fails closed when a payment allocation resolves to a different supplier's purchase", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    const dataByTable: Record<string, { data: any[]; error: null }> = {
      supplier_payments: { data: [
        { id: 501, tenant_id: 44, site_id: 7, supplier_id: 4, company_account_id: 100, amount: "5.00", status: "posted" },
        { id: 502, tenant_id: 44, site_id: 7, supplier_id: 5, company_account_id: 100, amount: "5.00", status: "posted" },
      ], error: null },
      supplier_payment_allocations: { data: [
        { payment_id: 501, purchase_id: 93, supplier_ledger_entry_id: null, amount: "5.00" },
      ], error: null },
      suppliers: { data: [{ id: 4, name: "Supplier A" }, { id: 5, name: "Supplier B" }], error: null },
      company_accounts: { data: [{ id: 100, name: "Main Account", account_type: "cash" }], error: null },
      supplier_purchases: { data: [{
        id: 93, tenant_id: 44, site_id: 7, supplier_id: 5, purchase_number: "OTHER-SUPPLIER-INVOICE",
      }], error: null },
      supplier_ledger_entries: { data: [], error: null },
    };
    state.from.mockReset().mockImplementation((table: string) => {
      const query: any = {
        select: vi.fn().mockReturnThis(), eq: vi.fn().mockReturnThis(), in: vi.fn().mockReturnThis(),
        is: vi.fn().mockReturnThis(), order: vi.fn().mockReturnThis(), limit: vi.fn().mockReturnThis(),
        then: (resolve: (value: any) => unknown, reject?: (reason: unknown) => unknown) =>
          Promise.resolve(dataByTable[table] ?? { data: [], error: null }).then(resolve, reject),
      };
      return query;
    });

    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.listSupplierPaymentHistory;
    await expect(query._def.resolver({
      ctx: { user: { id: 83 } }, input: { siteId: 7, limit: 50 },
    })).rejects.toMatchObject({
      code: "INTERNAL_SERVER_ERROR",
      message: "تعذر التحقق من ارتباط أحد تخصيصات دفعات الموردين بمستنده وفرعه.",
    });
  });

  it("requires manageSupplierPayments before calling the atomic supplier-payment RPC", async () => {
    state.rpc.mockClear();
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.recordSupplierPayment;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 81 } },
      input: {
        siteId: 7, purchaseId: 92, companyAccountId: 100, amount: 10.25,
        paymentDate: "2026-10-21", operationKey: "supplier-payment:unauthorized",
      },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenCalledWith(81, 7, expect.any(Array), "manageSupplierPayments");
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("forwards the selected account and stable operation key to the atomic payment RPC", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      payment_id: 501, purchase_id: 92, company_account_id: 100, account_transaction_id: 701,
      amount: "10.25", payment_date: "2026-10-21", paid_amount: "35.25",
      outstanding_amount: "64.75", account_balance: "489.75", replayed: false,
    }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.recordSupplierPayment;
    const result = await mutation._def.resolver({
      ctx: { user: { id: 82 } },
      input: {
        siteId: 7, purchaseId: 92, companyAccountId: 100, amount: 10.25,
        paymentDate: "2026-10-21", referenceNo: "BANK-1025", notes: "partial payment",
        operationKey: "supplier-payment:stable-key",
      },
    });
    expect(result.payment_id).toBe(501);
    expect(state.access).toHaveBeenCalledWith(82, 7, expect.any(Array), "manageSupplierPayments");
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_record_supplier_payment", {
      p_tenant_id: 44, p_site_id: 7, p_user_id: 82, p_purchase_id: 92,
      p_company_account_id: 100, p_amount: 10.25, p_payment_date: "2026-10-21",
      p_reference_no: "BANK-1025", p_notes: "partial payment",
      p_operation_key: "supplier-payment:stable-key",
    });
  });

  it("maps insufficient account balance from the RPC to a failed payment result", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({ data: null, error: { code: "P0001", message: "INSUFFICIENT_ACCOUNT_BALANCE" } });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.recordSupplierPayment;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 83 } },
      input: { siteId: 7, purchaseId: 92, companyAccountId: 100, amount: 10,
        operationKey: "supplier-payment:insufficient" },
    })).rejects.toMatchObject({ code: "BAD_REQUEST", message: "رصيد حساب الشركة لا يكفي لهذه الدفعة." });
  });

  it("requires viewInventory or viewInventoryReports before querying stock balances", async () => {
    state.rpc.mockClear();
    state.siteAccess.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.stockOverview;
    await expect(query._def.resolver({
      ctx: { user: { id: 84 } }, input: { siteId: 7 },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.siteAccess).toHaveBeenCalledWith(84, 7, ["viewInventory", "viewInventoryReports"]);
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("returns tenant-scoped stock overview through the read RPC", async () => {
    state.siteAccess.mockReset().mockResolvedValue({
      tenantId: 44, role: "manager", permissions: ["viewInventory"],
      allowedCapabilities: ["viewInventory"], usesPermissionOverride: false,
    });
    state.rpc.mockReset().mockResolvedValue({
      data: [{
        warehouse_id: 3, item_id: 9, on_hand_quantity: "12.500",
        stock_value: "87.50", average_unit_cost: "7.00", below_reorder_point: false,
      }],
      error: null,
    });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.stockOverview;
    const result = await query._def.resolver({
      ctx: { user: { id: 85 } }, input: { siteId: 7 },
    });
    expect(result).toMatchObject([{ warehouse_id: 3, item_id: 9, on_hand_quantity: "12.500" }]);
    expect(result[0]).not.toHaveProperty("stock_value");
    expect(result[0]).not.toHaveProperty("average_unit_cost");
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_stock_overview", {
      p_tenant_id: 44, p_site_id: 7,
    });
  });

  it("requires the dedicated report permission before querying paginated stock movements", async () => {
    state.siteAccess.mockReset().mockResolvedValue({
      tenantId: 44, role: "manager", permissions: ["viewInventory"],
      allowedCapabilities: ["viewInventory"], usesPermissionOverride: true,
    });
    state.rpc.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.listStockMovementReport;
    await expect(query._def.resolver({
      ctx: { user: { id: 851 } },
      input: { siteId: 7, limit: 100 },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.siteAccess).toHaveBeenCalledWith(851, 7, ["viewInventory", "viewInventoryReports"]);
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("forwards tenant scope and keyset filters to the paginated inventory report RPC", async () => {
    state.siteAccess.mockReset().mockResolvedValue({
      tenantId: 44, role: "accountant", permissions: ["viewInventoryReports"],
      allowedCapabilities: ["viewInventoryReports"], usesPermissionOverride: true,
    });
    state.rpc.mockReset().mockResolvedValue({
      data: [
        { movement_id: 990, item_id: 12, generator_id: 101, occurred_at: "2026-10-21T10:00:00Z", quantity: "2.000" },
        { movement_id: 989, item_id: 12, generator_id: 101, occurred_at: "2026-10-21T09:00:00Z", quantity: "1.000" },
        { movement_id: 988, item_id: 12, generator_id: 101, occurred_at: "2026-10-21T08:00:00Z", quantity: "1.000" },
      ],
      error: null,
    });
    const categoryQuery = {
      select: vi.fn().mockReturnThis(),
      eq: vi.fn().mockReturnThis(),
      in: vi.fn().mockResolvedValue({ data: [{ id: 12, category: "fuel" }], error: null }),
    };
    state.from.mockReset().mockReturnValue(categoryQuery);
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.listStockMovementReport;
    const result = await query._def.resolver({
      ctx: { user: { id: 852 } },
      input: {
        siteId: 7, limit: 2,
        beforeOccurredAt: "2026-10-22T00:00:00.000Z", beforeMovementId: 1000,
        fromDate: "2026-10-01", toDate: "2026-10-21", warehouseId: 3, search: "diesel",
      },
    });
    expect(result.items).toHaveLength(2);
    expect(result.hasMore).toBe(true);
    expect(result.items[0]).not.toHaveProperty("unit_cost");
    expect(result.items[0]).not.toHaveProperty("operation_key");
    expect(result.items[0]).not.toHaveProperty("created_by_user_id");
    expect(result.items[0]).toMatchObject({ item_id: 12, generator_id: 101, category: "fuel" });
    expect(categoryQuery.in).toHaveBeenCalledWith("id", [12]);
    expect(result.nextCursor).toEqual({
      beforeOccurredAt: "2026-10-21T09:00:00Z", beforeMovementId: 989,
    });
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_list_stock_movement_report", {
      p_tenant_id: 44, p_site_id: 7, p_limit: 3,
      p_before_occurred_at: "2026-10-22T00:00:00.000Z", p_before_movement_id: 1000,
      p_from_date: "2026-10-01", p_to_date: "2026-10-21", p_warehouse_id: 3, p_search: "diesel",
    });
  });

  it("requires issueInventory before recording an issue and sends the stable key to the atomic RPC", async () => {
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    state.rpc.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.recordStockMovement;
    const input = {
      siteId: 7, warehouseId: 3, itemId: 9, movementType: "issue",
      quantity: 1.25, referenceNo: "ISSUE-25", notes: "test issue", operationKey: "stock:test:issue-1",
    };
    await expect(mutation._def.resolver({
      ctx: { user: { id: 86 } }, input,
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenCalledWith(86, 7, expect.any(Array), "issueInventory");
    expect(state.rpc).not.toHaveBeenCalled();

    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({
      data: [{ movement_id: 901, movement_type: "issue", quantity: "1.250", replayed: false }],
      error: null,
    });
    await expect(mutation._def.resolver({
      ctx: { user: { id: 86 } }, input,
    })).resolves.toMatchObject({ movement_id: 901, replayed: false });
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_record_stock_movement", {
      p_tenant_id: 44, p_site_id: 7, p_user_id: 86,
      p_warehouse_id: 3, p_item_id: 9, p_movement_type: "issue",
      p_quantity: 1.25, p_unit_cost: null, p_generator_id: null,
      p_reference_no: "ISSUE-25", p_notes: "test issue",
      p_operation_key: "stock:test:issue-1",
    });
  });

  it("accepts opening balances only through adjustment permission and forwards explicit cost", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      movement_id: 902, movement_type: "opening_balance", quantity: "8.000",
      unit_cost: "4.2500", total_cost_amount: "34.00", operation_key: "stock:opening:1", replayed: false,
    }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.recordStockMovement;
    const input = {
      siteId: 7, warehouseId: 3, itemId: 91, movementType: "opening_balance",
      quantity: 8, unitCost: 4.25, notes: "رصيد أول المدة بعد الجرد",
      operationKey: "stock:opening:1",
    };
    const result = await mutation._def.resolver({ ctx: { user: { id: 89 } }, input });
    expect(result).toMatchObject({ movement_id: 902, movement_type: "opening_balance", replayed: false });
    expect(state.access).toHaveBeenCalledWith(89, 7, expect.any(Array), "adjustInventory");
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_record_stock_movement", {
      p_tenant_id: 44, p_site_id: 7, p_user_id: 89, p_warehouse_id: 3, p_item_id: 91,
      p_movement_type: "opening_balance", p_quantity: 8, p_unit_cost: 4.25,
      p_generator_id: null, p_reference_no: null, p_notes: "رصيد أول المدة بعد الجرد",
      p_operation_key: "stock:opening:1",
    });
  });

  it("requires manageFuelAndConsumption before recording fuel use", async () => {
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    state.rpc.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.recordStockMovement;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 87 } },
      input: {
        siteId: 7, warehouseId: 3, itemId: 9, movementType: "fuel_consumption",
        quantity: 0.5, generatorId: 22, operationKey: "stock:test:fuel",
      },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenCalledWith(87, 7, expect.any(Array), "manageFuelAndConsumption");
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("does not expose unit or total stock valuation to users without inventory-report permission", async () => {
    state.siteAccess.mockReset().mockResolvedValue({
      tenantId: 44, role: "technician", permissions: ["viewInventory", "viewInventoryReports"],
      allowedCapabilities: ["viewInventory"], usesPermissionOverride: false,
    });
    state.rpc.mockReset().mockResolvedValue({
      data: [{
        movement_id: 901, warehouse_id: 3, item_id: 9, movement_type: "issue",
        quantity: "1.000", unit_cost: "7.0000", total_cost_amount: "7.00",
      }],
      error: null,
    });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.listStockMovements;
    const result = await query._def.resolver({ ctx: { user: { id: 88 } }, input: { siteId: 7, limit: 100 } });
    expect(result).toMatchObject([{ movement_id: 901, quantity: "1.000" }]);
    expect(result[0]).not.toHaveProperty("unit_cost");
    expect(result[0]).not.toHaveProperty("total_cost_amount");
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_list_stock_movements", {
      p_tenant_id: 44, p_site_id: 7, p_limit: 100,
    });
  });


  it("requires approval permission before cancelling a purchase", async () => {
    state.rpc.mockClear();
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.cancelPurchase;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 91 } }, input: { siteId: 7, purchaseId: 14, reason: "duplicate order" },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenCalledWith(91, 7, expect.any(Array), "approvePurchases");
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("requires the independent supplier-payment reversal permission before reversing a payment", async () => {
    state.rpc.mockClear();
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.reverseSupplierPayment;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 92 } }, input: { siteId: 7, paymentId: 15, reason: "duplicate bank entry" },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenCalledWith(92, 7, expect.any(Array), "reverseSupplierPayments");
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("requires stock-adjustment permission before returning goods to a supplier", async () => {
    state.rpc.mockClear();
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.returnToSupplier;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 94 } },
      input: {
        siteId: 7, purchaseId: 14, returnDate: "2026-10-21",
        operationKey: "supplier-return:test:001", reason: "damaged item",
        refundAmount: 0, lines: [{ purchaseLineId: 21, quantity: 1 }],
      },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenCalledWith(94, 7, expect.any(Array), "adjustInventory");
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("requires supplier-payment permission for a cash refund before invoking the return RPC", async () => {
    state.access.mockReset()
      .mockResolvedValueOnce({ tenantId: 44 })
      .mockRejectedValueOnce(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    state.from.mockClear();
    state.rpc.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.returnToSupplier;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 941 } },
      input: {
        siteId: 7, purchaseId: 14, returnDate: "2026-10-21",
        operationKey: "supplier-return:cash-refund-denied", reason: "damaged item",
        refundAmount: 5, refundCompanyAccountId: 8,
        lines: [{ purchaseLineId: 21, quantity: 1 }],
      },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenNthCalledWith(1, 941, 7, expect.any(Array), "adjustInventory");
    expect(state.access).toHaveBeenNthCalledWith(2, 941, 7, expect.any(Array), "manageSupplierPayments");
    expect(state.from).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("rejects a cash refund when the financial permission resolves to a different tenant", async () => {
    state.access.mockReset()
      .mockResolvedValueOnce({ tenantId: 44 })
      .mockResolvedValueOnce({ tenantId: 45 });
    state.from.mockClear();
    state.rpc.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.returnToSupplier;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 942 } },
      input: {
        siteId: 7, purchaseId: 14, returnDate: "2026-10-21",
        operationKey: "supplier-return:cash-refund-tenant-mismatch", reason: "damaged item",
        refundAmount: 5, refundCompanyAccountId: 8,
        lines: [{ purchaseLineId: 21, quantity: 1 }],
      },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenNthCalledWith(1, 942, 7, expect.any(Array), "adjustInventory");
    expect(state.access).toHaveBeenNthCalledWith(2, 942, 7, expect.any(Array), "manageSupplierPayments");
    expect(state.from).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("requires financial permission for cash refund and passes only the authorized tenant to the return RPC", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      return_id: 301, return_number: "RET-20261021-000001", purchase_id: 14,
      status: "posted", total_credit_amount: "20.00", stock_cost_amount: "18.00",
      refund_amount: "5.00", supplier_credit_remaining: "15.00", account_balance: "105.00", replayed: false,
    }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.returnToSupplier;
    const result = await mutation._def.resolver({
      ctx: { user: { id: 95 } },
      input: {
        siteId: 7, purchaseId: 14, returnDate: "2026-10-21",
        operationKey: "supplier-return:test:002", reason: "damaged item",
        refundAmount: 5, refundCompanyAccountId: 8,
        lines: [{ purchaseLineId: 21, quantity: 1 }],
      },
    });
    expect(result).toMatchObject({ return_id: 301, refund_amount: "5.00" });
    expect(state.access).toHaveBeenNthCalledWith(1, 95, 7, expect.any(Array), "adjustInventory");
    expect(state.access).toHaveBeenNthCalledWith(2, 95, 7, expect.any(Array), "manageSupplierPayments");
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_return_to_supplier", {
      p_tenant_id: 44, p_site_id: 7, p_user_id: 95, p_purchase_id: 14,
      p_return_date: "2026-10-21", p_operation_key: "supplier-return:test:002",
      p_reason: "damaged item", p_notes: null,
      p_lines: [{ purchase_line_id: 21, quantity: 1 }],
      p_refund_amount: 5, p_refund_company_account_id: 8,
    });
  });

  it("requires adjustInventory before correcting a stock movement", async () => {
    state.rpc.mockClear();
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.correctStockMovement;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 93 } },
      input: { siteId: 7, movementId: 51, quantity: 2, reason: "count correction", operationKey: "stock-correction:test:1" },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenCalledWith(93, 7, expect.any(Array), "adjustInventory");
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("forwards a movement correction to the atomic, idempotent RPC", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      original_movement_id: 51, reversal_movement_id: 52, replacement_movement_id: 53,
      movement_type: "adjustment_in", quantity: "2", unit_cost: "3.3", total_cost_amount: "6.60",
      on_hand_quantity: "8", stock_value: "25.00", replayed: false,
    }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.correctStockMovement;
    const result = await mutation._def.resolver({
      ctx: { user: { id: 93 } },
      input: { siteId: 7, movementId: 51, quantity: 2, unitCost: 3.3, referenceNo: "FIX-51",
        notes: "recounted", reason: "count correction", operationKey: "stock-correction:test:1" },
    });
    expect(result).toMatchObject({ original_movement_id: 51, reversal_movement_id: 52, replacement_movement_id: 53 });
    expect(state.access).toHaveBeenCalledWith(93, 7, expect.any(Array), "adjustInventory");
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_correct_stock_movement", {
      p_tenant_id: 44, p_site_id: 7, p_user_id: 93, p_movement_id: 51, p_quantity: 2,
      p_unit_cost: 3.3, p_reference_no: "FIX-51", p_notes: "recounted",
      p_reason: "count correction", p_operation_key: "stock-correction:test:1",
    });
  });


  it("requires stock-adjustment permission before returning issued stock", async () => {
    state.rpc.mockClear();
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.returnFromIssue;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 96 } },
      input: { siteId: 7, sourceIssueMovementId: 51, quantity: 1, reason: "unused stock returned", operationKey: "issue-return:test:1" },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenCalledWith(96, 7, expect.any(Array), "adjustInventory");
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("forwards issue returns to the atomic RPC using the authorized tenant", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      return_movement_id: 61, source_issue_movement_id: 51, quantity: "1.000",
      unit_cost: "3.3300", total_cost_amount: "3.33", on_hand_quantity: "4.000",
      stock_value: "13.33", replayed: false,
    }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.returnFromIssue;
    const result = await mutation._def.resolver({
      ctx: { user: { id: 96 } },
      input: { siteId: 7, sourceIssueMovementId: 51, quantity: 1, reason: "unused stock returned",
        referenceNo: "RET-51", notes: "sealed item", operationKey: "issue-return:test:1" },
    });
    expect(result).toMatchObject({ return_movement_id: 61, source_issue_movement_id: 51, total_cost_amount: "3.33" });
    expect(state.access).toHaveBeenCalledWith(96, 7, expect.any(Array), "adjustInventory");
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_return_from_issue", {
      p_tenant_id: 44, p_site_id: 7, p_user_id: 96, p_source_issue_movement_id: 51,
      p_quantity: 1, p_reason: "unused stock returned", p_reference_no: "RET-51",
      p_notes: "sealed item", p_operation_key: "issue-return:test:1",
    });
  });
  it("scopes supplier ledger statement to the authorized tenant and branch", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({ data: {
      supplier: { id: 4, name: "Supplier A", supplier_code: "SUP-4" },
      site_id: 7, balance: "55.00", entry_count: 1, entries: [],
    }, error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.supplierLedgerStatement;
    const result = await query._def.resolver({
      ctx: { user: { id: 93 } }, input: { siteId: 7, supplierId: 4, limit: 200 },
    });
    expect(result).toMatchObject({ supplier: { id: 4 }, site_id: 7, balance: "55.00" });
    expect(state.access).toHaveBeenCalledWith(93, 7, expect.any(Array), "viewSupplierLedger");
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_supplier_ledger_statement", {
      p_tenant_id: 44, p_site_id: 7, p_supplier_id: 4, p_limit: 200,
    });
  });


  it("requires inventory-adjustment permission before executing a warehouse transfer", async () => {
    state.rpc.mockClear();
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.transferStock;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 98 } },
      input: { siteId: 7, itemId: 12, sourceWarehouseId: 3, destinationWarehouseId: 4,
        quantity: 2.5, operationKey: "stock-transfer:unauthorized" },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenCalledWith(98, 7, expect.any(Array), "adjustInventory");
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("validates that source and destination warehouses differ before running the resolver", async () => {
    state.rpc.mockClear();
    state.access.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.transferStock;
    const inputParser = mutation._def.inputs?.[0];
    expect(inputParser).toBeDefined();
    expect(() => inputParser.parse({
      siteId: 7, itemId: 12, sourceWarehouseId: 3, destinationWarehouseId: 3,
      quantity: 2, operationKey: "stock-transfer:same-warehouse",
    })).toThrow();
    expect(state.access).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("forwards the authorized tenant and idempotency key to the atomic warehouse-transfer RPC", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      transfer_id: 701, source_movement_id: 702, destination_movement_id: 703,
      quantity: "2.500", total_cost_amount: "8.33", replayed: false,
    }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.transferStock;
    const result = await mutation._def.resolver({
      ctx: { user: { id: 98 } },
      input: { siteId: 7, itemId: 12, sourceWarehouseId: 3, destinationWarehouseId: 4,
        quantity: 2.5, operationKey: "stock-transfer:stable-1", referenceNo: "TR-1", notes: "branch transfer" },
    });
    expect(result).toMatchObject({ transfer_id: 701, source_movement_id: 702, destination_movement_id: 703, replayed: false });
    expect(state.access).toHaveBeenCalledWith(98, 7, expect.any(Array), "adjustInventory");
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_transfer_stock", {
      p_tenant_id: 44, p_site_id: 7, p_user_id: 98, p_item_id: 12,
      p_source_warehouse_id: 3, p_destination_warehouse_id: 4, p_quantity: 2.5,
      p_operation_key: "stock-transfer:stable-1", p_reference_no: "TR-1", p_notes: "branch transfer",
    });
  });


  it("forwards the authorized tenant and stable idempotency key to stocktake count", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      stocktake_id: 80, item_id: 90, system_quantity: "4.000",
      counted_quantity: "3.000", variance_quantity: "-1.000",
      counted_at: "2026-10-31T10:00:00.000Z", replayed: false,
    }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.recordStocktakeCount;
    const result = await mutation._def.resolver({
      ctx: { user: { id: 98 } },
      input: {
        siteId: 7, stocktakeId: 80, itemId: 90, countedQuantity: 3,
        countedUnitCost: 4.5, countNotes: "counted at close",
        operationKey: "stocktake-count:stable-operation",
      },
    });
    expect(result).toMatchObject({ stocktake_id: 80, item_id: 90, replayed: false });
    expect(state.access).toHaveBeenCalledWith(98, 7, expect.any(Array), "manageStocktakes");
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_record_stocktake_count", {
      p_tenant_id: 44, p_site_id: 7, p_user_id: 98, p_stocktake_id: 80, p_item_id: 90,
      p_counted_quantity: 3, p_counted_unit_cost: 4.5, p_count_notes: "counted at close",
      p_operation_key: "stocktake-count:stable-operation",
    });
  });

  it("blocks a fuel fill before calling the database when the actor lacks the fuel capability", async () => {
    state.siteAccess.mockReset().mockResolvedValue({ tenantId: 44, permissions: ["viewInventoryReports"], allowedCapabilities: ["viewInventoryReports"] });
    state.rpc.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.recordFuelFill;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 55 } },
      input: {
        siteId: 7, generatorId: 10, fuelItemId: 12, sourceWarehouseId: 4, destinationWarehouseId: 5,
        litres: 5, occurredAt: "2026-10-22T09:00:00.000Z", operationKey: "fuel-fill:test-denied",
      },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.siteAccess).toHaveBeenCalledWith(55, 7, ["manageFuelAndConsumption", "viewInventoryReports"]);
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("records a fuel fill when no tank-level or operating-hours readings are supplied", async () => {
    state.siteAccess.mockReset().mockResolvedValue({ tenantId: 44, permissions: ["manageFuelAndConsumption", "viewInventoryReports"], allowedCapabilities: ["manageFuelAndConsumption", "viewInventoryReports"] });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      fuel_event_id: 901, stock_transfer_id: null, litres: 100,
      total_cost_amount: 560, replayed: false,
    }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.recordFuelFill;
    const result = await mutation._def.resolver({
      ctx: { user: { id: 55 } },
      input: {
        siteId: 7, generatorId: 10, fuelItemId: 12,
        sourceWarehouseId: 4, destinationWarehouseId: 5,
        litres: 100, occurredAt: "2026-11-04T20:00:00.000Z",
        operationKey: "fuel-fill:without-measurements",
      },
    });

    expect(result).toMatchObject({
      fuel_event_id: 901, stock_transfer_id: null, litres: 100,
      total_cost_amount: 560, replayed: false,
    });
    expect(state.siteAccess).toHaveBeenCalledWith(55, 7, ["manageFuelAndConsumption", "viewInventoryReports"]);
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_record_fuel_fill", {
      p_tenant_id: 44, p_site_id: 7, p_user_id: 55, p_generator_id: 10,
      p_fuel_item_id: 12, p_source_warehouse_id: 4, p_destination_warehouse_id: 5,
      p_litres: 100, p_occurred_at: "2026-11-04T20:00:00.000Z",
      p_level_before_liters: null, p_level_after_liters: null,
      p_operating_hours: null, p_reference_no: null, p_notes: null,
      p_operation_key: "fuel-fill:without-measurements",
    });
  });


  it("hides fuel-fill cost when the platform role policy denies report visibility", async () => {
    state.siteAccess.mockReset().mockResolvedValue({
      tenantId: 44,
      permissions: ["manageFuelAndConsumption", "viewInventoryReports"],
      allowedCapabilities: ["manageFuelAndConsumption"],
    });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      fuel_event_id: 902, stock_transfer_id: null, litres: 10,
      total_cost_amount: 56, replayed: false,
    }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.recordFuelFill;
    const result = await mutation._def.resolver({
      ctx: { user: { id: 55 } },
      input: {
        siteId: 7, generatorId: 10, fuelItemId: 12,
        sourceWarehouseId: 4, destinationWarehouseId: 5,
        litres: 10, occurredAt: "2026-11-04T20:00:00.000Z",
        operationKey: "fuel-fill:policy-redacted-cost",
      },
    });

    expect(result).toMatchObject({ fuel_event_id: 902, litres: 10, replayed: false });
    expect(result).not.toHaveProperty("total_cost_amount");
    expect(state.siteAccess).toHaveBeenCalledWith(55, 7, ["manageFuelAndConsumption", "viewInventoryReports"]);
  });

  it("denies fuel-reading writes before the RPC when the actor lacks fuel-management capability", async () => {
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    state.from.mockClear();
    state.rpc.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.recordFuelReading;

    await expect(mutation._def.resolver({
      ctx: { user: { id: 55 } },
      input: {
        siteId: 7,
        generatorId: 10,
        readingType: "operating_hours",
        readingValue: 102,
        recordedAt: "2026-10-22T09:00:00.000Z",
        operationKey: "fuel-reading:auth-denied",
      },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });

    expect(state.access).toHaveBeenCalledWith(55, 7, expect.any(Array), "manageFuelAndConsumption");
    expect(state.from).not.toHaveBeenCalled();
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("forwards a documented fuel reading correction through the protected RPC", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      reading_id: 901, reading_type: "operating_hours", reading_value: 102,
      recorded_at: "2026-10-22T09:00:00.000Z", corrects_reading_id: 900, replayed: false,
    }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.recordFuelReading;
    const result = await mutation._def.resolver({
      ctx: { user: { id: 55 } },
      input: {
        siteId: 7, generatorId: 10, readingType: "operating_hours", readingValue: 102,
        recordedAt: "2026-10-22T09:00:00.000Z", correctsReadingId: 900,
        correctionReason: "Correct meter transcription", operationKey: "fuel-reading:correction-1",
      },
    });
    expect(result).toMatchObject({ reading_id: 901, corrects_reading_id: 900 });
    expect(state.access).toHaveBeenCalledWith(55, 7, expect.any(Array), "manageFuelAndConsumption");
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_record_fuel_reading", {
      p_tenant_id: 44, p_site_id: 7, p_user_id: 55, p_generator_id: 10,
      p_reading_type: "operating_hours", p_tank_warehouse_id: null,
      p_reading_value: 102, p_recorded_at: "2026-10-22T09:00:00.000Z",
      p_reference_no: null, p_notes: null, p_corrects_reading_id: 900,
      p_correction_reason: "Correct meter transcription", p_operation_key: "fuel-reading:correction-1",
    });
  });

  it("requires report permission before computing measured fuel consumption", async () => {
    state.siteAccess.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    state.rpc.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.fuelConsumptionReport;
    await expect(query._def.resolver({
      ctx: { user: { id: 55 } },
      input: { siteId: 7, fromDate: "2026-10-01", toDate: "2026-10-22" },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.siteAccess).toHaveBeenCalledWith(55, 7, ["viewInventoryReports"]);
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("hides fuel cost fields from users who can manage fuel but lack report permission", async () => {
    state.siteAccess.mockReset().mockResolvedValue({ tenantId: 44, permissions: ["manageFuelAndConsumption", "viewInventoryReports"],
      allowedCapabilities: ["manageFuelAndConsumption"] });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      event_id: 80, generator_id: 10, litres: "5.000", unit_cost: "9.5000", total_cost_amount: "47.50",
    }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.listFuelEvents;
    const result = await query._def.resolver({
      ctx: { user: { id: 55 } },
      input: { siteId: 7, fromDate: "2026-10-01", toDate: "2026-10-22", limit: 50 },
    });
    expect(result).toEqual([{ event_id: 80, generator_id: 10, litres: "5.000" }]);
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_list_fuel_events", {
      p_tenant_id: 44, p_site_id: 7, p_from_date: "2026-10-01", p_to_date: "2026-10-22",
      p_generator_id: null, p_limit: 50,
    });
  });


  it("requires report permission and calls the cycle-aware fuel report with generator and tank filters", async () => {
    state.siteAccess.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    state.rpc.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.fuelConsumptionReportPeriod;
    await expect(query._def.resolver({
      ctx: { user: { id: 55 } },
      input: { siteId: 7, periodType: "cycle", anchorDate: "2026-10-22", generatorId: 10, tankWarehouseId: 20 },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.rpc).not.toHaveBeenCalled();

    state.siteAccess.mockReset().mockResolvedValue({ tenantId: 44, permissions: ["viewInventoryReports"],
      allowedCapabilities: ["viewInventoryReports"] });
    state.rpc.mockReset().mockResolvedValue({ data: [{ generator_id: 10, tank_warehouse_id: 20, actual_consumption_liters: "3.000" }], error: null });
    const result = await query._def.resolver({
      ctx: { user: { id: 55 } },
      input: { siteId: 7, periodType: "cycle", anchorDate: "2026-10-22", generatorId: 10, tankWarehouseId: 20 },
    });
    expect(result).toMatchObject([{ generator_id: 10, tank_warehouse_id: 20, actual_consumption_liters: "3.000" }]);
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_fuel_consumption_report_period", {
      p_tenant_id: 44, p_site_id: 7, p_period_type: "cycle", p_anchor_date: "2026-10-22",
      p_from_date: null, p_to_date: null, p_generator_id: 10, p_tank_warehouse_id: 20,
    });
  });

  it("requires report permission and fetches generator-level fuel consumption cost across stock warehouses", async () => {
    state.siteAccess.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    state.rpc.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.fuelConsumptionCostReportPeriod;
    expect(query._def.inputs[0].parse({
      siteId: 7, periodType: "cycle", anchorDate: "2026-10-22", generatorId: 10,
    })).toMatchObject({
      siteId: 7, periodType: "cycle", anchorDate: "2026-10-22", generatorId: 10,
    });
    await expect(query._def.resolver({
      ctx: { user: { id: 55 } },
      input: { siteId: 7, periodType: "cycle", anchorDate: "2026-10-22", generatorId: 10 },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.rpc).not.toHaveBeenCalled();

    state.siteAccess.mockReset().mockResolvedValue({ tenantId: 44, permissions: ["viewInventoryReports"],
      allowedCapabilities: ["viewInventoryReports"] });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      generator_id: 10, movement_count: 1, recorded_consumption_liters: "0.500",
      recorded_consumption_cost: "4.25", average_cost_per_liter: "8.5000",
    }], error: null });
    const result = await query._def.resolver({
      ctx: { user: { id: 55 } },
      input: { siteId: 7, periodType: "cycle", anchorDate: "2026-10-22", generatorId: 10 },
    });
    expect(result).toMatchObject([{
      generator_id: 10, movement_count: 1, recorded_consumption_liters: "0.500",
      recorded_consumption_cost: "4.25", average_cost_per_liter: "8.5000",
    }]);
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_fuel_consumption_cost_report_period", {
      p_tenant_id: 44, p_site_id: 7, p_period_type: "cycle", p_anchor_date: "2026-10-22",
      p_from_date: null, p_to_date: null, p_generator_id: 10,
    });
  });

  it("requires manageFuelAndConsumption before changing alert thresholds", async () => {
    state.access.mockReset().mockRejectedValue(new TRPCError({ code: "FORBIDDEN", message: "forbidden" }));
    state.rpc.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.upsertFuelAlertSettings;
    await expect(mutation._def.resolver({
      ctx: { user: { id: 55 } },
      input: { siteId: 7, generatorId: 10, tankWarehouseId: 20, lowLevelThresholdLiters: 12,
        abnormalLitresPerHourThreshold: 0.8, minimumHoursDelta: 1, isEnabled: true, operationKey: "alert-config:denied" },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.access).toHaveBeenCalledWith(55, 7, expect.any(Array), "manageFuelAndConsumption");
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("persists fuel alert settings with the authorized tenant and a replay-safe operation key", async () => {
    state.access.mockReset().mockResolvedValue({ tenantId: 44 });
    state.rpc.mockReset().mockResolvedValue({ data: [{
      setting_id: 300, generator_id: 10, tank_warehouse_id: 20,
      low_level_threshold_liters: "12.000", abnormal_litres_per_hour_threshold: "0.800",
      minimum_hours_delta: "1.000", is_enabled: true, replayed: false,
    }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const mutation = (powerhubInventoryRouter as any)._def.record.upsertFuelAlertSettings;
    const result = await mutation._def.resolver({
      ctx: { user: { id: 55 } },
      input: { siteId: 7, generatorId: 10, tankWarehouseId: 20, lowLevelThresholdLiters: 12,
        abnormalLitresPerHourThreshold: 0.8, minimumHoursDelta: 1, isEnabled: true, operationKey: "alert-config:1" },
    });
    expect(result).toMatchObject({ setting_id: 300, is_enabled: true, replayed: false });
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_upsert_fuel_alert_settings", {
      p_tenant_id: 44, p_site_id: 7, p_user_id: 55, p_generator_id: 10, p_tank_warehouse_id: 20,
      p_low_level_threshold_liters: 12, p_abnormal_litres_per_hour_threshold: 0.8,
      p_minimum_hours_delta: 1, p_is_enabled: true, p_operation_key: "alert-config:1",
    });
  });


  it("requires inventory report permission before fetching Phase D financial event details", async () => {
    state.siteAccess.mockReset().mockResolvedValue({
      tenantId: 44, role: "manager", permissions: ["manageFuelAndConsumption"],
      allowedCapabilities: ["manageFuelAndConsumption"], usesPermissionOverride: true,
    });
    state.rpc.mockClear();
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.phaseDFinancialDetails;
    await expect(query._def.resolver({
      ctx: { user: { id: 55 } },
      input: { siteId: 7, fromDate: "2026-10-01", toDate: "2026-10-23", limit: 20 },
    })).rejects.toMatchObject({ code: "FORBIDDEN" });
    expect(state.siteAccess).toHaveBeenCalledWith(55, 7, ["viewInventoryReports", "viewPurchases", "manageSupplierPayments", "viewSupplierLedger", "reverseSupplierPayments"]);
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it("filters Phase D financial events before pagination so hidden event cursors are never returned", async () => {
    state.siteAccess.mockReset().mockResolvedValue({
      tenantId: 44, role: "accountant", permissions: ["viewInventoryReports", "viewPurchases"],
      allowedCapabilities: ["viewInventoryReports", "viewPurchases"], usesPermissionOverride: true,
    });
    state.rpc.mockReset().mockResolvedValue({ data: [
      { event_date: "2026-10-01", event_type: "purchase_invoice", event_id: 10, reference_no: "PO-10", counterparty_name: "Supplier A", status: "received", amount: "50.00", related_reference: "INV-10", refund_amount: "0.00", allocation_count: 0 },
      { event_date: "2026-10-02", event_type: "purchase_invoice", event_id: 11, reference_no: "PO-11", counterparty_name: "Supplier A", status: "received", amount: "30.00", related_reference: "INV-11", refund_amount: "0.00", allocation_count: 0 },
      { event_date: "2026-10-03", event_type: "purchase_invoice", event_id: 12, reference_no: "PO-12", counterparty_name: "Supplier A", status: "received", amount: "20.00", related_reference: "INV-12", refund_amount: "0.00", allocation_count: 0 },
    ], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.phaseDFinancialDetails;
    const result = await query._def.resolver({
      ctx: { user: { id: 55 } },
      input: { siteId: 7, fromDate: "2026-10-01", toDate: "2026-10-23", limit: 2 },
    });
    expect(result.items).toHaveLength(2);
    expect(result.items.map((row: { event_id: number; event_type: string }) => [row.event_type, row.event_id])).toEqual([
      ["purchase_invoice", 10], ["purchase_invoice", 11],
    ]);
    expect(result.hasMore).toBe(true);
    expect(result.nextCursor).toEqual({
      afterDate: "2026-10-02", afterEventType: "purchase_invoice", afterEventId: 11,
    });
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_phase_d_financial_details", {
      p_tenant_id: 44, p_site_id: 7, p_from_date: "2026-10-01", p_to_date: "2026-10-23",
      p_limit: 3, p_after_date: null, p_after_event_type: null, p_after_event_id: null,
      p_include_purchase_invoices: true, p_include_supplier_events: false,
    });

    state.siteAccess.mockReset().mockResolvedValue({
      tenantId: 44, role: "accountant", permissions: ["viewInventoryReports", "viewSupplierLedger"],
      allowedCapabilities: ["viewInventoryReports", "viewSupplierLedger"], usesPermissionOverride: true,
    });
    state.rpc.mockReset().mockResolvedValue({ data: [
      { event_date: "2026-10-01", event_type: "supplier_payment", event_id: 20, reference_no: "PAY-20", counterparty_name: "Supplier A", status: "posted", amount: "25.00", related_reference: "PO-10", refund_amount: "0.00", allocation_count: 1 },
      { event_date: "2026-10-02", event_type: "supplier_return", event_id: 30, reference_no: "RET-30", counterparty_name: "Supplier A", status: "posted", amount: "5.00", related_reference: "PO-10", refund_amount: "0.00", allocation_count: 0 },
      { event_date: "2026-10-03", event_type: "supplier_payment", event_id: 21, reference_no: "PAY-21", counterparty_name: "Supplier A", status: "posted", amount: "9.00", related_reference: "PO-11", refund_amount: "0.00", allocation_count: 1 },
    ], error: null });
    const supplierResult = await query._def.resolver({
      ctx: { user: { id: 55 } },
      input: { siteId: 7, fromDate: "2026-10-01", toDate: "2026-10-23", limit: 2 },
    });
    expect(supplierResult.items.map((row: { event_type: string; event_id: number }) => [row.event_type, row.event_id])).toEqual([
      ["supplier_payment", 20], ["supplier_return", 30],
    ]);
    expect(supplierResult.nextCursor).toEqual({
      afterDate: "2026-10-02", afterEventType: "supplier_return", afterEventId: 30,
    });
    expect(state.rpc).toHaveBeenLastCalledWith("powerhub_inventory_phase_d_financial_details", {
      p_tenant_id: 44, p_site_id: 7, p_from_date: "2026-10-01", p_to_date: "2026-10-23",
      p_limit: 3, p_after_date: null, p_after_event_type: null, p_after_event_id: null,
      p_include_purchase_invoices: false, p_include_supplier_events: true,
    });
  });
  const phaseDReportCapabilities = ["viewInventoryReports", "viewPurchases", "manageSupplierPayments", "viewSupplierLedger", "reverseSupplierPayments"];
  // Match the live resolveSupabaseSiteCapabilityAccess contract: the caller
  // receives only requested capabilities that are granted and not policy-denied.
  const mockPhaseDReportAccess = (permissions: string[], deniedCapabilities: string[] = [], role = "accountant") => {
    state.siteAccess.mockReset().mockImplementation(async (_userId: number, _siteId: number, requested: string[]) => ({
      tenantId: 44, role, permissions, deniedCapabilities,
      allowedCapabilities: requested.filter(c => permissions.includes(c) && !deniedCapabilities.includes(c)),
    }));
  };

  it("requires inventory report permission before querying Phase D financial totals even with finance capabilities", async () => {
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.phaseDFinancialSummary;
    for (const [permissions, denied] of [
      [["viewPurchases", "manageSupplierPayments"], []],
      [["viewInventoryReports", "viewPurchases", "manageSupplierPayments"], ["viewInventoryReports"]],
    ]) {
      mockPhaseDReportAccess(permissions, denied);
      state.rpc.mockClear();
      await expect(query._def.resolver({
        ctx: { user: { id: 55 } },
        input: { siteId: 7, fromDate: "2026-10-01", toDate: "2026-10-23" },
      })).rejects.toMatchObject({ code: "FORBIDDEN" });
      expect(state.siteAccess).toHaveBeenCalledWith(55, 7, phaseDReportCapabilities);
      expect(state.rpc).not.toHaveBeenCalled();
    }
  });

  it("queries Phase D financial summary under tenant/site scope and masks fields without their finance capability", async () => {
    state.rpc.mockReset().mockResolvedValue({ data: [{
      purchase_invoice_count: 3, purchase_invoice_amount: "155.00",
      supplier_payment_count: 2, supplier_payment_amount: "80.00",
      supplier_return_count: 1, supplier_return_credit_amount: "12.50",
    }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const query = (powerhubInventoryRouter as any)._def.record.phaseDFinancialSummary;
    const querySummary = async () => query._def.resolver({
      ctx: { user: { id: 55 } },
      input: { siteId: 7, fromDate: "2026-10-01", toDate: "2026-10-23" },
    });
    const allVisible = {
      purchaseInvoiceCount: 3, purchaseInvoiceAmount: 155,
      supplierPaymentCount: 2, supplierPaymentAmount: 80,
      supplierReturnCount: 1, supplierReturnCreditAmount: 12.5,
    };
    const allMasked = {
      purchaseInvoiceCount: null, purchaseInvoiceAmount: null,
      supplierPaymentCount: null, supplierPaymentAmount: null,
      supplierReturnCount: null, supplierReturnCreditAmount: null,
    };

    mockPhaseDReportAccess(phaseDReportCapabilities, [], "owner");
    expect(await querySummary()).toEqual(allVisible);
    expect(state.siteAccess).toHaveBeenCalledWith(55, 7, phaseDReportCapabilities);
    expect(state.rpc).toHaveBeenCalledWith("powerhub_inventory_phase_d_financial_summary", {
      p_tenant_id: 44, p_site_id: 7, p_from_date: "2026-10-01", p_to_date: "2026-10-23",
    });

    mockPhaseDReportAccess(["viewInventoryReports", "viewPurchases"]);
    expect(await querySummary()).toEqual({
      ...allMasked, purchaseInvoiceCount: 3, purchaseInvoiceAmount: 155,
    });

    mockPhaseDReportAccess(["viewInventoryReports", "viewSupplierLedger"]);
    expect(await querySummary()).toEqual({
      ...allVisible, purchaseInvoiceCount: null, purchaseInvoiceAmount: null,
    });

    mockPhaseDReportAccess(["viewInventoryReports", "viewSupplierLedger", "manageSupplierPayments"]);
    expect(await querySummary()).toEqual(allVisible);

    mockPhaseDReportAccess(["viewInventoryReports"]);
    expect(await querySummary()).toEqual(allMasked);

    mockPhaseDReportAccess(["viewInventoryReports", "viewPurchases", "viewSupplierLedger"], ["viewPurchases"]);
    expect(await querySummary()).toEqual({
      ...allVisible, purchaseInvoiceCount: null, purchaseInvoiceAmount: null,
    });

    mockPhaseDReportAccess(phaseDReportCapabilities, ["viewPurchases", "manageSupplierPayments", "viewSupplierLedger", "reverseSupplierPayments"]);
    expect(await querySummary()).toEqual(allMasked);
  });


});


describe("PowerHub inventory mutation capability-denial matrix", () => {
  const cases = [
    {
      procedure: "createPurchaseAndReceive",
      capability: "createPurchases",
      input: {
        siteId: 7, supplierId: 4, warehouseId: 5,
        invoiceDate: "2026-11-09", receiptDate: "2026-11-09",
        paymentMode: "deferred", operationKey: "auth-matrix:auto-receipt",
        lines: [{ itemId: 9, quantity: 1, unit: "liter", unitsToBaseFactor: 1, unitPrice: 2,
          discountAmount: 0, taxAmount: 0 }],
      },
    },
    {
      procedure: "updateItem",
      capability: "editInventoryItems",
      input: { siteId: 7, itemId: 9, name: "Engine oil", category: "oil", accountingTreatment: "expense_on_issue", baseUnit: "liter", reorderPoint: 0 },
    },
    {
      procedure: "setItemActive",
      capability: "deactivateInventoryItems",
      input: { siteId: 7, itemId: 9, isActive: false, reason: "authorization matrix" },
    },
    {
      procedure: "createItemUnit",
      capability: "createInventoryItems",
      input: { siteId: 7, itemId: 9, unitLabel: "box", factorToBase: 10 },
    },
    {
      procedure: "setItemUnitActive",
      capability: "deactivateInventoryItems",
      input: { siteId: 7, itemId: 9, unitId: 3, isActive: false, reason: "authorization matrix" },
    },
    {
      procedure: "updateSupplier",
      capability: "editSuppliers",
      input: { siteId: 7, supplierId: 4, name: "Supplier", defaultPaymentTermsDays: 30 },
    },
    {
      procedure: "setSupplierActive",
      capability: "deactivateSuppliers",
      input: { siteId: 7, supplierId: 4, isActive: false, reason: "authorization matrix" },
    },
    {
      procedure: "createWarehouse",
      capability: "createWarehouses",
      input: { siteId: 7, code: "WH-AUTH-1", name: "Warehouse", locationType: "branch_warehouse" },
    },
    {
      procedure: "updateWarehouse",
      capability: "editWarehouses",
      input: { siteId: 7, warehouseId: 5, code: "WH-AUTH-1", name: "Warehouse", locationType: "branch_warehouse" },
    },
    {
      procedure: "setWarehouseActive",
      capability: "deactivateWarehouses",
      input: { siteId: 7, warehouseId: 5, isActive: false, reason: "authorization matrix" },
    },
    {
      procedure: "createStocktake",
      capability: "manageStocktakes",
      input: { siteId: 7, warehouseId: 5, reason: "Routine stocktake", operationKey: "auth-matrix:stocktake:create" },
    },
    {
      procedure: "recordStocktakeCount",
      capability: "manageStocktakes",
      input: { siteId: 7, stocktakeId: 8, itemId: 9, countedQuantity: 1.25, operationKey: "auth-matrix:stocktake:count" },
    },
    {
      procedure: "submitStocktake",
      capability: "manageStocktakes",
      input: { siteId: 7, stocktakeId: 8 },
    },
    {
      procedure: "postStocktake",
      capability: "approveStocktakes",
      input: { siteId: 7, stocktakeId: 8 },
    },
    {
      procedure: "cancelStocktake",
      capability: "manageStocktakes",
      input: { siteId: 7, stocktakeId: 8, reason: "Count must be reopened" },
    },
    {
      procedure: "recordSupplierOpeningBalance",
      capability: "manageSupplierPayments",
      input: { siteId: 7, supplierId: 4, amount: 12.5, asOfDate: "2026-10-23" },
    },
    {
      procedure: "recordSupplierPaymentBatch",
      capability: "manageSupplierPayments",
      input: {
        siteId: 7, supplierId: 4, companyAccountId: 1, amount: 10,
        paymentDate: "2026-10-23", operationKey: "auth-matrix:supplier-payment",
        allocations: [{ purchaseId: 2, amount: 10 }],
      },
    },
  ] as const;

  it.each(cases)(
    "denies $procedure before a database call when $capability is missing",
    async ({ procedure, capability, input }) => {
      state.from.mockClear();
      state.rpc.mockClear();
      state.access.mockReset().mockRejectedValue(new TRPCError({
        code: "FORBIDDEN",
        message: "forbidden",
      }));

      const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
      const mutation = (powerhubInventoryRouter as any)._def.record[procedure];

      await expect(mutation._def.resolver({
        ctx: { user: { id: 700 } },
        input,
      })).rejects.toMatchObject({ code: "FORBIDDEN" });

      expect(state.access).toHaveBeenCalledWith(
        700,
        input.siteId,
        expect.any(Array),
        capability,
      );
      expect(state.from).not.toHaveBeenCalled();
      expect(state.rpc).not.toHaveBeenCalled();
    },
  );

  it("tracks every protected inventory mutation in the capability-denial tests", () => {
    const routerSource = readFileSync(resolve(process.cwd(), "server/powerhub-inventory-router.ts"), "utf8");
    const testSource = readFileSync(resolve(process.cwd(), "server/powerhub-inventory-router.test.ts"), "utf8");
    const declarations = [...routerSource.matchAll(/^ {2}([A-Za-z_][A-Za-z0-9_]*): protectedProcedure/gm)];
    const mutationProcedures = declarations.filter((declaration, index) => {
      const end = declarations[index + 1]?.index ?? routerSource.length;
      return routerSource.slice(declaration.index, end).includes(".mutation(");
    }).map((declaration) => declaration[1]);

    // These procedures have dedicated denial tests above the table-driven matrix.
    const individualDenialProcedures = [
      "recordStockMovement", "returnFromIssue", "correctStockMovement", "createItem",
      "createSupplier", "createPurchase", "createWalkInPurchase", "cancelPurchase", "reverseSupplierPayment",
      "confirmPurchase", "recordSupplierPayment", "returnToSupplier", "transferStock",
      "receivePurchase", "upsertFuelAlertSettings", "recordFuelFill", "recordFuelReading",
    ] as const;
    const matrixProcedures = cases.map((entry) => entry.procedure);
    const matrixStart = testSource.indexOf('describe("PowerHub inventory mutation capability-denial matrix"');
    expect(matrixStart).toBeGreaterThan(-1);

    for (const procedure of individualDenialProcedures) {
      const token = `_def.record.${procedure}`;
      let cursor = testSource.indexOf(token);
      let hasDenialAssertion = false;
      while (cursor >= 0 && cursor < matrixStart) {
        const testStart = testSource.lastIndexOf('  it("', cursor);
        const nextTest = testSource.indexOf('  it("', cursor + token.length);
        const testBlock = testSource.slice(testStart >= 0 ? testStart : 0, nextTest >= 0 ? nextTest : matrixStart);
        if (testBlock.includes('rejects.toMatchObject({ code: "FORBIDDEN" })') &&
            testBlock.includes("not.toHaveBeenCalled()")) {
          hasDenialAssertion = true;
          break;
        }
        cursor = testSource.indexOf(token, cursor + token.length);
      }
      expect(hasDenialAssertion, `Missing direct denial assertion for ${procedure}`).toBe(true);
    }

    const coveredProcedures = [...matrixProcedures, ...individualDenialProcedures];
    expect(new Set(coveredProcedures).size).toBe(coveredProcedures.length);
    expect([...coveredProcedures].sort()).toEqual([...mutationProcedures].sort());
  });
});

describe("fuel-fill compound RPC rollback retry", () => {
  it("retries only the complete original fuel fill and preserves report-cost denial", async () => {
    state.siteAccess.mockReset().mockResolvedValue({ tenantId: 44, allowedCapabilities: ["manageFuelAndConsumption"] });
    state.rpc.mockReset().mockResolvedValueOnce({ data: null, error: { code: "40001", message: "serialization failure" } })
      .mockResolvedValueOnce({ data: [{ fuel_event_id: 901, stock_transfer_id: null, litres: 100, total_cost_amount: 560, replayed: false }], error: null });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const route = (powerhubInventoryRouter as any)._def.record.recordFuelFill;
    const input = { siteId: 7, generatorId: 10, fuelItemId: 12, sourceWarehouseId: 4, destinationWarehouseId: 5,
      litres: 100, occurredAt: "2026-11-04T20:00:00.000Z", levelBeforeLiters: 10, levelAfterLiters: 110,
      operatingHours: 55, operationKey: "fuel-fill:stable-retry" };
    const result = await route._def.resolver({ ctx: { user: { id: 55 } }, input });
    expect(state.rpc).toHaveBeenCalledTimes(2);
    const args = { p_tenant_id: 44, p_site_id: 7, p_user_id: 55, p_generator_id: 10, p_fuel_item_id: 12,
      p_source_warehouse_id: 4, p_destination_warehouse_id: 5, p_litres: 100, p_occurred_at: input.occurredAt,
      p_level_before_liters: 10, p_level_after_liters: 110, p_operating_hours: 55, p_reference_no: null,
      p_notes: null, p_operation_key: input.operationKey };
    for (const call of state.rpc.mock.calls) expect(call).toEqual(["powerhub_inventory_record_fuel_fill", args]);
    expect(result).toEqual({ fuel_event_id: 901, stock_transfer_id: null, litres: 100, replayed: false });
  });

  it("does not retry a fuel stock business rejection", async () => {
    state.siteAccess.mockReset().mockResolvedValue({ tenantId: 44, allowedCapabilities: ["manageFuelAndConsumption"] });
    state.rpc.mockReset().mockResolvedValue({ data: null, error: { code: "P0001", message: "INSUFFICIENT_STOCK" } });
    const { powerhubInventoryRouter } = await import("./powerhub-inventory-router");
    const route = (powerhubInventoryRouter as any)._def.record.recordFuelFill;
    await expect(route._def.resolver({ ctx: { user: { id: 55 } }, input: {
      siteId: 7, generatorId: 10, fuelItemId: 12, sourceWarehouseId: 4, destinationWarehouseId: 5,
      litres: 100, occurredAt: "2026-11-04T20:00:00.000Z", operationKey: "fuel-fill:insufficient-retry-test",
    } })).rejects.toMatchObject({ code: "CONFLICT" });
    expect(state.rpc).toHaveBeenCalledTimes(1);
  });
});
