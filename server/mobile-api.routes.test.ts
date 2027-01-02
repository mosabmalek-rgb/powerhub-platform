import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import type { Express, Request, Response } from "express";
import { SignJWT } from "jose";
import { consumeHttpRateLimit } from "./http-rate-limit";

const state = vi.hoisted(() => {
  const store: any = {
    queries: [] as Array<{ table: string; filters: unknown[][]; selected: string | null; operation: string; payload?: unknown }>,
    rpc: vi.fn(),
    upload: vi.fn(),
    remove: vi.fn(),
    resolve: vi.fn(),
    distributionEnabled: false,
    profileSiteIds: [12] as number[],
    activeSiteIds: [12] as number[],
  };

  store.from = vi.fn((table: string) => {
    const query = { table, filters: [] as unknown[][], selected: null as string | null, operation: "select" as string, payload: undefined as unknown };
    store.queries.push(query);
    const chain: Record<string, any> = {};
    chain.select = (columns = "*") => { query.selected = String(columns); return chain; };
    chain.update = (payload: unknown) => { query.operation = "update"; query.payload = payload; return chain; };
    chain.insert = (payload: unknown) => { query.operation = "insert"; query.payload = payload; return chain; };
    chain.single = () => Promise.resolve(store.resolve(table, query, "single"));
    for (const method of ["eq", "neq", "in", "gte", "lte", "gt", "is", "or", "order", "limit"]) {
      chain[method] = (...args: unknown[]) => { query.filters.push([method, ...args]); return chain; };
    }
    chain.range = (...args: unknown[]) => {
      query.filters.push(["range", ...args]);
      return Promise.resolve(store.resolve(table, query, "range"));
    };
    chain.maybeSingle = () => Promise.resolve(store.resolve(table, query, "maybeSingle"));
    chain.then = (onFulfilled: (value: unknown) => unknown, onRejected: (error: unknown) => unknown) =>
      Promise.resolve(store.resolve(table, query, "await")).then(onFulfilled, onRejected);
    return chain;
  });

  return store;
});

vi.mock("./supabase-admin", () => ({
  supabaseAdmin: () => ({ from: state.from, rpc: state.rpc }),
}));

vi.mock("./storage", () => ({
  storagePutPrivate: state.upload,
  storageRemove: state.remove,
}));

vi.mock("./http-rate-limit", () => ({
  consumeHttpRateLimit: vi.fn().mockResolvedValue(true),
  getClientIp: vi.fn().mockReturnValue("127.0.0.1"),
}));

import { registerMobileApi } from "./mobile-api";

type RouteHandler = (req: Request, res: Response, next?: (error?: unknown) => void) => Promise<unknown> | unknown;

const JWT_SECRET = "mobile-api-route-test-secret-at-least-32-characters";
const originalJwtSecret = process.env.JWT_SECRET;

async function accessToken() {
  return new SignJWT({ tenantId: 20, sessionId: 101, tokenUse: "mobile_access" })
    .setProtectedHeader({ alg: "HS256" })
    .setSubject("7")
    .setIssuedAt()
    .setExpirationTime("5m")
    .sign(new TextEncoder().encode(JWT_SECRET));
}

function responseRecorder() {
  const response: any = { statusCode: 200, body: undefined, headers: {} as Record<string, string> };
  response.status = (statusCode: number) => { response.statusCode = statusCode; return response; };
  response.json = (body: unknown) => { response.body = body; return response; };
  response.send = (body?: unknown) => { response.body = body; return response; };
  response.setHeader = (name: string, value: string) => { response.headers[name] = value; return response; };
  return response;
}

describe("Mobile API v1 readings-only product scope", () => {
  it("registers exactly the supported field-app routes without a payment writer", () => {
    const registered: string[] = [];
    const app = {
      get: (path: string, ..._handlers: RouteHandler[]) => { registered.push("GET " + path); },
      post: (path: string, ..._handlers: RouteHandler[]) => { registered.push("POST " + path); },
    };
    registerMobileApi(app as unknown as Express);
    expect(registered.sort()).toEqual([
      "POST /api/mobile/v1/auth/login",
      "POST /api/mobile/v1/auth/change-password",
      "POST /api/mobile/v1/auth/refresh",
      "POST /api/mobile/v1/auth/logout",
      "GET /api/mobile/v1/auth/me",
      "GET /api/mobile/v1/reading-cycle",
      "GET /api/mobile/v1/reading-cycle-sync-stats",
      "GET /api/mobile/v1/subscribers/delta",
      "GET /api/mobile/v1/subscribers",
      "POST /api/mobile/v1/readings",
      "POST /api/mobile/v1/sync-events",
    ].sort());
  });
});

describe("Mobile API subscribers route", () => {
  let subscribersHandler: RouteHandler;
  let deltaHandler: RouteHandler;
  let readingHandler: RouteHandler;
  let syncEventHandler: RouteHandler;

  beforeEach(() => {
    vi.setSystemTime(new Date("2026-11-16T12:00:00.000Z"));
    process.env.JWT_SECRET = JWT_SECRET;
    state.queries.length = 0;
    state.distributionEnabled = false;
    state.profileSiteIds = [12];
    state.activeSiteIds = [12];
    vi.mocked(consumeHttpRateLimit).mockReset().mockResolvedValue(true);
    state.from.mockClear();
    state.upload.mockReset().mockResolvedValue({ key: "fixture-reading-photo" });
    state.remove.mockReset().mockResolvedValue(undefined);
    state.rpc.mockReset().mockResolvedValue({
      data: [{
        cycle_key: "cycle-2026-11",
        cycle_start_at: "2026-11-01T00:00:00.000Z",
        cycle_end_at: "2026-12-01T00:00:00.000Z",
        cycle_label: "دورة نوفمبر",
      }],
      error: null,
    });

    state.resolve.mockReset().mockImplementation(async (table: string, query: any, terminal: string) => {
      if (table === "users") return { data: { id: 7, name: "فني اختبار", account_status: "active", must_change_password: false }, error: null };
      if (table === "tenant_members") return { data: { id: 1, expires_at: null }, error: null };
      if (table === "tenants") return { data: { id: 20, status: "active" }, error: null };
      if (table === "staff_profiles") {
        return { data: state.profileSiteIds.map((site_id: number) => ({ site_id, role: "technician", permissions: ["recordReadings", "accessFieldApp"], suspension_started_at: null, suspension_ends_at: null })), error: null };
      }
      if (table === "sites") return { data: state.activeSiteIds.map((id: number) => ({ id })), error: null };
      if (table === "tenant_subscriptions") return { data: { status: "active", ends_at: "2099-12-31T00:00:00.000Z" }, error: null };
      if (table === "mobile_api_sessions") return { data: { id: 101 }, error: null };
      if (table === "field_reading_distribution_settings") return { data: state.distributionEnabled ? { is_enabled: true } : null, error: null };
      if (table === "subscribers" && terminal === "range") {
        let data = [
          { id: 201, subscriber_no: "SUB-201", full_name: "مشترك أول", phone: "0590000001", address: "عنوان أول", site_id: 12, assigned_reader_user_id: 7 },
          { id: 202, subscriber_no: "SUB-202", full_name: "مشترك ثان", phone: "0590000002", address: "عنوان ثان", site_id: 12, assigned_reader_user_id: 8 },
        ];
        const readerFilter = query.filters.find((filter: unknown[]) => filter[0] === "eq" && filter[1] === "assigned_reader_user_id");
        if (readerFilter) data = data.filter((row) => row.assigned_reader_user_id === Number(readerFilter[2]));
        return { data, error: null };
      }
      if (table === "meter_readings") {
        const cycleQuery = query.filters.some((filter: unknown[]) => filter[0] === "in" && filter[1] === "subscriber_id");
        if (cycleQuery) {
          return {
            data: [{
              id: 601,
              subscriber_id: 201,
              reading_value: "1250.500",
              reading_at: "2026-11-02T08:30:00.000Z",
              status: "pending_review",
            }],
            error: null,
          };
        }
        if (query.selected === "reading_value") {
          const subscriberFilter = query.filters.find((filter: unknown[]) => filter[0] === "eq" && filter[1] === "subscriber_id");
          return { data: { reading_value: Number(subscriberFilter?.[2]) === 201 ? "1200.500" : "900.00" }, error: null };
        }
        if (query.selected === "reading_at") {
          const subscriberFilter = query.filters.find((filter: unknown[]) => filter[0] === "eq" && filter[1] === "subscriber_id");
          return { data: { reading_at: Number(subscriberFilter?.[2]) === 201 ? "2026-10-20T07:00:00.000Z" : null }, error: null };
        }
      }
      return { data: null, error: null };
    });

    const routes = new Map<string, RouteHandler>();
    const routeMiddlewares = new Map<string, RouteHandler[]>();
    const app = {
      get: (path: string, ...handlers: RouteHandler[]) => {
        routes.set(path, handlers[handlers.length - 1]);
        routeMiddlewares.set(path, handlers.slice(0, -1));
      },
      post: (path: string, ...handlers: RouteHandler[]) => {
        routes.set(path, handlers[handlers.length - 1]);
        routeMiddlewares.set(path, handlers.slice(0, -1));
      },
    };
    registerMobileApi(app as unknown as Express);
    const handler = routes.get("/api/mobile/v1/subscribers");
    if (!handler) throw new Error("Mobile subscribers route was not registered");
    subscribersHandler = async (req, res) => {
      for (const middleware of routeMiddlewares.get("/api/mobile/v1/subscribers") ?? []) {
        let nextCalled = false;
        await middleware(req, res, () => { nextCalled = true; });
        if (!nextCalled) return;
      }
      await handler(req, res);
    };
    const delta = routes.get("/api/mobile/v1/subscribers/delta");
    if (!delta) throw new Error("Mobile Delta route was not registered");
    deltaHandler = async (req, res) => {
      for (const middleware of routeMiddlewares.get("/api/mobile/v1/subscribers/delta") ?? []) {
        let nextCalled = false;
        await middleware(req, res, () => { nextCalled = true; });
        if (!nextCalled) return;
      }
      await delta(req, res);
    };
    const syncEvent = routes.get("/api/mobile/v1/sync-events");
    if (!syncEvent) throw new Error("Mobile sync event route was not registered");
    syncEventHandler = syncEvent;
    const reading = routes.get("/api/mobile/v1/readings");
    if (!reading) throw new Error("Mobile readings route was not registered");
    readingHandler = async (req, res) => {
      for (const middleware of routeMiddlewares.get("/api/mobile/v1/readings") ?? []) {
        let nextCalled = false;
        await middleware(req, res, () => { nextCalled = true; });
        if (!nextCalled) return;
      }
      await reading(req, res);
    };
  });

  afterEach(() => {
    vi.useRealTimers();
    if (originalJwtSecret === undefined) delete process.env.JWT_SECRET;
    else process.env.JWT_SECRET = originalJwtSecret;
  });

  it.each(["exact","changed-count","changed-owner","changed-branch","invalid-id","concurrent"] as const)("confirms only the original sync event: %s", async mode => {
    const event = {eventKey:"7f2d7c9e-3921-4cc5-9dc2-53a79f998b8e",branchId:12,eventType:"sync_cycle",status:"partial",syncedCount:8,retryableCount:1,needsReviewCount:0,occurredAt:"2026-11-16T10:00:00.000Z"};
    const row = {id:501,tenant_id:20,site_id:12,user_id:7,event_type:"sync_cycle",status:"partial",synced_count:8,retryable_count:1,needs_review_count:0,error_code:null,error_message:null,occurred_at:event.occurredAt};
    const previous=state.resolve.getMockImplementation();
    let reads=0;
    state.resolve.mockImplementation(async(table:string,query:any,terminal:string)=>{
      if(table!=="mobile_sync_events") return previous ? previous(table,query,terminal) : {data:null,error:null};
      if(query.operation==="insert") return {data:null,error:{code:"23505",message:"fixture concurrent insert"}};
      reads++;
      if(mode==="concurrent"&&reads===1) return {data:null,error:null};
      return {data:{...row,...(mode==="changed-count"?{synced_count:9}:mode==="changed-owner"?{user_id:8}:mode==="changed-branch"?{site_id:13}:mode==="invalid-id"?{id:true}:{})},error:null};
    });
    const req={ip:"127.0.0.1",socket:{remoteAddress:"127.0.0.1"},headers:{authorization:`Bearer ${await accessToken()}`},body:event} as unknown as Request;
    const res=responseRecorder();
    await syncEventHandler(req,res as unknown as Response);
    if(mode==="exact"||mode==="concurrent"){
      expect(res.statusCode).toBe(200);
      expect(res.body).toEqual({id:501,replayed:true});
    }else expect(res.statusCode).toBe(mode==="invalid-id"?503:409);
    expect(state.queries.filter(q=>q.table==="mobile_sync_events"&&q.operation==="insert")).toHaveLength(mode==="concurrent"?1:0);
    expect(state.queries.some(q=>q.table==="audit_logs")).toBe(false);
  });

  async function callDelta(query: Record<string, string>, token?: string) {
    const req = {
      ip: "127.0.0.1",
      socket: { remoteAddress: "127.0.0.1" },
      headers: token ? { authorization: `Bearer ${token}` } : {},
      query,
    } as unknown as Request;
    const res = responseRecorder();
    await deltaHandler(req, res as unknown as Response);
    return res;
  }

  it("returns an explicit conflict for a reading older than a newer approved reading",async()=>{
    state.rpc.mockResolvedValue({data:null,error:{code:"P0001",message:"MOBILE_READING_OUT_OF_ORDER"}});
    const req={ip:"127.0.0.1",socket:{remoteAddress:"127.0.0.1"},headers:{authorization:`Bearer ${await accessToken()}`},
      body:{clientOperationId:"550e8400-e29b-41d4-a716-446655440000",branchId:12,subscriberId:201,
      readingValue:"1250.50",readingAt:"2026-11-02T08:30:00.000Z",captureMethod:"manual"}} as unknown as Request;
    const res=responseRecorder();
    await readingHandler(req,res as unknown as Response);
    expect(res.statusCode).toBe(409);
    expect(res.body).toMatchObject({error:{code:"MOBILE_READING_OUT_OF_ORDER"}});
    expect(state.rpc).toHaveBeenCalledWith("powerhub_mobile_create_field_reading",expect.objectContaining({p_subscriber_id:201,p_reading_at:"2026-11-02T08:30:00.000Z"}));
    expect(state.upload).not.toHaveBeenCalled();expect(state.remove).not.toHaveBeenCalled();
  });

  it.each([false,true])("uses the atomic RPC to verify existing reading intent without redundant upload: %s", async (changed) => {
    const previous = state.resolve.getMockImplementation();
    state.resolve.mockImplementation(async (table: string, query: any, terminal: string) => {
      if (table === "meter_readings" && query.selected === "id,status,consumption_kwh,subscriber_id,entered_by_user_id") {
        return { data: { id: 601, status: "pending_review", consumption_kwh: "5", subscriber_id: 201, entered_by_user_id: 7 }, error: null };
      }
      return previous ? previous(table, query, terminal) : { data: null, error: null };
    });
    state.rpc.mockResolvedValue(changed
      ? { data: null, error: { code: "23505", message: "MOBILE_READING_IDEMPOTENCY_KEY_REUSED" } }
      : { data: [{ reading_id: 601, status: "pending_review", consumption_kwh: "5", replayed: true }], error: null });
    const req = {
      ip: "127.0.0.1", socket: { remoteAddress: "127.0.0.1" },
      headers: { authorization: `Bearer ${await accessToken()}` },
      body: { clientOperationId: "550e8400-e29b-41d4-a716-446655440000", branchId: 12,
        subscriberId: 201, readingValue: changed ? "999.00" : "1250.50", readingAt: "2026-11-02T08:30:00.000Z",
        captureMethod: "photo", imageData: "/9j/", imageMime: "image/jpeg", notes: changed ? "changed retry" : "" },
    } as unknown as Request;
    const res = responseRecorder();
    await readingHandler(req, res as unknown as Response);
    expect(res.statusCode).toBe(changed ? 409 : 200);
    if (changed) expect(res.body).toMatchObject({ error: { code: "IDEMPOTENCY_KEY_REUSED" } });
    else expect(res.body).toMatchObject({ id: 601, replayed: true });
    expect(state.rpc).toHaveBeenCalledWith("powerhub_mobile_create_field_reading", expect.objectContaining({
      p_reading_value: changed ? "999" : "1250.5", p_image_key: null, p_image_hash: expect.stringMatching(/^[a-f0-9]{64}$/),
    }));
    expect(state.upload).not.toHaveBeenCalled();
    expect(state.remove).not.toHaveBeenCalled();
  });

  it.each([["PGRST000", false], ["08006", false], ["40003", false], ["22023", true], [undefined, false]] as const)(
    "preserves reading evidence when the database outcome is unconfirmed: %s", async (code, removeExpected) => {
      state.rpc.mockResolvedValue({ data: null, error: code === undefined ? null : { code, message: "fixture failure" } });
      const req = {
        ip: "127.0.0.1", socket: { remoteAddress: "127.0.0.1" },
        headers: { authorization: `Bearer ${await accessToken()}` },
        body: { clientOperationId: "550e8400-e29b-41d4-a716-446655440000", branchId: 12,
          subscriberId: 201, readingValue: "1250.50", readingAt: "2026-11-02T08:30:00.000Z",
          captureMethod: "photo", imageData: "/9j/", imageMime: "image/jpeg" },
      } as unknown as Request;
      const res = responseRecorder();
      await readingHandler(req, res as unknown as Response);
      expect(state.upload).toHaveBeenCalledTimes(1);
      expect(state.remove).toHaveBeenCalledTimes(removeExpected ? 1 : 0);
      if (removeExpected) expect(state.remove).toHaveBeenCalledWith("fixture-reading-photo");
      expect(res.statusCode).toBeGreaterThanOrEqual(400);
    });

  it.each(["rejected", "empty", "ambiguous", "incomplete", "unknown-status", "boolean-id", "noncanonical-id"] as const)("keeps evidence and returns a retryable result for an unconfirmed write: %s", async (mode) => {
    const row = { reading_id: 601, status: "pending_review", consumption_kwh: "5", replayed: false };
    if (mode === "rejected") state.rpc.mockRejectedValue(new Error("fixture response lost"));
    else state.rpc.mockResolvedValue({ data: mode === "empty" ? [] : mode === "ambiguous" ? [row, row] : mode === "unknown-status" ? [{ ...row, status: "unknown" }] : mode === "boolean-id" ? [{ ...row, reading_id: true }] : mode === "noncanonical-id" ? [{ ...row, reading_id: "0601" }] : [{ reading_id: 601 }], error: null });
    const req = {
      ip: "127.0.0.1", socket: { remoteAddress: "127.0.0.1" },
      headers: { authorization: `Bearer ${await accessToken()}` },
      body: { clientOperationId: "550e8400-e29b-41d4-a716-446655440000", branchId: 12,
        subscriberId: 201, readingValue: "1250.50", readingAt: "2026-11-02T08:30:00.000Z",
        captureMethod: "photo", imageData: "/9j/", imageMime: "image/jpeg" },
    } as unknown as Request;
    const res = responseRecorder();
    await readingHandler(req, res as unknown as Response);
    expect(res.statusCode).toBe(503);
    expect(res.body).toMatchObject({ error: { code: "READING_OUTCOME_UNCONFIRMED", retryable: true } });
    expect(state.upload).toHaveBeenCalledTimes(1);
    expect(state.remove).not.toHaveBeenCalled();
  });

  it.each([false, true])("retains committed photo or removes only the redundant replay upload: %s", async (replayed) => {
    state.rpc.mockResolvedValue({ data: [{ reading_id: 601, status: "pending_review", consumption_kwh: 5, replayed }], error: null });
    const req = {
      ip: "127.0.0.1", socket: { remoteAddress: "127.0.0.1" },
      headers: { authorization: `Bearer ${await accessToken()}` },
      body: { clientOperationId: "550e8400-e29b-41d4-a716-446655440000", branchId: 12,
        subscriberId: 201, readingValue: "1250.50", readingAt: "2026-11-02T08:30:00.000Z",
        captureMethod: "photo", imageData: "/9j/", imageMime: "image/jpeg" },
    } as unknown as Request;
    const res = responseRecorder();
    await readingHandler(req, res as unknown as Response);
    expect(res.statusCode).toBe(replayed ? 200 : 201);
    expect(res.body).toMatchObject({ id: 601, status: "pending_review", consumptionKwh: "5", replayed });
    expect(state.upload).toHaveBeenCalledTimes(1);
    expect(state.rpc).toHaveBeenCalledWith("powerhub_mobile_create_field_reading", expect.objectContaining({ p_image_key: "fixture-reading-photo" }));
    expect(state.remove).toHaveBeenCalledTimes(replayed ? 1 : 0);
    if (replayed) expect(state.remove).toHaveBeenCalledWith("fixture-reading-photo");
  });

  function setupDeltaFixture() {
    state.rpc.mockImplementation(async (name: string, args: Record<string, unknown>) => {
      if (name === "powerhub_cycle_for_reading") return { data: [{
        cycle_key: "cycle-2026-11",
        cycle_start_at: "2026-11-01T00:00:00.000Z",
        cycle_end_at: "2026-12-01T00:00:00.000Z",
        cycle_label: "دورة نوفمبر",
      }], error: null };
      if (name === "powerhub_mobile_delta_fence")
        return { data: [{ highwater: 4, retained_floor: 0, max_subscriber_id: 202 }], error: null };
      if (name === "powerhub_mobile_subscriber_projection") {
        const ids = args.p_subscriber_ids as number[];
        return { data: ids.map((id) => ({
          id,subscriber_no: `SUB-${id}`,full_name: `Subscriber ${id}`,
          phone:"0590",address:"Gaza",branch_id:12,last_reading:"100",
          last_reading_at:"2026-11-01T10:00:00.000Z",
          has_reading_in_current_cycle:false,
          cycle_reading_id:null,cycle_reading_value:null,
          cycle_reading_at:null,cycle_reading_status:null,
        })),error:null };
      }
      return {data:null,error:{message:"Unexpected RPC: "+name}};
    });
    const previous=state.resolve.getMockImplementation();
    state.resolve.mockImplementation(async (table: string, query: any, terminal: string) => {
      if (table === "sites" && query.selected === "id,status,updated_at") {
        return {data:{id:12,status:"active",updated_at:"2026-11-16T00:00:00.000Z"},error:null};
      }
      if (table === "subscribers" && query.selected === "id") {
        const ids = [201,202].filter((id) =>
          query.filters.some((f:unknown[]) => f[0]==="gt" && f[1]==="id")
            ? id>Number(query.filters.find((f:unknown[])=>f[0]==="gt"&&f[1]==="id")[2]):true
        );
        const limit=Number(query.filters.find((f:unknown[])=>f[0]==="limit")?.[1]??100);
        return {data:ids.slice(0,limit).map(id=>({id})),error:null};
      }
      if (table==="mobile_subscriber_change_log") {
        return {data:[{sequence_id:3,subscriber_id:201,change_type:"touch"}],error:null};
      }
      return previous ? previous(table,query,terminal) : {data:null,error:null};
    });
  }

  async function callRoute(query: Record<string, string>, token?: string) {
    const req = {
      ip: "127.0.0.1",
      socket: { remoteAddress: "127.0.0.1" },
      headers: token ? { authorization: `Bearer ${token}` } : {},
      query,
    } as unknown as Request;
    const res = responseRecorder();
    await subscribersHandler(req, res as unknown as Response);
    return res;
  }

  it("requires an authorized session and branch before the Delta journal can be read", async () => {
    const unauthenticated=await callDelta({branchId:"12",bootstrap:"true"});
    expect(unauthenticated.statusCode).toBe(401);
    const foreignBranch=await callDelta({branchId:"13",bootstrap:"true"},await accessToken());
    expect(foreignBranch.statusCode).toBe(403);
    expect(state.queries.some((q) => q.table==="mobile_subscriber_change_log")).toBe(false);
  });

  it("denies a technician immediately after a platform policy revokes field-app permission", async () => {
    setupDeltaFixture();
    const previous=state.resolve.getMockImplementation();
    state.resolve.mockImplementation(async (table: string, query: any, terminal: string) => {
      if (table==="platform_role_policies") {
        return { data:[{role:"technician",capability:"accessFieldApp",is_allowed:false}],error:null };
      }
      return previous ? previous(table,query,terminal) : {data:null,error:null};
    });
    const result=await callDelta({branchId:"12",bootstrap:"true"},await accessToken());
    expect(result.statusCode).toBe(401);
    expect(result.body.error.code).toBe("UNAUTHORIZED");
    expect(state.queries.some((x)=>x.table==="mobile_subscriber_change_log")).toBe(false);
  });

  it("rejects client-supplied tenant overrides on the new endpoint", async () => {
    setupDeltaFixture();
    const result=await callDelta({branchId:"12",bootstrap:"true",tenantId:"99"},await accessToken());
    expect(result.statusCode).toBe(400);
    expect(result.body.error.code).toBe("INVALID_DELTA_QUERY");
    expect(state.queries.some((x)=>x.table==="mobile_subscriber_change_log")).toBe(false);
  });

  it("boots with stable pages, then returns signed Delta without refetching the full subscriber list", async () => {
    setupDeltaFixture();
    const token=await accessToken();
    const page1=await callDelta({branchId:"12",bootstrap:"true",limit:"1"},token);
    expect(page1.statusCode).toBe(200);
    expect(page1.body).toMatchObject({
      tenantId:20,userId:7,branchId:12,mode:"bootstrap",hasMore:true,requiresBootstrap:false,
    });
    expect(page1.body.upserts.map((x:any)=>x.id)).toEqual([201]);
    const page2=await callDelta({branchId:"12",cursor:page1.body.nextCursor,limit:"1"},token);
    expect(page2.statusCode).toBe(200);
    expect(page2.body.upserts.map((x:any)=>x.id)).toEqual([202]);
    expect(page2.body.hasMore).toBe(false);
    const delta=await callDelta({branchId:"12",cursor:page2.body.nextCursor,limit:"10"},token);
    expect(delta.statusCode).toBe(200);
    expect(delta.body.mode).toBe("delta");
    expect(delta.body.scopeVersion).toBe(page2.body.scopeVersion);
    expect(delta.body.upserts.map((x:any)=>x.id)).toEqual([201]);
    expect(delta.body.hasMore).toBe(false);
    expect(state.rpc).toHaveBeenCalledWith("powerhub_mobile_subscriber_projection",
      expect.objectContaining({p_tenant_id:20,p_branch_id:12,p_user_id:7}));
  });

  it("rejects a reused cursor after a distribution scope change and a tampered token", async () => {
    setupDeltaFixture();
    const token=await accessToken();
    const bootstrap=await callDelta({branchId:"12",bootstrap:"true",limit:"1"},token);
    expect(bootstrap.statusCode).toBe(200);
    const tampered=await callDelta({branchId:"12",cursor:bootstrap.body.nextCursor+"x"},token);
    expect(tampered.statusCode).toBe(400);
    expect(tampered.body.requiresBootstrap).toBe(true);
    state.distributionEnabled=true;
    const changed=await callDelta({branchId:"12",cursor:bootstrap.body.nextCursor},token);
    expect(changed.statusCode).toBe(409);
    expect(changed.body.error.code).toBe("CURSOR_SCOPE_CHANGED");
  });

  it("rejects an absent or invalid mobile session before querying subscriber data", async () => {
    const res = await callRoute({ branchId: "12" });
    expect(res.statusCode).toBe(401);
    expect(res.body.error.code).toBe("UNAUTHORIZED");
    expect(state.queries.some((query) => query.table === "subscribers")).toBe(false);
  });

  it("touches only the active, unexpired session bound to the signed user and tenant", async () => {
    const res = await callRoute({ branchId: "12" }, await accessToken());
    expect(res.statusCode).toBe(200);
    const touch = state.queries.find((q: {table: string; operation: string; filters: unknown[][]; selected: string | null}) => q.table === "mobile_api_sessions");
    expect(touch?.operation).toBe("update");
    expect(touch?.filters).toEqual(expect.arrayContaining([
      ["eq", "id", 101], ["eq", "user_id", 7], ["eq", "tenant_id", 20],
      ["is", "revoked_at", null], ["gt", "expires_at", expect.any(String)],
    ]));
    expect(touch?.selected).toBe("id");
  });

  it.each([null, { id: 102 }])("rejects a missing or mismatched session touch result (%j)", async (row) => {
    const resolve = state.resolve.getMockImplementation();
    state.resolve.mockImplementation((table: string, query: any, terminal: string) =>
      table === "mobile_api_sessions" ? Promise.resolve({ data: row, error: null }) : resolve(table, query, terminal));
    const res = await callRoute({ branchId: "12" }, await accessToken());
    expect(res.statusCode).toBe(401);
    expect(state.queries.some((q: {table: string}) => q.table === "subscribers")).toBe(false);
  });

  it("denies a branch outside the authenticated technician scope before reading subscribers", async () => {
    const res = await callRoute({ branchId: "13" }, await accessToken());
    expect(res.statusCode).toBe(403);
    expect(res.body.error.code).toBe("BRANCH_ACCESS_DENIED");
    expect(state.queries.some((query) => query.table === "subscribers")).toBe(false);
    const membershipQuery = state.queries.find((query) => query.table === "tenant_members");
    expect(membershipQuery?.filters).toContainEqual(["or", expect.stringMatching(/^expires_at\.is\.null,expires_at\.gt\..+$/)]);
  });

  it("denies a profile assignment to an inactive site before reading subscribers", async () => {
    state.profileSiteIds = [12, 13];
    state.activeSiteIds = [12];

    const res = await callRoute({ branchId: "13", cursor: "0", limit: "2" }, await accessToken());

    expect(res.statusCode).toBe(403);
    expect(res.body.error.code).toBe("BRANCH_ACCESS_DENIED");
    expect(state.queries.some((query) => query.table === "subscribers")).toBe(false);
    const activeSitesQuery = state.queries.find((query) => query.table === "sites");
    expect(activeSitesQuery?.filters).toContainEqual(["eq", "tenant_id", 20]);
    expect(activeSitesQuery?.filters).toContainEqual(["eq", "status", "active"]);
  });

  it("returns server-derived cycle state and precision-safe readings only for the requested tenant and branch", async () => {
    const res = await callRoute({ branchId: "12", cursor: "0", limit: "2" }, await accessToken());

    expect(res.statusCode).toBe(200);
    expect(res.body.currentCycle).toMatchObject({
      key: "cycle-2026-11",
      startAt: "2026-11-01T00:00:00.000Z",
      endAt: "2026-12-01T00:00:00.000Z",
      label: "دورة نوفمبر",
    });
    expect(res.body.items).toHaveLength(2);
    expect(res.body.items[0]).toMatchObject({
      id: 201,
      hasReadingInCurrentCycle: true,
      currentCycleReading: {
        readingId: 601,
        readingValue: "1250.500",
        readingAt: "2026-11-02T08:30:00.000Z",
        status: "pending_review",
      },
    });
    expect(typeof res.body.items[0].currentCycleReading.readingValue).toBe("string");
    expect(res.body.items[1]).toMatchObject({ id: 202, hasReadingInCurrentCycle: false, currentCycleReading: null });
    expect(res.body.nextCursor).toBe("2");

    const subscriberQuery = state.queries.find((query) => query.table === "subscribers");
    expect(subscriberQuery?.filters).toContainEqual(["eq", "tenant_id", 20]);
    expect(subscriberQuery?.filters).toContainEqual(["eq", "site_id", 12]);

    const cycleQuery = state.queries.find((query) => query.table === "meter_readings" && query.filters.some((filter) => filter[0] === "in"));
    expect(cycleQuery?.filters).toContainEqual(["eq", "tenant_id", 20]);
    expect(cycleQuery?.filters).toContainEqual(["in", "subscriber_id", [201, 202]]);
    expect(cycleQuery?.filters).toContainEqual(["eq", "is_opening_baseline", false]);
    expect(cycleQuery?.filters).toContainEqual(["neq", "status", "rejected"]);
    expect(cycleQuery?.filters).toContainEqual(["gte", "reading_at", res.body.currentCycle.startAt]);
    expect(cycleQuery?.filters).toContainEqual(["lte", "reading_at", res.body.currentCycle.endAt]);
    expect(state.rpc).toHaveBeenCalledWith("powerhub_cycle_for_reading", {
      p_tenant_id: 20,
      p_site_id: 12,
      p_reading_at: expect.any(String),
    });
  });

  it("filters the subscriber list by the authenticated reader only when optional distribution is enabled", async () => {
    state.distributionEnabled = true;
    const res = await callRoute({ branchId: "12", cursor: "0", limit: "2" }, await accessToken());
    expect(res.statusCode).toBe(200);
    expect(res.body.items).toHaveLength(1);
    expect(res.body.items[0].id).toBe(201);
    const subscriberQuery = state.queries.find((query) => query.table === "subscribers");
    expect(subscriberQuery?.filters).toContainEqual(["eq", "assigned_reader_user_id", 7]);
  });

  it("keeps the full subscriber list when distribution is disabled", async () => {
    const res = await callRoute({ branchId: "12", cursor: "0", limit: "2" }, await accessToken());
    expect(res.statusCode).toBe(200);
    expect(res.body.items).toHaveLength(2);
    const subscriberQuery = state.queries.find((query) => query.table === "subscribers");
    expect(subscriberQuery?.filters.some((filter) => filter[0] === "eq" && filter[1] === "assigned_reader_user_id")).toBe(false);
  });

  it("rate-limits subscriber requests by IP before authentication or database reads", async () => {
    vi.mocked(consumeHttpRateLimit).mockResolvedValueOnce(false);
    const res = await callRoute({ branchId: "12", cursor: "0", limit: "2" }, await accessToken());
    expect(res.statusCode).toBe(429);
    expect(res.headers["Retry-After"]).toBe("60");
    expect(res.body.error.code).toBe("RATE_LIMITED");
    expect(consumeHttpRateLimit).toHaveBeenCalledWith(expect.objectContaining({
      scope: "mobile-subscribers-ip",
      windowSeconds: 60,
      maxAttempts: 120,
    }));
    expect(state.queries.some((query) => query.table === "users")).toBe(false);
    expect(state.queries.some((query) => query.table === "subscribers")).toBe(false);
  });

  it("rate-limits subscribers by authenticated session after the IP middleware allows the request", async () => {
    vi.mocked(consumeHttpRateLimit).mockResolvedValueOnce(true).mockResolvedValueOnce(false);
    const res = await callRoute({ branchId: "12", cursor: "0", limit: "2" }, await accessToken());
    expect(res.statusCode).toBe(429);
    expect(res.headers["Retry-After"]).toBe("60");
    expect(consumeHttpRateLimit).toHaveBeenNthCalledWith(2, expect.objectContaining({
      scope: "mobile-subscribers-session",
      keyMaterial: "20:7:101",
      windowSeconds: 60,
      maxAttempts: 30,
    }));
    expect(state.queries.some((query) => query.table === "subscribers")).toBe(false);
  });

  it("rejects an invalid query before accessing the subscribers table", async () => {
    const res = await callRoute({ branchId: "not-a-number" }, await accessToken());
    expect(res.statusCode).toBe(400);
    expect(res.body.error.code).toBe("INVALID_QUERY");
    expect(state.queries.some((query) => query.table === "subscribers")).toBe(false);
  });

  it("fails closed when the canonical cycle resolver is unavailable", async () => {
    state.rpc.mockResolvedValueOnce({ data: null, error: { message: "cycle lookup unavailable" } });
    const res = await callRoute({ branchId: "12" }, await accessToken());
    expect(res.statusCode).toBe(503);
    expect(res.body.error.code).toBe("DATABASE_UNAVAILABLE");
    expect(state.queries.some((query) => query.table === "meter_readings")).toBe(false);
  });
  it("rejects ambiguous and out-of-period canonical cycles before returning subscribers", async () => {
    const row = {cycle_key:"cycle-2026-11",cycle_start_at:"2026-11-01T00:00:00Z",cycle_end_at:"2026-11-30T23:59:59.999999Z",cycle_label:"November"};
    for (const data of [[row,row], [{...row,cycle_start_at:"2026-11-01T00:00:00"}], [{...row,cycle_end_at:"2026-11-15T23:59:59.999999Z"}]]) {
      state.rpc.mockResolvedValue({data,error:null});
      state.queries.length=0;
      const result=await callRoute({branchId:"12"},await accessToken());
      expect(result.statusCode).toBe(503);
      expect(result.body.currentCycle).toBeUndefined();
      expect(state.queries.some(q=>q.table==="meter_readings")).toBe(false);
    }
  });

  it("does not publish a Delta cursor when the final cycle lookup is invalid", async () => {
    setupDeltaFixture();
    const previous=state.rpc.getMockImplementation();
    let count=0;
    state.rpc.mockImplementation(async (name:string,args:Record<string,unknown>)=>{
      if(name==="powerhub_cycle_for_reading" && ++count===2) return {data:[{cycle_key:"cycle-2026-11",cycle_start_at:"2026-11-01T00:00:00Z",cycle_end_at:"2026-11-15T00:00:00Z"}],error:null};
      return previous!(name,args);
    });
    const result=await callDelta({branchId:"12",bootstrap:"true"},await accessToken());
    expect(count).toBe(2);
    expect(result.statusCode).toBe(503);
    expect(result.body.nextCursor).toBeUndefined();
    expect(result.body.upserts).toBeUndefined();
  });

});

describe("Mobile Auth target pairing", () => {
  it("returns a configuration fault before sending passwords to a different project", async () => {
    let login: RouteHandler | undefined;
    const app = {
      get: (_path: string, ..._handlers: RouteHandler[]) => {},
      post: (path: string, ...handlers: RouteHandler[]) => { if (path === "/api/mobile/v1/auth/login") login = handlers.at(-1); },
    };
    registerMobileApi(app as unknown as Express);
    const fetch = vi.fn(() => { throw new Error("unexpected outgoing Auth request"); });
    vi.stubGlobal("fetch", fetch);
    vi.stubEnv("SUPABASE_URL", "https://server-example.supabase.co");
    vi.stubEnv("VITE_SUPABASE_URL", "https://browser-example.supabase.co");
    vi.stubEnv("VITE_SUPABASE_PUBLISHABLE_KEY", "sb_publishable_test");
    vi.mocked(consumeHttpRateLimit).mockResolvedValue(true);
    try {
      expect(login).toBeTypeOf("function");
      const res = responseRecorder();
      await login!({
        body: { email: "example@example.test", password: "synthetic-password", deviceLabel: "fixture" }, headers: {},
      } as Request, res as Response);
      expect(res.statusCode).toBe(503);
      expect(res.body?.error?.code).toBe("AUTH_NOT_CONFIGURED");
      expect(fetch).not.toHaveBeenCalled();
    } finally {
      vi.unstubAllEnvs();
      vi.unstubAllGlobals();
    }
  });
});
