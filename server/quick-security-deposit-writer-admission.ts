type Scope = Readonly<{tenantId:number;siteId:number}>;
type Readiness = Scope & Readonly<{
  fenceRevision:string;
  legacyReplayOnly:boolean;
  legacyWritersDrained:boolean;
  unresolvedLegacyReceipts:number;
}>;
const scopeId = (n:number) => Number.isSafeInteger(n) && n>0;

// Unmounted admission prerequisite. Readiness must come from an authoritative
// server-side probe of this deployment, never from request input.
export function chooseQuickDepositWriter(
  mode:string|undefined, scope:Scope, expectedFenceRevision:string, readiness:Readiness|null,
):"legacy"|"intent"|"blocked" {
  if (!scopeId(scope.tenantId) || !scopeId(scope.siteId) ||
      typeof expectedFenceRevision!=="string" || expectedFenceRevision.length!==40 ||
      !/^[a-f0-9]{40}$/.test(expectedFenceRevision) ||
      !readiness || readiness.tenantId!==scope.tenantId || readiness.siteId!==scope.siteId ||
      readiness.fenceRevision!==expectedFenceRevision || readiness.unresolvedLegacyReceipts!==0) return "blocked";
  // A missing flag, failed probe, or rollback of one application's config
  // cannot re-enable fresh writes after the database has fenced the old path.
  if (mode==="legacy" && readiness.legacyReplayOnly===false && readiness.legacyWritersDrained===false) return "legacy";
  if (mode==="intent" && readiness.legacyReplayOnly===true && readiness.legacyWritersDrained===true) return "intent";
  return "blocked";
}

// Use the selected route once. Rejection or ambiguity belongs to that route;
// trying the other writer would risk a second receipt. This is not mounted.
export function runSelectedQuickDepositWriter<T>(
  selected:ReturnType<typeof chooseQuickDepositWriter>,
  legacy:()=>Promise<T>,
  intent:()=>Promise<T>,
):Promise<T> {
  if (selected==="legacy") return legacy();
  if (selected==="intent") return intent();
  return Promise.reject(new Error("Quick deposit writer is not admitted"));
}
