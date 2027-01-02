import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { test } from "node:test";
import { classifyWhatsAppTemplateResponse, previewWhatsAppInvoice, previewWhatsAppTemplate } from "./pr359-cba-whatsapp-template-preview.mjs";

const fixture = () => ({
  route: { scope: "10:20", graphVersion: "v27.0", phoneNumberId: "123456789" },
  template: { scope: "10:20", phoneNumberId: "123456789", status: "APPROVED", kind: "static_template", name: "invoice_ready", locale: "ar" },
  job: { scope: "10:20", recipient: "+12025550101" },
});

test("exact static approved template envelope, without token or execution rights", () => {
  assert.deepEqual(previewWhatsAppTemplate(fixture()), {
    endpoint: "https://graph.facebook.com/v27.0/123456789/messages",
    body: { messaging_product: "whatsapp", to: "12025550101", type: "template", template: { name: "invoice_ready", language: { code: "ar" } } },
    executionAuthorized: false,
  });
});

for (const [part, field, invalid] of [
  ["job", "scope", "10:21"], ["template", "scope", "11:20"],
  ["template", "phoneNumberId", "123456788"], ["route", "phoneNumberId", "123/a"],
  ["route", "graphVersion", "v27.0/../v27.0"], ["job", "recipient", "+12025550101\n"],
  ["job", "recipient", "0591234567"], ["template", "status", "PENDING"],
  ["template", "kind", "body_variables"], ["template", "locale", "ar\n"],
  ["template", "name", "invoice_ready\t"],
]) {
  test(`rejects invalid ${part}.${field}`, () => {
    const input = fixture();
    input[part][field] = invalid;
    assert.equal(previewWhatsAppTemplate(input), null);
  });
}

test("provider acceptance or quality hold is neither delivery nor retry permission", () => {
  for (const message_status of [undefined, "accepted", "held_for_quality_assessment"]) {
    assert.deepEqual(classifyWhatsAppTemplateResponse(200, { messages: [{ id: "wamid.XY_1", message_status }] }), {
      state: message_status === "held_for_quality_assessment" ? "provider_held" : "provider_received", providerId: "wamid.XY_1", delivered: false, autoRetry: false,
    });
  }
});

test("timeouts, errors, unexpected provider state or unusable IDs never authorize replay", () => {
  const valid = { id: "wamid.XY_1" };
  for (const [status, payload] of [
    [undefined, undefined], [503, { messages: [valid] }], [400, { error: { code: 1 } }], [429, null],
    [200, { messages: [] }], [200, { messages: [valid, valid] }],
    [200, { messages: [valid], error: { code: 1 } }], [200, { messages: [{ id: "wamid.X\n" }] }],
    [200, { messages: [{ ...valid, message_status: "unknown_future_status" }] }],
    [200, { messages: [{ id: "id" }] }], [200, null], ["200", { messages: [valid] }],
  ]) {
    assert.deepEqual(classifyWhatsAppTemplateResponse(status, payload), {
      state: "needs_reconciliation", delivered: false, autoRetry: false,
    });
  }
});

const invoiceFixture = () => {
  const { route, template, job } = fixture();
  return {
    route: { ...route, invoiceOrigin: "https://billing.example.test" },
    template: { ...template, kind: "invoice_link_template", buttonIndex: 0, approvedUrlPattern: "https://billing.example.test/invoice/{{1}}" },
    job: { ...job, purpose: "invoice_issued", invoiceId: "45", subscriberId: "63" },
    share: { scope: job.scope, purpose: "invoice_issued", invoiceId: "45", subscriberId: "63", active: true, expiresAt: 20, token: "a".repeat(32), tokenHash: createHash("sha256").update("a".repeat(32)).digest("hex") },
    recipient: { scope: job.scope, subscriberId: "63", whatsappNumber: job.recipient, ordinaryPhone: job.recipient, eligibleForWhatsApp: true },
    now: 10,
  };
};

test("invoice URL template emits only the approved path suffix", () => {
  const input = invoiceFixture();
  const p = previewWhatsAppInvoice(input);
  assert.equal(p.executionAuthorized, false);
  assert.deepEqual(p.body.template.components, [{
    type: "button", sub_type: "url", index: "0",
    parameters: [{ type: "text", text: input.share.token }],
  }]);
  assert.equal(JSON.stringify(p).includes(input.route.invoiceOrigin), false);
  assert.equal(previewWhatsAppTemplate(input), null);
});

for (const [part, field, value] of [
  ["job", "purpose", "security_deposit_refund"], ["share", "purpose", "payment"],
  ["share", "scope", "10:21"], ["share", "subscriberId", "64"], ["share", "invoiceId", "46"],
  ["share", "active", false], ["share", "expiresAt", 10], ["share", "expiresAt", NaN],
  ["share", "token", "b".repeat(32)],
  ["share", "tokenHash", null],
  ["recipient", "whatsappNumber", null],
  ["recipient", "whatsappNumber", "+12025550102"],
  ["recipient", "eligibleForWhatsApp", false],
  ["recipient", "eligibleForWhatsApp", undefined],
  ["recipient", "scope", "10:21"],
  ["recipient", "subscriberId", "64"],
  ["share", "token", "../invoice/elsewhere"], ["share", "token", "a".repeat(31) + "/"],
  ["template", "buttonIndex", 1], ["template", "approvedUrlPattern", "https://other.example.test/invoice/{{1}}"],
  ["template", "approvedUrlPattern", "https://billing.example.test/invoice/?token={{1}}"],
  ["route", "invoiceOrigin", "http://billing.example.test"], ["route", "invoiceOrigin", "https://billing.example.test/path"],
]) {
  test(`invoice rejects mismatched or invalid ${part}.${field}`, () => {
    const input = invoiceFixture();
    input[part][field] = value;
    assert.equal(previewWhatsAppInvoice(input), null);
  });
}
