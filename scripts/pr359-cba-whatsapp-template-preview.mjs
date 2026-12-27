// Detached candidate. No token, global fetch, queue, worker or hosted wiring.
// Wire shape: https://developers.facebook.com/documentation/business-messaging/whatsapp/overview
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
