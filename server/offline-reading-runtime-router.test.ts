import { generateKeyPair, exportJWK } from "jose";
import { describe, expect, it } from "vitest";
import { loadOfflineReadingRuntimeKeys, offlineReadingRuntimeAllowed, loadOfflineReadingRuntimeVerificationKey, parseOfflineReadingWriterReceipt } from "./offline-reading-runtime-router";

const local:NodeJS.ProcessEnv={
 NODE_ENV:"test",SUPABASE_URL:"http://127.0.0.1:54321",
 POWERHUB_CBA_LOCAL_OFFLINE_READINGS:"1",
};
describe("offline reading runtime activation and key custody",()=>{
 it("is unavailable by default, on hosted URLs, deployments or mismatched project URLs",()=>{
  expect(offlineReadingRuntimeAllowed(local)).toBe(true);
  for(const change of [
   {POWERHUB_CBA_LOCAL_OFFLINE_READINGS:undefined},{NODE_ENV:"production"},
   {POWERHUB_CLOUDFLARE_PAGES:"1"},{CF_PAGES:"1"},{POWERHUB_CLEAN_LAUNCH_PHASE:""},
   {VERCEL:"1"},{VERCEL_ENV:"preview"},{SUPABASE_URL:"https://example.supabase.co"},
   {SUPABASE_URL:"http://127.0.0.1:54321/path"},
   {SUPABASE_URL:"http://127.0.0.1.evil.invalid:54321"},
   {VITE_SUPABASE_URL:"https://different.supabase.co"},
  ])expect(offlineReadingRuntimeAllowed({...local,...change})).toBe(false);
 });
 it("fails closed on missing, malformed, mismatched or private public-pin keys",async()=>{
  const [first,second]=await Promise.all([
   generateKeyPair("ES256",{extractable:true}),generateKeyPair("ES256",{extractable:true}),
  ]);
  const [priv,pub,other]=await Promise.all([
   exportJWK(first.privateKey),exportJWK(first.publicKey),exportJWK(second.publicKey),
  ]);
  const configured={...local,POWERHUB_CBA_OFFLINE_PRIVATE_JWK:JSON.stringify(priv),
    POWERHUB_CBA_OFFLINE_PUBLIC_JWK:JSON.stringify(pub)};
  for(const change of [
   {POWERHUB_CBA_OFFLINE_PRIVATE_JWK:undefined},
   {POWERHUB_CBA_OFFLINE_PUBLIC_JWK:"invalid"},
   {POWERHUB_CBA_OFFLINE_PUBLIC_JWK:JSON.stringify(other)},
   {POWERHUB_CBA_OFFLINE_PUBLIC_JWK:JSON.stringify(priv)},
   {NODE_ENV:"production"},
  ])await expect(loadOfflineReadingRuntimeKeys({...configured,...change})).rejects.toMatchObject({code:"PRECONDITION_FAILED"});
  const pair=await loadOfflineReadingRuntimeKeys(configured);
  expect(pair.privateKey.extractable).toBe(false);
  expect(pair.publicKey.extractable).toBe(false);
  const message=new TextEncoder().encode("offline reading local key test");
  const alg={name:"ECDSA",hash:"SHA-256"};
  const signature=await crypto.subtle.sign(alg,pair.privateKey,message);
  expect(await crypto.subtle.verify(alg,pair.publicKey,signature,message)).toBe(true);
 });
});

describe("offline reconnect verification and receipt boundary",()=>{
 it("verifies an existing signature when issuance key is withdrawn, without enabling hosted runtime",async()=>{
  const pair=await generateKeyPair("ES256",{extractable:true});
  const pub=await exportJWK(pair.publicKey);
  const env={...local,POWERHUB_CBA_OFFLINE_PUBLIC_JWK:JSON.stringify(pub)};
  const verifier=await loadOfflineReadingRuntimeVerificationKey(env);
  expect(verifier.extractable).toBe(false);
  expect(verifier.usages).toEqual(["verify"]);
  const alg={name:"ECDSA",hash:"SHA-256"}, bytes=new Uint8Array([1,2,3]);
  const sig=await crypto.subtle.sign(alg,pair.privateKey,bytes);
  expect(await crypto.subtle.verify(alg,verifier,sig,bytes)).toBe(true);
  await expect(loadOfflineReadingRuntimeKeys(env)).rejects.toMatchObject({code:"PRECONDITION_FAILED"});
  for(const change of [{NODE_ENV:"production"},{POWERHUB_CBA_LOCAL_OFFLINE_READINGS:undefined},
    {POWERHUB_CBA_OFFLINE_PUBLIC_JWK:JSON.stringify(await exportJWK(pair.privateKey))},
    {POWERHUB_CBA_OFFLINE_PUBLIC_JWK:"invalid"}])
   await expect(loadOfflineReadingRuntimeVerificationKey({...env,...change})).rejects.toMatchObject({code:"PRECONDITION_FAILED"});
 });
 it("accepts exactly one canonical receipt and preserves legitimate terminal replay",()=>{
  expect(parseOfflineReadingWriterReceipt([{reading_id:"31",status:"pending_review",replayed:false}]))
   .toEqual({id:31,status:"pending_review",replayed:false});
  expect(parseOfflineReadingWriterReceipt([{reading_id:31,status:"approved",replayed:true}]))
   .toEqual({id:31,status:"approved",replayed:true});
 });
 it.each([true,null,"1e2"," 1","01","1\n",[],{},0,-1,1.5,Number.MAX_SAFE_INTEGER+1])(
  "rejects noncanonical receipt identifier %j",reading_id=>{
   expect(()=>parseOfflineReadingWriterReceipt([{reading_id,status:"pending_review",replayed:false}]))
    .toThrow();
  });
 it("fails closed on ambiguous writer results and new approvals",()=>{
  const row={reading_id:31,status:"pending_review",replayed:false};
  for(const result of [null,[],[row,row],[null],[{...row,replayed:"false"}],[{...row,status:"approved"}],[{...row,status:"draft"}]])
   expect(()=>parseOfflineReadingWriterReceipt(result)).toThrow();
 });
});
