// Detached candidate. No token, global fetch, queue, worker or hosted wiring.
// Wire shape: https://developers.facebook.com/documentation/business-messaging/whatsapp/overview
import { createHash } from "node:crypto";

function whole(value, pattern, maximum) {
  return typeof value === "string" && value.length <= maximum &&
    (pattern.exec(value)?.[0] === value);
}

export function previewWhatsAppTemplate({ route, template, job }) {
  // All three inputs must come from trusted, independently verified records in
  // a future integration. These checks only compare scope; they do not approve a send.
  if (!route || !template || !job || !whole(job.scope, /^[1-9]\d*:[1-9]\d*$/, 41) ||
      job.scope !== route.scope || job.scope !== template.scope ||
      !whole(route.phoneNumberId, /^[1-9]\d*$/, 32) ||
      template.phoneNumberId !== route.phoneNumberId ||
      !whole(route.graphVersion, /^v[1-9]\d?\.0$/, 6) ||
      !whole(job.recipient, /^\+[1-9]\d{6,14}$/, 16) ||
      template.status !== "APPROVED" || template.kind !== "static_template" ||
      !whole(template.name, /^[a-z0-9_]+$/, 512) ||
      !whole(template.locale, /^[a-z]{2,3}(?:_[A-Z]{2})?$/, 6)) return null;

  return {
    endpoint: `https://graph.facebook.com/${route.graphVersion}/${route.phoneNumberId}/messages`,
    body: {
      messaging_product: "whatsapp",
      to: job.recipient.slice(1),
      type: "template",
      template: { name: template.name, language: { code: template.locale } },
    },
    executionAuthorized: false,
  };
}

// Invoice URL buttons use only a suffix. The approved provider template owns
// the prefix. Bind it to the separately approved application origin and to the
// exact delivered invoice's existing share record, never to arbitrary job text.
export function previewWhatsAppInvoice({ route, template, job, share, recipient, now }) {
  if (!route || !template || !job || !share || job.purpose !== "invoice_issued" ||
      template.kind !== "invoice_link_template" || template.buttonIndex !== 0 ||
      job.scope !== share.scope || share.purpose !== job.purpose ||
      !whole(job.invoiceId, /^[1-9]\d*$/, 20) || share.invoiceId !== job.invoiceId ||
      !whole(job.subscriberId, /^[1-9]\d*$/, 20) || share.subscriberId !== job.subscriberId ||
      recipient?.eligibleForWhatsApp !== true || recipient.scope !== job.scope ||
      recipient.subscriberId !== job.subscriberId || recipient.whatsappNumber !== job.recipient ||
      share.active !== true || !Number.isSafeInteger(now) || now <= 0 ||
      !Number.isSafeInteger(share.expiresAt) || share.expiresAt <= now ||
      !whole(share.token, /^[A-Za-z0-9_-]{32}$/, 32) ||
      !whole(share.tokenHash, /^[0-9a-f]{64}$/, 64) ||
      createHash("sha256").update(share.token).digest("hex") !== share.tokenHash ||
      !whole(route.invoiceOrigin, /^https:\/\/[a-z0-9.-]+\.[a-z]{2,63}$/, 261) ||
      template.approvedUrlPattern !== route.invoiceOrigin + "/invoice/{{1}}") return null;

  try {
    if (new URL(route.invoiceOrigin).origin !== route.invoiceOrigin) return null;
  } catch {
    return null;
  }

  const preview = previewWhatsAppTemplate({
    route, template: { ...template, kind: "static_template" }, job,
  });
  if (!preview) return null;
  preview.body.template.components = [{
    type: "button", sub_type: "url", index: "0",
    parameters: [{ type: "text", text: share.token }],
  }];
  return preview;
}

// Only classifies evidence of provider submission, never delivery. When there
// is any ambiguity, preserve custody and prohibit automatic resubmission.
export function classifyWhatsAppTemplateResponse(status, payload) {
  const entry = Array.isArray(payload?.messages) && payload.messages.length === 1
    ? payload.messages[0] : null;
  if (Number.isInteger(status) && status >= 200 && status < 300 && !payload?.error &&
      whole(entry?.id, /^wamid\.[A-Za-z0-9_+\/=-]+$/, 512) &&
      (entry.message_status === undefined || entry.message_status === "accepted" ||
       entry.message_status === "held_for_quality_assessment")) {
    return {
      state: entry.message_status === "held_for_quality_assessment" ? "provider_held" : "provider_received",
      providerId: entry.id,
      delivered: false,
      autoRetry: false,
    };
  }
  return { state: "needs_reconciliation", delivered: false, autoRetry: false };
}
