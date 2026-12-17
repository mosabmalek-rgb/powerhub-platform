import assert from "node:assert/strict";
import test from "node:test";
import {compareProviderFingerprints,verifyLocalProviderRestore,compareHostedProviderObservation} from "./pr359-cba-provider-fingerprint.mjs";

const revision="a".repeat(40), keys=["auth.uid","auth.users","realtime.broadcast_changes",
 "realtime.send","extensions.digest","extensions.gin_trgm_ops"];
const snapshot=()=>({format:"powerhub-cba-provider-fingerprint-v1",postgresMajor:17,
 extensions:{pg_trgm:{schema:"extensions",version:"1.6"},pgcrypto:{schema:"extensions",version:"1.3"}},
 symbols:Object.fromEntries(keys.map(name=>[name,{variants:1,sha256:"f".repeat(64)}]))});
const proof=()=>({format:"powerhub-cba-provider-restore-v1",revision,scope:"independent disposable restore only",
 before:snapshot(),after:snapshot(),hostedCompatibilityApproved:false});

test("accepts exact same-revision provider fingerprints only for a disposable restore",()=>{
 const item=proof();
 assert.equal(verifyLocalProviderRestore(item,revision),item);
 assert.throws(()=>verifyLocalProviderRestore(item,"b".repeat(40)),/stale/);
 assert.throws(()=>verifyLocalProviderRestore({...item,hostedCompatibilityApproved:true},revision));
});
test("identifies changed overload count, digest, extension version and server major without exposing metadata",()=>{
 const a=snapshot(),b=snapshot();
 b.symbols["auth.uid"].variants=2;
 b.symbols["extensions.digest"].sha256="1".repeat(64);
 b.extensions.pg_trgm.version="1.5";
 b.postgresMajor=16;
 assert.deepEqual(compareProviderFingerprints(a,b),{postgresMajorChanged:true,
  changedExtensions:["pg_trgm"],changedSymbols:["auth.uid","extensions.digest"]});
 assert.throws(()=>verifyLocalProviderRestore({...proof(),before:a,after:b},revision),/provider changed/);
});
test("rejects absent symbols, unexpected fields and extension schema drift",()=>{
 const a=snapshot(),b=snapshot();
 delete b.symbols["auth.users"];
 assert.throws(()=>compareProviderFingerprints(a,b),/unexpected/);
 b.symbols["auth.users"]={...a.symbols["auth.users"],definition:"not safe for this artifact"};
 assert.throws(()=>compareProviderFingerprints(a,b),/unexpected/);
 b.symbols["auth.users"]=a.symbols["auth.users"];
 b.extensions.pg_trgm.schema="public";
 assert.throws(()=>compareProviderFingerprints(a,b),/extension schema/);
});

test("compares archived hosted observation without granting compatibility even on exact match",()=>{
 const observation={format:"powerhub-cba-hosted-provider-observation-v1",environment:"powerhub-staging-dr",observedDate:"2026-12-17",scope:"read-only catalog observation; not a compatibility decision",fingerprint:snapshot(),hostedCompatibilityApproved:false};
 assert.deepEqual(compareHostedProviderObservation(proof(),revision,observation).changedSymbols,[]);
 assert.equal(compareHostedProviderObservation(proof(),revision,observation).hostedCompatibilityApproved,false);
 observation.fingerprint.symbols["realtime.send"].sha256="1".repeat(64);
 assert.deepEqual(compareHostedProviderObservation(proof(),revision,observation).changedSymbols,["realtime.send"]);
 assert.throws(()=>compareHostedProviderObservation(proof(),"b".repeat(40),observation),/stale/);
 assert.throws(()=>compareHostedProviderObservation(proof(),revision,{...observation,hostedCompatibilityApproved:true}));
});
