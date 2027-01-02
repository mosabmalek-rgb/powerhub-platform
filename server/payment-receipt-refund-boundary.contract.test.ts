import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

describe("manual collection receipt boundary", () => {
  it("rejects outgoing deposit refunds before preparing or dispatching a receipt", () => {
    const source = readFileSync("server/powerhub.ts", "utf8");
    const start = source.indexOf("sendPaymentReceiptSms: protectedProcedure");
    const end = source.indexOf("companyAccounts: router(", start);
    expect(start).toBeGreaterThan(-1);
    expect(end).toBeGreaterThan(start);
    const route = source.slice(start, end);
    const guard = route.indexOf('if (payment.payment_purpose === "security_deposit_refund") throw new TRPCError');
    expect(route).toContain('payment_no, amount, payment_purpose');
    expect(guard).toBeGreaterThan(-1);
    for (const operation of ['renderPaymentReceiptTemplate(', 'rpc("powerhub_queue_payment_sms"', 'processNotificationById(']) {
      expect(route.indexOf(operation)).toBeGreaterThan(guard);
    }
  });
});
