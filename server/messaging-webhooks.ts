import crypto from "node:crypto";
import type { Request, Response } from "express";
import { supabaseAdmin } from "./supabase-admin";
import { decryptTenantCredential, hashWebhookVerifyToken } from "./tenant-crypto";

type RawRequest = Request & { rawBody?: Buffer };
type WhatsAppCredential = { accessToken: string; appSecret?: string };
type WhatsAppChange = { value?: { metadata?: { phone_number_id?: unknown }; statuses?: Array<{ id?: string; status?: string }> } };
const callbackTransitions = new Map<string, {next: string; previous: string[]}>([
  ["sent", { next: "submitted", previous: ["pending", "processing"] }],
  ["failed", { next: "failed", previous: ["pending", "processing", "submitted"] }],
  ["delivered", { next: "delivered", previous: ["pending", "processing", "submitted", "failed"] }],
  ["read", { next: "read", previous: ["pending", "processing", "submitted", "failed", "delivered"] }],
]);

function verifySignature(rawBody: Buffer | undefined, signature: string | undefined, appSecret: string | undefined) {
  if (!rawBody || !signature || !appSecret) return false;
  const expected = `sha256=${crypto.createHmac("sha256", appSecret).update(rawBody).digest("hex")}`;
  const actual = Buffer.from(signature);
  const expectedBuffer = Buffer.from(expected);
  return actual.length === expectedBuffer.length && crypto.timingSafeEqual(actual, expectedBuffer);
}

function readCredential(ciphertext: string, iv: string): WhatsAppCredential {
  const raw = decryptTenantCredential(ciphertext, iv);
  try { return JSON.parse(raw) as WhatsAppCredential; } catch { return { accessToken: raw }; }
}

export async function verifyWhatsAppWebhook(req: Request, res: Response) {
  const tenantId = Number(req.params.tenantId);
  const token = typeof req.query["hub.verify_token"] === "string" ? req.query["hub.verify_token"] : "";
  const challenge = typeof req.query["hub.challenge"] === "string" ? req.query["hub.challenge"] : "";
  if (!Number.isInteger(tenantId) || req.query["hub.mode"] !== "subscribe" || !token || !challenge) return res.sendStatus(403);
  const { data: configuration, error } = await supabaseAdmin().from("tenant_messaging_configurations")
    .select("webhook_verify_token_hash")
    .eq("tenant_id", tenantId)
    .eq("channel", "whatsapp")
    .eq("is_active", true)
    .maybeSingle();
  if (error) return res.status(503).json({ error: "database_unavailable" });
  if (!configuration?.webhook_verify_token_hash) return res.sendStatus(403);

  const expectedHash = hashWebhookVerifyToken(token);
  const actualHash = Buffer.from(configuration.webhook_verify_token_hash);
  const expectedHashBuffer = Buffer.from(expectedHash);
  if (actualHash.length !== expectedHashBuffer.length || !crypto.timingSafeEqual(actualHash, expectedHashBuffer)) return res.sendStatus(403);
  res.setHeader("Content-Type", "text/plain; charset=utf-8");
  return res.status(200).end(Buffer.from(challenge, "utf8"));
}

export async function receiveWhatsAppWebhook(req: RawRequest, res: Response) {
  const tenantId = Number(req.params.tenantId);
  if (!Number.isInteger(tenantId)) return res.sendStatus(404);
  const { data: configuration, error } = await supabaseAdmin().from("tenant_messaging_configurations")
    .select("credential_ciphertext, credential_iv, phone_number_id")
    .eq("tenant_id", tenantId)
    .eq("channel", "whatsapp")
    .eq("is_active", true)
    .maybeSingle();
  if (error) return res.status(503).json({ error: "database_unavailable" });
  if (!configuration?.credential_ciphertext || !configuration.credential_iv) return res.sendStatus(403);

  const credential = readCredential(configuration.credential_ciphertext, configuration.credential_iv);
  const signature = typeof req.headers["x-hub-signature-256"] === "string" ? req.headers["x-hub-signature-256"] : undefined;
  if (!verifySignature(req.rawBody, signature, credential.appSecret)) return res.sendStatus(403);

  const changes = (req.body?.entry ?? []).flatMap((entry: { changes?: WhatsAppChange[] }) => entry.changes ?? []);
  // HMAC authenticates the Meta app, not the configured WhatsApp sender. The
  // same app secret can sign callbacks for other numbers. Validate all
  // status-bearing changes before applying any UPDATE, including mixed batches.
  const sender = configuration.phone_number_id;
  if (typeof sender !== "string" || !sender.trim() ||
      changes.some((change: WhatsAppChange) => (change.value?.statuses?.length ?? 0) > 0 &&
        change.value?.metadata?.phone_number_id !== sender)) return res.sendStatus(403);
  // Matching the current sender is not proof of historical provider custody.
  for (const change of changes) for (const status of change.value?.statuses ?? []) {
    if (!status.id || typeof status.status !== "string") continue;
    const transition = callbackTransitions.get(status.status);
    if (!transition) continue;
    // Restrict the UPDATE itself. A later callback can arrive first, so a
    // separate read followed by a write would still allow a stale downgrade.
    const { error: updateError } = await supabaseAdmin().from("notification_messages")
      .update({ status: transition.next })
      .eq("tenant_id", tenantId)
      .eq("channel", "whatsapp")
      .eq("provider_message_id", status.id)
      .in("status", transition.previous);
    if (updateError) return res.status(503).json({ error: "database_unavailable" });
  }
  return res.status(200).json({ received: true });
}
