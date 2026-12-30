export type ChatConversationEvent =
  | { event: "chat_message"; message_id: number; conversation_id: number; created_at: string }
  | { event: "chat_receipt_refresh"; conversation_id: number }
  | { event: "chat_receipt"; message_id: number; conversation_id: number; user_id: number; delivered_at: string | null; read_at: string | null };

export type ChatNotificationEvent = {
  event: "chat_notification";
  notification_id: number;
  conversation_id: number;
  message_id: number | null;
  created_at: string;
};

const record = (value: unknown): Record<string, unknown> | null =>
  typeof value === "object" && value !== null && !Array.isArray(value) ? value as Record<string, unknown> : null;
const id = (value: unknown): value is number =>
  typeof value === "number" && Number.isSafeInteger(value) && value > 0;
const timestamp = (value: unknown): value is string => typeof value === "string" && value.length > 0;
const nullableTimestamp = (value: unknown): value is string | null => value === null || timestamp(value);

const tables = { chat_message: "chat_messages", chat_receipt: "chat_message_receipts", chat_notification: "chat_inbox_notifications" } as const;
function broadcastRow(event: keyof typeof tables, payload: unknown) {
  const body = record(payload);
  if (!body) return null;
  if ("record" in body || "table" in body || "schema" in body || "operation" in body) {
    if (body.schema !== "public" || body.table !== tables[event]) return null;
    if (body.operation !== "INSERT" && !(event === "chat_receipt" && body.operation === "UPDATE")) return null;
    const row = record(body.record);
    return row && { row, envelope: true };
  }
  return { row: body, envelope: false };
}

export function decodeChatConversationEvent(
  event: ChatConversationEvent["event"], conversationId: number, payload: unknown,
): ChatConversationEvent | null {
  if (event === "chat_receipt_refresh") {
    const body = record(payload);
    if (!body || body.conversation_id !== conversationId || !id(body.conversation_id) ||
        Object.keys(body).some(key => key !== "conversation_id" && key !== "id")) return null;
    return { event, conversation_id: conversationId };
  }
  const decoded = broadcastRow(event, payload);
  if (!decoded || !id(decoded.row.conversation_id) || decoded.row.conversation_id !== conversationId) return null;
  const { row, envelope } = decoded;
  if (event === "chat_message") {
    const messageId = envelope ? row.id : row.message_id;
    return id(messageId) && timestamp(row.created_at)
      ? { event, message_id: messageId, conversation_id: conversationId, created_at: row.created_at } : null;
  }
  return id(row.message_id) && id(row.user_id) && nullableTimestamp(row.delivered_at) && nullableTimestamp(row.read_at)
    ? { event, message_id: row.message_id, conversation_id: conversationId, user_id: row.user_id, delivered_at: row.delivered_at, read_at: row.read_at } : null;
}

export function decodeChatNotificationEvent(userId: number, payload: unknown): ChatNotificationEvent | null {
  const decoded = broadcastRow("chat_notification", payload);
  if (!decoded) return null;
  const { row, envelope } = decoded;
  if ((envelope || "user_id" in row) && row.user_id !== userId) return null;
  const notificationId = envelope ? row.id : row.notification_id;
  if (!id(notificationId) || !id(row.conversation_id) || !(row.message_id === null || id(row.message_id)) || !timestamp(row.created_at)) return null;
  return { event: "chat_notification", notification_id: notificationId, conversation_id: row.conversation_id, message_id: row.message_id, created_at: row.created_at };
}
