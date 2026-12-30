import {restoredLockWitnessOrder} from "./pr359-cba-partial-lock-order.mjs";
import assert from "node:assert/strict";

export function verifySameCycleRecoveryEvidence(evidence) {
  assert.deepEqual(evidence, {realAuthenticatedHttp:true,syntheticHistoricalGrant:true,freshCommittedGrant:true,expiredAloneDenied:true,foreignDeviceDenied:true,exactReplay:true,changedPayloadDenied:true,pendingReviewRows:1,invoiceRows:0,crossCycleApproved:false}, "missing or widened same-cycle recovery evidence");
  return evidence;
}

export function verifyLocalBrowserEvidence(evidence, revision) {
  const sameCycleRecoveryEvidence=verifySameCycleRecoveryEvidence(evidence?.sameCycleRecoveryEvidence);
  assert.match(revision, /^[0-9a-f]{40}$/);
  assert.deepEqual(evidence, {
    format: "powerhub-cba-local-browser-evidence-v5",
    sameCycleRecoveryEvidence,
    revision,
    scope: "independent disposable restore only",
    realPasswordExchanges: 1,
    secondDevicePasswordAccepted: true,
    secondDeviceOfflineLeaseDenied: true,
    secondDeviceReadingHidden: true,
    firstDeviceReadingRetained: true,
    authenticatedReload: true,
    offlineLeaseHours: 48,
    ownMountedFieldColdCapture:{independentDeviceReceipt:true,coldServiceWorker:true,draftsAfterReload:1,protectedOriginCalls:0,elapsed48Hours:false},
    ownMountedFieldReplay:{unconfirmedCommitRetainedDraft:true,exactAuthenticatedReplay:true,acknowledgedAfterReload:true,pendingReviewRows:1,invoiceRows:0,issuanceDisabled:true},
    originLossLeaseUnchanged: true,
    cachedProfileBoundToLease: true,
    cachedProfileRetainedOnOriginLoss: true,
    cachedProfileClearedOnLogout: true,
    simulatedExpiryLeasePresentBefore: true,
    simulatedExpiryLeasePurgedAtBoundary: true,
    simulatedExpiryClockRewindDidNotReviveLease: true,
    simulatedExpiryProtectedReadingsRouteDenied: true,
    simulatedExpiryProtectedReadingOriginCalls: 0,
    permissionsFailClosed: true,
    expiredLeaseReconnectDidNotRevive: true,
    expiredLeaseFreshSignIn: true,
    expiredLeasePermittedReadingsRestored: true,
    expiredLeaseAuthenticatedReload: true,
    expiredLeaseBranchRevalidated: true,
    readingOnlyInvoiceMessagingListsRequested: false,
    durableReviewAcknowledgement: {
      pendingBeforeAcknowledgement: 1, missingAndMismatchedReceiptsRetainedDraft: true,
      wrongDeviceRetainedDraft: true, exactAuthenticatedReplayAcknowledged: true,
      pendingAfterReload: 0, financialOutboxUntouched: true, protectedCallsFromColdShell: 0,
      runtimeEnabled: false,
    },
    mountedFieldQueueEvidence: {
      realAuth: true, independentPublicPin: true, foreignDeviceGrantNotLoaded: true,
      financialOrMessagingQueries: 0,
    },
    verificationOnlyReconnectVerified: true,
    androidHttpReadingRowsAfterReconnect: 1,
    androidHttpReadingStatus: "pending_review",
    collectionsRouteDenied: true,
    paymentListRequested: false,
    offlineLogoutRemovedToken: true,
    offlineLogoutRevokedLease: true,
    offlineLogoutSurvivedReconnect: true,
    offlineLogoutClearedMountedPeerTab: true,
  }, "missing, stale, or nonconforming independent browser evidence");
  return evidence;
}

// Finance is separately scoped and validated even when browser proof passed.
export function verifyLocalFinancialEvidence(evidence, revision) {
  assert.match(revision, /^[a-f0-9]{40}$/);
  assert.deepEqual(evidence, {
    format: "powerhub-cba-local-financial-evidence-v3",
    revision,
    scope: "independent disposable restore only",
    cash: 181,
    electronic: 42,
    receivables: 240,
    refundableDepositLiability: 223,
    operatingCollections: 0,
    unappliedCreditControl: 75,
    accountingCertification: "NOT_CERTIFIED",
    accountingMappingApproved: false,
    staleSettlementApprovalDenied: true,
    staleSettlementAuditRows: 2,
    currentSettlementStatus: "locked",
    currentSettlementVariance: -1,
    currentSettlementAuditRows: 4,
    concurrentTransitionStages: 3,
    lockedSourceWritesDenied: 2,
    correctionAuditFamilies:["application","receipt","refund"],
    documentSourceCount:27,documentMismatchCount:0,documentOrphanCount:0,
    signupDepositMountedRetryVerified:true,
    quickDepositReceipt:{
      selectedAccount:true,concurrentExactReplay:true,automaticGL:false,
      separatePostingVerified:true,numericalLiabilityDifference:0,
    },
    correctionFamilyPostings:{
      receipt:{amount:41,debit:"2260",credit:"1010",fundsAccount:"cash",fundsEffect:-41},
      refund:{amount:42,debit:"1020",credit:"2260",fundsAccount:"jawwal_pay",fundsEffect:42},
      application:{amount:43,debit:"1200",credit:"2260",fundsEffect:0,restoredDepositLot:43},
    },
    releaseAuthorized: false,
  }, "missing, stale, or nonconforming independent financial evidence");
  return evidence;
}

export function verifyLocalMobileSuspensionEvidence(evidence,revision){
 assert.match(revision,/^[a-f0-9]{40}$/);
 assert.deepEqual(evidence,{format:"powerhub-cba-local-mobile-suspension-v4",revision,scope:"independent disposable restore only",activeDeviceDenied:true,storedCursorDenied:true,newAndReplayedWritesDenied:true,validPasswordDeniedDuringSuspension:true,storedRowsBefore:1,storedRowsAfterClear:1,exactReplayRestored:true,staleCursorRejectedAfterClear:true,rebootstrapRestored:true,resumedOutboxCommits:1,resumedOutboxExactReplays:1,resumedReadingDeltaProjected:true,logoutRevokedOldCredentials:true,sessionReplacement:{concurrentHttpTouchVsRecoverySingleDevice:true,orderedTouchRefreshedActivity:true,concurrentRecoveryWinners:1,concurrentRecoveryRefusals:1,recoveryBeforeTouchDeniedOldDevice:true,revokedActivityUnchanged:true,revokedRefreshDenied:true,winningDeviceUsable:true},pinnedAndroidResponse:{head:"a54f299c55a0424a84ff7e4e852e69aad8bcc18b",blob:"8a4da94bfabe14839f1cce9aec60cf06879479d6",operations:["login","refresh","profile","reading-cycle","bootstrap","delta","reading"]},physicalDeviceTested:false},"invalid or stale mobile suspension evidence");return evidence;
}

// These are isolated runtime races, not proof of the global lock hierarchy.
export function verifyLocalCollectorRaceEvidence(evidence,revision){
 assert.match(revision,/^[0-9a-f]{40}$/);
 assert.deepEqual(evidence,{
  format:"powerhub-cba-local-collector-race-v17",revision,scope:"independent disposable restore only",
  closeWaitObservedInAllCases:true,
  committedReceipt:{payments:1,closingCash:17},rolledBackReceipt:{payments:0,closingCash:5},
  discountedReceipt:{payments:1,closingCash:17,appliedDiscount:2,invoiceBalance:0},
  openingCash:5,notificationsQueued:0,d6AccountIndependenceCases:2,orderedLockWitnesses:[...restoredLockWitnessOrder],warehouseForeignKeyObservedEdges:["fk","destination_fk","item_fk"],
  stockParentsHeldAtDelta:{source:"held",destination:"held",item:"held"},
  scopedLockChecks:{
   expenseAccountBeforeCalendar:true,supplierRefundAccountBeforeCalendar:true,payrollAccountBeforeHistoricalCalendar:true,
   discountedInvoiceIndependentOfRawKey:true,readingStaleApprovalRejected:true,
   subscriberStaleEditRejected:true,accountRollbackAndExactReplay:true,
   accountBeforeSiteLinkAndRollback:true,payrollRunBeforeAllocationAndCash:true,
   transferLowerRowFirstAndExactReplay:true,interSiteSettlementLowerScopeFirstAndExactReplay:true,
   interSiteGlAccountOrderAndReplay:true,interSiteTransferAndGlBothStartOrders:true,interSiteGlExpenseBothStartOrders:true,interSiteGlAgainstActualMonthClose:true,interSiteTransferCalendarBeforeSettlement:true,interSiteGlBothCloseKeysBeforeGlSites:true,currentCloseWaitsOnInterSiteTransferThenRejects:true,
   stocktakeTransferBothStartOrders:true,
   receiptModesBothStockKeysBeforePeriod:true,immediateReceiptExpenseBothStartOrders:true,receiptModesTransferBothStartOrders:true,
   fuelStockBothStartOrders:true,
   fuelMaintenanceMonthBeforeGenerator:true,
   measuredFuelExactReplayAndClosedPeriodDenied:true,
   restoredGuardPeriodKeysMatchCombinedPlan:true,
   stockCorrectionBeforeHistoricalCloseAndExactReplay:true,
   historicalCloseWaitsOnCorrectionAndBothRollBack:true,
  },
  globalLockOrderApproved:false,releaseAuthorized:false,
 },"missing, stale, or nonconforming independent collector lock evidence");
 return evidence;
}
