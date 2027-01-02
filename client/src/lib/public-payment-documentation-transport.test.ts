import { describe, expect, it } from "vitest";
import { isAnonymousPublicPaymentDocumentationOperation as select } from "./public-payment-documentation-transport";

const publicPage = "/payment-documentation/public/synthetic-token-only";
const context = { path: "powerhub.paymentDocumentation.publicContext", type: "query" };
const submit = { path: "powerhub.paymentDocumentation.publicSubmit", type: "mutation" };

describe("public payment documentation anonymous transport selection", () => {
  it("selects only the two exact ordinary public operations", () => {
    expect(select(publicPage, context)).toBe(true);
    expect(select(publicPage, submit)).toBe(true);
    expect(select(publicPage + "/", context)).toBe(true);
    expect(select(publicPage, { ...context, type: "mutation" })).toBe(false);
    expect(select(publicPage, { ...submit, type: "query" })).toBe(false);
  });
  it.each(["", "/", "/payment-documentation", "/payment-documentation/public",
    "/payment-documentation/public/", publicPage + "/extra", "/invoice/synthetic-token-only"])(
    "does not select an anonymous documentation link outside its route: %s", route => {
      expect(select(route, context)).toBe(false);
      expect(select(route, submit)).toBe(false);
    },
  );
  it.each([
    "auth.me", "powerhub.paymentDocumentation.availableAccounts", "powerhub.paymentDocumentation.searchSubscriber",
    "powerhub.paymentDocumentation.list", "powerhub.paymentDocumentation.submit",
    "powerhub.paymentDocumentation.publicStatus", "powerhub.invoices.publicByToken",
  ])("routes unrelated operation %s through its existing transport even on the public page", path => {
    for (const type of ["query", "mutation", "subscription"]) {
      expect(select(publicPage, { path, type })).toBe(false);
      expect(select("/payment-documentation", { path, type })).toBe(false);
    }
  });
  it("does not select mixed or lookalike operation names", () => {
    expect(select(publicPage, { ...context, path: context.path + ",auth.me" })).toBe(false);
    expect(select(publicPage, { ...submit, path: submit.path + ".extra" })).toBe(false);
  });
});
