import {afterEach,beforeEach,describe,expect,it,vi} from "vitest";
const state=vi.hoisted(()=>({admin:vi.fn(),rpc:vi.fn()}));
vi.mock("./supabase-admin",()=>({supabaseAdmin:state.admin}));
vi.mock("./storage",()=>({STORAGE_BUCKET:"powerhub-private"}));
import {processSubscriberRetention} from "./subscriber-retention";
import {cleanupExpiredStorageImages} from "./storage-image-retention";
beforeEach(()=>{state.admin.mockReset().mockReturnValue({rpc:state.rpc});state.rpc.mockReset().mockResolvedValue({data:[],error:null});});
afterEach(()=>vi.unstubAllEnvs());
describe("direct retention entry during launch preparation",()=>{
 it.each([["SUPABASE_URL","https://wfsaitbkrxjufhihjyim.supabase.co"],["VITE_SUPABASE_URL","https://wfsaitbkrxjufhihjyim.supabase.co"],["POWERHUB_APPROVED_SUPABASE_ORIGIN","https://wfsaitbkrxjufhihjyim.supabase.co"],["POWERHUB_CLEAN_LAUNCH_PHASE",""]])("blocks direct retention and storage scans before any client (%s)",async(key,value)=>{
  vi.stubEnv(key,value);
  await expect(processSubscriberRetention()).rejects.toThrow("CB_A_RETENTION_PREPARATION_CLOSED");
  await expect(cleanupExpiredStorageImages(new Date(),{dryRun:true})).rejects.toThrow("CB_A_STORAGE_RETENTION_PREPARATION_CLOSED");
  expect(state.admin).not.toHaveBeenCalled();expect(state.rpc).not.toHaveBeenCalled();
 });
 it("preserves the existing unrelated legacy entry contract",async()=>{
  vi.stubEnv("SUPABASE_URL","http://127.0.0.1:54321");vi.stubEnv("VITE_SUPABASE_URL",undefined);vi.stubEnv("POWERHUB_APPROVED_SUPABASE_ORIGIN",undefined);vi.stubEnv("POWERHUB_CLEAN_LAUNCH_PHASE",undefined);
  await expect(processSubscriberRetention()).resolves.toEqual({claimed:0,purged:0,failed:0,failures:[]});
  expect(state.rpc).toHaveBeenCalledExactlyOnceWith("powerhub_claim_expired_subscribers",{p_limit:50});
 });
});
