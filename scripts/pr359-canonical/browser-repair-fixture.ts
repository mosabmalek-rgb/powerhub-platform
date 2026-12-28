
import { QueryClient } from "@tanstack/react-query";
import { captureSnapshotQueryBoundary } from "../../client/src/lib/offline-snapshot-query-boundary";
import superjson from "superjson";
import { hydrateOfflineQueryCache, offlineQueryCacheKey, persistOfflineQueryForDeltaSync, pruneOfflineQueryCache } from "../../client/src/lib/offline-query-cache";
import { openOfflineWorkspaceDatabase } from "../../client/src/lib/offline-workspace-db";
import { commitDeltaPage, replaceDeltaSnapshot, getDeltaRepairCheckpoint, listDeltaEntities, pullDeltaPages, withDeltaSyncLock, saveDeltaSyncStatus, getDeltaSyncStatus, type DeltaCursorScope, type DeltaPage } from "../../client/src/lib/offline-delta-sync";

import { getPowerHubDeviceId, getValidOfflineAuthLease, renewOfflineAuthLease, revokeOfflineAuthLease, projectScopedOfflineDatabase } from "../../client/src/lib/offline-auth";

const scope: DeltaCursorScope = { userId: 1, tenantId: 2, siteId: 3, entityType: "maintenance_work_order_parts:42" };
const other = { ...scope, userId: 9 };
const row = { id: 6, tenantId: 2, siteId: 3, workOrderId: 42, itemName: "before" };
const protectedStores = ["operations", "grants", "claims", "conflicts", "syncMetadata", "fieldReadings", "orphanedFieldReadings", "bootstrapState"];
function check(value: unknown, label: string): asserts value {
  if (!value) throw new Error(label);
}
function equal(actual: unknown, expected: unknown, label: string) {
  check(JSON.stringify(actual) === JSON.stringify(expected), label);
}
async function seedProtected() {
  const db = await openOfflineWorkspaceDatabase();
  await new Promise<void>((resolve, reject) => {
    const tx = db.transaction(protectedStores, "readwrite");
    tx.oncomplete = () => { db.close(); resolve(); };
    tx.onabort = tx.onerror = () => { db.close(); reject(tx.error ?? new Error("seed failed")); };
    for (const userId of [1, 9]) {
      for (const [i, status] of ["pending", "retryable", "conflict"].entries()) {
        const id = userId + ":" + status;
        const record = { id, operationId: id, clientOperationId: id, userId, tenantId: 2, siteId: 3,
          entityType: "invoice", numberValue: i + 10, grantId: "grant:" + userId, scopeKey: id,
          outcome: status, payload: { amount: 25, marker: id }, attempts: i };
        for (const name of protectedStores) tx.objectStore(name).put(record);
      }
    }
  });
}
async function readProtected(): Promise<unknown[]> {
  const db = await openOfflineWorkspaceDatabase();
  return new Promise((resolve, reject) => {
    const tx = db.transaction(protectedStores, "readonly");
    const result: unknown[] = [];
    protectedStores.forEach((name, i) => {
      const req = tx.objectStore(name).getAll();
      req.onsuccess = () => { result[i] = [name, req.result]; };
    });
    tx.oncomplete = () => { db.close(); resolve(result); };
    tx.onabort = tx.onerror = () => { db.close(); reject(tx.error ?? new Error("read failed")); };
  });
}
async function assertScope(cursor: string, version: number, name: string) {
  equal(await getDeltaRepairCheckpoint(scope), { cursor, repairVersion: version }, "checkpoint mismatch");
  equal((await listDeltaEntities(scope)).map(x => x.rowData), [{ ...row, itemName: name }], "entity mismatch");
  equal(await getDeltaRepairCheckpoint(other), { cursor: "3", repairVersion: 1 }, "other checkpoint changed");
  equal((await listDeltaEntities(other)).map(x => x.rowData), [row], "other entities changed");
}
async function rejectAction(task: Promise<unknown>, label: string) {
  let rejected = false;
  try { await task; } catch { rejected = true; }
  check(rejected, label);
}
async function report(result: Record<string, unknown>) {
  await fetch("/result", { method: "POST", body: JSON.stringify(result), headers: { "Content-Type": "application/json" } });
}
const topScope: DeltaCursorScope = { ...scope, entityType: "maintenance_work_order_parts:44" };
const topRow = { ...row, id: 8, workOrderId: 44 };
async function runPeer() {
  const topLevel = location.pathname === "/top-peer";
  const parent = topLevel ? window.opener as Window | null : window.parent;
  check(location.hostname === "127.0.0.1" && parent && parent !== window, "isolated peer only");
  if (topLevel) check(window.top === window, "top-level peer must not be an iframe");
  const peerScope = topLevel ? topScope : scope;
  const send = (type: string, data: Record<string, unknown> = {}) =>
    parent.postMessage({ type, ...data }, location.origin);
  await new Promise<void>((resolve, reject) => {
    const receive = (event: MessageEvent) => {
      if (event.origin !== location.origin || event.source !== parent || event.data?.type !== "start") return;
      window.removeEventListener("message", receive);
      const pending = withDeltaSyncLock(peerScope, async () => {
        const checkpoint = await getDeltaRepairCheckpoint(peerScope);
        send("peer-acquired", { checkpoint });
      });
      send("peer-requested");
      pending.then(resolve, reject);
    };
    window.addEventListener("message", receive);
    send("peer-ready");
  });
}

async function repairWithNativePeer(topLevel = false) {
  check(!!navigator.locks, "native Web Locks unavailable");
  const activeScope = topLevel ? topScope : scope;
  const activeRow = topLevel ? topRow : row;
  if (topLevel) await replaceDeltaSnapshot(topScope, [topRow], "3", 1, undefined, 1);
  const frame = document.createElement("iframe");
  frame.src = "/peer";
  let peer: Window | null = null;
  const messages = new Map<string, any>();
  const waiters = new Map<string, (value: any) => void>();
  const receive = (event: MessageEvent) => {
    if (event.origin !== location.origin || event.source !== peer || typeof event.data?.type !== "string") return;
    messages.set(event.data.type, event.data);
    waiters.get(event.data.type)?.(event.data);
  };
  const wait = (type: string): Promise<any> => messages.has(type)
    ? Promise.resolve(messages.get(type))
    : new Promise(resolve => waiters.set(type, resolve));
  window.addEventListener("message", receive);
  try {
    await withDeltaSyncLock(activeScope, async () => {
      if (topLevel) peer = window.open("/top-peer", "_blank");
      else {
        document.body.append(frame);
        peer = frame.contentWindow;
      }
      check(peer, "native peer could not be opened");
      await wait("peer-ready");
      peer.postMessage({ type: "start" }, location.origin);
      await wait("peer-requested");
      // The browser must report a queued lock for this user while the parent owns it.
      const name = "powerhub:delta-sync:user:" + scope.userId;
      // postMessage and the browser's lock service use separate asynchronous queues.
      // Observe the actual held/pending condition with a bounded deadline, not a
      // single scheduling-dependent query and not an unconditional delay.
      const deadline = performance.now() + 5000;
      let state = await navigator.locks.query();
      for (;;) {
        check(!messages.has("peer-acquired"), "peer entered before parent released");
        const held = state.held?.filter(x => x.name === name && x.mode === "exclusive") ?? [];
        const pending = state.pending?.filter(x => x.name === name && x.mode === "exclusive") ?? [];
        if (held.length === 1 && pending.length === 1) break;
        check(performance.now() < deadline, "missing native cross-context lock contention: " + JSON.stringify(state));
        await new Promise<void>(resolve => setTimeout(resolve, 20));
        state = await navigator.locks.query();
      }
      check(!messages.has("peer-acquired"), "peer entered before parent released");
      await withDeltaSyncLock(other, async () => {
        equal(await getDeltaRepairCheckpoint(other), { cursor: "3", repairVersion: 1 }, "independent user lock blocked or changed");
      });
      await replaceDeltaSnapshot(activeScope, [{ ...activeRow, itemName: "repaired" }], "4", 3, undefined, 2);
    });
    const acquired = await wait("peer-acquired");
    equal(acquired.checkpoint, { cursor: "4", repairVersion: 2 }, "peer did not observe committed repair");
  } finally {
    window.removeEventListener("message", receive);
    if (topLevel) peer?.close();
    frame.remove();
  }
}

// Exercise the actual TanStack Query + separate IndexedDB cache store, not
// merely an injected callback rejection. The scope is independent of the peer test.
const cacheScope: DeltaCursorScope = { ...scope, entityType: "maintenance_work_order_parts:43" };
const cacheRow = { ...row, id: 7, workOrderId: 43 };
const cacheKey = [["powerhub", "maintenance", "listParts"], { input: { siteId: 3, workOrderId: 43 }, type: "query" }] as const;
const cacheData = (name: string) => [{ id: 7, part_id: 7, work_order_id: 43, item_name: name }];
async function assertHydratedCache(userId: string, expected: string) {
  const fresh = new QueryClient();
  try {
    await hydrateOfflineQueryCache(fresh, userId);
    const rows = fresh.getQueryData<{ item_name: string }[]>(cacheKey);
    equal(rows?.map(x => x.item_name), [expected], "actual durable query cache mismatch for user " + userId);
  } finally { fresh.clear(); }
}
// A legacy unsanitized record forces the asynchronous hydration rewrite.
async function hydrationRaceAcceptance() {
  const before = await readProtected();
  const serializedQueryKey = offlineQueryCacheKey(cacheKey);
  for (const mode of ["live", "identity"] as const) {
    const userId = mode === "live" ? "101" : "102";
    const client = new QueryClient();
    const db = await new Promise<IDBDatabase>((resolve, reject) => {
      const req = indexedDB.open(projectScopedOfflineDatabase("powerhub-offline-cache"), 2);
      req.onsuccess = () => resolve(req.result);
      req.onerror = () => reject(req.error);
    });
    await new Promise<void>((resolve, reject) => {
      const tx = db.transaction("queries", "readwrite");
      tx.oncomplete = () => { db.close(); resolve(); };
      tx.onabort = tx.onerror = () => { db.close(); reject(tx.error); };
      tx.objectStore("queries").put({
        key: userId + ":" + serializedQueryKey, userId, serializedQueryKey,
        serializedData: superjson.stringify([{ ...cacheData("legacy")[0], notes: "legacy private note" }]),
        updatedAt: 1, expiresAt: null,
      });
    });
    let active = true;
    let injected = false;
    const put = IDBObjectStore.prototype.put;
    IDBObjectStore.prototype.put = function(value: any, key?: IDBValidKey) {
      const request = key === undefined ? put.call(this, value) : put.call(this, value, key);
      if (this.name === "queries" && value?.userId === userId && !injected) {
        request.addEventListener("success", () => {
          injected = true;
          if (mode === "live") client.setQueryData(cacheKey, cacheData("live"));
          else active = false;
        }, { once: true });
      }
      return request;
    };
    try {
      const hydrated = await hydrateOfflineQueryCache(client, userId, Date.now(), () => active);
      check(injected, "legacy rewrite race not exercised: " + mode);
      equal(hydrated, 0, "obsolete hydration counted: " + mode);
      equal(client.getQueryData(cacheKey), mode === "live" ? cacheData("live") : undefined,
        "obsolete hydration exposed or overwrote query: " + mode);
    } finally {
      IDBObjectStore.prototype.put = put;
      client.clear();
    }
  }
  equal(await readProtected(), before, "hydration race touched protected stores");
}
// Queue a refresh after prune has read its candidates, but before its
// subsequent write transaction. The new record must survive, while an
// unchanged expired record still has to be removed.
async function pruneRaceAcceptance() {
  const before = await readProtected();
  const now = Date.now();
  await pruneOfflineQueryCache(now);
  const serializedQueryKey = offlineQueryCacheKey(cacheKey);
  const stale = { key: "103:" + serializedQueryKey, userId: "103", serializedQueryKey,
    serializedData: superjson.stringify(cacheData("expired")), updatedAt: 1, expiresAt: now - 1 };
  const unchanged = { ...stale, key: "104:" + serializedQueryKey, userId: "104" };
  const refreshed = { ...stale, serializedData: superjson.stringify(cacheData("fresh")), updatedAt: now, expiresAt: null };
  const db = await new Promise<IDBDatabase>((resolve, reject) => {
    const req = indexedDB.open(projectScopedOfflineDatabase("powerhub-offline-cache"), 2);
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
  const write = (records: typeof refreshed[] | (typeof refreshed | typeof stale)[]) => new Promise<void>((resolve, reject) => {
    const tx = db.transaction("queries", "readwrite");
    tx.oncomplete = () => resolve();
    tx.onabort = tx.onerror = () => reject(tx.error ?? new Error("prune race write failed"));
    for (const record of records) tx.objectStore("queries").put(record);
  });
  const read = (key: string) => new Promise<unknown>((resolve, reject) => {
    const tx = db.transaction("queries", "readonly");
    const req = tx.objectStore("queries").get(key);
    tx.oncomplete = () => resolve(req.result);
    tx.onabort = tx.onerror = () => reject(tx.error);
  });
  try {
    await write([stale, unchanged]);
    const getAll = IDBObjectStore.prototype.getAll;
    let refresh: Promise<void> | undefined;
    IDBObjectStore.prototype.getAll = function(...args: Parameters<typeof getAll>) {
      const req = getAll.apply(this, args);
      if (this.name === "queries" && !refresh) {
        req.addEventListener("success", () => { refresh = write([refreshed]); }, { once: true });
      }
      return req;
    };
    try { await pruneOfflineQueryCache(now); }
    finally { IDBObjectStore.prototype.getAll = getAll; }
    check(refresh, "prune refresh race not exercised");
    await refresh;
    equal(await read(stale.key), refreshed, "prune deleted a refreshed durable record");
    equal(await read(unchanged.key), undefined, "prune failed to remove unchanged expired record");
    await assertHydratedCache("103", "fresh");
    equal(await readProtected(), before, "prune race touched protected stores");
  } finally { db.close(); }
}
async function actualCacheRepair() {
  const client = new QueryClient();
  const before = await readProtected();
  const save = async (userId: string, name: string) => {
    client.setQueryData(cacheKey, cacheData(name));
    const query = client.getQueryCache().find({ queryKey: cacheKey, exact: true });
    check(query, "missing real TanStack query");
    await persistOfflineQueryForDeltaSync(query, userId);
  };
  try {
    await save("1", "before");
    await save("9", "other user");
    await replaceDeltaSnapshot(cacheScope, [cacheRow], "3", 1, undefined, 1);
    const assertBefore = async () => {
      equal(await getDeltaRepairCheckpoint(cacheScope), { cursor: "3", repairVersion: 1 }, "cache failure advanced checkpoint");
      equal((await listDeltaEntities(cacheScope)).map(x => x.rowData), [cacheRow], "cache failure changed entities");
      equal(await readProtected(), before, "real cache repair changed outbox");
    };
    // Simulate a live success while an older snapshot is in flight, using the
    // same boundary helper as the operational runtime and actual durable cache.
    let racePulls = 0;
    await rejectAction(pullDeltaPages({
      scope: cacheScope, afterCursor: "3", repairSnapshot: true, repairVersion: 2,
      rebuildSnapshot: async () => {
        const boundary = captureSnapshotQueryBoundary(() => client.getQueryCache().findAll());
        await save("1", "live-newer");
        return { cursor: "4", rows: [{ ...cacheRow, itemName: "stale-snapshot" }],
          applyCache: async () => {
            boundary.assertUnchanged();
            await save("1", "stale-snapshot");
          } };
      },
      pull: async () => { racePulls++; throw new Error("racing snapshot reached pull"); },
    }), "racing snapshot unexpectedly committed");
    equal(racePulls, 0, "racing snapshot reached Delta pull");
    equal(client.getQueryData(cacheKey), cacheData("live-newer"), "live query was overwritten");
    await assertBefore();
    await assertHydratedCache("1", "live-newer");
    await assertHydratedCache("9", "other user");
    sessionStorage.setItem("snapshot-query-boundary-verified", "yes");
    await save("1", "before");
    let pulls = 0;
    const input = { scope: cacheScope, afterCursor: "3", repairSnapshot: true, repairVersion: 2,
      rebuildSnapshot: async () => ({ cursor: "4", rows: [{ ...cacheRow, itemName: "repaired" }], applyCache: () => save("1", "repaired") }),
      pull: async (args: { afterCursor: string | null }): Promise<DeltaPage> => {
        pulls++;
        equal(args.afterCursor, "4", "cache retry resumed at wrong cursor");
        await assertHydratedCache("1", "repaired");
        return { status: "ok", entity_type: cacheScope.entityType, current_cursor: "4", retained_from_cursor: "0",
          snapshot_cursor: null, through_cursor: "4", next_cursor: "4", has_more: false, changes: [] };
      } };
    const put = IDBObjectStore.prototype.put;
    let injected = false;
    IDBObjectStore.prototype.put = function(value: any, key?: IDBValidKey) {
      const request = key === undefined ? put.call(this, value) : put.call(this, value, key);
      if (this.name === "queries" && value?.userId === "1" && !injected) {
        const tx = this.transaction;
        request.addEventListener("success", () => { injected = true; tx.abort(); }, { once: true });
      }
      return request;
    };
    try { await rejectAction(pullDeltaPages(input), "real query-cache abort unexpectedly checkpointed"); }
    finally { IDBObjectStore.prototype.put = put; }
    check(injected, "real query-cache request success/transaction abort not injected");
    equal(pulls, 0, "cache failure reached delta pull");
    await assertBefore();
    await assertHydratedCache("1", "before");
    await assertHydratedCache("9", "other user");
    // Distinct failure window: the separate query cache commits successfully,
    // then the entity/cursor transaction aborts. The repair must stay replayable.
    const cursorPut = IDBObjectStore.prototype.put;
    let checkpointAborted = false;
    IDBObjectStore.prototype.put = function(value: any, key?: IDBValidKey) {
      const request = key === undefined ? cursorPut.call(this, value) : cursorPut.call(this, value, key);
      if (this.name === "cursors" && value?.entityType === cacheScope.entityType &&
          value?.userId === cacheScope.userId && value?.repairVersion === 2 && !checkpointAborted) {
        request.addEventListener("success", () => {
          checkpointAborted = true;
          this.transaction.abort();
        }, { once: true });
      }
      return request;
    };
    try { await rejectAction(pullDeltaPages(input), "checkpoint abort unexpectedly succeeded"); }
    finally { IDBObjectStore.prototype.put = cursorPut; }
    check(checkpointAborted, "checkpoint failure after durable cache was not injected");
    equal(pulls, 0, "aborted checkpoint reached delta pull");
    await assertBefore();
    await assertHydratedCache("1", "repaired");
    await assertHydratedCache("9", "other user");
    sessionStorage.setItem("cache-ahead-checkpoint-replay-verified", "yes");
    const result = await pullDeltaPages(input);
    equal(result.cursor, "4", "actual cache retry failed");
    equal(pulls, 1, "actual retry pull count");
    equal(await getDeltaRepairCheckpoint(cacheScope), { cursor: "4", repairVersion: 2 }, "actual cache retry checkpoint");
    equal((await listDeltaEntities(cacheScope)).map(x => x.rowData), [{ ...cacheRow, itemName: "repaired" }], "actual cache retry entity");
    await assertHydratedCache("9", "other user");
    equal(await readProtected(), before, "real cache retry changed outbox");
  } finally { client.clear(); }
}

async function nativeStatusAndCacheFence() {
  const before = await readProtected();
  const statusScope: DeltaCursorScope = { ...scope, entityType: "maintenance_work_order_parts:45" };
  const first = { ...statusScope, cursor: "3", lastAttemptAt: 1, lastSyncedAt: 1, outcome: "success" as const };
  await saveDeltaSyncStatus(first);
  let current = true;
  let injected = false;
  const original = IDBObjectStore.prototype.put;
  IDBObjectStore.prototype.put = function(value: any, key?: IDBValidKey) {
    const request = key === undefined ? original.call(this, value) : original.call(this, value, key);
    if (this.name === "syncState" && value?.entityType === statusScope.entityType) {
      request.addEventListener("success", () => { injected = true; current = false; }, { once: true });
    }
    return request;
  };
  try {
    await rejectAction(saveDeltaSyncStatus({ ...first, cursor: "4", lastAttemptAt: 2 }, () => current),
      "obsolete status write unexpectedly committed");
  } finally { IDBObjectStore.prototype.put = original; }
  check(injected, "status write identity race not injected");
  equal(await getDeltaSyncStatus(statusScope), first, "obsolete status overwrote prior status");
  const client = new QueryClient();
  try {
    client.setQueryData(cacheKey, cacheData("status-fence-before"));
    const query = client.getQueryCache().find({ queryKey: cacheKey, exact: true });
    check(query, "missing query");
    await persistOfflineQueryForDeltaSync(query, "105");
    client.setQueryData(cacheKey, cacheData("status-fence-stale"));
    query.invalidate();
    await rejectAction(persistOfflineQueryForDeltaSync(query, "105"), "invalidated query unexpectedly persisted");
    await assertHydratedCache("105", "status-fence-before");
  } finally { client.clear(); }
  equal(await readProtected(), before, "status or cache fence changed protected stores");
  sessionStorage.setItem("status-cache-fence-verified", "yes");
}

async function nativeFinalWriteFence() {
  const before = await readProtected();
  const target: DeltaCursorScope = { ...scope, entityType: "maintenance_work_order_parts:46" };
  const originalRow = { ...row, workOrderId: 46 };
  await replaceDeltaSnapshot(target, [originalRow], "3", 1, undefined, 1);
  for (const kind of ["page", "snapshot"] as const) {
    let current = true;
    let injected = false;
    const original = IDBObjectStore.prototype.put;
    IDBObjectStore.prototype.put = function(value: any, key?: IDBValidKey) {
      const request = key === undefined ? original.call(this, value) : original.call(this, value, key);
      if (this.name === "cursors" && value?.entityType === target.entityType && value?.cursor === "4") {
        request.addEventListener("success", () => { injected = true; current = false; }, { once: true });
      }
      return request;
    };
    const updated = { ...originalRow, itemName: "obsolete-final-write" };
    const page: DeltaPage = { status: "ok", entity_type: target.entityType, current_cursor: "4",
      retained_from_cursor: "0", snapshot_cursor: null, through_cursor: "4", next_cursor: "4", has_more: false,
      changes: [{ cursor: "4", entity_type: target.entityType, entity_id: String(updated.id), operation: "upsert",
        row_data: updated, changed_at: "2026-11-28T00:00:00Z" }] };
    try {
      await rejectAction(kind === "page"
        ? commitDeltaPage(target, page, "4", 2, () => current)
        : replaceDeltaSnapshot(target, [updated], "4", 2, () => current, 2),
        "obsolete final cursor write committed: " + kind);
    } finally { IDBObjectStore.prototype.put = original; }
    check(injected, "final cursor guard race missing: " + kind);
    equal(await getDeltaRepairCheckpoint(target), { cursor: "3", repairVersion: 1 }, "final write advanced checkpoint");
    equal((await listDeltaEntities(target)).map(x => x.rowData), [originalRow], "final write changed entities");
  }
  const client = new QueryClient();
  try {
    client.setQueryData(cacheKey, cacheData("final-fence-before"));
    const query = client.getQueryCache().find({ queryKey: cacheKey, exact: true });
    check(query, "missing final fence query");
    await persistOfflineQueryForDeltaSync(query, "106");
    client.setQueryData(cacheKey, cacheData("final-fence-obsolete"));
    let injected = false;
    const original = IDBObjectStore.prototype.put;
    IDBObjectStore.prototype.put = function(value: any, key?: IDBValidKey) {
      const request = key === undefined ? original.call(this, value) : original.call(this, value, key);
      if (this.name === "queries" && value?.userId === "106") {
        request.addEventListener("success", () => { injected = true; query.invalidate(); }, { once: true });
      }
      return request;
    };
    try { await rejectAction(persistOfflineQueryForDeltaSync(query, "106"), "obsolete final cache write committed"); }
    finally { IDBObjectStore.prototype.put = original; }
    check(injected, "final cache guard race missing");
    await assertHydratedCache("106", "final-fence-before");
  } finally { client.clear(); }
  equal(await readProtected(), before, "final write fence changed protected stores");
  sessionStorage.setItem("final-write-fence-verified", "yes");
}

// Use the real query-cache store and native cursor transaction together.
async function nativeSnapshotCheckpointQueryFence() {
  const protectedBefore = await readProtected();
  for (const versioned of [false, true]) {
    const workOrderId = versioned ? 48 : 47;
    const target: DeltaCursorScope = { ...scope, entityType: `maintenance_work_order_parts:${workOrderId}` };
    const old = { ...row, workOrderId };
    const updated = { ...old, itemName: "checkpoint-stable" };
    const key = [["powerhub", "maintenance", "listParts"], { input: { siteId: 3, workOrderId }, type: "query" }] as const;
    const userId = versioned ? "108" : "107";
    const data = (name: string) => [{ id: old.id, part_id: old.id, work_order_id: workOrderId, item_name: name }];
    const client = new QueryClient();
    await replaceDeltaSnapshot(target, [old], "3", 1, undefined, 1);
    let pulls = 0;
    const input = {
      scope: target, afterCursor: "3",
      ...(versioned ? { repairSnapshot: true, repairVersion: 2 } : {}),
      rebuildSnapshot: async () => {
        const boundary = captureSnapshotQueryBoundary(() => client.getQueryCache().findAll());
        return { cursor: "4", rows: [updated], isCacheCurrent: boundary.isUnchanged,
          applyCache: async () => {
            const query = client.getQueryCache().find({ queryKey: key, exact: true });
            check(query, "missing checkpoint query");
            boundary.assertUnchanged();
            client.setQueryData(key, data("checkpoint-stable"));
            boundary.acceptLocalWrite(query);
            await persistOfflineQueryForDeltaSync(query, userId, Date.now(), boundary.isUnchanged);
            boundary.assertUnchanged();
          } };
      },
      pull: async (): Promise<DeltaPage> => {
        if (!versioned && pulls++ === 0) return { status: "reset_required", entity_type: target.entityType,
          current_cursor: "4", retained_from_cursor: "4", snapshot_cursor: "4", through_cursor: "4",
          next_cursor: null, has_more: false, changes: [] };
        return { status: "ok", entity_type: target.entityType, current_cursor: "4", retained_from_cursor: "0",
          snapshot_cursor: null, through_cursor: "4", next_cursor: "4", has_more: false, changes: [] };
      },
    };
    try {
      client.setQueryData(key, data("before"));
      let injected = false;
      const put = IDBObjectStore.prototype.put;
      IDBObjectStore.prototype.put = function(value: any, keyArg?: IDBValidKey) {
        const request = keyArg === undefined ? put.call(this, value) : put.call(this, value, keyArg);
        if (this.name === "cursors" && value?.entityType === target.entityType && value?.cursor === "4" && !injected) {
          request.addEventListener("success", () => {
            injected = true;
            client.setQueryData(key, data("competing-live"));
          }, { once: true });
        }
        return request;
      };
      try { await rejectAction(pullDeltaPages(input), "conflicting query checkpoint unexpectedly committed"); }
      finally { IDBObjectStore.prototype.put = put; }
      check(injected, "native checkpoint query race not exercised");
      equal(client.getQueryData(key), data("competing-live"), "competing live query overwritten");
      equal(await getDeltaRepairCheckpoint(target), { cursor: "3", repairVersion: 1 }, "conflict advanced checkpoint");
      equal((await listDeltaEntities(target)).map(x => x.rowData), [old], "conflict changed entities");
      equal(await readProtected(), protectedBefore, "conflict changed protected stores");
      pulls = 0;
      const result = await pullDeltaPages(input);
      equal(result.cursor, "4", "stable native checkpoint retry failed");
      equal(await getDeltaRepairCheckpoint(target), { cursor: "4", repairVersion: versioned ? 2 : 1 }, "retry checkpoint mismatch");
      equal((await listDeltaEntities(target)).map(x => x.rowData), [updated], "retry entity mismatch");
    } finally { client.clear(); }
  }
  equal(await readProtected(), protectedBefore, "checkpoint retries changed protected stores");
  sessionStorage.setItem("checkpoint-query-fence-verified", "yes");
}

const leaseUser = "cba-native-lease-fixture";
const simulatedLeaseWindow = 48 * 60 * 60 * 1000;

async function seedLeaseBeforeReload() {
  check(navigator.onLine, "lease fixture must start online");
  const lease = await renewOfflineAuthLease(leaseUser);
  check(lease, "could not persist a signed lease in native IndexedDB");
  equal(lease.expiresAt - lease.issuedAt, simulatedLeaseWindow, "local lease is not 48 hours");
  const device = await getPowerHubDeviceId();
  check(device, "no native browser device ID");
  sessionStorage.setItem("offline-auth-lease-seed", JSON.stringify({ lease, device }));
}

async function verifyLeaseAfterReload() {
  const seed = sessionStorage.getItem("offline-auth-lease-seed");
  check(seed, "missing pre-reload native auth lease fixture");
  const { lease, device } = JSON.parse(seed) as {
    lease: NonNullable<Awaited<ReturnType<typeof renewOfflineAuthLease>>>;
    device: string;
  };
  equal(await getPowerHubDeviceId(), device, "browser device ID changed on reload");
  const savedNow = Date.now;
  const onlineDescriptor = Object.getOwnPropertyDescriptor(navigator, "onLine");
  let simulatedTime = lease.issuedAt;
  try {
    // Advance only the lease's clock; simulate the browser's connectivity
    // signal without disconnecting the local test runner or claiming UI acceptance.
    Date.now = () => simulatedTime;
    Object.defineProperty(navigator, "onLine", { configurable: true, get: () => false });
    equal(navigator.onLine, false, "offline simulation did not take effect");
    equal(await getValidOfflineAuthLease("cba-other-account"), null, "different account reused the signed lease");
    simulatedTime = lease.expiresAt - 1;
    equal(await getValidOfflineAuthLease(leaseUser), lease, "valid pre-boundary lease did not survive reload");
    equal(await renewOfflineAuthLease(leaseUser), null, "offline renewal unexpectedly allowed");
    equal(await getValidOfflineAuthLease(leaseUser), lease, "offline renewal silently changed the signed lease");
    simulatedTime = lease.expiresAt;
    equal(await getValidOfflineAuthLease(leaseUser), null, "lease accepted at the 48-hour boundary");
    simulatedTime = lease.expiresAt - 1;
    equal(await getValidOfflineAuthLease(leaseUser), null, "expired lease resurrected after moving the test clock back");
  } finally {
    Date.now = savedNow;
    if (onlineDescriptor) Object.defineProperty(navigator, "onLine", onlineDescriptor);
    else Reflect.deleteProperty(navigator, "onLine");
  }
  check(await renewOfflineAuthLease(leaseUser), "online renewal after expiry failed in local fixture");
  await revokeOfflineAuthLease();
  equal(await getValidOfflineAuthLease(leaseUser), null, "revoked local lease still readable");
}

async function verifyProductionWorkerOriginLoss() {
  check("serviceWorker" in navigator, "Chromium service worker unavailable");
  const controlled = new Promise<void>(resolve => {
    navigator.serviceWorker.addEventListener("controllerchange", () => resolve(), { once: true });
  });
  const registration = await navigator.serviceWorker.register("/sw.js?v=9");
  await navigator.serviceWorker.ready;
  if (!navigator.serviceWorker.controller) await controlled;
  check(navigator.serviceWorker.controller?.scriptURL === registration.active?.scriptURL,
    "fixture not controlled by installed production worker");

  const navigate = async (path: string) => {
    const frame = document.createElement("iframe");
    try {
      await new Promise<void>((resolve, reject) => {
        frame.addEventListener("load", () => resolve(), { once: true });
        frame.addEventListener("error", () => reject(new Error("iframe probe did not load: " + path)), { once: true });
        frame.src = path;
        document.body.append(frame);
      });
      return frame.contentDocument?.querySelector("#fixture-shell")?.textContent ?? null;
    } finally { frame.remove(); }
  };

  equal(await navigate("/workspace?fixture=online"), "generic-app-shell", "online shell probe failed");
  equal(await (await fetch("/assets/fixture-shell.js?v=online")).text(), "/* fixture immutable asset */",
    "online immutable asset probe failed");
  equal(await (await fetch("/api/fixture-private")).json(), { private: "probe" }, "online API probe failed");
  equal(await navigate("/invoice/fixture-token"), "public-invoice-probe", "online public invoice probe failed");
  const cachedPaths = (await Promise.all((await caches.keys()).map(async key =>
    (await (await caches.open(key)).keys()).map(request => {
      const url = new URL(request.url);
      return url.pathname + url.search;
    })))).flat();
  check(cachedPaths.includes("/workspace") && cachedPaths.includes("/assets/fixture-shell.js"),
    "expected shell and immutable asset absent");
  check(!cachedPaths.some(path => path.includes("fixture=") || path.startsWith("/api/") || path.startsWith("/invoice/")),
    "API, token-bearing route, or query string persisted by worker");

  check((await fetch("/fixture-origin-down", { method: "POST" })).ok, "could not simulate origin loss");
  equal(await navigate("/workspace?fixture=offline"), "generic-app-shell", "worker failed offline shell navigation");
  check(Number(await (await fetch("/fixture-origin-loss-count")).text()) > 0,
    "offline shell navigation never hit the unavailable origin");
  equal(await (await fetch("/assets/fixture-shell.js?v=offline")).text(), "/* fixture immutable asset */",
    "worker failed offline immutable asset");
  await rejectAction(fetch("/api/fixture-private"), "worker replayed a cached private API response");
  equal(await navigate("/invoice/fixture-token"), null, "worker served shell or cached invoice for a public token offline");
}

async function run() {
  check(location.hostname === "127.0.0.1", "local fixture only");
  if (sessionStorage.getItem("repair-phase") === "reload") {
    await verifyLeaseAfterReload();
    const baseline = sessionStorage.getItem("protected-state");
    check(baseline, "missing persisted expectation");
    await assertScope("4", 2, "repaired");
    equal(await readProtected(), JSON.parse(baseline), "outbox changed after reload");
    let rebuilds = 0;
    const page: DeltaPage = { status: "ok", entity_type: scope.entityType, current_cursor: "5",
      retained_from_cursor: "0", snapshot_cursor: null, through_cursor: "5", next_cursor: "5", has_more: false,
      changes: [{ cursor: "5", entity_type: scope.entityType, entity_id: "6", operation: "upsert",
        row_data: { ...row, itemName: "delta" }, changed_at: "2026-11-27T00:00:00Z" }] };
    await pullDeltaPages({ scope, afterCursor: null, repairSnapshot: true, repairVersion: 2,
      rebuildSnapshot: async () => { rebuilds++; throw new Error("completed repair unexpectedly repeated"); },
      pull: async (args) => { equal(args.afterCursor, "4", "incorrect resumed checkpoint"); return page; } });
    equal(rebuilds, 0, "unexpected snapshot download");
    await assertScope("5", 2, "delta");
    equal(await readProtected(), JSON.parse(baseline), "outbox changed during delta catch-up");
    let retentionPulls = 0;
    await pullDeltaPages({ scope, afterCursor: "5",
      rebuildSnapshot: async (floor) => {
        equal(floor, "7", "incorrect retention snapshot floor");
        return { cursor: "7", rows: [{ ...row, itemName: "retention" }] };
      },
      pull: async (args): Promise<DeltaPage> => {
        retentionPulls++;
        if (retentionPulls === 1) {
          equal(args.afterCursor, "5", "incorrect pre-reset cursor");
          return { status: "reset_required", entity_type: scope.entityType, current_cursor: "7",
            retained_from_cursor: "6", snapshot_cursor: "7", through_cursor: "7", next_cursor: null, has_more: false, changes: [] };
        }
        equal(args.afterCursor, "7", "incorrect post-reset cursor");
        return { status: "ok", entity_type: scope.entityType, current_cursor: "7", retained_from_cursor: "6",
          snapshot_cursor: null, through_cursor: "7", next_cursor: "7", has_more: false, changes: [] };
      },
    });
    equal(retentionPulls, 2, "retention did not catch up");
    await assertScope("7", 2, "retention");
    await rejectAction(replaceDeltaSnapshot(scope, [row], "7", 7, undefined, 1), "old repair accepted after retention reset");
    await pullDeltaPages({ scope, afterCursor: "5", repairSnapshot: true, repairVersion: 2,
      rebuildSnapshot: async () => { throw new Error("retention reset erased completed repair"); },
      pull: async (args) => {
        equal(args.afterCursor, "7", "repair resumed from wrong retention checkpoint");
        return { status: "ok", entity_type: scope.entityType, current_cursor: "7", retained_from_cursor: "6",
          snapshot_cursor: null, through_cursor: "7", next_cursor: "7", has_more: false, changes: [] };
      },
    });
    await assertScope("7", 2, "retention");
    equal(await readProtected(), JSON.parse(baseline), "retention reset modified protected stores");
    check(sessionStorage.getItem("obsolete-run-verified") === "yes", "missing obsolete-run proof");
    check(sessionStorage.getItem("status-cache-fence-verified") === "yes", "missing status/cache fence proof");
    check(sessionStorage.getItem("final-write-fence-verified") === "yes", "missing final write fence proof");
    check(sessionStorage.getItem("checkpoint-query-fence-verified") === "yes", "missing checkpoint query fence proof");
    for (const versioned of [false, true]) {
      const workOrderId = versioned ? 48 : 47;
      const target: DeltaCursorScope = { ...scope, entityType: `maintenance_work_order_parts:${workOrderId}` };
      equal(await getDeltaRepairCheckpoint(target), { cursor: "4", repairVersion: versioned ? 2 : 1 }, "query fence checkpoint lost after reload");
      equal((await listDeltaEntities(target)).map(x => x.rowData), [{ ...row, workOrderId, itemName: "checkpoint-stable" }], "query fence entity lost after reload");
      const fresh = new QueryClient();
      try {
        await hydrateOfflineQueryCache(fresh, versioned ? "108" : "107");
        const key = [["powerhub", "maintenance", "listParts"], { input: { siteId: 3, workOrderId }, type: "query" }];
        equal(fresh.getQueryData<{ item_name: string }[]>(key)?.map(x => x.item_name), ["checkpoint-stable"], "query fence cache lost after reload");
      } finally { fresh.clear(); }
    }
    await assertHydratedCache("106", "final-fence-before");
    equal(await getDeltaRepairCheckpoint({ ...scope, entityType: "maintenance_work_order_parts:46" }), { cursor: "3", repairVersion: 1 }, "final write checkpoint changed after reload");
    await assertHydratedCache("105", "status-fence-before");
    const storedStatus = await getDeltaSyncStatus({ ...scope, entityType: "maintenance_work_order_parts:45" });
    equal(storedStatus?.cursor, "3", "obsolete status survived reload");
    check(sessionStorage.getItem("cache-retry-verified") === "yes", "missing cache retry proof");
    check(sessionStorage.getItem("cache-ahead-checkpoint-replay-verified") === "yes", "missing cache-ahead checkpoint replay proof");
    check(sessionStorage.getItem("snapshot-query-boundary-verified") === "yes", "missing snapshot query boundary proof");
    await assertHydratedCache("1", "repaired");
    await assertHydratedCache("9", "other user");
    equal(await getDeltaRepairCheckpoint(cacheScope), { cursor: "4", repairVersion: 2 }, "real cache checkpoint lost on reload");
    check(sessionStorage.getItem("top-level-peer-verified") === "yes", "missing top-level peer proof");
    equal(await getDeltaRepairCheckpoint(topScope), { cursor: "4", repairVersion: 2 }, "top-level checkpoint lost on reload");
    check(sessionStorage.getItem("prune-race-verified") === "yes", "missing prune race proof");
    await assertHydratedCache("103", "fresh");
    check(sessionStorage.getItem("hydration-races-verified") === "yes", "missing hydration race proof");
    await verifyProductionWorkerOriginLoss();
    await report({ ok: true, markers: ["PR359_NATIVE_IDB_ATOMIC_ABORT_PASS", "PR359_NATIVE_IDB_RELOAD_REPAIR_PASS", "PR359_NATIVE_IDB_OUTBOX_ISOLATION_PASS", "PR359_NATIVE_WEB_LOCK_CROSS_CONTEXT_PASS", "PR359_NATIVE_OBSOLETE_RUN_REJECTED_PASS", "PR359_NATIVE_CACHE_FAILURE_RETRY_PASS", "PR359_NATIVE_REAL_QUERY_CACHE_ABORT_RETRY_RELOAD_PASS", "PR359_NATIVE_HYDRATION_LIVE_AND_IDENTITY_RACE_PASS", "PR359_NATIVE_TOP_LEVEL_WINDOW_LOCK_PASS", "PR359_NATIVE_PRUNE_REFRESH_RACE_PASS", "PR359_NATIVE_CACHE_AHEAD_CHECKPOINT_ABORT_REPLAY_PASS", "PR359_NATIVE_RETENTION_REPAIR_VERSION_PASS", "PR359_NATIVE_SNAPSHOT_LIVE_QUERY_BOUNDARY_PASS", "PR359_NATIVE_STATUS_CACHE_FENCE_PASS", "PR359_NATIVE_FINAL_WRITE_FENCE_PASS", "PR359_NATIVE_SNAPSHOT_CHECKPOINT_QUERY_FENCE_PASS", "PR359_NATIVE_OFFLINE_AUTH_LEASE_48H_RELOAD_PASS", "PR359_NATIVE_WORKER_ORIGIN_LOSS_SHELL_ONLY_PASS"] });
    return;
  }
  await seedLeaseBeforeReload();
  await seedProtected();
  const before = await readProtected();
  check(before.length === protectedStores.length && before.every(x => Array.isArray(x) && x[1].length === 6), "incomplete seed");
  await replaceDeltaSnapshot(scope, [row], "3", 1, undefined, 1);
  await replaceDeltaSnapshot(other, [row], "3", 1, undefined, 1);
  const original = IDBObjectStore.prototype.put;
  let injected = false;
  IDBObjectStore.prototype.put = function(value: any, key?: IDBValidKey) {
    const request = key === undefined ? original.call(this, value) : original.call(this, value, key);
    if (this.name === "cursors" && value?.repairVersion === 2 && !injected) {
      injected = true;
      this.transaction.abort();
    }
    return request;
  };
  try { await rejectAction(replaceDeltaSnapshot(scope, [{ ...row, itemName: "repaired" }], "4", 2, undefined, 2), "native abort unexpectedly committed"); }
  finally { IDBObjectStore.prototype.put = original; }
  check(injected, "native transaction abort not injected");
  await assertScope("3", 1, "before");
  equal(await readProtected(), before, "outbox changed after abort");
  // A late snapshot from an obsolete authenticated run must not reach the
  // cache callback or the native IndexedDB commit. Simulate the identity
  // change at the async response boundary (not a hosted auth test).
  let active = true;
  let cacheApplications = 0;
  await rejectAction(pullDeltaPages({ scope, afterCursor: "3", repairSnapshot: true, repairVersion: 2,
    isCurrent: () => active,
    rebuildSnapshot: async () => {
      active = false;
      return { cursor: "4", rows: [{ ...row, itemName: "obsolete" }],
        applyCache: async () => { cacheApplications++; } };
    },
    pull: async () => { throw new Error("obsolete run unexpectedly reached pull"); },
  }), "obsolete snapshot unexpectedly committed");
  equal(cacheApplications, 0, "obsolete run reached cache");
  await assertScope("3", 1, "before");
  equal(await readProtected(), before, "outbox changed during obsolete run");
  sessionStorage.setItem("obsolete-run-verified", "yes");
  // Fail cache persistence before the native checkpoint, then retry with the same repair version.
  let attempts = 0;
  let pulls = 0;
  const input = { scope, afterCursor: "3", repairSnapshot: true, repairVersion: 2,
    rebuildSnapshot: async () => ({ cursor: "4", rows: [{ ...row, itemName: "repaired" }], applyCache: async () => {
      attempts++;
      if (attempts === 1) throw new Error("injected cache persistence failure");
      // Deliberately do not commit this attempt: the peer test below owns the successful repair.
      throw new Error("injected interruption before checkpoint");
    }}),
    pull: async (): Promise<DeltaPage> => { pulls++; throw new Error("failed cache attempt reached pull"); },
  };
  await rejectAction(pullDeltaPages(input), "first cache failure unexpectedly committed");
  await assertScope("3", 1, "before");
  await rejectAction(pullDeltaPages(input), "second cache failure unexpectedly committed");
  equal(attempts, 2, "repair did not retry after cache failure");
  equal(pulls, 0, "failed cache attempt reached pull");
  await assertScope("3", 1, "before");
  equal(await readProtected(), before, "outbox changed during cache failure");
  sessionStorage.setItem("cache-retry-verified", "yes");
  await actualCacheRepair();
  await nativeStatusAndCacheFence();
  await nativeFinalWriteFence();
  await nativeSnapshotCheckpointQueryFence();
  await hydrationRaceAcceptance();
  sessionStorage.setItem("hydration-races-verified", "yes");
  await pruneRaceAcceptance();
  sessionStorage.setItem("prune-race-verified", "yes");
  await repairWithNativePeer();
  await repairWithNativePeer(true);
  equal(await getDeltaRepairCheckpoint(topScope), { cursor: "4", repairVersion: 2 }, "top-level checkpoint mismatch");
  equal((await listDeltaEntities(topScope)).map(x => x.rowData), [{ ...topRow, itemName: "repaired" }], "top-level entity mismatch");
  sessionStorage.setItem("top-level-peer-verified", "yes");
  await rejectAction(replaceDeltaSnapshot(scope, [row], "4", 4, undefined, 1), "old version unexpectedly committed");
  await assertScope("4", 2, "repaired");
  equal(await readProtected(), before, "outbox changed after repair");
  sessionStorage.setItem("protected-state", JSON.stringify(before));
  sessionStorage.setItem("repair-phase", "reload");
  location.reload();
}
(location.pathname === "/peer" || location.pathname === "/top-peer" ? runPeer() : run()).catch(error => report({ ok: false, error: String(error?.stack ?? error) }));
