import { useLayoutEffect, useRef, useState } from "react";
import { supabase } from "./supabase";
import { compareChatMessageOrder } from "./chat-message-order";

export const CHAT_HISTORY_PAGE_SIZE = 100;
export type ChatHistoryRow = { id: number; conversation_id: number; created_at: string };
type Cursor = Pick<ChatHistoryRow, "id" | "created_at">;
type Scope = { key: string; conversationId: number; userId: number; latestBusy: boolean; olderBusy: boolean; sendVersion: number };
type Snapshot<T> = { scope: Scope | null; rows: T[]; loaded: boolean; mayHaveOlder: boolean; loadingOlder: boolean };
const empty = <T,>(scope: Scope | null): Snapshot<T> => ({ scope, rows: [], loaded: false, mayHaveOlder: false, loadingOlder: false });

function validCursor(row: Cursor) {
  return Number.isSafeInteger(row.id) && row.id > 0 &&
    /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|[+-]\d{2}:?\d{2})$/i.test(row.created_at) &&
    Number.isFinite(Date.parse(row.created_at));
}

export async function readChatHistoryPage<T extends ChatHistoryRow>(conversationId: number, columns: string, before?: Cursor): Promise<T[]> {
  if (!Number.isSafeInteger(conversationId) || conversationId <= 0 || (before && !validCursor(before))) throw new Error("Invalid chat history cursor");
  let query = supabase.from("chat_messages").select(columns).eq("conversation_id", conversationId)
    .order("created_at", { ascending: false }).order("id", { ascending: false }).limit(CHAT_HISTORY_PAGE_SIZE);
  if (before) {
    // Keyset over the exact PostgreSQL timestamp, retaining microseconds; the
    // timestamp and numeric ID were validated above, not interpolated user input.
    query = query.or(`created_at.lt.${before.created_at},and(created_at.eq.${before.created_at},id.lt.${before.id})`);
  }
  const { data, error } = await query;
  if (error) throw error;
  if (!Array.isArray(data)) throw new Error("Unconfirmed chat history page");
  const rows = data as unknown as T[];
  if (rows.length > CHAT_HISTORY_PAGE_SIZE || rows.some(row => !validCursor(row) || row.conversation_id !== conversationId ||
    (before && compareChatMessageOrder(row, before) >= 0)) || new Set(rows.map(row => row.id)).size !== rows.length) throw new Error("Invalid chat history page");
  return rows.slice().sort(compareChatMessageOrder);
}

function union<T extends ChatHistoryRow>(first: T[], second: T[]) {
  return [...new Map([...first, ...second].map(row => [row.id, row])).values()].sort(compareChatMessageOrder);
}

// A newly fetched window with no overlapping IDs may be separated by a gap.
// Rebase to the authoritative latest page instead of silently displaying a
// discontinuity; the older cursor will retrieve any intervening rows.
export function rebaseChatHistory<T extends ChatHistoryRow>(previous: T[], latest: T[]): { rows: T[]; rebased: boolean } {
  if (!latest.length) return { rows: [], rebased: true };
  const ids = new Set(latest.map(row => row.id));
  if (!previous.some(row => ids.has(row.id))) return { rows: latest, rebased: true };
  const oldest = latest[0];
  // Retain older fetched pages only. The current authorized latest page
  // replaces its covered range rather than retaining stale rows in that range.
  return { rows: union(previous.filter(row => compareChatMessageOrder(row, oldest) < 0), latest), rebased: false };
}

export function useChatHistory<T extends ChatHistoryRow>(userId: number | null | undefined, conversationId: number | null, columns: string) {
  const key = userId && conversationId ? `${userId}:${conversationId}` : null;
  const active = useRef<Scope | null>(null);
  const current = useRef<Snapshot<T>>(empty(null));
  const [snapshot, setSnapshot] = useState<Snapshot<T>>(current.current);
  const publish = (next: Snapshot<T>) => { current.current = next; setSnapshot(next); };
  useLayoutEffect(() => {
    const scope: Scope | null = key && userId && conversationId ? { key, userId, conversationId, latestBusy: false, olderBusy: false, sendVersion: 0 } : null;
    active.current = scope;
    publish(empty(scope));
    return () => { if (active.current === scope) active.current = null; };
  }, [key]);

  const capture = (id?: number) => {
    const scope = active.current;
    return scope && scope.key === key && (id === undefined || scope.conversationId === id) ? scope : null;
  };
  const isCurrent = (scope: Scope | null) => Boolean(scope && active.current === scope);

  async function loadLatest(id: number) {
    const scope = capture(id);
    if (!scope || scope.latestBusy || scope.olderBusy) return null;
    scope.latestBusy = true;
    const sendVersion = scope.sendVersion;
    try {
      const latest = await readChatHistoryPage<T>(id, columns);
      if (!isCurrent(scope) || scope.sendVersion !== sendVersion) return null;
      const before = current.current;
      const { rows, rebased } = rebaseChatHistory(before.rows, latest);
      publish({ scope, rows, loaded: true, mayHaveOlder: Boolean(latest.length) && (rebased || before.mayHaveOlder), loadingOlder: false });
      return { scope, latest, previous: before.rows, initial: !before.loaded, rebased };
    } catch (error) {
      if (!isCurrent(scope)) return null;
      throw error;
    } finally { scope.latestBusy = false; }
  }

  async function loadOlder() {
    const scope = capture();
    const before = current.current;
    if (!scope || !before.rows.length || !before.mayHaveOlder || scope.olderBusy || scope.latestBusy) return false;
    scope.olderBusy = true;
    publish({ ...before, loadingOlder: true });
    try {
      const rows = await readChatHistoryPage<T>(scope.conversationId, columns, before.rows[0]);
      if (!isCurrent(scope)) return false;
      const now = current.current;
      publish({ ...now, rows: union(rows, now.rows), mayHaveOlder: rows.length > 0, loadingOlder: false });
      return rows.length > 0;
    } catch (error) {
      if (!isCurrent(scope)) return false;
      publish({ ...current.current, loadingOlder: false });
      throw error;
    } finally { scope.olderBusy = false; }
  }

  // Only ordinary successful, exact-scope send receipts can append to the
  // visible window. Realtime remains a refresh hint through the authorized read.
  const acceptSent = (scope: Scope, row: T) => {
    if (!isCurrent(scope) || row.conversation_id !== scope.conversationId || !validCursor(row)) return false;
    scope.sendVersion += 1;
    publish({ ...current.current, rows: union(current.current.rows, [row]) });
    return true;
  };

  const visible = snapshot.scope?.key === key ? snapshot : empty<T>(null);
  return { ...visible, capture, isCurrent, loadLatest, loadOlder, acceptSent };
}
