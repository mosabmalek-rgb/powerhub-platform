import assert from "node:assert/strict";
import test from "node:test";
import {readFileSync} from "node:fs";
import {stripTypeScriptTypes} from "node:module";
import {offlineWorkspaceDatabaseName} from "../client/src/lib/offline-auth.ts";

test("only an explicitly clean build uses project-separated workspace and operation stores", () => {
  for (const base of ["powerhub-offline-workspace", "powerhub-operation-idempotency"]) {
    assert.equal(offlineWorkspaceDatabaseName(base, false), base);
    const clean = offlineWorkspaceDatabaseName(base, true, "https://clean.invalid");
    assert.equal(clean, base + ":project:https%3A%2F%2Fclean.invalid");
    assert.equal(offlineWorkspaceDatabaseName(base, true, "https://clean.invalid/"), clean);
    assert.notEqual(offlineWorkspaceDatabaseName(base, true, "https://another.invalid"), clean);
    for (const bad of ["", "https://clean.invalid/other", "https://other@clean.invalid"])
      assert.throws(() => offlineWorkspaceDatabaseName(base, true, bad));
  }
});

test("the clean workspace never opens, copies, or removes legacy stores", async () => {
  const read = name => readFileSync(new URL("../client/src/lib/" + name, import.meta.url), "utf8");
  const asModule = source => "data:text/javascript;base64," + Buffer.from(stripTypeScriptTypes(source)).toString("base64");
  const authUrl = asModule(read("offline-auth.ts").replaceAll("import.meta.env", "globalThis.__cbaWorkspaceTestEnv"));
  const workspace = await import(asModule(read("offline-workspace-db.ts").replace('"./offline-auth"', JSON.stringify(authUrl))));
  const calls = [];
  const priorDb = Object.getOwnPropertyDescriptor(globalThis, "indexedDB");
  try {
    globalThis.__cbaWorkspaceTestEnv = {VITE_SUPABASE_URL:"https://clean.invalid", VITE_POWERHUB_CLEAN_OFFLINE_WORKSPACE:"1"};
    Object.defineProperty(globalThis, "indexedDB", {configurable: true, value: {
      databases() { throw Error("clean workspace tried to enumerate legacy databases"); },
      deleteDatabase() { throw Error("clean workspace tried to delete a database"); },
      open(name, version) {
        calls.push([name,version]);
        const req = {result:{}};
        queueMicrotask(() => req.onsuccess());
        return req;
      },
    }});
    assert.equal(await workspace.openLegacyOfflineDatabaseIfPresent("powerhub-field-queue", ["readings"]), null);
    assert.equal(await workspace.openLegacyOfflineDatabaseIfPresent("powerhub-offline-delta-sync", ["entities"]), null);
    assert.equal(await workspace.openLegacyOfflineDatabaseIfPresent("powerhub-offline-sync", ["metadata"]), null);
    assert.deepEqual(calls, []);
    await workspace.openOfflineWorkspaceDatabase();
    assert.deepEqual(calls, [["powerhub-offline-workspace:project:https%3A%2F%2Fclean.invalid", 5]]);
  } finally {
    if (priorDb) Object.defineProperty(globalThis, "indexedDB", priorDb);
    else delete globalThis.indexedDB;
    delete globalThis.__cbaWorkspaceTestEnv;
  }
});
