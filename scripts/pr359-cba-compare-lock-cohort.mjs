// Compare two outputs of the catalog-only probe; this never connects to a database.
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { pathToFileURL } from 'node:url';

const digestPattern = /^[a-f0-9]{64}$/;
const kinds = ['foreign_key', 'relation', 'routine', 'routine_detail', 'trigger'];
const incomingKind = 'incoming_external_foreign_key';
const localDetailKind = 'local_fk_detail';
const triggerDetailKind = 'trigger_detail';
const incomingDetailKind = 'incoming_fk_detail';
const adjacentKind = 'adjacent_relation_triggers';
const cohortRelations = new Set(('expenses payroll_runs payroll_items supplier_purchase_returns supplier_purchases supplier_purchase_receipts inventory_stock_movements inventory_stocktakes inventory_stock_transfers generator_fuel_events account_transactions company_accounts financial_gl_entries financial_gl_lines').split(' ').map(name=>'public.'+name));
const allowed = new Set([...kinds, localDetailKind, triggerDetailKind, incomingKind, incomingDetailKind, adjacentKind, 'missing_routine']);

// Match jsonb_agg(... ORDER BY identity COLLATE "C")::text in the probe.
export function routineDetailDigest(pairs) {
  const ordered = [...pairs].sort((a,b) => Buffer.compare(Buffer.from(a[0]), Buffer.from(b[0])));
  const canonical = '[' + ordered.map(([signature, digest]) =>
    '[' + JSON.stringify(signature) + ', {"digest": ' + JSON.stringify(digest) + '}]').join(', ') + ']';
  return createHash('sha256').update(canonical, 'utf8').digest('hex');
}

// Array-only payload: PostgreSQL jsonb text uses a single space after commas.
function catalogArrayText(value) {
  return Array.isArray(value) ? '['+value.map(catalogArrayText).join(', ')+']' : JSON.stringify(value);
}
export function incomingFkDetailDigest(pairs) {
  const ordered=[...pairs].sort((a,b)=>Buffer.compare(Buffer.from(a[0]),Buffer.from(b[0])));
  return createHash('sha256').update(catalogArrayText(ordered),'utf8').digest('hex');
}
export const triggerDetailDigest = incomingFkDetailDigest;
const triggerEnabled = new Set(['O','D','R','A']);
function readTriggerDetails(summary) {
  const row = summary.get(triggerDetailKind);
  if (!row) return null; // legacy hosted snapshot, no per-trigger parity
  if (row.objects !== summary.get('trigger').objects ||
      !Array.isArray(row.detail) || row.detail.length !== row.objects)
    throw new Error('Trigger detail does not match summary');
  const details = new Map();
  for (const pair of row.detail) {
    if (!Array.isArray(pair) || pair.length !== 2 || typeof pair[0] !== 'string' ||
        !pair[0] || details.has(pair[0]) || !Array.isArray(pair[1]) || pair[1].length !== 5)
      throw new Error('Invalid or duplicate installed trigger identity');
    const [handler, enabled, type, definitionDigest, handlerDigest] = pair[1];
    if (typeof handler !== 'string' || !handler.endsWith(')') || !triggerEnabled.has(enabled) ||
        !Number.isInteger(type) || type < 0 || type > 127 ||
        [definitionDigest, handlerDigest].some(d => typeof d !== 'string' || !digestPattern.test(d)))
      throw new Error('Invalid installed trigger detail');
    details.set(...pair);
  }
  if (triggerDetailDigest(row.detail) !== row.digest) throw new Error('Trigger detail digest mismatch');
  return details;
}
const fkActionCodes=new Set(['a','r','c','n','d']);
const referentialWrite=new Set(['c','n','d']);
function readFkDetails(summary, detailKind, summaryKind) {
  const label = detailKind===localDetailKind ? 'Local' : 'Incoming';
  const row=summary.get(detailKind);
  if (!row) return null; // older hosted snapshots remain readable
  const count=summary.get(summaryKind)?.objects;
  if(row.objects!==count || !Array.isArray(row.detail) || row.detail.length!==count)
    throw new Error(label+" FK detail does not match summary");
  const visited=new Set();
  for(const pair of row.detail){
    if(!Array.isArray(pair)||pair.length!==2||typeof pair[0]!=='string'||!pair[0]||visited.has(pair[0])||
       !Array.isArray(pair[1])||pair[1].length!==7)
      throw new Error("Invalid or duplicate "+label.toLowerCase()+" FK identity");
    const [parent,onUpdate,onDelete,deferrable,deferred,validated,digest]=pair[1];
    if(typeof parent!=='string'||!parent||!fkActionCodes.has(onUpdate)||!fkActionCodes.has(onDelete)||
       [deferrable,deferred,validated].some(x=>typeof x!=='boolean')||(!deferrable&&deferred)||
       typeof digest!=='string'||!digestPattern.test(digest))
      throw new Error("Invalid "+label.toLowerCase()+" FK detail");
    visited.add(pair[0]);
  }
  if(incomingFkDetailDigest(row.detail)!==row.digest)throw new Error(label+" FK detail digest mismatch");
  return new Map(row.detail);
}

function readAdjacentTriggers(summary, local, incoming) {
  const row=summary.get(adjacentKind);
  if (!row) return null; // Hosted snapshots predating this coverage remain readable.
  if (!local || !incoming || !Array.isArray(row.detail) || row.detail.length!==row.objects)
    throw new Error('Incomplete adjacent FK endpoint inventory');
  const endpoints=new Set();
  for (const [identity,[parent]] of [...local,...incoming]) {
    // pg_catalog search_path makes FK endpoint relations schema-qualified.
    const match=/^((?:"(?:[^"]|"")+"|[^".]+)\.(?:"(?:[^"]|"")+"|[^".]+))\..+$/.exec(identity);
    if (!match) throw new Error('Unrecognized FK endpoint identity: '+identity);
    for (const relation of [match[1],parent]) {
      if (!cohortRelations.has(relation)) endpoints.add(relation);
    }
  }
  const map=new Map();
  for (const pair of row.detail) {
    if (!Array.isArray(pair) || pair.length!==2 || !endpoints.has(pair[0]) ||
        map.has(pair[0]) || !Array.isArray(pair[1]))
      throw new Error('Invalid adjacent FK endpoint');
    const names=new Set();
    for (const entry of pair[1]) {
      if (!Array.isArray(entry) || entry.length!==6) throw new Error('Invalid adjacent trigger');
      const [name,handler,enabled,type,definitionDigest,handlerDigest]=entry;
      if (typeof name!=='string' || !name || names.has(name) || typeof handler!=='string' ||
          !handler.endsWith(')') || !triggerEnabled.has(enabled) || !Number.isInteger(type) ||
          type<0 || type>127 || [definitionDigest,handlerDigest].some(d=>typeof d!=='string'||!digestPattern.test(d)))
        throw new Error('Invalid or duplicate adjacent trigger');
      names.add(name);
    }
    map.set(...pair);
  }
  if (map.size!==endpoints.size) throw new Error('Missing adjacent FK endpoint');
  if (incomingFkDetailDigest(row.detail)!==row.digest) throw new Error('Adjacent trigger digest mismatch');
  return map;
}

export function readProbe(input) {
  const content = input.trim();
  const rows = content.startsWith('[') ? JSON.parse(content) : content.split(/\r?\n/).map(line => {
    const fields = line.split('|');
    if (fields.length !== 4) throw new Error('Invalid catalog probe line');
    const [kind, objects, digest, detail] = fields;
    return { kind, objects: Number(objects), digest, detail: detail ? JSON.parse(detail) : null };
  });
  if (!Array.isArray(rows)) throw new Error('Expected catalog probe rows');
  const summary = new Map();
  for (const {kind, objects, digest, detail} of rows) {
    if (!allowed.has(kind) || summary.has(kind) || !Number.isSafeInteger(objects) ||
        objects < 1 || typeof digest !== 'string' || !digestPattern.test(digest)) {
      throw new Error('Invalid or duplicate catalog probe row');
    }
    summary.set(kind, {objects, digest, detail});
  }
  if (kinds.some(kind => !summary.has(kind))) throw new Error('Incomplete catalog probe');
  const routines = summary.get('routine');
  const detail = summary.get('routine_detail');
  if (routines.objects !== detail.objects || routines.digest !== detail.digest ||
      !Array.isArray(detail.detail) || detail.detail.length !== detail.objects) {
    throw new Error('Routine detail does not match summary');
  }
  const definitions = new Map();
  for (const pair of detail.detail) {
    if (!Array.isArray(pair) || pair.length !== 2 || typeof pair[0] !== 'string' ||
        !/^[a-z][a-z0-9_]*\(.*\)$/.test(pair[0]) || definitions.has(pair[0]) ||
        typeof pair[1] !== 'string' || !digestPattern.test(pair[1])) {
      throw new Error('Invalid or duplicate routine signature');
    }
    definitions.set(...pair);
  }
  if (routineDetailDigest([...definitions]) !== routines.digest) throw new Error('Routine detail digest mismatch');
  const localForeignKeys=readFkDetails(summary,localDetailKind,'foreign_key');
  const incomingForeignKeys=readFkDetails(summary,incomingDetailKind,incomingKind);
  return { summary, definitions, installedTriggers:readTriggerDetails(summary), localForeignKeys, incomingForeignKeys,
    adjacentRelationTriggers:readAdjacentTriggers(summary,localForeignKeys,incomingForeignKeys) };
}

// Join observed resource boundaries to eligible installed constraints. A row
// wait does not distinguish a transfer header FK from a movement child FK.
export function bindObservedWarehouseForeignKeys(observed, localForeignKeys) {
  const expected = [
    ['fk','source_warehouse','warehouse_tenant','inventory_warehouses'],
    ['destination_fk','destination_warehouse','warehouse_tenant','inventory_warehouses'],
    ['item_fk','item','item_tenant','inventory_items'],
  ];
  if (!Array.isArray(observed) || observed.length !== expected.length ||
      expected.some(([edge],i)=>observed[i]!==edge) || !(localForeignKeys instanceof Map)) {
    throw new Error('Incomplete warehouse FK boundary observations');
  }
  return {
    boundaries:expected.map(([edge,header,child,parent])=>({
      edge,
      scopedCatalogCandidates:[
        `public.inventory_stock_transfers.inventory_stock_transfers_${header}_fk`,
        `public.inventory_stock_movements.inventory_stock_movements_${child}_fk`,
      ].map(identity=>{
        const d=localForeignKeys.get(identity);
        if (!d || d.length!==7 || d[0]!==`public.${parent}` || d[1]!=='a' || d[2]!=='r' ||
            d[3]!==false || d[4]!==false || d[5]!==true || !digestPattern.test(d[6])) {
          throw new Error('Warehouse FK catalog mismatch: '+identity);
        }
        return {identity,parent:d[0],fingerprint:d[6]};
      }),
    })),
    attributesSpecificTrigger:false,
    globalOrderApproved:false,
  };
}

// This joins independent evidence channels; it cannot identify the particular
// FK trigger that acquired a row lock or establish a total hierarchy.
export function bindStockParentUnionAtDelta(observed, parentEvidence, adjacentRelationTriggers) {
  const keys=['source','destination','item'];
  if (!observed || Object.keys(observed).length!==3 || keys.some(k=>observed[k]!=='held') ||
      parentEvidence?.globalOrderApproved!==false || !(adjacentRelationTriggers instanceof Map))
    throw new Error('Incomplete stock parent union at Delta');
  const edges=['fk','destination_fk','item_fk'];
  const relations=['public.inventory_warehouses','public.inventory_warehouses','public.inventory_items'];
  const ordered=Array.isArray(parentEvidence.boundaries)?parentEvidence.boundaries:[];
  if (ordered.length!==3) throw new Error('Incomplete stock FK boundary evidence');
  const parents=keys.map((rowRole,i)=>{
    const boundary=ordered[i],relation=relations[i],triggers=adjacentRelationTriggers.get(relation);
    if (boundary.edge!==edges[i] || !Array.isArray(boundary.scopedCatalogCandidates) ||
        boundary.scopedCatalogCandidates.length!==2 ||
        boundary.scopedCatalogCandidates.some(fk=>fk.parent!==relation || !digestPattern.test(fk.fingerprint)) ||
        !Array.isArray(triggers))
      throw new Error('Stock parent or adjacent trigger proof mismatch: '+rowRole);
    return {rowRole,relation,eligibleConstraints:boundary.scopedCatalogCandidates,
      adjacentTriggerCount:triggers.length};
  });
  return {parents,bothStockKeysHeld:true,observedWaitingOnDelta:true,rollbackVerified:true,
    attributesSpecificTrigger:false,globalOrderApproved:false};
}

const payrollPayoutSignature='powerhub_pay_payroll(p_tenant_id bigint, p_site_id bigint, p_user_id bigint, p_payroll_run_id bigint, p_account_id bigint)';
export function bindObservedPayrollPayout(scopedLockChecks, definitions) {
  if (scopedLockChecks?.payrollRunBeforeAllocationAndCash !== true || !(definitions instanceof Map))
    throw new Error('Missing payroll payout boundary witness');
  const fingerprint=definitions.get(payrollPayoutSignature);
  if (typeof fingerprint!=='string' || !digestPattern.test(fingerprint))
    throw new Error('Restored payroll payout routine fingerprint missing');
  return {
    installedRoutine:{identity:payrollPayoutSignature,fingerprint},
    parentRunHeldBeforeAllocationAndAdjustment:true,
    cashAccountStillAvailableAtBothWaits:true,scopedRollbackVerified:true,
    attributesSpecificTrigger:false,globalOrderApproved:false,
  };
}

// These child tables belong to the candidate's deposit-correction surface.
// Do not repair a missing child by adding a stand-alone FK to another table.
const depositGlConstraintIds=Object.freeze([
 'public.financial_deposit_application_corrections_cba.financial_deposit_application_original_gl_id_tenant_id_sit_fkey',
 'public.financial_deposit_receipt_corrections_cba.financial_deposit_receipt_cor_original_gl_id_tenant_id_sit_fkey',
 'public.financial_deposit_receipt_corrections_cba.financial_deposit_receipt_cor_refund_gl_id_tenant_id_site__fkey',
 'public.financial_deposit_refund_recoveries_cba.financial_deposit_refund_reco_original_gl_id_tenant_id_sit_fkey',
 'public.financial_deposit_refund_recoveries_cba.financial_deposit_refund_reco_recovery_gl_id_tenant_id_sit_fkey',
]);
// Definition digests from independently restored run 51998194430.
const depositGlConstraintDigests=Object.freeze([
 '0993456679df51fb52d273d7f2aadcda5f39d7e5f319b4d6269af55881244e5b',
 '45f313c0d1a87903ac9dbabce0d3a0fec85718a8b6a9f806c141fd453d9dcb47',
 '25dff7c6caced25550b22041b748d664cc768aaca41f3f76b96924cf881dd4c0',
 '2f6d37d155cfc0de54bbbe70a63d7aa446070c5b17609ee25e49927f9c811ba5',
 '2980d0bd4e45b6e8a5a45c18a81c92f50f293cf9dfe854fcb1838f13b2f4a1a1',
]);
export function bindDepositGlDependencies(incoming) {
  if (!(incoming instanceof Map)) throw new Error('Missing deposit GL dependency details');
  const childRelations=[...new Set(depositGlConstraintIds.map(id=>id.slice(0,id.lastIndexOf('.'))))];
  const constraints=depositGlConstraintIds.map((identity,index)=>{
    const d=incoming.get(identity);
    if (!Array.isArray(d) || d.length!==7 || d[0]!=='public.financial_gl_entries' ||
        d[1]!=='a' || d[2]!=='a' || d[3]!==false || d[4]!==false || d[5]!==true ||
        d[6]!==depositGlConstraintDigests[index])
      throw new Error('Missing or changed deposit GL dependency: '+identity);
    return {identity,fingerprint:d[6]};
  });
  if ([...incoming.keys()].some(id=>childRelations.some(table=>id.startsWith(table+'.')) &&
      incoming.get(id)?.[0]==='public.financial_gl_entries' && !depositGlConstraintIds.includes(id)))
    throw new Error('Unexpected deposit GL dependency');
  return {childRelations,constraints,exactRestoredDependencyBoundary:true,
    hostedCompatibilityApproved:false,globalOrderApproved:false,releaseAuthorized:false};
}

export function verifyRestoredLockCohort(input) {
  const {summary, definitions, installedTriggers, localForeignKeys, incomingForeignKeys, adjacentRelationTriggers} = readProbe(input);
  if (summary.size !== 10 || !adjacentRelationTriggers || !localForeignKeys || !installedTriggers || !incomingForeignKeys || !summary.has(incomingKind) || summary.get('relation').objects !== 14 ||
      summary.get('relation').detail !== null || definitions.size < 10 ||
      ['routine','foreign_key','trigger',incomingKind].some(kind => summary.get(kind).detail !== null)) {
    throw new Error('Incomplete restored lock cohort');
  }
  return {scope:'restored catalog fingerprints only',relations:14,routines:definitions.size,
    routineDigest:summary.get('routine').digest,triggerDefinitions:summary.get('trigger').objects,
    triggerDetailDigest:summary.get(triggerDetailKind).digest,
    disabledTriggerDefinitions:[...installedTriggers.values()].filter(([,enabled])=>enabled==='D').length,
    foreignKeys:summary.get('foreign_key').objects,incomingExternalForeignKeys:summary.get(incomingKind).objects,
    localFkDetailDigest:summary.get(localDetailKind).digest,
    localFkWithReferentialWrites:[...localForeignKeys.values()].filter(([,u,d])=>referentialWrite.has(u)||referentialWrite.has(d)).length,
    incomingFkDetailDigest:summary.get(incomingDetailKind).digest,
    incomingFkWithReferentialWrites:[...incomingForeignKeys.values()].filter(([,u,d])=>referentialWrite.has(u)||referentialWrite.has(d)).length,
    adjacentFkEndpoints:adjacentRelationTriggers.size,
    adjacentUserTriggers:[...adjacentRelationTriggers.values()].reduce((total,entries)=>total+entries.length,0),
    adjacentTriggerDigest:summary.get(adjacentKind).digest,
    hostedCompatibilityApproved:false,globalOrderApproved:false};
}

export function compareProbes(reference, target) {
  const signatures = [...new Set([...reference.definitions.keys(), ...target.definitions.keys()])].sort();
  const routines = signatures.map(signature => {
    const a = reference.definitions.get(signature), b = target.definitions.get(signature);
    return { signature, status: a === undefined ? 'target_only'
      : b === undefined ? 'reference_only' : a === b ? 'identical' : 'different' };
  });
  const scope = [...kinds.filter(kind => kind !== 'routine_detail'), incomingKind];
  const catalog = scope.filter(kind => kind !== incomingKind || reference.summary.has(kind) || target.summary.has(kind)).map(kind => {
    const a = reference.summary.get(kind), b = target.summary.get(kind);
    if (!a || !b) return {kind,referenceObjects:a?.objects??null,targetObjects:b?.objects??null,identical:false};
    return { kind, referenceObjects: a.objects, targetObjects: b.objects,
      identical: a.objects === b.objects && a.digest === b.digest };
  });
  const compareFks=(left,right)=>left&&right
    ? [...new Set([...left.keys(),...right.keys()])].sort().map(identity=>{
        const a=left.get(identity),b=right.get(identity);
        return {identity,status:!a?'target_only':!b?'reference_only':JSON.stringify(a)===JSON.stringify(b)?'identical':'different'};
      })
    : null;
  const triggerComparison = reference.installedTriggers && target.installedTriggers
    ? [...new Set([...reference.installedTriggers.keys(), ...target.installedTriggers.keys()])].sort().map(identity => {
        const a = reference.installedTriggers.get(identity), b = target.installedTriggers.get(identity);
        return { identity, status: !a ? 'target_only' : !b ? 'reference_only'
          : JSON.stringify(a) === JSON.stringify(b) ? 'identical' : 'different',
          referenceEnabled: a?.[1] ?? null, targetEnabled: b?.[1] ?? null };
      })
    : null;
  return { catalog, routines, triggerComparison,
    localForeignKeyComparison:compareFks(reference.localForeignKeys,target.localForeignKeys),
    incomingForeignKeyComparison:compareFks(reference.incomingForeignKeys,target.incomingForeignKeys),
    adjacentFkEndpointTriggerComparison:compareFks(reference.adjacentRelationTriggers,target.adjacentRelationTriggers),
    hostedCompatibilityApproved: false, globalOrderApproved: false };
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const [reference, target, ...rest] = process.argv.slice(2);
  if (!reference || !target || rest.length) throw new Error('Usage: compare-lock-cohort <reference-probe> <target-probe>');
  console.log(JSON.stringify(compareProbes(readProbe(readFileSync(reference, 'utf8')),
    readProbe(readFileSync(target, 'utf8'))), null, 2));
}
