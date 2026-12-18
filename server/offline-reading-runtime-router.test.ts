import { generateKeyPair, exportJWK } from "jose";
import { describe, expect, it } from "vitest";
import { loadOfflineReadingRuntimeKeys, offlineReadingRuntimeAllowed } from "./offline-reading-runtime-router";

const local:NodeJS.ProcessEnv={
 NODE_ENV:"test",SUPABASE_URL:"http://127.0.0.1:54321",
 POWERHUB_CBA_LOCAL_OFFLINE_READINGS:"1",
};
describe("offline reading runtime activation and key custody",()=>{
 it("is unavailable by default, on hosted URLs, deployments or mismatched project URLs",()=>{
  expect(offlineReadingRuntimeAllowed(local)).toBe(true);
  for(const change of [
   {POWERHUB_CBA_LOCAL_OFFLINE_READINGS:undefined},{NODE_ENV:"production"},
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
