import { describe, expect, it } from "vitest";
import { confirmedPaymentResult, confirmedDepositRefundResult, calculateInvoiceAmounts, hashInvoiceShareToken, nextInvoiceNo } from "./powerhub-utils";

describe("PowerHub financial utilities", () => {
  it("calculates invoice totals including fixed fee, tax and discount", () => {
    expect(calculateInvoiceAmounts({ consumptionKwh: 120, pricePerKwh: 0.5, fixedFee: 5, taxRate: 10, discountAmount: 3 }))
      .toEqual({ energyAmount: 60, subtotal: 65, taxAmount: 6.5, totalAmount: 68.5 });
  });

  it("creates a global annual invoice number independent of site", () => {
    expect(nextInvoiceNo("BAG-01", "2026-08", 1)).toBe("INV-2026-0001");
    expect(nextInvoiceNo("SITE-99", "2026-09", 12)).toBe("INV-2026-0012");
  });

  it("keeps invoice references distinct for sequence numbers", () => {
    const references = [1, 2, 3].map((sequence) => nextInvoiceNo("BAG-01", "2026-08", sequence));
    expect(new Set(references).size).toBe(3);
  });

  it("keeps the same sequence value globally regardless of site code", () => {
    expect(nextInvoiceNo("BAG-01", "2026-08", 7)).toBe(nextInvoiceNo("OTHER-SITE", "2026-08", 7));
  });

  it("hashes share tokens without returning their raw value", () => {
    expect(hashInvoiceShareToken("shared-token")).not.toContain("shared-token");
    expect(hashInvoiceShareToken("shared-token")).toBe(hashInvoiceShareToken("shared-token"));
  });
});

describe("financial RPC acknowledgement contracts", () => {
  it("accepts canonical payment identity and actual replay flag", () => {
    expect(confirmedPaymentResult([{ payment_id: "81", replayed: true }])).toEqual({ id: 81, replayed: true });
  });
  it.each([null, [], [{payment_id: 81}], [{payment_id: true,replayed: true}], [{payment_id:"081",replayed:false}], [{payment_id:81,replayed:"false"}], [{payment_id:81,replayed:true},{payment_id:82,replayed:true}]].map(data => ({data})))("rejects unconfirmed payment outcome %j", ({data}) => {
    expect(confirmedPaymentResult(data)).toBeNull();
  });
  const mixed = {payment_id:81,replayed:false,security_deposit_balance:0,applied_to_invoices:"60.00",refunded_amount:40,remaining_outstanding:0,terminated:false,termination_blocked:false};
  it("accepts full cash and noncash settlement outcomes without coercing flags", () => {
    expect(confirmedDepositRefundResult([mixed],100)).toMatchObject({id:81,appliedToInvoices:"60.00",refundedAmount:"40"});
    expect(confirmedDepositRefundResult([{...mixed,payment_id:null,applied_to_invoices:100,refunded_amount:0,remaining_outstanding:30,termination_blocked:true}],100)).toMatchObject({id:null,terminationBlocked:true});
  });
  it.each([{payment_id:null},{replayed:"false"},{refunded_amount:39},{security_deposit_balance:1},{remaining_outstanding:null},{terminated:true,remaining_outstanding:30},{termination_blocked:true,terminated:true},{applied_to_invoices:"60.001"}])("rejects inconsistent settlement %j", patch => {
    expect(confirmedDepositRefundResult([{...mixed,...patch}],100)).toBeNull();
  });
});
