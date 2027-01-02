import { describe, expect, it, vi } from "vitest";
import { decodeChatConversationEvent, decodeChatNotificationEvent } from "./chat-realtime-event";

import { subscribeToChatConversation, subscribeToChatNotifications } from "./chatReceipts";

const mock = vi.hoisted(() => {
  const handlers = new Map<string, (event: { payload: unknown }) => void>();
  const channel = { on: vi.fn((_kind, filter: { event: string }, fn) => handlers.set(filter.event, fn)), subscribe: vi.fn() };
  return { handlers, channel, open: vi.fn(() => channel), close: vi.fn() };
});
vi.mock("./supabase", () => ({ supabase: { channel: mock.open, removeChannel: mock.close } }));

const now = "2026-12-22T19:35:00Z";
const change = (table: string, operation: string, record: Record<string, unknown>) => ({
  id: "broadcast-message-uuid", schema: "public", table, operation, record, old_record: null,
});

describe("PowerHub chat broadcast payloads", () => {
  it("maps the real message row ID, not the realtime delivery ID", () => {
    const scope = { conversation_id: 8, created_at: now };
    const expected = { event: "chat_message", message_id: 17, ...scope };
    expect(decodeChatConversationEvent("chat_message", 8, change("chat_messages", "INSERT", { id: 17, ...scope, body: "not forwarded" }))).toEqual(expected);
    expect(decodeChatConversationEvent("chat_message", 8, { message_id: 17, ...scope })).toEqual(expected);
  });
  it.each(["INSERT", "UPDATE"])("decodes receipts from both installed operation conventions (%s)", operation => {
    const receipt = { message_id: 17, conversation_id: 8, user_id: 6, delivered_at: now, read_at: null };
    expect(decodeChatConversationEvent("chat_receipt", 8, change("chat_message_receipts", operation, { id: 19, ...receipt }))).toEqual({ event: "chat_receipt", ...receipt });
  });
  it("derives the notification ID without leaking additional row data", () => {
    const fields = { conversation_id: 8, message_id: null, created_at: now };
    const expected = { event: "chat_notification", notification_id: 44, ...fields };
    expect(decodeChatNotificationEvent(6, change("chat_inbox_notifications", "INSERT", { id: 44, user_id: 6, ...fields, title: "not forwarded" }))).toEqual(expected);
    expect(decodeChatNotificationEvent(6, { notification_id: 44, ...fields })).toEqual(expected);
  });
  it("rejects malformed rows, the wrong room/user/table, and unexpected operations", () => {
    const message = { id: 17, conversation_id: 8, created_at: now };
    expect(decodeChatConversationEvent("chat_message", 3, change("chat_messages", "INSERT", message))).toBeNull();
    expect(decodeChatConversationEvent("chat_message", 8, change("chat_messages", "UPDATE", message))).toBeNull();
    expect(decodeChatConversationEvent("chat_message", 8, change("chat_inbox_notifications", "INSERT", message))).toBeNull();
    expect(decodeChatConversationEvent("chat_message", 8, change("chat_messages", "INSERT", { ...message, id: 1e20 }))).toBeNull();
    expect(decodeChatNotificationEvent(6, change("chat_inbox_notifications", "INSERT", { id: 44, user_id: 7, conversation_id: 8, message_id: 17, created_at: now }))).toBeNull();
    expect(decodeChatNotificationEvent(6, { id: "broadcast-message-uuid" })).toBeNull();
  });
});

it("passes normalized provider payloads through the existing private subscriptions", () => {
  const conversation = vi.fn(), notification = vi.fn();
  const stopRoom = subscribeToChatConversation(8, conversation);
  const stopInbox = subscribeToChatNotifications(6, notification);
  expect(mock.open).toHaveBeenNthCalledWith(1, "chat:conversation:8", { config: { private: true } });
  expect(mock.open).toHaveBeenNthCalledWith(2, "chat:user:6", { config: { private: true } });
  mock.handlers.get("chat_message")!({ payload: change("chat_messages", "INSERT", { id: 17, conversation_id: 8, created_at: now }) });
  mock.handlers.get("chat_message")!({ payload: change("chat_messages", "INSERT", { id: 18, conversation_id: 9, created_at: now }) });
  mock.handlers.get("chat_notification")!({ payload: change("chat_inbox_notifications", "INSERT", { id: 44, user_id: 6, conversation_id: 8, message_id: 17, created_at: now }) });
  expect(conversation).toHaveBeenCalledTimes(1);
  expect(conversation).toHaveBeenCalledWith({ event: "chat_message", message_id: 17, conversation_id: 8, created_at: now });
  expect(notification).toHaveBeenCalledWith({ event: "chat_notification", notification_id: 44, conversation_id: 8, message_id: 17, created_at: now });
  stopRoom();
  stopInbox();
  expect(mock.close).toHaveBeenCalledTimes(2);
});

it("accepts only a data-free receipt invalidation for the current conversation", () => {
  expect(decodeChatConversationEvent("chat_receipt_refresh", 8, { conversation_id: 8, id: "broadcast-id" })).toEqual({ event: "chat_receipt_refresh", conversation_id: 8 });
  expect(decodeChatConversationEvent("chat_receipt_refresh", 8, { conversation_id: 9 })).toBeNull();
  expect(decodeChatConversationEvent("chat_receipt_refresh", 8, { conversation_id: 8, user_id: 6 })).toBeNull();
  expect(decodeChatConversationEvent("chat_receipt_refresh", 8, { conversation_id: 8, read_at: now })).toBeNull();
});

it("staff optionally subscribe to the existing restricted queue; other rooms are ignored", () => {
  mock.open.mockClear();
  mock.close.mockClear();
  const received = vi.fn();
  const stop = subscribeToChatConversation(8, received, true);
  expect(mock.open).toHaveBeenNthCalledWith(1, "chat:conversation:8", { config: { private: true } });
  expect(mock.open).toHaveBeenNthCalledWith(2, "chat:support:queue", { config: { private: true } });
  mock.handlers.get("chat_message")!({ payload: { message_id: 17, conversation_id: 9, created_at: now } });
  mock.handlers.get("chat_message")!({ payload: { message_id: 18, conversation_id: 8, created_at: now } });
  mock.handlers.get("chat_receipt_refresh")!({ payload: { conversation_id: 8 } });
  expect(received.mock.calls.map(call => call[0].event)).toEqual(["chat_message", "chat_receipt_refresh"]);
  stop();
  expect(mock.close).toHaveBeenCalledTimes(2);
});
