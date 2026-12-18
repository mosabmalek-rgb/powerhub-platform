import test from "node:test";
import assert from "node:assert/strict";
import {verifyReferenceSeedContract} from "./pr359-cba-reference-seed-contract.mjs";
test("rejects missing or unsafe candidate seed data",()=>{for(const v of [null,{}, {format:"powerhub-cba-reference-seed-v1",catalog:{setting_key:"subscription_package_catalog",is_enabled:false}}])assert.throws(()=>verifyReferenceSeedContract(v));});
