import assert from "node:assert/strict";
import { createHash } from "node:crypto";

export const sequenceIdentity = "public.tenant_sms_recharge_ledger_id_seq#S";
const priorAcl = "{postgres=rwU/postgres,anon=rwU/postgres,authenticated=rwU/postgres,service_role=rwU/postgres}";
const candidateAcl = "{postgres=rwU/postgres,service_role=rwU/postgres}";
const sha = value => createHash("sha256").update(value).digest("hex");

// Match PostgreSQL's byte ordering and output spacing in the archived
// jsonb::text structure fingerprint; preserve the signed bigint maximum.
function postgresJsonb(x) {
  if (Array.isArray(x)) return "[" + x.map(postgresJsonb).join(", ") + "]";
  if (x && typeof x === "object") return "{" + Object.keys(x).sort((a, b) =>
    Buffer.byteLength(a) - Buffer.byteLength(b) || Buffer.compare(Buffer.from(a), Buffer.from(b)),
  ).map(k => JSON.stringify(k) + ": " + postgresJsonb(x[k])).join(", ") + "}";
  return typeof x === "bigint" ? x.toString() : JSON.stringify(x);
}

const structure = relacl => postgresJsonb({
  relkind: "S", owner: "postgres", rls: false, force_rls: false, relacl, reloptions: null,
  persistence: "p", partition: false, partition_bound: null, viewdef: null,
  columns: [["last_value", "bigint"], ["log_cnt", "bigint"], ["is_called", "boolean"]]
    .map(([name, type], i) => ({ number: i + 1, name, type, nullable: false, identity: "", generated: "", default: null, acl: null })),
  indexes: [], constraints: [], policies: [], triggers: [],
  sequence: { seqstart: 1, seqincrement: 1, seqmax: 9223372036854775807n, seqmin: 1, seqcache: 1, seqcycle: false, type: "bigint" },
  parent_relations: [],
});

export function verifySmsSequenceAclChange(archived, candidate, previousEdges, currentEdges) {
  for (const [row, acl] of [[archived, priorAcl], [candidate, candidateAcl]]) {
    assert.equal(row.id, sequenceIdentity);
    assert.equal(row.owner, "postgres");
    assert.equal(row.relkind, "S");
    assert.equal(row.acl_sha256, sha(acl));
    assert.equal(row.catalog_structure_sha256, sha(structure(acl)));
  }
  assert.equal(previousEdges.identity, sequenceIdentity);
  assert.equal(currentEdges.identity, sequenceIdentity);
  for(const edge of [previousEdges,currentEdges]){
    assert.equal(edge.kind,'relation');
    for(const field of ['incoming_edges','outgoing_edges','managed_incoming','managed_outgoing','unidentified_incoming','unidentified_outgoing'])assert.ok(Number.isSafeInteger(edge[field])&&edge[field]>=0,'invalid sequence dependency: '+field);
    for(const field of ['incoming_sha256','outgoing_sha256'])assert.match(edge[field],/^[a-f0-9]{64}$/);
  }
  for (const field of [
    "incoming_edges", "outgoing_edges", "managed_incoming", "managed_outgoing",
    "unidentified_incoming", "unidentified_outgoing", "incoming_sha256", "outgoing_sha256",
  ]) assert.equal(previousEdges[field], currentEdges[field], "changed sequence dependency: " + field);
  assert.deepEqual(candidate.acl_grants, ["postgres", "service_role"].flatMap(role =>
    ["SELECT", "UPDATE", "USAGE"].map(privilege => ["postgres", role, privilege, false])));
  return { identity: sequenceIdentity, reconstructedHistoricalAndCandidateStructure: true,
    ownerUnchanged: true, dependencyDigestsUnchanged: true, removedBrowserRoleGrants: ["anon", "authenticated"],
    ownershipApproved: false, retirementApproved: false };
}
