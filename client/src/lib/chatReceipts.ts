import { supabase } from "./supabase";
import { startChatInboxWatch } from "./chat-notification-watch";
import { decodeChatConversationEvent, decodeChatNotificationEvent, type ChatConversationEvent, type ChatNotificationEvent } from "./chat-realtime-event";

export type ChatReceipt = {
  id: number;
  tenant_id: number;
  conversation_id: number;
  message_id: number;
  user_id: number;
  delivered_at: string | null;
  read_at: string | null;
  created_at: string;
  updated_at: string;
};

export type ChatInboxNotification = {
  id: number;
  user_id: number;
  tenant_id: number;
  conversation_id: number;
  message_id: number | null;
  notification_type: "chat_message" | "chat_mention" | "support_update";
  title: string;
  body: string | null;
  read_at: string | null;
  created_at: string;
};

export async function markChatMessageDelivered(messageId: number): Promise<ChatReceipt> {
  const { data, error } = await supabase.rpc("chat_mark_delivered", { p_message_id: messageId });
  if (error || !data) throw error ?? new Error("Unable to mark chat message as delivered.");
  return data as ChatReceipt;
}

export async function markChatMessageRead(messageId: number): Promise<ChatReceipt> {
  const { data, error } = await supabase.rpc("chat_mark_read", { p_message_id: messageId });
  if (error || !data) throw error ?? new Error("Unable to mark chat message as read.");
  return data as ChatReceipt;
}

export async function markChatNotificationRead(notificationId: number): Promise<ChatInboxNotification> {
  const { data, error } = await supabase.rpc("chat_mark_notification_read", {
    p_notification_id: notificationId,
  });
  if (error || !data) throw error ?? new Error("Unable to mark notification as read.");
  return data as ChatInboxNotification;
}

export async function listChatNotifications(limit = 50): Promise<ChatInboxNotification[]> {
  const { data, error } = await supabase
    .from("chat_inbox_notifications")
    .select("*")
    .order("created_at", { ascending: false })
    .limit(Math.min(Math.max(limit, 1), 100));
  if (error) throw error;
  return (data ?? []) as ChatInboxNotification[];
}

export async function getChatNotification(notificationId: number): Promise<ChatInboxNotification | null> {
  const { data, error } = await supabase
    .from("chat_inbox_notifications")
    .select("*")
    .eq("id", notificationId)
    .maybeSingle();
  if (error) throw error;
  return data ? (data as ChatInboxNotification) : null;
}

export async function listChatMessageReceipts(messageId: number): Promise<ChatReceipt[]> {
  const { data, error } = await supabase.rpc("chat_receipts_for_message", {
    p_message_id: messageId,
  });
  if (error) throw error;
  return (data ?? []) as ChatReceipt[];
}

export function subscribeToChatConversation(
  conversationId: number,
  onEvent: (payload: ChatConversationEvent) => void,
  includeSupportQueue = false,
) {
  // The staff-only topic is needed for internal-note invalidations. Never
  // subscribe to it from ordinary user chat; the database policy also gates it.
  const topics = [`chat:conversation:${conversationId}`, ...(includeSupportQueue ? ["chat:support:queue"] : [])];
  const channels = topics.map(topic => {
    const channel = supabase.channel(topic, { config: { private: true } });
    for (const event of ["chat_message", "chat_receipt", "chat_receipt_refresh"] as const) {
      channel.on("broadcast", { event }, ({ payload }) => {
        const decoded = decodeChatConversationEvent(event, conversationId, payload);
        if (decoded) onEvent(decoded);
      });
    }
    void channel.subscribe();
    return channel;
  });
  return () => { for (const channel of channels) void supabase.removeChannel(channel); };
}

export function subscribeToChatNotifications(
  userId: number,
  onNotification: (payload: ChatNotificationEvent) => void,
) {
  const channel = supabase.channel(`chat:user:${userId}`, {
    config: { private: true },
  });

  channel.on("broadcast", { event: "chat_notification" }, ({ payload }) => {
    const event = decodeChatNotificationEvent(userId, payload);
    if (event) onNotification(event);
  });

  void channel.subscribe();
  return () => void supabase.removeChannel(channel);
}

/** Refreshes the ordinary RLS-protected inbox even if native Realtime cannot join. */
export function watchChatNotificationInbox(
  userId: number,
  onSnapshot: (rows: ChatInboxNotification[], initial: boolean) => void,
  onNew: (rows: ChatInboxNotification[]) => void,
) {
  return startChatInboxWatch({
    userId,
    load: async () => {
      const { data, error } = await supabase
        .from("chat_inbox_notifications").select("*").eq("user_id", userId)
        .order("created_at", { ascending: false }).order("id", { ascending: false }).limit(20);
      if (error) throw error;
      return (data ?? []) as ChatInboxNotification[];
    },
    subscribe: refresh => subscribeToChatNotifications(userId, refresh),
    visible: () => document.visibilityState === "visible",
    schedule: refresh => {
      const timer = window.setInterval(refresh, 60_000);
      return () => window.clearInterval(timer);
    },
    watchVisibility: refresh => {
      document.addEventListener("visibilitychange", refresh);
      return () => document.removeEventListener("visibilitychange", refresh);
    },
    onSnapshot,
    onNew,
  });
}
