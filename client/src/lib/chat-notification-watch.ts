import type { ChatInboxNotification } from "./chatReceipts";

type WatchOptions = {
  userId: number;
  load: () => Promise<ChatInboxNotification[]>;
  subscribe: (refresh: () => void) => () => void;
  visible: () => boolean;
  schedule: (refresh: () => void) => () => void;
  watchVisibility: (refresh: () => void) => () => void;
  onSnapshot: (rows: ChatInboxNotification[], initial: boolean) => void;
  onNew: (rows: ChatInboxNotification[]) => void;
};

type Cursor = { at: number; id: number };
const compare = (a: Cursor, b: Cursor) => a.at - b.at || a.id - b.id;

// Native broadcasts are a hint only. The ordinary authorized inbox read is
// authoritative. A disconnected channel must not leave foreground UI stale.
// This watches the existing latest-20 window, not an exhaustive unread count.
export function startChatInboxWatch(options: WatchOptions): () => void {
  let stopped = false;
  let inFlight = false;
  let pending = false;
  let initialized = false;
  let highWater: Cursor | null = null;
  const refresh = async () => {
    if (stopped || !options.visible()) return;
    if (inFlight) { pending = true; return; }
    inFlight = true;
    try {
      const rows = await options.load();
      if (stopped) return;
      const scoped = rows.map(row => ({
        row, at: Date.parse(row.created_at), id: row.id,
      }));
      if (scoped.length > 20 || scoped.some(x => x.row.user_id !== options.userId ||
        !Number.isSafeInteger(x.id) || x.id <= 0 || !Number.isFinite(x.at)) ||
        new Set(scoped.map(x => x.id)).size !== scoped.length) return;
      scoped.sort(compare);
      const initial = !initialized;
      const previousHighWater = highWater;
      const fresh = initial ? [] : scoped.filter(x =>
        x.row.read_at === null && (previousHighWater === null || compare(x, previousHighWater) > 0)).map(x => x.row);
      const latest = scoped.at(-1);
      if (latest && (highWater === null || compare(latest, highWater) > 0))
        highWater = { at: latest.at, id: latest.id };
      initialized = true;
      options.onSnapshot(rows, initial);
      if (!stopped && fresh.length) options.onNew(fresh);
    } catch {
      // A failed read is unknown. Never publish zero, reset the baseline or
      // trust a realtime payload as proof that an inbox row is visible.
    } finally {
      inFlight = false;
      if (pending) {
        pending = false;
        if (!stopped && options.visible()) void refresh();
      }
    }
  };
  const request = () => { void refresh(); };
  const unsubscribe = options.subscribe(request);
  const cancelTimer = options.schedule(request);
  const cancelVisibility = options.watchVisibility(request);
  request();
  return () => {
    if (stopped) return;
    stopped = true;
    pending = false;
    unsubscribe();
    cancelTimer();
    cancelVisibility();
  };
}
