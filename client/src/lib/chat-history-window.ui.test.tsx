// @vitest-environment jsdom
import { act, cleanup, fireEvent, render, screen, waitFor } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { ReactNode } from "react";
import SupportChatPage from "../pages/SupportChatPage";

const mocks = vi.hoisted(() => ({
  from: vi.fn(), rpc: vi.fn(), delivered: vi.fn(), read: vi.fn(),
  subscribe: vi.fn(() => () => {}), watchInbox: vi.fn(() => () => {}),
}));
vi.mock("@/components/DashboardLayout", () => ({ default: ({ children }: { children: ReactNode }) => <div>{children}</div> }));
vi.mock("@/_core/hooks/useAuth", () => ({ useAuth: () => ({ isAuthenticated: true, loading: false, user: { id: 7 } }) }));
vi.mock("@/lib/trpc", () => ({ trpc: { support: { archiveConversationForSelf: { useMutation: () => ({ isPending: false }) } } } }));
vi.mock("@/lib/supabase", () => ({ supabase: { from: mocks.from, rpc: mocks.rpc } }));
vi.mock("@/lib/chatReceipts", () => ({
  listChatMessageReceipts: vi.fn(), markChatMessageDelivered: mocks.delivered, markChatMessageRead: mocks.read,
  subscribeToChatConversation: mocks.subscribe, watchChatNotificationInbox: mocks.watchInbox,
}));

type Row = { id: number; conversation_id: number; sender_user_id: number; sender_type: "human"; message_type: "text"; body: string; created_at: string; client_message_id: null };
const row = (id: number, conversation_id: number): Row => ({
  id, conversation_id, sender_user_id: 9, sender_type: "human", message_type: "text",
  body: `synthetic message ${id}`, created_at: new Date(Date.UTC(2026, 10, 1) + id * 1000).toISOString(), client_message_id: null,
});
const conversation = (id: number, subject: string) => ({
  id, tenant_id: 2, conversation_type: "support", status: "SUPPORT_ACTIVE", subject,
  priority: "normal", last_message_at: "2026-12-01T00:00:00Z", created_at: "2026-11-01T00:00:00Z",
});
let rows: Row[], interval: (() => void) | undefined;
let delayNextFirstConversation: ((release: () => void) => void) | null;
const apiCap = 1000;

function mockRead(table: string) {
  let conversationId: number | undefined, requested = apiCap, descending = false, before: { at: string; id: number } | null = null;
  const query = {
    select: vi.fn(() => query), eq: vi.fn((column: string, value: number) => {
      if (column === "conversation_id") conversationId = value;
      return query;
    }), is: vi.fn(() => query), in: vi.fn(() => query),
    order: vi.fn((column: string, options: { ascending: boolean }) => {
      if (column === "created_at") descending = !options.ascending;
      return query;
    }),
    limit: vi.fn((count: number) => { requested = count; return query; }),
    or: vi.fn((filter: string) => {
      const match = /^created_at\.lt\.([^,]+),and\(created_at\.eq\.([^,]+),id\.lt\.(\d+)\)$/.exec(filter);
      if (!match || match[1] !== match[2]) throw new Error("Unexpected older cursor");
      before = { at: match[1], id: Number(match[3]) };
      return query;
    }),
    then(resolve: (result: unknown) => void) {
      let data: unknown[];
      if (table === "chat_participants") data = [{ conversation_id: 1 }, { conversation_id: 2 }];
      else if (table === "chat_conversations") data = [conversation(1, "First thread"), conversation(2, "Second thread")];
      else if (table === "chat_messages") {
        data = rows.filter(row => row.conversation_id === conversationId && (!before || row.created_at < before.at || (row.created_at === before.at && row.id < before.id)))
          .sort((a,b) => descending ? b.id - a.id : a.id - b.id).slice(0, Math.min(apiCap, requested));
      } else if (table === "chat_message_receipts") data = [];
      else throw new Error(`Unexpected table ${table}`);
      const release = () => resolve({ data, error: null });
      if (table === "chat_messages" && conversationId === 1 && delayNextFirstConversation) {
        const hold = delayNextFirstConversation;
        delayNextFirstConversation = null;
        hold(release);
      } else release();
    },
  };
  return query;
}

beforeEach(() => {
  vi.clearAllMocks();
  rows = [...Array.from({ length: 1500 }, (_, index) => row(index + 1, 1)), row(3001, 2)];
  delayNextFirstConversation = null;
  interval = undefined;
  mocks.from.mockImplementation(mockRead);
  mocks.rpc.mockResolvedValue({ data: true, error: null });
  mocks.delivered.mockResolvedValue({});
  mocks.read.mockResolvedValue({});
  const realSetInterval = window.setInterval.bind(window);
  vi.spyOn(window, "setInterval").mockImplementation((handler, ms, ...args) => {
    if (ms === 60000 && typeof handler === "function") interval = handler as () => void;
    return realSetInterval(handler, ms, ...args) as unknown as ReturnType<typeof window.setInterval>;
  });
  Object.defineProperty(HTMLElement.prototype, "scrollTo", { configurable: true, value: vi.fn() });
  vi.spyOn(document, "visibilityState", "get").mockReturnValue("visible");
});
afterEach(() => { cleanup(); vi.restoreAllMocks(); });

describe("mounted support conversation foreground history without socket delivery", () => {
  it("opens newest messages beyond the API cap, loads older history without duplicate rows, and polls newer messages", async () => {
    render(<SupportChatPage />);
    await screen.findByText("synthetic message 1500");
    expect(screen.queryByText("synthetic message 1")).toBeNull();
    expect(screen.getAllByText("synthetic message 1500")).toHaveLength(1);
    fireEvent.click(screen.getByRole("button", { name: "تحميل الرسائل السابقة" }));
    await screen.findByText("synthetic message 1301");
    expect(screen.getAllByText("synthetic message 1401")).toHaveLength(1);
    rows.push(row(1501,1));
    expect(interval).toBeDefined();
    await act(async () => { interval?.(); });
    await screen.findByText("synthetic message 1501");
    expect(screen.getAllByText("synthetic message 1500")).toHaveLength(1);
    expect(screen.getByText("synthetic message 1301")).toBeTruthy();
  });

  it("discards a prior conversation response after selection changes and performs no stale receipt updates", async () => {
    render(<SupportChatPage />);
    await screen.findByText("synthetic message 1500");
    await waitFor(() => expect(mocks.read).toHaveBeenCalledWith(1500));
    let release: (() => void) | undefined;
    delayNextFirstConversation = done => { release = done; };
    rows.push(row(1501,1));
    await act(async () => { interval?.(); });
    await waitFor(() => expect(release).toBeDefined());
    fireEvent.click(screen.getByRole("button", { name: /Second thread/ }));
    await screen.findByText("synthetic message 3001");
    await waitFor(() => expect(mocks.read).toHaveBeenCalledWith(3001));
    await act(async () => { release?.(); });
    expect(screen.queryByText("synthetic message 1501")).toBeNull();
    expect(screen.getByText("synthetic message 3001")).toBeTruthy();
    expect(mocks.read).not.toHaveBeenCalledWith(1501);
    expect(mocks.delivered).not.toHaveBeenCalledWith(1501);
  });
});
